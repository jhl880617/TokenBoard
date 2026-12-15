"""Estimate Codex-only model credits from local WorkBuddy quota snapshots.

The quota and local model multipliers are real observations; attribution between
models is estimated. The old OpenCode-era daily totals are never imported.
"""
import hashlib
import json
import math
import os
import sqlite3
import threading
from contextlib import closing
from datetime import datetime, timedelta
from pathlib import Path

if __package__:
    from .native_usage import TZ, _epoch
else:
    from native_usage import TZ, _epoch


def _positive(value):
    try:
        value = float(value)
        return value if math.isfinite(value) and value > 0 else None
    except (TypeError, ValueError):
        return None


def _snapshot(data):
    if not isinstance(data, dict):
        return None
    if "used" in data and "total" in data and ("observed" in data or "observedAt" in data):
        total = _positive(data.get("total"))
        try:
            used = float(data.get("used"))
        except (TypeError, ValueError):
            used = None
        observed = data.get("observed")
        if observed is None:
            observed = _epoch(data.get("observedAt"))
        else:
            try:
                observed = float(observed)
            except (TypeError, ValueError):
                observed = _epoch(observed)
        if total and used is not None and math.isfinite(used) and 0 <= used <= total and observed is not None:
            return {"observed": observed, "used": used, "total": total}
    for account in data.get("accounts", []):
        if not isinstance(account, dict) or str(account.get("provider", "")).casefold() != "workbuddy":
            continue
        balance = account.get("balance") or {}
        total = _positive(balance.get("denominator"))
        try:
            remaining = float(balance.get("remaining"))
        except (TypeError, ValueError):
            continue
        observed = _epoch(account.get("observedAt"))
        if total and math.isfinite(remaining) and 0 <= remaining <= total and observed is not None:
            return {"observed": observed, "used": total - remaining, "total": total}
    return None


def _multipliers(status_path):
    if not status_path:
        return {}
    try:
        data = json.loads(Path(status_path).read_text(encoding="utf-8"))
        out = {}
        for model in data.get("modelCatalog", []):
            name = str(model.get("id") or "").casefold()
            raw = model.get("cnMultiplier")
            if isinstance(raw, str):
                raw = raw.rstrip("xX ")
            ratio = _positive(raw)
            if ratio is None and str(model.get("cnFree", "")).casefold() in ("是", "yes", "true"):
                ratio = 0.0
            if name and ratio is not None:
                out[name] = ratio
        return out
    except (OSError, ValueError, TypeError, AttributeError):
        return {}


def _legacy_rate(path, snapshot):
    try:
        data = json.loads(Path(path).read_text(encoding="utf-8"))
        rate = _positive(data.get("lastRate"))
        old_total = _positive(data.get("denominator"))
        observed = float(data.get("lastObservedAt"))
        if (rate and snapshot and old_total and abs(old_total - snapshot["total"]) < 0.01
                and 0 <= snapshot["observed"] - observed <= 86400):
            return rate
    except (OSError, ValueError, TypeError):
        pass
    return None


class WorkBuddyPoints:
    def __init__(self, path, status_path, legacy_path):
        self.path = Path(path)
        self.status_path = Path(status_path) if status_path else None
        self.legacy_path = Path(legacy_path)
        self.lock = threading.Lock()

    def _open(self):
        if self.path.is_symlink():
            raise RuntimeError("积分快照路径无效")
        if not self.path.exists():
            fd = os.open(self.path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
            os.close(fd)
        os.chmod(self.path, 0o600)
        db = sqlite3.connect(self.path, timeout=10)
        db.execute("PRAGMA busy_timeout=10000")
        db.execute("CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)")
        db.execute("CREATE TABLE IF NOT EXISTS events (id TEXT PRIMARY KEY, at REAL NOT NULL, model TEXT NOT NULL, weight REAL, points REAL, settled INTEGER NOT NULL)")
        return db

    def calculate(self, records, pulse, now):
        snapshot = _snapshot(pulse)
        ratios = _multipliers(self.status_path)
        with self.lock, closing(self._open()) as db:
            with db:
                meta = {k: json.loads(v) for k, v in db.execute("SELECT key,value FROM meta")}
                first_snapshot = "observed" not in meta and snapshot is not None
                if first_snapshot:
                    meta = {**snapshot, "lastRate": _legacy_rate(self.legacy_path, snapshot)}
                last_rate = _positive(meta.get("lastRate"))
                baseline = meta.get("observed")
                # Before 2026-11-12 only Codex rows were tracked, so every settled
                # quota delta was already attributed to them in full. Claude Code
                # (opencodex ledger) rows from that settled window are added at zero
                # points, which keeps per-model totals equal to the real quota used.
                backfill_ledger = not meta.get("ledgerTracked")
                for row in records:
                    model = str(row.get("model") or "")
                    if "/" not in model or model.split("/", 1)[0].casefold() != "workbuddy":
                        continue
                    name = model.split("/", 1)[1].casefold()
                    ratio = ratios.get(name)
                    weight = row["total"] * ratio if ratio is not None else None
                    key = hashlib.sha256((str(row.get("session", "")) + "\0" + str(row.get("record_id", ""))).encode()).hexdigest()
                    historical = baseline is not None and row["at"] <= baseline
                    estimate = weight * last_rate if historical and weight is not None and last_rate else None
                    if historical and backfill_ledger and row.get("session") == "opencodex":
                        estimate = 0.0
                    db.execute("INSERT OR IGNORE INTO events VALUES (?,?,?,?,?,?)",
                               (key, row["at"], name, weight, estimate, int(historical)))
                    if weight is not None:
                        db.execute("UPDATE events SET weight=? WHERE id=? AND weight IS NULL", (weight, key))
                if first_snapshot:
                    for key, weight in db.execute("SELECT id,weight FROM events WHERE settled=0 AND at<=?", (baseline,)).fetchall():
                        estimate = weight * last_rate if weight is not None and last_rate else None
                        db.execute("UPDATE events SET points=?,settled=1 WHERE id=?", (estimate, key))
                if snapshot and baseline is not None and snapshot["observed"] > baseline:
                    old_used, old_total = float(meta.get("used", 0)), float(meta.get("total", 0))
                    delta = snapshot["used"] - old_used
                    pending = list(db.execute("SELECT id,weight FROM events WHERE settled=0 AND at<=?", (snapshot["observed"],)))
                    if abs(snapshot["total"] - old_total) > 0.01 or delta < -0.005:
                        for key, weight in pending:
                            estimate = weight * last_rate if weight is not None and last_rate else None
                            db.execute("UPDATE events SET points=?,settled=1 WHERE id=?", (estimate, key))
                    elif delta > 0.005:
                        weight_total = sum(weight for _, weight in pending if weight is not None and weight > 0)
                        if weight_total > 0 and all(weight is not None for _, weight in pending):
                            last_rate = delta / weight_total
                            for key, weight in pending:
                                db.execute("UPDATE events SET points=?,settled=1 WHERE id=?", (weight * last_rate, key))
                    meta.update(snapshot)
                    meta["lastRate"] = last_rate
                if baseline is not None or snapshot is not None:
                    meta["ledgerTracked"] = True
                for key, value in meta.items():
                    db.execute("INSERT OR REPLACE INTO meta VALUES (?,?)", (key, json.dumps(value, allow_nan=False)))
                rows = list(db.execute("SELECT at,model,weight,points,settled FROM events"))
        now = now.astimezone(TZ)
        today = now.replace(hour=0, minute=0, second=0, microsecond=0)
        starts = {"today": today, "week": today - timedelta(days=today.weekday()), "month": today.replace(day=1)}
        output = {period: {} for period in starts}
        for at, model, weight, points, settled in rows:
            dt = datetime.fromtimestamp(at, TZ)
            if dt > now:
                continue
            estimated = points if settled else (weight * last_rate if weight is not None and last_rate else None)
            for period, start in starts.items():
                if dt < start:
                    continue
                if model not in output[period]:
                    output[period][model] = 0.0
                if estimated is None or output[period][model] is None:
                    output[period][model] = None
                else:
                    output[period][model] += estimated
        return output
