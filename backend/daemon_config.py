"""Daemon settings for the local TokenBoard service: listen address, routes, LAN / Tailscale detection."""

from __future__ import annotations

import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import tempfile
import threading
from typing import Any

HOME = Path.home()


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


def detect_lan_hostname() -> str | None:
    """Return macOS Bonjour/mDNS hostname (e.g. 'MyMac.local') for stable LAN discovery."""
    name = ""
    try:
        res = subprocess.run(["scutil", "--get", "LocalHostName"], capture_output=True, text=True, timeout=1.5)
        if res.returncode == 0:
            name = res.stdout.strip()
    except (OSError, subprocess.SubprocessError):
        pass
    if not name:
        raw = socket.gethostname().strip()
        if raw:
            name = raw[:-6] if raw.endswith(".local") else raw.split(".")[0]
    name = name.strip().strip(".")
    if not name or name.lower() in {"localhost", "mac"}:
        return None
    return f"{name}.local"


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


class DaemonConfigStore:
    """Non-secret daemon & multi-route settings in ~/.config/tokenboard/code-config.json.

    The file name is kept from the old code daemon so existing installs keep their LAN / port choice.
    """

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
            "lanEnabled": True,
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
