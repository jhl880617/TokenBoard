"""Zero-modification Pi CLI adapter: cold JSONL reader + live `pi --mode rpc` manager."""

from __future__ import annotations

import base64
from collections import OrderedDict
import datetime as dt
import json
import os
from pathlib import Path
import queue
import re
import shutil
import subprocess
import tempfile
import threading
import time
from typing import Any, Callable
import uuid

from .base import (
    CodeAdapter,
    CodeSessionSummary,
    EngineStatus,
    classify_tool,
    extract_tool_diff,
    strip_ansi,
    summarize_tool_arguments,
)

HOME = Path.home()
IDLE_TIMEOUT_SECONDS = 900.0
BLOCKING_UI_METHODS = frozenset({"confirm", "select", "input", "editor"})


def _attachments_root() -> Path:
    conf_dir = os.environ.get("TOKENBOARD_CONFIG_DIR", "").strip()
    base_dir = Path(conf_dir) if conf_dir else (HOME / ".config/tokenboard")
    return base_dir / "attachments"


def _safe_attachment_session_dir(session_id: str) -> str:
    cleaned = re.sub(r"[^A-Za-z0-9._-]", "_", str(session_id or "")).strip("._")
    return cleaned or "session"


def _prune_expired_attachments(max_age_seconds: float = 86400.0) -> None:
    root = _attachments_root()
    if not root.is_dir():
        return
    cutoff = time.time() - max_age_seconds
    try:
        entries = list(root.iterdir())
    except OSError:
        return
    for subdir in entries:
        if subdir.is_symlink() or not subdir.is_dir():
            continue
        try:
            for item in list(subdir.iterdir()):
                if item.is_symlink() or not item.is_file():
                    continue
                try:
                    if item.stat().st_mtime < cutoff:
                        item.unlink(missing_ok=True)
                except OSError:
                    pass
            if not any(subdir.iterdir()):
                subdir.rmdir()
        except OSError:
            pass


VALID_THINKING_LEVELS = frozenset({"off", "minimal", "low", "medium", "high", "xhigh", "max"})

GUARANTEED_BUILTIN_COMMANDS = (
    {"name": "compact", "description": "压缩当前上下文，释放窗口空间", "source": "builtin"},
    {"name": "new", "description": "新建编程会话", "source": "builtin"},
    {"name": "model", "description": "切换模型与思考档位", "source": "builtin"},
    {"name": "thinking", "description": "调整推理思考强度", "source": "builtin"},
)


def _pi_env() -> dict[str, str]:
    env = os.environ.copy()
    extra_paths = [
        str(HOME / ".local" / "bin"),
        str(HOME / ".pi" / "agent" / "bin"),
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


def _parse_token_count_text(raw: Any) -> int | None:
    if isinstance(raw, (int, float)) and not isinstance(raw, bool) and raw > 0:
        return int(raw)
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


def _extract_usage_context_tokens(usage: Any) -> int | None:
    if not isinstance(usage, dict):
        return None

    def _num(*keys: str) -> int:
        for k in keys:
            v = usage.get(k)
            if isinstance(v, (int, float)) and not isinstance(v, bool) and v > 0:
                return int(v)
        return 0

    inp = _num("input", "inputTokens", "prompt_tokens")
    out = _num("output", "outputTokens", "completion_tokens")
    cache_read = _num("cacheRead", "cachedInputTokens", "cache_read_input_tokens")
    cache_write = _num("cacheWrite", "cacheCreationTokens", "cache_creation_input_tokens")
    total = _num("totalTokens", "total_tokens")
    val = max(inp + cache_read + cache_write + out, total)
    return val if val > 0 else None


def _parse_iso_ms(value: Any) -> float | None:
    if isinstance(value, (int, float)) and not isinstance(value, bool) and value > 0:
        return float(value) if value > 10_000_000_000 else float(value) * 1000.0
    if not isinstance(value, str) or not value.strip():
        return None
    try:
        parsed = dt.datetime.fromisoformat(value.strip().replace("Z", "+00:00"))
        if parsed.tzinfo is None:
            parsed = parsed.replace(tzinfo=dt.timezone.utc)
        return parsed.timestamp() * 1000.0
    except ValueError:
        return None


def _safe_attachment_filename(name: str) -> str:
    base = Path(str(name or "attachment")).name
    cleaned = re.sub(r"[^A-Za-z0-9._\-\u4e00-\u9fff]", "_", base).strip("._")
    if not cleaned:
        cleaned = "attachment"
    return cleaned[:100]


def _merge_commands(raw_commands: list[dict[str, Any]]) -> list[dict[str, Any]]:
    merged: list[dict[str, Any]] = []
    seen: set[str] = set()
    for cmd in raw_commands:
        if not isinstance(cmd, dict):
            continue
        name = str(cmd.get("name") or "").strip()
        if not name or name in seen:
            continue
        seen.add(name)
        merged.append(cmd)
    for builtin in GUARANTEED_BUILTIN_COMMANDS:
        if builtin["name"] not in seen:
            seen.add(builtin["name"])
            merged.append(dict(builtin))
    return merged


def _iso_now() -> str:
    return dt.datetime.now(dt.timezone.utc).isoformat().replace("+00:00", "Z")


def _ts_to_iso(value: Any, fallback: str) -> str:
    if isinstance(value, str) and value.strip():
        return value.strip()
    if isinstance(value, (int, float)) and value > 0:
        secs = value / 1000.0 if value > 10_000_000_000 else float(value)
        return dt.datetime.fromtimestamp(secs, tz=dt.timezone.utc).isoformat().replace("+00:00", "Z")
    return fallback


def _encode_pi_cwd(cwd: str) -> str:
    cleaned = cwd.strip("/")
    return f"--{cleaned.replace('/', '-')}--" if cleaned else "----"


def _extract_text_blocks(content: Any) -> tuple[str, str]:
    """Return (visible_text, thinking_text) from message content."""
    if isinstance(content, str):
        return content, ""
    if not isinstance(content, list):
        return "", ""
    texts: list[str] = []
    thoughts: list[str] = []
    for block in content:
        if not isinstance(block, dict):
            continue
        btype = block.get("type")
        if btype == "text":
            val = block.get("text")
            if isinstance(val, str) and val:
                texts.append(val)
        elif btype == "thinking":
            val = block.get("thinking")
            if isinstance(val, str) and val:
                thoughts.append(val)
        elif btype == "image":
            texts.append("[图片附件]")
    return "\n".join(texts), "\n\n".join(thoughts)


def _extract_tool_output_text(content: Any, details: Any = None) -> str:
    parts: list[str] = []
    if isinstance(content, str) and content.strip():
        parts.append(strip_ansi(content))
    elif isinstance(content, list):
        for block in content:
            if isinstance(block, dict) and block.get("type") == "text":
                text = block.get("text")
                if isinstance(text, str) and text:
                    parts.append(strip_ansi(text))
    elif isinstance(details, dict):
        output = details.get("output") or details.get("stdout") or details.get("text")
        if isinstance(output, str) and output:
            parts.append(strip_ansi(output))
    text = "\n".join(parts).strip()
    if len(text) > 12000:
        return text[:12000] + "\n... (输出过长已截断)"
    return text


def _chain_active_entries(entries: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """Follow parentId chain from last entry when available, else return chronological list."""
    if not entries:
        return []
    by_id: dict[str, dict[str, Any]] = {}
    for entry in entries:
        eid = entry.get("id")
        if isinstance(eid, str) and eid:
            by_id[eid] = entry
    leaf = entries[-1]
    leaf_id = leaf.get("id")
    if not isinstance(leaf_id, str) or leaf_id not in by_id or not any("parentId" in e for e in entries):
        return entries

    chain: list[dict[str, Any]] = []
    visited: set[str] = set()
    cur: dict[str, Any] | None = leaf
    while cur is not None:
        cid = cur.get("id")
        if isinstance(cid, str):
            if cid in visited:
                break
            visited.add(cid)
        chain.append(cur)
        pid = cur.get("parentId")
        if not isinstance(pid, str) or pid not in by_id:
            break
        cur = by_id[pid]
    chain.reverse()
    return chain


def parse_pi_session_file(path: Path, *, include_timeline: bool = False) -> dict[str, Any] | None:
    try:
        stat = path.stat()
        raw_text = path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return None

    lines = [line for line in raw_text.splitlines() if line.strip()]
    if not lines:
        return None
    try:
        header = json.loads(lines[0])
    except json.JSONDecodeError:
        return None
    if not isinstance(header, dict) or header.get("type") != "session":
        return None

    session_id = str(header.get("id") or path.stem)
    cwd = str(header.get("cwd") or str(HOME))
    created_at = _ts_to_iso(header.get("timestamp"), _ts_to_iso(stat.st_mtime, _iso_now()))
    updated_at = created_at
    project_name = Path(cwd).name or cwd

    entries: list[dict[str, Any]] = []
    latest_name: str | None = None
    for line in lines[1:]:
        try:
            obj = json.loads(line)
        except json.JSONDecodeError:
            continue
        if isinstance(obj, dict):
            entries.append(obj)
            if obj.get("type") == "session_info":
                name = obj.get("name")
                if isinstance(name, str) and name.strip():
                    latest_name = name.strip()

    active_entries = _chain_active_entries(entries)

    model: str | None = None
    thinking_level: str | None = None
    first_user_prompt = ""
    last_preview = ""
    message_count = 0
    latest_context_tokens: int | None = None
    last_user_ms: float | None = None
    timeline: list[dict[str, Any]] = []
    tool_index: dict[str, dict[str, Any]] = {}
    tool_start_ms: dict[str, float] = {}
    file_changes_total: dict[str, tuple[int, int]] = {}

    for idx, entry in enumerate(active_entries):
        etype = entry.get("type")
        ets = _ts_to_iso(entry.get("timestamp"), updated_at)
        if ets > updated_at:
            updated_at = ets

        if etype == "model_change":
            prov = str(entry.get("provider") or "").strip()
            mid = str(entry.get("modelId") or "").strip()
            if mid:
                model = f"{prov}/{mid}" if prov else mid
            continue
        if etype == "thinking_level_change":
            tl = entry.get("thinkingLevel")
            if isinstance(tl, str) and tl.strip():
                thinking_level = tl.strip()
            continue
        if etype == "session_info":
            name = entry.get("name")
            if isinstance(name, str) and name.strip():
                latest_name = name.strip()
            continue
        if etype == "compaction":
            summary = str(entry.get("summary") or "").strip()
            tokens_before = entry.get("tokensBefore")
            if include_timeline:
                timeline.append(
                    {
                        "id": str(entry.get("id") or f"compact-{idx}"),
                        "role": "compaction",
                        "text": summary or "已自动压缩早期上下文",
                        "thinking": "",
                        "tokensBefore": tokens_before if isinstance(tokens_before, int) else None,
                        "sourceClient": "pi",
                        "timestamp": ets,
                    }
                )
            continue
        if etype != "message":
            continue

        msg = entry.get("message")
        if not isinstance(msg, dict):
            continue
        role = msg.get("role")
        if role == "system":
            continue

        msg_ts = _ts_to_iso(msg.get("timestamp"), ets)
        if msg_ts > updated_at:
            updated_at = msg_ts

        if role == "user":
            text, _ = _extract_text_blocks(msg.get("content"))
            clean = text.strip()
            user_ms = _parse_iso_ms(msg_ts)
            if user_ms is not None:
                last_user_ms = user_ms
            if clean:
                message_count += 1
                if not first_user_prompt:
                    first_user_prompt = clean
                last_preview = clean[:120]
            if include_timeline and clean:
                timeline.append(
                    {
                        "id": str(entry.get("id") or f"user-{idx}"),
                        "role": "user",
                        "text": clean,
                        "thinking": "",
                        "sourceClient": "pi",
                        "timestamp": msg_ts,
                    }
                )
        elif role == "assistant":
            m_prov = str(msg.get("provider") or "").strip()
            m_id = str(msg.get("model") or "").strip()
            if m_id:
                model = f"{m_prov}/{m_id}" if m_prov else m_id
            ctx_tokens = _extract_usage_context_tokens(msg.get("usage"))
            if ctx_tokens is not None:
                latest_context_tokens = ctx_tokens
            asst_ms = _parse_iso_ms(msg_ts)
            raw_dur = msg.get("durationMs")
            asst_duration_ms = int(raw_dur) if isinstance(raw_dur, (int, float)) else None
            if asst_duration_ms is None and last_user_ms is not None and asst_ms is not None:
                delta_ms = asst_ms - last_user_ms
                if 0 < delta_ms < 7_200_000:
                    asst_duration_ms = int(round(delta_ms))
            content = msg.get("content")
            text, thinking = _extract_text_blocks(content)
            err_msg = msg.get("errorMessage")
            if isinstance(err_msg, str) and err_msg.strip() and not text.strip():
                text = f"错误：{err_msg.strip()}"
            if text.strip() or thinking.strip():
                message_count += 1
                if text.strip():
                    last_preview = text.strip()[:120]
            if include_timeline and (text.strip() or thinking.strip()):
                timeline.append(
                    {
                        "id": str(entry.get("id") or f"asst-{idx}"),
                        "role": "assistant",
                        "text": text.strip(),
                        "thinking": thinking.strip(),
                        "model": model,
                        "durationMs": asst_duration_ms,
                        "sourceClient": "pi",
                        "timestamp": msg_ts,
                    }
                )
            if isinstance(content, list):
                for t_idx, block in enumerate(content):
                    if not isinstance(block, dict) or block.get("type") != "toolCall":
                        continue
                    tc_id = str(block.get("toolCallId") or block.get("id") or f"{idx}-{t_idx}")
                    tc_name = str(block.get("toolName") or block.get("name") or "tool")
                    tc_args = block.get("input") or block.get("arguments") or {}
                    if not isinstance(tc_args, dict):
                        tc_args = {}
                    diff_obj = extract_tool_diff(tc_name, tc_args)
                    if diff_obj:
                        file_changes_total[diff_obj["path"]] = (diff_obj["added"], diff_obj["removed"])
                    if asst_ms is not None:
                        tool_start_ms[tc_id] = asst_ms
                    tool_item = {
                        "id": f"tool-{tc_id}",
                        "role": "tool",
                        "text": "",
                        "thinking": "",
                        "sourceClient": "pi",
                        "timestamp": msg_ts,
                        "toolCall": {
                            "id": tc_id,
                            "name": tc_name,
                            "kind": classify_tool(tc_name),
                            "summary": summarize_tool_arguments(tc_name, tc_args),
                            "arguments": tc_args,
                            "output": "",
                            "isError": False,
                            "status": "done",
                            "durationMs": None,
                            "diff": diff_obj,
                        },
                    }
                    tool_index[tc_id] = tool_item
                    if include_timeline:
                        timeline.append(tool_item)
        elif role == "toolResult":
            tc_id = str(msg.get("toolCallId") or "")
            tc_name = str(msg.get("toolName") or "")
            output = _extract_tool_output_text(msg.get("content"), msg.get("details"))
            is_err = bool(msg.get("isError"))
            duration_ms = int(msg["durationMs"]) if isinstance(msg.get("durationMs"), (int, float)) else None
            if duration_ms is None and tc_id in tool_start_ms:
                res_ms = _parse_iso_ms(msg_ts)
                if res_ms is not None:
                    delta_ms = res_ms - tool_start_ms[tc_id]
                    if 0 <= delta_ms < 7_200_000:
                        duration_ms = int(round(delta_ms))
            existing_item = tool_index.get(tc_id)
            if existing_item is not None:
                tc = existing_item["toolCall"]
                tc["output"] = output
                tc["isError"] = is_err
                tc["status"] = "error" if is_err else "done"
                tc["durationMs"] = duration_ms
                if tc["diff"] is None:
                    diff_obj = extract_tool_diff(tc["name"], tc.get("arguments"), msg.get("details"))
                    if diff_obj:
                        tc["diff"] = diff_obj
                        file_changes_total[diff_obj["path"]] = (diff_obj["added"], diff_obj["removed"])
            elif include_timeline and (output or tc_name):
                diff_obj = extract_tool_diff(tc_name, {}, msg.get("details"))
                if diff_obj:
                    file_changes_total[diff_obj["path"]] = (diff_obj["added"], diff_obj["removed"])
                timeline.append(
                    {
                        "id": f"toolres-{tc_id or idx}",
                        "role": "tool",
                        "text": "",
                        "thinking": "",
                        "sourceClient": "pi",
                        "timestamp": msg_ts,
                        "toolCall": {
                            "id": tc_id or f"toolres-{idx}",
                            "name": tc_name or "tool",
                            "kind": classify_tool(tc_name),
                            "summary": tc_name or "工具输出",
                            "arguments": {},
                            "output": output,
                            "isError": is_err,
                            "status": "error" if is_err else "done",
                            "durationMs": duration_ms,
                            "diff": diff_obj,
                        },
                    }
                )
        elif role == "bashExecution":
            cmd = str(msg.get("command") or "").strip()
            out = strip_ansi(str(msg.get("output") or "")).strip()
            exit_code = msg.get("exitCode")
            is_err = (isinstance(exit_code, int) and exit_code != 0) or bool(msg.get("cancelled"))
            message_count += 1
            if cmd:
                last_preview = f"$ {cmd}"[:120]
            if include_timeline:
                timeline.append(
                    {
                        "id": str(entry.get("id") or f"bash-{idx}"),
                        "role": "tool",
                        "text": "",
                        "thinking": "",
                        "sourceClient": "pi",
                        "timestamp": msg_ts,
                        "toolCall": {
                            "id": str(entry.get("id") or f"bash-{idx}"),
                            "name": "bash",
                            "kind": "bash",
                            "summary": cmd[:90] if cmd else "shell",
                            "arguments": {"command": cmd, "exitCode": exit_code},
                            "output": out[:12000],
                            "isError": is_err,
                            "status": "error" if is_err else "done",
                            "durationMs": None,
                            "diff": None,
                        },
                    }
                )

    fallback_title = first_user_prompt.splitlines()[0][:48] if first_user_prompt else f"{project_name} · 新会话"
    title = latest_name or fallback_title
    added_sum = sum(v[0] for v in file_changes_total.values())
    removed_sum = sum(v[1] for v in file_changes_total.values())

    summary = CodeSessionSummary(
        id=session_id,
        engine="pi",
        cwd=cwd,
        project_name=project_name,
        title=title,
        created_at=created_at,
        updated_at=updated_at,
        message_count=message_count,
        model=model,
        thinking_level=thinking_level,
        git_added=added_sum,
        git_removed=removed_sum,
        session_path=str(path),
        preview=last_preview,
        context_tokens=latest_context_tokens,
    )
    result: dict[str, Any] = {
        "summary": summary,
        "mtimeNs": stat.st_mtime_ns,
        "size": stat.st_size,
    }
    if include_timeline:
        result["timeline"] = timeline
    return result


class PiRpcSession:
    """Manages one live `pi --mode rpc --session <file>` child process."""

    def __init__(
        self,
        *,
        pi_bin: str,
        session_id: str,
        session_file: Path,
        cwd: str,
        emit: Callable[[str, str, dict[str, Any], str], None],
    ) -> None:
        self.pi_bin = pi_bin
        self.session_id = session_id
        self.session_file = session_file
        self.cwd = cwd
        self.emit = emit

        self._lock = threading.Lock()
        self._pending_rpc: dict[str, queue.Queue[dict[str, Any]]] = {}
        self.pending_approvals: dict[str, dict[str, Any]] = {}
        self._tool_states: dict[str, dict[str, Any]] = {}
        self._active_source_client = "ios"
        self._assistant_text = ""
        self._assistant_thinking = ""
        self._current_message_id: str | None = None
        self._turn_started_at: float | None = None
        self._assistant_started_at: float | None = None
        self._tool_starts: dict[str, float] = {}
        self.context_tokens: int | None = None
        self.context_window: int | None = None
        self.running = False
        self.last_activity = time.monotonic()
        self.state_snapshot: dict[str, Any] = {}
        self.stderr_tail: list[str] = []

        self.proc = subprocess.Popen(
            [pi_bin, "--mode", "rpc", "--session", str(session_file)],
            cwd=cwd if os.path.isdir(cwd) else str(HOME),
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            encoding="utf-8",
            errors="replace",
            bufsize=1,
            env=_pi_env(),
        )
        self._reader_thread = threading.Thread(
            target=self._read_stdout, name=f"pi-rpc-out-{session_id[:8]}", daemon=True
        )
        self._stderr_thread = threading.Thread(
            target=self._read_stderr, name=f"pi-rpc-err-{session_id[:8]}", daemon=True
        )
        self._reader_thread.start()
        self._stderr_thread.start()

    def is_alive(self) -> bool:
        return self.proc.poll() is None

    def touch(self) -> None:
        with self._lock:
            self.last_activity = time.monotonic()

    def live_snapshot(self) -> dict[str, Any]:
        with self._lock:
            return {
                "running": self.running,
                "pendingApprovals": list(self.pending_approvals.values()),
                "contextTokens": self.context_tokens,
                "contextWindow": self.context_window,
                "stateSnapshot": dict(self.state_snapshot),
                "lastActivity": self.last_activity,
            }

    def _write_json(self, payload: dict[str, Any]) -> None:
        if not self.is_alive() or self.proc.stdin is None:
            raise RuntimeError("pi 会话进程已退出。")
        line = json.dumps(payload, ensure_ascii=False) + "\n"
        with self._lock:
            self.proc.stdin.write(line)
            self.proc.stdin.flush()
            self.last_activity = time.monotonic()

    def request(self, command_type: str, timeout: float = 12.0, **fields: Any) -> dict[str, Any]:
        req_id = f"rpc-{uuid.uuid4().hex[:10]}"
        wait_q: queue.Queue[dict[str, Any]] = queue.Queue(maxsize=1)
        with self._lock:
            self._pending_rpc[req_id] = wait_q
        payload = {"id": req_id, "type": command_type, **fields}
        try:
            self._write_json(payload)
            resp = wait_q.get(timeout=timeout)
        except queue.Empty as exc:
            raise TimeoutError(f"pi RPC 指令超时：{command_type}") from exc
        finally:
            with self._lock:
                self._pending_rpc.pop(req_id, None)
        if not resp.get("success", False):
            raise RuntimeError(str(resp.get("error") or f"pi 指令失败：{command_type}"))
        with self._lock:
            if command_type == "set_thinking_level" and "level" in fields:
                self.state_snapshot["thinkingLevel"] = fields["level"]
            elif command_type == "set_model" and isinstance(resp.get("data"), dict):
                self.state_snapshot["model"] = resp["data"]
                cw = resp["data"].get("contextWindow")
                if isinstance(cw, int) and cw > 0:
                    self.context_window = cw
        return resp

    def dispatch_prompt(
        self,
        *,
        text: str,
        mode: str,
        source_client: str,
        attachments: list[dict[str, Any]] | None = None,
    ) -> None:
        cmd = "prompt"
        with self._lock:
            is_running = self.running
        if is_running:
            cmd = "follow_up" if mode == "followUp" else "steer"

        images_payload: list[dict[str, str]] = []
        file_notes: list[str] = []
        attachment_meta: list[dict[str, str]] = []
        for item in (attachments or []):
            if not isinstance(item, dict):
                continue
            kind = str(item.get("kind") or "file").strip().lower()
            name = _safe_attachment_filename(str(item.get("name") or "attachment"))
            mime = str(item.get("mimeType") or "application/octet-stream").strip()
            raw_b64 = item.get("dataBase64")
            if not isinstance(raw_b64, str) or not raw_b64.strip():
                continue
            clean_b64 = raw_b64.strip()
            if kind == "image" and mime.startswith("image/"):
                try:
                    raw_bytes = base64.b64decode(clean_b64, validate=True)
                except ValueError:
                    continue
                if len(raw_bytes) > 8 * 1024 * 1024:
                    continue
                images_payload.append({"type": "image", "data": clean_b64, "mimeType": mime})
                attachment_meta.append({"kind": "image", "name": name, "mimeType": mime})
            else:
                try:
                    raw_bytes = base64.b64decode(clean_b64, validate=True)
                except ValueError:
                    continue
                if len(raw_bytes) > 8 * 1024 * 1024:
                    continue
                attach_root = _attachments_root()
                attach_root.mkdir(parents=True, exist_ok=True, mode=0o700)
                try:
                    os.chmod(attach_root, 0o700)
                except OSError:
                    pass
                session_attach_dir = attach_root / _safe_attachment_session_dir(self.session_id)
                session_attach_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
                try:
                    os.chmod(session_attach_dir, 0o700)
                except OSError:
                    pass
                target = session_attach_dir / f"{uuid.uuid4().hex[:6]}_{name}"
                target.write_bytes(raw_bytes)
                try:
                    os.chmod(target, 0o600)
                except OSError:
                    pass
                file_notes.append(f"[已附带文件 {name}: {target}]")
                attachment_meta.append({"kind": "file", "name": name, "mimeType": mime})

        prompt_parts = [*file_notes]
        if text.strip():
            prompt_parts.append(text.strip())
        elif images_payload:
            prompt_parts.append("请查看我上传的图片附件。")
        final_prompt = "\n".join(prompt_parts)
        display_text = text.strip() if text.strip() else " ".join(f"[{m['name']}]" for m in attachment_meta)

        req_id = f"rpc-{uuid.uuid4().hex[:10]}"
        wait_q: queue.Queue[dict[str, Any]] = queue.Queue(maxsize=1)
        with self._lock:
            self._active_source_client = source_client
            self._pending_rpc[req_id] = wait_q
        rpc_msg: dict[str, Any] = {"id": req_id, "type": cmd, "message": final_prompt}
        if images_payload:
            rpc_msg["images"] = images_payload
        self._write_json(rpc_msg)

        # Emit optimistic user event immediately so all attached clients stay synchronized.
        user_payload: dict[str, Any] = {
            "id": f"live-user-{req_id}",
            "role": "user",
            "text": display_text,
            "mode": cmd,
            "timestamp": _iso_now(),
        }
        if attachment_meta:
            user_payload["attachments"] = attachment_meta
        self.emit(
            self.session_id,
            "user_message",
            user_payload,
            source_client,
        )

        # Wait briefly only to surface immediate validation failures; do not block whole LLM turn.
        try:
            resp = wait_q.get(timeout=0.35)
        except queue.Empty:
            return
        finally:
            with self._lock:
                self._pending_rpc.pop(req_id, None)
        if not resp.get("success", False):
            raise RuntimeError(str(resp.get("error") or "pi 拒绝了消息发送"))

    def respond_approval(self, request_id: str, decision: dict[str, Any], source_client: str) -> dict[str, Any]:
        with self._lock:
            req = self.pending_approvals.pop(request_id, None)
            awaiting_more = bool(self.pending_approvals)
        if req is None:
            raise KeyError("审批请求不存在或已被其他终端处理。")
        payload: dict[str, Any] = {"type": "extension_ui_response", "id": request_id}
        if decision.get("cancelled"):
            payload["cancelled"] = True
        elif "confirmed" in decision:
            payload["confirmed"] = bool(decision["confirmed"])
        elif "value" in decision:
            payload["value"] = str(decision["value"])
        else:
            payload["cancelled"] = True
        self._write_json(payload)
        self.emit(
            self.session_id,
            "approval_resolved",
            {
                "requestId": request_id,
                "decision": decision,
                "resolvedBy": source_client,
                "awaitingApproval": awaiting_more,
            },
            source_client,
        )
        return req

    def stop(self) -> None:
        if self.proc.poll() is None:
            try:
                if self.proc.stdin:
                    self.proc.stdin.close()
            except OSError:
                pass
            self.proc.terminate()
            try:
                self.proc.wait(timeout=3.0)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                try:
                    self.proc.wait(timeout=1.0)
                except subprocess.TimeoutExpired:
                    pass
        for pipe in (self.proc.stdin, self.proc.stdout, self.proc.stderr):
            if pipe is not None:
                try:
                    pipe.close()
                except OSError:
                    pass

    def _read_stderr(self) -> None:
        if self.proc.stderr is None:
            return
        for raw in self.proc.stderr:
            line = strip_ansi(raw).strip()
            if line:
                with self._lock:
                    self.stderr_tail.append(line)
                    if len(self.stderr_tail) > 50:
                        self.stderr_tail = self.stderr_tail[-50:]

    def _read_stdout(self) -> None:
        if self.proc.stdout is None:
            return
        try:
            for raw in self.proc.stdout:
                line = raw.strip()
                if not line:
                    continue
                try:
                    event = json.loads(line)
                except json.JSONDecodeError:
                    continue
                if isinstance(event, dict):
                    self._handle_rpc_object(event)
        finally:
            with self._lock:
                self.running = False
                expired = list(self.pending_approvals.keys())
                self.pending_approvals.clear()
                waiters = list(self._pending_rpc.values())
                self._pending_rpc.clear()
            for q in waiters:
                q.put_nowait({"type": "response", "success": False, "error": "pi 进程已退出"})
            for req_id in expired:
                self.emit(
                    self.session_id,
                    "approval_resolved",
                    {"requestId": req_id, "decision": {"cancelled": True}, "awaitingApproval": False},
                    "pi",
                )
            self.emit(
                self.session_id,
                "status_changed",
                {"running": False, "awaitingApproval": False, "exitCode": self.proc.poll()},
                "pi",
            )

    def _handle_rpc_object(self, event: dict[str, Any]) -> None:
        self.touch()
        etype = event.get("type")
        if etype == "response":
            req_id = event.get("id")
            if isinstance(req_id, str):
                with self._lock:
                    waiter = self._pending_rpc.pop(req_id, None)
                if waiter is not None:
                    waiter.put_nowait(event)
            if event.get("command") == "get_state" and event.get("success") and isinstance(event.get("data"), dict):
                with self._lock:
                    self.state_snapshot = event["data"]
                    model_obj = event["data"].get("model")
                    if isinstance(model_obj, dict):
                        cw = model_obj.get("contextWindow")
                        if isinstance(cw, int) and cw > 0:
                            self.context_window = cw
            return

        if etype == "agent_start":
            with self._lock:
                self.running = True
                self._turn_started_at = time.monotonic()
                awaiting = bool(self.pending_approvals)
                src_client = self._active_source_client
            self.emit(
                self.session_id,
                "status_changed",
                {"running": True, "awaitingApproval": awaiting},
                src_client,
            )
            return

        if etype == "agent_end":
            turn_dur_ms: int | None = None
            with self._lock:
                self.running = False
                if self._turn_started_at is not None:
                    turn_dur_ms = max(0, int(round((time.monotonic() - self._turn_started_at) * 1000)))
                    self._turn_started_at = None
                awaiting = bool(self.pending_approvals)
            self.emit(
                self.session_id,
                "status_changed",
                {
                    "running": False,
                    "awaitingApproval": awaiting,
                    "turnDurationMs": turn_dur_ms,
                },
                "pi",
            )
            return

        if etype == "message_start":
            msg = event.get("message") if isinstance(event.get("message"), dict) else {}
            if msg.get("role") == "assistant":
                self._assistant_text = ""
                self._assistant_thinking = ""
                self._current_message_id = f"live-asst-{uuid.uuid4().hex[:8]}"
                self._assistant_started_at = time.monotonic()
                if self._turn_started_at is None:
                    self._turn_started_at = self._assistant_started_at
                self.emit(
                    self.session_id,
                    "assistant_start",
                    {"messageId": self._current_message_id, "timestamp": _iso_now()},
                    "pi",
                )
            return

        if etype == "message_update":
            sub = event.get("assistantMessageEvent")
            if not isinstance(sub, dict):
                return
            stype = sub.get("type")
            msg_id = self._current_message_id or "live-asst"
            if stype == "text_delta":
                delta = str(sub.get("delta") or "")
                if delta:
                    self._assistant_text += delta
                    self.emit(
                        self.session_id,
                        "text_delta",
                        {"messageId": msg_id, "delta": delta},
                        "pi",
                    )
            elif stype == "thinking_delta":
                delta = str(sub.get("delta") or "")
                if delta:
                    self._assistant_thinking += delta
                    self.emit(
                        self.session_id,
                        "thinking_delta",
                        {"messageId": msg_id, "delta": delta},
                        "pi",
                    )
            elif stype in ("toolcall_start", "toolcall_end"):
                tc_id = str(sub.get("id") or sub.get("toolCallId") or "")
                tc_name = str(sub.get("toolName") or "")
                if tc_id and tc_name:
                    with self._lock:
                        self._tool_starts.setdefault(tc_id, time.monotonic())
                    args = sub.get("arguments") if isinstance(sub.get("arguments"), dict) else {}
                    self._emit_tool_update(tc_id, tc_name, args=args, status="running")
            return

        if etype == "message_end":
            msg = event.get("message") if isinstance(event.get("message"), dict) else {}
            if msg.get("role") == "assistant":
                err_msg = msg.get("errorMessage")
                text, thinking = _extract_text_blocks(msg.get("content"))
                if not text:
                    text = self._assistant_text
                if not thinking:
                    thinking = self._assistant_thinking
                if isinstance(err_msg, str) and err_msg.strip() and not text.strip():
                    text = f"错误：{err_msg.strip()}"
                dur_ms = msg.get("durationMs")
                if not isinstance(dur_ms, (int, float)):
                    started = self._assistant_started_at or self._turn_started_at
                    dur_ms = max(0, int(round((time.monotonic() - started) * 1000))) if started is not None else None
                else:
                    dur_ms = int(dur_ms)
                ctx_tokens = _extract_usage_context_tokens(msg.get("usage"))
                with self._lock:
                    if ctx_tokens is not None:
                        self.context_tokens = ctx_tokens
                    cur_ctx_tokens = self.context_tokens
                    cur_ctx_window = self.context_window
                self.emit(
                    self.session_id,
                    "assistant_done",
                    {
                        "messageId": self._current_message_id or "live-asst",
                        "text": text,
                        "thinking": thinking,
                        "stopReason": msg.get("stopReason"),
                        "durationMs": dur_ms,
                        "contextTokens": cur_ctx_tokens,
                        "contextWindow": cur_ctx_window,
                    },
                    "pi",
                )
            return

        if etype == "tool_execution_start":
            if isinstance(event.get("parentToolCallId"), str) and event.get("parentToolCallId"):
                return
            tc_id = str(event.get("toolCallId") or uuid.uuid4().hex[:8])
            tc_name = str(event.get("toolName") or "tool")
            with self._lock:
                self._tool_starts.setdefault(tc_id, time.monotonic())
            args = event.get("args") if isinstance(event.get("args"), dict) else {}
            self._emit_tool_update(tc_id, tc_name, args=args, status="running")
            return

        if etype == "tool_execution_update":
            if isinstance(event.get("parentToolCallId"), str) and event.get("parentToolCallId"):
                return
            tc_id = str(event.get("toolCallId") or "")
            tc_name = str(event.get("toolName") or "")
            partial = event.get("partialResult")
            out = ""
            details = None
            if isinstance(partial, dict):
                details = partial.get("details")
                out = _extract_tool_output_text(partial.get("content"), details)
            if tc_id:
                self._emit_tool_update(tc_id, tc_name, output=out, details=details, status="running")
            return

        if etype == "tool_execution_end":
            if isinstance(event.get("parentToolCallId"), str) and event.get("parentToolCallId"):
                return
            tc_id = str(event.get("toolCallId") or "")
            tc_name = str(event.get("toolName") or "")
            res = event.get("result")
            is_err = bool(event.get("isError"))
            out = ""
            details = None
            if isinstance(res, dict):
                details = res.get("details")
                out = _extract_tool_output_text(res.get("content"), details)
            if tc_id:
                self._emit_tool_update(
                    tc_id,
                    tc_name,
                    output=out,
                    details=details,
                    is_error=is_err,
                    status="error" if is_err else "done",
                )
            return

        if etype == "extension_ui_request":
            method = str(event.get("method") or "")
            req_id = str(event.get("id") or "")
            if method in BLOCKING_UI_METHODS and req_id:
                req = {
                    "id": req_id,
                    "sessionId": self.session_id,
                    "method": method,
                    "title": str(event.get("title") or "需要确认"),
                    "message": str(event.get("message") or ""),
                    "options": [str(x) for x in event.get("options", [])]
                    if isinstance(event.get("options"), list)
                    else [],
                    "placeholder": str(event.get("placeholder") or ""),
                    "prefill": str(event.get("prefill") or ""),
                    "createdAt": _iso_now(),
                }
                with self._lock:
                    self.pending_approvals[req_id] = req
                self.emit(
                    self.session_id,
                    "approval_request",
                    {"request": req, "awaitingApproval": True},
                    "pi",
                )
            elif method == "notify":
                self.emit(
                    self.session_id,
                    "notice",
                    {
                        "message": str(event.get("message") or ""),
                        "level": str(event.get("notifyType") or "info"),
                    },
                    "pi",
                )
            return

        if etype == "session_info_changed":
            self.emit(
                self.session_id,
                "config_changed",
                {"title": event.get("name")},
                self._active_source_client,
            )
            return

        if etype in ("auto_compaction_start", "auto_compaction_end"):
            self.emit(
                self.session_id,
                "notice",
                {
                    "message": "正在自动压缩上下文…" if etype == "auto_compaction_start" else "上下文压缩已完成",
                    "level": "info",
                },
                "pi",
            )

    def _emit_tool_update(
        self,
        tc_id: str,
        tc_name: str,
        *,
        args: dict[str, Any] | None = None,
        output: str | None = None,
        details: Any = None,
        is_error: bool | None = None,
        status: str = "running",
    ) -> None:
        with self._lock:
            cur = self._tool_states.get(
                tc_id,
                {
                    "id": tc_id,
                    "name": tc_name or "tool",
                    "kind": classify_tool(tc_name),
                    "summary": tc_name or "tool",
                    "arguments": {},
                    "output": "",
                    "isError": False,
                    "status": "running",
                    "durationMs": None,
                    "diff": None,
                },
            )
            if tc_name:
                cur["name"] = tc_name
                cur["kind"] = classify_tool(tc_name)
            if args:
                cur["arguments"] = args
                cur["summary"] = summarize_tool_arguments(cur["name"], args)
            if output is not None:
                cur["output"] = output
            if is_error is not None:
                cur["isError"] = is_error
            cur["status"] = status
            if status in ("done", "error") and cur.get("durationMs") is None:
                started = self._tool_starts.pop(tc_id, None)
                if started is not None:
                    cur["durationMs"] = max(0, int(round((time.monotonic() - started) * 1000)))
            if cur.get("diff") is None or details is not None:
                diff_obj = extract_tool_diff(cur["name"], cur.get("arguments"), details)
                if diff_obj is not None:
                    cur["diff"] = diff_obj
            snapshot = dict(cur)
            self._tool_states[tc_id] = cur

        self.emit(
            self.session_id,
            "tool_update",
            {"id": f"tool-{tc_id}", "toolCall": snapshot, "timestamp": _iso_now()},
            "pi",
        )


class PiAdapter(CodeAdapter):
    """TokenBoard Code adapter backed by Pi native JSONL files and `pi --mode rpc`."""

    engine_id = "pi"
    engine_label = "Pi"

    def __init__(
        self,
        *,
        sessions_dir: Path | None = None,
        pi_bin: str | None = None,
    ) -> None:
        self._sessions_dir = sessions_dir or Path(
            os.environ.get("TOKENBOARD_PI_SESSIONS_DIR", str(HOME / ".pi/agent/sessions"))
        )
        self._explicit_bin = pi_bin
        self._lock = threading.Lock()
        self._files_by_id: dict[str, tuple[Path, CodeSessionSummary]] = {}
        self._summary_cache: dict[str, tuple[int, int, CodeSessionSummary]] = {}
        self._detail_cache: OrderedDict[Path, dict[str, Any]] = OrderedDict()
        self._hot_sessions: dict[str, PiRpcSession] = {}
        self._detect_cache: tuple[float, EngineStatus] | None = None
        self._models_cache: tuple[float, list[dict[str, Any]]] | None = None

    def resolve_binary(self) -> str | None:
        if self._explicit_bin and os.path.isfile(self._explicit_bin) and os.access(self._explicit_bin, os.X_OK):
            return self._explicit_bin
        env_bin = os.environ.get("TOKENBOARD_PI_BIN", "").strip()
        if env_bin and os.path.isfile(env_bin) and os.access(env_bin, os.X_OK):
            return env_bin
        for candidate in (
            shutil.which("pi", path=_pi_env().get("PATH")),
            str(HOME / ".local/bin/pi"),
            str(HOME / ".pi/agent/bin/pi"),
            "/opt/homebrew/bin/pi",
        ):
            if candidate and os.path.isfile(candidate) and os.access(candidate, os.X_OK):
                return candidate
        return None

    def detect(self) -> EngineStatus:
        binary = self.resolve_binary()
        with self._lock:
            if (self._detect_cache and binary == self._detect_cache[1].binary_path
                    and time.monotonic() - self._detect_cache[0] < 30.0):
                return self._detect_cache[1]
        if not binary:
            status = EngineStatus(
                engine="pi",
                label="Pi CLI",
                installed=False,
                ready=False,
                note="未找到 pi 可执行文件",
            )
        else:
            version: str | None = None
            try:
                res = subprocess.run(
                    [binary, "--version"],
                    capture_output=True,
                    text=True,
                    timeout=4,
                    env=_pi_env(),
                )
                if res.returncode == 0 and res.stdout.strip():
                    version = res.stdout.strip().splitlines()[0][:32]
            except (OSError, subprocess.SubprocessError):
                pass
            status = EngineStatus(
                engine="pi",
                label="Pi CLI",
                installed=True,
                ready=True,
                version=version,
                binary_path=binary,
                note="原生 RPC + 会话同步已就绪",
            )
        with self._lock:
            self._detect_cache = (time.monotonic(), status)
        return status

    def _scan_files(self) -> dict[str, tuple[Path, CodeSessionSummary]]:
        results: dict[str, tuple[Path, CodeSessionSummary]] = {}
        if not self._sessions_dir.exists():
            return results
        for path in self._sessions_dir.rglob("*.jsonl"):
            key = str(path)
            try:
                st = path.stat()
            except OSError:
                continue
            with self._lock:
                cached = self._summary_cache.get(key)
            if cached and cached[0] == st.st_mtime_ns and cached[1] == st.st_size:
                summary = cached[2]
            else:
                parsed = parse_pi_session_file(path, include_timeline=False)
                if not parsed:
                    continue
                summary = parsed["summary"]
                with self._lock:
                    self._summary_cache[key] = (parsed["mtimeNs"], parsed["size"], summary)
            results[summary.id] = (path, summary)
        with self._lock:
            self._files_by_id.update(results)
        return results

    def _session_file(self, session_id: str) -> tuple[Path, CodeSessionSummary] | None:
        with self._lock:
            known = self._files_by_id.get(session_id)
        if known and known[0].is_file():
            return known
        return self._scan_files().get(session_id)

    def get_session_file_path(self, session_id: str) -> str | None:
        item = self._session_file(session_id)
        return str(item[0]) if item else None

    def trash_session(self, session_id: str) -> None:
        entry = self._session_file(session_id)
        if entry is None:
            raise KeyError("未找到对应的 Pi 会话文件。")
        path, _ = entry
        if not path.resolve().is_relative_to(self._sessions_dir.resolve()):
            raise ValueError("会话文件不在 Pi 会话目录下。")
        with self._lock:
            runner = self._hot_sessions.get(session_id)
            if runner and runner.is_alive():
                raise ValueError("会话仍连接到 Pi，请稍后再删除。")
            try:
                with path.open(encoding="utf-8") as source:
                    header = json.loads(source.readline(65_536))
            except (OSError, ValueError) as exc:
                raise RuntimeError("会话文件已变化，请刷新后重试。") from exc
            if not isinstance(header, dict) or header.get("type") != "session" or header.get("id") != session_id:
                raise ValueError("会话文件已变化，请刷新后重试。")
            try:
                trash_bin = shutil.which("trash") or "/usr/bin/trash"
                subprocess.run(
                    [trash_bin, str(path.absolute())],
                    check=True, capture_output=True, timeout=8,
                )
            except (OSError, subprocess.SubprocessError) as exc:
                raise RuntimeError("无法将会话移入 Mac 废纸篓。") from exc
            self._files_by_id.pop(session_id, None)
            self._summary_cache.pop(str(path), None)

    def is_session_hot(self, session_id: str) -> bool:
        with self._lock:
            runner = self._hot_sessions.get(session_id)
            return bool(runner and runner.is_alive())

    def get_live_session_state(self, session_id: str) -> dict[str, Any] | None:
        with self._lock:
            runner = self._hot_sessions.get(session_id)
        if runner is None or not runner.is_alive():
            return None
        snap = runner.live_snapshot()
        return {
            "running": snap["running"],
            "pendingApprovals": snap["pendingApprovals"],
        }

    @staticmethod
    def _normalize_model_entry(raw: dict[str, Any]) -> dict[str, Any] | None:
        mid = str(raw.get("id") or "").strip()
        if not mid:
            return None
        prov = str(raw.get("provider") or "").strip()
        name = str(raw.get("name") or mid).strip() or mid
        inputs = raw.get("input")
        supports_images = bool(raw.get("supportsImages")) or (
            isinstance(inputs, list) and any(str(x).lower() == "image" for x in inputs)
        )
        tmap = raw.get("thinkingLevelMap") if isinstance(raw.get("thinkingLevelMap"), dict) else None
        ctx_win = raw.get("contextWindow") if isinstance(raw.get("contextWindow"), int) else _parse_token_count_text(raw.get("contextWindow"))
        max_tok = raw.get("maxTokens") if isinstance(raw.get("maxTokens"), int) else _parse_token_count_text(raw.get("maxTokens"))
        return {
            "provider": prov,
            "id": mid,
            "name": name,
            "reasoning": bool(raw.get("reasoning")),
            "contextWindow": ctx_win,
            "maxTokens": max_tok,
            "supportsImages": supports_images,
            "thinkingLevelMap": tmap,
        }

    def list_models(self, *, force: bool = False) -> list[dict[str, Any]]:
        now = time.monotonic()
        with self._lock:
            if not force and self._models_cache and (now - self._models_cache[0]) < 60.0:
                return list(self._models_cache[1])
            hot = [r for r in self._hot_sessions.values() if r.is_alive()]

        models: list[dict[str, Any]] = []
        for runner in hot[:1]:
            try:
                resp = runner.request("get_available_models", timeout=5.0)
                raw_list = resp.get("data", {}).get("models", []) or []
                for item in raw_list:
                    if isinstance(item, dict):
                        norm = self._normalize_model_entry(item)
                        if norm:
                            models.append(norm)
                if models:
                    break
            except Exception:
                pass

        if not models:
            binary = self.resolve_binary()
            if binary:
                try:
                    proc = subprocess.run(
                        [binary, "--list-models"],
                        capture_output=True,
                        text=True,
                        timeout=8,
                        env=_pi_env(),
                        cwd=str(HOME),
                    )
                    if proc.returncode == 0:
                        for raw_line in proc.stdout.splitlines():
                            line = raw_line.strip()
                            if not line or line.lower().startswith("provider"):
                                continue
                            cols = line.split()
                            if len(cols) >= 2:
                                prov, mid = cols[0], cols[1]
                                ctx_win = _parse_token_count_text(cols[2]) if len(cols) >= 3 else None
                                max_tok = _parse_token_count_text(cols[3]) if len(cols) >= 4 else None
                                reasoning = (cols[4].lower() == "yes") if len(cols) >= 5 else False
                                images = (cols[5].lower() == "yes") if len(cols) >= 6 else False
                                models.append({
                                    "provider": prov,
                                    "id": mid,
                                    "name": mid,
                                    "reasoning": reasoning,
                                    "contextWindow": ctx_win,
                                    "maxTokens": max_tok,
                                    "supportsImages": images,
                                    "thinkingLevelMap": None,
                                })
                except (OSError, subprocess.SubprocessError):
                    pass

        if models:
            with self._lock:
                self._models_cache = (time.monotonic(), models)
        return models

    def _lookup_model_entry(self, model_id: str | None) -> dict[str, Any] | None:
        if not model_id:
            return None
        with self._lock:
            cached = list(self._models_cache[1]) if self._models_cache else []
        if not cached:
            return None
        target = model_id.strip()
        bare = target.split("/", 1)[-1]
        for item in cached:
            full = f"{item.get('provider', '')}/{item.get('id', '')}".strip("/")
            if target == full or target == item.get("id") or bare == item.get("id"):
                return item
        return None

    def _resolve_model_pair(self, model: str) -> tuple[str, str] | None:
        clean = model.strip()
        if not clean:
            return None
        if "/" in clean:
            prov, mid = clean.split("/", 1)
            return prov.strip(), mid.strip()
        for item in self.list_models():
            if item.get("id") == clean and item.get("provider"):
                return str(item["provider"]), clean
        return None

    def _normalize_thinking_level(self, model_id: str | None, level: str | None) -> str | None:
        if not level:
            return None
        low = level.strip().lower()
        if low not in VALID_THINKING_LEVELS:
            return low
        entry = self._lookup_model_entry(model_id)
        tmap = entry.get("thinkingLevelMap") if isinstance(entry, dict) else None
        if isinstance(tmap, dict):
            if low in tmap and tmap[low] is None:
                if low == "max" and tmap.get("xhigh") is not None:
                    return "xhigh"
                if low == "xhigh" and tmap.get("max") is not None:
                    return "max"
                if low == "medium" and tmap.get("low") is not None:
                    return "low"
                if low == "minimal" and tmap.get("low") is not None:
                    return "low"
        return low

    def list_sessions(
        self,
        *,
        cwd_filter: str | None = None,
        query: str | None = None,
    ) -> list[CodeSessionSummary]:
        scanned = self._scan_files()
        q = (query or "").strip().lower()
        items: list[CodeSessionSummary] = []
        with self._lock:
            hot_copy = dict(self._hot_sessions)
        for sid, (_, summary) in scanned.items():
            if cwd_filter and summary.cwd != cwd_filter:
                continue
            if q:
                haystack = f"{summary.title}\n{summary.project_name}\n{summary.cwd}\n{summary.preview}".lower()
                if q not in haystack:
                    continue
            copy = CodeSessionSummary(**summary.__dict__)
            runner = hot_copy.get(sid)
            if runner and runner.is_alive():
                live = runner.live_snapshot()
                copy.running = live["running"]
                copy.awaiting_approval = bool(live["pendingApprovals"])
                if live["contextTokens"] is not None:
                    copy.context_tokens = live["contextTokens"]
                if live["contextWindow"] is not None:
                    copy.context_window = live["contextWindow"]
            if copy.context_window is None and copy.model:
                entry = self._lookup_model_entry(copy.model)
                if entry and isinstance(entry.get("contextWindow"), int):
                    copy.context_window = entry["contextWindow"]
            items.append(copy)
        items.sort(key=lambda item: item.updated_at, reverse=True)
        return items

    def get_session_detail(self, session_id: str) -> dict[str, Any] | None:
        entry = self._session_file(session_id)
        if entry is None:
            return None
        path, _ = entry
        try:
            stat = path.stat()
        except OSError:
            return None
        with self._lock:
            parsed = self._detail_cache.get(path)
            if parsed and (parsed["mtimeNs"], parsed["size"]) == (stat.st_mtime_ns, stat.st_size):
                self._detail_cache.move_to_end(path)
            else:
                parsed = None
        if parsed is None:
            parsed = parse_pi_session_file(path, include_timeline=True)
            if parsed and parsed["size"] <= 8 * 1024 * 1024:
                with self._lock:
                    self._detail_cache[path] = parsed
                    self._detail_cache.move_to_end(path)
                    while len(self._detail_cache) > 4:
                        self._detail_cache.popitem(last=False)
        if not parsed:
            return None
        summary = CodeSessionSummary(**vars(parsed["summary"]))
        timeline: list[dict[str, Any]] = parsed["timeline"]

        commands: list[dict[str, Any]] = []
        models: list[dict[str, Any]] = []
        pending_approvals: list[dict[str, Any]] = []
        with self._lock:
            runner = self._hot_sessions.get(session_id)
        if runner and runner.is_alive():
            live = runner.live_snapshot()
            summary.running = live["running"]
            pending_approvals = live["pendingApprovals"]
            summary.awaiting_approval = bool(pending_approvals)
            if live["contextTokens"] is not None:
                summary.context_tokens = live["contextTokens"]
            if live["contextWindow"] is not None:
                summary.context_window = live["contextWindow"]
            snap = live["stateSnapshot"]
            if isinstance(snap.get("thinkingLevel"), str):
                summary.thinking_level = snap["thinkingLevel"]
            if isinstance(snap.get("model"), dict):
                prov = str(snap["model"].get("provider") or "").strip()
                mid = str(snap["model"].get("id") or "").strip()
                if mid:
                    summary.model = f"{prov}/{mid}" if prov else mid
                cw = snap["model"].get("contextWindow")
                if isinstance(cw, int) and cw > 0:
                    summary.context_window = cw
        commands = _merge_commands(commands)
        if summary.context_window is None and summary.model:
            matched = self._lookup_model_entry(summary.model)
            if matched and isinstance(matched.get("contextWindow"), int):
                summary.context_window = matched["contextWindow"]

        return {
            "session": summary.to_dict(),
            "timeline": timeline,
            "pendingApprovals": pending_approvals,
            "commands": commands,
            "models": models,
        }

    def _ensure_runner(
        self,
        session_id: str,
        emit: Callable[[str, str, dict[str, Any], str], None],
    ) -> PiRpcSession:
        with self._lock:
            existing = self._hot_sessions.get(session_id)
            if existing and existing.is_alive():
                return existing
        binary = self.resolve_binary()
        if not binary:
            raise RuntimeError("本机未找到 pi CLI，请确认已安装。")
        found = self._session_file(session_id)
        if found is None:
            raise KeyError("未找到对应的 Pi 会话文件。")
        file_path, summary = found
        with self._lock:
            existing = self._hot_sessions.get(session_id)
            if existing and existing.is_alive():
                return existing
            if not file_path.is_file():
                raise KeyError("未找到对应的 Pi 会话文件。")
            runner = PiRpcSession(
                pi_bin=binary, session_id=session_id, session_file=file_path, cwd=summary.cwd, emit=emit,
            )
            self._hot_sessions[session_id] = runner
            return runner

    def create_session(
        self,
        *,
        cwd: str,
        model: str | None = None,
        thinking_level: str | None = None,
        title: str | None = None,
        prompt: str | None = None,
        source_client: str = "ios",
        emit: Callable[[str, str, dict[str, Any], str], None] | None = None,
    ) -> dict[str, Any]:
        target_cwd = cwd.strip() or str(HOME)
        if not os.path.isdir(target_cwd):
            raise ValueError(f"工作目录不存在：{target_cwd}")
        sid = str(uuid.uuid4())
        now_dt = dt.datetime.now(dt.timezone.utc)
        created_iso = now_dt.isoformat().replace("+00:00", "Z")
        file_stamp = now_dt.strftime("%Y-%m-%dT%H-%M-%S-%f")[:-3] + "Z"
        folder = self._sessions_dir / _encode_pi_cwd(target_cwd)
        folder.mkdir(parents=True, exist_ok=True)
        session_file = folder / f"{file_stamp}_{sid}.jsonl"
        header = {"type": "session", "version": 3, "id": sid, "timestamp": created_iso, "cwd": target_cwd}
        session_file.write_text(json.dumps(header, ensure_ascii=False) + "\n", encoding="utf-8")

        initial = parse_pi_session_file(session_file, include_timeline=False)
        if initial:
            with self._lock:
                self._files_by_id[sid] = (session_file, initial["summary"])

        noop_emit: Callable[[str, str, dict[str, Any], str], None] = emit or (lambda *_: None)
        binary = self.resolve_binary()
        if binary:
            runner = PiRpcSession(
                pi_bin=binary,
                session_id=sid,
                session_file=session_file,
                cwd=target_cwd,
                emit=noop_emit,
            )
            with self._lock:
                self._hot_sessions[sid] = runner
            try:
                if model:
                    pair = self._resolve_model_pair(model)
                    if pair:
                        runner.request("set_model", provider=pair[0], modelId=pair[1])
                if thinking_level:
                    norm_thinking = self._normalize_thinking_level(model, thinking_level)
                    if norm_thinking:
                        runner.request("set_thinking_level", level=norm_thinking)
                if title and title.strip():
                    runner.request("set_session_name", name=title.strip())
                if prompt and prompt.strip():
                    runner.dispatch_prompt(text=prompt.strip(), mode="prompt", source_client=source_client)
            except BaseException:
                with self._lock:
                    self._hot_sessions.pop(sid, None)
                    self._files_by_id.pop(sid, None)
                runner.stop()
                try:
                    session_file.unlink(missing_ok=True)
                except OSError:
                    pass
                raise

        detail = self.get_session_detail(sid)
        if detail is None:
            raise RuntimeError("新建 Pi 会话后未能读取到会话文件。")
        return detail

    def send_message(
        self,
        session_id: str,
        *,
        text: str,
        mode: str = "prompt",
        source_client: str = "ios",
        emit: Callable[[str, str, dict[str, Any], str], None] | None = None,
        attachments: list[dict[str, Any]] | None = None,
    ) -> dict[str, Any]:
        cb = emit or (lambda *_: None)
        runner = self._ensure_runner(session_id, cb)
        stripped = text.strip()
        if (stripped == "/compact" or stripped.startswith("/compact ")) and not attachments:
            custom_instructions = stripped[len("/compact"):].strip()
            cb(
                session_id,
                "user_message",
                {
                    "id": f"live-user-{uuid.uuid4().hex[:10]}",
                    "role": "user",
                    "text": stripped,
                    "mode": "prompt",
                    "timestamp": _iso_now(),
                },
                source_client,
            )
            cb(session_id, "notice", {"message": "正在压缩上下文…", "level": "info"}, "pi")

            def _run_compact() -> None:
                try:
                    kwargs = {"customInstructions": custom_instructions} if custom_instructions else {}
                    runner.request("compact", timeout=60.0, **kwargs)
                    cb(session_id, "notice", {"message": "上下文压缩完成", "level": "info"}, "pi")
                    detail = self.get_session_detail(session_id)
                    if detail:
                        cb(
                            session_id,
                            "timeline_sync",
                            {"session": detail["session"], "timeline": detail["timeline"]},
                            "pi",
                        )
                except Exception as exc:  # noqa: BLE001
                    cb(session_id, "notice", {"message": f"压缩上下文失败：{exc}", "level": "error"}, "pi")

            threading.Thread(target=_run_compact, name=f"pi-compact-{session_id[:8]}", daemon=True).start()
            return {"accepted": True, "running": True, "command": "compact"}

        runner.dispatch_prompt(text=text, mode=mode, source_client=source_client, attachments=attachments)
        return {"accepted": True, "running": True}

    def abort(
        self,
        session_id: str,
        *,
        source_client: str = "ios",
        emit: Callable[[str, str, dict[str, Any], str], None] | None = None,
    ) -> bool:
        with self._lock:
            runner = self._hot_sessions.get(session_id)
        if runner is None or not runner.is_alive():
            return False
        runner.request("abort", timeout=5.0)
        if emit:
            emit(session_id, "notice", {"message": "已请求中断当前回合", "level": "info"}, source_client)
        return True

    def respond_approval(
        self,
        session_id: str,
        request_id: str,
        *,
        decision: dict[str, Any],
        source_client: str = "ios",
        emit: Callable[[str, str, dict[str, Any], str], None] | None = None,
    ) -> dict[str, Any]:
        with self._lock:
            runner = self._hot_sessions.get(session_id)
        if runner is None or not runner.is_alive():
            raise KeyError("会话进程未运行。")
        return runner.respond_approval(request_id, decision, source_client)

    def update_config(
        self,
        session_id: str,
        *,
        model: str | None = None,
        thinking_level: str | None = None,
        title: str | None = None,
        source_client: str = "ios",
        emit: Callable[[str, str, dict[str, Any], str], None] | None = None,
    ) -> dict[str, Any]:
        cb = emit or (lambda *_: None)
        runner = self._ensure_runner(session_id, cb)
        updated: dict[str, Any] = {}
        if model:
            pair = self._resolve_model_pair(model)
            if pair:
                resp = runner.request("set_model", provider=pair[0], modelId=pair[1])
                updated["model"] = f"{pair[0]}/{pair[1]}"
                updated["modelData"] = resp.get("data")
                if isinstance(resp.get("data"), dict) and isinstance(resp["data"].get("contextWindow"), int):
                    updated["contextWindow"] = resp["data"]["contextWindow"]
        if thinking_level:
            active_model = updated.get("model") or (
                f"{runner.state_snapshot.get('model', {}).get('provider', '')}/{runner.state_snapshot.get('model', {}).get('id', '')}".strip("/")
                if isinstance(runner.state_snapshot.get("model"), dict)
                else None
            )
            norm_thinking = self._normalize_thinking_level(active_model, thinking_level) or thinking_level.strip().lower()
            runner.request("set_thinking_level", level=norm_thinking)
            updated["thinkingLevel"] = norm_thinking
        if title and title.strip():
            clean_title = " ".join(title.split())[:80]
            runner.request("set_session_name", name=clean_title)
            updated["title"] = clean_title
        cb(session_id, "config_changed", updated, source_client)
        return updated

    def fetch_commands_and_models(
        self,
        session_id: str,
        *,
        emit: Callable[[str, str, dict[str, Any], str], None] | None = None,
    ) -> dict[str, Any]:
        runner = self._ensure_runner(session_id, emit or (lambda *_: None))
        commands: list[dict[str, Any]] = []
        models: list[dict[str, Any]] = []
        state: dict[str, Any] = {}
        try:
            cmd_resp = runner.request("get_commands", timeout=10.0)
            commands = list(cmd_resp.get("data", {}).get("commands", []) or [])
        except Exception:
            pass
        try:
            mod_resp = runner.request("get_available_models", timeout=10.0)
            raw_mods = mod_resp.get("data", {}).get("models", []) or []
            models = [m for m in (self._normalize_model_entry(x) for x in raw_mods if isinstance(x, dict)) if m]
            if models:
                with self._lock:
                    self._models_cache = (time.monotonic(), models)
        except Exception:
            pass
        try:
            state_resp = runner.request("get_state", timeout=6.0)
            state = state_resp.get("data", {}) or {}
        except Exception:
            pass
        if not models:
            models = self.list_models()
        return {
            "commands": _merge_commands(commands),
            "models": models,
            "state": state,
        }

    def shutdown_idle(self, active_subscriber_counts: dict[str, int]) -> None:
        now = time.monotonic()
        to_stop: list[tuple[str, PiRpcSession]] = []
        with self._lock:
            for sid, runner in list(self._hot_sessions.items()):
                if not runner.is_alive():
                    to_stop.append((sid, runner))
                    self._hot_sessions.pop(sid, None)
                    continue
                snap = runner.live_snapshot()
                if snap["running"] or snap["pendingApprovals"]:
                    continue
                if active_subscriber_counts.get(sid, 0) > 0:
                    continue
                if now - snap["lastActivity"] > IDLE_TIMEOUT_SECONDS:
                    to_stop.append((sid, runner))
                    self._hot_sessions.pop(sid, None)
        for _, runner in to_stop:
            runner.stop()
        _prune_expired_attachments()

    def shutdown_all(self) -> None:
        with self._lock:
            runners = list(self._hot_sessions.values())
            self._hot_sessions.clear()
        for runner in runners:
            runner.stop()
