import json
import os
import stat
import sys
import tempfile
import threading
import unittest
from http.server import ThreadingHTTPServer
from pathlib import Path
from unittest.mock import patch
from urllib.error import HTTPError
from urllib.request import Request, urlopen

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "backend"))
import t3_pairing
import native_server


class StaticSource:
    def read(self):
        return {"isDemo": False, "accounts": []}


def fake_t3(directory: Path, output: dict) -> Path:
    path = directory / "t3"
    args_file = directory / "args.txt"
    path.write_text(
        "#!/bin/sh\n"
        f'printf "%s\\n" "$@" > "{args_file}"\n'
        f"printf '%s' '{json.dumps(output)}'\n",
        encoding="utf-8",
    )
    path.chmod(path.stat().st_mode | stat.S_IXUSR)
    return path


class T3PairingChecks(unittest.TestCase):
    def test_cloudflared_hostname_for_t3_port(self):
        with tempfile.TemporaryDirectory() as tmp:
            config = Path(tmp) / "config.yml"
            config.write_text(
                "tunnel: test\n"
                "ingress:\n"
                "  - hostname: t3.example.com\n"
                "    service: http://127.0.0.1:3773\n"
                "  - hostname: quota.example.com\n"
                "    service: http://127.0.0.1:8766\n"
                "  - hostname: remote.example.com\n"
                "    service: http://192.168.1.2:3773\n"
                "  - service: http_status:404\n",
                encoding="utf-8",
            )
            self.assertEqual(t3_pairing.cloudflared_hostnames(3773, config), ["https://t3.example.com"])

    def test_t3_connect_tunnel_url(self):
        with tempfile.TemporaryDirectory() as tmp:
            runtime = Path(tmp) / "server-runtime.json"
            self.assertIsNone(t3_pairing.t3_connect_tunnel_url(runtime))

            runtime.write_text("{not-json", encoding="utf-8")
            self.assertIsNone(t3_pairing.t3_connect_tunnel_url(runtime))

            runtime.write_text(json.dumps({
                "connectTunnel": {"hostname": "prod-abc.t3coderelay.com", "unreachable": True},
            }), encoding="utf-8")
            self.assertIsNone(t3_pairing.t3_connect_tunnel_url(runtime))

            runtime.write_text(json.dumps({
                "connectTunnel": {"hostname": "prod-abc.t3coderelay.com", "unreachable": False},
            }), encoding="utf-8")
            self.assertEqual(
                t3_pairing.t3_connect_tunnel_url(runtime),
                "https://prod-abc.t3coderelay.com",
            )

    def test_routes_prefer_t3_connect_over_cloudflared(self):
        with patch.object(t3_pairing, "local_hostname", return_value="mac"), \
             patch.object(t3_pairing, "detect_lan_ipv4", return_value="192.168.1.9"), \
             patch.object(t3_pairing, "t3_connect_tunnel_url", return_value="https://prod-abc.t3coderelay.com"), \
             patch.object(t3_pairing, "cloudflared_hostnames", return_value=["https://cc.example.com"]), \
             patch.object(t3_pairing, "detect_tailscale_info", return_value={"online": False}):
            routes = t3_pairing.discover_routes(3773, {})
        self.assertEqual(routes, [
            "http://mac.local:3773",
            "http://192.168.1.9:3773",
            "https://prod-abc.t3coderelay.com",
        ])

    def test_routes_prefer_hostname_then_lan_then_tunnel_then_tailscale(self):
        with patch.object(t3_pairing, "local_hostname", return_value="mac"), \
             patch.object(t3_pairing, "detect_lan_ipv4", return_value="192.168.1.9"), \
             patch.object(t3_pairing, "t3_connect_tunnel_url", return_value=None), \
             patch.object(t3_pairing, "cloudflared_hostnames", return_value=[]), \
             patch.object(t3_pairing, "detect_tailscale_info", return_value={
                 "online": True, "ip": "100.101.102.103", "dnsName": "mac.tail.ts.net", "serveHttps": True,
             }):
            routes = t3_pairing.discover_routes(3773, {"t3TunnelUrl": "https://t3.example.com/"})
        self.assertEqual(routes, [
            "http://mac.local:3773",
            "http://192.168.1.9:3773",
            "https://t3.example.com",
            "https://mac.tail.ts.net",
            "http://100.101.102.103:3773",
            "http://mac.tail.ts.net:3773",
        ])

    def test_mint_pairing_uses_cli_and_hides_pairing_url(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            binary = fake_t3(directory, {
                "credential": "fresh-code-12",
                "expiresAt": "2026-12-11T12:00:00Z",
                "scopes": ["orchestration.read", "orchestration.write"],
            })
            with patch.dict(os.environ, {"TOKENBOARD_T3_BIN": str(binary)}):
                minted = t3_pairing.mint_pairing()
            self.assertEqual(minted["code"], "fresh-code-12")
            self.assertEqual(minted["scopes"], ["orchestration.read", "orchestration.write"])
            args = (directory / "args.txt").read_text(encoding="utf-8").splitlines()
            self.assertEqual(args[:3], ["auth", "pairing", "create"])
            self.assertIn("--json", args)
            self.assertIn("10m", args)
            self.assertIn("TokenBoard", args)

    def test_pairing_payload_returns_code_with_routes(self):
        with tempfile.TemporaryDirectory() as tmp:
            binary = fake_t3(Path(tmp), {"credential": "one-time-code", "expiresAt": None, "scopes": []})
            with patch.dict(os.environ, {"TOKENBOARD_T3_BIN": str(binary)}), \
                 patch.object(t3_pairing.DaemonConfigStore, "load", return_value={
                     "t3Port": 3773, "t3TunnelUrl": "https://t3.example.com",
                 }), \
                 patch.object(t3_pairing, "_local_t3_alive", return_value=True), \
                 patch.object(t3_pairing, "local_hostname", return_value="mac"), \
                 patch.object(t3_pairing, "detect_lan_ipv4", return_value="192.168.1.9"), \
                 patch.object(t3_pairing, "t3_connect_tunnel_url", return_value=None), \
                 patch.object(t3_pairing, "detect_tailscale_info", return_value={"online": False}):
                payload = t3_pairing.pairing_payload()
        self.assertTrue(payload["available"])
        self.assertEqual(payload["code"], "one-time-code")
        self.assertEqual(payload["urls"], [
            "http://mac.local:3773",
            "http://192.168.1.9:3773",
            "https://t3.example.com",
        ])

    def test_pairing_payload_reports_unavailable_without_t3(self):
        with patch.object(t3_pairing, "t3_binary", return_value=None):
            payload = t3_pairing.pairing_payload()
        self.assertFalse(payload["available"])
        self.assertIn("T3", payload["reason"])


class T3PairingEndpointChecks(unittest.TestCase):
    def setUp(self):
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), native_server.make_handler(StaticSource(), "test-secret"))
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        self.root = f"http://127.0.0.1:{self.server.server_port}"

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join()

    def test_requires_bearer_token(self):
        with self.assertRaises(HTTPError) as error:
            urlopen(Request(self.root + "/api/v1/t3/pairing"))
        self.assertEqual(error.exception.code, 401)
        error.exception.close()

    def test_returns_minted_pairing_payload(self):
        expected = {"available": True, "code": "abc123", "urls": ["http://127.0.0.1:3773"]}
        with patch.object(native_server.t3_pairing, "pairing_payload", return_value=expected):
            request = Request(self.root + "/api/v1/t3/pairing",
                              headers={"Authorization": "Bearer test-secret"})
            with urlopen(request) as response:
                self.assertEqual(response.status, 200)
                self.assertEqual(json.load(response), expected)


if __name__ == "__main__":
    unittest.main()
