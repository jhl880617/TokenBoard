"""Direct native quota and local proxy status collectors (100% official CLI & local logs; zero credential scraping or private API calls)."""
from __future__ import annotations

import json
import math
import os
import re
import select
import shutil
import subprocess
from concurrent.futures import ThreadPoolExecutor
import threading
import time
from datetime import datetime, timezone
from pathlib import Path


def _finite(value) -> bool:
    return isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value)


def iso_timestamp(value) -> str | None:
    try:
        if isinstance(value, str):
            when = datetime.fromisoformat(value.replace("Z", "+00:00"))
            if when.tzinfo is None:
                return None
        elif _finite(value):
            ts = float(value) / 1000.0 if float(value) > 10**11 else float(value)
            when = datetime.fromtimestamp(ts, timezone.utc)
        else:
            return None
        if not 2002 <= when.year <= 2100:
            return None
        return when.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    except (ValueError, OverflowError, OSError):
        return None


def _epoch_value(value) -> float | None:
    if _finite(value):
        return float(value) / 1000.0 if float(value) > 10**11 else float(value)
    if isinstance(value, str):
        try:
            when = datetime.fromisoformat(value.replace("Z", "+00:00"))
            return when.timestamp() if when.tzinfo else None
        except ValueError:
            return None
    return None


def _deep_find(obj, keys: tuple[str, ...]):
    """在任意层级的 JSON 里找指定键（大小写不敏感），返回第一个非空值。"""
    wanted = {k.casefold() for k in keys}
    if isinstance(obj, dict):
        for key, value in obj.items():
            if str(key).casefold() in wanted and isinstance(value, (str, int, float)) and not isinstance(value, bool):
                if isinstance(value, str) and not value.strip():
                    continue
                return value
        for value in obj.values():
            if isinstance(value, (dict, list)):
                found = _deep_find(value, keys)
                if found is not None:
                    return found
    elif isinstance(obj, list):
        for item in obj:
            found = _deep_find(item, keys)
            if found is not None:
                return found
    return None


def _fraction(value) -> float | None:
    """把 0.28 / 28 / "28%" 统一成 0…1 的使用比例。"""
    if isinstance(value, str):
        value = value.strip().rstrip("%")
        try:
            value = float(value)
        except ValueError:
            return None
    if not _finite(value):
        return None
    num = float(value)
    if num < 0:
        return None
    if num <= 1.0:
        return num
    if num <= 100.0:
        return num / 100.0
    return None


def _clean_plan(raw_plan, *, provider_name: str) -> str:
    if not isinstance(raw_plan, str):
        return ""
    plan = raw_plan.strip()
    if not plan or plan.casefold() == provider_name.casefold():
        return ""
    return plan


def _window_kind_from_mins(mins) -> tuple[str, str]:
    try:
        m = int(mins)
    except (TypeError, ValueError):
        return "quota", "额度"
    if m <= 360:
        return "fiveHour", "5 小时额度"
    if m <= 1500:
        return "daily", "今日额度"
    if m <= 10080:
        return "weekly", "本周额度"
    return "monthly", "本月额度"


def _format_plan(raw_plan) -> str:
    raw = str(raw_plan or "").strip()
    if not raw:
        return ""
    mapping = {
        "plus": "Plus",
        "pro": "Pro",
        "team": "Team",
        "enterprise": "Enterprise",
        "free": "Free",
    }
    return mapping.get(raw.casefold(), raw.title() if raw.islower() else raw)


# ---------------------------------------------------------------- 缓存与状态卡

_CLI_CACHE: dict[str, tuple[float, dict | None]] = {}
_LAST_GOOD_ACCOUNTS: dict[str, dict] = {}
_ISSUE_CACHE_TTL = 30.0


def _cache_ttl() -> float:
    try:
        return max(0.0, float(os.environ.get("TOKENBOARD_QUOTA_TTL", "90")))
    except ValueError:
        return 90.0


def _cached(key: str) -> tuple[bool, dict | None]:
    hit = _CLI_CACHE.get(key)
    if hit is None:
        return False, None
    stamp, value = hit
    ttl = _ISSUE_CACHE_TTL if (value is None or not value.get("windows")) else _cache_ttl()
    if time.monotonic() - stamp < ttl:
        return True, (dict(value) if value is not None else None)
    return False, None


def _store(key: str, value: dict | None) -> dict | None:
    copied = dict(value) if value is not None else None
    _CLI_CACHE[key] = (time.monotonic(), copied)
    if copied is not None and copied.get("windows"):
        _LAST_GOOD_ACCOUNTS[key] = copied
    return value


def _last_good(key: str) -> dict | None:
    hit = _LAST_GOOD_ACCOUNTS.get(key)
    return dict(hit) if hit is not None else None


def _account_issue(
    account_id: str,
    name: str,
    plan: str = "",
    *,
    status_code: str | None = None,
    status_message: str | None = None,
) -> dict:
    account = {
        "id": account_id,
        "name": name,
        "plan": plan,
        "symbol": "circle",
        "observedAt": iso_timestamp(time.time()),
        "windows": [],
    }
    if status_code:
        account["statusCode"] = status_code
    if status_message:
        account["statusMessage"] = status_message
    return account


# ---------------------------------------------------------------- Codex（官方 CLI app-server + 本地 sessions）

def _normalize_codex_rate_limits(
    rate_limits: dict,
    *,
    reset_credits: int | None = None,
    observed_at: str | None = None,
) -> dict | None:
    if not isinstance(rate_limits, dict):
        return None
    windows = []
    for idx, key in enumerate(("primary", "secondary")):
        win = rate_limits.get(key)
        if not isinstance(win, dict):
            continue
        used = win.get("usedPercent")
        if used is None:
            used = win.get("used_percent")
        if not _finite(used):
            continue
        mins = win.get("windowDurationMins")
        if mins is None:
            mins = win.get("window_minutes")
        if mins is None and _finite(win.get("limit_window_seconds")):
            mins = float(win["limit_window_seconds"]) / 60.0
        kind, title = _window_kind_from_mins(mins)
        reset_raw = win.get("resetsAt")
        if reset_raw is None:
            reset_raw = win.get("resets_at")
        if reset_raw is None:
            reset_raw = win.get("reset_at")
        reset_at = iso_timestamp(reset_raw)
        remaining = max(0.0, min(1.0, 1.0 - float(used) / 100.0))
        windows.append({
            "id": f"{kind}-{idx}",
            "kind": kind,
            "title": title,
            "remaining": remaining,
            "resetDescription": "重置时间暂不可用",
            "resetAt": reset_at,
        })
    if not windows:
        return None
    plan = _format_plan(rate_limits.get("planType") or rate_limits.get("plan_type"))
    account = {
        "id": "codex",
        "name": "Codex",
        "plan": plan,
        "symbol": "circle",
        "windows": windows,
        "observedAt": observed_at or iso_timestamp(time.time()),
    }
    if reset_credits is not None:
        account["resetCredits"] = reset_credits
    return account


def _codex_app_server_rate_limits(codex_cli: str, timeout: int = 8) -> tuple[dict | None, int | None]:
    """调用官方 `codex app-server --stdio` 公开 RPC 读取额度，不触碰本地凭据文件或网页私有端点。"""
    process = None
    try:
        process = subprocess.Popen(
            [codex_cli, "app-server", "--stdio"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            bufsize=0,
        )
        messages = [
            {"id": 1, "method": "initialize", "params": {"clientInfo": {"name": "tokenboard", "version": "1.0"}}},
            {"method": "initialized", "params": {}},
            {"id": 2, "method": "account/rateLimits/read", "params": {"excludeResetCreditDetails": True}},
        ]
        payload = "".join(json.dumps(msg, separators=(",", ":")) + "\n" for msg in messages).encode("utf-8")
        assert process.stdin is not None and process.stdout is not None
        process.stdin.write(payload)
        process.stdin.flush()
        fd = process.stdout.fileno()
        buf = b""
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            ready, _, _ = select.select([fd], [], [], max(0.0, deadline - time.monotonic()))
            if not ready:
                break
            chunk = os.read(fd, 4096)
            if not chunk:
                break
            buf += chunk
            while b"\n" in buf:
                raw_line, buf = buf.split(b"\n", 1)
                line = raw_line.decode("utf-8", errors="replace").strip()
                if not line:
                    continue
                try:
                    resp = json.loads(line)
                except ValueError:
                    continue
                if resp.get("id") != 2:
                    continue
                result = resp.get("result")
                if not isinstance(result, dict):
                    return None, None
                rl = result.get("rateLimits")
                if not isinstance(rl, dict):
                    by_id = result.get("rateLimitsByLimitId")
                    if isinstance(by_id, dict) and by_id:
                        rl = by_id.get("codex") or next(iter(by_id.values()))
                reset_credits = None
                if isinstance(rl, dict):
                    credits = rl.get("credits")
                    if isinstance(credits, dict) and _finite(credits.get("balance")):
                        reset_credits = int(credits["balance"])
                    elif isinstance(credits, dict) and _finite(credits.get("availableCount")):
                        reset_credits = int(credits["availableCount"])
                if reset_credits is None and _finite(result.get("resetCredits")):
                    reset_credits = int(result["resetCredits"])
                return (rl if isinstance(rl, dict) else None), reset_credits
    except (OSError, ValueError, subprocess.SubprocessError):
        return None, None
    finally:
        if process is not None:
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()
            for stream in (process.stdin, process.stdout):
                if stream:
                    try:
                        stream.close()
                    except OSError:
                        pass
    return None, None


def _codex_jsonl_rate_limits(sessions_dir: Path) -> tuple[dict | None, str | None]:
    if not sessions_dir.is_dir():
        return None, None
    files = []
    try:
        for path in sessions_dir.rglob("*.jsonl"):
            try:
                files.append((path.stat().st_mtime, path))
            except OSError:
                continue
    except OSError:
        return None, None
    files.sort(reverse=True)
    for _, path in files[:16]:
        last_rl = None
        last_obs = None
        try:
            with path.open(encoding="utf-8", errors="ignore") as handle:
                for raw in handle:
                    if "rate_limits" not in raw:
                        continue
                    try:
                        event = json.loads(raw)
                    except ValueError:
                        continue
                    if not isinstance(event, dict):
                        continue
                    payload = event.get("payload")
                    if not isinstance(payload, dict):
                        continue
                    rl = payload.get("rate_limits")
                    if isinstance(rl, dict) and (rl.get("primary") or rl.get("secondary")):
                        last_rl = rl
                        last_obs = iso_timestamp(event.get("timestamp"))
        except OSError:
            continue
        if last_rl is not None:
            return last_rl, last_obs
    return None, None


def collect_codex_account(
    codex_cli: str | None = None,
    sessions_dir: Path | None = None,
    timeout: int = 8,
) -> dict | None:
    cli = codex_cli
    if cli is None:
        cli = os.environ.get("TOKENBOARD_CODEX_CLI") or shutil.which("codex")
        if not cli:
            for candidate in ("/opt/homebrew/bin/codex", "/usr/local/bin/codex"):
                if os.access(candidate, os.X_OK):
                    cli = candidate
                    break
    sess_dir = Path(sessions_dir) if sessions_dir is not None else Path(
        os.environ.get("TOKENBOARD_SESSIONS_DIR", str(Path.home() / ".codex/sessions"))
    )

    reset_credits = None
    rl = None
    observed_at = None
    has_cli = bool(cli and os.access(cli, os.X_OK))
    if has_cli:
        rl, reset_credits = _codex_app_server_rate_limits(cli, timeout=timeout)
        if rl is not None:
            observed_at = iso_timestamp(time.time())
    if rl is None:
        rl, observed_at = _codex_jsonl_rate_limits(sess_dir)
    if rl is None:
        if has_cli and sess_dir.is_dir():
            return _account_issue("codex", "Codex", status_code="upstream_unavailable", status_message="额度读取失败")
        return None
    account = _normalize_codex_rate_limits(rl, reset_credits=reset_credits, observed_at=observed_at)
    if account is not None:
        _LAST_GOOD_ACCOUNTS["codex"] = dict(account)
        return account
    if has_cli and sess_dir.is_dir():
        return _account_issue("codex", "Codex", status_code="upstream_missing_data", status_message="官方未下发额度")
    return None


# ---------------------------------------------------------------- Grok（仅官方 CLI `grok usage --json`）

def _grok_cli_path() -> str | None:
    cli = os.environ.get("TOKENBOARD_GROK_CLI") or shutil.which("grok")
    if cli and os.access(cli, os.X_OK):
        return cli
    for candidate in ("/opt/homebrew/bin/grok", "/usr/local/bin/grok", str(Path.home() / ".local/bin/grok")):
        if os.access(candidate, os.X_OK):
            return candidate
    return None


def parse_grok_cli_usage(output: str) -> dict | None:
    """解析官方 `grok usage --json` 输出，不触碰本地凭据文件或私有端点。"""
    try:
        billing = json.loads(output)
    except ValueError:
        return None
    if not isinstance(billing, dict):
        return None
    plan_raw = _deep_find(billing, (
        "subscription_tier_display", "subscriptionTierDisplay",
        "planName", "plan_name", "plan", "tier", "subscription",
    ))
    plan = _clean_plan(plan_raw, provider_name="Grok")
    used = _fraction(_deep_find(billing, (
        "creditUsagePercent", "credit_usage_percent", "usedPercent", "used_percent", "usagePercent",
    )))
    if used is None:
        return _account_issue("grok", "Grok", plan, status_code="upstream_missing_data", status_message="官方未下发额度")
    cfg = billing.get("config") if isinstance(billing.get("config"), dict) else billing
    period = cfg.get("currentPeriod") if isinstance(cfg.get("currentPeriod"), dict) else {}
    reset_raw = (
        period.get("end")
        or cfg.get("billingPeriodEnd")
        or _deep_find(billing, ("periodEnd", "period_end", "resetsAt", "reset_at", "renewalDate"))
    )
    reset_at = iso_timestamp(reset_raw)
    reset_epoch = _epoch_value(reset_raw)
    start_epoch = _epoch_value(period.get("start") or cfg.get("billingPeriodStart"))
    span = (reset_epoch - start_epoch) if reset_epoch is not None and start_epoch is not None else None
    period_type = str(period.get("type") or "").upper()
    if "WEEK" in period_type:
        window = "weekly"
    elif "MONTH" in period_type:
        window = "monthly"
    elif span is not None:
        window = "weekly" if span <= 9 * 86400 else "monthly"
    else:
        window = "weekly" if reset_epoch is None or reset_epoch - time.time() <= 8 * 86400 else "monthly"
    titles = {"weekly": "本周额度", "monthly": "本月额度"}
    return {
        "id": "grok",
        "name": "Grok",
        "plan": plan,
        "symbol": "circle",
        "observedAt": iso_timestamp(time.time()),
        "windows": [{
            "id": f"{window}-0",
            "kind": window,
            "title": titles[window],
            "remaining": max(0.0, min(1.0, 1.0 - used)),
            "resetDescription": "重置时间暂不可用",
            "resetAt": reset_at,
        }],
    }


def collect_grok_account(grok_cli: str | None = None, timeout: float = 8.0, *, force: bool = False) -> dict | None:
    """只调用官方 `grok usage --json`；官方当前版本尚未对普通 shell 开放时直接不显示。"""
    if not force:
        hit, cached = _cached("grok")
        if hit:
            return cached
    exe = grok_cli if grok_cli is not None else _grok_cli_path()
    if not exe or not os.access(exe, os.X_OK):
        return None
    try:
        result = subprocess.run(
            [exe, "usage", "--json"],
            cwd="/tmp",
            stdin=subprocess.DEVNULL,
            capture_output=True,
            timeout=timeout,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return _account_issue("grok", "Grok", status_code="upstream_unavailable", status_message="额度读取失败")
    if result.returncode != 0:
        # 官方 CLI 尚未开放 shell 路线（"can't show your plan's usage here yet"）或未登录 → 静默跳过
        return _store("grok", None)
    account = parse_grok_cli_usage(result.stdout.decode("utf-8", errors="replace"))
    return _store("grok", account)


# ---------------------------------------------------------------- Antigravity（仅官方 CLI `agy -p /usage`）

_AGY_STATE: dict = {"value": None, "updated": 0.0, "thread": None, "issue": None}
_AGY_LABEL_WINDOW = {"five hour limit remaining": "5h", "weekly limit remaining": "weekly"}
_AGY_WINDOW_LABEL = {"5h": ("fiveHour", "5 小时额度"), "weekly": ("weekly", "本周额度")}


def _parse_antigravity_usage_json(output: str) -> dict | None:
    """解析 `agy --output-format json -p /usage` 的结构化输出，保留精确浮点比例与可选套餐名。"""
    try:
        payload = json.loads(output)
    except ValueError:
        return None
    if not isinstance(payload, dict):
        return None
    command = payload.get("command")
    data = command.get("data") if isinstance(command, dict) else None
    raw_groups = data.get("groups") if isinstance(data, dict) else None
    if not isinstance(raw_groups, list):
        return None
    groups: dict[str, dict] = {}
    for group in raw_groups:
        if not isinstance(group, dict):
            continue
        group_name = str(group.get("name") or "").casefold()
        default_family = "gemini" if "gemini" in group_name else "3p"
        for bucket in group.get("buckets") or []:
            if not isinstance(bucket, dict):
                continue
            rem = bucket.get("remaining_fraction", bucket.get("remainingFraction"))
            if not _finite(rem):
                continue
            remaining = max(0.0, min(1.0, float(rem)))
            bid = str(bucket.get("id") or "").casefold()
            family = "gemini" if bid.startswith("gemini") else ("3p" if bid.startswith("3p") else default_family)
            win_raw = str(bucket.get("window") or "").casefold()
            if win_raw in ("5h", "five_hour", "fivehour") or bid.endswith("-5h"):
                window = "5h"
            elif win_raw in ("weekly", "week") or bid.endswith("-weekly"):
                window = "weekly"
            else:
                window = _AGY_LABEL_WINDOW.get(str(bucket.get("name") or "").casefold())
            if window is None:
                continue
            reset_at = iso_timestamp(bucket.get("reset_time") or bucket.get("resetTime"))
            if family == "3p" and remaining >= 0.999 and reset_at is None:
                continue
            groups[f"{family}-{window}"] = {"remaining": remaining, "resetAt": reset_at}
    if not groups:
        return None
    windows = []
    for key in ("gemini-5h", "gemini-weekly", "3p-5h", "3p-weekly"):
        entry = groups.get(key)
        if entry is None:
            continue
        kind, title = _AGY_WINDOW_LABEL[key.rsplit("-", 1)[1]]
        windows.append({
            "id": key,
            "kind": kind,
            "title": title,
            "remaining": entry["remaining"],
            "resetDescription": "重置时间暂不可用",
            "resetAt": entry["resetAt"],
        })
    plan_raw = _deep_find(data, ("tier_name", "tierName", "plan_name", "planName", "tier", "plan"))
    plan = _clean_plan(plan_raw, provider_name="Antigravity")
    return {
        "id": "antigravity",
        "name": "Antigravity",
        "plan": plan,
        "symbol": "circle",
        "observedAt": iso_timestamp(time.time()),
        "windows": windows,
    }


def parse_antigravity_usage(output: str) -> dict | None:
    """解析 `agy -p /usage` 的 JSON 或表格输出（家族 / 窗口 / 剩余百分比 / 重置时间）。"""
    stripped = output.lstrip()
    if stripped.startswith("{"):
        parsed = _parse_antigravity_usage_json(stripped)
        if parsed is not None:
            return parsed
    groups: dict[str, dict] = {}
    for line in output.splitlines():
        parts = [part.strip() for part in line.split("\t")]
        if len(parts) < 4:
            continue
        family_raw, label_raw, percent_raw, reset_raw = parts[:4]
        window = _AGY_LABEL_WINDOW.get(label_raw.casefold())
        match = re.match(r"^(\d+(?:\.\d+)?)\s*%?$", percent_raw)
        if window is None or match is None:
            continue
        percent = float(match.group(1))
        if not 0 <= percent <= 100:
            continue
        family = "gemini" if "gemini" in family_raw.casefold() else "3p"
        reset_at = iso_timestamp(reset_raw)
        remaining = percent / 100.0
        if family == "3p" and remaining >= 0.999 and reset_at is None:
            continue
        groups[f"{family}-{window}"] = {"remaining": remaining, "resetAt": reset_at}
    if not groups:
        return None
    windows = []
    for key in ("gemini-5h", "gemini-weekly", "3p-5h", "3p-weekly"):
        entry = groups.get(key)
        if entry is None:
            continue
        kind, title = _AGY_WINDOW_LABEL[key.rsplit("-", 1)[1]]
        windows.append({
            "id": key,
            "kind": kind,
            "title": title,
            "remaining": entry["remaining"],
            "resetDescription": "重置时间暂不可用",
            "resetAt": entry["resetAt"],
        })
    return {
        "id": "antigravity",
        "name": "Antigravity",
        "plan": "",
        "symbol": "circle",
        "observedAt": iso_timestamp(time.time()),
        "windows": windows,
    }


def _agy_cli_path() -> str | None:
    cli = os.environ.get("TOKENBOARD_AGY_CLI") or shutil.which("agy")
    if cli and os.access(cli, os.X_OK):
        return cli
    fallback = Path.home() / ".local/bin/agy"
    return str(fallback) if os.access(fallback, os.X_OK) else None


def _agy_usage_blocking(timeout: int = 30) -> dict | None:
    cli = _agy_cli_path()
    if cli is None:
        return None
    try:
        result = subprocess.run(
            [cli, "--output-format", "json", "-p", "/usage"],
            cwd="/tmp",
            stdin=subprocess.DEVNULL,
            capture_output=True,
            timeout=timeout,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    return parse_antigravity_usage(result.stdout.decode("utf-8", errors="replace"))


def _agy_refresh_worker() -> None:
    account = _agy_usage_blocking()
    if account is not None:
        _AGY_STATE["value"] = account
        _AGY_STATE["issue"] = None
    else:
        _AGY_STATE["issue"] = ("upstream_missing_data", "官方未下发额度")
    _AGY_STATE["updated"] = time.monotonic()


def _agy_usage_cached(refresh_interval: float = 180.0, *, force: bool = False) -> dict | None:
    """agy 启动约 8 秒，默认后台刷新；手动强制刷新时短暂等待以返回最新额度。"""
    thread = _AGY_STATE.get("thread")
    if isinstance(thread, threading.Thread) and thread.is_alive():
        if force:
            thread.join(timeout=12.0)
        return _AGY_STATE.get("value")
    value = _AGY_STATE.get("value")
    updated = float(_AGY_STATE.get("updated") or 0)
    if not force:
        if value is not None and time.monotonic() - updated < refresh_interval:
            return value
        if value is None and updated > 0 and time.monotonic() - updated < _ISSUE_CACHE_TTL:
            issue = _AGY_STATE.get("issue")
            if issue is not None:
                return _account_issue("antigravity", "Antigravity", "", status_code=issue[0], status_message=issue[1])
    if _agy_cli_path() is None:
        return value
    worker = threading.Thread(target=_agy_refresh_worker, name="antigravity-quota", daemon=True)
    _AGY_STATE["thread"] = worker
    worker.start()
    if force:
        worker.join(timeout=12.0)
        return _AGY_STATE.get("value")
    return value


def collect_antigravity_account(*, force: bool = False, blocking: bool = False) -> dict | None:
    """只调用官方 `agy --output-format json -p /usage`，不触碰本地凭据文件或私有端点。"""
    cli_account = _agy_usage_blocking(timeout=12) if blocking else _agy_usage_cached(force=force)
    if cli_account is not None:
        return cli_account
    if _agy_cli_path() is not None:
        return _account_issue("antigravity", "Antigravity", "")
    return None


# ---------------------------------------------------------------- Kiro（仅官方 CLI）

def parse_kiro_credits(output: str) -> dict | None:
    match = re.search(r"Credits\s*\(([\d,.]+)\s+of\s+([\d,.]+)\s+covered in plan\)", output, re.I)
    if not match:
        return None
    try:
        used, total = (float(value.replace(",", "")) for value in match.groups())
    except ValueError:
        return None
    if not (math.isfinite(used) and math.isfinite(total) and used >= 0 and total > 0):
        return None
    return {"used": used, "total": total, "remaining": round(max(0, total - used), 2)}


def kiro_credits(timeout: int = 12, kiro_cli: str | None = None) -> dict | None:
    exe = kiro_cli or shutil.which("kiro-cli") or str(Path.home() / ".local/bin/kiro-cli")
    if not exe or not os.access(exe, os.X_OK):
        return None
    process = None
    try:
        process = subprocess.Popen(
            [exe, "chat", "--v2", "--no-interactive", "/usage"],
            cwd="/tmp",
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
        )
        deadline, output = time.monotonic() + timeout, b""
        while time.monotonic() < deadline and len(output) < 65536:
            ready, _, _ = select.select([process.stdout], [], [], max(0, deadline - time.monotonic()))
            if not ready:
                break
            chunk = os.read(process.stdout.fileno(), 4096)
            if not chunk:
                break
            output += chunk
            result = parse_kiro_credits(output.decode("utf-8", errors="replace"))
            if result is not None:
                return result
    except (OSError, ValueError, subprocess.SubprocessError):
        pass
    finally:
        if process is not None:
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()
            if process.stdout:
                process.stdout.close()
    return None


def collect_kiro_account(kiro_cli: str | None = None, kiro_dir: Path | None = None) -> dict | None:
    root = Path(kiro_dir) if kiro_dir is not None else (Path.home() / ".kiro")
    exe = kiro_cli or os.environ.get("TOKENBOARD_KIRO_CLI") or shutil.which("kiro-cli") or str(Path.home() / ".local/bin/kiro-cli")
    if not root.is_dir() or not exe or not os.access(exe, os.X_OK):
        return None
    credits = kiro_credits(kiro_cli=exe)
    if credits is None:
        return _account_issue("kiro", "Kiro", "", status_code="upstream_missing_data", status_message="官方未下发额度")
    remaining_fraction = max(0.0, min(1.0, float(credits["remaining"]) / float(credits["total"])))
    return {
        "id": "kiro",
        "name": "Kiro",
        "plan": "",
        "symbol": "circle",
        "observedAt": iso_timestamp(time.time()),
        "creditRemaining": credits["remaining"],
        "creditTotal": credits["total"],
        "windows": [{
            "id": "monthly-0",
            "kind": "monthly",
            "title": "Credits · 本月额度",
            "remaining": remaining_fraction,
            "resetDescription": "重置时间暂不可用",
            "resetAt": None,
        }],
    }


# ---------------------------------------------------------------- WorkBuddy（本地状态文件）

def collect_workbuddy_status(
    status_path: Path | None = None,
    *,
    source_id: str = "workbuddy",
    display_name: str = "WorkBuddy",
) -> tuple[dict | None, dict | None]:
    default_path = Path.home() / "Library/Application Support/WorkBuddy Gateway/workbuddy-status.json"
    path = Path(status_path) if status_path is not None else Path(
        os.environ.get("TOKENBOARD_WORKBUDDY_STATUS", str(default_path))
    )
    if not path.is_file():
        return None, None
    try:
        data = json.loads(path.read_text(encoding="utf-8", errors="ignore"))
    except (OSError, ValueError):
        return None, None
    accounts = data.get("accounts") if isinstance(data, dict) else None
    if not isinstance(accounts, list) or not accounts:
        return None, None

    chosen = next(
        (acc for acc in accounts if isinstance(acc, dict) and str(acc.get("state") or "").casefold() == "active"),
        None,
    )
    if chosen is None:
        chosen = next((acc for acc in accounts if isinstance(acc, dict)), None)
    if not isinstance(chosen, dict):
        return None, None

    total = chosen.get("quotaTotal")
    remaining = chosen.get("quotaRemaining")
    if not (_finite(total) and total > 0 and _finite(remaining) and 0 <= remaining <= total):
        return None, None

    total_f = float(total)
    rem_f = float(remaining)
    value = f"{rem_f:,.2f}".rstrip("0").rstrip(".")
    raw_obs = chosen.get("lastRefreshTime") or data.get("updatedAt")
    obs_epoch = _epoch_value(raw_obs)
    if obs_epoch is None:
        try:
            obs_epoch = path.stat().st_mtime
        except OSError:
            obs_epoch = time.time()
    obs_iso = iso_timestamp(obs_epoch)
    plan = str(chosen.get("planLabel") or "").strip() or None

    balance = {
        "id": source_id,
        "name": display_name or "WorkBuddy",
        "symbol": "sparkles",
        "value": value,
        "unit": "积分",
        "caption": "剩余积分",
        "usedCaption": "已用积分",
        "remainingAmount": rem_f,
        "totalAmount": total_f,
        "plan": plan,
        "observedAt": obs_iso,
    }
    snapshot = {
        "observed": obs_epoch,
        "used": total_f - rem_f,
        "total": total_f,
    }
    return balance, snapshot


def native_account_sources():
    """服务端已有后台工作线程，直接等待本次 CLI 结果，避免把上次结果当成刷新成功。"""
    return {
        "codex": (lambda: collect_codex_account(), _cache_ttl(), 9.0),
        "grok": (lambda: collect_grok_account(force=True), _cache_ttl(), 9.0),
        "antigravity": (lambda: collect_antigravity_account(blocking=True), 180.0, 13.0),
        "kiro": (lambda: collect_kiro_account(), _cache_ttl(), 13.0),
    }


def collect_native_accounts(
    *,
    codex_cli: str | None = None,
    codex_sessions_dir: Path | None = None,
    grok_cli: str | None = None,
    kiro_cli: str | None = None,
    kiro_dir: Path | None = None,
    workbuddy_status_path: Path | None = None,
    include_workbuddy: bool = True,
    include_cli_accounts: bool = True,
    force: bool = False,
) -> tuple[list[dict], list[dict], dict | None]:
    """Collect real subscription quotas in parallel strictly via official CLIs and local files."""
    def _safe(fn):
        try:
            return fn()
        except (OSError, ValueError):
            return None

    tasks: list[tuple[str, object]] = [
        ("codex", lambda: collect_codex_account(codex_cli=codex_cli, sessions_dir=codex_sessions_dir)),
    ]
    if include_cli_accounts:
        tasks.append(("grok", lambda: collect_grok_account(grok_cli=grok_cli, force=force)))
        tasks.append(("antigravity", lambda: collect_antigravity_account(force=force)))
    tasks.append(("kiro", lambda: collect_kiro_account(kiro_cli=kiro_cli, kiro_dir=kiro_dir)))

    accounts: list[dict] = []
    with ThreadPoolExecutor(max_workers=len(tasks)) as pool:
        futures = [(name, pool.submit(_safe, fn)) for name, fn in tasks]
        for _, future in futures:
            account = future.result()
            if account is not None:
                accounts.append(account)

    balances = []
    wb_snapshot = None
    if include_workbuddy:
        wb_balance, wb_snapshot = collect_workbuddy_status(status_path=workbuddy_status_path)
        if wb_balance is not None:
            balances.append(wb_balance)
    return accounts, balances, wb_snapshot
