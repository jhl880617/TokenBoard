#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""TokenBoard native Claude iOS replica Chat service (SQLite + SSE streaming)."""
from __future__ import annotations

import base64
import binascii
import json
import mimetypes
import os
import queue
import re
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
import uuid
from collections import deque
from contextlib import closing, nullcontext
from datetime import datetime, timezone
from pathlib import Path
from urllib.parse import urlsplit

DEFAULT_CHAT_BACKEND = "pi"
DEFAULT_CHAT_BASE_URL = "http://127.0.0.1:10100/v1"
DEFAULT_CHAT_MODEL = "gpt-4o-mini"
DEFAULT_CHAT_TIMEOUT = 120
DEFAULT_PI_THINKING = "low"
VALID_THINKING_LEVELS = ("off", "minimal", "low", "medium", "high", "xhigh", "max")
VALID_TOOL_ACCESS_MODES = ("auto", "on_demand", "always")
MAX_PROJECT_INSTRUCTIONS_CHARS = 16000
ANYSEARCH_EXTENSION_PATH = Path(__file__).resolve().with_name("tokenboard_anysearch_ext.ts")
DEFAULT_PI_SYSTEM_PROMPT_BASE = "你是 TokenBoard 内置的中文对话助手。请直接、清晰、准确地回答用户问题。"
DEFAULT_PI_SYSTEM_PROMPT = (
    DEFAULT_PI_SYSTEM_PROMPT_BASE
    + "当问题涉及最新资讯、实时数据或需要核查外部事实时，请主动使用可用的联网搜索工具检索后再作答。"
)
MAX_MESSAGE_CHARS = 32000
MAX_HISTORY_ITEMS = 20
MAX_ATTACHMENTS = 5
MAX_ATTACHMENT_BYTES = 8 * 1024 * 1024
MAX_ATTACHMENT_INLINE_TEXT = 64 * 1024

_PI_MODEL_CACHE_LOCK = threading.Lock()
_PI_MODEL_CACHE: dict[str, object] = {"checked_at": 0.0, "ok": False, "model": DEFAULT_CHAT_MODEL, "context_window": None}
_PI_MODEL_CACHE_TTL = 30.0
_ANYSEARCH_RESULT_RE = re.compile(r"###\s+\d+\.\s+(.+?)\n-\s+\*\*URL\*\*:\s+(https?://\S+)")


def _parse_token_count_text(raw: str | None) -> int | None:
    if not isinstance(raw, str):
        return None
    s = raw.strip().upper().replace(",", "")
    if not s or s in ("-", "—", "N/A"):
        return None
    mult = 1.0
    if s.endswith("M"):
        mult = 1_000_000.0
        s = s[:-1]
    elif s.endswith("K"):
        mult = 1_000.0
        s = s[:-1]
    try:
        val = float(s) * mult
    except ValueError:
        return None
    return int(round(val)) if val > 0 else None


def _extract_usage_context_tokens(usage: object) -> int | None:
    if not isinstance(usage, dict):
        return None
    def _int_val(*keys: str) -> int:
        for k in keys:
            v = usage.get(k)
            if isinstance(v, (int, float)) and not isinstance(v, bool) and v > 0:
                return int(v)
        return 0
    inp = _int_val("input", "inputTokens", "prompt_tokens")
    out = _int_val("output", "outputTokens", "completion_tokens")
    cache_read = _int_val("cacheRead", "cachedInputTokens", "cache_read_input_tokens")
    cache_write = _int_val("cacheWrite", "cacheCreationTokens", "cache_creation_input_tokens")
    total = _int_val("totalTokens", "total_tokens")
    computed = inp + cache_read + cache_write + out
    best = max(computed, total)
    return best if best > 0 else None


def chat_backend(base_url: str | None = None) -> str:
    explicit = os.environ.get("TOKENBOARD_CHAT_BACKEND", "").strip().lower()
    if explicit in ("pi", "http"):
        return explicit
    if base_url or os.environ.get("TOKENBOARD_CHAT_BASE_URL"):
        return "http"
    return DEFAULT_CHAT_BACKEND


def configured_base_url() -> str:
    return os.environ.get("TOKENBOARD_CHAT_BASE_URL", DEFAULT_CHAT_BASE_URL)


def _pi_env() -> dict[str, str]:
    env = os.environ.copy()
    extra_paths = [
        str(Path.home() / ".local" / "bin"),
        "/opt/homebrew/bin",
        "/usr/local/bin",
        "/usr/bin",
        "/bin",
    ]
    current = env.get("PATH", "")
    parts = [p for p in current.split(":") if p]
    for candidate in extra_paths:
        if candidate not in parts:
            parts.append(candidate)
    env["PATH"] = ":".join(parts)
    return env


def pi_executable() -> str | None:
    configured = os.environ.get("TOKENBOARD_PI_BIN", "").strip()
    if configured:
        return configured if os.path.isfile(configured) and os.access(configured, os.X_OK) else None
    found = shutil.which("pi", path=_pi_env().get("PATH"))
    if found:
        return found
    fallback = Path.home() / ".local" / "bin" / "pi"
    if fallback.is_file() and os.access(fallback, os.X_OK):
        return str(fallback)
    return None


def _probe_pi_model(force: bool = False) -> tuple[bool, str]:
    now = time.monotonic()
    with _PI_MODEL_CACHE_LOCK:
        if not force and (now - float(_PI_MODEL_CACHE["checked_at"])) < _PI_MODEL_CACHE_TTL:
            return bool(_PI_MODEL_CACHE["ok"]), str(_PI_MODEL_CACHE["model"])

    pi_bin = pi_executable()
    ctx_window: int | None = None
    if not pi_bin:
        result = (False, os.environ.get("TOKENBOARD_CHAT_MODEL", DEFAULT_CHAT_MODEL))
    else:
        detected = os.environ.get("TOKENBOARD_CHAT_MODEL", "").strip()
        ok = True
        if not detected or _PI_MODEL_CACHE.get("context_window") is None or force:
            try:
                proc = subprocess.run(
                    [pi_bin, "--list-models"],
                    capture_output=True,
                    text=True,
                    timeout=10,
                    env=_pi_env(),
                    cwd=tempfile.gettempdir(),
                )
                if proc.returncode == 0:
                    for raw_line in proc.stdout.splitlines():
                        line = raw_line.strip()
                        if not line or line.lower().startswith("provider"):
                            continue
                        cols = line.split()
                        if len(cols) >= 2:
                            cand = f"{cols[0]}/{cols[1]}"
                            if not detected:
                                detected = cand
                            if len(cols) >= 3 and cand == (detected or cand):
                                parsed_ctx = _parse_token_count_text(cols[2])
                                if parsed_ctx is not None:
                                    ctx_window = parsed_ctx
                            if detected and ctx_window is not None:
                                break
                else:
                    ok = False
            except Exception:  # noqa: BLE001
                ok = False
        result = (ok, detected or DEFAULT_CHAT_MODEL)

    with _PI_MODEL_CACHE_LOCK:
        _PI_MODEL_CACHE["checked_at"] = now
        _PI_MODEL_CACHE["ok"] = result[0]
        _PI_MODEL_CACHE["model"] = result[1]
        if ctx_window is not None:
            _PI_MODEL_CACHE["context_window"] = ctx_window
    return result


def model_context_window() -> int | None:
    if chat_backend() == "pi":
        with _PI_MODEL_CACHE_LOCK:
            cached = _PI_MODEL_CACHE.get("context_window")
            checked = float(_PI_MODEL_CACHE.get("checked_at") or 0.0)
        if isinstance(cached, int) and cached > 0:
            return cached
        if checked == 0.0:
            _probe_pi_model(force=False)
            with _PI_MODEL_CACHE_LOCK:
                cached = _PI_MODEL_CACHE.get("context_window")
                return cached if isinstance(cached, int) and cached > 0 else None
    raw_env = os.environ.get("TOKENBOARD_CHAT_CONTEXT_WINDOW", "").strip()
    if raw_env:
        try:
            val = int(raw_env)
            return val if val > 0 else None
        except ValueError:
            pass
    return None


def model_name() -> str:
    explicit = os.environ.get("TOKENBOARD_CHAT_MODEL", "").strip()
    if explicit:
        return explicit
    if chat_backend() == "pi":
        _, detected = _probe_pi_model()
        return detected
    return DEFAULT_CHAT_MODEL


def health_status(force: bool = False) -> dict:
    if chat_backend() == "pi":
        ok, resolved = _probe_pi_model(force=force)
        return {"ok": ok, "model": resolved, "titleUpdates": True}
    return {"ok": True, "model": model_name(), "titleUpdates": True}


_VALID_MODEL_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._:@/+-]{0,199}$")


def normalize_model(value: object) -> str | None:
    if value is None:
        return None
    if not isinstance(value, str):
        raise ValueError("invalid model")
    cleaned = value.strip()
    if not cleaned:
        return None
    if cleaned.endswith("/") or not _VALID_MODEL_RE.fullmatch(cleaned):
        raise ValueError("invalid model")
    return cleaned


def available_models(force: bool = False) -> dict:
    if chat_backend() != "pi":
        return {"ok": True, "models": [], "current": model_name()}
    pi_bin = pi_executable()
    if not pi_bin:
        ok, current = _probe_pi_model(force=force)
        return {"ok": ok, "models": [], "current": current}
    items: list[dict] = []
    try:
        proc = subprocess.run(
            [pi_bin, "--list-models"],
            capture_output=True,
            text=True,
            timeout=10,
            env=_pi_env(),
            cwd=tempfile.gettempdir(),
        )
        if proc.returncode == 0:
            for raw_line in proc.stdout.splitlines():
                cols = raw_line.split()
                if len(cols) < 2 or cols[0].lower() == "provider":
                    continue
                provider, model = cols[0], cols[1]
                if not _VALID_MODEL_RE.fullmatch(provider) or not _VALID_MODEL_RE.fullmatch(model):
                    continue
                entry = {
                    "id": f"{provider}/{model}",
                    "provider": provider,
                    "model": model,
                    "contextWindow": _parse_token_count_text(cols[2]) if len(cols) >= 3 else None,
                }
                items.append(entry)
    except Exception:  # noqa: BLE001
        return {"ok": False, "models": [], "current": model_name()}
    ok, current = _probe_pi_model(force=force)
    return {"ok": ok, "models": items, "current": current}


def _now_iso() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def _auto_title(message: str, attachments: list[dict] | None = None) -> str:
    collapsed = " ".join(message.split())
    if collapsed:
        return collapsed[:24]
    if attachments:
        first_name = str(attachments[0].get("name") or "").strip()
        if first_name:
            return first_name[:24]
    return "新对话"


def validate_attachments(attachments: object) -> tuple[list[dict], list[dict]]:
    """Validate and normalize chat attachments; returns (full_items, persisted_lightweight_items)."""
    if attachments is None:
        return [], []
    if not isinstance(attachments, list):
        raise ValueError("attachments must be a list")
    if len(attachments) > MAX_ATTACHMENTS:
        raise ValueError(f"at most {MAX_ATTACHMENTS} attachments allowed")
    normalized: list[dict] = []
    persisted: list[dict] = []
    total_decoded_bytes = 0
    for idx, raw in enumerate(attachments):
        if not isinstance(raw, dict):
            raise ValueError("each attachment must be an object")
        kind = str(raw.get("kind") or "").strip().lower()
        if kind not in ("image", "file"):
            raise ValueError("attachment kind must be 'image' or 'file'")
        name = str(raw.get("name") or "").strip()
        if not name:
            raise ValueError("attachment name must be non-empty")
        name = name[:240]
        mime = str(raw.get("mimeType") or "application/octet-stream").strip()[:120] or "application/octet-stream"
        size_raw = raw.get("sizeBytes", 0)
        if isinstance(size_raw, bool) or not isinstance(size_raw, int) or size_raw < 0:
            raise ValueError("attachment sizeBytes must be a non-negative integer")
        att_id = str(raw.get("id") or f"att-{idx}-{uuid.uuid4().hex[:8]}").strip()[:80]
        data_b64 = raw.get("dataBase64")
        decoded_bytes: bytes | None = None
        if data_b64 is not None:
            if not isinstance(data_b64, str):
                raise ValueError("attachment dataBase64 must be a string")
            if data_b64:
                try:
                    decoded_bytes = base64.b64decode(data_b64, validate=True)
                except (ValueError, binascii.Error) as exc:
                    raise ValueError("attachment dataBase64 is invalid") from exc
                total_decoded_bytes += len(decoded_bytes)
                if total_decoded_bytes > MAX_ATTACHMENT_BYTES:
                    raise ValueError("attachments exceed 8 MB limit")
        thumb_b64 = raw.get("thumbnailBase64")
        if thumb_b64 is not None:
            if not isinstance(thumb_b64, str) or len(thumb_b64) > 384 * 1024:
                raise ValueError("attachment thumbnailBase64 is invalid")
        text_content = raw.get("textContent")
        if text_content is not None:
            if not isinstance(text_content, str):
                raise ValueError("attachment textContent must be a string")
            if len(text_content) > MAX_ATTACHMENT_INLINE_TEXT + 128:
                text_content = text_content[:MAX_ATTACHMENT_INLINE_TEXT]
        size_bytes = size_raw or (len(decoded_bytes) if decoded_bytes is not None else 0)
        full_entry = {
            "id": att_id,
            "kind": kind,
            "name": name,
            "mimeType": mime,
            "sizeBytes": size_bytes,
        }
        if data_b64:
            full_entry["dataBase64"] = data_b64
        if thumb_b64:
            full_entry["thumbnailBase64"] = thumb_b64
        if text_content:
            full_entry["textContent"] = text_content
        normalized.append(full_entry)

        light_entry = {
            "id": att_id,
            "kind": kind,
            "name": name,
            "mimeType": mime,
            "sizeBytes": size_bytes,
        }
        if thumb_b64:
            light_entry["thumbnailBase64"] = thumb_b64
        persisted.append(light_entry)
    return normalized, persisted


def _compose_user_text_with_attachments(text: str, attachments: list[dict], *, include_binary_notes: bool = True) -> str:
    parts: list[str] = []
    trimmed = text.strip()
    if trimmed:
        parts.append(trimmed)
    for att in attachments:
        if att.get("kind") == "image":
            continue
        inline = str(att.get("textContent") or "").strip()
        if inline:
            parts.append(f"【附件：{att['name']}】\n{inline}")
        elif include_binary_notes:
            parts.append(f"【附件：{att['name']}（{att['mimeType']}，{att['sizeBytes']} 字节）】")
    return "\n\n".join(parts)


def _session_dict(row: sqlite3.Row) -> dict:
    return {
        "id": row["id"],
        "title": row["title"],
        "createdAt": row["created_at"],
        "updatedAt": row["updated_at"],
    }


def _message_dict(row: sqlite3.Row) -> dict:
    result = {
        "id": row["id"],
        "sessionId": row["session_id"],
        "role": row["role"],
        "content": row["content"],
        "thinking": row["thinking"],
        "createdAt": row["created_at"],
        "seq": row["seq"],
    }
    details = json.loads(row["details_json"])
    if details:
        result["details"] = details
    return result


def open_workspace(legacy_path: Path, home: Path | None = None) -> ChatStore:
    legacy_path = legacy_path.expanduser().absolute()
    configured = os.environ.get("TOKENBOARD_CHAT_HOME")
    default_home = Path.home() / "Documents" / "TokenBoard Chat"
    explicit_home = home is not None or bool(configured)
    home = (home or Path(configured or default_home)).expanduser().absolute()
    target = home / legacy_path.name
    if target == legacy_path:
        return ChatStore(legacy_path)

    migrated = legacy_path.with_suffix(".workspace")
    try:
        home.mkdir(parents=True, exist_ok=True, mode=0o700)
        (home / "Projects").mkdir(exist_ok=True, mode=0o700)
        if target.is_symlink() and target.resolve() != legacy_path.resolve():
            raise OSError("Chat workspace already points to another database")
        if target.is_symlink() or not target.exists():
            with tempfile.TemporaryDirectory(prefix=".chat-migrate-", dir=home) as staging:
                staged_db = Path(staging) / target.name
                if legacy_path.is_file():
                    with closing(sqlite3.connect(legacy_path.as_uri() + "?mode=ro", uri=True)) as old, \
                         closing(sqlite3.connect(staged_db)) as new:
                        old.backup(new)
                        if new.execute("PRAGMA quick_check").fetchone()[0] != "ok":
                            raise sqlite3.DatabaseError("Chat workspace verification failed")
                with staged_db.open("ab"):
                    pass
                staged_db.chmod(0o600)
                store = ChatStore(staged_db)
                os.replace(staged_db, target)
                store.db_path = target
        else:
            store = ChatStore(target)
    except PermissionError:
        if explicit_home or home != default_home:
            raise
        sys.stderr.write("Chat workspace requires Documents access. Using the existing database.\n")
        return ChatStore(legacy_path)

    migrated.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    migrated.touch(mode=0o600, exist_ok=True)
    return store


class ChatStore:
    """Thread-safe SQLite storage for Chat sessions and messages."""

    def __init__(self, db_path: str | Path):
        self.db_path = Path(db_path)
        self.db_path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        self._lock = threading.Lock()
        with self._lock:
            with closing(self._connect()) as conn:
                conn.execute("PRAGMA journal_mode = WAL")
                conn.executescript(
                    """
                    CREATE TABLE IF NOT EXISTS sessions (
                        id TEXT PRIMARY KEY,
                        title TEXT NOT NULL,
                        created_at TEXT NOT NULL,
                        updated_at TEXT NOT NULL
                    );
                    CREATE TABLE IF NOT EXISTS messages (
                        id TEXT PRIMARY KEY,
                        session_id TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
                        role TEXT NOT NULL,
                        content TEXT NOT NULL,
                        thinking TEXT NOT NULL DEFAULT '',
                        details_json TEXT NOT NULL DEFAULT '{}',
                        created_at TEXT NOT NULL,
                        seq INTEGER NOT NULL
                    );
                    CREATE INDEX IF NOT EXISTS idx_messages_session_seq
                        ON messages(session_id, seq);
                    CREATE TABLE IF NOT EXISTS profile (
                        id INTEGER PRIMARY KEY CHECK (id = 1),
                        full_name TEXT NOT NULL,
                        nickname TEXT NOT NULL,
                        instructions TEXT NOT NULL,
                        avatar TEXT
                    );
                    """
                )
                columns = conn.execute("PRAGMA table_info(messages)").fetchall()
                if not any(column["name"] == "details_json" for column in columns):
                    conn.execute("ALTER TABLE messages ADD COLUMN details_json TEXT NOT NULL DEFAULT '{}'")
                conn.commit()
        try:
            if self.db_path.exists():
                self.db_path.chmod(0o600)
        except OSError:
            pass

    def _connect(self) -> sqlite3.Connection:
        conn = sqlite3.connect(str(self.db_path), timeout=10.0)
        conn.row_factory = sqlite3.Row
        conn.execute("PRAGMA foreign_keys = ON")
        conn.execute("PRAGMA busy_timeout = 5000")
        return conn

    def get_profile(self, *, prompt_only=False) -> dict:
        with closing(self._connect()) as conn:
            if prompt_only:
                row = conn.execute("SELECT nickname, instructions FROM profile WHERE id = 1").fetchone()
                return dict(row) if row else {"nickname": "", "instructions": ""}
            row = conn.execute(
                'SELECT full_name AS fullName, nickname, instructions, avatar FROM profile WHERE id = 1'
            ).fetchone()
        return dict(row) if row else {"fullName": "", "nickname": "", "instructions": "", "avatar": None}

    def save_profile(self, profile: dict) -> dict:
        with self._lock, closing(self._connect()) as conn, conn:
            conn.execute(
                "INSERT INTO profile (id, full_name, nickname, instructions, avatar) "
                "VALUES (1, :fullName, :nickname, :instructions, :avatar) "
                "ON CONFLICT(id) DO UPDATE SET full_name = excluded.full_name, nickname = excluded.nickname, "
                "instructions = excluded.instructions, avatar = excluded.avatar",
                profile,
            )
        return profile

    def list_sessions(self, limit: int = 100) -> list[dict]:
        safe_limit = max(1, min(int(limit), 500))
        with closing(self._connect()) as conn:
            rows = conn.execute(
                "SELECT id, title, created_at, updated_at FROM sessions "
                "ORDER BY updated_at DESC, rowid DESC LIMIT ?",
                (safe_limit,),
            ).fetchall()
        return [_session_dict(row) for row in rows]

    def get_session(self, session_id: str) -> dict | None:
        if not isinstance(session_id, str) or not session_id:
            return None
        with closing(self._connect()) as conn:
            session_row = conn.execute(
                "SELECT id, title, created_at, updated_at FROM sessions WHERE id = ?",
                (session_id,),
            ).fetchone()
            if session_row is None:
                return None
            msg_rows = conn.execute(
                "SELECT id, session_id, role, content, thinking, details_json, created_at, seq "
                "FROM messages WHERE session_id = ? ORDER BY seq ASC, rowid ASC",
                (session_id,),
            ).fetchall()
        return {
            "session": _session_dict(session_row),
            "messages": [_message_dict(row) for row in msg_rows],
        }

    def create_session(
        self,
        title: str = "新对话",
        *,
        session_id: str | None = None,
        first_message: tuple[str, str] | None = None,
        first_details: dict | None = None,
        initial_history: list[tuple[str, str, str]] | None = None,
    ) -> dict:
        clean_title = " ".join(title.split()) if isinstance(title, str) else ""
        if not clean_title:
            clean_title = "新对话"
        sid = session_id or str(uuid.uuid4())
        now = _now_iso()
        with self._lock:
            with closing(self._connect()) as conn:
                conn.execute(
                    "INSERT INTO sessions (id, title, created_at, updated_at) VALUES (?, ?, ?, ?)",
                    (sid, clean_title, now, now),
                )
                # 同一事务保存续聊副本和新问题。断线重试由 new_session_id 去重。
                if initial_history:
                    conn.executemany(
                        "INSERT INTO messages (id, session_id, role, content, thinking, details_json, created_at, seq) "
                        "VALUES (?, ?, ?, ?, '', '{}', ?, ?)",
                        [(mid, sid, role, text, now, seq) for seq, (mid, role, text)
                         in enumerate(initial_history, start=1)],
                    )
                if first_message is not None:
                    message_id, content = first_message
                    conn.execute(
                        "INSERT INTO messages (id, session_id, role, content, thinking, details_json, created_at, seq) "
                        "VALUES (?, ?, 'user', ?, '', ?, ?, ?)",
                        (message_id, sid, content, json.dumps(first_details or {}, ensure_ascii=False), now,
                         len(initial_history or ()) + 1),
                    )
                conn.commit()
        return {"id": sid, "title": clean_title, "createdAt": now, "updatedAt": now}

    def append_message(
        self,
        session_id: str,
        role: str,
        content: str,
        thinking: str = "",
        message_id: str | None = None,
        details: dict | None = None,
    ) -> dict:
        mid = message_id or str(uuid.uuid4())
        now = _now_iso()
        with self._lock:
            with closing(self._connect()) as conn:
                row = conn.execute(
                    "SELECT COALESCE(MAX(seq), 0) AS max_seq FROM messages WHERE session_id = ?",
                    (session_id,),
                ).fetchone()
                next_seq = (row["max_seq"] if row else 0) + 1
                conn.execute(
                    "INSERT INTO messages (id, session_id, role, content, thinking, details_json, created_at, seq) "
                    "VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
                    (mid, session_id, role, content, thinking, json.dumps(details or {}, ensure_ascii=False), now, next_seq),
                )
                conn.execute(
                    "UPDATE sessions SET updated_at = ? WHERE id = ?",
                    (now, session_id),
                )
                conn.commit()
        return {
            "id": mid,
            "sessionId": session_id,
            "role": role,
            "content": content,
            "thinking": thinking,
            "createdAt": now,
            "seq": next_seq,
        }

    def branch_from_message(
        self, session_id: str, message_id: str, content: str
    ) -> tuple[dict, str, dict] | None:
        sid = str(uuid.uuid4())
        now = _now_iso()
        title = _auto_title(content)
        with self._lock, closing(self._connect()) as conn, conn:
            source = conn.execute(
                "SELECT seq FROM messages WHERE session_id = ? AND id = ? AND role = 'user'",
                (session_id, message_id),
            ).fetchone()
            if source is None:
                return None
            prefix = conn.execute(
                "SELECT id, role, content, thinking, details_json, created_at, seq "
                "FROM messages WHERE session_id = ? AND seq < ? ORDER BY seq",
                (session_id, source["seq"]),
            ).fetchall()
            conn.execute(
                "INSERT INTO sessions (id, title, created_at, updated_at) VALUES (?, ?, ?, ?)",
                (sid, title, now, now),
            )
            copied_ids = {row["id"]: str(uuid.uuid4()) for row in prefix}
            copies = [
                (copied_ids[row["id"]], sid, row["role"], row["content"], row["thinking"],
                 row["details_json"], row["created_at"], row["seq"])
                for row in prefix
            ]
            user_message_id = str(uuid.uuid4())
            copies.append((user_message_id, sid, "user", content, "", "{}", now, source["seq"]))
            conn.executemany(
                "INSERT INTO messages (id, session_id, role, content, thinking, details_json, created_at, seq) "
                "VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
                copies,
            )
        return {"id": sid, "title": title}, user_message_id, copied_ids

    def load_openai_messages(self, session_id: str) -> list[dict]:
        with closing(self._connect()) as conn:
            rows = conn.execute(
                "SELECT role, content FROM messages WHERE session_id = ? ORDER BY seq ASC, rowid ASC",
                (session_id,),
            ).fetchall()
        return [
            {"role": row["role"], "content": row["content"]}
            for row in rows
            if row["role"] != "assistant" or str(row["content"] or "").strip()
        ]

    def retry_context(self, session_id: str, message_id: str) -> tuple[list[dict], str] | None:
        with closing(self._connect()) as conn:
            rows = conn.execute(
                "SELECT id, role, content FROM messages WHERE session_id = ? ORDER BY seq, rowid",
                (session_id,),
            ).fetchall()
        last_user = next((i for i in range(len(rows) - 1, -1, -1) if rows[i]["role"] == "user"), None)
        if last_user is None or rows[last_user]["id"] != message_id:
            return None
        return [
            {"role": row["role"], "content": row["content"]}
            for row in rows[:last_user + 1]
            if row["role"] != "assistant" or str(row["content"] or "").strip()
        ], rows[-1]["id"]

    def update_message(
        self,
        session_id: str,
        message_id: str,
        *,
        content: str | None = None,
        thinking: str | None = None,
        details: dict | None = None,
    ) -> bool:
        now = _now_iso()
        with self._lock, closing(self._connect()) as conn, conn:
            fields: list[str] = []
            params: list[object] = []
            if content is not None:
                fields.append("content = ?")
                params.append(content)
            if thinking is not None:
                fields.append("thinking = ?")
                params.append(thinking)
            if details is not None:
                fields.append("details_json = ?")
                params.append(json.dumps(details, ensure_ascii=False))
            if not fields:
                return False
            params.extend([session_id, message_id])
            cur = conn.execute(
                f"UPDATE messages SET {', '.join(fields)} WHERE session_id = ? AND id = ?",
                tuple(params),
            )
            if cur.rowcount > 0:
                conn.execute("UPDATE sessions SET updated_at = ? WHERE id = ?", (now, session_id))
            return cur.rowcount > 0

    def delete_message(self, session_id: str, message_id: str) -> bool:
        with self._lock, closing(self._connect()) as conn, conn:
            cur = conn.execute(
                "DELETE FROM messages WHERE session_id = ? AND id = ?",
                (session_id, message_id),
            )
            return cur.rowcount > 0

    def replace_reply(self, session_id: str, user_id: str, expected_tail: str, reply_id: str,
                      content: str, thinking: str, details: dict) -> bool:
        now = _now_iso()
        with self._lock, closing(self._connect()) as conn, conn:
            conn.execute("BEGIN IMMEDIATE")
            tail = conn.execute(
                "SELECT id FROM messages WHERE session_id = ? ORDER BY seq DESC, rowid DESC LIMIT 1",
                (session_id,),
            ).fetchone()
            if tail is None or tail["id"] != expected_tail:
                return False
            user = conn.execute(
                "SELECT seq FROM messages WHERE session_id = ? AND id = ?", (session_id, user_id)
            ).fetchone()
            conn.execute("DELETE FROM messages WHERE session_id = ? AND seq > ?", (session_id, user["seq"]))
            conn.execute(
                "INSERT INTO messages (id, session_id, role, content, thinking, details_json, created_at, seq) "
                "VALUES (?, ?, 'assistant', ?, ?, ?, ?, ?)",
                (reply_id, session_id, content, thinking, json.dumps(details, ensure_ascii=False), now, user["seq"] + 1),
            )
            conn.execute("UPDATE sessions SET updated_at = ? WHERE id = ?", (now, session_id))
        return True

    def update_title_if_unchanged(self, session_id: str, title: str, previous: str) -> dict | None:
        with self._lock, closing(self._connect()) as conn:
            conn.execute(
                "UPDATE sessions SET title = ? WHERE id = ? AND title = ? "
                "AND EXISTS (SELECT 1 FROM messages WHERE session_id = ? AND role = 'assistant' AND content != '')",
                (title, session_id, previous, session_id),
            )
            row = conn.execute(
                "SELECT id, title, created_at, updated_at FROM sessions WHERE id = ?",
                (session_id,),
            ).fetchone()
            conn.commit()
        return _session_dict(row) if row is not None else None

    def delete_session(self, session_id: str) -> bool:
        if not isinstance(session_id, str) or not session_id:
            return False
        with self._lock:
            with closing(self._connect()) as conn:
                cur = conn.execute("DELETE FROM sessions WHERE id = ?", (session_id,))
                conn.commit()
                return cur.rowcount > 0

    def clear_sessions(self) -> None:
        with self._lock:
            with closing(self._connect()) as conn:
                conn.execute("DELETE FROM messages")
                conn.execute("DELETE FROM sessions")
                conn.commit()


def _sanitize_history(history: list | None, *, include_ids: bool = False) -> list[dict]:
    if not isinstance(history, list):
        return []
    cleaned = []
    for item in history[-MAX_HISTORY_ITEMS:]:
        if not isinstance(item, dict):
            continue
        role = item.get("role")
        content = item.get("content")
        if role in ("user", "assistant") and isinstance(content, str) and content.strip():
            entry = {"role": role, "content": content}
            if include_ids and isinstance(item.get("id"), str) and 0 < len(item["id"]) <= 128:
                entry["id"] = item["id"]
            cleaned.append(entry)
    return cleaned


def _provider_items(value):
    if isinstance(value, list):
        return value
    if isinstance(value, (str, dict)):
        return [value]
    return []


def _provider_source(item):
    if isinstance(item, dict) and isinstance(item.get("url_citation"), dict):
        item = item["url_citation"]
    url = item.get("url") if isinstance(item, dict) else item
    if not isinstance(url, str) or len(url) > 4096:
        return None
    try:
        parts = urlsplit(url)
        if parts.scheme not in ("http", "https") or not parts.hostname:
            return None
    except ValueError:
        return None
    result = {"url": url}
    title = item.get("title") if isinstance(item, dict) else None
    if isinstance(title, str) and title:
        result["title"] = title[:240]
    return result


def _merge_provider_details(details, *payloads):
    before = dict(details)
    for field, names, limit in (
        ("summary", ("reasoning_summary",), 24),
        ("searchQueries", ("search_queries",), 16),
    ):
        values = list(details.get(field, []))
        for payload in payloads:
            for name in names:
                for item in _provider_items(payload.get(name)):
                    text = item.get("text") if isinstance(item, dict) else item
                    if isinstance(text, str) and (clean := text.strip()[:600]) and clean not in values:
                        values.append(clean)
        if values:
            details[field] = values[-limit:]

    sources = {entry["url"]: entry for entry in details.get("sources", [])}
    for payload in payloads:
        for field in ("sources", "citations", "annotations", "search_results"):
            for item in _provider_items(payload.get(field)):
                source = _provider_source(item)
                if source and len(sources) < 32:
                    sources.setdefault(source["url"], source)
    if sources:
        details["sources"] = list(sources.values())
    return details != before


def stream_chat(
    store: ChatStore,
    *,
    session_id: str | None = None,
    message: str = "",
    attachments: list | None = None,
    history: list | None = None,
    incognito: bool = False,
    base_url: str | None = None,
    model: str | None = None,
    thinking: str | None = None,
    timeout: int = DEFAULT_CHAT_TIMEOUT,
    editing_message_id: str | None = None,
    retry_message_id: str | None = None,
    personalize: bool = True,
    web_search: bool = True,
    tool_access_mode: str | None = None,
    project_instructions: str | None = None,
):
    """Validate input and return an SSE event generator."""
    normalized_attachments, persisted_attachments = validate_attachments(attachments)
    if not isinstance(message, str) or (not message.strip() and not normalized_attachments):
        raise ValueError("message must be a non-empty string")
    if len(message) > MAX_MESSAGE_CHARS:
        raise ValueError(f"message exceeds {MAX_MESSAGE_CHARS} characters")
    if thinking is not None:
        if not isinstance(thinking, str) or thinking.strip().lower() not in VALID_THINKING_LEVELS:
            raise ValueError("invalid thinking level")
        thinking = thinking.strip().lower()
    if tool_access_mode is not None:
        if not isinstance(tool_access_mode, str) or tool_access_mode.strip().lower() not in VALID_TOOL_ACCESS_MODES:
            raise ValueError("invalid tool access mode")
        tool_access_mode = tool_access_mode.strip().lower()
    if project_instructions is not None:
        if not isinstance(project_instructions, str) or len(project_instructions) > MAX_PROJECT_INSTRUCTIONS_CHARS:
            raise ValueError("invalid project instructions")
    if editing_message_id is not None and (not session_id or incognito):
        raise ValueError("editing requires an existing saved session")
    if retry_message_id is not None and (not session_id or incognito or editing_message_id is not None):
        raise ValueError("retry requires an existing saved message")

    return _stream_chat_iter(
        store,
        session_id=session_id,
        message=message,
        attachments=normalized_attachments,
        persisted_attachments=persisted_attachments,
        history=history,
        incognito=bool(incognito),
        base_url=base_url,
        model=model,
        thinking=thinking,
        timeout=timeout,
        editing_message_id=editing_message_id,
        retry_message_id=retry_message_id,
        personalize=personalize,
        web_search=bool(web_search),
        tool_access_mode=tool_access_mode,
        project_instructions=project_instructions,
    )


def _build_pi_prompt(
    upstream_messages: list[dict],
    *,
    enable_search: bool = True,
    tool_access_mode: str | None = None,
) -> tuple[str, str]:
    if not enable_search:
        base_prompt = DEFAULT_PI_SYSTEM_PROMPT_BASE
    elif tool_access_mode == "on_demand":
        base_prompt = (
            DEFAULT_PI_SYSTEM_PROMPT_BASE
            + "仅在问题明确依赖最新资讯、实时数据或需要核查外部事实时再按需调用联网搜索工具；常规问题直接作答。"
        )
    elif tool_access_mode == "always":
        base_prompt = (
            DEFAULT_PI_SYSTEM_PROMPT_BASE
            + "请优先使用可用的联网搜索工具检索最新权威信息核查后再作答，并在末尾说明依据。"
        )
    else:
        base_prompt = DEFAULT_PI_SYSTEM_PROMPT
    system_parts = [base_prompt]
    turns: list[dict] = []
    for item in upstream_messages:
        role = item.get("role")
        content = str(item.get("content") or "").strip()
        if not content:
            continue
        if role == "system":
            system_parts.append(content)
        elif role in ("user", "assistant"):
            turns.append({"role": role, "content": content})
    system_prompt = "\n\n".join(system_parts)
    if not turns:
        return system_prompt, ""
    if len(turns) == 1:
        return system_prompt, turns[0]["content"]
    history_lines = ["以下是本次对话的上下文记录，请基于上下文继续回复用户最新一条消息："]
    for turn in turns[:-1]:
        label = "用户" if turn["role"] == "user" else "助手"
        history_lines.append(f"{label}：\n{turn['content']}")
    history_lines.append(f"用户最新消息：\n{turns[-1]['content']}")
    return system_prompt, "\n\n".join(history_lines)


def _extract_anysearch_sources(result_obj: object) -> list[dict]:
    if not isinstance(result_obj, dict):
        return []
    blocks = result_obj.get("content")
    if not isinstance(blocks, list):
        return []
    found: list[dict] = []
    for block in blocks:
        if not isinstance(block, dict) or block.get("type") != "text":
            continue
        text = block.get("text")
        if not isinstance(text, str):
            continue
        for title, url in _ANYSEARCH_RESULT_RE.findall(text):
            cleaned_url = url.rstrip(".,);]>")
            source = _provider_source({"title": title.strip(), "url": cleaned_url})
            if source:
                found.append(source)
    return found


def _build_pi_command(
    pi_bin: str,
    system_prompt: str,
    prompt_text: str,
    *,
    model: str | None = None,
    thinking: str | None = None,
    enable_search: bool = True,
    attachment_args: list[str] | None = None,
) -> list[str]:
    resolved_thinking = (thinking or os.environ.get("TOKENBOARD_PI_THINKING", DEFAULT_PI_THINKING)).strip().lower()
    if resolved_thinking not in VALID_THINKING_LEVELS:
        resolved_thinking = DEFAULT_PI_THINKING
    cmd = [
        pi_bin,
        "-p",
        "--mode", "json",
        "--no-session",
        "--no-builtin-tools",
        "--no-extensions",
        "--no-mcp",
        "--no-skills",
        "--no-prompt-templates",
        "--no-themes",
        "--no-context-files",
        "--thinking", resolved_thinking,
    ]
    if model:
        cmd.extend(["--model", model])
    if enable_search and ANYSEARCH_EXTENSION_PATH.is_file():
        cmd.extend(["-e", str(ANYSEARCH_EXTENSION_PATH)])
    cmd.extend(["--system-prompt", system_prompt, "--", *(attachment_args or []), prompt_text])
    return cmd


def _terminate_process(proc: subprocess.Popen) -> None:
    if proc.poll() is not None:
        return
    try:
        proc.terminate()
        proc.wait(timeout=2)
    except Exception:  # noqa: BLE001
        try:
            proc.kill()
            proc.wait(timeout=2)
        except Exception:  # noqa: BLE001
            pass


def _is_search_tool(tool_name: str) -> bool:
    return tool_name in ("web_search", "web_extract") or tool_name.startswith("mcp__anysearch__")


def _stream_from_pi(
    upstream_messages: list[dict],
    *,
    attachments: list[dict] | None = None,
    model: str | None = None,
    thinking: str | None = None,
    enable_search: bool = True,
    tool_access_mode: str | None = None,
    timeout: int,
    content_parts: list[str],
    thinking_parts: list[str],
    details: dict,
    details_lock: threading.Lock | None = None,
    cancel_event: threading.Event | None = None,
    on_process: object = None,
):
    pi_bin = pi_executable()
    if not pi_bin:
        raise RuntimeError("pi executable not found")
    prepared_messages = [dict(m) for m in upstream_messages]
    attachment_args: list[str] = []
    temp_dir: tempfile.TemporaryDirectory[str] | None = None
    if attachments:
        last_user_idx = next((i for i in range(len(prepared_messages) - 1, -1, -1) if prepared_messages[i].get("role") == "user"), None)
        if last_user_idx is not None:
            composed = _compose_user_text_with_attachments(
                str(prepared_messages[last_user_idx].get("content") or ""),
                attachments,
                include_binary_notes=False,
            )
            prepared_messages[last_user_idx]["content"] = composed
        try:
            for idx, att in enumerate(attachments):
                if att.get("kind") == "file" and att.get("textContent"):
                    continue
                b64 = att.get("dataBase64")
                if not b64:
                    continue
                if temp_dir is None:
                    temp_dir = tempfile.TemporaryDirectory(prefix="tb-chat-att-")
                raw_name = Path(str(att.get("name") or f"file-{idx}")).name
                safe_name = re.sub(r"[^A-Za-z0-9._-]", "_", raw_name).lstrip(".-") or f"att_{idx}"
                if "." not in safe_name:
                    ext = mimetypes.guess_extension(str(att.get("mimeType") or "")) or ""
                    safe_name += ext
                file_path = Path(temp_dir.name) / f"{idx}_{safe_name}"
                file_path.write_bytes(base64.b64decode(b64))
                attachment_args.append(f"@{file_path}")
        except BaseException:
            if temp_dir is not None:
                temp_dir.cleanup()
            raise
    system_prompt, prompt_text = _build_pi_prompt(
        prepared_messages,
        enable_search=enable_search,
        tool_access_mode=tool_access_mode,
    )
    if not prompt_text and attachment_args:
        prompt_text = "请查看附带的图片或文件。"
    cmd = _build_pi_command(
        pi_bin,
        system_prompt,
        prompt_text,
        model=model,
        thinking=thinking,
        enable_search=enable_search,
        attachment_args=attachment_args,
    )
    try:
        proc = subprocess.Popen(
            cmd,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            encoding="utf-8",
            errors="replace",
            bufsize=1,
            env=_pi_env(),
            cwd=tempfile.gettempdir(),
        )
    except BaseException:
        if temp_dir is not None:
            temp_dir.cleanup()
        raise
    if callable(on_process):
        on_process(proc)
    stderr_chunks: deque[str] = deque(maxlen=64)
    stderr_thread: threading.Thread | None = None
    if proc.stderr is not None:
        def _drain_stderr() -> None:
            try:
                while True:
                    chunk = proc.stderr.read(4096)
                    if not chunk:
                        break
                    stderr_chunks.append(chunk)
            except (OSError, ValueError):
                pass
        stderr_thread = threading.Thread(target=_drain_stderr, name="pi-stderr-drain", daemon=True)
        stderr_thread.start()
    timed_out = threading.Event()

    def _on_timeout():
        timed_out.set()
        _terminate_process(proc)

    timer = threading.Timer(timeout, _on_timeout)
    timer.daemon = True
    timer.start()

    thinking_started_at: float | None = None
    completed = False
    try:
        assert proc.stdout is not None
        for raw_line in proc.stdout:
            if cancel_event is not None and cancel_event.is_set():
                break
            line = raw_line.strip()
            if not line or not line.startswith("{"):
                continue
            try:
                event = json.loads(line)
            except ValueError:
                continue
            if not isinstance(event, dict):
                continue
            event_type = event.get("type")
            if event_type == "message_update":
                sub = event.get("assistantMessageEvent")
                if not isinstance(sub, dict):
                    continue
                sub_type = sub.get("type")
                if sub_type == "thinking_delta":
                    delta = sub.get("delta")
                    if isinstance(delta, str) and delta:
                        if thinking_started_at is None:
                            thinking_started_at = time.monotonic()
                        thinking_parts.append(delta)
                        yield {"type": "thinking", "delta": delta}
                elif sub_type == "text_delta":
                    delta = sub.get("delta")
                    if isinstance(delta, str) and delta:
                        if thinking_started_at is not None:
                            with (details_lock or nullcontext()):
                                details.setdefault("thinkingSeconds", max(1, round(time.monotonic() - thinking_started_at)))
                        content_parts.append(delta)
                        yield {"type": "delta", "delta": delta}
                elif sub_type == "error":
                    raise RuntimeError(str(sub.get("error") or sub.get("message") or "pi stream error"))
            elif event_type == "tool_execution_start":
                tool_name = str(event.get("toolName") or "")
                args = event.get("args")
                if _is_search_tool(tool_name) and isinstance(args, dict):
                    query = args.get("query")
                    if isinstance(query, str) and query.strip():
                        cleaned = query.strip()
                        snap_details = None
                        with (details_lock or nullcontext()):
                            queries = list(details.get("searchQueries") or [])
                            if cleaned not in queries:
                                queries.append(cleaned)
                                details["searchQueries"] = queries
                                snap_details = dict(details)
                        if snap_details is not None:
                            yield {"type": "details", "details": snap_details}
            elif event_type == "tool_execution_end":
                tool_name = str(event.get("toolName") or "")
                if _is_search_tool(tool_name):
                    extracted = _extract_anysearch_sources(event.get("result"))
                    if extracted:
                        snap_details = None
                        with (details_lock or nullcontext()):
                            if _merge_provider_details(details, {"sources": extracted}):
                                snap_details = dict(details)
                        if snap_details is not None:
                            yield {"type": "details", "details": snap_details}
            elif event_type == "message_end":
                msg = event.get("message")
                if isinstance(msg, dict) and msg.get("role") == "assistant":
                    stop_reason = msg.get("stopReason")
                    error_msg = msg.get("errorMessage")
                    if stop_reason == "error" or error_msg:
                        raise RuntimeError(str(error_msg or "pi assistant error"))
                    ctx_tokens = _extract_usage_context_tokens(msg.get("usage"))
                    if ctx_tokens is not None:
                        with (details_lock or nullcontext()):
                            details["contextTokens"] = ctx_tokens
                            ctx_window = model_context_window()
                            if ctx_window is not None:
                                details["contextWindow"] = ctx_window
                            snap_details = dict(details)
                        yield {"type": "details", "details": snap_details}
                    if stop_reason in ("stop", "length", "end_turn"):
                        completed = True
            elif event_type in ("agent_end", "agent_settled"):
                completed = True
            elif event_type == "error":
                raise RuntimeError(str(event.get("error") or event.get("message") or "pi error"))

        if cancel_event is not None and cancel_event.is_set():
            _terminate_process(proc)
            return False
        returncode = proc.wait(timeout=5)
        if stderr_thread is not None:
            stderr_thread.join(timeout=1.0)
        if timed_out.is_set():
            raise TimeoutError("pi upstream timed out")
        if returncode != 0 and not completed:
            stderr_text = "".join(stderr_chunks).strip()
            raise RuntimeError(stderr_text or f"pi exited with code {returncode}")
        if thinking_started_at is not None:
            with (details_lock or nullcontext()):
                details.setdefault("thinkingSeconds", max(1, round(time.monotonic() - thinking_started_at)))
        return completed
    finally:
        timer.cancel()
        if callable(on_process):
            on_process(None)
        _terminate_process(proc)
        if proc.stdout:
            proc.stdout.close()
        if proc.stderr:
            proc.stderr.close()
        if stderr_thread is not None:
            stderr_thread.join(timeout=0.5)
        if temp_dir is not None:
            temp_dir.cleanup()


def _stream_from_http(
    upstream_messages: list[dict],
    *,
    attachments: list[dict] | None = None,
    base_url: str | None,
    model: str | None,
    timeout: int,
    content_parts: list[str],
    thinking_parts: list[str],
    details: dict,
    details_lock: threading.Lock | None = None,
    cancel_event: threading.Event | None = None,
):
    base = (base_url or configured_base_url()).rstrip("/")
    resolved_model = model or model_name()
    prepared_messages = [dict(m) for m in upstream_messages]
    if attachments:
        last_user_idx = next((i for i in range(len(prepared_messages) - 1, -1, -1) if prepared_messages[i].get("role") == "user"), None)
        if last_user_idx is not None:
            composed_text = _compose_user_text_with_attachments(
                str(prepared_messages[last_user_idx].get("content") or ""),
                attachments,
                include_binary_notes=True,
            )
            image_atts = [att for att in attachments if att.get("kind") == "image" and att.get("dataBase64")]
            if image_atts:
                parts: list[dict] = []
                parts.append({"type": "text", "text": composed_text or "请查看附带的图片。"})
                for img in image_atts:
                    parts.append({
                        "type": "image_url",
                        "image_url": {"url": f"data:{img['mimeType']};base64,{img['dataBase64']}"},
                    })
                prepared_messages[last_user_idx]["content"] = parts
            else:
                prepared_messages[last_user_idx]["content"] = composed_text
    payload = {
        "model": resolved_model,
        "messages": prepared_messages,
        "stream": True,
        "stream_options": {"include_usage": True},
    }
    request = urllib.request.Request(
        base + "/chat/completions",
        data=json.dumps(payload, ensure_ascii=False).encode("utf-8"),
        headers={"Content-Type": "application/json", "Accept": "text/event-stream"},
        method="POST",
    )
    host = (urlsplit(base).hostname or "").lower()
    if host in ("127.0.0.1", "localhost", "::1"):
        # Bypass macOS system proxies (e.g. FlClash) so loopback traffic goes direct.
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    else:
        opener = urllib.request.build_opener()
    thinking_started_at: float | None = None
    completed = False
    with opener.open(request, timeout=timeout) as response:
        for raw_line in response:
            if cancel_event is not None and cancel_event.is_set():
                break
            line = raw_line.decode("utf-8", errors="replace").rstrip("\r\n")
            if not line or line.startswith(":") or not line.startswith("data:"):
                continue
            data_str = line[5:].lstrip(" ")
            if data_str == "[DONE]":
                completed = True
                break
            try:
                chunk = json.loads(data_str)
            except ValueError:
                continue
            if not isinstance(chunk, dict):
                continue
            if chunk.get("error") and not chunk.get("choices"):
                raise RuntimeError(str(chunk["error"]))
            choices = chunk.get("choices")
            first = choices[0] if isinstance(choices, list) and choices else None
            delta = first.get("delta") if isinstance(first, dict) else None
            if not isinstance(delta, dict):
                delta = {}
            reasoning = delta.get("reasoning_content")
            if isinstance(reasoning, str) and reasoning:
                if thinking_started_at is None:
                    thinking_started_at = time.monotonic()
                thinking_parts.append(reasoning)
                yield {"type": "thinking", "delta": reasoning}
            text = delta.get("content")
            if isinstance(text, str) and text and thinking_started_at is not None:
                with (details_lock or nullcontext()):
                    details.setdefault("thinkingSeconds", max(1, round(time.monotonic() - thinking_started_at)))
            snap_details = None
            with (details_lock or nullcontext()):
                details_updated = _merge_provider_details(details, chunk, delta)
                ctx_tokens = _extract_usage_context_tokens(chunk.get("usage"))
                if ctx_tokens is not None:
                    details["contextTokens"] = ctx_tokens
                    ctx_window = model_context_window()
                    if ctx_window is not None:
                        details["contextWindow"] = ctx_window
                    details_updated = True
                if details_updated:
                    snap_details = dict(details)
            if snap_details is not None:
                yield {"type": "details", "details": snap_details}
            if isinstance(text, str) and text:
                content_parts.append(text)
                yield {"type": "delta", "delta": text}
    if cancel_event is not None and cancel_event.is_set():
        return False
    if thinking_started_at is not None:
        with (details_lock or nullcontext()):
            details.setdefault("thinkingSeconds", max(1, round(time.monotonic() - thinking_started_at)))
    return completed


def _stream_chat_iter(
    store: ChatStore,
    *,
    session_id: str | None,
    message: str,
    attachments: list[dict] | None = None,
    persisted_attachments: list[dict] | None = None,
    history: list | None,
    incognito: bool,
    base_url: str | None,
    model: str | None,
    thinking: str | None,
    timeout: int,
    editing_message_id: str | None,
    retry_message_id: str | None,
    personalize: bool,
    web_search: bool = True,
    tool_access_mode: str | None = None,
    project_instructions: str | None = None,
):
    copied_ids = None
    user_message_id = None
    expected_tail = None
    user_details = {"attachments": persisted_attachments} if persisted_attachments else None
    if incognito:
        sid = session_id or "incognito"
        title = "无痕模式"
        upstream_messages = _sanitize_history(history) + [{"role": "user", "content": message}]
    else:
        if editing_message_id is not None:
            branch = store.branch_from_message(session_id, editing_message_id, message)
            if branch is None:
                yield {"type": "error", "error": "找不到原消息，请重新打开会话后再编辑。"}
                return
            session, user_message_id, copied_ids = branch
        elif retry_message_id is not None:
            existing = store.get_session(session_id)
            retry = store.retry_context(session_id, retry_message_id) if existing else None
            if retry is None:
                yield {"type": "error", "error": "找不到可重新生成的消息，请重新打开会话。"}
                return
            upstream_messages, expected_tail = retry
            session, user_message_id = existing["session"], retry_message_id
        else:
            existing = store.get_session(session_id) if session_id else None
            if session_id and existing is None:
                yield {"type": "error", "error": "这条会话已不存在，请返回对话列表。"}
                return
            session = existing["session"] if existing else store.create_session(title=_auto_title(message, attachments))
            user_message_id = store.append_message(session["id"], "user", message, details=user_details)["id"]
        sid = session["id"]
        title = session["title"]
        if retry_message_id is None:
            upstream_messages = store.load_openai_messages(sid)

    if personalize:
        profile = store.get_profile(prompt_only=True)
        context = []
        if profile["nickname"]:
            context.append("用户希望被称为 " + json.dumps(profile["nickname"], ensure_ascii=False) + "。")
        if profile["instructions"]:
            context.append("用户保存的个人指令：\n" + profile["instructions"])
        if isinstance(project_instructions, str) and project_instructions.strip():
            context.append("项目背景与指令：\n" + project_instructions.strip()[:MAX_PROJECT_INSTRUCTIONS_CHARS])
        if context:
            upstream_messages.insert(0, {"role": "system", "content": "\n\n".join(context)})

    session_event = {"type": "session", "sessionId": sid, "title": title, "incognito": incognito}
    if user_message_id is not None:
        session_event["userMessageId"] = user_message_id
    if copied_ids is not None:
        session_event["copiedMessageIds"] = copied_ids
    yield session_event

    content_parts: list[str] = []
    thinking_parts: list[str] = []
    details: dict = {}
    asst_id = str(uuid.uuid4())
    persisted = False
    failed = False
    completed = False

    def _persist_if_needed():
        nonlocal persisted
        if persisted or incognito or retry_message_id is not None:
            return
        full_content = "".join(content_parts)
        full_thinking = "".join(thinking_parts)
        if full_content or full_thinking:
            store.append_message(
                sid,
                "assistant",
                full_content,
                thinking=full_thinking,
                message_id=asst_id,
                details=details,
            )
            persisted = True

    try:
        if chat_backend(base_url) == "pi":
            completed = yield from _stream_from_pi(
                upstream_messages,
                attachments=attachments,
                model=model,
                thinking=thinking,
                enable_search=bool(personalize and web_search),
                tool_access_mode=tool_access_mode,
                timeout=timeout,
                content_parts=content_parts,
                thinking_parts=thinking_parts,
                details=details,
            )
        else:
            completed = yield from _stream_from_http(
                upstream_messages,
                attachments=attachments,
                base_url=base_url,
                model=model,
                timeout=timeout,
                content_parts=content_parts,
                thinking_parts=thinking_parts,
                details=details,
            )
    except Exception as error:  # noqa: BLE001
        failed = True
        sys.stderr.write(f"chat upstream error: {error!r}\n")
        yield {"type": "error", "error": "upstream failed"}
    finally:
        _persist_if_needed()

    if not failed and retry_message_id is not None:
        if not completed or not "".join(content_parts).strip():
            yield {"type": "error", "error": "没有收到完整的新回复，已保留原回复。"}
            return
        if not store.replace_reply(
            sid, retry_message_id, expected_tail, asst_id, "".join(content_parts), "".join(thinking_parts), details
        ):
            yield {"type": "error", "error": "会话已更新，请重新打开后再试。"}
            return
    if not failed:
        yield {"type": "done", "sessionId": sid, "messageId": asst_id}


class ChatRun:
    """Single decoupled background Chat generation run with replayable seq buffer."""

    def __init__(
        self,
        *,
        run_id: str,
        session_id: str,
        title: str,
        incognito: bool,
        user_message_id: str | None,
        copied_ids: dict | None,
        assistant_message_id: str,
        is_retry: bool = False,
    ) -> None:
        self.run_id = run_id
        self.session_id = session_id
        self.title = title
        self.incognito = incognito
        self.user_message_id = user_message_id
        self.copied_ids = copied_ids
        self.assistant_message_id = assistant_message_id
        self.is_retry = is_retry

        self._lock = threading.Lock()
        self.status = "running"
        self.error: str | None = None
        self.seq = 0
        self.events: deque[tuple[int, dict]] = deque(maxlen=4000)
        self.subscribers: dict[str, queue.Queue[tuple[int, dict] | None]] = {}
        self.cancel_event = threading.Event()
        self.finished_at: float | None = None
        self.content_parts: list[str] = []
        self.thinking_parts: list[str] = []
        self.details: dict = {}
        self._proc: subprocess.Popen | None = None
        self._done_event = threading.Event()

    def set_process(self, proc: subprocess.Popen | None) -> None:
        with self._lock:
            self._proc = proc
            should_kill = proc is not None and self.cancel_event.is_set()
        if should_kill and proc is not None:
            _terminate_process(proc)

    def emit(self, event: dict) -> int:
        with self._lock:
            self.seq += 1
            seq = self.seq
            self.events.append((seq, event))
            subs = list(self.subscribers.values())
        for q in subs:
            try:
                q.put_nowait((seq, event))
            except queue.Full:
                try:
                    q.get_nowait()
                except queue.Empty:
                    pass
                try:
                    q.put_nowait((seq, event))
                except queue.Full:
                    pass
        return seq

    def finish(self, status: str, *, error: str | None = None) -> None:
        with self._lock:
            self.status = status
            self.error = error
            self.finished_at = time.monotonic()
            subs = list(self.subscribers.values())
            self._done_event.set()
        for q in subs:
            try:
                q.put_nowait(None)
            except queue.Full:
                try:
                    q.get_nowait()
                except queue.Empty:
                    pass
                try:
                    q.put_nowait(None)
                except queue.Full:
                    pass

    def subscribe(self, *, after_seq: int = 0) -> tuple[str, list[tuple[int, dict]], queue.Queue[tuple[int, dict] | None], bool]:
        sub_id = uuid.uuid4().hex[:12]
        sub_q: queue.Queue[tuple[int, dict] | None] = queue.Queue(maxsize=1024)
        with self._lock:
            backlog = [(seq, evt) for seq, evt in self.events if seq > after_seq]
            is_finished = self.status != "running"
            if not is_finished:
                self.subscribers[sub_id] = sub_q
        return sub_id, backlog, sub_q, is_finished

    def unsubscribe(self, sub_id: str) -> None:
        with self._lock:
            self.subscribers.pop(sub_id, None)

    def abort(self) -> bool:
        with self._lock:
            if self.status != "running":
                return False
            self.cancel_event.set()
            proc = self._proc
        if proc is not None:
            _terminate_process(proc)
        return True

    def info(self) -> dict:
        with self._lock:
            return {
                "runId": self.run_id,
                "sessionId": self.session_id,
                "assistantMessageId": self.assistant_message_id,
                "status": self.status,
                "latestSeq": self.seq,
                "content": "".join(self.content_parts),
                "thinking": "".join(self.thinking_parts),
                "details": dict(self.details) if self.details else None,
                "error": self.error,
                "isRetry": self.is_retry,
            }


class ChatRunManager:
    """Manages detached background Chat completions so client disconnects never kill generation."""

    RETENTION_SECONDS = 600.0

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._new_session_lock = threading.Lock()
        self._runs_by_id: dict[str, ChatRun] = {}
        self._active_by_session: dict[str, ChatRun] = {}
        self._recent_by_session: dict[str, ChatRun] = {}

    def _prune_locked(self) -> None:
        now = time.monotonic()
        stale_ids = [
            rid for rid, r in self._runs_by_id.items()
            if r.finished_at is not None and (now - r.finished_at) > self.RETENTION_SECONDS
        ]
        for rid in stale_ids:
            run = self._runs_by_id.pop(rid, None)
            if run and not run.incognito and self._recent_by_session.get(run.session_id) is run:
                self._recent_by_session.pop(run.session_id, None)

    def get_run(self, run_id: str) -> ChatRun | None:
        with self._lock:
            self._prune_locked()
            return self._runs_by_id.get(run_id)

    def get_session_run(self, session_id: str) -> ChatRun | None:
        with self._lock:
            self._prune_locked()
            return self._active_by_session.get(session_id) or self._recent_by_session.get(session_id)

    def is_session_running(self, session_id: str) -> bool:
        with self._lock:
            run = self._active_by_session.get(session_id)
            return bool(run and run.status == "running")

    def active_run_info(self, session_id: str) -> dict | None:
        with self._lock:
            self._prune_locked()
            run = self._active_by_session.get(session_id)
            if run is not None:
                return run.info()
            recent = self._recent_by_session.get(session_id)
            if recent is not None and recent.status == "error":
                return recent.info()
            return None

    def abort_session(self, session_id: str) -> bool:
        with self._lock:
            run = self._active_by_session.get(session_id)
        return run.abort() if run is not None else False

    def abort_run(self, run_id: str) -> bool:
        with self._lock:
            run = self._runs_by_id.get(run_id)
        return run.abort() if run is not None else False

    def abort_all(self) -> int:
        with self._lock:
            runs = list(self._active_by_session.values())
        count = 0
        for run in runs:
            if run.abort():
                count += 1
        return count

    def start_new_run(self, store, *, new_session_id, **kwargs):
        # Serialize the first submission so a lost HTTP acknowledgement never creates a second turn.
        with self._new_session_lock:
            previous = self.get_session_run(new_session_id)
            if previous is not None:
                return previous
            if store.get_session(new_session_id) is not None:
                return None
            return self.start_run(store, new_session_id=new_session_id, **kwargs)

    def start_run(
        self,
        store: ChatStore,
        *,
        session_id: str | None = None,
        message: str = "",
        attachments: list | None = None,
        history: list | None = None,
        incognito: bool = False,
        base_url: str | None = None,
        model: str | None = None,
        thinking: str | None = None,
        timeout: int = DEFAULT_CHAT_TIMEOUT,
        editing_message_id: str | None = None,
        retry_message_id: str | None = None,
        personalize: bool = True,
        web_search: bool = True,
        tool_access_mode: str | None = None,
        project_instructions: str | None = None,
        new_session_id: str | None = None,
    ) -> ChatRun:
        normalized_attachments, persisted_attachments = validate_attachments(attachments)
        if not isinstance(message, str) or (not message.strip() and not normalized_attachments):
            raise ValueError("message must be a non-empty string")
        if len(message) > MAX_MESSAGE_CHARS:
            raise ValueError(f"message exceeds {MAX_MESSAGE_CHARS} characters")
        if thinking is not None:
            if not isinstance(thinking, str) or thinking.strip().lower() not in VALID_THINKING_LEVELS:
                raise ValueError("invalid thinking level")
            thinking = thinking.strip().lower()
        if tool_access_mode is not None:
            if not isinstance(tool_access_mode, str) or tool_access_mode.strip().lower() not in VALID_TOOL_ACCESS_MODES:
                raise ValueError("invalid tool access mode")
            tool_access_mode = tool_access_mode.strip().lower()
        if project_instructions is not None:
            if not isinstance(project_instructions, str) or len(project_instructions) > MAX_PROJECT_INSTRUCTIONS_CHARS:
                raise ValueError("invalid project instructions")
        if editing_message_id is not None and (not session_id or incognito):
            raise ValueError("editing requires an existing saved session")
        if retry_message_id is not None and (not session_id or incognito or editing_message_id is not None):
            raise ValueError("retry requires an existing saved message")

        incognito = bool(incognito)
        copied_ids = None
        user_message_id = None
        expected_tail = None
        setup_error: str | None = None
        upstream_messages: list[dict] = []
        user_details = {"attachments": persisted_attachments} if persisted_attachments else None

        if incognito:
            sid = session_id or "incognito"
            title = "无痕模式"
            upstream_messages = _sanitize_history(history) + [{"role": "user", "content": message}]
        else:
            if editing_message_id is not None:
                branch = store.branch_from_message(session_id, editing_message_id, message)
                if branch is None:
                    sid, title = session_id or "", ""
                    setup_error = "找不到原消息，请重新打开会话后再编辑。"
                else:
                    session, user_message_id, copied_ids = branch
                    sid, title = session["id"], session["title"]
            elif retry_message_id is not None:
                existing = store.get_session(session_id)
                retry = store.retry_context(session_id, retry_message_id) if existing else None
                if retry is None:
                    sid, title = session_id or "", ""
                    setup_error = "找不到可重新生成的消息，请重新打开会话。"
                else:
                    upstream_messages, expected_tail = retry
                    session, user_message_id = existing["session"], retry_message_id
                    sid, title = session["id"], session["title"]
            else:
                existing = store.get_session(session_id) if session_id else None
                if session_id and existing is None:
                    sid, title = session_id, ""
                    setup_error = "这条会话已不存在，请返回对话列表。"
                elif existing:
                    session = existing["session"]
                    user_message_id = store.append_message(session["id"], "user", message, details=user_details)["id"]
                    sid, title = session["id"], session["title"]
                else:
                    user_message_id = str(uuid.uuid4())
                    initial_history = []
                    if new_session_id and history:
                        copied_ids = {}
                        for entry in _sanitize_history(history, include_ids=True):
                            mid = str(uuid.uuid4())
                            initial_history.append((mid, entry["role"], entry["content"]))
                            if "id" in entry:
                                copied_ids[entry["id"]] = mid
                    session = store.create_session(
                        title=_auto_title(message, normalized_attachments),
                        session_id=new_session_id,
                        first_message=(user_message_id, message),
                        first_details=user_details,
                        initial_history=initial_history,
                    )
                    sid, title = session["id"], session["title"]
            if setup_error is None and retry_message_id is None:
                upstream_messages = store.load_openai_messages(sid)

        run_id = uuid.uuid4().hex
        asst_id = str(uuid.uuid4())
        run = ChatRun(
            run_id=run_id,
            session_id=sid,
            title=title,
            incognito=incognito,
            user_message_id=user_message_id,
            copied_ids=copied_ids,
            assistant_message_id=asst_id,
            is_retry=(retry_message_id is not None),
        )

        if setup_error is not None:
            run.emit({"type": "error", "error": setup_error})
            run.finish("error", error=setup_error)
            with self._lock:
                self._runs_by_id[run_id] = run
            return run

        if not incognito and retry_message_id is None:
            store.append_message(sid, "assistant", "", thinking="", message_id=asst_id, details={})

        if personalize:
            profile = store.get_profile(prompt_only=True)
            context = []
            if profile["nickname"]:
                context.append("用户希望被称为 " + json.dumps(profile["nickname"], ensure_ascii=False) + "。")
            if profile["instructions"]:
                context.append("用户保存的个人指令：\n" + profile["instructions"])
            if isinstance(project_instructions, str) and project_instructions.strip():
                context.append("项目背景与指令：\n" + project_instructions.strip()[:MAX_PROJECT_INSTRUCTIONS_CHARS])
            if context:
                upstream_messages.insert(0, {"role": "system", "content": "\n\n".join(context)})

        session_event = {"type": "session", "sessionId": sid, "title": title, "incognito": incognito}
        if user_message_id is not None:
            session_event["userMessageId"] = user_message_id
        if copied_ids is not None:
            session_event["copiedMessageIds"] = copied_ids
        run.emit(session_event)

        prior_run: ChatRun | None = None
        with self._lock:
            self._prune_locked()
            self._runs_by_id[run_id] = run
            if not incognito:
                prior_run = self._active_by_session.get(sid)
                self._active_by_session[sid] = run
                self._recent_by_session.pop(sid, None)
        if prior_run is not None:
            prior_run.abort()

        def _worker() -> None:
            completed = False
            failed = False
            last_flush = time.monotonic()
            backend_mode = chat_backend(base_url)

            def _flush(force: bool = False) -> None:
                nonlocal last_flush
                if incognito or retry_message_id is not None:
                    return
                now_t = time.monotonic()
                if not force and (now_t - last_flush) < 0.8:
                    return
                last_flush = now_t
                with run._lock:
                    c_text = "".join(run.content_parts)
                    t_text = "".join(run.thinking_parts)
                    d_copy = dict(run.details)
                store.update_message(sid, asst_id, content=c_text, thinking=t_text, details=d_copy)

            try:
                if backend_mode == "pi":
                    gen = _stream_from_pi(
                        upstream_messages,
                        attachments=normalized_attachments,
                        model=model,
                        thinking=thinking,
                        enable_search=bool(personalize and web_search),
                        tool_access_mode=tool_access_mode,
                        timeout=timeout,
                        content_parts=run.content_parts,
                        thinking_parts=run.thinking_parts,
                        details=run.details,
                        details_lock=run._lock,
                        cancel_event=run.cancel_event,
                        on_process=run.set_process,
                    )
                else:
                    gen = _stream_from_http(
                        upstream_messages,
                        attachments=normalized_attachments,
                        base_url=base_url,
                        model=model,
                        timeout=timeout,
                        content_parts=run.content_parts,
                        thinking_parts=run.thinking_parts,
                        details=run.details,
                        details_lock=run._lock,
                        cancel_event=run.cancel_event,
                    )
                try:
                    while True:
                        evt = next(gen)
                        run.emit(evt)
                        _flush(force=(evt.get("type") == "details"))
                except StopIteration as stop:
                    completed = bool(stop.value)
            except Exception as error:  # noqa: BLE001
                if not run.cancel_event.is_set():
                    failed = True
                    sys.stderr.write(f"chat upstream error: {error!r}\n")

            cancelled = run.cancel_event.is_set()
            with run._lock:
                full_content = "".join(run.content_parts)
                full_thinking = "".join(run.thinking_parts)
                final_details = dict(run.details)

            try:
                if cancelled:
                    if not incognito and retry_message_id is None:
                        if full_content or full_thinking or final_details:
                            _flush(force=True)
                        else:
                            store.delete_message(sid, asst_id)
                    run.emit({"type": "done", "sessionId": sid, "messageId": asst_id, "cancelled": True})
                    run.finish("cancelled")
                elif failed:
                    if not incognito and retry_message_id is None:
                        if full_content or full_thinking:
                            _flush(force=True)
                        else:
                            store.delete_message(sid, asst_id)
                    run.emit({"type": "error", "error": "upstream failed"})
                    run.finish("error", error="upstream failed")
                elif retry_message_id is not None:
                    if not completed or not full_content.strip():
                        err_text = "没有收到完整的新回复，已保留原回复。"
                        run.emit({"type": "error", "error": err_text})
                        run.finish("error", error=err_text)
                    elif not store.replace_reply(
                        sid, retry_message_id, expected_tail, asst_id, full_content, full_thinking, final_details
                    ):
                        err_text = "会话已更新，请重新打开后再试。"
                        run.emit({"type": "error", "error": err_text})
                        run.finish("error", error=err_text)
                    else:
                        run.emit({"type": "done", "sessionId": sid, "messageId": asst_id})
                        run.finish("done")
                else:
                    if not incognito:
                        if full_content or full_thinking or final_details:
                            _flush(force=True)
                        else:
                            store.delete_message(sid, asst_id)
                    run.emit({"type": "done", "sessionId": sid, "messageId": asst_id})
                    run.finish("done")
            except Exception as error:  # noqa: BLE001
                sys.stderr.write(f"chat persist error: {error!r}\n")
                if run.finished_at is None:
                    run.emit({"type": "error", "error": "internal error"})
                    run.finish("error", error="internal error")
            finally:
                with self._lock:
                    if not incognito and self._active_by_session.get(sid) is run:
                        self._active_by_session.pop(sid, None)
                        self._recent_by_session[sid] = run

        thread = threading.Thread(target=_worker, name=f"chat-run-{run_id[:8]}", daemon=True)
        thread.start()
        return run
