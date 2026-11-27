"""Direct native quota and local proxy status collectors (zero Pulse dependency)."""
from __future__ import annotations

import json
import math
import os
import re
import select
import shutil
import subprocess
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
        kind, title = _window_kind_from_mins(mins)
        reset_raw = win.get("resetsAt")
        if reset_raw is None:
            reset_raw = win.get("resets_at")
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
    if cli and os.access(cli, os.X_OK):
        rl, reset_credits = _codex_app_server_rate_limits(cli, timeout=timeout)
        if rl is not None:
            observed_at = iso_timestamp(time.time())
    if rl is None:
        rl, observed_at = _codex_jsonl_rate_limits(sess_dir)
    if rl is None:
        return None
    return _normalize_codex_rate_limits(rl, reset_credits=reset_credits, observed_at=observed_at)


def collect_kiro_account(kiro_cli: str | None = None, kiro_dir: Path | None = None) -> dict | None:
    root = Path(kiro_dir) if kiro_dir is not None else (Path.home() / ".kiro")
    exe = kiro_cli or os.environ.get("TOKENBOARD_KIRO_CLI") or shutil.which("kiro-cli") or str(Path.home() / ".local/bin/kiro-cli")
    if not root.is_dir() or not exe or not os.access(exe, os.X_OK):
        return None
    credits = kiro_credits(kiro_cli=exe)
    if credits is None:
        return None
    remaining_fraction = max(0.0, min(1.0, float(credits["remaining"]) / float(credits["total"])))
    return {
        "id": "kiro",
        "name": "Kiro",
        "plan": "Kiro",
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
) -> tuple[list[dict], list[dict], dict | None]:
    """Collect real subscription quotas and local proxy points directly from installed tools."""
    accounts = []
    codex = collect_codex_account(codex_cli=codex_cli, sessions_dir=codex_sessions_dir)
    if codex is not None:
        accounts.append(codex)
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
