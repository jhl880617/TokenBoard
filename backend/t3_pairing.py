"""Discover local T3 Code and mint a fresh client pairing credential for TokenBoard."""

from __future__ import annotations

import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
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
    else:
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
    config = DaemonConfigStore().load()
    port = t3_port(config)
    installed = binary is not None
    running = installed and _local_t3_alive(port)
    return {
        "installed": installed,
        "running": running,
        "port": port,
        "routes": discover_routes(port, config) if installed else [],
    }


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
