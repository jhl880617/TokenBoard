"""Shared contracts and helpers for TokenBoard Code CLI adapters."""

from __future__ import annotations

from abc import ABC, abstractmethod
from dataclasses import dataclass, field
import difflib
import re
from typing import Any, Callable

ANSI_ESCAPE_RE = re.compile(
    r"\x1B(?:[@-Z\\-_]|\[[0-?]*[ -/]*[@-~]|\][^\x07\x1B]*(?:\x07|\x1B\\))"
)


def strip_ansi(text: str | None) -> str:
    if not text:
        return ""
    return ANSI_ESCAPE_RE.sub("", text)


def classify_tool(name: str | None) -> str:
    lower = (name or "").strip().lower()
    if lower in ("read", "view", "read_file", "cat"):
        return "read"
    if lower in ("edit", "patch", "replace", "edit_file", "multi_edit"):
        return "edit"
    if lower in ("write", "create", "write_file", "save"):
        return "write"
    if lower in ("bash", "shell", "exec", "run_command", "terminal"):
        return "bash"
    if lower in ("grep", "find", "glob", "search", "rg", "ls", "find_by_name", "grep_search"):
        return "search"
    if lower.startswith("mcp__") or "mcp" in lower:
        return "mcp"
    if lower in ("agent", "subagent", "task", "invoke_subagent"):
        return "agent"
    return "other"


def summarize_tool_arguments(name: str | None, args: dict[str, Any] | None) -> str:
    if not isinstance(args, dict) or not args:
        return (name or "").strip() or "tool"
    kind = classify_tool(name)
    if kind in ("read", "edit", "write"):
        path = args.get("path") or args.get("file_path") or args.get("target") or ""
        if isinstance(path, str) and path.strip():
            return path.strip()
    if kind == "bash":
        cmd = args.get("command") or args.get("cmd") or ""
        if isinstance(cmd, str) and cmd.strip():
            first_line = cmd.strip().splitlines()[0]
            return first_line[:90] + ("..." if len(first_line) > 90 else "")
    if kind == "search":
        pattern = args.get("pattern") or args.get("query") or args.get("glob") or args.get("path") or ""
        if isinstance(pattern, str) and pattern.strip():
            return pattern.strip()[:80]
    for key in ("path", "file", "query", "pattern", "command", "name", "url", "title"):
        val = args.get(key)
        if isinstance(val, str) and val.strip():
            return val.strip()[:80]
    return (name or "").strip() or "tool"


def build_unified_diff(
    path: str,
    old_text: str,
    new_text: str,
    *,
    max_lines: int = 320,
) -> dict[str, Any] | None:
    if old_text == new_text and not new_text:
        return None
    old_lines = old_text.splitlines()
    new_lines = new_text.splitlines()
    raw_lines = list(
        difflib.unified_diff(
            old_lines,
            new_lines,
            fromfile=f"a/{path}",
            tofile=f"b/{path}",
            lineterm="",
            n=3,
        )
    )
    if not raw_lines:
        return None
    added = sum(1 for line in raw_lines if line.startswith("+") and not line.startswith("+++"))
    removed = sum(1 for line in raw_lines if line.startswith("-") and not line.startswith("---"))
    truncated = False
    if len(raw_lines) > max_lines:
        raw_lines = raw_lines[:max_lines] + [f"... (已截断，其余 {len(raw_lines) - max_lines} 行省略)"]
        truncated = True
    return {
        "path": path,
        "added": added,
        "removed": removed,
        "text": "\n".join(raw_lines),
        "truncated": truncated,
    }


def extract_tool_diff(
    tool_name: str | None,
    arguments: dict[str, Any] | None,
    details: Any = None,
) -> dict[str, Any] | None:
    kind = classify_tool(tool_name)
    args = arguments if isinstance(arguments, dict) else {}
    path = str(args.get("path") or args.get("file_path") or "").strip()

    if isinstance(details, dict):
        raw_diff = details.get("diff")
        if isinstance(raw_diff, str) and raw_diff.strip():
            clean = strip_ansi(raw_diff)
            lines = clean.splitlines()
            added = sum(1 for l in lines if l.startswith("+") and not l.startswith("+++"))
            removed = sum(1 for l in lines if l.startswith("-") and not l.startswith("---"))
            return {
                "path": path or str(details.get("path") or "file"),
                "added": added,
                "removed": removed,
                "text": "\n".join(lines[:320]),
                "truncated": len(lines) > 320,
            }

    if kind == "edit":
        old_text = args.get("oldText")
        new_text = args.get("newText")
        if not isinstance(old_text, str):
            old_text = args.get("old_string")
        if not isinstance(new_text, str):
            new_text = args.get("new_string")
        if isinstance(old_text, str) and isinstance(new_text, str):
            return build_unified_diff(path or "file", old_text, new_text)
    elif kind == "write":
        content = args.get("content")
        if isinstance(content, str):
            return build_unified_diff(path or "file", "", content, max_lines=160)
    return None


@dataclass
class EngineStatus:
    engine: str
    label: str
    installed: bool
    ready: bool
    version: str | None = None
    binary_path: str | None = None
    note: str = ""

    def to_dict(self) -> dict[str, Any]:
        return {
            "engine": self.engine,
            "label": self.label,
            "installed": self.installed,
            "ready": self.ready,
            "version": self.version,
            "binaryPath": self.binary_path,
            "note": self.note,
        }


@dataclass
class CodeSessionSummary:
    id: str
    engine: str
    cwd: str
    project_name: str
    title: str
    created_at: str
    updated_at: str
    message_count: int = 0
    model: str | None = None
    thinking_level: str | None = None
    running: bool = False
    awaiting_approval: bool = False
    active_clients: int = 0
    client_kinds: list[str] = field(default_factory=list)
    git_branch: str | None = None
    git_added: int = 0
    git_removed: int = 0
    session_path: str | None = None
    preview: str = ""
    context_tokens: int | None = None
    context_window: int | None = None
    read_only: bool = False

    def to_dict(self) -> dict[str, Any]:
        return {
            "id": self.id,
            "engine": self.engine,
            "cwd": self.cwd,
            "projectName": self.project_name,
            "title": self.title,
            "createdAt": self.created_at,
            "updatedAt": self.updated_at,
            "messageCount": self.message_count,
            "model": self.model,
            "thinkingLevel": self.thinking_level,
            "running": self.running,
            "awaitingApproval": self.awaiting_approval,
            "activeClients": self.active_clients,
            "clientKinds": list(self.client_kinds),
            "gitBranch": self.git_branch,
            "gitAdded": self.git_added,
            "gitRemoved": self.git_removed,
            "sessionPath": self.session_path,
            "preview": self.preview,
            "contextTokens": self.context_tokens,
            "contextWindow": self.context_window,
            "readOnly": self.read_only,
        }


class CodeAdapter(ABC):
    """Abstract interface implemented by CLI-specific backend adapters."""

    engine_id: str
    engine_label: str

    @abstractmethod
    def detect(self) -> EngineStatus:
        """Return CLI installation and readiness status."""

    @abstractmethod
    def list_sessions(
        self,
        *,
        cwd_filter: str | None = None,
        query: str | None = None,
    ) -> list[CodeSessionSummary]:
        """List stored sessions without launching agent processes."""

    @abstractmethod
    def get_session_detail(self, session_id: str) -> dict[str, Any] | None:
        """Load full normalized timeline, state, approvals, commands and models."""

    @abstractmethod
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
        """Create a new native session in cwd and return session detail."""

    @abstractmethod
    def send_message(
        self,
        session_id: str,
        *,
        text: str,
        mode: str = "prompt",
        source_client: str = "ios",
        emit: Callable[[str, str, dict[str, Any], str], None] | None = None,
    ) -> dict[str, Any]:
        """Prompt, steer, or follow up an active session."""

    @abstractmethod
    def abort(
        self,
        session_id: str,
        *,
        source_client: str = "ios",
        emit: Callable[[str, str, dict[str, Any], str], None] | None = None,
    ) -> bool:
        """Abort the active run on a session."""

    @abstractmethod
    def respond_approval(
        self,
        session_id: str,
        request_id: str,
        *,
        decision: dict[str, Any],
        source_client: str = "ios",
        emit: Callable[[str, str, dict[str, Any], str], None] | None = None,
    ) -> dict[str, Any]:
        """Resolve a blocking approval / UI request."""

    @abstractmethod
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
        """Update model, thinking level, or session display name."""

    def get_live_session_state(self, session_id: str) -> dict[str, Any] | None:
        return None

    def get_session_file_path(self, session_id: str) -> str | None:
        return None

    def is_session_hot(self, session_id: str) -> bool:
        return False

    def shutdown_idle(self, active_subscriber_counts: dict[str, int]) -> None:
        return None

    def shutdown_all(self) -> None:
        return None
