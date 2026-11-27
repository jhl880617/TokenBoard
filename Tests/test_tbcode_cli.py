import contextlib
import io
import json
import os
import plistlib
import sys
import threading
import tempfile
import unittest
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))
from tbcode import cli  # noqa: E402


class TbcodeCLIChecks(unittest.TestCase):
    def test_init_and_print_plist_have_zero_personal_hardcoding(self):
        with tempfile.TemporaryDirectory() as directory:
            conf = Path(directory) / "conf"
            os.environ["TOKENBOARD_CONFIG_DIR"] = str(conf)
            os.environ["TOKENBOARD_CODE_CONFIG"] = str(conf / "code-config.json")
            try:
                old_conf = cli.CONF
                cli.CONF = conf
                buf = io.StringIO()
                with contextlib.redirect_stdout(buf):
                    rc = cli.main(["init"])
                self.assertEqual(rc, 0)
                self.assertTrue((conf / "native-api-token").is_file())
                self.assertEqual((conf / "native-api-token").stat().st_mode & 0o777, 0o600)
                self.assertTrue((conf / "code-config.json").is_file())

                plist_buf = io.StringIO()
                err_buf = io.StringIO()
                with contextlib.redirect_stdout(plist_buf), contextlib.redirect_stderr(err_buf):
                    rc2 = cli.main(["service", "print-plist"])
                self.assertEqual(rc2, 0)
                plist_out = plist_buf.getvalue()
                self.assertIn("local.tokenboard.agent", plist_out)
                self.assertNotIn("com.taoxu", plist_out)
                parsed_plist = plistlib.loads(plist_out.encode("utf-8"))
                self.assertEqual(parsed_plist["Label"], "local.tokenboard.agent")
                env_vars = parsed_plist["EnvironmentVariables"]
                self.assertEqual(env_vars["PYTHONPATH"], str(ROOT))
                self.assertIn(".local/bin", env_vars["PATH"])
                self.assertEqual(parsed_plist["ProgramArguments"][-1], "serve")

                src_buf = io.StringIO()
                with contextlib.redirect_stdout(src_buf):
                    rc3 = cli.main(["sources", "list"])
                self.assertEqual(rc3, 0)
            finally:
                cli.CONF = old_conf
                os.environ.pop("TOKENBOARD_CONFIG_DIR", None)
                os.environ.pop("TOKENBOARD_CODE_CONFIG", None)

    def test_link_initializes_lan_and_aggregates_routes(self):
        with tempfile.TemporaryDirectory() as directory:
            conf = Path(directory)
            config = conf / "code-config.json"
            sources = conf / "sources.json"
            sources.write_text("{}", encoding="utf-8")
            env = {"TOKENBOARD_CONFIG_DIR": str(conf), "TOKENBOARD_CODE_CONFIG": str(config)}
            with patch.dict(os.environ, env), \
                 patch.object(cli.code_service, "detect_lan_ipv4", return_value="192.168.1.4"), \
                 patch.object(cli.code_service, "detect_tailscale_info", return_value={
                     "suggestedUrl": "http://100.64.1.2:8766", "dnsName": "mac.example.ts.net"
                 }), \
                 patch.object(cli, "_pair_health", side_effect=lambda url: "127.0.0.1" in url) as health:
                out, err = io.StringIO(), io.StringIO()
                with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                    self.assertEqual(cli.main(["link", "--json"]), 0)
                payload = json.loads(out.getvalue())
                self.assertEqual(payload["lanUrl"], "http://192.168.1.4:8766")
                self.assertEqual(payload["tailscaleUrl"], "http://100.64.1.2:8766")
                self.assertEqual(payload["tailscaleHostname"], "mac.example.ts.net")
                self.assertTrue(json.loads(config.read_text())["lanEnabled"])
                self.assertEqual((conf / "native-api-token").stat().st_mode & 0o777, 0o600)
                self.assertIn("...", payload["token"])
                self.assertIn("局域网监听尚未生效", err.getvalue())
                self.assertEqual(health.call_count, 2)
                token_before = (conf / "native-api-token").read_bytes()

                cli.code_service.CodeConfigStore().save({"tunnelUrl": "https://tunnel.example.test"})
                out = io.StringIO()
                with contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
                    self.assertEqual(cli.main(["pair", "--json"]), 0)
                payload = json.loads(out.getvalue())
                self.assertTrue(all(payload[name] for name in ("lanUrl", "tailscaleUrl", "tunnelUrl")))
                self.assertEqual(sources.read_text(), "{}")
                self.assertEqual((conf / "native-api-token").read_bytes(), token_before)

                cli.code_service.CodeConfigStore().save({"lanEnabled": False, "tunnelUrl": ""})
                out = io.StringIO()
                with contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
                    self.assertEqual(cli.main(["link", "--json"]), 0)
                self.assertEqual(json.loads(out.getvalue())["lanUrl"], "")
                self.assertFalse(json.loads(config.read_text())["lanEnabled"])

    def test_link_checks_healthz_and_rejects_redirects(self):
        paths = []

        class Handler(BaseHTTPRequestHandler):
            def do_GET(self):
                paths.append(self.path)
                if self.path == "/redirect/healthz":
                    self.send_response(302)
                    self.send_header("Location", "/healthz")
                else:
                    self.send_response(200 if self.path == "/healthz" else 404)
                self.end_headers()

            def log_message(self, *_):
                pass

        with HTTPServer(("127.0.0.1", 0), Handler) as server:
            worker = threading.Thread(target=server.serve_forever, daemon=True)
            worker.start()
            try:
                base = f"http://127.0.0.1:{server.server_port}"
                self.assertTrue(cli._pair_health(base))
                self.assertFalse(cli._pair_health(base + "/redirect"))
                self.assertEqual(paths, ["/healthz", "/redirect/healthz"])
            finally:
                server.shutdown()
                worker.join()

    def test_ls_url_encodes_cwd_with_spaces_and_special_chars(self):
        calls = []

        class FakeClient:
            def request_json(self, method, path, body=None, timeout=15.0):
                calls.append((method, path))
                return {"sessions": []}

        out = io.StringIO()
        with patch.object(cli, "_make_client", return_value=FakeClient()), contextlib.redirect_stdout(out):
            rc = cli.main(["ls", "--cwd", "/tmp/T3 Code/demo & test"])
        self.assertEqual(rc, 0)
        self.assertEqual(calls, [("GET", "/api/v1/code/sessions?cwd=%2Ftmp%2FT3+Code%2Fdemo+%26+test")])


if __name__ == "__main__":
    unittest.main()
