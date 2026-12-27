"""Discover local T3 Code, launch it on demand, and mint a fresh client pairing credential for TokenBoard."""

from __future__ import annotations

import json
import os
from pathlib import Path
import re
import shutil
import socket
import subprocess
import sys
import threading
import time
from typing import Any
from urllib.parse import urlsplit
from urllib.request import ProxyHandler, build_opener

if __package__:
    from .daemon_config import DaemonConfigStore, detect_lan_ipv4, detect_tailscale_info
else:
    from daemon_config import DaemonConfigStore, detect_lan_ipv4, detect_tailscale_info

HOME = Path.home()
DEFAULT_PORT = 3773
DEFAULT_TTL = "10m"
CLIENT_LABEL = "TokenBoard"

_APP_PATH_RE = re.compile(r'(/[^"\'\n]+\.app)(?:/|\b)')
_launch_lock = threading.Lock()
_launching = False


def t3_binary() -> Path | None:
    candidates: list[Path] = []
    env_path = os.environ.get("TOKENBOARD_T3_BIN", "").strip()
    if env_path:
        candidates.append(Path(env_path))
    candidates.append(HOME / ".t3/bin/t3")
    found = shutil.which("t3")
    if found:
        candidates.append(Path(found))
    for path in candidates:
        if path.is_file() and os.access(path, os.X_OK):
            return path
    return None


def _extract_app_bundle(path: Path) -> Path | None:
    try:
        resolved = path.resolve()
    except OSError:
        resolved = path
    for candidate in (resolved, *resolved.parents):
        if candidate.suffix == ".app" and candidate.is_dir():
            return candidate
    if path.is_file():
        try:
            head = path.read_bytes()[:4096]
            if b"\x00" not in head:
                text = head.decode("utf-8", errors="ignore")
                for match in _APP_PATH_RE.finditer(text):
                    app = Path(match.group(1))
                    if app.is_dir():
                        return app
        except OSError:
            pass
    return None


def t3_app_path() -> Path | None:
    """Locate the T3 Code macOS .app bundle so TokenBoard can launch it remotely."""
    env_app = os.environ.get("TOKENBOARD_T3_APP", "").strip()
    if env_app:
        p = Path(env_app).expanduser()
        if p.is_dir() and p.suffix == ".app":
            return p

    binary = t3_binary()
    if binary is not None:
        from_bin = _extract_app_bundle(binary)
        if from_bin is not None:
            return from_bin

    for directory in (Path("/Applications"), HOME / "Applications"):
        if not directory.is_dir():
            continue
        preferred = [
            directory / "T3 Code.app",
            directory / "T3 Code (Nightly).app",
        ]
        for app in preferred:
            if app.is_dir():
                return app
        try:
            for entry in sorted(directory.iterdir(), key=lambda x: x.name.lower()):
                if entry.is_dir() and entry.suffix == ".app" and entry.name.lower().startswith("t3 code"):
                    return entry
        except OSError:
            continue
    return None


def is_app_quarantined(app_path: Path | None) -> bool:
    if sys.platform != "darwin" or app_path is None or not app_path.exists():
        return False
    try:
        result = subprocess.run(
            ["/usr/bin/xattr", "-p", "com.apple.quarantine", str(app_path)],
            capture_output=True,
            text=True,
            timeout=1.5,
        )
        return result.returncode == 0 and bool(result.stdout.strip())
    except (OSError, subprocess.SubprocessError):
        return False


def t3_port(config: dict[str, Any]) -> int:
    raw = os.environ.get("TOKENBOARD_T3_PORT") or config.get("t3Port") or DEFAULT_PORT
    try:
        port = int(raw)
    except (TypeError, ValueError):
        return DEFAULT_PORT
    return port if 0 < port < 65536 else DEFAULT_PORT


def local_hostname() -> str | None:
    try:
        result = subprocess.run(
            ["scutil", "--get", "LocalHostName"],
            capture_output=True,
            text=True,
            timeout=1.0,
        )
        name = result.stdout.strip()
        if result.returncode == 0 and name:
            return name
    except (OSError, subprocess.SubprocessError):
        pass
    name = socket.gethostname().split(".")[0].strip()
    return name or None


def _service_targets_t3(service: str, port: int) -> bool:
    try:
        parsed = urlsplit(service.strip().strip("\"'"))
    except ValueError:
        return False
    if parsed.scheme not in ("http", "https"):
        return False
    if (parsed.hostname or "").lower() not in ("127.0.0.1", "localhost", "::1"):
        return False
    return parsed.port == port


def cloudflared_hostnames(port: int, config_path: Path | None = None) -> list[str]:
    """Read an existing Cloudflare Tunnel config and return hostnames that proxy the T3 port."""
    paths = [config_path] if config_path else [
        HOME / ".cloudflared/config.yml",
        HOME / ".cloudflared/config.yaml",
    ]
    hosts: list[str] = []
    for path in paths:
        if path is None:
            continue
        try:
            text = path.read_text(encoding="utf-8")
        except OSError:
            continue
        current: str | None = None
        for raw in text.splitlines():
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            if line.startswith("- "):
                line = line[2:].strip()
            if line.startswith("hostname:"):
                current = line.split(":", 1)[1].strip().strip("\"'")
                continue
            if line.startswith("service:"):
                service = line.split(":", 1)[1].strip()
                if current and _service_targets_t3(service, port):
                    url = f"https://{current}"
                    if url not in hosts:
                        hosts.append(url)
                current = None
    return hosts


def _tailscale_routes(port: int) -> list[str]:
    info = detect_tailscale_info(port)
    if not info.get("online"):
        return []
    dns = str(info.get("dnsName") or "").strip()
    routes: list[str] = []
    if info.get("serveHttps") and dns:
        routes.append(f"https://{dns}")
    ip = str(info.get("ip") or "").strip()
    if ip:
        routes.append(f"http://{ip}:{port}")
    if dns:
        routes.append(f"http://{dns}:{port}")
    return routes


def t3_connect_tunnel_url(runtime_path: Path | None = None) -> str | None:
    """Read the active T3 Connect managed tunnel hostname from T3's server-runtime.json."""
    path = runtime_path or (HOME / ".t3/userdata/server-runtime.json")
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return None
    if not isinstance(data, dict):
        return None
    tunnel = data.get("connectTunnel")
    if not isinstance(tunnel, dict) or tunnel.get("unreachable") is True:
        return None
    host = str(tunnel.get("hostname") or "").strip().rstrip("/")
    if not host:
        return None
    if "://" not in host:
        host = f"https://{host}"
    parsed = urlsplit(host)
    if parsed.scheme not in {"http", "https"} or not parsed.netloc:
        return None
    return host


def discover_routes(port: int, config: dict[str, Any]) -> list[str]:
    routes: list[str] = []
    host = local_hostname()
    if host:
        host = host if host.endswith(".local") else f"{host}.local"
        routes.append(f"http://{host}:{port}")
    lan_ip = detect_lan_ipv4()
    if lan_ip:
        url = f"http://{lan_ip}:{port}"
        if url not in routes:
            routes.append(url)
    tunnel = str(config.get("t3TunnelUrl") or "").strip().rstrip("/")
    if tunnel:
        if "://" not in tunnel:
            tunnel = f"https://{tunnel}"
        if tunnel not in routes:
            routes.append(tunnel)
    connect_url = t3_connect_tunnel_url()
    if connect_url and connect_url not in routes:
        routes.append(connect_url)
    if not tunnel and not connect_url:
        for url in cloudflared_hostnames(port):
            if url not in routes:
                routes.append(url)
    for url in _tailscale_routes(port):
        if url not in routes:
            routes.append(url)
    return routes


def _local_t3_alive(port: int) -> bool:
    opener = build_opener(ProxyHandler({}))
    try:
        with opener.open(
            f"http://127.0.0.1:{port}/.well-known/t3/environment", timeout=0.8
        ) as response:
            return 200 <= response.status < 300
    except OSError:
        return False


def mint_pairing(ttl: str = DEFAULT_TTL) -> dict[str, Any] | None:
    binary = t3_binary()
    if binary is None:
        return None
    try:
        result = subprocess.run(
            [
                str(binary),
                "auth",
                "pairing",
                "create",
                "--json",
                "--ttl",
                ttl,
                "--label",
                CLIENT_LABEL,
            ],
            capture_output=True,
            text=True,
            timeout=12.0,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if result.returncode != 0:
        return None
    try:
        data = json.loads(result.stdout)
    except json.JSONDecodeError:
        return None
    if not isinstance(data, dict):
        return None
    code = str(data.get("credential") or "").strip()
    if not code:
        return None
    return {
        "code": code,
        "expiresAt": data.get("expiresAt"),
        "scopes": data.get("scopes") if isinstance(data.get("scopes"), list) else [],
    }


def status() -> dict[str, Any]:
    binary = t3_binary()
    app = t3_app_path()
    config = DaemonConfigStore().load()
    port = t3_port(config)
    installed = binary is not None or app is not None
    running = installed and _local_t3_alive(port)
    quarantined = (not running) and is_app_quarantined(app)
    return {
        "installed": installed,
        "running": running,
        "port": port,
        "routes": discover_routes(port, config) if installed else [],
        "appPath": str(app) if app is not None else None,
        "canLaunch": bool(app is not None and sys.platform == "darwin"),
        "launching": _launching,
        "quarantined": quarantined,
    }


def launch_t3(timeout: float = 15.0) -> dict[str, Any]:
    """Launch the local T3 Code macOS desktop app and wait until its HTTP endpoint is ready."""
    global _launching
    config = DaemonConfigStore().load()
    port = t3_port(config)

    if _local_t3_alive(port):
        return {
            "ok": True,
            "alreadyRunning": True,
            "status": status(),
            "pairing": pairing_payload(),
        }

    if sys.platform != "darwin":
        return {
            "ok": False,
            "error": "仅支持在 macOS 上远程启动 T3 Code",
            "status": status(),
        }

    app = t3_app_path()
    if app is None:
        return {
            "ok": False,
            "error": "未在 Mac 上检测到 T3 Code 应用（/Applications/T3 Code*.app）",
            "status": status(),
        }

    acquired = _launch_lock.acquire(blocking=False)
    if not acquired:
        deadline = time.monotonic() + max(2.0, min(timeout, 30.0))
        while time.monotonic() < deadline:
            if _local_t3_alive(port):
                return {
                    "ok": True,
                    "started": True,
                    "status": status(),
                    "pairing": pairing_payload(),
                }
            time.sleep(0.4)
        return {
            "ok": False,
            "error": "T3 正在启动中，请稍后重试",
            "status": status(),
        }

    try:
        _launching = True
        if _local_t3_alive(port):
            return {
                "ok": True,
                "alreadyRunning": True,
                "status": status(),
                "pairing": pairing_payload(),
            }
        try:
            proc = subprocess.run(
                ["/usr/bin/open", "-g", "-a", str(app)],
                capture_output=True,
                text=True,
                timeout=5.0,
            )
        except (OSError, subprocess.SubprocessError) as exc:
            return {
                "ok": False,
                "error": f"启动 T3 失败：{exc}",
                "status": status(),
            }
        if proc.returncode != 0:
            detail = (proc.stderr or proc.stdout or "").strip()
            return {
                "ok": False,
                "error": detail or "无法拉起 T3 Code，请确认 Mac 已登录桌面且 tbcode 运行在图形会话中",
                "status": status(),
            }

        deadline = time.monotonic() + max(2.0, min(timeout, 30.0))
        while time.monotonic() < deadline:
            if _local_t3_alive(port):
                return {
                    "ok": True,
                    "started": True,
                    "status": status(),
                    "pairing": pairing_payload(),
                }
            time.sleep(0.4)

        if is_app_quarantined(app):
            err = "T3 尚未就绪：应用带有 macOS 首次打开隔离标记，请在 Mac 上手动打开一次 T3 Code"
        else:
            err = f"已尝试启动 T3，但 {int(timeout)} 秒内未检测到端口 {port} 就绪，请稍后重试"
        return {
            "ok": False,
            "error": err,
            "status": status(),
        }
    finally:
        _launching = False
        _launch_lock.release()


def pairing_payload() -> dict[str, Any]:
    binary = t3_binary()
    if binary is None:
        return {"available": False, "reason": "未检测到 T3（~/.t3/bin/t3）"}
    config = DaemonConfigStore().load()
    port = t3_port(config)
    if not _local_t3_alive(port):
        return {"available": False, "reason": "T3 未运行"}
    routes = discover_routes(port, config)
    if not routes:
        return {"available": False, "reason": "未发现可达的 T3 地址"}
    minted = mint_pairing()
    if minted is None:
        return {"available": False, "reason": "T3 配对码生成失败"}
    return {"available": True, "port": port, "urls": routes, **minted}
