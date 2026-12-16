"""Standalone zero-GUI Mac companion CLI for TokenBoard (`tbcode`)."""

from __future__ import annotations

import argparse
import html
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import urllib.error
from urllib.parse import urlencode
import urllib.request

_PKG_ROOT = Path(__file__).resolve().parent.parent
_BACKEND_DIR = _PKG_ROOT / "backend"
if _BACKEND_DIR.is_dir() and str(_BACKEND_DIR) not in sys.path:
    sys.path.insert(0, str(_BACKEND_DIR))

from balance_sources import BalanceSourceStore, probe_source  # noqa: E402
from daemon_config import DaemonConfigStore, detect_lan_hostname, detect_lan_ipv4, detect_tailscale_info  # noqa: E402
import native_server  # noqa: E402
import pair_qr  # noqa: E402
from remote_prices import RemotePriceCatalog  # noqa: E402
import t3_pairing  # noqa: E402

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
    ]
    return checks


def _cmd_init(_args: argparse.Namespace) -> int:
    conf = _conf_dir()
    conf.mkdir(parents=True, exist_ok=True, mode=0o700)
    token = native_server.ensure_api_token(conf)
    cfg_store = DaemonConfigStore()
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
    store = DaemonConfigStore()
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
    if args.t3_tunnel_url is not None:
        updates["t3TunnelUrl"] = args.t3_tunnel_url.strip().rstrip("/")
    if args.t3_port is not None:
        updates["t3Port"] = args.t3_port

    cfg = store.save(updates) if updates else store.load()
    port = int(cfg.get("port") or 8766)
    lan_ip = detect_lan_ipv4()
    lan_host = detect_lan_hostname()
    ts_info = detect_tailscale_info(port)

    print(_color("1", "TokenBoard 守护配置"))
    print(f"  配置文件: {store.path}")
    print(f"  设备名称: {cfg.get('deviceName')}")
    print(f"  监听地址: {'0.0.0.0' if cfg.get('lanEnabled') else '127.0.0.1'}:{port}")
    print(f"  选路策略: {cfg.get('connectionMode')}")
    print(f"  局域网 IP: {lan_ip or '未检测到'}")
    print(f"  局域网域名: {f'http://{lan_host}:{port}' if lan_host else '未检测到'}")
    print(
        f"  Tailscale: {'已连接 ' + (ts_info.get('suggestedUrl') or ts_info.get('ip') or '') if ts_info.get('online') else '未连接/未启用'}"
    )
    print(f"  自定义隧道: {cfg.get('tunnelUrl') or '未配置'}")
    t3 = t3_pairing.status()
    t3_state = "未检测到" if not t3.get("installed") else ("运行中" if t3.get("running") else "未运行")
    print(f"  T3 Code   : {t3_state}（端口 {t3.get('port')}，{len(t3.get('routes') or [])} 条线路）")
    if t3.get("routes"):
        for route in t3["routes"]:
            print(f"              {route}")
    print(f"  T3 隧道   : {cfg.get('t3TunnelUrl') or '自动读取 ~/.cloudflared/config.yml'}")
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
    store = DaemonConfigStore()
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
    if isinstance(persisted, dict) and "lanEnabled" not in persisted:
        cfg = store.save({"lanEnabled": True})
    port = int(cfg.get("port") or 8766)
    lan_ip = detect_lan_ipv4()
    lan_host = detect_lan_hostname()
    ts_info = detect_tailscale_info(port)

    lan_url = f"http://{lan_ip}:{port}" if (cfg.get("lanEnabled") and lan_ip) else ""
    lan_host_url = f"http://{lan_host}:{port}" if (cfg.get("lanEnabled") and lan_host) else ""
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
        "lanHostUrl": lan_host_url,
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
        "lanHost": lan_host_url,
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
    if lan_host_url:
        print(f"  局域网域名: {lan_host_url}")
    print(f"  Tailscale: {ts_url or '未检测到（建议开 tailscale serve --bg http://127.0.0.1:8766）'}")
    print(f"  隧道域名 : {tunnel_url or '未配置（可用 tbcode config --tunnel-url https://... 写入）'}")
    t3 = t3_pairing.status()
    if t3.get("running"):
        print(f"  T3 Code  : 已运行，扫码后 App 自动配对（{len(t3.get('routes') or [])} 条线路：{'、'.join(t3.get('routes') or [])}）")
    elif t3.get("installed"):
        if t3.get("canLaunch"):
            print("  T3 Code  : 已安装但未运行（已支持在手机端一键启动 T3）")
        else:
            print("  T3 Code  : 已安装但未运行，扫码后仅连接 TokenBoard 网关")
    else:
        print("  T3 Code  : 未检测到，扫码后仅连接 TokenBoard 网关")

    # macOS 首次配对前置检查：图形会话服务注册与 Gatekeeper 隔离标记
    if sys.platform == "darwin":
        if t3.get("quarantined") and t3.get("appPath"):
            print(_color("33", f"  权限提示 : 检测到 T3 带有 macOS 首次打开隔离标记，远程启动可能被拦截；建议先打开一次 T3 或执行："))
            print(f'             xattr -dr com.apple.quarantine "{t3["appPath"]}"')
        try:
            uid = os.getuid()
            probe = subprocess.run(
                ["/bin/launchctl", "print", f"gui/{uid}/{SERVICE_LABEL}"],
                capture_output=True,
                text=True,
                timeout=1.5,
            )
            if probe.returncode != 0:
                print(_color("33", "  后台服务 : 尚未注册到当前图形会话，建议执行 `tbcode service install` 以支持后台常驻与远程启动 T3"))
        except (OSError, subprocess.SubprocessError):
            pass

    show_qr = bool(getattr(args, "qr", False) or (not getattr(args, "no_qr", False) and (args.show_token or sys.stdout.isatty())))
    if show_qr:
        print()
        print(pair_qr.render_terminal(real_pair_uri, ansi=sys.stdout.isatty()))
        print(_color("32", "  打开 iPhone「TokenBoard → 扫码配对 Mac」或系统相机直接扫码"))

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


def _render_service_plist() -> tuple[str, Path]:
    exe = shutil.which("tbcode")
    script_path = _PKG_ROOT / "scripts" / "tbcode.py"
    local_bin = Path.home() / ".local/bin/tbcode"
    if exe:
        prog_args = [exe, "serve"]
    elif local_bin.is_file() and os.access(local_bin, os.X_OK):
        prog_args = [str(local_bin), "serve"]
    elif script_path.is_file():
        prog_args = [sys.executable, str(script_path), "serve"]
    else:
        prog_args = [sys.executable, "-m", "tbcode.cli", "serve"]
    conf = _conf_dir()
    path_env = (
        f"/opt/homebrew/bin:/usr/local/bin:{Path.home() / '.local/bin'}:"
        f"{Path.home() / '.t3/bin'}:/usr/bin:/bin:/usr/sbin:/sbin"
    )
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
    return plist, script_path


def _cmd_service(args: argparse.Namespace) -> int:
    if args.service_action == "print-plist":
        plist, script_path = _render_service_plist()
        print(plist)
        step1 = (
            f'mkdir -p ~/Library/Logs/TokenBoard ~/.local/bin && ln -sf "{script_path}" ~/.local/bin/tbcode'
            if script_path.is_file()
            else "mkdir -p ~/Library/Logs/TokenBoard ~/.local/bin"
        )
        print(
            f'\n# 免 pip / PEP 668 安装并切换后台服务（复制到终端运行，或直接运行 tbcode service install）：\n'
            f'# 1) {step1}\n'
            f'# 2) 保存上方 plist 到 ~/Library/LaunchAgents/{SERVICE_LABEL}.plist\n'
            f'# 3) launchctl bootstrap "gui/$(id -u)" "$HOME/Library/LaunchAgents/{SERVICE_LABEL}.plist"',
            file=sys.stderr,
        )
        return 0
    if args.service_action == "install":
        if sys.platform != "darwin":
            print(_color("31", "仅 macOS 支持 LaunchAgent 安装。"), file=sys.stderr)
            return 1
        logs_dir = HOME / "Library/Logs/TokenBoard"
        agents_dir = HOME / "Library/LaunchAgents"
        local_bin_dir = HOME / ".local/bin"
        logs_dir.mkdir(parents=True, exist_ok=True)
        agents_dir.mkdir(parents=True, exist_ok=True)
        local_bin_dir.mkdir(parents=True, exist_ok=True)
        script_path = _PKG_ROOT / "scripts" / "tbcode.py"
        tbcode_link = local_bin_dir / "tbcode"
        if script_path.is_file() and not tbcode_link.exists():
            tbcode_link.symlink_to(script_path)
        plist, _ = _render_service_plist()
        plist_path = agents_dir / f"{SERVICE_LABEL}.plist"
        plist_path.write_text(plist + "\n", encoding="utf-8")
        uid = os.getuid()
        domain = f"gui/{uid}"
        subprocess.run(["/bin/launchctl", "bootout", f"{domain}/{SERVICE_LABEL}"], capture_output=True)
        boot = subprocess.run(
            ["/bin/launchctl", "bootstrap", domain, str(plist_path)],
            capture_output=True,
            text=True,
        )
        if boot.returncode != 0:
            detail = (boot.stderr or boot.stdout or "").strip()
            print(_color("31", f"注册 LaunchAgent 失败：{detail}"), file=sys.stderr)
            return 1
        subprocess.run(["/bin/launchctl", "kickstart", "-k", f"{domain}/{SERVICE_LABEL}"], capture_output=True)
        print(_color("32", f"已安装并启动后台服务：{SERVICE_LABEL}（{domain}）"))
        print(f"  plist : {plist_path}")
        print(f"  logs  : {logs_dir}")
        t3 = t3_pairing.status()
        if t3.get("quarantined") and t3.get("appPath"):
            print(_color("33", f'提示：T3 应用带有隔离标记，建议执行 xattr -dr com.apple.quarantine "{t3["appPath"]}"'))
        return 0
    return 1


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(prog="tbcode", description="TokenBoard 零 GUI 本地守护命令行（用量与 Chat）")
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
        c.add_argument("--t3-tunnel-url", help="T3 Code 的公网隧道域名（默认读取 Cloudflare 配置中指向 3773 的域名）")
        c.add_argument("--t3-port", type=int, help="T3 Code 监听端口（默认 3773）")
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
    svc_install = svc_sub.add_parser("install", help="写入 LaunchAgent plist 并在当前图形会话注册后台服务")
    svc_install.set_defaults(func=_cmd_service)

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
