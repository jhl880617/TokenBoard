#!/usr/bin/env python3
"""Authenticated loopback JSON service for TokenBoard's iPhone client."""
from __future__ import annotations

from concurrent.futures import Future
import base64
import binascii
import gzip
import hashlib
import hmac
import json
import math
import mimetypes
import os
import re
import secrets
import shutil
import sqlite3
import subprocess
import tempfile
import threading
import time
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import queue
from urllib.error import HTTPError
from urllib.parse import parse_qs, unquote, urlsplit
from urllib.request import HTTPRedirectHandler, Request, build_opener

if __package__:
    from .balance_sources import BalanceSourceStore, probe_source
    from . import chat_service
    from .daemon_config import DaemonConfigStore
    from .source_refresh import Source, SourceCache
    from . import t3_pairing
else:
    from balance_sources import BalanceSourceStore, probe_source
    import chat_service
    from daemon_config import DaemonConfigStore
    from source_refresh import Source, SourceCache
    import t3_pairing

HOME = Path.home()
CONF = Path(os.environ.get("TOKENBOARD_CONFIG_DIR", HOME / ".config/tokenboard"))
KIRO_CLI = str(HOME / ".local/bin/kiro-cli")


def _finite(value):
    return isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value)


def _has_balance_value(item):
    return item.get("remainingAmount") is not None or item.get("observedAt") is not None


def _balances_snapshot(snapshot):
    """余额请求只裁剪响应，与小组件和完整快照共用采集、缓存与补拉。"""
    result = {key: snapshot[key] for key in ("generatedAt", "isDemo", "isStale", "balances", "matchKeys")
              if key in snapshot}
    result.update(accounts=[], usage=[])
    for field in ("staleSources", "refreshingSources"):
        sources = [key for key in snapshot.get(field, []) if key == "snapshot" or key.startswith("balance:")]
        if sources:
            result[field] = sources
    return result


def widget_snapshot(snapshot):
    """Project the authenticated dashboard into the small-widget data contract."""
    accounts = []
    for account in snapshot.get("accounts", []):
        windows = []
        for window in account.get("windows", []):
            remaining = window.get("remaining")
            windows.append({
                "id": window.get("id"), "kind": window.get("kind", "quota"),
                "title": window.get("title"),
                "remaining": remaining if _finite(remaining) and 0 <= remaining <= 1 else None,
                "resetAt": window.get("resetAt"),
            })
        entry = {"id": account.get("id"), "name": account.get("name"),
                 "plan": account.get("plan"), "observedAt": account.get("observedAt"),
                 "windows": windows}
        if account.get("statusCode"):
            entry["statusCode"] = account.get("statusCode")
        if account.get("statusMessage"):
            entry["statusMessage"] = account.get("statusMessage")
        accounts.append(entry)
    balances = []
    for balance in snapshot.get("balances", []):
        remaining, total = balance.get("remainingAmount"), balance.get("totalAmount")
        has_total = (_finite(remaining) and _finite(total) and total > 0 and 0 <= remaining <= total)
        balances.append({"id": balance.get("id"), "name": balance.get("name"),
                         "plan": balance.get("plan"), "value": balance.get("value"),
                         "unit": balance.get("unit"), "caption": balance.get("caption"),
                         "remainingAmount": remaining if has_total else None,
                         "totalAmount": total if has_total else None,
                         "observedAt": balance.get("observedAt"), "expiresAt": balance.get("expiresAt")})
    return {"version": 1, "generatedAt": snapshot.get("generatedAt"),
            "isStale": bool(snapshot.get("isStale", False)), "accounts": accounts, "balances": balances}


class _Refresh:
    def __init__(self, force):
        self.force = force
        self.first = Future()
        self.complete = Future()


class SnapshotSource:
    def __init__(self, reader=None, config_dir=CONF, points=None, claude_reader=None, extra_readers=()):
        self.reader, self.config_dir = reader, Path(config_dir)
        self.source_store = BalanceSourceStore(self.config_dir)
        self._lock = threading.Lock()
        self._collect_lock = threading.Lock()
        self._sources = SourceCache()
        self._active = None
        self._queued = None
        self._published = None
        self._last = None
        self._last_at = 0
        self._retry_at = 0

    def read_cached(self, *, force=False):
        return self._request(force, partial=True)

    def read_partial(self, *, force=False):
        return self._request(force, partial=True, follow=True)

    def read_settled(self, *, max_age=30):
        with self._lock:
            flight = self._queued or self._active
            if flight is None and self._published is not None and self._last_at:
                if time.monotonic() - self._last_at < max_age:
                    return self._published
        return flight.complete.result() if flight is not None else self.read()

    def read(self, *, force=False):
        return self._request(force, partial=False)

    def _balance_jobs(self):
        jobs = {}
        for name, fetch in self.source_store.fetchers().items():
            jobs["balance:" + name] = Source(fetch, 300, 12, _has_balance_value)
        return jobs

    def _empty_snapshot(self, now):
        return {
            "generatedAt": now.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
            "isDemo": False,
            "accounts": [],
            "balances": [],
            "usage": [],
        }

    def read_balances_only(self, *, force=False):
        return _balances_snapshot(self.read(force=force))

    def _request(self, force, partial, follow=False):
        with self._lock:
            now = time.monotonic()
            if not force:
                if partial and self._published is not None and self._active is not None:
                    if follow and not self._published.get("refreshingSources"):
                        return {**self._published, "refreshingSources": ["snapshot"]}
                    return self._published
                if self._active is None and self._last is not None:
                    if now < self._retry_at:
                        return {**self._last, "isStale": True}
                    if now - self._last_at < (10 if partial else 3):
                        return self._last
            if self._active is None:
                self._active = _Refresh(force)
                threading.Thread(target=self._drive, name="tbcode-snapshot", daemon=True).start()
            elif force and not self._active.force and self._queued is None:
                self._queued = _Refresh(True)
            flight = self._queued or self._active
            if partial and not force and self._published is not None:
                return {**self._published, "refreshingSources": ["snapshot"]}
            result = flight.first if partial else flight.complete
        return result.result()

    def _drive(self):
        while True:
            with self._collect_lock:
                flight = self._active
                error = None
                try:
                    value = self._refresh(force=flight.force)
                except Exception as exc:
                    error = exc
                with self._lock:
                    if error is None:
                        self._last, self._last_at = value, time.monotonic()
                        self._retry_at = 0
                    elif self._last is not None:
                        self._retry_at = time.monotonic() + 3
                        value = {**self._last, "isStale": True}
                        error = None
                    self._published = value if error is None else None
                    self._active, self._queued = self._queued, None
                    for result in (flight.first, flight.complete):
                        if not result.done():
                            if error is None:
                                result.set_result(value)
                            else:
                                result.set_exception(error)
                    if self._active is None:
                        return

    def _publish_partial(self, value):
        with self._lock:
            if self._active is None:
                return
            self._published = value
            if not self._active.first.done():
                self._active.first.set_result(value)

    def invalidate_cache(self):
        self._invalidate("usage:")

    def invalidate_sources_cache(self):
        self._invalidate("balance:")

    def _invalidate(self, prefix):
        with self._collect_lock, self._lock:
            self._sources.invalidate(prefix)
            self._last = self._published = None
            self._last_at = self._retry_at = 0

    def sources_payload(self):
        return self.source_store.list_public()

    def probe_source_payload(self, body):
        return probe_source(body)

    def save_source_payload(self, body):
        result = self.source_store.upsert(body)
        self.invalidate_sources_cache()
        return result

    def delete_source_payload(self, source_id):
        result = self.source_store.delete(source_id)
        self.invalidate_sources_cache()
        return result

    def _jobs(self, now):
        return self._balance_jobs()

    def _refresh(self, *, force: bool = False):
        now = datetime.now(timezone.utc)
        jobs = self._jobs(now)
        for values, pending, stale in self._sources.collect(jobs, force=force):
            accounts, balances, match_keys = [], [], []
            for key, value in values.items():
                if value is None:
                    continue
                if key.startswith("quota:"):
                    account = dict(value)
                    if key in stale and account.get("windows"):
                        account.update(statusCode="upstream_stale", statusMessage="显示上次成功的额度")
                    accounts.append(account)
                elif key.startswith("balance:"):
                    balance = dict(value)
                    match_key = balance.pop("matchKey", None)
                    if match_key and match_key not in match_keys:
                        match_keys.append(match_key)
                    if key in stale and balance.get("observedAt"):
                        balance["caption"] = balance.get("caption", "") + " · 上次成功"
                    balances.append(balance)
            result = {
                "generatedAt": now.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
                "isDemo": False,
                "accounts": accounts,
                "balances": balances,
                "usage": [],
            }
            if match_keys:
                result["matchKeys"] = match_keys
            if stale:
                result["staleSources"] = stale
            if not pending:
                return result
            # App 只补拉一次。先返回失败占位会让下一笔可用余额一直等到最慢来源结束。
            if not accounts and not any(_has_balance_value(item) for item in balances):
                continue
            result["refreshingSources"] = pending
            self._publish_partial(result)
        return {**self._empty_snapshot(now), "refreshingSources": list(jobs)}

_FS_MAX_READ = 48 * 1024 * 1024
_FS_MAX_TEXT = 2 * 1024 * 1024
_FS_MAX_ENTRIES = 500
_FS_BLOCKED = (".ssh", ".aws", ".gnupg", ".netrc", ".config/tokenboard", "Library/Keychains", "Library/Cookies")


def _fs_roots():
    roots = []
    for raw in (Path.home(), Path("/tmp"), Path("/Volumes")):
        try:
            roots.append(raw.resolve())
        except OSError:
            continue
    return roots


def _fs_blocked(path):
    try:
        rel = path.relative_to(Path.home().resolve()).as_posix()
    except (ValueError, OSError):
        return False
    return any(rel == item or rel.startswith(item + "/") for item in _FS_BLOCKED)


def _fs_resolve(raw):
    if not isinstance(raw, str) or not raw.strip():
        return None, "缺少路径"
    try:
        path = Path(os.path.expanduser(raw.strip())).resolve()
    except (OSError, RuntimeError):
        return None, "路径无效"
    if not any(path == root or root in path.parents for root in _fs_roots()):
        return None, "只允许访问本机家目录、/tmp 与 /Volumes"
    if _fs_blocked(path):
        return None, "该目录不允许访问"
    return path, None


def fs_list_payload(raw_path):
    path, error = _fs_resolve(raw_path)
    if path is None:
        return None, error
    if not path.exists():
        return None, "路径不存在：" + str(path)
    if path.is_file():
        path = path.parent
    entries = []
    try:
        children = sorted(path.iterdir(), key=lambda item: (not item.is_dir(), item.name.lower()))
    except OSError as exc:
        return None, "无法读取目录：" + str(exc)
    for child in children[:_FS_MAX_ENTRIES]:
        try:
            is_dir = child.is_dir()
            size = 0 if is_dir else child.stat().st_size
        except OSError:
            continue
        entries.append({"name": child.name, "path": str(child), "isDir": is_dir, "size": size})
    parent = None if path.parent == path else str(path.parent)
    return {"path": str(path), "parent": parent, "entries": entries}, None


def fs_read_payload(raw_path):
    path, error = _fs_resolve(raw_path)
    if path is None:
        return None, error
    if not path.exists():
        return None, "路径不存在：" + str(path)
    if path.is_dir():
        return fs_list_payload(str(path))
    try:
        st = path.stat()
        size = st.st_size
    except OSError as exc:
        return None, "无法读取文件：" + str(exc)
    if size > _FS_MAX_READ:
        return None, "文件太大（%.1f MB），上限 48 MB" % (size / 1048576.0)
    try:
        data = path.read_bytes()
    except OSError as exc:
        return None, "无法读取文件：" + str(exc)
    mime = mimetypes.guess_type(path.name)[0] or "application/octet-stream"
    suffix = path.suffix.lower()
    etag = 'W/"%d-%d"' % (size, st.st_mtime_ns)
    payload = {"path": str(path), "name": path.name, "size": size, "mime": mime, "etag": etag}
    if mime == "image/svg+xml" or suffix == ".svg":
        payload["kind"] = "svg"
        payload["mime"] = "image/svg+xml"
        payload["text"] = data[:_FS_MAX_TEXT].decode("utf-8", "replace")
        return payload, None
    if mime == "application/pdf" or suffix == ".pdf":
        payload["kind"] = "pdf"
        payload["mime"] = "application/pdf"
        payload["base64"] = base64.b64encode(data).decode("ascii")
        return payload, None
    if mime.startswith("image/"):
        payload["kind"] = "image"
        payload["base64"] = base64.b64encode(data).decode("ascii")
        return payload, None
    if mime.startswith("text/") or mime in ("application/json", "application/xml") or suffix in (
        ".swift", ".py", ".md", ".markdown", ".mdx", ".txt", ".log", ".json", ".yml", ".yaml", ".toml", ".sh",
        ".ts", ".js", ".tsx", ".jsx", ".html", ".css", ".sql", ".plist", ".entitlements", ".csv", ".ini", ".conf",
        ".xml",
    ):
        payload["kind"] = "text"
        payload["text"] = data[:_FS_MAX_TEXT].decode("utf-8", "replace")
        return payload, None
    payload["kind"] = "binary"
    return payload, None


def fs_file_etag(raw_path):
    path, error = _fs_resolve(raw_path)
    if path is None or not path.exists() or path.is_dir():
        return None
    try:
        st = path.stat()
        return 'W/"%d-%d"' % (st.st_size, st.st_mtime_ns)
    except OSError:
        return None


_FS_MAX_STREAM = 512 * 1024 * 1024
_VIDEO_EXTS = {".mp4", ".mov", ".m4v", ".webm", ".mkv"}
_VIDEO_PREVIEW_THRESHOLD = 2 * 1024 * 1024
_VIDEO_PREVIEW_DIR = Path("/tmp/tokenboard-video-preview")
_VIDEO_PREVIEW_GUARD = threading.Lock()
_VIDEO_PREVIEW_LOCKS: dict[str, threading.Lock] = {}


def _guess_mime(path: Path) -> str:
    mime = mimetypes.guess_type(path.name)[0] or "application/octet-stream"
    suffix = path.suffix.lower()
    if suffix == ".svg":
        return "image/svg+xml"
    if suffix == ".pdf":
        return "application/pdf"
    if suffix in (".md", ".markdown", ".mdx"):
        return "text/markdown; charset=utf-8"
    if suffix == ".mkv":
        return "video/x-matroska"
    if mime.startswith("text/") and "charset=" not in mime:
        return mime + "; charset=utf-8"
    return mime


def _find_ffmpeg() -> str | None:
    for candidate in ("/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"):
        if os.path.isfile(candidate) and os.access(candidate, os.X_OK):
            return candidate
    return shutil.which("ffmpeg")


def _prune_preview_cache(max_files: int = 24, keep: int = 16) -> None:
    try:
        items = [p for p in _VIDEO_PREVIEW_DIR.iterdir() if p.is_file() and p.suffix == ".mp4"]
        if len(items) <= max_files:
            return
        items.sort(key=lambda p: p.stat().st_mtime, reverse=True)
        for old in items[keep:]:
            try:
                old.unlink()
            except OSError:
                pass
    except OSError:
        pass


def _ensure_video_preview(path: Path, st) -> Path | None:
    ffmpeg = _find_ffmpeg()
    if not ffmpeg:
        return None
    key_src = f"{path}|{st.st_size}|{st.st_mtime_ns}".encode("utf-8")
    key = hashlib.sha256(key_src).hexdigest()[:20]
    with _VIDEO_PREVIEW_GUARD:
        lock = _VIDEO_PREVIEW_LOCKS.setdefault(key, threading.Lock())
    with lock:
        _VIDEO_PREVIEW_DIR.mkdir(parents=True, exist_ok=True)
        target = _VIDEO_PREVIEW_DIR / f"{key}.mp4"
        if target.is_file() and target.stat().st_size > 0:
            try:
                os.utime(target, None)
            except OSError:
                pass
            return target
        tmp = _VIDEO_PREVIEW_DIR / f"{key}.{os.getpid()}.tmp.mp4"
        commands = [
            [
                ffmpeg, "-y", "-v", "error", "-i", str(path),
                "-vf", "scale='min(720,iw)':-2",
                "-c:v", "h264_videotoolbox", "-b:v", "1000k", "-maxrate", "1400k", "-bufsize", "2000k",
                "-pix_fmt", "yuv420p",
                "-c:a", "aac", "-b:a", "64k",
                "-movflags", "+faststart",
                str(tmp),
            ],
            [
                ffmpeg, "-y", "-v", "error", "-i", str(path),
                "-vf", "scale='min(720,iw)':-2",
                "-c:v", "libx264", "-preset", "veryfast", "-crf", "28",
                "-pix_fmt", "yuv420p",
                "-c:a", "aac", "-b:a", "64k",
                "-movflags", "+faststart",
                str(tmp),
            ],
        ]
        for cmd in commands:
            try:
                proc = subprocess.run(cmd, capture_output=True, timeout=60, check=False)
                if proc.returncode == 0 and tmp.is_file() and tmp.stat().st_size > 0:
                    os.replace(tmp, target)
                    _prune_preview_cache()
                    return target
            except (subprocess.TimeoutExpired, OSError):
                pass
            finally:
                if tmp.exists():
                    try:
                        tmp.unlink()
                    except OSError:
                        pass
        return None


def _parse_byte_range(header: str | None, total_size: int) -> tuple[int, int] | None | str:
    """Return None if no Range header, (start, end) inclusive if valid, or 'invalid' for 416."""
    if not header:
        return None
    raw = header.strip()
    if not raw.lower().startswith("bytes="):
        return "invalid"
    spec = raw[6:].split(",", 1)[0].strip()
    if "-" not in spec:
        return "invalid"
    start_s, end_s = spec.split("-", 1)
    start_s, end_s = start_s.strip(), end_s.strip()
    if total_size <= 0:
        return "invalid"
    try:
        if not start_s:
            length = int(end_s)
            if length <= 0:
                return "invalid"
            start = max(0, total_size - length)
            end = total_size - 1
        else:
            start = int(start_s)
            end = int(end_s) if end_s else total_size - 1
    except ValueError:
        return "invalid"
    if start < 0 or start >= total_size or end < start:
        return "invalid"
    end = min(end, total_size - 1)
    return start, end


def fs_raw_file_info(raw_path, *, preview: bool = False):
    path, error = _fs_resolve(raw_path)
    if path is None:
        return None, error
    if not path.exists():
        return None, "路径不存在：" + str(path)
    if path.is_dir():
        return {"isDir": True, "path": str(path)}, None
    try:
        st = path.stat()
        original_size = st.st_size
    except OSError as exc:
        return None, "无法读取文件：" + str(exc)
    if original_size > _FS_MAX_STREAM:
        return None, "文件太大（%.1f MB），上限 512 MB" % (original_size / 1048576.0)

    is_preview = False
    serve_path = path
    serve_size = original_size
    mime = _guess_mime(path)
    etag = 'W/"%d-%d"' % (original_size, st.st_mtime_ns)

    if preview and path.suffix.lower() in _VIDEO_EXTS and original_size > _VIDEO_PREVIEW_THRESHOLD:
        preview_path = _ensure_video_preview(path, st)
        if preview_path is not None:
            try:
                p_st = preview_path.stat()
                serve_path = preview_path
                serve_size = p_st.st_size
                mime = "video/mp4"
                is_preview = True
                etag = 'W/"p-%s-%d"' % (preview_path.stem, serve_size)
            except OSError:
                pass

    return {
        "isDir": False,
        "path": str(path),
        "servePath": serve_path,
        "name": path.name,
        "size": serve_size,
        "originalSize": original_size,
        "isPreview": is_preview,
        "mime": mime,
        "etag": etag,
    }, None


def fs_raw_file(raw_path):
    path, error = _fs_resolve(raw_path)
    if path is None:
        return None, error
    if not path.exists():
        return None, "路径不存在：" + str(path)
    if path.is_dir():
        return {"isDir": True, "path": str(path)}, None
    try:
        st = path.stat()
        size = st.st_size
    except OSError as exc:
        return None, "无法读取文件：" + str(exc)
    if size > _FS_MAX_READ:
        return None, "文件太大（%.1f MB），上限 48 MB" % (size / 1048576.0)
    try:
        data = path.read_bytes()
    except OSError as exc:
        return None, "无法读取文件：" + str(exc)
    mime = mimetypes.guess_type(path.name)[0] or "application/octet-stream"
    suffix = path.suffix.lower()
    if suffix == ".svg":
        mime = "image/svg+xml"
    elif suffix == ".pdf":
        mime = "application/pdf"
    elif suffix in (".md", ".markdown", ".mdx"):
        mime = "text/markdown; charset=utf-8"
    elif mime.startswith("text/") and "charset=" not in mime:
        mime = mime + "; charset=utf-8"
    etag = 'W/"%d-%d"' % (size, st.st_mtime_ns)
    return {
        "isDir": False,
        "path": str(path),
        "name": path.name,
        "size": size,
        "mime": mime,
        "etag": etag,
        "data": data,
    }, None


def _iso_utc(ts: float | int | None = None) -> str:
    if ts is None:
        dt = datetime.now(timezone.utc)
    else:
        dt = datetime.fromtimestamp(float(ts), tz=timezone.utc)
    return dt.strftime("%Y-%m-%dT%H:%M:%SZ")


def _find_easy_codex_binary() -> str | None:
    candidate = HOME / ".local/bin/easy-codex"
    if candidate.is_file() and os.access(candidate, os.X_OK):
        return str(candidate)
    found = shutil.which("easy-codex")
    return found


def _map_easy_codex_reports(reports: object, observed_at: str) -> tuple[list[dict], str | None]:
    """Map `easy-codex quota --json` reports into TokenBoard ProviderAccount dicts without exposing emails/tokens."""
    if not isinstance(reports, list):
        return [], "easy-codex 返回格式异常"
    if not reports:
        return [], "easy-codex 未检测到本机 Codex 或账号池账号"

    total = len(reports)
    accounts: list[dict] = []
    errors: list[str] = []

    for idx, rep in enumerate(reports):
        if not isinstance(rep, dict):
            continue
        raw_label = str(rep.get("label") or f"account-{idx + 1}").strip()
        is_primary = raw_label == "local-codex" or (total == 1 and idx == 0)
        if is_primary:
            account_id = "codex"
            account_name = "Codex"
            win_prefix = "codex"
        else:
            safe = raw_label.replace("%", "%25").replace("#", "%23")
            account_id = f"codex@{safe}"
            account_name = f"Codex · {raw_label}"
            win_prefix = f"codex-{safe}"

        plan_raw = rep.get("plan_type")
        plan = plan_raw.strip().capitalize() if isinstance(plan_raw, str) and plan_raw.strip() else ""

        windows: list[dict] = []
        raw_windows = rep.get("windows") if isinstance(rep.get("windows"), list) else []
        for w_idx, w in enumerate(raw_windows):
            if not isinstance(w, dict):
                continue
            rem_pct = w.get("remaining_percent")
            used_pct = w.get("used_percent")
            if _finite(rem_pct):
                remaining = max(0.0, min(1.0, float(rem_pct) / 100.0))
            elif _finite(used_pct):
                remaining = max(0.0, min(1.0, (100.0 - float(used_pct)) / 100.0))
            else:
                continue

            secs = w.get("window_seconds")
            label = str(w.get("label") or "").strip()
            if secs == 18000 or "5小时" in label:
                wid, kind, title = f"{win_prefix}-5h", "fiveHour", "Session"
            elif secs == 604800 or "7天" in label:
                wid, kind, title = f"{win_prefix}-weekly", "weekly", "Weekly"
            else:
                wid, kind, title = f"{win_prefix}-{w_idx}", "quota", (label or f"额度 {w_idx + 1}")

            reset_raw = w.get("reset_at")
            reset_at = _iso_utc(reset_raw) if _finite(reset_raw) and float(reset_raw) > 0 else None
            window_entry = {
                "id": wid,
                "kind": kind,
                "title": title,
                "remaining": round(remaining, 4),
                "resetDescription": "",
            }
            if reset_at:
                window_entry["resetAt"] = reset_at
            windows.append(window_entry)

        err = rep.get("error")
        err_text = str(err).strip() if isinstance(err, str) and err.strip() else None
        if err_text:
            errors.append(err_text)

        entry = {
            "id": account_id,
            "name": account_name,
            "plan": plan,
            "symbol": "terminal",
            "windows": windows,
            "observedAt": observed_at,
            "quotaSource": "gateway",
        }
        if err_text:
            entry["statusCode"] = "upstream_error"
            entry["statusMessage"] = err_text
        if windows or err_text:
            accounts.append(entry)

    readable = any(acc.get("windows") for acc in accounts)
    if readable:
        return accounts, None
    if errors:
        return accounts, errors[0]
    return [], "easy-codex 未返回可用的额度窗口"


class CodexLocalQuotaReader:
    """Thread-safe reader around local `easy-codex quota --json` with short cache & redaction."""

    def __init__(self, cache_ttl: float = 30.0, timeout: float = 15.0, runner=None, binary_finder=None):
        self._lock = threading.Lock()
        self._cache_ttl = cache_ttl
        self._timeout = timeout
        self._runner = runner
        self._binary_finder = binary_finder or _find_easy_codex_binary
        self._cached_payload: dict | None = None
        self._cached_at: float = 0.0
        self._last_ok_accounts: list[dict] = []
        self._last_ok_at: str | None = None

    def read(self, *, force: bool = False) -> dict:
        with self._lock:
            now_mono = time.monotonic()
            if not force and self._cached_payload is not None and (now_mono - self._cached_at) < self._cache_ttl:
                return self._cached_payload

            observed_at = _iso_utc()
            binary = self._binary_finder()
            if not binary:
                payload = {
                    "available": False,
                    "provider": "codex",
                    "source": "easy-codex",
                    "observedAt": self._last_ok_at or observed_at,
                    "accounts": self._last_ok_accounts,
                    "stale": bool(self._last_ok_accounts),
                    "error": "Mac 未检测到 easy-codex（~/.local/bin/easy-codex）",
                }
                self._cached_payload = payload
                self._cached_at = now_mono
                return payload

            try:
                if self._runner is not None:
                    raw = self._runner(binary)
                else:
                    proc = subprocess.run(
                        [binary, "quota", "--json"],
                        capture_output=True,
                        text=True,
                        timeout=self._timeout,
                        check=False,
                    )
                    if proc.returncode != 0:
                        detail = (proc.stderr or proc.stdout or "").strip().splitlines()
                        reason = detail[0][:160] if detail else f"退出码 {proc.returncode}"
                        raise RuntimeError(f"easy-codex 执行失败：{reason}")
                    raw = json.loads(proc.stdout)
            except subprocess.TimeoutExpired:
                payload = self._failure_payload(observed_at, "读取 easy-codex 额度超时")
                self._cached_payload = payload
                self._cached_at = now_mono
                return payload
            except json.JSONDecodeError:
                payload = self._failure_payload(observed_at, "easy-codex 额度输出解析失败")
                self._cached_payload = payload
                self._cached_at = now_mono
                return payload
            except Exception as exc:
                payload = self._failure_payload(observed_at, str(exc) or "读取 easy-codex 额度失败")
                self._cached_payload = payload
                self._cached_at = now_mono
                return payload

            accounts, error = _map_easy_codex_reports(raw, observed_at)
            if error is None and accounts:
                self._last_ok_accounts = accounts
                self._last_ok_at = observed_at
                payload = {
                    "available": True,
                    "provider": "codex",
                    "source": "easy-codex",
                    "observedAt": observed_at,
                    "accounts": accounts,
                    "stale": False,
                    "error": None,
                }
            else:
                payload = self._failure_payload(observed_at, error or "easy-codex 额度不可用")
            self._cached_payload = payload
            self._cached_at = now_mono
            return payload

    def _failure_payload(self, observed_at: str, error: str) -> dict:
        return {
            "available": False,
            "provider": "codex",
            "source": "easy-codex",
            "observedAt": self._last_ok_at or observed_at,
            "accounts": self._last_ok_accounts,
            "stale": bool(self._last_ok_accounts),
            "error": error,
        }


_CODEX_QUOTA_READER = CodexLocalQuotaReader()


def make_handler(source, secret, chat_store=None, codex_quota_reader=None):
    store_lock = threading.Lock()
    store_holder = [chat_store]
    chat_manager = chat_service.ChatRunManager()
    codex_reader = codex_quota_reader or _CODEX_QUOTA_READER

    def _chat_store():
        if store_holder[0] is not None:
            return store_holder[0]
        with store_lock:
            if store_holder[0] is None:
                fallback_dir = Path(tempfile.mkdtemp(prefix="tokenboard-chat-"))
                store_holder[0] = chat_service.ChatStore(fallback_dir / "chat_sessions.sqlite3")
            return store_holder[0]

    class Handler(BaseHTTPRequestHandler):
        timeout = 30

        def _authorized(self):
            auth = self.headers.get("Authorization", "")
            return hmac.compare_digest(auth.encode("utf-8"), ("Bearer " + secret).encode("utf-8"))

        @staticmethod
        def _chat_session_route(path):
            prefix = "/api/v1/chat/sessions/"
            if not path.startswith(prefix):
                return None, None
            rest = path[len(prefix):]
            if not rest:
                return None, None
            if "/" not in rest:
                return unquote(rest), None
            parts = [unquote(seg) for seg in rest.split("/") if seg]
            if len(parts) == 2:
                return parts[0], parts[1]
            return None, None

        @staticmethod
        def _chat_run_route(path):
            prefix = "/api/v1/chat/runs/"
            if not path.startswith(prefix):
                return None, None
            parts = [unquote(seg) for seg in path[len(prefix):].split("/") if seg]
            if len(parts) == 2:
                return parts[0], parts[1]
            return None, None

        @staticmethod
        def _chat_session_id(path):
            sid, sub = Handler._chat_session_route(path)
            return sid if sub is None else None

        def _send_json(self, status, payload, extra_headers=None):
            body = json.dumps(payload, ensure_ascii=False, allow_nan=False).encode("utf-8")
            self._send(status, body, extra_headers=extra_headers)

        def _content_length(self):
            try:
                length = int(self.headers.get("Content-Length") or 0)
            except (TypeError, ValueError):
                self._send(400, b'{"error":"bad length"}')
                return None
            if length < 0:
                self._send(400, b'{"error":"bad length"}')
                return None
            return length

        def _read_json_body(self, max_bytes=256 * 1024):
            length = self._content_length()
            if length is None:
                return None
            if length > max_bytes:
                self._send(413, b'{"error":"too large"}')
                return None
            raw = self.rfile.read(length) if length else b""
            try:
                body = json.loads(raw.decode("utf-8"))
            except (ValueError, UnicodeDecodeError):
                self._send(400, b'{"error":"bad json"}')
                return None
            if not isinstance(body, dict):
                self._send(400, b'{"error":"bad json"}')
                return None
            return body

        def _send_file_stream(self, info, *, head_only=False):
            total = int(info["size"])
            range_result = _parse_byte_range(self.headers.get("Range"), total)
            if range_result == "invalid":
                self.send_response(416)
                self.send_header("Content-Range", f"bytes */{total}")
                self.send_header("Accept-Ranges", "bytes")
                self.send_header("Cache-Control", "no-store, private")
                self.end_headers()
                return

            if range_result is None:
                status = 200
                start, end = 0, max(0, total - 1)
            else:
                status = 206
                start, end = range_result
            length = max(0, end - start + 1) if total > 0 else 0

            self.send_response(status)
            self.send_header("Content-Type", info["mime"])
            self.send_header("Accept-Ranges", "bytes")
            self.send_header("Content-Length", str(length))
            if status == 206:
                self.send_header("Content-Range", f"bytes {start}-{end}/{total}")
            self.send_header("ETag", info["etag"])
            self.send_header("X-TB-File-Path", base64.b64encode(info["path"].encode("utf-8")).decode("ascii"))
            self.send_header("X-TB-File-Name", base64.b64encode(info["name"].encode("utf-8")).decode("ascii"))
            self.send_header("X-TB-File-Size", str(total))
            self.send_header("X-TB-Original-Size", str(info["originalSize"]))
            self.send_header("X-TB-Preview", "1" if info.get("isPreview") else "0")
            self.send_header("Cache-Control", "no-store, private")
            self.end_headers()

            if head_only or length == 0:
                return
            try:
                with open(info["servePath"], "rb") as fp:
                    fp.seek(start)
                    remaining = length
                    while remaining > 0:
                        chunk = fp.read(min(65536, remaining))
                        if not chunk:
                            break
                        self.wfile.write(chunk)
                        remaining -= len(chunk)
            except (BrokenPipeError, ConnectionResetError):
                return

        def do_HEAD(self):
            parts = urlsplit(self.path)
            if parts.path != "/api/v1/fs/raw":
                return self._send(404, b"")
            if not self._authorized():
                return self._send(401, b"")
            qs = parse_qs(parts.query)
            target = (qs.get("path") or [""])[0]
            want_preview = (qs.get("preview") or [""])[0].strip().lower() in ("1", "true", "yes")
            info, error = fs_raw_file_info(target, preview=want_preview)
            if info is None or info.get("isDir"):
                return self._send(404, b"")
            return self._send_file_stream(info, head_only=True)

        def do_GET(self):
            parts = urlsplit(self.path)
            path = parts.path
            if path == "/healthz":
                return self._send(200, b'{"status":"ok"}')
            chat_sid, chat_sub = self._chat_session_route(path)
            chat_rid, chat_rsub = self._chat_run_route(path)
            is_chat_events = (chat_sid is not None and chat_sub == "events") or (chat_rid is not None and chat_rsub == "events")
            session_id = chat_sid if (chat_sid is not None and chat_sub is None) else None
            if path not in (
                "/api/v1/snapshot",
                "/api/v1/widget",
                "/api/v1/sources",
                "/api/v1/codex/quota",
                "/api/v1/t3/pairing",
                "/api/v1/t3/status",
                "/api/v1/chat/health",
                "/api/v1/chat/models",
                "/api/v1/chat/profile",
                "/api/v1/chat/sessions",
                "/api/v1/fs/list",
                "/api/v1/fs/read",
                "/api/v1/fs/raw",
            ) and session_id is None and not is_chat_events:
                return self._send(404, b"{}")
            if not self._authorized():
                return self._send(401, b"{}")
            if path == "/api/v1/sources":
                if hasattr(source, "sources_payload"):
                    return self._send_json(200, source.sources_payload())
                return self._send_json(200, {"sources": []})
            if path == "/api/v1/codex/quota":
                qs = parse_qs(parts.query)
                force_raw = (qs.get("force") or [""])[0].strip().lower()
                force = force_raw in ("1", "true", "yes")
                return self._send_json(200, codex_reader.read(force=force))
            if path in ("/api/v1/fs/list", "/api/v1/fs/read"):
                qs = parse_qs(parts.query)
                target = (qs.get("path") or [""])[0]
                if path.endswith("/read"):
                    etag = fs_file_etag(target)
                    inm = (self.headers.get("If-None-Match") or "").strip()
                    if etag and inm and inm == etag:
                        return self._send(304, b"", extra_headers={"ETag": etag})
                payload, error = fs_list_payload(target) if path.endswith("/list") else fs_read_payload(target)
                if payload is None:
                    return self._send_json(404, {"error": error or "路径不可用"})
                extra = {"ETag": payload["etag"]} if isinstance(payload, dict) and payload.get("etag") else None
                return self._send_json(200, payload, extra_headers=extra)
            if path == "/api/v1/fs/raw":
                qs = parse_qs(parts.query)
                target = (qs.get("path") or [""])[0]
                want_preview = (qs.get("preview") or [""])[0].strip().lower() in ("1", "true", "yes")
                info, error = fs_raw_file_info(target, preview=want_preview)
                if info is None:
                    return self._send_json(404, {"error": error or "路径不可用"})
                if info.get("isDir"):
                    listing, lerr = fs_list_payload(info["path"])
                    if listing is None:
                        return self._send_json(404, {"error": lerr or "无法读取目录"})
                    return self._send_json(200, listing, extra_headers={"X-TB-File-Kind": "dir"})
                inm = (self.headers.get("If-None-Match") or "").strip()
                if inm and not self.headers.get("Range") and inm == info["etag"]:
                    return self._send(304, b"", extra_headers={"ETag": info["etag"]})
                return self._send_file_stream(info, head_only=False)
            if path == "/api/v1/t3/pairing":
                return self._send_json(200, t3_pairing.pairing_payload())
            if path == "/api/v1/t3/status":
                return self._send_json(200, t3_pairing.status())
            if path == "/api/v1/chat/health":
                qs = parse_qs(parts.query)
                force_raw = (qs.get("force") or [""])[0].strip().lower()
                force = force_raw in ("1", "true", "yes")
                return self._send_json(200, chat_service.health_status(force=force))
            if path == "/api/v1/chat/models":
                qs = parse_qs(parts.query)
                force_raw = (qs.get("force") or [""])[0].strip().lower()
                force = force_raw in ("1", "true", "yes")
                return self._send_json(200, chat_service.available_models(force=force))
            if path == "/api/v1/chat/profile":
                return self._send_json(200, _chat_store().get_profile())
            if path == "/api/v1/chat/sessions":
                items = []
                for sess in _chat_store().list_sessions():
                    sess["isRunning"] = chat_manager.is_session_running(sess["id"])
                    items.append(sess)
                return self._send_json(200, {"sessions": items})
            if is_chat_events:
                qs = parse_qs(parts.query)
                try:
                    after_seq = int((qs.get("afterSeq") or ["0"])[0])
                except ValueError:
                    after_seq = 0
                return self._handle_chat_events(session_id=chat_sid, run_id=chat_rid, after_seq=after_seq)
            if session_id is not None:
                data = _chat_store().get_session(session_id)
                if data is None:
                    return self._send_json(404, {"error": "会话不存在", "canRetryFirstSubmission": True})
                active_run = chat_manager.active_run_info(session_id)
                if active_run is not None:
                    data["activeRun"] = active_run
                return self._send_json(200, data)
            try:
                qs = parse_qs(parts.query)
                force_raw = (qs.get("force") or [""])[0].strip().lower()
                force = force_raw in ("1", "true", "yes")
                partial = self.headers.get("X-TokenBoard-Partial")
                allows_cache = self.headers.get("X-TokenBoard-Stale-OK") == "1"
                is_widget_snapshot = path == "/api/v1/snapshot" and qs.get("widget") == ["1"]
                balances_only = (qs.get("balances_only") or [""])[0].strip().lower() in ("1", "true", "yes")
                if partial == "1" and allows_cache and hasattr(source, "read_partial") and not is_widget_snapshot:
                    snapshot = source.read_partial(force=force)
                elif partial == "0" and not force and not is_widget_snapshot and hasattr(source, "read_settled"):
                    snapshot = source.read_settled()
                else:
                    snapshot = source.read(force=True) if force else source.read()
                if snapshot.get("isStale") and self.headers.get("X-TokenBoard-Stale-OK") != "1":
                    return self._send(503, b"{}")
                if balances_only and not is_widget_snapshot:
                    snapshot = _balances_snapshot(snapshot)
                if path == "/api/v1/widget":
                    snapshot = widget_snapshot(snapshot)
                elif is_widget_snapshot:
                    # 与 App 使用同一解码结构，保留来源新鲜度状态，但不传输半年账本或价格匹配数据。
                    snapshot = {**{k: snapshot[k] for k in (
                        "generatedAt", "isDemo", "isStale", "accounts", "balances",
                        "staleSources", "refreshingSources"
                    ) if k in snapshot}, "usage": []}
                body = json.dumps(snapshot, ensure_ascii=False, allow_nan=False, separators=(",", ":")).encode()
            except Exception:
                return self._send(503, b"{}")
            self._send(200, body)

        def do_PATCH(self):
            path = urlsplit(self.path).path
            if path == "/api/v1/chat/profile":
                if not self._authorized():
                    return self._send(401, b"{}")
                return self._update_profile()
            session_id = self._chat_session_id(path)
            if session_id is None:
                return self._send(404, b"{}")
            if not self._authorized():
                return self._send(401, b"{}")
            body = self._read_json_body(max_bytes=4096)
            if body is None:
                return
            title = body.get("title")
            previous = body.get("previousTitle")
            if not isinstance(title, str) or not isinstance(previous, str) or len(previous) > 500:
                return self._send(400, b'{"error":"bad title"}')
            title = " ".join(title.split())
            if not 1 <= len(title) <= 80:
                return self._send(400, b'{"error":"bad title"}')
            data = _chat_store().update_title_if_unchanged(session_id, title, previous)
            if data is None:
                return self._send(404, b'{"error":"not found"}')
            return self._send_json(200, data)

        def _update_profile(self):
            body = self._read_json_body(max_bytes=420 * 1024)
            if body is None:
                return
            profile = {}
            for field, limit in (("fullName", 120), ("nickname", 80), ("instructions", 8000)):
                value = body.get(field)
                if not isinstance(value, str) or len(value.strip()) > limit:
                    return self._send_json(400, {"error": "个人资料字段超出长度限制。"})
                try:
                    value.encode("utf-8")
                except UnicodeEncodeError:
                    return self._send_json(400, {"error": "个人资料包含无法保存的字符。"})
                profile[field] = value.strip()
            avatar = body.get("avatar")
            if avatar is not None:
                if not isinstance(avatar, str):
                    return self._send_json(400, {"error": "头像格式无效。"})
                try:
                    image = base64.b64decode(avatar, validate=True)
                except (ValueError, binascii.Error):
                    return self._send_json(400, {"error": "头像格式无效。"})
                if len(image) > 256 * 1024 or not image.startswith(b"\xff\xd8\xff") or not image.endswith(b"\xff\xd9"):
                    return self._send_json(400, {"error": "头像格式或大小无效。"})
            profile["avatar"] = avatar
            return self._send_json(200, _chat_store().save_profile(profile))

        def do_DELETE(self):
            parts = urlsplit(self.path)
            path = parts.path
            if path == "/api/v1/sources" or path.startswith("/api/v1/sources/"):
                if not self._authorized():
                    return self._send(401, b"{}")
                if not hasattr(source, "delete_source_payload"):
                    return self._send_json(501, {"error": "来源管理不可用"})
                source_id = unquote(path[len("/api/v1/sources/"):]).strip() if path.startswith("/api/v1/sources/") else None
                if not source_id:
                    qs = parse_qs(parts.query)
                    source_id = (qs.get("id") or [None])[0]
                if not source_id:
                    length = self._content_length()
                    if length is None:
                        return
                    if length > 0:
                        body = self._read_json_body(max_bytes=16 * 1024)
                        if body is None:
                            return
                        source_id = body.get("id")
                if not isinstance(source_id, str) or not source_id.strip():
                    return self._send_json(400, {"error": "请提供有效的来源 id"})
                return self._send_json(200, source.delete_source_payload(source_id.strip()))
            session_id = self._chat_session_id(path)
            if path != "/api/v1/chat/sessions" and session_id is None:
                return self._send(404, b"{}")
            if not self._authorized():
                return self._send(401, b"{}")
            if path == "/api/v1/chat/sessions":
                chat_manager.abort_all()
                _chat_store().clear_sessions()
                return self._send(200, b'{"ok":true}')
            chat_manager.abort_session(session_id)
            if not _chat_store().delete_session(session_id):
                return self._send(404, b'{"error":"not found"}')
            return self._send(200, b'{"ok":true}')

        def do_POST(self):
            parts = urlsplit(self.path)
            path = parts.path
            chat_sid, chat_sub = self._chat_session_route(path)
            chat_rid, chat_rsub = self._chat_run_route(path)
            if chat_sid is not None and chat_sub == "abort":
                if not self._authorized():
                    return self._send(401, b"{}")
                return self._send_json(200, {"ok": chat_manager.abort_session(chat_sid)})
            if chat_rid is not None and chat_rsub == "abort":
                if not self._authorized():
                    return self._send(401, b"{}")
                return self._send_json(200, {"ok": chat_manager.abort_run(chat_rid)})
            if path == "/api/v1/t3/launch":
                if not self._authorized():
                    return self._send(401, b"{}")
                res = t3_pairing.launch_t3(timeout=15.0)
                return self._send_json(200 if res.get("ok") else 503, res)
            if path == "/api/v1/sources/probe":
                if not self._authorized():
                    return self._send(401, b"{}")
                if not hasattr(source, "probe_source_payload"):
                    return self._send_json(501, {"error": "来源探测不可用"})
                body = self._read_json_body(max_bytes=64 * 1024)
                if body is None:
                    return
                return self._send_json(200, source.probe_source_payload(body))
            if path == "/api/v1/sources":
                if not self._authorized():
                    return self._send(401, b"{}")
                if not hasattr(source, "save_source_payload"):
                    return self._send_json(501, {"error": "来源管理不可用"})
                body = self._read_json_body(max_bytes=64 * 1024)
                if body is None:
                    return
                try:
                    return self._send_json(200, source.save_source_payload(body))
                except ValueError as exc:
                    return self._send_json(400, {"error": str(exc)})
            if path not in ("/api/v1/chat/completions", "/api/v1/chat/completions/continue",
                            "/api/v1/chat/completions/edit", "/api/v1/chat/completions/retry"):
                return self._send(404, b"{}")
            if not self._authorized():
                return self._send(401, b"{}")
            body = self._read_json_body(max_bytes=12 * 1024 * 1024)
            if body is None:
                return
            qs = parse_qs(parts.query)
            async_param = (qs.get("async") or [""])[0].strip().lower() in ("1", "true", "yes")
            accept = self.headers.get("Accept", "").lower()
            async_mode = async_param or ("application/json" in accept and "text/event-stream" not in accept)
            return self._handle_chat_completion(
                body,
                editing=path.endswith("/edit"),
                retrying=path.endswith("/retry"),
                continuing=path.endswith("/continue"),
                async_mode=async_mode,
            )

        def _handle_chat_events(self, *, session_id=None, run_id=None, after_seq=0):
            run = chat_manager.get_run(run_id) if run_id else chat_manager.get_session_run(session_id)
            if run is None:
                if session_id:
                    detail = _chat_store().get_session(session_id)
                    if detail is None:
                        return self._send(404, b'{"error":"not found"}')
                    self.close_connection = True
                    self.send_response(200)
                    self.send_header("Content-Type", "text/event-stream; charset=utf-8")
                    self.send_header("Cache-Control", "no-cache, no-store, private")
                    self.send_header("X-Accel-Buffering", "no")
                    self.send_header("X-Content-Type-Options", "nosniff")
                    self.send_header("Connection", "close")
                    self.end_headers()
                    try:
                        sync_evt = {"type": "sync", "session": detail["session"], "messages": detail["messages"]}
                        self.wfile.write(f"data: {json.dumps(sync_evt, ensure_ascii=False)}\n\n".encode("utf-8"))
                        self.wfile.write(b"data: [DONE]\n\n")
                        self.wfile.flush()
                    except (BrokenPipeError, ConnectionResetError, OSError):
                        pass
                    return
                return self._send(404, b'{"error":"not found"}')

            sub_id, backlog, sub_q, already_finished = run.subscribe(after_seq=after_seq)
            self.close_connection = True
            self.connection.settimeout(None)
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream; charset=utf-8")
            self.send_header("Cache-Control", "no-cache, no-store, private")
            self.send_header("X-Accel-Buffering", "no")
            self.send_header("X-Content-Type-Options", "nosniff")
            self.send_header("Connection", "close")
            self.end_headers()
            try:
                for seq, evt in backlog:
                    payload = {**evt, "seq": seq, "runId": run.run_id}
                    self.wfile.write(f"id: {seq}\ndata: {json.dumps(payload, ensure_ascii=False)}\n\n".encode("utf-8"))
                self.wfile.flush()
                if not already_finished:
                    while True:
                        try:
                            item = sub_q.get(timeout=20.0)
                        except queue.Empty:
                            hb = {"type": "heartbeat", "runId": run.run_id, "seq": run.seq}
                            self.wfile.write(f"data: {json.dumps(hb, ensure_ascii=False)}\n\n".encode("utf-8"))
                            self.wfile.flush()
                            continue
                        if item is None:
                            break
                        seq, evt = item
                        payload = {**evt, "seq": seq, "runId": run.run_id}
                        self.wfile.write(f"id: {seq}\ndata: {json.dumps(payload, ensure_ascii=False)}\n\n".encode("utf-8"))
                        self.wfile.flush()
                self.wfile.write(b"data: [DONE]\n\n")
                self.wfile.flush()
            except (BrokenPipeError, ConnectionResetError, OSError):
                pass
            finally:
                run.unsubscribe(sub_id)

        def _handle_chat_completion(self, body, *, editing=False, retrying=False, continuing=False, async_mode=False):
            session_id = body.get("sessionId")
            if session_id is not None and not isinstance(session_id, str):
                return self._send(400, b'{"error":"bad sessionId"}')
            attachments = body.get("attachments")
            if attachments is not None:
                try:
                    chat_service.validate_attachments(attachments)
                except ValueError:
                    return self._send(400, b'{"error":"bad attachments"}')
            has_attachments = bool(attachments)
            message = body.get("message")
            if (
                not isinstance(message, str)
                or (not message.strip() and not has_attachments)
                or len(message) > chat_service.MAX_MESSAGE_CHARS
            ):
                return self._send(400, b'{"error":"bad message"}')
            history = body.get("history")
            if history is not None and not isinstance(history, list):
                return self._send(400, b'{"error":"bad history"}')
            incognito = body.get("incognito", False)
            if not isinstance(incognito, bool):
                return self._send(400, b'{"error":"bad incognito"}')
            editing_message_id = body.get("editingMessageId") if editing else None
            if editing and (
                not session_id or incognito or not isinstance(editing_message_id, str) or not editing_message_id
            ):
                return self._send(400, b'{"error":"bad edit request"}')
            retry_message_id = body.get("retryMessageId") if retrying else None
            if retrying and (
                not session_id or incognito or not isinstance(retry_message_id, str) or not retry_message_id
            ):
                return self._send(400, b'{"error":"bad retry request"}')
            try:
                model = chat_service.normalize_model(body.get("model"))
            except ValueError:
                return self._send_json(400, {"error": "请填写有效模型"})
            thinking = body.get("thinking")
            if thinking is not None:
                if not isinstance(thinking, str) or thinking.strip().lower() not in chat_service.VALID_THINKING_LEVELS:
                    return self._send(400, b'{"error":"bad thinking level"}')
                thinking = thinking.strip().lower()
            web_search = body.get("webSearch", True)
            if not isinstance(web_search, bool):
                return self._send(400, b'{"error":"bad webSearch"}')
            tool_access_mode = body.get("toolAccessMode")
            if tool_access_mode is not None:
                if not isinstance(tool_access_mode, str) or tool_access_mode.strip().lower() not in chat_service.VALID_TOOL_ACCESS_MODES:
                    return self._send(400, b'{"error":"bad toolAccessMode"}')
                tool_access_mode = tool_access_mode.strip().lower()
            project_instructions = body.get("projectInstructions")
            if project_instructions is not None:
                if not isinstance(project_instructions, str) or len(project_instructions) > chat_service.MAX_PROJECT_INSTRUCTIONS_CHARS:
                    return self._send(400, b'{"error":"bad projectInstructions"}')

            new_session_id = body.get("newSessionId")
            if continuing and (new_session_id is None or not history
                               or len(history) > chat_service.MAX_HISTORY_ITEMS
                               or len(chat_service._sanitize_history(history)) != len(history)):
                return self._send_json(400, {"error": "续聊需要新的会话标识和有效的历史文本。"})
            options = {}
            start = chat_manager.start_run
            if new_session_id is not None:
                if (session_id or incognito or editing or retrying or not async_mode
                        or not isinstance(new_session_id, str)
                        or re.fullmatch(r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}", new_session_id) is None):
                    return self._send_json(400, {"error": "无效的新会话标识。"})
                options["new_session_id"] = new_session_id
                start = chat_manager.start_new_run
            run = start(
                _chat_store(),
                **options,
                session_id=session_id or None,
                message=message,
                attachments=attachments,
                # 仅显式续聊可将传入的历史写入新会话。普通请求仍以网关记录为准。
                history=history if incognito or continuing else None,
                incognito=incognito,
                model=model,
                thinking=thinking,
                editing_message_id=editing_message_id,
                retry_message_id=retry_message_id,
                personalize=not (incognito and body.get("purpose") == "title"),
                web_search=web_search,
                tool_access_mode=tool_access_mode,
                project_instructions=project_instructions,
            )
            if run is None:
                return self._send_json(409, {"error": "会话已保存，请重新同步。"})
            if async_mode:
                return self._send_json(200, {
                    "runId": run.run_id,
                    "sessionId": run.session_id,
                    "title": run.title,
                    "incognito": run.incognito,
                    "userMessageId": run.user_message_id,
                    "copiedMessageIds": run.copied_ids,
                    "assistantMessageId": run.assistant_message_id,
                    "latestSeq": run.seq,
                    "afterSeq": 0,
                })

            sub_id, backlog, sub_q, already_finished = run.subscribe(after_seq=0)
            self.close_connection = True
            self.connection.settimeout(None)
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream; charset=utf-8")
            self.send_header("Cache-Control", "no-cache, no-store, private")
            self.send_header("X-Accel-Buffering", "no")
            self.send_header("X-Content-Type-Options", "nosniff")
            self.send_header("Connection", "close")
            self.end_headers()
            try:
                for _, evt in backlog:
                    chunk = f"data: {json.dumps(evt, ensure_ascii=False)}\n\n".encode("utf-8")
                    self.wfile.write(chunk)
                self.wfile.flush()
                if not already_finished:
                    while True:
                        try:
                            item = sub_q.get(timeout=15.0)
                        except queue.Empty:
                            self.wfile.write(b": heartbeat\n\n")
                            self.wfile.flush()
                            continue
                        if item is None:
                            break
                        _, evt = item
                        chunk = f"data: {json.dumps(evt, ensure_ascii=False)}\n\n".encode("utf-8")
                        self.wfile.write(chunk)
                        self.wfile.flush()
                self.wfile.write(b"data: [DONE]\n\n")
                self.wfile.flush()
            except (BrokenPipeError, ConnectionResetError, OSError):
                pass
            finally:
                run.unsubscribe(sub_id)

        def _send(self, status, body, content_type="application/json; charset=utf-8", extra_headers=None):
            if status == 304:
                self.send_response(304)
                if extra_headers:
                    for k, v in extra_headers.items():
                        self.send_header(k, v)
                self.send_header("Cache-Control", "no-store, private")
                self.end_headers()
                return
            compressed = False
            accept_enc = (self.headers.get("Accept-Encoding") or "").lower()
            ct_lower = content_type.lower()
            compressible = (
                "json" in ct_lower
                or ct_lower.startswith("text/")
                or "svg" in ct_lower
                or "xml" in ct_lower
                or "javascript" in ct_lower
            )
            if "gzip" in accept_enc and compressible and len(body) > 1024:
                body = gzip.compress(body, compresslevel=5)
                compressed = True
            self.send_response(status)
            self.send_header("Content-Type", content_type)
            if compressed:
                self.send_header("Content-Encoding", "gzip")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store, private")
            self.send_header("X-Content-Type-Options", "nosniff")
            if extra_headers:
                for k, v in extra_headers.items():
                    self.send_header(k, v)
            self.end_headers()
            try:
                self.wfile.write(body)
            except (BrokenPipeError, ConnectionResetError):
                pass

        def log_message(self, *args):
            pass
    return Handler


class _ReusableThreadingHTTPServer(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True


def ensure_api_token(config_dir: Path = CONF) -> str:
    config_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
    secret_path = config_dir / "native-api-token"
    if secret_path.is_symlink():
        raise RuntimeError("native API token permissions are unsafe")
    if not secret_path.exists():
        token_val = secrets.token_urlsafe(48)
        fd = os.open(secret_path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(token_val + "\n")
            handle.flush()
            os.fsync(handle.fileno())
    if secret_path.stat().st_mode & 0o077:
        raise RuntimeError("native API token permissions are unsafe")
    secret = secret_path.read_text(encoding="utf-8").strip()
    if len(secret) < 32:
        raise RuntimeError("native API token is invalid")
    return secret


def build_default_source(config_dir: Path = CONF) -> SnapshotSource:
    return SnapshotSource(None, config_dir=config_dir)

def main(*, host: str | None = None, port: int | None = None):
    secret = ensure_api_token(CONF)
    source = build_default_source(CONF)
    config = DaemonConfigStore()
    cfg = config.load()
    bind_host = host if host is not None else config.bind_host()
    bind_port = int(port if port is not None else os.environ.get("TOKENBOARD_PORT", str(cfg.get("port") or 8766)))
    address = (bind_host, bind_port)
    with _ReusableThreadingHTTPServer(address, BaseHTTPRequestHandler) as server:
        chat_store = chat_service.open_workspace(CONF / "chat_sessions.sqlite3")
        server.RequestHandlerClass = make_handler(source, secret, chat_store=chat_store)
        server.serve_forever()

if __name__ == "__main__":
    main()
