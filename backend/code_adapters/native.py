"""Codex App Server and ACP-backed Code sessions."""
from __future__ import annotations

import json
import os
import re
import shutil
import threading
import time
import uuid
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path

from .base import CodeAdapter, CodeSessionSummary, EngineStatus
from .rpc import RPCError, StdioRPC
from .t3_history import T3History


ENGINE_COMMANDS = {
    "codex": ("Codex CLI", ("codex", "app-server", "--listen", "stdio://")),
    "antigravity": ("Antigravity", ("agy", "acp", "--disable-telemetry")),
    "grok": ("Grok CLI", ("grok", "agent", "stdio")),
}


def stamp(value=None):
    if isinstance(value, (int, float)):
        return datetime.fromtimestamp(value, timezone.utc).isoformat().replace("+00:00", "Z")
    if isinstance(value, str) and value:
        try:
            parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
            return parsed.astimezone(timezone.utc).isoformat().replace("+00:00", "Z")
        except ValueError:
            pass
    return datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")


def content_text(value):
    if isinstance(value, str):
        return value
    if isinstance(value, list):
        return "\n".join(filter(None, (content_text(item) for item in value)))
    if isinstance(value, dict) and value.get("type") in ("text", "summary_text", "reasoning_text"):
        return str(value.get("text") or "")
    return ""


def thinking_levels(options):
    accepted = set(options)
    variants = {
        "off": ("off", "none"), "low": ("low", "minimal"), "medium": ("medium",),
        "high": ("high",), "max": ("max", "xhigh"), "xhigh": ("xhigh",),
    }
    return {key: next((option for option in choices if option in accepted), None)
            for key, choices in variants.items()}


@dataclass
class Session:
    summary: CodeSessionSummary
    timeline: list = field(default_factory=list)
    loaded: bool = False
    hydrated: bool = False
    turn: str | None = None
    cancel_requested: bool = False
    assistant: str | None = None
    pending: dict = field(default_factory=dict)
    emit: object = None
    client: str = "ios"
    models: list = field(default_factory=list)
    model_config: str | None = None
    thinking_config: str | None = None
    thinking_options: list = field(default_factory=list)
    commands: list = field(default_factory=list)
    history_file: Path | None = None
    t3_id: str | None = None
    tools: dict = field(default_factory=dict)


class NativeCodeAdapter(CodeAdapter):
    def __init__(self, engine_id, *, transport=StdioRPC, grok_sessions=None, t3_history=None):
        self.engine_id = engine_id
        self.engine_label, self.command = ENGINE_COMMANDS[engine_id]
        self._transport = transport
        self._grok_sessions = Path(grok_sessions) if grok_sessions else Path.home() / ".grok/sessions"
        self._lock = threading.RLock()
        self._connect_lock = threading.Lock()
        self._load_lock = threading.Lock()
        self._sessions = {}
        self._rpc = None
        self._index_at = 0
        self._t3_history = t3_history or T3History()
        self._binary_revision = None
        self._codex = engine_id == "codex"

    def _binary(self):
        name = self.command[0]
        return next((path for path in (shutil.which(name), str(Path.home() / ".local/bin" / name),
                                       f"/opt/homebrew/bin/{name}", f"/usr/local/bin/{name}")
                     if path and Path(path).is_file() and os.access(path, os.X_OK)), None)

    def detect(self):
        binary = self._binary()
        return EngineStatus(self.engine_id, self.engine_label, bool(binary), bool(binary),
                            binary_path=binary,
                            note=("App Server 已安装" if self._codex else "ACP 已安装") if binary else "未找到 CLI")

    def _connection(self):
        with self._connect_lock:
            binary = self._binary()
            if self._rpc is not None and self._rpc.alive and not binary:
                return self._rpc
            if not binary:
                raise RuntimeError(f"未找到 {self.engine_label}。")
            st = Path(binary).stat()
            revision = (binary, st.st_ino, st.st_size, st.st_mtime_ns)
            if self._rpc is not None and self._rpc.alive:
                with self._lock:
                    if revision == self._binary_revision or any(s.summary.running for s in self._sessions.values()):
                        return self._rpc
            if self._rpc is not None:
                self._rpc.close()
            rpc = self._transport([binary, *self.command[1:]], self._on_message)
            self._rpc = rpc
            client = {"name": "tokenboard", "version": "1.0"}
            try:
                if self._codex:
                    rpc.request("initialize", {"clientInfo": client, "capabilities": {"experimentalApi": True}})
                    rpc.notify("initialized")
                else:
                    result = rpc.request("initialize", {"protocolVersion": 1, "clientCapabilities": {}, "clientInfo": client})
                    if self.engine_id == "grok":
                        offered = {x.get("id") for x in result.get("authMethods", [])}
                        method = "xai.api_key" if os.environ.get("XAI_API_KEY") and "xai.api_key" in offered else "cached_token"
                        if method in offered:
                            rpc.request("authenticate", {"methodId": method, "_meta": {"headless": True}})
            except (OSError, RuntimeError):
                rpc.close()
                self._rpc = None
                raise
            with self._lock:
                for session in self._sessions.values():
                    session.loaded = False
            self._binary_revision = revision
            return rpc

    def _register(self, row):
        identifier = row.get("id") if self._codex else row.get("sessionId")
        cwd = row.get("cwd")
        if not isinstance(identifier, str) or not identifier or not isinstance(cwd, str) or not Path(cwd).is_absolute():
            return None
        with self._lock:
            session = self._sessions.get(identifier)
            title = row.get("name") or row.get("title") or row.get("preview")
            if session is None:
                added = stamp(row.get("createdAt") or row.get("updatedAt"))
                summary = CodeSessionSummary(
                    f"{self.engine_id}:{identifier}", self.engine_id, cwd, Path(cwd).name or cwd,
                    title or "新建编程会话", added, stamp(row.get("updatedAt") or added),
                    message_count=row.get("messageCount", 0),
                    preview=row.get("preview") or "",
                )
                session = self._sessions[identifier] = Session(summary)
            elif not session.summary.running:
                if title:
                    session.summary.title = title
                if row.get("updatedAt"):
                    session.summary.updated_at = stamp(row["updatedAt"])
            if row.get("model"):
                session.summary.model = row["model"]
            if isinstance(row.get("path"), str) and row["path"]:
                session.history_file = Path(row["path"])
            return session

    def _grok_index(self):
        for file in self._grok_sessions.glob("*/*/summary.json"):
            try:
                row = json.loads(file.read_text(encoding="utf-8"))
                info = row["info"]
                if not self._has_grok_prompt(file.with_name("chat_history.jsonl")):
                    continue
                session = self._register({
                    "sessionId": info["id"], "cwd": info["cwd"], "title": row.get("session_summary"),
                    "createdAt": row.get("created_at"), "updatedAt": row.get("updated_at"),
                    "model": row.get("current_model_id"), "messageCount": row.get("num_chat_messages") or 0,
                })
                if session is not None:
                    session.history_file = file.with_name("chat_history.jsonl")
            except (OSError, ValueError, TypeError, KeyError):
                continue

    @staticmethod
    def _has_grok_prompt(path):
        try:
            with path.open(encoding="utf-8") as source:
                for line in source:
                    try:
                        row = json.loads(line)
                    except ValueError:
                        continue
                    if row.get("type") == "user" and not row.get("synthetic_reason") and content_text(row.get("content")).strip():
                        return True
        except OSError:
            pass
        return False

    def _index_t3_history(self):
        for identifier, cwd, title, created, updated in self._t3_history.threads():
            session = self._register({"sessionId": "t3-" + identifier, "cwd": cwd, "title": title,
                                      "createdAt": created, "updatedAt": updated})
            if session is not None:
                session.t3_id = identifier
                session.summary.read_only = True

    def _refresh_index(self, *, force=False):
        with self._load_lock:
            if not force and time.monotonic() - self._index_at < 12:
                return
            if self.engine_id == "antigravity":
                self._index_t3_history()
            if self.engine_id == "grok":
                self._grok_index()
            else:
                if not self._binary():
                    self._index_at = time.monotonic()
                    return
                try:
                    rpc = self._connection()
                except (OSError, RuntimeError):
                    if self._sessions:
                        return
                    raise
                cursor = None
                deadline = time.monotonic() + 8
                for _ in range(5):
                    params = {"cursor": cursor} if cursor else {}
                    if self._codex:
                        params.update({"limit": 100, "sortKey": "updated_at"})
                    remaining = deadline - time.monotonic()
                    if remaining <= 0:
                        break
                    try:
                        result = rpc.request("thread/list" if self._codex else "session/list", params, timeout=min(6, remaining))
                    except RuntimeError:
                        if self._sessions:
                            break
                        raise
                    for row in result.get("data" if self._codex else "sessions", []):
                        if self._codex:
                            source = row.get("source")
                            if (row.get("ephemeral") or row.get("parentThreadId") or row.get("agentNickname")
                                    or row.get("agentRole") or row.get("threadSource") == "subagent"
                                    or (isinstance(source, dict) and "subAgent" in source)):
                                continue
                        self._register(row)
                    cursor = result.get("nextCursor")
                    if not cursor:
                        break
            self._index_at = time.monotonic()

    def list_sessions(self, *, cwd_filter=None, query=None, force=False):
        if self.engine_id != "antigravity" and not self._binary():
            return []
        self._refresh_index(force=force)
        query = str(query or "").casefold()
        with self._lock:
            return [CodeSessionSummary(**vars(s.summary)) for s in self._sessions.values()
                    if (not cwd_filter or s.summary.cwd == cwd_filter)
                    and (not query or query in " ".join((s.summary.title, s.summary.cwd, s.summary.preview)).casefold())]

    def _find(self, session_id):
        prefix = self.engine_id + ":"
        if not session_id.startswith(prefix):
            raise KeyError("未找到会话。")
        identifier = session_id[len(prefix):]
        with self._lock:
            session = self._sessions.get(identifier)
        if session is None:
            self._refresh_index()
            with self._lock:
                session = self._sessions.get(identifier)
        if session is None:
            raise KeyError("未找到会话。")
        return identifier, session

    def has_session(self, session_id):
        try:
            self._find(session_id)
            return True
        except KeyError:
            return False

    def _item(self, identifier, role, text, *, thinking=""):
        return {"id": identifier, "role": role, "text": text, "thinking": thinking, "model": None,
                "durationMs": None, "tokensBefore": None, "sourceClient": self.engine_id,
                "timestamp": stamp(), "toolCall": None}

    def _codex_timeline(self, thread):
        timeline = []
        for turn in thread.get("turns", []):
            for item in turn.get("items", []):
                kind = item.get("type")
                if kind == "userMessage":
                    text = content_text(item.get("content"))
                elif kind == "agentMessage":
                    text = item.get("text", "")
                elif kind == "reasoning":
                    reasoning = content_text(item.get("summary")) or content_text(item.get("content"))
                    if reasoning:
                        timeline.append(self._item(item["id"], "assistant", "", thinking=reasoning))
                    continue
                else:
                    continue
                if text:
                    timeline.append(self._item(item["id"], "user" if kind == "userMessage" else "assistant", text))
        return timeline

    def _read_grok_history(self, session):
        path = session.history_file
        if path is None:
            return
        entries = []
        try:
            with path.open(encoding="utf-8") as file:
                for index, line in enumerate(file):
                    try:
                        row = json.loads(line)
                    except ValueError:
                        continue
                    role = row.get("type")
                    if role == "reasoning":
                        thinking = content_text(row.get("summary"))
                        if thinking:
                            entries.append(self._item(f"grok-history-{index}", "assistant", "", thinking=thinking))
                        continue
                    content = row.get("content")
                    blocks = content if isinstance(content, list) else []
                    thinking = "\n".join(str(part.get("thinking") or part.get("text") or "")
                                         for part in blocks if isinstance(part, dict)
                                         and part.get("type") in ("thinking", "reasoning"))
                    text = content_text(content)
                    if role == "user":
                        match = re.search(r"<user_query>\s*(.*?)\s*</user_query>", text, re.S)
                        text = match.group(1) if match else re.sub(r"</?user_query>", "", text).strip()
                    if role in ("user", "assistant") and (text or thinking) and not row.get("synthetic_reason"):
                        entries.append(self._item(f"grok-history-{index}", role, text, thinking=thinking))
        except OSError:
            return
        if entries:
            session.timeline = entries

    def _ensure_loaded(self, identifier, session):
        if session.t3_id:
            raise ValueError("T3 历史会话可在此查看，请在 T3 中续聊。")
        rpc = self._connection()
        with self._load_lock:
            if session.loaded:
                return rpc
            if self._codex:
                rpc.request("thread/resume", {"threadId": identifier})
            else:
                with self._lock:
                    old_timeline, old_tools = session.timeline, session.tools
                    session.timeline = []
                    session.tools = {}
                try:
                    result = rpc.request("session/load", {"sessionId": identifier, "cwd": session.summary.cwd, "mcpServers": []})
                except RuntimeError:
                    with self._lock:
                        session.timeline, session.tools = old_timeline, old_tools
                    raise
                with self._lock:
                    if not session.timeline:
                        session.timeline, session.tools = old_timeline, old_tools
                    self._acp_resources(session, result)
            with self._lock:
                session.loaded = session.hydrated = True
        return rpc

    def get_session_detail(self, session_id):
        try:
            identifier, session = self._find(session_id)
        except KeyError:
            return None
        if session.t3_id:
            items = []
            for mid, role, created, payload in self._t3_history.messages(session.t3_id):
                if text := self._t3_history.text(payload, role):
                    items.append({**self._item(mid, role, text), "timestamp": stamp(created)})
            with self._lock:
                session.timeline = items
                session.hydrated = True
        if self.engine_id == "grok" and session.history_file and not session.summary.running:
            with self._lock:
                self._read_grok_history(session)
                session.hydrated = True
        if not session.hydrated or (self._codex and session.history_file and not session.summary.running):
            if self._codex:
                thread = self._connection().request("thread/read", {"threadId": identifier, "includeTurns": True})["thread"]
                with self._lock:
                    if not session.summary.running:
                        session.timeline = self._codex_timeline(thread)
                    session.hydrated = True
            else:
                self._ensure_loaded(identifier, session)
        with self._lock:
            session.summary.message_count = len(session.timeline)
            return {"session": session.summary.to_dict(), "timeline": [dict(item) for item in session.timeline],
                    "pendingApprovals": [entry[1] for entry in session.pending.values()],
                    "commands": list(session.commands), "models": list(session.models)}

    def _acp_resources(self, session, result):
        model_state = result.get("models") or {}
        configs = result.get("configOptions") or []
        models = model_state.get("availableModels", [])
        for config in configs:
            key = config.get("category")
            if key == "model":
                session.model_config = config["id"]
                models = config.get("options") or models
                session.summary.model = config.get("currentValue") or session.summary.model
            if key == "thought_level":
                session.thinking_config = config["id"]
                session.summary.thinking_level = config.get("currentValue")
                session.thinking_options = [option["value"] for option in config.get("options", [])
                                            if isinstance(option.get("value"), str)]
        if models or "models" in result or "configOptions" in result:
            options = [nested for option in models for nested in option.get("options", [option])]
            session.models = [{"id": model_id, "name": m.get("name") or model_id}
                              for m in options if (model_id := m.get("modelId") or m.get("value"))]
        if session.thinking_options:
            for model in session.models:
                model["thinkingLevelMap"] = thinking_levels(session.thinking_options)
        session.summary.model = model_state.get("currentModelId") or session.summary.model

    def list_models(self, *, force=False):
        if not self._codex or not self._binary():
            return []
        models = self._connection().request("model/list", {"limit": 100, "includeHidden": False}).get("data", [])
        return [{"id": m["id"], "name": m.get("displayName") or m["id"],
                 "reasoning": bool(m.get("supportedReasoningEfforts")),
                 "thinkingLevelMap": thinking_levels(
                     effort.get("reasoningEffort") for effort in m.get("supportedReasoningEfforts", [])
                 ) if m.get("supportedReasoningEfforts") else None,
                 "supportsImages": "image" in m["inputModalities"] if m.get("inputModalities") else None}
                for m in models if m.get("id")]

    def fetch_commands_and_models(self, session_id, *, emit=None):
        identifier, session = self._find(session_id)
        if session.t3_id:
            return {"commands": [], "models": []}
        if self._codex:
            return {"commands": [], "models": self.list_models()}
        self._ensure_loaded(identifier, session)
        with self._lock:
            return {"commands": list(session.commands), "models": list(session.models)}

    def create_session(self, *, cwd, model=None, thinking_level=None, title=None, prompt=None,
                       source_client="ios", emit=None):
        rpc = self._connection()
        if self._codex:
            params = {"cwd": cwd}
            if model:
                params["model"] = model
            result = rpc.request("thread/start", params)
            row = result["thread"]
            identifier = row["id"]
            session = self._register(row)
            if session is not None:
                session.summary.model = result.get("model") or model
        else:
            result = rpc.request("session/new", {"cwd": cwd, "mcpServers": []})
            identifier = result["sessionId"]
            session = self._register({"sessionId": identifier, "cwd": cwd})
            if session is not None:
                self._acp_resources(session, result)
        if session is None:
            raise RuntimeError("CLI 未返回有效的会话信息。")
        session.loaded = session.hydrated = True
        if title or model or thinking_level:
            self.update_config(session.summary.id, title=title, model=model if not self._codex else None,
                               thinking_level=thinking_level, source_client=source_client, emit=emit)
        if prompt:
            self.send_message(session.summary.id, text=prompt, source_client=source_client, emit=emit)
        return self.get_session_detail(session.summary.id)

    def _emit(self, session, kind, data):
        if session.emit:
            session.emit(session.summary.id, kind, data, session.client)

    def send_message(self, session_id, *, text, mode="prompt", source_client="ios", emit=None, attachments=None):
        if attachments:
            raise ValueError("该 CLI 的手机附件发送尚未接入。")
        identifier, session = self._find(session_id)
        rpc = self._ensure_loaded(identifier, session)
        with self._lock:
            if session.summary.running:
                raise ValueError("会话正在运行，请等待回复或先停止。")
            if mode != "prompt":
                raise ValueError("该 CLI 暂不支持插入正在运行的对话。")
            session.summary.running = True
            session.cancel_requested = False
            session.emit, session.client = emit, source_client
            session.assistant = None
            session.summary.updated_at = stamp()
            message = self._item(uuid.uuid4().hex, "user", text)
            session.timeline.append(message)
            if session.summary.title == "新建编程会话":
                session.summary.title = " ".join(text.split())[:80]
            self._emit(session, "user_message", message)
            self._emit(session, "status_changed", {"running": True})
        threading.Thread(target=self._run, args=(rpc, identifier, session, text), daemon=True).start()
        return {"ok": True}

    def _run(self, rpc, identifier, session, text):
        try:
            if self._codex:
                params = {"threadId": identifier, "input": [{"type": "text", "text": text, "text_elements": []}]}
                if session.summary.model:
                    params["model"] = session.summary.model
                if session.summary.thinking_level not in (None, "off"):
                    params["effort"] = session.summary.thinking_level
                result = rpc.request("turn/start", params)
                with self._lock:
                    if session.summary.running:
                        session.turn = result["turn"]["id"]
                        if session.cancel_requested:
                            self._interrupt(rpc, identifier, session)
                return
            result = rpc.request("session/prompt", {"sessionId": identifier, "prompt": [{"type": "text", "text": text}]}, timeout=1800)
            with self._lock:
                self._finish(session)
        except (OSError, RuntimeError, KeyError) as exc:
            with self._lock:
                self._emit(session, "notice", {"message": str(exc)})
                self._finish(session)

    def _finish(self, session):
        session.summary.running = False
        session.summary.awaiting_approval = False
        session.turn = None
        session.cancel_requested = False
        if session.assistant:
            self._emit(session, "assistant_done", {"messageId": session.assistant})
        session.assistant = None
        for key in list(session.pending):
            self._emit(session, "approval_resolved", {"requestId": key})
        session.pending.clear()
        self._emit(session, "status_changed", {"running": False, "awaitingApproval": False})

    def _interrupt(self, rpc, identifier, session):
        if self._codex:
            if session.turn:
                # The reader may receive completion before the interrupt response.
                threading.Thread(target=self._request_interrupt, args=(rpc, identifier, session.turn), daemon=True).start()
        else:
            rpc.notify("session/cancel", {"sessionId": identifier})

    @staticmethod
    def _request_interrupt(rpc, identifier, turn):
        try:
            rpc.request("turn/interrupt", {"threadId": identifier, "turnId": turn})
        except RuntimeError:
            pass

    def abort(self, session_id, *, source_client="ios", emit=None):
        identifier, session = self._find(session_id)
        with self._lock:
            if not session.summary.running or self._rpc is None:
                return False
            session.cancel_requested = True
            self._interrupt(self._rpc, identifier, session)
        return True

    def _delta(self, session, text, *, thinking=False, mid=None, history=False, role="assistant"):
        if not text:
            return
        if history:
            previous = session.timeline[-1] if session.timeline else None
            if previous and previous["role"] == role:
                previous["thinking" if thinking else "text"] += text
            else:
                session.timeline.append(self._item(uuid.uuid4().hex, role, "" if thinking else text,
                                                   thinking=text if thinking else ""))
            return
        if session.assistant != (mid or session.assistant) and session.assistant:
            self._emit(session, "assistant_done", {"messageId": session.assistant})
            session.assistant = None
        if session.assistant is None:
            session.assistant = mid or uuid.uuid4().hex
            session.timeline.append(self._item(session.assistant, "assistant", ""))
            self._emit(session, "assistant_start", {"messageId": session.assistant})
        item = next((item for item in reversed(session.timeline) if item["id"] == session.assistant), None)
        if item is not None:
            item["thinking" if thinking else "text"] += text
            if not thinking:
                session.summary.preview = item["text"][:120]
        self._emit(session, "thinking_delta" if thinking else "text_delta",
                   {"messageId": session.assistant, "delta": text})

    def _tool_update(self, session, data, *, acp):
        identifier = data.get("toolCallId") if acp else data.get("id")
        if not identifier:
            return
        old = session.tools.get(identifier)
        if old is None:
            tool = {
                "id": identifier, "name": data.get("title") or data.get("type") or "工具",
                "kind": data.get("kind") or "other", "summary": data.get("command") or data.get("title") or "",
                "output": "", "isError": False, "status": "running",
            }
            old = self._item(identifier, "tool", "")
            old["toolCall"] = tool
            session.tools[identifier] = old
            session.timeline.append(old)
        tool = old["toolCall"]
        status = data.get("status")
        if status:
            tool["status"] = {"in_progress": "running", "completed": "done", "failed": "error"}.get(status, status)
            tool["isError"] = status in ("failed", "declined")
        output = data.get("aggregatedOutput") or data.get("rawOutput")
        if not output and acp:
            output = "\n".join(filter(None, (content_text(part.get("content"))
                                            for part in data.get("content", []) if isinstance(part, dict))))
        if isinstance(output, str) and output:
            tool["output"] = output[-12000:]
        if session.summary.running:
            self._emit(session, "tool_update", {"id": identifier, "toolCall": dict(tool)})

    def _approval(self, session, message, options, title, description):
        key = uuid.uuid4().hex
        entry = {"id": key, "sessionId": session.summary.id, "method": "select", "title": title,
                 "message": description, "options": list(options), "placeholder": "", "prefill": "", "createdAt": stamp()}
        session.pending[key] = (message["id"], entry, options)
        session.summary.awaiting_approval = True
        self._emit(session, "approval_request", {"request": entry})

    def respond_approval(self, session_id, request_id, *, decision, source_client="ios", emit=None):
        _, session = self._find(session_id)
        with self._lock:
            if request_id not in session.pending or self._rpc is None:
                raise KeyError("审批已失效。")
            rpc_id, _, choices = session.pending[request_id]
            option = decision.get("value")
            if option not in choices and decision.get("cancelled") is not True:
                raise ValueError("无效的审批选项。")
            selected = choices.get(option)
            if self._codex:
                result = {"decision": selected or "cancel"}
            elif selected:
                result = {"outcome": {"outcome": "selected", "optionId": selected}}
            else:
                result = {"outcome": {"outcome": "cancelled"}}
            self._rpc.reply(rpc_id, result)
            session.pending.pop(request_id)
            session.summary.awaiting_approval = bool(session.pending)
            self._emit(session, "approval_resolved", {"requestId": request_id})
        return {"id": request_id}

    def _on_message(self, message):
        method = message["method"]
        params = message.get("params") or {}
        identifier = params.get("threadId" if self._codex else "sessionId")
        with self._lock:
            if method == "tokenboard/transportClosed":
                for active in self._sessions.values():
                    active.loaded = False
                    if active.summary.running:
                        self._emit(active, "notice", {"message": "CLI 连接已断开。"})
                        self._finish(active)
                return
            session = self._sessions.get(identifier)
            if "id" in message:
                if session is not None and method == "session/request_permission":
                    options = {o["name"]: o["optionId"] for o in params.get("options", [])}
                    self._approval(session, message, options, "CLI 权限请求", params.get("toolCall", {}).get("title") or "")
                elif session is not None and method in ("item/commandExecution/requestApproval", "item/fileChange/requestApproval"):
                    self._approval(session, message, {"允许本次": "accept", "拒绝": "decline"}, "CLI 权限请求",
                                   params.get("reason") or params.get("command") or "")
                elif self._rpc is not None:
                    self._rpc.reject(message["id"])
                return
            if session is None:
                return
            if self._codex:
                if method == "item/agentMessage/delta":
                    self._delta(session, params.get("delta", ""), mid=params.get("itemId"))
                elif method == "item/reasoning/summaryTextDelta":
                    self._delta(session, params.get("delta", ""), thinking=True, mid=params.get("itemId"))
                elif method in ("item/started", "item/completed"):
                    item = params.get("item") or {}
                    if item.get("type") in ("commandExecution", "fileChange", "mcpToolCall", "webSearch"):
                        self._tool_update(session, item, acp=False)
                    elif method == "item/completed" and item.get("type") == "reasoning":
                        mid = item["id"]
                        if not any(row["id"] == mid for row in session.timeline):
                            reasoning = content_text(item.get("summary")) or content_text(item.get("content"))
                            self._delta(session, reasoning, thinking=True, mid=mid)
                elif method == "turn/completed" and session.summary.running:
                    turn = params.get("turn", {})
                    if turn.get("status") == "failed":
                        self._emit(session, "notice", {"message": "Codex 本轮请求失败。"})
                    self._finish(session)
            elif method == "session/update":
                update = params.get("update", {})
                kind = update.get("sessionUpdate")
                if kind in ("agent_message_chunk", "agent_thought_chunk", "user_message_chunk"):
                    if kind != "user_message_chunk" or not session.summary.running:
                        text = content_text(update.get("content"))
                        if self.engine_id == "grok" and kind == "user_message_chunk":
                            text = re.sub(r"</?user_query>", "", text)
                        self._delta(session, text, thinking=kind == "agent_thought_chunk",
                                    history=not session.summary.running, role="user" if kind == "user_message_chunk" else "assistant")
                elif kind == "available_commands_update":
                    session.commands = [{"name": c["name"], "description": c.get("description"), "source": self.engine_id}
                                        for c in update.get("availableCommands", [])]
                elif kind == "config_option_update":
                    self._acp_resources(session, update)
                elif kind in ("tool_call", "tool_call_update"):
                    self._tool_update(session, update, acp=True)

    def update_config(self, session_id, *, model=None, thinking_level=None, title=None, source_client="ios", emit=None):
        identifier, session = self._find(session_id)
        changed = {}
        if title and title.strip():
            clean = " ".join(title.split())[:80]
            if self._codex:
                self._connection().request("thread/name/set", {"threadId": identifier, "name": clean})
            with self._lock:
                session.summary.title = changed["title"] = clean
        if model:
            if not self._codex:
                rpc = self._ensure_loaded(identifier, session)
                with self._lock:
                    model_cfg = session.model_config
                    has_models = bool(session.models)
                if model_cfg:
                    rpc.request("session/set_config_option", {"sessionId": identifier, "configId": model_cfg, "value": model})
                elif has_models:
                    rpc.request("session/set_model", {"sessionId": identifier, "modelId": model})
                else:
                    raise ValueError("该 CLI 未提供可选模型。")
            with self._lock:
                session.summary.model = changed["model"] = model
        if thinking_level:
            if not self._codex:
                rpc = self._ensure_loaded(identifier, session)
                with self._lock:
                    thinking_cfg = session.thinking_config
                if thinking_cfg:
                    rpc.request("session/set_config_option", {
                        "sessionId": identifier, "configId": thinking_cfg, "value": thinking_level,
                    })
                    with self._lock:
                        session.summary.thinking_level = changed["thinkingLevel"] = thinking_level
            else:
                with self._lock:
                    session.summary.thinking_level = changed["thinkingLevel"] = thinking_level
        if emit and changed:
            emit(session_id, "config_changed", changed, source_client)
        return changed

    def get_live_session_state(self, session_id):
        try:
            _, session = self._find(session_id)
        except KeyError:
            return None
        return {"running": session.summary.running, "pendingApprovals": bool(session.pending)}

    def get_session_file_path(self, session_id):
        try:
            _, session = self._find(session_id)
        except KeyError:
            return None
        return str(session.history_file) if session.history_file else None

    def is_session_hot(self, session_id):
        with self._lock:
            session = self._sessions.get(session_id.split(":", 1)[-1])
            return bool(session and session.summary.running)

    def shutdown_all(self):
        with self._connect_lock:
            if self._rpc is not None:
                self._rpc.close()
                self._rpc = None
