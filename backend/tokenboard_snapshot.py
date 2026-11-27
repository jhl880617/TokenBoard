#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Temporary, removable usage snapshots for sessions deleted from local sources.

This small SQLite file is an append/update ledger, not a permanent analytics
system. Disable it in tokenboard_usage.py when OpenCode is later replaced by
OpenCodex; retain or trash the snapshot file only after deciding whether its
deleted-session totals are still needed.
"""

from __future__ import annotations

import hashlib
import json
import os
import sqlite3
import stat
import time
from pathlib import Path

SCHEMA = 1

_CREATE_SQL = """
CREATE TABLE IF NOT EXISTS usage_snapshots (
    source TEXT NOT NULL,
    session_id TEXT NOT NULL,
    record_id TEXT NOT NULL,
    occurred_at REAL NOT NULL,
    period_day TEXT NOT NULL,
    period_week_start TEXT NOT NULL,
    period_month TEXT NOT NULL,
    provider TEXT NOT NULL,
    model TEXT NOT NULL,
    request_count INTEGER NOT NULL,
    input_tokens REAL,
    output_tokens REAL,
    reasoning_tokens REAL,
    cache_read_tokens REAL,
    cache_write_tokens REAL,
    total_tokens REAL,
    recorded_cost_usd REAL,
    captured_cost_cny REAL,
    usage_json TEXT NOT NULL,
    breakdown_json TEXT NOT NULL,
    usage_hash TEXT NOT NULL,
    captured_at REAL NOT NULL,
    PRIMARY KEY (source, session_id, record_id)
)
"""


class SnapshotError(RuntimeError):
    """Snapshot storage is unavailable or has an unsupported schema."""


def _canonical(value):
    return json.dumps(value, ensure_ascii=False, sort_keys=True,
                      separators=(",", ":"), allow_nan=False)


def _ensure_private_file(path):
    path = os.path.abspath(path)
    directory = os.path.dirname(path)
    os.makedirs(directory, mode=0o700, exist_ok=True)
    try:
        current = os.lstat(path)
    except FileNotFoundError:
        try:
            fd = os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
        except FileExistsError:
            current = os.lstat(path)
        else:
            os.close(fd)
            current = os.lstat(path)
    if stat.S_ISLNK(current.st_mode) or not stat.S_ISREG(current.st_mode):
        raise SnapshotError("snapshot path is not a regular file")
    os.chmod(path, 0o600)
    return path


def _connect_write(path):
    path = _ensure_private_file(path)
    conn = None
    try:
        conn = sqlite3.connect(path, timeout=10.0)
        conn.execute("PRAGMA busy_timeout=10000")
        conn.execute("PRAGMA journal_mode=DELETE")
        conn.execute("PRAGMA synchronous=FULL")
        conn.execute("PRAGMA foreign_keys=ON")
        conn.execute("CREATE TABLE IF NOT EXISTS snapshot_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)")
        conn.execute(_CREATE_SQL)
        row = conn.execute("SELECT value FROM snapshot_meta WHERE key='schema'").fetchone()
        if row is None:
            conn.execute("INSERT INTO snapshot_meta(key,value) VALUES('schema',?)", (str(SCHEMA),))
        elif row[0] != str(SCHEMA):
            raise SnapshotError("unsupported snapshot schema")
        conn.commit()
        return conn
    except sqlite3.Error as exc:
        if conn is not None:
            conn.close()
        raise SnapshotError("cannot open snapshot database") from exc
    except Exception:
        if conn is not None:
            conn.close()
        raise


def _usage_hash(record):
    fields = (
        "source", "session_id", "record_id", "occurred_at", "period_day",
        "period_week_start", "period_month", "provider", "model",
        "request_count", "recorded_cost_usd", "captured_cost_cny", "usage", "breakdown",
    )
    payload = {key: record.get(key) for key in fields}
    try:
        encoded = _canonical(payload).encode("utf-8")
    except (TypeError, ValueError) as exc:
        raise SnapshotError("snapshot record is not JSON-safe") from exc
    return hashlib.sha256(encoded).hexdigest()


def upsert(path, records, live_sessions=None):
    """Persist changed rows and reconcile snapshots for currently live sessions."""
    records = list(records)
    live_sessions = {
        str(source): {str(session_id) for session_id in session_ids}
        for source, session_ids in (live_sessions or {}).items()
        if source in ("opencode", "codex")
    }
    if not records and not any(live_sessions.values()):
        return {"seen": 0, "changed": 0, "total": count(path)}

    conn = _connect_write(path)
    changed = 0
    removed = 0
    try:
        conn.execute("BEGIN IMMEDIATE")
        conn.execute("""CREATE TEMP TABLE expected_records (
                          source TEXT NOT NULL, session_id TEXT NOT NULL,
                          record_id TEXT NOT NULL,
                          PRIMARY KEY(source,session_id,record_id))""")
        conn.execute("""CREATE TEMP TABLE live_sessions (
                          source TEXT NOT NULL, session_id TEXT NOT NULL,
                          PRIMARY KEY(source,session_id))""")
        conn.executemany(
            "INSERT OR IGNORE INTO live_sessions(source,session_id) VALUES(?,?)",
            ((source, session_id) for source, ids in live_sessions.items() for session_id in ids),
        )
        for record in records:
            source = str(record.get("source") or "")
            if source not in ("opencode", "codex"):
                raise SnapshotError("unsupported snapshot source")
            session_id = str(record.get("session_id") or "")
            record_id = str(record.get("record_id") or "")
            if not session_id or not record_id:
                raise SnapshotError("snapshot session/record ID is missing")
            usage = record.get("usage") or {}
            breakdown = record.get("breakdown") or {}
            encoded_usage = _canonical(usage)
            encoded_breakdown = _canonical(breakdown)
            normalized = dict(record)
            normalized.update({
                "source": source,
                "session_id": session_id,
                "record_id": record_id,
                "usage": usage,
                "breakdown": breakdown,
            })
            digest = _usage_hash(normalized)
            conn.execute(
                "INSERT OR IGNORE INTO expected_records(source,session_id,record_id) VALUES(?,?,?)",
                (source, session_id, record_id),
            )
            values = (
                source, session_id, record_id, float(record["occurred_at"]),
                str(record["period_day"]), str(record["period_week_start"]),
                str(record["period_month"]), str(record["provider"]),
                str(record["model"]), int(record.get("request_count", 1)),
                breakdown.get("input_tokens"), breakdown.get("output_tokens"),
                breakdown.get("reasoning_tokens"), breakdown.get("cache_read_tokens"),
                breakdown.get("cache_write_tokens"), breakdown.get("total_tokens"),
                record.get("recorded_cost_usd"), record.get("captured_cost_cny"),
                encoded_usage, encoded_breakdown, digest, float(record.get("captured_at") or time.time()),
            )
            cur = conn.execute(
                """INSERT INTO usage_snapshots (
                       source,session_id,record_id,occurred_at,period_day,period_week_start,
                       period_month,provider,model,request_count,input_tokens,output_tokens,
                       reasoning_tokens,cache_read_tokens,cache_write_tokens,total_tokens,
                       recorded_cost_usd,captured_cost_cny,usage_json,breakdown_json,usage_hash,captured_at
                   ) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                   ON CONFLICT(source,session_id,record_id) DO UPDATE SET
                       occurred_at=excluded.occurred_at,
                       period_day=excluded.period_day,
                       period_week_start=excluded.period_week_start,
                       period_month=excluded.period_month,
                       provider=excluded.provider,
                       model=excluded.model,
                       request_count=excluded.request_count,
                       input_tokens=excluded.input_tokens,
                       output_tokens=excluded.output_tokens,
                       reasoning_tokens=excluded.reasoning_tokens,
                       cache_read_tokens=excluded.cache_read_tokens,
                       cache_write_tokens=excluded.cache_write_tokens,
                       total_tokens=excluded.total_tokens,
                       recorded_cost_usd=excluded.recorded_cost_usd,
                       captured_cost_cny=excluded.captured_cost_cny,
                       usage_json=excluded.usage_json,
                       breakdown_json=excluded.breakdown_json,
                       usage_hash=excluded.usage_hash,
                       captured_at=excluded.captured_at
                   WHERE usage_snapshots.usage_hash != excluded.usage_hash""",
                values,
            )
            changed += max(0, cur.rowcount)
        cur = conn.execute(
            """DELETE FROM usage_snapshots
                 WHERE EXISTS (
                     SELECT 1 FROM live_sessions l
                      WHERE l.source=usage_snapshots.source
                        AND l.session_id=usage_snapshots.session_id
                 )
                   AND NOT EXISTS (
                     SELECT 1 FROM expected_records e
                      WHERE e.source=usage_snapshots.source
                        AND e.session_id=usage_snapshots.session_id
                        AND e.record_id=usage_snapshots.record_id
                   )"""
        )
        removed = max(0, cur.rowcount)
        conn.commit()
    except SnapshotError:
        conn.rollback()
        raise
    except (sqlite3.Error, KeyError, TypeError, ValueError) as exc:
        conn.rollback()
        if isinstance(exc, SnapshotError):
            raise
        raise SnapshotError("cannot update snapshot database") from exc
    finally:
        conn.close()
        try:
            os.chmod(path, 0o600)
        except OSError:
            pass
    return {"seen": len(records), "changed": changed, "removed": removed,
            "total": count(path)}


def deleted_records(path, live_sessions):
    """Return stored rows only for sessions absent from their live source."""
    if not os.path.isfile(path):
        return []
    uri = Path(os.path.abspath(path)).as_uri() + "?mode=ro"
    conn = None
    try:
        conn = sqlite3.connect(uri, uri=True, timeout=5.0)
        conn.execute("PRAGMA query_only=ON")
        conn.execute("PRAGMA busy_timeout=5000")
        schema = conn.execute("SELECT value FROM snapshot_meta WHERE key='schema'").fetchone()
        if schema is None or schema[0] != str(SCHEMA):
            raise SnapshotError("unsupported snapshot schema")
        out = []
        for source in ("opencode", "codex"):
            active = sorted((live_sessions or {}).get(source, set()))
            params = [source]
            where = "source=?"
            if active and len(active) <= 900:
                where += " AND session_id NOT IN (%s)" % ",".join("?" for _ in active)
                params.extend(active)
            rows = conn.execute(
                """SELECT source,session_id,record_id,occurred_at,period_day,period_week_start,
                          period_month,provider,model,request_count,recorded_cost_usd,
                          captured_cost_cny,usage_json,breakdown_json
                     FROM usage_snapshots WHERE """ + where +
                " ORDER BY occurred_at,source,session_id,record_id",
                params,
            )
            for row in rows:
                (row_source, session_id, record_id, occurred_at, period_day, period_week_start,
                 period_month, provider, model, request_count, recorded_cost_usd,
                 captured_cost_cny, usage_json, breakdown_json) = row
                if session_id in (live_sessions or {}).get(row_source, set()):
                    continue
                try:
                    usage = json.loads(usage_json)
                    breakdown = json.loads(breakdown_json)
                except (TypeError, ValueError) as exc:
                    raise SnapshotError("snapshot record is malformed") from exc
                out.append({
                    "source": row_source,
                    "session_id": session_id,
                    "record_id": record_id,
                    "occurred_at": occurred_at,
                    "period_day": period_day,
                    "period_week_start": period_week_start,
                    "period_month": period_month,
                    "provider": provider,
                    "model": model,
                    "request_count": request_count,
                    "recorded_cost_usd": recorded_cost_usd,
                    "captured_cost_cny": captured_cost_cny,
                    "usage": usage,
                    "breakdown": breakdown,
                })
        return out
    except sqlite3.Error as exc:
        raise SnapshotError("cannot read snapshot database") from exc
    finally:
        if conn is not None:
            conn.close()


def count(path):
    """Count persisted records without exposing record identifiers."""
    if not os.path.isfile(path):
        return 0
    uri = Path(os.path.abspath(path)).as_uri() + "?mode=ro"
    conn = None
    try:
        conn = sqlite3.connect(uri, uri=True, timeout=5.0)
        conn.execute("PRAGMA query_only=ON")
        row = conn.execute("SELECT COUNT(*) FROM usage_snapshots").fetchone()
        return int(row[0])
    except sqlite3.Error as exc:
        raise SnapshotError("cannot count snapshot database") from exc
    finally:
        if conn is not None:
            conn.close()
