"""Standalone zero-GUI Mac companion CLI for TokenBoard (`tbcode`)."""

from __future__ import annotations

import argparse
import html
import json
import os
from pathlib import Path
import queue
import shutil
import signal
import sys
import threading
import urllib.error
from urllib.parse import quote, urlencode, urlsplit
import urllib.request

_PKG_ROOT = Path(__file__).resolve().parent.parent
_BACKEND_DIR = _PKG_ROOT / "backend"
if _BACKEND_DIR.is_dir() and str(_BACKEND_DIR) not in sys.path:
    sys.path.insert(0, str(_BACKEND_DIR))

from balance_sources import BalanceSourceStore, probe_source  # noqa: E402
import code_qr  # noqa: E402
import code_service  # noqa: E402
import native_server  # noqa: E402
from remote_prices import RemotePriceCatalog  # noqa: E402

HOME = Path.home()
CONF = Path(os.environ.get("TOKENBOARD_CONFIG_DIR", HOME / ".config/tokenboard"))
SERVICE_LABEL = "local.tokenboard.agent"
__version__ = "0.2.0"


def _conf_dir() -> Path:
    env = os.environ.get("TOKENBOARD_CONFIG_DIR")
    if env:
        return Path(env)
    return CONF


def _color(code: str, text: str) -> str:
    if not sys.stdout.isatty() or os.environ.get("NO_COLOR"):
        return text
    return f"\x1b[{code}m{text}\x1b[0m"


class DaemonClient:
    def __init__(self, base_url: str, token: str) -> None:
        self.base_url = base_url.rstrip("/")
        self.token = token
        host = (urlsplit(self.base_url).hostname or "").lower()
        if host in ("127.0.0.1", "localhost", "::1", "0.0.0.0"):
            self._opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
        else:
            self._opener = None

    def _open(self, req: urllib.request.Request, *, timeout: float):
        if self._opener is not None:
            return self._opener.open(req, timeout=timeout)
        return urllib.request.urlopen(req, timeout=timeout)

    def request_json(
        self,
        method: str,
        path: str,
        body: dict | None = None,
        timeout: float = 15.0,
    ) -> dict:
        data = json.dumps(body, ensure_ascii=False).encode("utf-8") if body is not None else None
        headers = {
            "Authorization": f"Bearer {self.token}",
            "User-Agent": "tbcode-cli/1.0",
        }
        if data is not None:
            headers["Content-Type"] = "application/json"
        req = urllib.request.Request(f"{self.base_url}{path}", data=data, headers=headers, method=method)
        try:
            with self._open(req, timeout=timeout) as resp:
                raw = resp.read().decode("utf-8", errors="replace")
                return json.loads(raw) if raw.strip() else {}
        except urllib.error.HTTPError as exc:
            detail = exc.read().decode("utf-8", errors="replace")
            try:
                err_obj = json.loads(detail)
                msg = err_obj.get("error") or detail
            except json.JSONDecodeError:
                msg = detail
            raise RuntimeError(f"HTTP {exc.code}: {msg}") from exc

    def open_sse(self, path: str) -> urllib.request.addinfourl:
        req = urllib.request.Request(
            f"{self.base_url}{path}",
            headers={
                "Authorization": f"Bearer {self.token}",
                "Accept": "text/event-stream",
                "User-Agent": "tbcode-cli/1.0",
            },
            method="GET",
        )
        return self._open(req, timeout=60)


def _load_token() -> str:
    env_tok = os.environ.get("TOKENBOARD_TOKEN", "").strip()
    if env_tok:
        return env_tok
    token_path = _conf_dir() / "native-api-token"
    if not token_path.exists():
        raise RuntimeError(f"未找到访问令牌 {token_path}，请先运行 `tbcode init` 初始化。")
    return token_path.read_text(encoding="utf-8").strip()


def _make_client() -> DaemonClient:
    cfg = code_service.CodeConfigStore().load()
    port = int(cfg.get("port") or 8766)
    base_url = os.environ.get("TOKENBOARD_LOCAL_URL", f"http://127.0.0.1:{port}").strip()
    return DaemonClient(base_url, _load_token())


def _print_diff(diff_text: str) -> None:
    if not diff_text.strip():
        print(_color("2", "(无代码 Diff 变更)"))
        return
    for line in diff_text.splitlines():
        if line.startswith("+++") or line.startswith("---"):
            print(_color("1;36", line))
        elif line.startswith("@@"):
            print(_color("36", line))
        elif line.startswith("+"):
            print(_color("32", line))
        elif line.startswith("-"):
            print(_color("31", line))
        else:
            print(_color("2", line))


def _detect_local_harnesses() -> list[tuple[str, bool, str]]:
    home = Path.home()
    checks = [
        ("Codex", bool(shutil.which("codex") or (home / ".codex/sessions").is_dir()), "~/.codex/sessions"),
        ("Claude Code", bool(shutil.which("claude") or (home / ".claude/projects").is_dir()), "~/.claude/projects"),
        ("Pi", bool(shutil.which("pi") or (home / ".pi/agent/sessions").is_dir()), "~/.pi/agent/sessions"),
        ("Grok CLI", bool(shutil.which("grok") or (home / ".grok/sessions").is_dir()), "~/.grok/sessions"),
        (
            "Antigravity",
            bool(shutil.which("agy") or (home / ".gemini/antigravity-cli/brain").is_dir() or (home / ".gemini/antigravity/brain").is_dir()),
            "~/.gemini/antigravity-cli/brain",
        ),
        ("Kiro CLI", bool(shutil.which("kiro-cli") or (home / ".kiro").is_dir()), "~/.kiro"),
        (
            "WorkBuddy 反代",
            (home / "Library/Application Support/WorkBuddy Gateway/workbuddy-status.json").is_file(),
            "WorkBuddy Gateway",
        ),
    ]
    return checks


def _cmd_init(_args: argparse.Namespace) -> int:
    conf = _conf_dir()
    conf.mkdir(parents=True, exist_ok=True, mode=0o700)
    token = native_server.ensure_api_token(conf)
    cfg_store = code_service.CodeConfigStore()
    cfg = cfg_store.load()
    if not cfg_store.path.exists():
        cfg = cfg_store.save({})
    BalanceSourceStore(conf).load()

    print(_color("1", "TokenBoard 初始化完成"))
    print(f"  配置目录  : {conf}")
    print(f"  访问令牌  : {token[:4]}...{token[-4:]} (已就绪，权限 0600)")
    print(f"  守护配置  : {cfg_store.path} ({'0.0.0.0' if cfg.get('lanEnabled') else '127.0.0.1'}:{cfg.get('port', 8766)})")
    print(_color("1", "\n本机 Agent / Harness 探测："))
    for name, ok, detail in _detect_local_harnesses():
        mark = _color("32", "✓ 已检测到") if ok else _color("2", "— 未检测到")
        print(f"  {name:<15} {mark} ({detail})")
    print(_color("36", "\n下一步：\n  1. 运行 `tbcode serve` 启动服务（或 `tbcode service print-plist` 安装后台开机自启）\n  2. 运行 `tbcode link` 手机扫码连接"))
    return 0


def _cmd_serve(args: argparse.Namespace) -> int:
    conf = _conf_dir()
    native_server.CONF = conf
    host = args.host
    port = args.port
    print(_color("1", f"TokenBoard 本地服务启动中（配置目录: {conf}）..."))
    native_server.main(host=host, port=port)
    return 0


def _cmd_config(args: argparse.Namespace) -> int:
    store = code_service.CodeConfigStore()
    updates: dict = {}
    if args.lan is not None:
        updates["lanEnabled"] = args.lan == "on"
    if args.mode is not None:
        updates["connectionMode"] = args.mode
    if args.tunnel_url is not None:
        updates["tunnelUrl"] = args.tunnel_url.strip().rstrip("/")
    if args.tailscale_url is not None:
        updates["tailscaleUrl"] = args.tailscale_url.strip().rstrip("/")
    if args.device_name is not None and args.device_name.strip():
        updates["deviceName"] = args.device_name.strip()

    cfg = store.save(updates) if updates else store.load()
    port = int(cfg.get("port") or 8766)
    lan_ip = code_service.detect_lan_ipv4()
    ts_info = code_service.detect_tailscale_info(port)

    print(_color("1", "TokenBoard Code 守护配置"))
    print(f"  配置文件: {store.path}")
    print(f"  设备名称: {cfg.get('deviceName')}")
    print(f"  监听地址: {'0.0.0.0' if cfg.get('lanEnabled') else '127.0.0.1'}:{port}")
    print(f"  选路策略: {cfg.get('connectionMode')}")
    print(f"  局域网 IP: {lan_ip or '未检测到'}")
    print(
        f"  Tailscale: {'已连接 ' + (ts_info.get('suggestedUrl') or ts_info.get('ip') or '') if ts_info.get('online') else '未连接/未启用'}"
    )
    print(f"  自定义隧道: {cfg.get('tunnelUrl') or '未配置'}")
    if args.lan is not None:
        print(_color("33", f"\n提示：修改 --lan 后需重启本地守护进程生效（服务名：{SERVICE_LABEL}）："))
        print(f'  launchctl kickstart -k "gui/$(id -u)/{SERVICE_LABEL}"')
    return 0


def _pair_health(url: str) -> bool:
    class NoRedirect(urllib.request.HTTPRedirectHandler):
        def redirect_request(self, *args, **kwargs):
            return None

    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())
    try:
        with opener.open(url + "/healthz", timeout=0.8) as response:
            return response.status == 200
    except urllib.error.HTTPError as error:
        error.close()
        return False
    except OSError:
        return False


def _cmd_pair(args: argparse.Namespace) -> int:
    store = code_service.CodeConfigStore()
    conf = _conf_dir()
    saved_token = native_server.ensure_api_token(conf)
    real_token = os.environ.get("TOKENBOARD_TOKEN", "").strip() or saved_token
    cfg = store.load()
    # 已设置过 LAN 的旧配置也视为显式选择，保留 --lan off。
    try:
        persisted = json.loads(store.path.read_text(encoding="utf-8"))
    except FileNotFoundError:
        persisted = {}
    except (ValueError, OSError):
        persisted = None
    has_remote = bool(cfg.get("tailscaleUrl") or cfg.get("tunnelUrl"))
    if isinstance(persisted, dict) and "lanEnabled" not in persisted and not has_remote:
        cfg = store.save({"lanEnabled": True})
    port = int(cfg.get("port") or 8766)
    lan_ip = code_service.detect_lan_ipv4()
    ts_info = code_service.detect_tailscale_info(port)

    lan_url = f"http://{lan_ip}:{port}" if (cfg.get("lanEnabled") and lan_ip) else ""
    ts_url = (cfg.get("tailscaleUrl") or "").strip() or (ts_info.get("suggestedUrl") or "")
    tunnel_url = (cfg.get("tunnelUrl") or "").strip()

    if not _pair_health(f"http://127.0.0.1:{port}"):
        print("网关未就绪，请先运行 tbcode serve，保持它运行后再执行 tbcode link。", file=sys.stderr)
    elif lan_url and not _pair_health(lan_url):
        print(f'局域网监听尚未生效，请重启守护进程：launchctl kickstart -k "gui/$(id -u)/{SERVICE_LABEL}"',
              file=sys.stderr)

    display_token = real_token if args.show_token else f"{real_token[:4]}...{real_token[-4:]}"
    payload = {
        "version": 1,
        "deviceName": cfg.get("deviceName") or "Mac",
        "mode": cfg.get("connectionMode") or "auto",
        "lanUrl": lan_url,
        "tailscaleUrl": ts_url,
        "tailscaleHostname": ts_info.get("dnsName") or "",
        "tunnelUrl": tunnel_url,
        "token": display_token,
    }
    if args.json:
        print(json.dumps(payload, ensure_ascii=False, indent=2))
        return 0

    real_query_params = {
        "v": "1",
        "device": payload["deviceName"],
        "mode": payload["mode"],
        "lan": lan_url,
        "tailscale": ts_url,
        "tsHost": payload["tailscaleHostname"],
        "tunnel": tunnel_url,
        "token": real_token,
    }
    display_query_params = dict(real_query_params)
    display_query_params["token"] = display_token
    real_pair_uri = "tokenboard://pair?" + urlencode({k: v for k, v in real_query_params.items() if v})
    display_pair_uri = "tokenboard://pair?" + urlencode({k: v for k, v in display_query_params.items() if v})

    print(_color("1", "TokenBoard 一键配对信息"))
    print(f"  设备名称 : {payload['deviceName']}")
    print(f"  局域网   : {lan_url or '未开启（可用 tbcode config --lan on 打开）'}")
    print(f"  Tailscale: {ts_url or '未检测到（建议开 tailscale serve --bg http://127.0.0.1:8766）'}")
    print(f"  隧道域名 : {tunnel_url or '未配置（可用 tbcode config --tunnel-url https://... 写入）'}")

    show_qr = bool(getattr(args, "qr", False) or (not getattr(args, "no_qr", False) and (args.show_token or sys.stdout.isatty())))
    if show_qr:
        print()
        print(code_qr.render_terminal(real_pair_uri, ansi=sys.stdout.isatty()))
        print(_color("32", "  打开 iPhone「TokenBoard → Code → 扫码配对」或系统相机直接扫码"))

    print()
    print(_color("36", display_pair_uri))
    if lan_url:
        print(_color("33", "提示：局域网 HTTP 仅适合受信任的家庭/内网 Wi-Fi；在公共网络中请改用 Tailscale / HTTPS 隧道（可用 `tbcode config --lan off` 关闭局域网监听）。"))
    if not args.show_token:
        print(_color("33", "\n出于终端安全保护文本链接已打码 token；如需复制链接配对请运行："))
        print("  tbcode link --show-token")
    return 0


def _cmd_usage(args: argparse.Namespace) -> int:
    conf = _conf_dir()
    source = native_server.build_default_source(conf)
    snap = source.read()
    if args.json:
        print(json.dumps(snap, ensure_ascii=False, indent=2))
        return 0
    print(_color("1", "TokenBoard 本机用量概览"))
    accounts = snap.get("accounts") or []
    if accounts:
        print(_color("36", "\n[订阅额度]"))
        for acc in accounts:
            wins = ", ".join(
                f"{w.get('title')}: {round((1 - w['remaining']) * 100)}% 已用"
                for w in (acc.get("windows") or [])
                if isinstance(w.get("remaining"), (int, float)) and 0 <= w["remaining"] <= 1
            )
            print(f"  {acc.get('name')} ({acc.get('plan') or '订阅'}): {wins or '无窗口数据'}")
    balances = snap.get("balances") or []
    if balances:
        print(_color("36", "\n[积分与余额]"))
        for bal in balances:
            sym = bal.get("currencySymbol") or ""
            print(f"  {bal.get('name')}: {sym}{bal.get('value')} {bal.get('unit')} ({bal.get('caption')})")
    target_period = {"today": "今日", "week": "本周", "month": "本月"}.get(args.period, "今日")
    for block in snap.get("usage") or []:
        if block.get("period") != target_period:
            continue
        models = block.get("models") or []
        total_tok = sum(int(m.get("tokenCount") or 0) for m in models)
        print(_color("36", f"\n[{target_period}用量] 总计 {total_tok:,} Tokens"))
        for m in models[:15]:
            cost = f"${m['estimatedCostUSD']:.4f}" if m.get("estimatedCostUSD") is not None else "价格待填写"
            print(f"  {m.get('source', m.get('providerID')):<12} {m.get('name'):<30} {m.get('tokenCount'):>10,}  {cost}")
    return 0


def _cmd_sources(args: argparse.Namespace) -> int:
    conf = _conf_dir()
    store = BalanceSourceStore(conf)
    act = args.sources_action
    if act == "list":
        data = store.list_public()
        print(_color("1", "已配置余额与订阅来源"))
        for item in data.get("sources") or []:
            print(f"  [{item.get('id')}] {item.get('kind'):<16} {item.get('name')}  ({item.get('maskedSecret') or '本地'})")
        if data.get("detectedLocalProxy"):
            lp = data["detectedLocalProxy"]
            print(_color("32", f"  [自动探测本地反代] {lp.get('name')}: {lp.get('value')} {lp.get('unit')}"))
        return 0
    if act == "probe":
        if args.vpn_url:
            res = probe_source({"kind": "vpn_subscription", "url": args.vpn_url, "name": args.name or "订阅流量"})
        else:
            api_key = args.api_key or ""
            if not api_key and getattr(args, "api_key_stdin", False):
                api_key = sys.stdin.read().strip()
            res = probe_source({
                "kind": "api_balance",
                "baseUrl": args.base_url or "",
                "apiKey": api_key,
                "currency": args.currency or "AUTO",
                "balanceUrl": args.balance_url or "",
                "balancePath": args.balance_path or "",
            })
        print(json.dumps(res, ensure_ascii=False, indent=2))
        return 0 if res.get("ok") else 1
    if act == "add":
        payload = {"kind": args.kind, "name": args.name}
        if args.kind == "vpn_subscription":
            payload["url"] = args.vpn_url or ""
        elif args.kind == "api_balance":
            api_key = args.api_key or ""
            if not api_key and getattr(args, "api_key_stdin", False):
                api_key = sys.stdin.read().strip()
            payload.update({
                "baseUrl": args.base_url or "",
                "apiKey": api_key,
                "currency": args.currency or "AUTO",
                "balanceUrl": args.balance_url or "",
                "balancePath": args.balance_path or "",
            })
        saved = store.upsert(payload)
        print(json.dumps(saved, ensure_ascii=False, indent=2))
        return 0
    if act == "remove":
        updated = store.delete(args.source_id)
        print(json.dumps(updated, ensure_ascii=False, indent=2))
        return 0
    return 1


def _cmd_prices(args: argparse.Namespace) -> int:
    conf = _conf_dir()
    if args.prices_action == "sync":
        cat = RemotePriceCatalog(conf)
        res = cat.sync(force=True)
        if res.get("providers"):
            print(_color("32", f"官方价格同步完成：来源 {res.get('source')}，共 {res.get('modelCount')} 个模型，时间 {res.get('syncedAt')}"))
            return 0
        print(_color("33", "远端拉取失败，当前保留内置官方价格表与本地缓存。"))
        return 1
    return 1


def _cmd_service(args: argparse.Namespace) -> int:
    if args.service_action == "print-plist":
        exe = shutil.which("tbcode")
        script_path = _PKG_ROOT / "scripts" / "tbcode.py"
        if exe:
            prog_args = [exe, "serve"]
        elif script_path.is_file():
            prog_args = [sys.executable, str(script_path), "serve"]
        else:
            prog_args = [sys.executable, "-m", "tbcode.cli", "serve"]
        conf = _conf_dir()
        path_env = f"/opt/homebrew/bin:/usr/local/bin:{Path.home() / '.local/bin'}:/usr/bin:/bin:/usr/sbin:/sbin"
        items = "\n".join(f"    <string>{html.escape(arg)}</string>" for arg in prog_args)
        plist = f"""<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>{SERVICE_LABEL}</string>
  <key>ProgramArguments</key>
  <array>
{items}
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>ProcessType</key>
  <string>Background</string>
  <key>Nice</key>
  <integer>10</integer>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PYTHONDONTWRITEBYTECODE</key>
    <string>1</string>
    <key>PYTHONPATH</key>
    <string>{html.escape(str(_PKG_ROOT))}</string>
    <key>PATH</key>
    <string>{html.escape(path_env)}</string>
    <key>TOKENBOARD_CONFIG_DIR</key>
    <string>{html.escape(str(conf))}</string>
  </dict>
  <key>StandardOutPath</key>
  <string>{html.escape(str(HOME / "Library/Logs/TokenBoard/agent.out.log"))}</string>
  <key>StandardErrorPath</key>
  <string>{html.escape(str(HOME / "Library/Logs/TokenBoard/agent.err.log"))}</string>
</dict>
</plist>"""
        print(plist)
        step1 = (
            f'mkdir -p ~/Library/Logs/TokenBoard ~/.local/bin && ln -sf "{script_path}" ~/.local/bin/tbcode'
            if script_path.is_file()
            else "mkdir -p ~/Library/Logs/TokenBoard ~/.local/bin"
        )
        print(
            f'\n# 免 pip / PEP 668 安装并切换后台服务（复制到终端运行）：\n'
            f'# 1) {step1}\n'
            f'# 2) 保存上方 plist 到 ~/Library/LaunchAgents/{SERVICE_LABEL}.plist\n'
            f'# 3) launchctl bootstrap "gui/$(id -u)" "$HOME/Library/LaunchAgents/{SERVICE_LABEL}.plist"',
            file=sys.stderr,
        )
        return 0
    return 1


def _cmd_ls(args: argparse.Namespace) -> int:
    client = _make_client()
    params = []
    if args.cwd:
        params.append(urlencode({"cwd": args.cwd}))
    qs = ("?" + "&".join(params)) if params else ""
    data = client.request_json("GET", f"/api/v1/code/sessions{qs}")
    sessions = data.get("sessions", [])
    if args.running:
        sessions = [s for s in sessions if s.get("running") or s.get("awaitingApproval")]
    if not sessions:
        print("暂无符合条件的 Code 会话。")
        return 0
    for s in sessions[:40]:
        sid = s["id"][:8]
        flags: list[str] = []
        if s.get("running"):
            flags.append(_color("32", "RUN"))
        if s.get("awaitingApproval"):
            flags.append(_color("33", "APPROVAL"))
        if s.get("activeClients", 0) > 0:
            kinds = "+".join(s.get("clientKinds") or [])
            flags.append(_color("36", f"SYNC({kinds})"))
        status_txt = f" [{' '.join(flags)}]" if flags else ""
        branch = f" ({s['gitBranch']})" if s.get("gitBranch") else ""
        print(f"{_color('1', sid)}  {s.get('projectName')}{branch}  {s.get('title')}{status_txt}")
    return 0


def _resolve_session_id(client: DaemonClient, target: str | None) -> str:
    data = client.request_json("GET", "/api/v1/code/sessions")
    sessions = data.get("sessions", [])
    if not sessions:
        raise RuntimeError("没有任何 Code 会话，可先运行 `tbcode new .` 创建。")
    if not target or target == "--last":
        return sessions[0]["id"]
    exact = [s for s in sessions if s["id"] == target]
    if exact:
        return exact[0]["id"]
    prefix = [s for s in sessions if s["id"].startswith(target)]
    if len(prefix) == 1:
        return prefix[0]["id"]
    if len(prefix) > 1:
        raise RuntimeError(f"前缀 {target} 匹配到多个会话，请多输几位 ID。")
    raise RuntimeError(f"未找到会话：{target}")


def _interactive_attach(client: DaemonClient, session_id: str) -> int:
    quoted_sid = quote(session_id, safe="")
    detail = client.request_json("GET", f"/api/v1/code/sessions/{quoted_sid}?withResources=1")
    sess = detail["session"]
    latest_seq = int(detail.get("latestSeq") or 0)

    print(_color("1;36", f"=== 已附着：{sess['title']} ({sess['id'][:8]}) ==="))
    print(f"目录: {sess['cwd']}  模型: {sess.get('model') or '-'}  思考: {sess.get('thinkingLevel') or '-'}")
    print(_color("2", "提示: 输入消息发送，/diff 看变更，/model 切换模型，/thinking 调思考，Ctrl+C 中断，/quit 退出\n"))

    for item in detail.get("timeline", [])[-12:]:
        role = item.get("role")
        if role == "user":
            print(_color("1;34", f"[历史] > {item.get('text', '')}"))
        elif role == "assistant":
            if item.get("text"):
                print(item["text"])
        elif role == "tool":
            tc = item.get("toolCall") or {}
            print(_color("2", f"  [工具 {tc.get('name')}] {tc.get('summary')} ({tc.get('status')})"))

    state = {
        "running": bool(sess.get("running")),
        "seq": latest_seq,
        "stop": False,
        "pending_approvals": list(detail.get("pendingApprovals") or []),
        "printed_asst_header": False,
    }
    state_lock = threading.Lock()
    print_lock = threading.Lock()

    def _safe_print(msg: str, *, end: str = "\n") -> None:
        with print_lock:
            print(msg, end=end, flush=True)

    for req in state["pending_approvals"]:
        _safe_print(_color("1;33", f"\n[待审批 {req['id'][:6]}] {req['title']}: {req.get('message', '')}"))
        if req.get("options"):
            for idx, opt in enumerate(req["options"], 1):
                _safe_print(f"  {idx}. {opt}")
        _safe_print(_color("33", "请直接输入 y/n（或选项序号/文本）处理，按回车跳过："))

    def sse_worker() -> None:
        while not state["stop"]:
            try:
                with client.open_sse(f"/api/v1/code/sessions/{quoted_sid}/events?afterSeq={state['seq']}&client=cli") as resp:
                    for raw in resp:
                        if state["stop"]:
                            break
                        line = raw.decode("utf-8", errors="replace").rstrip("\r\n")
                        if not line.startswith("data:"):
                            continue
                        payload_raw = line[5:].strip()
                        if not payload_raw:
                            continue
                        evt = json.loads(payload_raw)
                        etype = evt.get("type")
                        if etype == "heartbeat":
                            continue
                        seq = evt.get("seq")
                        if isinstance(seq, int):
                            state["seq"] = max(state["seq"], seq)
                        data = evt.get("data") or {}
                        src = evt.get("sourceClient") or "pi"
                        if etype == "user_message":
                            tag = "[iPhone]" if src == "ios" else "[Mac]"
                            _safe_print(_color("1;34", f"\n{tag} > {data.get('text', '')}"))
                        elif etype == "assistant_start":
                            state["printed_asst_header"] = True
                            _safe_print(_color("35", "\nCode / Pi: "), end="")
                        elif etype == "thinking_delta":
                            if state.get("show_thinking"):
                                _safe_print(_color("2", data.get("delta", "")), end="")
                        elif etype == "text_delta":
                            if not state["printed_asst_header"]:
                                state["printed_asst_header"] = True
                                _safe_print(_color("35", "\nCode / Pi: "), end="")
                            _safe_print(data.get("delta", ""), end="")
                        elif etype == "assistant_done":
                            if state["printed_asst_header"]:
                                _safe_print("")
                                state["printed_asst_header"] = False
                        elif etype == "tool_update":
                            tc = data.get("toolCall") or {}
                            st = tc.get("status")
                            if st == "running":
                                _safe_print(_color("2", f"\n  [执行 {tc.get('name')}] {tc.get('summary')}"))
                            else:
                                color_code = "31" if st == "error" else "32"
                                _safe_print(_color(color_code, f"  [完成 {tc.get('name')}] {tc.get('summary')} ({st})"))
                                diff = tc.get("diff") or {}
                                if diff.get("text"):
                                    _print_diff(diff["text"])
                        elif etype == "approval_request":
                            req = data.get("request") or {}
                            with state_lock:
                                state["pending_approvals"].append(req)
                            _safe_print(_color("1;33", f"\n[待审批 {req.get('id', '')[:6]}] {req.get('title')}: {req.get('message', '')}"))
                            for idx, opt in enumerate(req.get("options") or [], 1):
                                _safe_print(f"  {idx}. {opt}")
                            _safe_print(_color("33", "请输入 y / n（或选项序号）确认："))
                        elif etype == "approval_resolved":
                            rid = data.get("requestId")
                            with state_lock:
                                state["pending_approvals"] = [r for r in state["pending_approvals"] if r.get("id") != rid]
                            by = "iPhone" if data.get("resolvedBy") == "ios" else data.get("resolvedBy")
                            _safe_print(_color("32", f"\n[审批已由 {by} 处理完成]"))
                        elif etype == "status_changed":
                            state["running"] = bool(data.get("running"))
                        elif etype == "clients_changed":
                            kinds = "+".join(data.get("clientKinds") or [])
                            _safe_print(_color("2", f"\n[同步状态] 在线端：{data.get('activeClients', 0)} ({kinds or 'none'})"))
            except Exception as exc:
                if not state["stop"]:
                    _safe_print(_color("33", f"\n[连接波动，2s 后重连：{exc}]"))
                    threading.Event().wait(2.0)

    t = threading.Thread(target=sse_worker, name="tbcode-sse", daemon=True)
    t.start()

    input_q: queue.Queue[str | None] = queue.Queue()

    def stdin_loop() -> None:
        while not state["stop"]:
            try:
                line = sys.stdin.readline()
            except Exception:
                input_q.put(None)
                return
            if line == "":
                input_q.put(None)
                return
            input_q.put(line.rstrip("\r\n"))

    stdin_thread = threading.Thread(target=stdin_loop, name="tbcode-stdin", daemon=True)
    stdin_thread.start()

    prev_sigint = signal.getsignal(signal.SIGINT)
    abort_pending = threading.Event()

    def handle_sigint(_sig, _frame) -> None:
        if state["running"] and not abort_pending.is_set():
            abort_pending.set()
            return
        state["stop"] = True
        input_q.put(None)

    signal.signal(signal.SIGINT, handle_sigint)
    try:
        while not state["stop"]:
            if abort_pending.is_set():
                abort_pending.clear()
                try:
                    client.request_json("POST", f"/api/v1/code/sessions/{quoted_sid}/abort", {"client": "cli"})
                    _safe_print(_color("33", "\n[已发送中断信号]"))
                except Exception as exc:
                    _safe_print(_color("31", f"\n[发送中断信号失败：{exc}]"))
            try:
                line = input_q.get(timeout=0.2)
            except queue.Empty:
                continue
            if line is None:
                break
            text = line.strip()
            if not text:
                continue
            if text in ("/quit", "/exit", "/q"):
                break
            if text == "/abort":
                client.request_json("POST", f"/api/v1/code/sessions/{quoted_sid}/abort", {"client": "cli"})
                continue
            if text == "/diff":
                diff_data = client.request_json("GET", f"/api/v1/code/sessions/{quoted_sid}/diff")
                _print_diff(diff_data.get("diffText") or "")
                continue
            if text.startswith("/model "):
                client.request_json("PATCH", f"/api/v1/code/sessions/{quoted_sid}/config", {"model": text[7:].strip(), "client": "cli"})
                continue
            if text.startswith("/thinking "):
                client.request_json("PATCH", f"/api/v1/code/sessions/{quoted_sid}/config", {"thinkingLevel": text[10:].strip(), "client": "cli"})
                continue

            with state_lock:
                pending = state["pending_approvals"][0] if state["pending_approvals"] else None
            if pending is not None:
                method = pending.get("method")
                decision: dict | None = None
                lower = text.lower()
                if method == "confirm" and lower in ("y", "yes", "ok", "1", "允许"):
                    decision = {"confirmed": True}
                elif method == "confirm" and lower in ("n", "no", "0", "拒绝", "cancel"):
                    decision = {"confirmed": False}
                elif method == "select":
                    opts = pending.get("options") or []
                    if text.isdigit() and 1 <= int(text) <= len(opts):
                        decision = {"value": opts[int(text) - 1]}
                    elif text in opts:
                        decision = {"value": text}
                elif method in ("input", "editor"):
                    decision = {"value": text}
                if decision is not None:
                    client.request_json(
                        "POST",
                        f"/api/v1/code/sessions/{quoted_sid}/approvals/{quote(str(pending['id']), safe='')}",
                        {"client": "cli", **decision},
                    )
                    continue

            client.request_json(
                "POST",
                f"/api/v1/code/sessions/{quoted_sid}/messages",
                {"text": text, "mode": "steer" if state["running"] else "prompt", "client": "cli"},
            )
    finally:
        state["stop"] = True
        signal.signal(signal.SIGINT, prev_sigint)
    print("\n已脱离终端附着（后台会话仍在 Mac 守护中保留）。")
    return 0


def _cmd_attach(args: argparse.Namespace) -> int:
    client = _make_client()
    sid = _resolve_session_id(client, "--last" if args.last else args.session_id)
    return _interactive_attach(client, sid)


def _cmd_new(args: argparse.Namespace) -> int:
    client = _make_client()
    cwd = os.path.abspath(os.path.expanduser(args.cwd or os.getcwd()))
    prompt = " ".join(args.prompt).strip() if args.prompt else None
    detail = client.request_json(
        "POST",
        "/api/v1/code/sessions",
        {
            "cwd": cwd,
            "engine": "pi",
            "model": args.model,
            "thinkingLevel": args.thinking,
            "title": args.title,
            "prompt": prompt,
            "client": "cli",
        },
        timeout=20.0,
    )
    sid = detail["session"]["id"]
    return _interactive_attach(client, sid)


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(prog="tbcode", description="TokenBoard 零 GUI 本地守护与代码伴侣命令行")
    p.add_argument("--version", action="version", version=f"%(prog)s {__version__}")
    sub = p.add_subparsers(dest="command", required=True)

    init_p = sub.add_parser("init", help="初始化配置、生成访问令牌并探测本机已安装 Agent")
    init_p.set_defaults(func=_cmd_init)

    serve_p = sub.add_parser("serve", help="前台启动 TokenBoard 本地守护服务")
    serve_p.add_argument("--host", help="覆盖监听地址（默认读取 code-config.json）")
    serve_p.add_argument("--port", type=int, help="覆盖监听端口（默认 8766）")
    serve_p.set_defaults(func=_cmd_serve)

    for cname in ("setup", "config"):
        c = sub.add_parser(cname, help="配置局域网 / Tailscale / 自定义隧道通道")
        c.add_argument("--lan", choices=["on", "off"], help="开启或关闭 0.0.0.0 局域网监听")
        c.add_argument("--mode", choices=["auto", "lan", "tailscale", "tunnel"], help="默认选路策略")
        c.add_argument("--tailscale-url", help="手动覆盖 Tailscale 地址")
        c.add_argument("--tunnel-url", help="写入自定义公网隧道域名（如 Cloudflare Tunnel）")
        c.add_argument("--device-name", help="设备显示名称")
        c.set_defaults(func=_cmd_config)

    pair = sub.add_parser("link", aliases=["pair"], help="初始化连接并生成 iPhone 配对二维码与链接")
    pair.add_argument("--show-token", action="store_true", help="输出明文 Bearer Token 以便复制链接导入")
    pair.add_argument("--qr", action="store_true", help="强制在终端输出配对二维码（即使处于管道/非 TTY）")
    pair.add_argument("--no-qr", action="store_true", help="仅打印配对信息与链接，不输出终端二维码")
    pair.add_argument("--json", action="store_true", help="以 JSON 格式输出")
    pair.set_defaults(func=_cmd_pair)

    usage_p = sub.add_parser("usage", help="直接读取本机 CLI 用量与额度摘要")
    usage_p.add_argument("--period", choices=["today", "week", "month"], default="today", help="汇总周期")
    usage_p.add_argument("--json", action="store_true", help="以 JSON 格式输出完整快照")
    usage_p.set_defaults(func=_cmd_usage)

    src_p = sub.add_parser("sources", help="管理 API 余额、机场订阅与本地反代来源")
    src_sub = src_p.add_subparsers(dest="sources_action", required=True)
    src_list = src_sub.add_parser("list", help="列出已配置的余额来源")
    src_list.set_defaults(func=_cmd_sources)

    src_probe = src_sub.add_parser("probe", help="自动探测 API 余额端点或 VPN 订阅流量")
    src_probe.add_argument("--base-url", help="API Base URL")
    src_probe.add_argument("--api-key", help="API Key / 用户访问令牌")
    src_probe.add_argument("--api-key-stdin", action="store_true", help="从标准输入读取 API Key / 访问令牌（避免出现在进程命令行中）")
    src_probe.add_argument("--currency", choices=["AUTO", "USD", "CNY", "EUR", "GBP"], default="AUTO")
    src_probe.add_argument("--balance-url", help="可选自定义子路径")
    src_probe.add_argument("--balance-path", help="可选自定义 JSON 点分路径")
    src_probe.add_argument("--vpn-url", help="HTTPS / clash:// 订阅链接")
    src_probe.add_argument("--name", help="可选显示名称")
    src_probe.set_defaults(func=_cmd_sources)

    src_add = src_sub.add_parser("add", help="保存余额或订阅来源")
    src_add.add_argument("--kind", choices=["api_balance", "vpn_subscription"], required=True)
    src_add.add_argument("--name", required=True)
    src_add.add_argument("--base-url")
    src_add.add_argument("--api-key")
    src_add.add_argument("--api-key-stdin", action="store_true", help="从标准输入读取 API Key / 访问令牌（避免出现在进程命令行中）")
    src_add.add_argument("--currency", choices=["AUTO", "USD", "CNY", "EUR", "GBP"], default="AUTO")
    src_add.add_argument("--balance-url")
    src_add.add_argument("--balance-path")
    src_add.add_argument("--vpn-url")
    src_add.set_defaults(func=_cmd_sources)

    src_rm = src_sub.add_parser("remove", help="删除指定 ID 来源")
    src_rm.add_argument("source_id")
    src_rm.set_defaults(func=_cmd_sources)

    prc_p = sub.add_parser("prices", help="模型价格管理")
    prc_sub = prc_p.add_subparsers(dest="prices_action", required=True)
    prc_sync = prc_sub.add_parser("sync", help="立即从远端拉取最新官方模型价格表")
    prc_sync.set_defaults(func=_cmd_prices)

    svc_p = sub.add_parser("service", help="生成后台服务配置")
    svc_sub = svc_p.add_subparsers(dest="service_action", required=True)
    svc_plist = svc_sub.add_parser("print-plist", help="打印通用 LaunchAgent plist（local.tokenboard.agent）")
    svc_plist.set_defaults(func=_cmd_service)

    ls = sub.add_parser("ls", help="列出近期 Code 会话")
    ls.add_argument("--cwd", help="按目录过滤")
    ls.add_argument("--running", action="store_true", help="仅看运行中或待审批会话")
    ls.set_defaults(func=_cmd_ls)

    new_p = sub.add_parser("new", help="在指定目录新建并与手机同屏同步的 Code 会话")
    new_p.add_argument("cwd", nargs="?", help="工作目录（默认当前目录）")
    new_p.add_argument("--model", help="指定 provider/model")
    new_p.add_argument("--thinking", help="思考档位")
    new_p.add_argument("--title", help="会话标题")
    new_p.add_argument("prompt", nargs="*", help="可选首条指令")
    new_p.set_defaults(func=_cmd_new)

    att = sub.add_parser("attach", help="实时同屏附着到已有或手机发起的会话")
    att.add_argument("session_id", nargs="?", help="会话 ID 或前缀")
    att.add_argument("--last", action="store_true", help="直接连接最新会话")
    att.set_defaults(func=_cmd_attach)

    return p


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        return int(args.func(args))
    except Exception as exc:
        print(_color("31", f"错误：{exc}"), file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
