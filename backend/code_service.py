"""TokenBoard Code backend service: multi-client Level-B sync hub, workspaces & Git diff."""

from __future__ import annotations

from collections import deque
import datetime as dt
import json
import os
from pathlib import Path
import queue
import shutil
import socket
import sys
import subprocess
import tempfile
import threading
import time
from typing import Any
import uuid
from concurrent.futures import ThreadPoolExecutor

if __package__:
    from .code_adapters import CodeAdapter, PiAdapter
    from .code_adapters.native import ENGINE_COMMANDS, NativeCodeAdapter
else:
    from code_adapters import CodeAdapter, PiAdapter
    from code_adapters.native import ENGINE_COMMANDS, NativeCodeAdapter

HOME = Path.home()
MAX_DIFF_BYTES = 128 * 1024
HEARTBEAT_SECONDS = 20.0


def _iso_now() -> str:
    return dt.datetime.now(dt.timezone.utc).isoformat().replace("+00:00", "Z")


def _safe_git(args: list[str], cwd: str, timeout: float = 4.0) -> subprocess.CompletedProcess[str] | None:
    if not cwd or not os.path.isdir(cwd):
        return None
    try:
        return subprocess.run(
            ["git", "-C", cwd, *args],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=timeout,
        )
    except (OSError, subprocess.SubprocessError):
        return None


def _is_tailscale_ip(ip: str) -> bool:
    parts = ip.split(".")
    if len(parts) != 4:
        return False
    try:
        a, b = int(parts[0]), int(parts[1])
    except ValueError:
        return False
    return a == 100 and 64 <= b <= 127


def _is_private_ipv4(ip: str) -> bool:
    parts = ip.split(".")
    if len(parts) != 4:
        return False
    try:
        a, b = int(parts[0]), int(parts[1])
    except ValueError:
        return False
    if a == 10:
        return True
    if a == 192 and b == 168:
        return True
    if a == 172 and 16 <= b <= 31:
        return True
    return False


def detect_lan_ipv4() -> str | None:
    """Return local LAN IPv4 (prefers RFC1918 over Tailscale CGNAT)."""
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
            s.connect(("192.0.2.1", 80))
            ip = s.getsockname()[0]
            if _is_private_ipv4(ip):
                return ip
    except OSError:
        pass
    try:
        res = subprocess.run(["ifconfig"], capture_output=True, text=True, timeout=2.0)
        for line in res.stdout.splitlines():
            stripped = line.strip()
            if stripped.startswith("inet "):
                cand = stripped.split()[1]
                if _is_private_ipv4(cand):
                    return cand
    except (OSError, subprocess.SubprocessError):
        pass
    return None


def detect_tailscale_info(port: int = 8766) -> dict[str, Any]:
    """Read local Tailscale DNSName & 100.x IP cleanly if tailscale CLI exists."""
    ts_bin = shutil.which("tailscale") or "/Applications/Tailscale.app/Contents/MacOS/Tailscale"
    if not ts_bin or not os.path.exists(ts_bin):
        return {"installed": False, "online": False, "dnsName": None, "ip": None, "suggestedUrl": None}
    try:
        res = subprocess.run([ts_bin, "status", "--json"], capture_output=True, text=True, timeout=2.5)
        if res.returncode != 0:
            return {"installed": True, "online": False, "dnsName": None, "ip": None, "suggestedUrl": None}
        data = json.loads(res.stdout)
    except (OSError, subprocess.SubprocessError, json.JSONDecodeError):
        return {"installed": True, "online": False, "dnsName": None, "ip": None, "suggestedUrl": None}

    self_node = data.get("Self") if isinstance(data, dict) else None
    if not isinstance(self_node, dict):
        return {"installed": True, "online": False, "dnsName": None, "ip": None, "suggestedUrl": None}

    online = bool(self_node.get("Online", False))
    dns_name = str(self_node.get("DNSName") or "").strip().rstrip(".") or None
    ips = [str(ip) for ip in self_node.get("TailscaleIPs", []) if isinstance(ip, str)]
    v4_ip = next((ip for ip in ips if _is_tailscale_ip(ip)), None)

    # Check if `tailscale serve status --json` exposes HTTPS already
    serve_https = False
    try:
        s_res = subprocess.run([ts_bin, "serve", "status", "--json"], capture_output=True, text=True, timeout=2.0)
        if s_res.returncode == 0 and str(port) in s_res.stdout:
            serve_https = True
    except (OSError, subprocess.SubprocessError):
        pass

    suggested: str | None = None
    if dns_name and serve_https:
        suggested = f"https://{dns_name}"
    elif v4_ip:
        suggested = f"http://{v4_ip}:{port}"
    elif dns_name:
        suggested = f"https://{dns_name}"

    return {
        "installed": True,
        "online": online,
        "dnsName": dns_name,
        "ip": v4_ip,
        "serveHttps": serve_https,
        "suggestedUrl": suggested,
    }


def detect_other_engines() -> list[dict[str, Any]]:
    return [NativeCodeAdapter(engine).detect().to_dict() for engine in ENGINE_COMMANDS]


class CodeConfigStore:
    """Stores non-secret daemon & multi-route settings in ~/.config/tokenboard/code-config.json."""

    def __init__(self, path: Path | None = None) -> None:
        env_path = os.environ.get("TOKENBOARD_CODE_CONFIG", "").strip()
        if env_path:
            default_path = Path(env_path)
        else:
            conf_dir = os.environ.get("TOKENBOARD_CONFIG_DIR", "").strip()
            base_dir = Path(conf_dir) if conf_dir else (HOME / ".config/tokenboard")
            default_path = base_dir / "code-config.json"
        self.path = path or default_path
        self._lock = threading.Lock()

    def load(self) -> dict[str, Any]:
        default_host = socket.gethostname().split(".")[0] or "Mac"
        defaults: dict[str, Any] = {
            "deviceName": default_host,
            "lanEnabled": False,
            "port": int(os.environ.get("TOKENBOARD_PORT", "8766")),
            "connectionMode": "auto",
            "tailscaleUrl": "",
            "tunnelUrl": "",
        }
        with self._lock:
            if not self.path.exists():
                return defaults
            try:
                loaded = json.loads(self.path.read_text(encoding="utf-8"))
                if isinstance(loaded, dict):
                    defaults.update(loaded)
            except (OSError, json.JSONDecodeError):
                pass
        return defaults

    def save(self, updates: dict[str, Any]) -> dict[str, Any]:
        with self._lock:
            current = {}
            if self.path.exists():
                try:
                    loaded = json.loads(self.path.read_text(encoding="utf-8"))
                    if isinstance(loaded, dict):
                        current = loaded
                except (OSError, json.JSONDecodeError):
                    pass
            current.update(updates)
            self.path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
            try:
                self.path.parent.chmod(0o700)
            except OSError:
                pass
            fd, tmp_name = tempfile.mkstemp(prefix=".code-config-", dir=str(self.path.parent))
            try:
                with os.fdopen(fd, "w", encoding="utf-8") as handle:
                    handle.write(json.dumps(current, ensure_ascii=False, indent=2) + "\n")
                os.chmod(tmp_name, 0o600)
                os.replace(tmp_name, self.path)
            except BaseException:
                try:
                    os.unlink(tmp_name)
                except OSError:
                    pass
                raise
        return self.load()

    def bind_host(self) -> str:
        env_host = os.environ.get("TOKENBOARD_HOST", "").strip()
        if env_host:
            return env_host
        cfg = self.load()
        return "0.0.0.0" if cfg.get("lanEnabled") else "127.0.0.1"


class _SessionStreamState:
    def __init__(self) -> None:
        self.seq: int = 0
        self.events: deque[dict[str, Any]] = deque(maxlen=1000)
        self.subscribers: dict[str, tuple[str, queue.Queue[dict[str, Any]]]] = {}


class SessionHub:
    """Multi-subscriber Level-B synchronization hub with replay buffer and file watcher."""

    def __init__(self, adapter: CodeAdapter) -> None:
        self._adapter = adapter
        self._lock = threading.Lock()
        self._streams: dict[str, _SessionStreamState] = {}
        self._watched_fps: dict[str, tuple[int, int]] = {}
        self._stop_event = threading.Event()
        self._watcher_thread = threading.Thread(
            target=self._watch_loop, name="code-session-hub-watch", daemon=True
        )
        self._watcher_thread.start()

    def close(self) -> None:
        self._stop_event.set()
        self._adapter.shutdown_all()

    def _state_for(self, session_id: str) -> _SessionStreamState:
        state = self._streams.get(session_id)
        if state is None:
            state = _SessionStreamState()
            self._streams[session_id] = state
        return state

    def latest_seq(self, session_id: str) -> int:
        with self._lock:
            state = self._streams.get(session_id)
            return state.seq if state else 0

    def active_client_info(self, session_id: str) -> tuple[int, list[str]]:
        with self._lock:
            state = self._streams.get(session_id)
            if not state or not state.subscribers:
                return 0, []
            kinds = sorted({kind for kind, _ in state.subscribers.values()})
            return len(state.subscribers), kinds

    def emit(self, session_id: str, event_type: str, payload: dict[str, Any], source_client: str = "pi") -> dict[str, Any]:
        with self._lock:
            state = self._state_for(session_id)
            state.seq += 1
            envelope = {
                "seq": state.seq,
                "type": event_type,
                "sessionId": session_id,
                "sourceClient": source_client,
                "timestamp": _iso_now(),
                "data": payload,
            }
            state.events.append(envelope)
            subs = list(state.subscribers.values())
        for _, q in subs:
            try:
                q.put_nowait(envelope)
            except queue.Full:
                try:
                    q.get_nowait()
                except queue.Empty:
                    pass
                try:
                    q.put_nowait(envelope)
                except queue.Full:
                    pass
        return envelope

    def subscribe(
        self,
        session_id: str,
        *,
        after_seq: int = 0,
        client_kind: str = "ios",
    ) -> tuple[str, list[dict[str, Any]], queue.Queue[dict[str, Any]]]:
        sub_id = uuid.uuid4().hex[:12]
        sub_q: queue.Queue[dict[str, Any]] = queue.Queue(maxsize=512)
        normalized_kind = "cli" if client_kind == "cli" else "ios"
        with self._lock:
            state = self._state_for(session_id)
            backlog = [evt for evt in state.events if evt["seq"] > after_seq]
            state.subscribers[sub_id] = (normalized_kind, sub_q)
            count = len(state.subscribers)
            kinds = sorted({k for k, _ in state.subscribers.values()})
        self.emit(
            session_id,
            "clients_changed",
            {"activeClients": count, "clientKinds": kinds},
            normalized_kind,
        )
        return sub_id, backlog, sub_q

    def unsubscribe(self, session_id: str, sub_id: str) -> None:
        with self._lock:
            state = self._streams.get(session_id)
            if state is None:
                return
            removed = state.subscribers.pop(sub_id, None)
            if removed is None:
                return
            count = len(state.subscribers)
            kinds = sorted({k for k, _ in state.subscribers.values()})
            kind = removed[0]
        self.emit(
            session_id,
            "clients_changed",
            {"activeClients": count, "clientKinds": kinds},
            kind,
        )

    def _watch_loop(self) -> None:
        tick = 0
        while not self._stop_event.wait(1.5):
            tick += 1
            with self._lock:
                subscribed_ids = [
                    sid for sid, st in self._streams.items() if st.subscribers
                ]
                sub_counts = {
                    sid: len(st.subscribers) for sid, st in self._streams.items() if st.subscribers
                }

            for sid in subscribed_ids:
                if self._adapter.is_session_hot(sid):
                    continue
                path_str = self._adapter.get_session_file_path(sid)
                if not path_str:
                    continue
                try:
                    st = Path(path_str).stat()
                except OSError:
                    continue
                fp = (st.st_mtime_ns, st.st_size)
                prev = self._watched_fps.get(sid)
                if prev is None:
                    self._watched_fps[sid] = fp
                    continue
                if prev != fp:
                    self._watched_fps[sid] = fp
                    try:
                        detail = self._adapter.get_session_detail(sid)
                    except (OSError, RuntimeError, ValueError, KeyError):
                        continue
                    if detail:
                        self.emit(
                            sid,
                            "timeline_sync",
                            {
                                "session": detail["session"],
                                "timeline": detail["timeline"],
                            },
                            "external",
                        )

            if tick % 20 == 0:
                self._adapter.shutdown_idle(sub_counts)


class WorkspaceGitService:
    """Safe workspace listing and Git diff inspection."""

    def __init__(self, adapter: CodeAdapter) -> None:
        self._adapter = adapter
        self._git_summary_cache: dict[str, tuple[float, dict[str, Any]]] = {}
        self._lock = threading.Lock()

    def allowed_roots(self) -> list[Path]:
        roots = [HOME.resolve()]
        pi_dir = os.environ.get("TOKENBOARD_PI_SESSIONS_DIR", "").strip()
        if pi_dir:
            roots.append(Path(pi_dir).resolve().parent)
        test_root = os.environ.get("TOKENBOARD_ALLOWED_ROOT", "").strip()
        if test_root:
            roots.append(Path(test_root).resolve())
        return roots

    def is_path_allowed(self, target: Path) -> bool:
        try:
            resolved = target.resolve()
        except OSError:
            return False
        for root in self.allowed_roots():
            if resolved == root or root in resolved.parents:
                return True
        return False

    def cached_git_summary(self, cwd: str) -> dict[str, Any]:
        with self._lock:
            cached = self._git_summary_cache.get(cwd)
            return dict(cached[1]) if cached else {}

    def git_summary(self, cwd: str) -> dict[str, Any]:
        with self._lock:
            cached = self._git_summary_cache.get(cwd)
            if cached and time.monotonic() - cached[0] < 4.0:
                return dict(cached[1])
        info = self.git_status_and_diff(cwd, rel_path=None, include_diff=False)
        summary = {
            "isGitRepo": info["isGitRepo"],
            "branch": info["branch"],
            "added": info["totalAdded"],
            "removed": info["totalRemoved"],
            "changedFiles": len(info["files"]),
        }
        with self._lock:
            self._git_summary_cache[cwd] = (time.monotonic(), summary)
        return summary

    def list_workspaces(self, browse: str | None = None) -> dict[str, Any]:
        sessions = self._adapter.list_sessions()
        grouped: dict[str, dict[str, Any]] = {}
        for s in sessions:
            cwd = s.cwd
            item = grouped.get(cwd)
            if item is None:
                grouped[cwd] = {
                    "cwd": cwd,
                    "name": Path(cwd).name or cwd,
                    "sessionCount": 1,
                    "lastUpdatedAt": s.updated_at,
                    "gitBranch": s.git_branch,
                    "exists": os.path.isdir(cwd),
                }
            else:
                item["sessionCount"] += 1
                if s.updated_at > item["lastUpdatedAt"]:
                    item["lastUpdatedAt"] = s.updated_at

        recent = sorted(grouped.values(), key=lambda x: x["lastUpdatedAt"], reverse=True)[:24]
        for item in recent:
            cwd = item["cwd"]
            with self._lock:
                cached = self._git_summary_cache.get(cwd)
            if cached:
                item["gitBranch"] = cached[1].get("branch")
            elif not item["gitBranch"] and item["exists"] and self.is_path_allowed(Path(cwd)):
                branch = _safe_git(["symbolic-ref", "--quiet", "--short", "HEAD"], cwd, timeout=0.6)
                if branch is not None and branch.returncode == 0:
                    item["gitBranch"] = branch.stdout.strip() or None

        browse_path = Path(browse).expanduser() if browse and browse.strip() else HOME
        if not self.is_path_allowed(browse_path) or not browse_path.is_dir():
            browse_path = HOME
        resolved_browse = browse_path.resolve()
        children: list[dict[str, str]] = []
        try:
            for child in sorted(resolved_browse.iterdir(), key=lambda p: p.name.lower()):
                if not child.is_dir():
                    continue
                if child.name.startswith(".") or child.name in ("node_modules", "Library", "__pycache__"):
                    continue
                children.append({"name": child.name, "path": str(child)})
                if len(children) >= 80:
                    break
        except OSError:
            pass

        parent_path = str(resolved_browse.parent) if self.is_path_allowed(resolved_browse.parent) else None
        return {
            "recent": recent,
            "browse": {
                "path": str(resolved_browse),
                "parentPath": parent_path,
                "directories": children,
            },
        }

    def git_status_and_diff(
        self,
        cwd: str,
        *,
        rel_path: str | None = None,
        include_diff: bool = True,
    ) -> dict[str, Any]:
        if not cwd or not os.path.isdir(cwd) or not self.is_path_allowed(Path(cwd)):
            return {
                "isGitRepo": False,
                "branch": None,
                "totalAdded": 0,
                "totalRemoved": 0,
                "files": [],
                "selectedPath": None,
                "diffText": "",
            }

        inside = _safe_git(["rev-parse", "--is-inside-work-tree"], cwd)
        if inside is None or inside.returncode != 0 or inside.stdout.strip() != "true":
            return {
                "isGitRepo": False,
                "branch": None,
                "totalAdded": 0,
                "totalRemoved": 0,
                "files": [],
                "selectedPath": None,
                "diffText": "",
            }

        status_res = _safe_git(["-c", "core.quotepath=false", "status", "--porcelain=v1", "-b"], cwd)
        branch: str | None = None
        status_map: dict[str, str] = {}
        ordered_paths: list[str] = []
        if status_res and status_res.returncode == 0:
            for line in status_res.stdout.splitlines():
                if line.startswith("## "):
                    head_desc = line[3:].split("...")[0].strip()
                    if head_desc and not head_desc.startswith("HEAD "):
                        branch = head_desc.replace("No commits yet on ", "")
                    continue
                if len(line) < 4:
                    continue
                code = line[:2].strip() or "M"
                path_part = line[3:].strip()
                if " -> " in path_part:
                    path_part = path_part.split(" -> ", 1)[1].strip()
                path_part = path_part.strip('"')
                if path_part:
                    status_map[path_part] = code
                    ordered_paths.append(path_part)

        numstat_res = _safe_git(["-c", "core.quotepath=false", "diff", "--numstat", "HEAD"], cwd)
        if numstat_res is None or numstat_res.returncode != 0:
            numstat_res = _safe_git(["-c", "core.quotepath=false", "diff", "--numstat"], cwd)
        counts: dict[str, tuple[int, int]] = {}
        if numstat_res and numstat_res.returncode == 0:
            for line in numstat_res.stdout.splitlines():
                cols = line.split("\t")
                if len(cols) >= 3:
                    added = int(cols[0]) if cols[0].isdigit() else 0
                    removed = int(cols[1]) if cols[1].isdigit() else 0
                    p = cols[2].strip()
                    counts[p] = (added, removed)
                    if p not in status_map:
                        status_map[p] = "M"
                        ordered_paths.append(p)

        files: list[dict[str, Any]] = []
        total_added = 0
        total_removed = 0
        cwd_resolved = Path(cwd).resolve()
        for p in ordered_paths:
            add_n, rem_n = counts.get(p, (0, 0))
            st_code = status_map.get(p, "M")
            if st_code == "??" and add_n == 0:
                fpath = (cwd_resolved / p)
                try:
                    resolved = fpath.resolve()
                    if cwd_resolved in resolved.parents and not fpath.is_symlink() and resolved.is_file() and resolved.stat().st_size < MAX_DIFF_BYTES:
                        add_n = len(resolved.read_text(encoding="utf-8", errors="replace").splitlines())
                except OSError:
                    pass
            total_added += add_n
            total_removed += rem_n
            files.append({"path": p, "status": st_code, "added": add_n, "removed": rem_n})

        diff_text = ""
        selected_path: str | None = None
        if include_diff and files:
            candidate = rel_path if (rel_path and rel_path in status_map) else files[0]["path"]
            selected_path = candidate
            target_file = (Path(cwd) / candidate).resolve()
            cwd_resolved = Path(cwd).resolve()
            if cwd_resolved in target_file.parents or target_file == cwd_resolved:
                if status_map.get(candidate) == "??":
                    if target_file.is_file():
                        raw = target_file.read_bytes()[:65536].decode("utf-8", errors="replace")
                        plus_lines = "\n".join(f"+{ln}" for ln in raw.splitlines())
                        diff_text = f"--- /dev/null\n+++ b/{candidate}\n@@ -0,0 +1,{len(raw.splitlines())} @@\n{plus_lines}"
                else:
                    d_res = _safe_git(["diff", "HEAD", "--", candidate], cwd, timeout=5.0)
                    if d_res is None or d_res.returncode != 0:
                        d_res = _safe_git(["diff", "--", candidate], cwd, timeout=5.0)
                    if d_res and d_res.returncode == 0:
                        diff_text = d_res.stdout
                raw_bytes = diff_text.encode("utf-8", errors="replace")
                if len(raw_bytes) > MAX_DIFF_BYTES:
                    diff_text = raw_bytes[:MAX_DIFF_BYTES].decode("utf-8", errors="ignore") + "\n... (Diff 超过 128 KB 已截断)"

        return {
            "isGitRepo": True,
            "branch": branch,
            "totalAdded": total_added,
            "totalRemoved": total_removed,
            "files": files,
            "selectedPath": selected_path,
            "diffText": diff_text,
        }


class CodeAdapters:
    def __init__(self, pi, others):
        self.pi = pi
        self.engines = {"pi": pi, **others}

    def for_session(self, session_id):
        if ":" not in session_id:
            return self.pi
        engine = session_id.split(":", 1)[0]
        if engine not in self.engines:
            raise KeyError("未知的会话引擎。")
        return self.engines[engine]

    def list_sessions(self, *, engine=None, cwd_filter=None, query=None, unavailable=None, force=False):
        def list_for(adapter):
            options = {"force": True} if force and isinstance(adapter, NativeCodeAdapter) else {}
            return adapter.list_sessions(cwd_filter=cwd_filter, query=query, **options)

        if engine and engine != "all":
            adapter = self.engines.get(engine)
            return list_for(adapter) if adapter else []
        with ThreadPoolExecutor(max_workers=len(self.engines)) as pool:
            tasks = [(key, pool.submit(list_for, adapter)) for key, adapter in self.engines.items()]
            results = []
            for key, task in tasks:
                try:
                    results.extend(task.result())
                except (OSError, RuntimeError, ValueError, KeyError) as exc:
                    if unavailable is not None:
                        unavailable.append(key)
                    elif key == "pi":
                        raise
                    print(f"Code {key} 会话列表暂不可用：{type(exc).__name__}", file=sys.stderr)
        return sorted(results, key=lambda row: row.updated_at, reverse=True)

    def get_session_file_path(self, session_id):
        return self.for_session(session_id).get_session_file_path(session_id)

    def get_session_detail(self, session_id):
        return self.for_session(session_id).get_session_detail(session_id)

    def is_session_hot(self, session_id):
        return self.for_session(session_id).is_session_hot(session_id)

    def shutdown_idle(self, counts):
        for adapter in self.engines.values():
            adapter.shutdown_idle(counts)

    def shutdown_all(self):
        for adapter in self.engines.values():
            adapter.shutdown_all()


class CodeService:
    """Facade combining Code adapters, Level-B SessionHub, Git/Workspace inspector, and daemon config."""

    def __init__(
        self,
        *,
        pi_adapter: PiAdapter | None = None,
        config_store: CodeConfigStore | None = None,
        native_adapters: dict | None = None,
    ) -> None:
        self.pi = pi_adapter or PiAdapter()
        self.config = config_store or CodeConfigStore()
        self.adapters = CodeAdapters(self.pi, native_adapters if native_adapters is not None else {
            engine: NativeCodeAdapter(engine) for engine in ENGINE_COMMANDS
        })
        self.hub = SessionHub(self.adapters)
        self.git = WorkspaceGitService(self.adapters)
        self._session_management_lock = threading.Lock()

    def close(self) -> None:
        self.hub.close()

    def get_status(self) -> dict[str, Any]:
        cfg = self.config.load()
        engines = [adapter.detect().to_dict() for adapter in self.adapters.engines.values()]
        sessions = self.adapters.list_sessions()
        running_count = sum(1 for s in sessions if s.running)
        approval_count = sum(1 for s in sessions if s.awaiting_approval)
        ts_info = detect_tailscale_info(int(cfg.get("port") or 8766))
        return {
            "ok": any(engine["ready"] for engine in engines),
            "deviceName": cfg.get("deviceName") or socket.gethostname().split(".")[0],
            "lanIp": detect_lan_ipv4(),
            "tailscale": ts_info,
            "engines": engines,
            "runningSessions": running_count,
            "pendingApprovals": approval_count,
        }

    def list_workspaces(self, browse: str | None = None) -> dict[str, Any]:
        return self.git.list_workspaces(browse=browse)

    def list_models(self, *, force: bool = False, engine: str = "pi") -> dict[str, Any]:
        adapter = self.adapters.engines.get(engine)
        return {"models": adapter.list_models(force=force) if adapter else []}

    def has_session(self, session_id: str) -> bool:
        adapter = self.adapters.for_session(session_id)
        if adapter is self.pi:
            return adapter.get_session_file_path(session_id) is not None
        return adapter.has_session(session_id)

    def get_session_resources(self, session_id: str) -> dict[str, Any] | None:
        if not self.has_session(session_id):
            return None
        res = self.adapters.for_session(session_id).fetch_commands_and_models(session_id, emit=self.hub.emit)
        return {
            "commands": res.get("commands", []),
            "models": res.get("models", []),
            "state": res.get("state", {}),
        }

    def list_sessions(
        self,
        *,
        engine: str | None = None,
        cwd_filter: str | None = None,
        query: str | None = None,
        include_archived: bool = False,
        force: bool = False,
    ) -> dict[str, Any]:
        unavailable = []
        raw = self.adapters.list_sessions(
            engine=engine, cwd_filter=cwd_filter, query=query, unavailable=unavailable, force=force,
        )
        git_cache: dict[str, dict[str, Any]] = {}
        out: list[dict[str, Any]] = []
        config = self.config.load()
        archived = set(config.get("archivedSessionIDs", []))
        titles = config.get("codeSessionTitles", {})
        for s in raw:
            s.title = titles.get(s.id, s.title)
            is_archived = s.id in archived
            if is_archived and not include_archived:
                continue
            cnt, kinds = self.hub.active_client_info(s.id)
            s.active_clients = cnt
            s.client_kinds = kinds
            if s.cwd not in git_cache:
                git_cache[s.cwd] = self.git.cached_git_summary(s.cwd)
            g = git_cache[s.cwd]
            s.git_branch = g.get("branch") or s.git_branch
            if g.get("isGitRepo") and (g.get("added", 0) > 0 or g.get("removed", 0) > 0):
                s.git_added = g["added"]
                s.git_removed = g["removed"]
            out.append({**s.to_dict(), "archived": is_archived})
        return {"sessions": out, "unavailableEngines": unavailable}

    def manage_session(self, session_id: str, action: str) -> dict[str, Any]:
        if action not in ("archive", "restore", "trash"):
            raise ValueError("未知的会话操作。")
        with self._session_management_lock:
            adapter = self.adapters.for_session(session_id)
            if not self.has_session(session_id):
                raise KeyError("未找到会话。")
            clients, _ = self.hub.active_client_info(session_id)
            live = adapter.get_live_session_state(session_id) or {}
            if action != "restore" and (clients or live.get("running") or live.get("pendingApprovals")):
                raise ValueError("请先关闭正在使用的会话，并处理待审批操作。")
            if action == "trash":
                if adapter is not self.pi:
                    raise ValueError("此 CLI 的原生会话删除尚未接入，可在列表中归档。")
                self.pi.trash_session(session_id)
                return {"ok": True}
            archived = set(self.config.load().get("archivedSessionIDs", []))
            if action == "archive":
                archived.add(session_id)
            else:
                archived.discard(session_id)
            self.config.save({"archivedSessionIDs": sorted(archived)})
            return {"ok": True}

    def get_session_detail(self, session_id: str, *, with_resources: bool = False, with_git: bool = True) -> dict[str, Any] | None:
        adapter = self.adapters.for_session(session_id)
        detail = adapter.get_session_detail(session_id)
        if detail is None:
            return None
        title = self.config.load().get("codeSessionTitles", {}).get(session_id)
        if title:
            detail["session"]["title"] = title
        if with_resources:
            try:
                res = adapter.fetch_commands_and_models(session_id, emit=self.hub.emit)
                detail["commands"] = res.get("commands", [])
                detail["models"] = res.get("models", [])
            except Exception:
                pass
        cnt, kinds = self.hub.active_client_info(session_id)
        detail["session"]["activeClients"] = cnt
        detail["session"]["clientKinds"] = kinds
        cwd = detail["session"].get("cwd") or ""
        g = self.git.git_summary(cwd) if with_git else self.git.cached_git_summary(cwd)
        if g:
            detail["session"]["gitBranch"] = g.get("branch") or detail["session"].get("gitBranch")
        detail["latestSeq"] = self.hub.latest_seq(session_id)
        detail["git"] = g or None
        return detail

    def create_session(
        self,
        *,
        cwd: str,
        engine: str = "pi",
        model: str | None = None,
        thinking_level: str | None = None,
        title: str | None = None,
        prompt: str | None = None,
        source_client: str = "ios",
        with_git: bool = True,
    ) -> dict[str, Any]:
        adapter = self.adapters.engines.get(engine)
        if adapter is None:
            raise ValueError("未知的 CLI 引擎。")
        if not self.git.is_path_allowed(Path(cwd)) or not Path(cwd).is_dir():
            raise ValueError("工作目录不存在或不在可访问范围。")
        detail = adapter.create_session(
            cwd=cwd,
            model=model,
            thinking_level=thinking_level,
            title=title,
            prompt=prompt,
            source_client=source_client,
            emit=self.hub.emit,
        )
        sid = detail["session"]["id"]
        if engine in ("antigravity", "grok") and title and title.strip():
            self._save_native_title(sid, detail["session"]["title"])
        detail["latestSeq"] = self.hub.latest_seq(sid)
        workspace = detail["session"]["cwd"]
        detail["git"] = (self.git.git_summary(workspace) if with_git else self.git.cached_git_summary(workspace)) or None
        return detail

    def send_message(
        self,
        session_id: str,
        *,
        text: str,
        mode: str = "prompt",
        source_client: str = "ios",
        attachments: list[dict[str, Any]] | None = None,
    ) -> dict[str, Any]:
        result = self.adapters.for_session(session_id).send_message(
            session_id,
            text=text,
            mode=mode,
            source_client=source_client,
            emit=self.hub.emit,
            attachments=attachments,
        )
        result["latestSeq"] = self.hub.latest_seq(session_id)
        return result

    def abort(self, session_id: str, *, source_client: str = "ios") -> dict[str, Any]:
        stopped = self.adapters.for_session(session_id).abort(session_id, source_client=source_client, emit=self.hub.emit)
        return {"ok": stopped, "latestSeq": self.hub.latest_seq(session_id)}

    def respond_approval(
        self,
        session_id: str,
        request_id: str,
        *,
        decision: dict[str, Any],
        source_client: str = "ios",
    ) -> dict[str, Any]:
        req = self.adapters.for_session(session_id).respond_approval(
            session_id,
            request_id,
            decision=decision,
            source_client=source_client,
            emit=self.hub.emit,
        )
        return {"ok": True, "requestId": req["id"], "latestSeq": self.hub.latest_seq(session_id)}

    def update_config(
        self,
        session_id: str,
        *,
        model: str | None = None,
        thinking_level: str | None = None,
        title: str | None = None,
        source_client: str = "ios",
    ) -> dict[str, Any]:
        res = self.adapters.for_session(session_id).update_config(
            session_id,
            model=model,
            thinking_level=thinking_level,
            title=title,
            source_client=source_client,
            emit=self.hub.emit,
        )
        if session_id.startswith(("antigravity:", "grok:")) and res.get("title"):
            self._save_native_title(session_id, res["title"])
        res["latestSeq"] = self.hub.latest_seq(session_id)
        return res

    def _save_native_title(self, session_id, title):
        with self._session_management_lock:
            titles = dict(self.config.load().get("codeSessionTitles", {}))
            titles[session_id] = title
            self.config.save({"codeSessionTitles": titles})

    def get_session_diff(self, session_id: str, *, rel_path: str | None = None) -> dict[str, Any] | None:
        detail = self.adapters.get_session_detail(session_id)
        if detail is None:
            return None
        cwd = detail["session"].get("cwd") or ""
        return self.git.git_status_and_diff(cwd, rel_path=rel_path, include_diff=True)
