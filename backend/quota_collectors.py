"""Direct native quota and local proxy status collectors (zero Pulse dependency)."""
from __future__ import annotations

import json
import math
import os
import re
import select
import shutil
import subprocess
import threading
import time
import urllib.error
import urllib.request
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
        return "订阅"
    mapping = {
        "plus": "Plus",
        "pro": "Pro",
        "team": "Team",
        "enterprise": "Enterprise",
        "free": "Free",
    }
    return mapping.get(raw.casefold(), raw.title() if raw.islower() else raw)


# ---------------------------------------------------------------- 网络与登录态

_HTTP_USER_AGENT = "TokenBoard/1.0"
_ENDPOINT_CACHE: dict[str, tuple[float, dict]] = {}
_LAST_GOOD_ACCOUNTS: dict[str, dict] = {}
_GROK_PLAN_CACHE: dict[str, tuple[float, str]] = {}
_LAST_HTTP_ERROR = threading.local()
_ISSUE_CACHE_TTL = 30.0
_PLAN_CACHE_TTL = 1800.0


def _cache_ttl() -> float:
    try:
        return max(0.0, float(os.environ.get("TOKENBOARD_QUOTA_TTL", "90")))
    except ValueError:
        return 90.0


def _cached(key: str) -> dict | None:
    hit = _ENDPOINT_CACHE.get(key)
    if hit is None:
        return None
    stamp, value = hit
    ttl = _ISSUE_CACHE_TTL if not value.get("windows") else _cache_ttl()
    return dict(value) if time.monotonic() - stamp < ttl else None


def _store(key: str, value: dict | None) -> dict | None:
    if value is not None:
        copied = dict(value)
        _ENDPOINT_CACHE[key] = (time.monotonic(), copied)
        if copied.get("windows"):
            _LAST_GOOD_ACCOUNTS[key] = copied
    return value


def _last_good(key: str) -> dict | None:
    hit = _LAST_GOOD_ACCOUNTS.get(key)
    return dict(hit) if hit is not None else None


def _last_http_error() -> tuple[str, int | None] | None:
    return getattr(_LAST_HTTP_ERROR, "error", None)


def _upstream_issue_from_http(error: tuple[str, int | None] | None) -> tuple[str, str] | None:
    if not error:
        return None
    kind, status = error
    if kind == "upstream_auth":
        return "upstream_auth", "官方凭证失效"
    if kind == "upstream_rate_limit":
        return "upstream_rate_limit", "官方限流中"
    if kind == "upstream_error":
        return "upstream_error", f"官方接口异常 ({status})" if status else "官方接口异常"
    if kind == "upstream_bad_payload":
        return "upstream_bad_payload", "官方返回异常"
    return None


def _account_issue(
    account_id: str,
    name: str,
    plan: str,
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


def _read_json(path: Path) -> dict | None:
    try:
        data = json.loads(path.read_text(encoding="utf-8", errors="ignore"))
    except (OSError, ValueError):
        return None
    return data if isinstance(data, dict) else None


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


def _http_json(
    url: str,
    *,
    token: str | None = None,
    method: str = "GET",
    headers: dict[str, str] | None = None,
    body: dict | None = None,
    timeout: float = 10.0,
) -> dict | None:
    _LAST_HTTP_ERROR.error = None
    payload = json.dumps(body).encode("utf-8") if body is not None else None
    request = urllib.request.Request(url, data=payload, method=method)
    request.add_header("Accept", "application/json")
    request.add_header("User-Agent", _HTTP_USER_AGENT)
    if payload is not None:
        request.add_header("Content-Type", "application/json")
    if token:
        request.add_header("Authorization", f"Bearer {token}")
    for key, value in (headers or {}).items():
        request.add_header(key, value)
    try:
        with urllib.request.urlopen(request, timeout=timeout) as response:
            raw = response.read(1_048_576)
    except urllib.error.HTTPError as exc:
        code = getattr(exc, "code", None)
        if code in (401, 403):
            _LAST_HTTP_ERROR.error = ("upstream_auth", code)
        elif code == 429:
            _LAST_HTTP_ERROR.error = ("upstream_rate_limit", code)
        else:
            _LAST_HTTP_ERROR.error = ("upstream_error", code)
        return None
    except (urllib.error.URLError, OSError):
        _LAST_HTTP_ERROR.error = ("network", None)
        return None
    except ValueError:
        _LAST_HTTP_ERROR.error = ("upstream_bad_payload", None)
        return None
    try:
        data = json.loads(raw.decode("utf-8", errors="replace"))
    except ValueError:
        _LAST_HTTP_ERROR.error = ("upstream_bad_payload", None)
        return None
    if not isinstance(data, dict):
        _LAST_HTTP_ERROR.error = ("upstream_bad_payload", None)
        return None
    return data


def _fraction(value) -> float | None:
    """把 0.28 / 28 / \"28%\" 统一成 0…1 的使用比例。"""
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


def _normalize_codex_rate_limits(rate_limits: dict, *, reset_credits: int | None = None, observed_at: str | None = None) -> dict | None:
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
                if resp.get("id") != 2 or not isinstance(resp.get("result"), dict):
                    continue
                result = resp["result"]
                rl = result.get("rateLimits")
                if not isinstance(rl, dict):
                    by_id = result.get("rateLimitsByLimitId")
                    if isinstance(by_id, dict) and by_id:
                        rl = by_id.get("codex") or next(iter(by_id.values()))
                credits_obj = result.get("rateLimitResetCredits") or {}
                avail = credits_obj.get("availableCount")
                reset_credits = int(avail) if _finite(avail) and avail >= 0 else None
                return rl if isinstance(rl, dict) else None, reset_credits
    except (OSError, ValueError, subprocess.SubprocessError):
        pass
    finally:
        if process is not None:
            for pipe in (process.stdin, process.stdout):
                if pipe is not None:
                    try:
                        pipe.close()
                    except OSError:
                        pass
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()
            else:
                try:
                    process.wait(timeout=0.5)
                except subprocess.SubprocessError:
                    pass
    return None, None


def _codex_jsonl_rate_limits(sessions_dir: Path) -> tuple[dict | None, str | None]:
    if not sessions_dir.is_dir():
        return None, None
    candidates = []
    for root, _, names in os.walk(sessions_dir):
        for name in names:
            if name.endswith(".jsonl"):
                p = Path(root) / name
                try:
                    candidates.append((p.stat().st_mtime, p))
                except OSError:
                    continue
    candidates.sort(key=lambda item: item[0], reverse=True)
    for _, path in candidates[:8]:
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


def _codex_usage_endpoint(
    auth_path: Path,
    timeout: float = 8.0,
) -> tuple[dict | None, int | None, tuple[str, str] | None, str | None, bool]:
    """官方 wham/usage 端点：一次拿到 plan 与两个窗口百分比；区分未登录、官方异常与本地网络错误。"""
    auth = _read_json(auth_path)
    if auth is None:
        return None, None, None, None, False
    token = _deep_find(auth, ("access_token", "accessToken"))
    if not isinstance(token, str) or not token.strip():
        return None, None, None, None, False
    cached = _cached("codex-usage")
    if cached is not None:
        return cached.get("rate_limit"), cached.get("reset_credits"), cached.get("issue"), cached.get("plan"), True
    headers = {"User-Agent": "codex-cli"}
    account_id = _deep_find(auth, ("account_id", "accountId", "chatgpt_account_id"))
    if isinstance(account_id, str) and account_id.strip():
        headers["chatgpt-account-id"] = account_id.strip()
    data = _http_json(
        "https://chatgpt.com/backend-api/wham/usage",
        token=token.strip(),
        headers=headers,
        timeout=timeout,
    )
    if data is None:
        issue = _upstream_issue_from_http(_last_http_error())
        if issue is not None:
            _store("codex-usage", {"rate_limit": None, "reset_credits": None, "issue": issue, "plan": None})
        return None, None, issue, None, True
    payload = data.get("rate_limit")
    if not isinstance(payload, dict):
        payload = data
    raw_plan = data.get("plan_type") or payload.get("plan_type")
    plan_hint = _format_plan(raw_plan) if raw_plan else None
    normalized: dict = {"plan_type": raw_plan}
    for key, target in (("primary_window", "primary"), ("primary", "primary"),
                        ("secondary_window", "secondary"), ("secondary", "secondary")):
        win = payload.get(key)
        if isinstance(win, dict) and target not in normalized:
            normalized[target] = win
    if not (normalized.get("primary") or normalized.get("secondary")):
        issue = ("upstream_missing_data", "官方未下发额度")
        _store("codex-usage", {"rate_limit": None, "reset_credits": None, "issue": issue, "plan": plan_hint})
        return None, None, issue, plan_hint, True
    credits = data.get("credits")
    available = credits.get("available_count") if isinstance(credits, dict) else None
    reset_credits = int(available) if _finite(available) and available >= 0 else None
    _store("codex-usage", {"rate_limit": normalized, "reset_credits": reset_credits, "issue": None, "plan": plan_hint})
    return normalized, reset_credits, None, plan_hint, True


def collect_codex_account(
    codex_cli: str | None = None,
    sessions_dir: Path | None = None,
    timeout: int = 8,
    auth_path: Path | None = None,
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
    credentials = auth_path if auth_path is not None else Path(
        os.environ.get("TOKENBOARD_CODEX_AUTH", str(Path.home() / ".codex/auth.json"))
    )
    rl, reset_credits, endpoint_issue, plan_hint, has_login = _codex_usage_endpoint(credentials, timeout=float(timeout))
    if rl is not None:
        observed_at = iso_timestamp(time.time())
    if rl is None and cli and os.access(cli, os.X_OK):
        rl, reset_credits = _codex_app_server_rate_limits(cli, timeout=timeout)
        if rl is not None:
            observed_at = iso_timestamp(time.time())
    if rl is None:
        rl, observed_at = _codex_jsonl_rate_limits(sess_dir)
    if rl is None:
        if not has_login:
            return None
        if endpoint_issue is not None:
            return _account_issue(
                "codex",
                "Codex",
                plan_hint or "",
                status_code=endpoint_issue[0],
                status_message=endpoint_issue[1],
            )
        return _last_good("codex") or _account_issue("codex", "Codex", plan_hint or "")
    account = _normalize_codex_rate_limits(rl, reset_credits=reset_credits, observed_at=observed_at)
    if account is not None:
        _LAST_GOOD_ACCOUNTS["codex"] = dict(account)
        return account
    if not has_login:
        return None
    return _account_issue("codex", "Codex", plan_hint or "", status_code="upstream_missing_data", status_message="官方未下发额度")


def _clean_plan(raw_plan, *, provider_name: str) -> str:
    if not isinstance(raw_plan, str):
        return ""
    plan = raw_plan.strip()
    if not plan or plan.casefold() == provider_name.casefold():
        return ""
    return plan


def _grok_subscription_plan(token: str, timeout: float = 8.0) -> str:
    cached = _GROK_PLAN_CACHE.get(token)
    if cached is not None and time.monotonic() - cached[0] < _PLAN_CACHE_TTL:
        return cached[1]
    settings = _http_json(
        "https://cli-chat-proxy.grok.com/v1/settings",
        token=token,
        timeout=min(timeout, 6.0),
    )
    if not isinstance(settings, dict):
        return cached[1] if cached is not None else ""
    raw = _deep_find(settings, (
        "subscription_tier_display", "subscriptionTierDisplay",
        "planName", "plan_name", "subscription_tier", "subscriptionTier",
    ))
    plan = _clean_plan(raw, provider_name="Grok")
    if plan:
        _GROK_PLAN_CACHE[token] = (time.monotonic(), plan)
    return plan


def collect_grok_account(grok_dir: Path | None = None, timeout: float = 8.0) -> dict | None:
    """读 ~/.grok/auth.json 的登录态，直连 Grok CLI 计费端点拿本周期用量；官方未下发或异常时保留状态卡。"""
    cached = _cached("grok")
    if cached is not None:
        return cached
    root = Path(grok_dir) if grok_dir is not None else Path(
        os.environ.get("TOKENBOARD_GROK_DIR", str(Path.home() / ".grok"))
    )
    auth = _read_json(root / "auth.json")
    token = _deep_find(auth, ("access_token", "accessToken", "key", "token")) if auth else None
    if not isinstance(token, str) or not token.strip():
        return None
    token_str = token.strip()
    billing = _http_json(
        "https://cli-chat-proxy.grok.com/v1/billing?format=credits",
        token=token_str,
        timeout=timeout,
    )
    if billing is None:
        issue = _upstream_issue_from_http(_last_http_error())
        plan = _grok_subscription_plan(token_str, timeout=timeout)
        if issue is not None:
            return _store(
                "grok",
                _account_issue("grok", "Grok", plan, status_code=issue[0], status_message=issue[1]),
            )
        return _last_good("grok") or _account_issue("grok", "Grok", plan)
    plan_raw = _deep_find(billing, (
        "subscription_tier_display", "subscriptionTierDisplay",
        "planName", "plan_name", "plan", "tier", "subscription",
    ))
    plan = _clean_plan(plan_raw, provider_name="Grok") or _grok_subscription_plan(token_str, timeout=timeout)
    used = _fraction(_deep_find(billing, (
        "creditUsagePercent", "credit_usage_percent", "usedPercent", "used_percent", "usagePercent",
    )))
    if used is None:
        return _store(
            "grok",
            _account_issue("grok", "Grok", plan, status_code="upstream_missing_data", status_message="官方未下发额度"),
        )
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
    account = {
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
    return _store("grok", account)


CLOUDCODE_BASE = "https://cloudcode-pa.googleapis.com/v1internal:"


def _antigravity_endpoint_account(
    gemini_dir: Path | None,
    timeout: float,
) -> tuple[dict | None, tuple[str, str] | None, str, bool]:
    root = Path(gemini_dir) if gemini_dir is not None else Path(
        os.environ.get("TOKENBOARD_GEMINI_DIR", str(Path.home() / ".gemini"))
    )
    creds = _read_json(root / "oauth_creds.json")
    token = _deep_find(creds, ("access_token", "accessToken")) if creds else None
    if not isinstance(token, str) or not token.strip():
        return None, None, "", False
    assist = _http_json(
        f"{CLOUDCODE_BASE}loadCodeAssist",
        token=token.strip(),
        method="POST",
        body={"metadata": {"pluginType": "GEMINI_CLI", "platform": "DARWIN", "ideType": "IDE_UNSPECIFIED"}},
        timeout=timeout,
    )
    if assist is None:
        return None, _upstream_issue_from_http(_last_http_error()), "", True
    tier = assist.get("currentTier") if isinstance(assist, dict) else None
    if not isinstance(tier, dict) and isinstance(assist, dict):
        tier = assist.get("current_tier")
    plan = _clean_plan(tier.get("name"), provider_name="Antigravity") if isinstance(tier, dict) else ""
    project = _deep_find(assist, ("cloudaicompanionProject", "cloud_ai_companion_project"))
    if isinstance(project, dict):
        project = project.get("id")
    if not isinstance(project, str) or not project.strip():
        return None, ("upstream_missing_data", "官方未下发额度"), plan, True
    quota = _http_json(
        f"{CLOUDCODE_BASE}retrieveUserQuota",
        token=token.strip(),
        method="POST",
        body={"project": project.strip()},
        timeout=timeout,
    )
    if quota is None:
        return None, _upstream_issue_from_http(_last_http_error()), plan, True
    buckets = quota.get("buckets") if isinstance(quota, dict) else None
    if not isinstance(buckets, list) or not buckets:
        return None, ("upstream_missing_data", "官方未下发额度"), plan, True
    groups: dict[str, dict] = {}
    now = time.time()
    for bucket in buckets:
        if not isinstance(bucket, dict):
            continue
        remaining = bucket.get("remainingFraction", bucket.get("remaining_fraction"))
        if not _finite(remaining):
            continue
        remaining = max(0.0, min(1.0, float(remaining)))
        model = str(bucket.get("modelId") or bucket.get("model_id") or "").casefold()
        family = "gemini" if ("gemini" in model or not model) else "3p"
        reset_raw = bucket.get("resetsAt") or bucket.get("resetTime") or bucket.get("reset_time")
        reset_epoch = _epoch_value(reset_raw)
        window = "5h" if reset_epoch is not None and reset_epoch - now <= 6 * 3600 else "weekly"
        key = f"{family}-{window}"
        entry = groups.setdefault(key, {"remaining": 1.0, "resetAt": None, "epoch": None})
        entry["remaining"] = min(entry["remaining"], remaining)
        if reset_epoch is not None and (entry["epoch"] is None or reset_epoch < entry["epoch"]):
            entry["epoch"] = reset_epoch
            entry["resetAt"] = iso_timestamp(reset_epoch)
    if not groups:
        return None, ("upstream_missing_data", "官方未下发额度"), plan, True
    labels = {"5h": ("fiveHour", "5 小时额度"), "weekly": ("weekly", "本周额度")}
    windows = []
    for key in ("gemini-5h", "gemini-weekly", "3p-5h", "3p-weekly"):
        entry = groups.get(key)
        if entry is None:
            continue
        window = key.rsplit("-", 1)[1]
        kind, title = labels[window]
        windows.append({
            "id": key,
            "kind": kind,
            "title": title,
            "remaining": entry["remaining"],
            "resetDescription": "重置时间暂不可用",
            "resetAt": entry["resetAt"],
        })
    account = {
        "id": "antigravity",
        "name": "Antigravity",
        "plan": plan,
        "symbol": "circle",
        "observedAt": iso_timestamp(time.time()),
        "windows": windows,
    }
    return account, None, plan, True


_AGY_STATE: dict = {"value": None, "updated": 0.0, "thread": None}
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


def _agy_usage_cached(refresh_interval: float = 600.0) -> dict | None:
    """agy 启动约 8 秒，故后台刷新 + 立即返回上次结果（首次调用返回骨架占位）。"""
    thread = _AGY_STATE.get("thread")
    if isinstance(thread, threading.Thread) and thread.is_alive():
        return _AGY_STATE.get("value")
    value = _AGY_STATE.get("value")
    updated = float(_AGY_STATE.get("updated") or 0)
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
    return value


def collect_antigravity_account(gemini_dir: Path | None = None, timeout: float = 8.0) -> dict | None:
    """优先读 oauth 凭证文件；没有就走 agy CLI 的 /usage（macOS 钥匙串登录态）；官方异常时保留状态卡。"""
    cached = _cached("antigravity")
    if cached is not None:
        return cached
    endpoint, issue, plan, has_login = _antigravity_endpoint_account(gemini_dir, timeout)
    if endpoint is not None:
        return _store("antigravity", endpoint)
    cli_account = _agy_usage_cached()
    if cli_account is not None and cli_account.get("windows"):
        return cli_account
    if has_login:
        if issue is not None:
            return _store(
                "antigravity",
                _account_issue("antigravity", "Antigravity", plan, status_code=issue[0], status_message=issue[1]),
            )
        return _last_good("antigravity") or _account_issue("antigravity", "Antigravity", plan)
    if cli_account is not None:
        return cli_account
    if _agy_cli_path() is not None:
        return _account_issue("antigravity", "Antigravity", "")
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


def collect_native_accounts(
    *,
    codex_cli: str | None = None,
    codex_sessions_dir: Path | None = None,
    kiro_cli: str | None = None,
    kiro_dir: Path | None = None,
    workbuddy_status_path: Path | None = None,
    include_workbuddy: bool = True,
    grok_dir: Path | None = None,
    gemini_dir: Path | None = None,
    include_endpoint_accounts: bool = True,
) -> tuple[list[dict], list[dict], dict | None]:
    """Collect real subscription quotas and local proxy points directly from installed tools."""
    accounts = []
    codex = collect_codex_account(codex_cli=codex_cli, sessions_dir=codex_sessions_dir)
    if codex is not None:
        accounts.append(codex)
    if include_endpoint_accounts:
        for attempt in (
            lambda: collect_grok_account(grok_dir),
            lambda: collect_antigravity_account(gemini_dir),
        ):
            try:
                account = attempt()
            except (OSError, ValueError):
                account = None
            if account is not None:
                accounts.append(account)
    kiro = collect_kiro_account(kiro_cli=kiro_cli, kiro_dir=kiro_dir)
    if kiro is not None:
        accounts.append(kiro)

    balances = []
    wb_snapshot = None
    if include_workbuddy:
        wb_balance, wb_snapshot = collect_workbuddy_status(status_path=workbuddy_status_path)
        if wb_balance is not None:
            balances.append(wb_balance)
    return accounts, balances, wb_snapshot
