"""Native multi-CLI usage readers for TokenBoard, free of third-party aggregator dependencies.

Session content is never retained: only turn model IDs and numeric token/usage metadata
are kept in memory. Historical deleted Codex snapshots are preserved cleanly in SQLite.
"""
from __future__ import annotations

import hashlib
import json
import math
import os
import re
import shutil
import sqlite3
import tempfile
import threading
from contextlib import closing, contextmanager
from datetime import datetime, timedelta, timezone
from pathlib import Path
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

if __package__:
    from . import tokenboard_snapshot
else:
    import tokenboard_snapshot

def _local_zone():
    # astimezone().tzinfo 仅保存当前偏移量，不能据此回算夏令时切换前的日期。
    zone = os.environ.get("TZ", "").lstrip(":") or os.path.realpath("/etc/localtime")
    try:
        return ZoneInfo(zone.split("/zoneinfo/")[-1])
    except (ValueError, ZoneInfoNotFoundError):
        return datetime.now().astimezone().tzinfo or timezone.utc


TZ = _local_zone()


def _epoch(value):
    if isinstance(value, (int, float)) and not isinstance(value, bool):
        return float(value) / 1000.0 if value > 10**11 else float(value)
    try:
        parsed = datetime.fromisoformat(str(value).replace("Z", "+00:00"))
        return parsed.timestamp() if parsed.tzinfo else None
    except (AttributeError, TypeError, ValueError, OverflowError):
        return None


def _integer(value):
    return max(0, int(value)) if isinstance(value, (int, float)) and not isinstance(value, bool) and 0 <= value < 10**18 else 0


def _counts(usage):
    inp = _integer(usage.get("input_tokens", usage.get("inputTokens")))
    out = _integer(usage.get("output_tokens", usage.get("outputTokens")))
    read = min(inp, _integer(usage.get("cached_input_tokens", usage.get("cachedInputTokens",
               usage.get("cache_read_input_tokens", usage.get("cacheReadInputTokens", 0))))))
    write = min(inp - read, _integer(usage.get("cache_write_input_tokens",
                usage.get("cacheCreationInputTokens", usage.get("cache_creation_input_tokens", 0)))))
    raw_reasoning = usage.get("reasoning_output_tokens", usage.get("reasoningOutputTokens"))
    reasoning = min(out, _integer(raw_reasoning)) if raw_reasoning is not None else None
    # 缓存属于输入，推理属于输出，汇总字段可能重复包含它们。
    total = inp + out
    return {"input": inp, "output": out, "cache_read": read, "cache_write": write,
            "reasoning": reasoning, "total": total}


# 展示渠道名映射；providerID 仍保留小写规范标识。
CHANNEL_LABELS = {
    "codex": "Codex",
    "claude-code": "Claude Code",
    "claude": "Claude",
    "antigravity": "Antigravity",
    "grok": "Grok",
    "workbuddy": "WorkBuddy",
    "pi": "Pi",
    "kiro": "Kiro",
    "devin": "Devin",
}


def channel_label(channel, provider=None):
    # 仅修正 Codex 账本的默认展示名，保留真实渠道和计价键。
    if provider in ("codex", "openai-codex") and channel == "OpenAI":
        return "Codex"
    return CHANNEL_LABELS.get(channel, channel)


def _channel(model):
    return model.split("/", 1)[0] if "/" in model else ("未知" if model == "unknown" else "OpenAI")


def _row_channel(row):
    channel = row.get("channel")
    if isinstance(channel, str) and channel:
        return channel
    return _channel(str(row.get("model") or "unknown"))


def _row_provider(row):
    provider = row.get("provider")
    if isinstance(provider, str) and provider:
        return provider.casefold()
    channel = _row_channel(row)
    return "codex" if channel == "OpenAI" else channel.casefold()


def _origin(driver, path):
    # 与手机端对 T3 sourcePath 的摘要方式一致，不发送本地目录名称。
    return driver + ":" + hashlib.sha256(os.path.abspath(path).encode()).hexdigest()[:24]


def model_usage_id(item):
    key = item["provider"] + ":" + item["model"]
    return key + "|" + item["origin"] if item.get("origin") else key


class CodexUsageReader:
    def __init__(self, sessions_dir, snapshot_path=None, native_snapshot_path=None):
        self.sessions_dir = Path(sessions_dir)
        self.origin = _origin("codex", self.sessions_dir)
        self.snapshot_path = Path(snapshot_path) if snapshot_path else None
        self.native_snapshot_path = Path(native_snapshot_path) if native_snapshot_path else None
        self._files = {}
        self._snapshot_signature = None
        self._archived_rows = None
        self._lock = threading.Lock()

    def _native_signature(self):
        if self.native_snapshot_path is None:
            return None
        signature = []
        for suffix in ("", "-wal", "-shm"):
            try:
                stat = Path(str(self.native_snapshot_path) + suffix).stat()
                signature.append((stat.st_ino, stat.st_size, stat.st_mtime_ns))
            except FileNotFoundError:
                signature.append(None)
        return tuple(signature) if signature[0] is not None else None

    def _read_file(self, path):
        before = path.stat()
        contexts, events, legacy = {}, [], []
        session = str(path.relative_to(self.sessions_dir))
        session_id, current_turn, current_model = session, "", "unknown"
        fork_time = last_counter = None
        request_turns = set()
        seen_responses = set()
        with path.open("rb") as source:
            for line in source:
                # 大段对话和工具输出与用量无关。转义字段及宽字符编码仍交给 JSON 解码器。
                if (b"turn_context" not in line and b"token_usage_record" not in line
                        and b"token_count" not in line and b"session_meta" not in line
                        and b"\\u" not in line and b"\x00" not in line):
                    continue
                try:
                    event = json.loads(line)
                except (ValueError, UnicodeError):
                    continue
                if not isinstance(event, dict) or not isinstance(event.get("payload"), dict):
                    continue
                payload = event["payload"]
                if event.get("type") == "session_meta":
                    session_id = str(payload.get("id") or payload.get("session_id") or session_id)
                    if payload.get("forked_from_id"):
                        fork_time = _epoch(event.get("timestamp"))
                elif event.get("type") == "turn_context":
                    current_turn = str(payload.get("turn_id") or "")
                    current_model = str(payload.get("model") or current_model)
                    if current_turn:
                        contexts[current_turn] = current_model
                elif event.get("type") == "token_usage_record":
                    at = _epoch(event.get("timestamp"))
                    usage = payload.get("usage")
                    if at is None or not isinstance(usage, dict) or (fork_time is not None and at < fork_time):
                        continue
                    turn = str(payload.get("turn_id") or current_turn)
                    counts = _counts(usage)
                    if not counts["total"]:
                        continue
                    response = payload.get("response_id")
                    if isinstance(response, str) and response:
                        if (session_id, response) in seen_responses:
                            continue
                        seen_responses.add((session_id, response))
                    request_turns.add(turn)
                    events.append((at, turn, counts, current_model))
                elif payload.get("type") == "token_count":
                    info = payload.get("info")
                    at = _epoch(event.get("timestamp"))
                    if not isinstance(info, dict) or at is None or (fork_time is not None and at < fork_time):
                        continue
                    last = info.get("last_token_usage")
                    if not isinstance(last, dict) or current_model == "unknown":
                        continue
                    counts = _counts(last)
                    if not counts["total"] or last.get("total_tokens", counts["total"]) != counts["total"]:
                        continue
                    counter = info.get("total_token_usage")
                    signature = (counter is not None, _counts(counter) if isinstance(counter, dict) else counts)
                    if signature != last_counter:
                        legacy.append((at, current_turn, counts, current_model))
                    last_counter = signature
        after = path.stat()
        if (before.st_ino, before.st_size, before.st_mtime_ns) != (after.st_ino, after.st_size, after.st_mtime_ns):
            raise RuntimeError("Codex 会话在读取期间发生变化，请重试")
        # 新旧协议可能在同一轮中同时写入。优先逐请求记录，仅缺失的轮次使用旧计数。
        events.extend(row for row in legacy if row[1] not in request_turns)
        occurrences = {}
        rows = []
        for at, turn, counts, model in events:
            identity = json.dumps([at, turn], ensure_ascii=False, separators=(",", ":"), default=str)
            digest = hashlib.sha256(identity.encode("utf-8")).hexdigest()
            occurrence = occurrences.get(digest, 0)
            occurrences[digest] = occurrence + 1
            record_id = hashlib.sha256((digest + ":" + str(occurrence)).encode("ascii")).hexdigest()
            rows.append({"at": at, "model": contexts.get(turn, model),
                         "session": session, "record_id": record_id, "origin": self.origin, **counts})
        return (after.st_ino, after.st_size, after.st_mtime_ns), rows

    def _read_stable_file(self, path):
        for attempt in range(3):
            try:
                return self._read_file(path)
            except RuntimeError:
                if attempt == 2:
                    raise

    def _historical(self, live, path):
        if path is None or not path.is_file():
            return []
        uri = path.resolve().as_uri() + "?mode=ro"
        with closing(sqlite3.connect(uri, uri=True, timeout=5)) as db:
            db.execute("PRAGMA query_only=ON")
            rows = db.execute("SELECT session_id,record_id,occurred_at,model,usage_json,request_count "
                              "FROM usage_snapshots WHERE source=?", ("codex",))
            out = []
            for session, record_id, at, model, raw, requests in rows:
                if session in live:
                    continue
                try:
                    usage = json.loads(raw)
                    if not isinstance(usage, dict):
                        raise ValueError("invalid usage")
                except (ValueError, TypeError) as exc:
                    raise RuntimeError("历史用量快照格式错误") from exc
                out.append({"at": at, "model": str(model or "unknown"), "session": session, "record_id": record_id,
                            "requests": max(1, _integer(requests)), "origin": self.origin, **_counts(usage)})
            return out

    def records(self, now=None):
        now = (now or datetime.now(timezone.utc)).timestamp()
        with self._lock:
            if not self.sessions_dir.is_dir():
                history = {}
                for path in (self.snapshot_path, self.native_snapshot_path):
                    for row in self._historical(set(), path):
                        history[(row["session"], row["record_id"])] = row
                return [row for row in history.values() if row["at"] <= now + 60]
            files = []
            def walk_error(exc):
                raise RuntimeError("无法完整枚举 Codex 会话目录") from exc
            for directory, _, names in os.walk(self.sessions_dir, onerror=walk_error):
                files.extend(Path(directory) / name for name in names if name.endswith(".jsonl"))
            live = {str(path.relative_to(self.sessions_dir)) for path in files}
            next_cache, rows, changed = {}, [], set()
            for path in files:
                try:
                    stat = path.stat()
                    stamp = (stat.st_ino, stat.st_size, stat.st_mtime_ns)
                    cached = self._files.get(path)
                    if cached is None or cached[0] != stamp:
                        cached = self._read_stable_file(path)
                        changed.add(str(path.relative_to(self.sessions_dir)))
                    next_cache[path] = cached
                    rows.extend(cached[1])
                except OSError as exc:
                    raise RuntimeError("Codex 会话读取失败，请重试") from exc
            same_files = next_cache.keys() == self._files.keys()
            unchanged = same_files and not changed
            signature = self._native_signature()
            snapshot_current = signature is not None and signature == self._snapshot_signature
            if self.native_snapshot_path is not None and not (unchanged and snapshot_current):
                # 只对变化的完整会话做替换。数据库被外部修改、文件移除时完整对账。
                incremental = snapshot_current and self._files.keys() <= next_cache.keys()
                reconcile = changed if incremental else live
                snapshots = []
                for row in rows:
                    if row["session"] not in reconcile:
                        continue
                    dt = datetime.fromtimestamp(row["at"], TZ)
                    usage = {"inputTokens": row["input"], "outputTokens": row["output"],
                             "cachedInputTokens": row["cache_read"], "cacheCreationInputTokens": row["cache_write"],
                             "totalTokens": row["total"]}
                    if row["reasoning"] is not None:
                        usage["reasoningOutputTokens"] = row["reasoning"]
                    snapshots.append({"source": "codex", "session_id": row["session"],
                        "record_id": row["record_id"], "occurred_at": row["at"],
                        "period_day": dt.date().isoformat(),
                        "period_week_start": (dt - timedelta(days=dt.weekday())).date().isoformat(),
                        "period_month": dt.strftime("%Y-%m"), "provider": "codex", "model": row["model"],
                        "request_count": 1, "usage": usage, "breakdown": {}, "captured_at": now})
                tokenboard_snapshot.upsert(str(self.native_snapshot_path), snapshots, {"codex": reconcile})
            # 仅当外部快照未启用、会话集合及数据库均未被外部改动时复用历史。
            if self.snapshot_path is None and snapshot_current and same_files and self._archived_rows is not None:
                rows.extend(self._archived_rows)
            else:
                history = {}
                for path in (self.snapshot_path, self.native_snapshot_path):
                    for row in self._historical(live, path):
                        history[(row["session"], row["record_id"])] = row
                self._archived_rows = tuple(history.values())
                rows.extend(self._archived_rows)
            self._files = next_cache
            self._snapshot_signature = self._native_signature()
            return [row for row in rows if row["at"] <= now + 60]


class NativeClaudeCodeUsageReader:
    """Directly read Claude Code usage from ~/.claude/projects/**/*.jsonl."""

    def __init__(self, projects_dir=None):
        self.projects_dir = Path(projects_dir) if projects_dir is not None else (Path.home() / ".claude/projects")
        self.origin = _origin("claude", self.projects_dir)
        self._lock = threading.Lock()
        self._cache = {}

    def _read_file(self, path, rel_session):
        by_id = {}
        order = []
        with path.open(encoding="utf-8", errors="ignore") as handle:
            for line_no, raw in enumerate(handle, 1):
                if '"usage"' not in raw:
                    continue
                try:
                    event = json.loads(raw)
                except ValueError:
                    continue
                if not isinstance(event, dict) or event.get("type", "assistant") != "assistant":
                    continue
                msg = event.get("message") if isinstance(event.get("message"), dict) else None
                if msg is None:
                    continue
                usage = msg.get("usage")
                if not isinstance(usage, dict):
                    continue
                at = _epoch(event.get("timestamp") or msg.get("timestamp"))
                if at is None:
                    continue
                model = str(msg.get("model") or event.get("model") or "").strip()
                if not model or model == "<synthetic>":
                    continue
                # Claude Code / Anthropic usage.input_tokens excludes cached tokens.
                uncached_in = _integer(usage.get("input_tokens", usage.get("inputTokens")))
                cache_read = _integer(usage.get("cache_read_input_tokens", usage.get("cacheReadInputTokens", 0)))
                cache_write = _integer(usage.get("cache_creation_input_tokens", usage.get("cacheCreationInputTokens", 0)))
                out = _integer(usage.get("output_tokens", usage.get("outputTokens")))
                total_input = uncached_in + cache_read + cache_write
                total = total_input + out
                if total <= 0:
                    continue
                ids = (msg.get("id"), event.get("requestId"))
                dedup_key = json.dumps(ids) if any(ids) else str(event.get("uuid") or f"{rel_session}:{line_no}")
                row = {
                    "at": at,
                    "model": f"claude-code/{model}" if "/" not in model else model,
                    "session": f"claude-code:{rel_session}",
                    "record_id": f"claude-code:{dedup_key}",
                    "requests": 1,
                    "origin": self.origin,
                    "reported_cost_usd": event.get("costUSD"),
                    "channel": "claude-code",
                    "provider": "claude-code",
                    "price_provider": "claude-code",
                    "client": "claude-code",
                    "input": total_input,
                    "output": out,
                    "cache_read": cache_read,
                    "cache_write": cache_write,
                    "reasoning": None,
                    "total": total,
                }
                if dedup_key not in by_id:
                    order.append(dedup_key)
                by_id[dedup_key] = row
        return [by_id[k] for k in order]

    def records(self, now=None):
        now_ts = (now or datetime.now(timezone.utc)).timestamp()
        with self._lock:
            if self.projects_dir.is_file():
                files = [(self.projects_dir, self.projects_dir.name)]
            elif self.projects_dir.is_dir():
                files = []
                for directory, _, names in os.walk(self.projects_dir):
                    for name in names:
                        if name.endswith(".jsonl"):
                            p = Path(directory) / name
                            files.append((p, str(p.relative_to(self.projects_dir))))
            else:
                return []
            live = set()
            all_rows = []
            for path, rel in files:
                try:
                    st = path.stat()
                except OSError:
                    continue
                key = str(path)
                live.add(key)
                sig = (st.st_ino, st.st_size, st.st_mtime_ns)
                cached = self._cache.get(key)
                if cached is None or cached[0] != sig:
                    try:
                        parsed = self._read_file(path, rel)
                    except OSError:
                        continue
                    self._cache[key] = (sig, parsed)
                    cached = self._cache[key]
                all_rows.extend(cached[1])
            for stale in list(self._cache.keys()):
                if stale not in live:
                    del self._cache[stale]
            # 同一请求也可能出现在子代理或分叉的转录副本中。
            unique = {}
            for row in all_rows:
                if row["at"] <= now_ts + 60:
                    prior = unique.get(row["record_id"])
                    if prior is None or row["total"] > prior["total"]:
                        unique[row["record_id"]] = row
            return list(unique.values())


# Compatible symbol name for callers/tests referencing ClaudeCodeUsageReader
ClaudeCodeUsageReader = NativeClaudeCodeUsageReader


class GrokUsageReader:
    """Directly read Grok CLI per-turn and session token usage from ~/.grok/sessions/**/usage.json."""

    def __init__(self, sessions_dir=None):
        self.sessions_dir = Path(sessions_dir) if sessions_dir is not None else (Path.home() / ".grok/sessions")
        self.origin = _origin("grok", self.sessions_dir)
        self._lock = threading.Lock()
        self._cache = {}

    def _read_usage_block(self, *, session_id, rel_session, block_key, at, model_usage):
        rows = []
        if not isinstance(model_usage, dict) or at is None:
            return rows
        for raw_model, stats in model_usage.items():
            if not isinstance(stats, dict):
                continue
            model_id = str(raw_model or "").strip()
            if not model_id:
                continue
            # Grok usage.json: inputTokens includes cachedReadTokens (inputTokens + outputTokens == totalTokens).
            inp = _integer(stats.get("inputTokens"))
            out = _integer(stats.get("outputTokens"))
            read = min(inp, _integer(stats.get("cachedReadTokens")))
            write = min(max(0, inp - read), _integer(stats.get("cacheCreationTokens")))
            raw_reasoning = stats.get("reasoningTokens")
            reasoning = min(out, _integer(raw_reasoning)) if raw_reasoning is not None else None
            total = inp + out
            if total <= 0:
                continue
            requests = max(1, _integer(stats.get("modelCalls", 1)))
            rows.append({
                "at": at,
                "model": f"grok/{model_id}" if "/" not in model_id else model_id,
                "session": f"grok:{rel_session}",
                "record_id": f"grok:{session_id}:{block_key}:{model_id}",
                "requests": requests,
                "origin": self.origin,
                "channel": "grok",
                "provider": "grok",
                "price_provider": "grok",
                "input": inp,
                "output": out,
                "cache_read": read,
                "cache_write": write,
                "reasoning": reasoning,
                "total": total,
            })
        return rows

    def _read_file(self, path, rel_session):
        data = json.loads(path.read_text(encoding="utf-8", errors="ignore"))
        if not isinstance(data, dict):
            return []
        session_id = str(data.get("sessionId") or path.parent.name or rel_session)
        fallback_at = _epoch(data.get("updatedAt"))
        turns = data.get("turns")
        rows = []
        if isinstance(turns, list) and turns:
            for idx, turn in enumerate(turns, 1):
                if not isinstance(turn, dict):
                    continue
                turn_no = turn.get("turnNumber") if turn.get("turnNumber") is not None else idx
                turn_at = _epoch(turn.get("endedAt")) or fallback_at
                rows.extend(
                    self._read_usage_block(
                        session_id=session_id,
                        rel_session=rel_session,
                        block_key=f"turn-{turn_no}",
                        at=turn_at,
                        model_usage=turn.get("modelUsage"),
                    )
                )
        if not rows and isinstance(data.get("session"), dict):
            rows.extend(
                self._read_usage_block(
                    session_id=session_id,
                    rel_session=rel_session,
                    block_key="session",
                    at=fallback_at,
                    model_usage=data["session"].get("modelUsage"),
                )
            )
        return rows

    def records(self, now=None):
        now_ts = (now or datetime.now(timezone.utc)).timestamp()
        with self._lock:
            if not self.sessions_dir.is_dir():
                return []
            files = []
            for directory, _, names in os.walk(self.sessions_dir):
                for name in names:
                    if name == "usage.json":
                        files.append(Path(directory) / name)
            live = set()
            all_rows = []
            for path in files:
                try:
                    st = path.stat()
                except OSError:
                    continue
                key = str(path)
                live.add(key)
                sig = (st.st_ino, st.st_size, st.st_mtime_ns)
                cached = self._cache.get(key)
                if cached is None or cached[0] != sig:
                    try:
                        parsed = self._read_file(path, str(path.relative_to(self.sessions_dir)))
                    except (OSError, ValueError):
                        continue
                    self._cache[key] = (sig, parsed)
                    cached = self._cache[key]
                all_rows.extend(cached[1])
            for stale in list(self._cache.keys()):
                if stale not in live:
                    del self._cache[stale]
            return [row for row in all_rows if row["at"] <= now_ts + 60]


_AGY_ROLE_MODELS = {
    "gemini-pro-orchestrator-neon": "gemini-4-neon",
    "gemini-flash-worker-agy": "gemini-4-hydrogen",
    "orchestrator (neon)": "gemini-4-neon",
    "gemini 4 hydrogen (orchestrator)": "gemini-4-hydrogen",
}


def _agy_proto_field(data, target):
    """Read a single protobuf field without decoding session content."""
    def varint(offset):
        value = 0
        for shift in range(0, 70, 7):
            byte = data[offset]
            offset += 1
            value |= (byte & 127) << shift
            if byte < 128:
                return value, offset
        raise ValueError("无效的 protobuf 整数")

    offset = 0
    while offset < len(data):
        key, offset = varint(offset)
        field, wire = divmod(key, 8)
        if wire == 0:
            value, offset = varint(offset)
            if field == target:
                return value
        elif wire == 2:
            size, offset = varint(offset)
            end = offset + size
            if end > len(data):
                raise ValueError("protobuf 字段不完整")
            if field == target:
                return data[offset:end]
            offset = end
        elif wire in (1, 5):
            offset += 8 if wire == 1 else 4
        else:
            raise ValueError("未知的 protobuf 字段类型")
    return None


@contextmanager
def _open_readonly_sqlite_snapshot(path: Path):
    """只读打开 SQLite 数据库：若存在非空 WAL，则复制主库与 WAL/SHM 到临时目录再只读回放，不锁定也不改动原文件。"""
    wal = Path(f"{path}-wal")
    has_wal = False
    try:
        has_wal = wal.is_file() and wal.stat().st_size > 0
    except OSError:
        has_wal = False
    if not has_wal:
        uri = path.absolute().as_uri() + "?mode=ro&immutable=1"
        with closing(sqlite3.connect(uri, uri=True)) as db:
            yield db
        return
    with tempfile.TemporaryDirectory(prefix="tb-sqlite-snap-") as tmp_dir:
        snap_db = Path(tmp_dir) / path.name
        shutil.copy2(path, snap_db)
        for suffix in ("-wal", "-shm"):
            sidecar = Path(f"{path}{suffix}")
            if sidecar.is_file():
                try:
                    shutil.copy2(sidecar, Path(f"{snap_db}{suffix}"))
                except OSError:
                    pass
        # 临时目录中的副本与原库完全隔离，允许 SQLite 正常恢复并回放拷贝过来的 WAL/SHM。
        with closing(sqlite3.connect(snap_db)) as db:
            yield db


def _agy_native_models(path, steps):
    models = {}
    if not steps or not path.is_file():
        return models
    try:
        with _open_readonly_sqlite_snapshot(path) as db:
            for step in steps:
                try:
                    source = db.execute("SELECT metadata FROM steps WHERE idx = ?", (step,)).fetchone()
                    link = _agy_proto_field(memoryview(source[0]), 20) if source and source[0] else None
                    if not isinstance(link, memoryview):
                        continue
                    generation = _agy_proto_field(link, 3)
                    native = db.execute("SELECT data FROM gen_metadata WHERE idx = ?", (generation or 0,)).fetchone()
                    if not native or not native[0]:
                        continue
                    response = _agy_proto_field(memoryview(native[0]), 1)
                    fallback = None
                    for field in (21, 19):
                        name = _agy_proto_field(response, field)
                        if not isinstance(name, memoryview) or len(name) > 128:
                            continue
                        name = bytes(name).decode("ascii", errors="replace").strip().casefold()
                        if name in _AGY_ROLE_MODELS:
                            fallback = _AGY_ROLE_MODELS[name]
                            continue
                        model = name.removesuffix(" (thinking)").replace(" ", "-")
                        if model in ("gemini-flash", "gemini-pro", "unknown") or "orchestrator" in model:
                            continue
                        if field == 21 and not any(ch.isdigit() for ch in model):
                            continue
                        if re.fullmatch(r"[a-z0-9][a-z0-9._/-]*", model):
                            models[step] = model
                            break
                    else:
                        if fallback:
                            models[step] = fallback
                except (IndexError, TypeError, ValueError, OverflowError):
                    continue
    except sqlite3.Error:
        pass
    return models


class AntigravityUsageReader:
    """Directly read Antigravity step usage from local transcript.jsonl files."""

    def __init__(self, brain_dirs=None):
        if brain_dirs is not None:
            self._explicit_dirs = [Path(d) for d in brain_dirs]
        else:
            self._explicit_dirs = None
        self._lock = threading.Lock()
        self._cache = {}

    def _resolve_dirs(self):
        if self._explicit_dirs is not None:
            return [d for d in self._explicit_dirs if d.is_dir()]
        home = Path.home()
        dirs = [
            home / ".gemini/antigravity-cli/brain",
            home / ".gemini/antigravity/brain",
        ]
        env_extra = os.environ.get("TOKENBOARD_ANTIGRAVITY_DIRS", "").strip()
        if env_extra:
            dirs.extend(Path(p).expanduser() for p in env_extra.split(os.pathsep) if p.strip())
        provider_root = home / ".t3/userdata/providers/antigravity"
        if provider_root.is_dir():
            for p in provider_root.glob("*/antigravity-acp/brain"):
                dirs.append(p)
        seen = set()
        out = []
        for d in dirs:
            try:
                resolved = str(d.resolve())
            except OSError:
                resolved = str(d)
            if d.is_dir() and resolved not in seen:
                seen.add(resolved)
                out.append(d)
        return out

    def _read_file(self, path, conv_id, db_path):
        rows = []
        role_steps = {}
        with path.open(encoding="utf-8", errors="ignore") as handle:
            for line_no, raw in enumerate(handle, 1):
                if '"input_tokens"' not in raw and '"output_tokens"' not in raw:
                    continue
                try:
                    event = json.loads(raw)
                except ValueError:
                    continue
                if not isinstance(event, dict):
                    continue
                model = str(event.get("model") or "").strip()
                at = _epoch(event.get("created_at") or event.get("timestamp"))
                if at is None:
                    continue
                # Verified against real logs: input_tokens is uncached input, separate from cache_read_tokens.
                uncached_in = _integer(event.get("input_tokens"))
                cache_read = _integer(event.get("cache_read_tokens"))
                cache_write = _integer(event.get("cache_write_tokens", event.get("cache_creation_tokens", 0)))
                out = _integer(event.get("output_tokens"))
                total_input = uncached_in + cache_read + cache_write
                total = total_input + out
                if total <= 0:
                    continue
                step_idx = event.get("step_index")
                label = model.split("/", 1)[-1].casefold()
                if label in _AGY_ROLE_MODELS or "orchestrator" in label or label in ("", "gemini-flash"):
                    if type(step_idx) is int and 0 <= step_idx < 2**63:
                        role_steps.setdefault(step_idx, []).append(len(rows))
                    model = _AGY_ROLE_MODELS.get(label, model)
                rows.append({
                    "at": at,
                    "model": model,
                    "session": f"antigravity:{conv_id}",
                    "record_id": f"agy:{conv_id}:{step_idx if step_idx is not None else line_no}",
                    "requests": 1,
                    "origin": "antigravity",
                    "channel": "antigravity",
                    "provider": "antigravity",
                    "price_provider": "antigravity",
                    "input": total_input,
                    "output": out,
                    "cache_read": cache_read,
                    "cache_write": cache_write,
                    "reasoning": None,
                    "total": total,
                })
        for step, model in _agy_native_models(db_path, role_steps).items():
            for index in role_steps[step]:
                rows[index]["model"] = model
        for row in rows:
            if row["model"] and "/" not in row["model"]:
                row["model"] = f"antigravity/{row['model']}"
        return [row for row in rows if row["model"]]

    def records(self, now=None):
        now_ts = (now or datetime.now(timezone.utc)).timestamp()
        with self._lock:
            dirs = self._resolve_dirs()
            if not dirs:
                return []
            live = set()
            seen_records = set()
            all_rows = []
            for root in dirs:
                for directory, _, names in os.walk(root):
                    for name in names:
                        if name != "transcript.jsonl":
                            continue
                        path = Path(directory) / name
                        try:
                            st = path.stat()
                        except OSError:
                            continue
                        key = str(path)
                        live.add(key)
                        # Use relative path from root (minus .system_generated/logs) as conversation identifier
                        try:
                            rel_parts = list(path.relative_to(root).parts)
                            conv_id = rel_parts[0] if len(rel_parts) >= 2 else str(path.parent.name)
                        except ValueError:
                            conv_id = str(path.parent.name)
                        db_path = root.parent / "conversations" / f"{conv_id}.db"
                        try:
                            db_st = db_path.stat()
                            db_sig = (db_st.st_ino, db_st.st_size, db_st.st_mtime_ns)
                        except OSError:
                            db_sig = None
                        sig = (st.st_ino, st.st_size, st.st_mtime_ns, db_sig)
                        cached = self._cache.get(key)
                        if cached is None or cached[0] != sig:
                            try:
                                parsed = self._read_file(path, conv_id, db_path)
                            except OSError:
                                continue
                            self._cache[key] = (sig, parsed)
                            cached = self._cache[key]
                        for row in cached[1]:
                            rid = row["record_id"]
                            if rid not in seen_records:
                                seen_records.add(rid)
                                all_rows.append(row)
            for stale in list(self._cache.keys()):
                if stale not in live:
                    del self._cache[stale]
            return [row for row in all_rows if row["at"] <= now_ts + 60]


class WorkBuddyGatewayUsageReader:
    """Directly read request-level token usage from an explicit WorkBuddy Gateway stats.json path."""

    def __init__(self, stats_path=None):
        env_path = os.environ.get("TOKENBOARD_WORKBUDDY_STATS", "").strip()
        self.stats_path = Path(stats_path) if stats_path is not None else (Path(env_path) if env_path else None)
        self._lock = threading.Lock()
        self._signature = None
        self._rows = []

    def is_available(self):
        return bool(self.stats_path and self.stats_path.is_file())

    def _read(self):
        data = json.loads(self.stats_path.read_text(encoding="utf-8", errors="ignore"))
        reqs = data.get("requests") if isinstance(data, dict) else None
        if not isinstance(reqs, list):
            return []
        rows = []
        for idx, req in enumerate(reqs):
            if not isinstance(req, dict):
                continue
            status = req.get("status")
            if status is not None and str(status) != "200":
                continue
            model = str(req.get("model") or "").strip()
            if not model:
                continue
            at = _epoch(req.get("at"))
            if at is None:
                continue
            inp = _integer(req.get("inputTokens"))
            out = _integer(req.get("outputTokens"))
            read = min(inp, _integer(req.get("cachedTokens")))
            total = max(inp + out, _integer(req.get("totalTokens")))
            if total <= 0:
                continue
            rows.append({
                "at": at,
                "model": f"workbuddy/{model}" if "/" not in model else model,
                "session": "workbuddy-gateway",
                "record_id": f"wb:{idx}:{req.get('at')}:{model}",
                "requests": 1,
                "origin": "workbuddy",
                "channel": "workbuddy",
                "provider": "workbuddy",
                "price_provider": "workbuddy",
                "input": inp,
                "output": out,
                "cache_read": read,
                "cache_write": 0,
                "reasoning": None,
                "total": total,
            })
        return rows

    def records(self, now=None):
        if not self.stats_path:
            return []
        now_ts = (now or datetime.now(timezone.utc)).timestamp()
        with self._lock:
            try:
                st = self.stats_path.stat()
            except OSError:
                return []
            sig = (st.st_ino, st.st_size, st.st_mtime_ns)
            if self._signature != sig:
                try:
                    self._rows = self._read()
                except (OSError, ValueError):
                    return []
                self._signature = sig
            return [row for row in self._rows if row["at"] <= now_ts + 60]


class PiUsageReader:
    """Read per-message token usage from ~/.pi/agent/sessions/**/*.jsonl."""

    def __init__(self, sessions_dir=None, skip_providers=()):
        self.sessions_dir = Path(sessions_dir) if sessions_dir is not None else (Path.home() / ".pi/agent/sessions")
        self.origin = _origin("pi", self.sessions_dir)
        self.skip_providers = {str(p).strip().casefold() for p in skip_providers if str(p).strip()}
        self._lock = threading.Lock()
        self._cache = {}

    def _read_file(self, path):
        rows = []
        session = str(path.relative_to(self.sessions_dir))
        with path.open(encoding="utf-8", errors="ignore") as handle:
            for line_no, raw in enumerate(handle, 1):
                if '"usage"' not in raw:
                    continue
                try:
                    event = json.loads(raw)
                except ValueError:
                    continue
                if not isinstance(event, dict):
                    continue
                msg = event.get("message") if isinstance(event.get("message"), dict) else event
                if not isinstance(msg, dict):
                    continue
                usage = msg.get("usage")
                if not isinstance(usage, dict):
                    continue
                prov = str(msg.get("provider") or "").strip().casefold()
                if prov in self.skip_providers:
                    continue
                if not prov:
                    prov = "pi"
                model = str(msg.get("responseModel") or msg.get("model") or "unknown").strip() or "unknown"
                inp = _integer(usage.get("input", usage.get("inputTokens")))
                out = _integer(usage.get("output", usage.get("outputTokens")))
                read = _integer(usage.get("cacheRead", usage.get("cachedInputTokens", 0)))
                write = _integer(usage.get("cacheWrite", usage.get("cacheCreationTokens", 0)))
                raw_reasoning = usage.get("reasoning", usage.get("reasoningTokens"))
                reasoning = min(out, _integer(raw_reasoning)) if raw_reasoning is not None else None
                # Pi reports input = uncached input, totalTokens = input + output + cacheRead + cacheWrite.
                total_input = inp + read + write
                total = total_input + out
                if total <= 0:
                    continue
                at = _epoch(event.get("timestamp") or msg.get("timestamp"))
                if at is None:
                    ts = msg.get("timestamp")
                    if isinstance(ts, (int, float)) and ts > 10**11:
                        at = float(ts) / 1000.0
                    elif isinstance(ts, (int, float)) and ts > 10**8:
                        at = float(ts)
                if at is None:
                    continue
                rows.append({
                    "at": at,
                    "model": f"{prov}/{model}" if "/" not in model else model,
                    "session": f"pi:{session}",
                    "record_id": f"pi:{session}:{line_no}",
                    "requests": 1,
                    "origin": self.origin,
                    "reported_cost_usd": usage["cost"].get("total") if isinstance(usage.get("cost"), dict) else None,
                    "channel": prov,
                    "provider": prov,
                    "price_provider": prov,
                    "input": total_input,
                    "output": out,
                    "cache_read": min(total_input, read),
                    "cache_write": min(max(0, total_input - read), write),
                    "reasoning": reasoning,
                    "total": total,
                })
        return rows

    def records(self, now=None):
        with self._lock:
            if not self.sessions_dir.is_dir():
                return []
            files = []
            for directory, _, names in os.walk(self.sessions_dir):
                for name in names:
                    if name.endswith(".jsonl"):
                        files.append(Path(directory) / name)
            live = set()
            all_rows = []
            for path in files:
                try:
                    st = path.stat()
                except OSError:
                    continue
                key = str(path)
                live.add(key)
                sig = (st.st_ino, st.st_size, st.st_mtime_ns)
                cached = self._cache.get(key)
                if cached is None or cached[0] != sig:
                    try:
                        parsed = self._read_file(path)
                    except OSError:
                        continue
                    self._cache[key] = (sig, parsed)
                    cached = self._cache[key]
                all_rows.extend(cached[1])
            for stale in list(self._cache.keys()):
                if stale not in live:
                    del self._cache[stale]
            now = (now or datetime.now(timezone.utc)).timestamp()
            return [row for row in all_rows if row["at"] <= now + 60]


def _cost(row, channel, model, price_book):
    raw_provider = str(row.get("provider") or "")
    price_provider = str(row.get("price_provider") or ("codex" if channel == "OpenAI" else channel))
    bare = model.split("/", 1)[-1]
    reported = row.get("reported_cost_usd")
    if price_book and raw_provider and price_book.has_custom(raw_provider, bare):
        rate = price_book.resolve(raw_provider, bare, row["at"], row["input"])
    elif type(reported) in (float, int) and math.isfinite(reported) and reported > 0:
        return reported
    else:
        rate = price_book.resolve(price_provider, bare, row["at"], row["input"]) if price_book else None
    if not rate and price_book and raw_provider and raw_provider.casefold() != price_provider.casefold():
        rate = price_book.resolve(raw_provider, bare, row["at"], row["input"])
    if not rate or (rate[1] != "USD" and not (rate[1] == "CNY" and price_book.fx > 0)):
        return None
    rates = rate[0]
    uncached = max(0, row["input"] - row["cache_read"] - row["cache_write"])
    value = (uncached * rates["input"] + row["output"] * rates["output"]
             + row["cache_read"] * rates["cacheRead"] + row["cache_write"] * rates["cacheWrite"]) / 1_000_000
    return value / price_book.fx if rate[1] == "CNY" else value


def daily_activity(records, now, price_book=None):
    """Only recorded events; absent days are never asserted to be zero usage."""
    now = now.astimezone(TZ)
    today = now.date()
    start = today - timedelta(days=today.weekday() + 25 * 7)
    grouped = {}
    for row in records:
        day = datetime.fromtimestamp(row["at"], TZ).date()
        if day < start or day > today or row["at"] > now.timestamp():
            continue
        model = row["model"]
        channel, provider = _row_channel(row), _row_provider(row)
        group = grouped.setdefault(day.isoformat(), {})
        key = (provider, model, row.get("origin"))
        item = group.setdefault(key, {"model": model, "channel": channel, "provider": provider, "origin": row.get("origin"), "total": 0,
                                      "requests": 0, "cost": 0.0, "priced": True})
        item["total"] += row["total"]
        item["requests"] += row.get("requests", 1)
        cost = _cost(row, channel, model, price_book)
        if cost is None:
            item["priced"] = False
        else:
            item["cost"] += cost
    days = []
    for day, models in sorted(grouped.items()):
        entries = sorted(models.values(), key=lambda x: -x["total"])
        days.append({"date": day, "models": [{"id": model_usage_id(x),
                    "name": x["model"].split("/", 1)[-1],
                    "providerID": x["provider"], "usageOrigin": x["origin"],
                    "source": channel_label(x["channel"], x["provider"]), "tokenCount": x["total"], "requestCount": x["requests"],
                    "estimatedCostUSD": x["cost"] if x["priced"] else None} for x in entries]})
    return {"startDate": start.isoformat(), "endDate": today.isoformat(), "days": days}


def summarize(records, now, price_book=None):
    now = now.astimezone(TZ)
    today = now.replace(hour=0, minute=0, second=0, microsecond=0)
    week = today - timedelta(days=today.weekday())
    month = today.replace(day=1)
    previous_month_end = month - timedelta(days=1)
    tomorrow = today + timedelta(days=1)
    hour_count = math.ceil((tomorrow.timestamp() - today.timestamp()) / 3600)
    periods = {"today": (today, tomorrow, hour_count),
               "week": (week, week + timedelta(days=7), 7),
               "month": (month, (month.replace(day=28) + timedelta(days=4)).replace(day=1),
                         ((month.replace(day=28) + timedelta(days=4)).replace(day=1) - month).days)}
    results = {}
    for period, (start, end, bucket_count) in periods.items():
        previous_start = (today - timedelta(days=1) if period == "today" else
                          week - timedelta(days=7) if period == "week" else previous_month_end.replace(day=1))
        # Compare the same elapsed time, not a partial current period against a full old one.
        previous_end = min(start, previous_start + (now - start))
        models = {}
        previous_total = 0
        previous_models = {}
        for row in records:
            at = datetime.fromtimestamp(row["at"], TZ)
            if previous_start <= at < start and row["at"] <= previous_end.timestamp():
                previous_total += row["total"]
                previous_key = (_row_provider(row), row["model"], row.get("origin"))
                previous_models[previous_key] = previous_models.get(previous_key, 0) + row["total"]
            if not start <= at < end or row["at"] > now.timestamp():
                continue
            model = row["model"]
            channel = _row_channel(row)
            provider = _row_provider(row)
            key = (provider, model, row.get("origin"))
            if key not in models:
                models[key] = {"model": model, "channel": channel, "provider": provider, "origin": row.get("origin"), "requests": 0,
                               "input": 0, "output": 0, "cache_read": 0,
                               "cache_write": 0, "reasoning": 0, "reasoning_complete": True, "total": 0,
                               "buckets": [0] * bucket_count, "cost_usd": 0.0, "priced": True}
            item = models[key]
            item["requests"] += row.get("requests", 1)
            for field in ("input", "output", "cache_read", "cache_write", "total"):
                item[field] += row[field]
            if row["reasoning"] is None:
                item["reasoning_complete"] = False
            else:
                item["reasoning"] += row["reasoning"]
            index = (int((row["at"] - today.timestamp()) // 3600) if period == "today"
                     else at.weekday() if period == "week" else at.day - 1)
            item["buckets"][index] += row["total"]
            cost = _cost(row, channel, model, price_book)
            if cost is None: item["priced"] = False
            else: item["cost_usd"] += cost
        for key, item in models.items():
            item["previous_total"] = previous_models.get(key, 0)
        by_channel = {}
        for (provider, _, _), amount in previous_models.items():
            by_channel[provider] = by_channel.get(provider, 0) + amount
        results[period] = {"previous_total": previous_total, "previous_by_channel": by_channel,
                           "models": sorted(models.values(), key=lambda x: -x["total"])}
    return results
