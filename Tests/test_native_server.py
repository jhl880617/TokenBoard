import importlib
import json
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
from native_server import CodexLocalQuotaReader, SnapshotSource, make_handler, widget_snapshot


class StaticSource:
    def read(self):
        return {"isDemo": False, "accounts": []}


class NativeServerChecks(unittest.TestCase):
    def test_cache_does_not_wait_for_collection(self):
        source = SnapshotSource(reader=None)
        first = {"generatedAt": "旧"}
        with patch.object(source, "_refresh", return_value=first):
            source.read()
        entered, finish = threading.Event(), threading.Event()

        def slow(**kwargs):
            entered.set()
            finish.wait(3)
            return {"generatedAt": "新"}

        with patch.object(source, "_refresh", side_effect=slow) as refresh:
            worker = threading.Thread(target=source.read, kwargs={"force": True})
            worker.start()
            try:
                self.assertTrue(entered.wait(1))
                self.assertEqual(source.read_cached(), first)
            finally:
                finish.set()
                worker.join(4)
            self.assertEqual(source.read_cached()["generatedAt"], "新")
            self.assertEqual(refresh.call_count, 1)
        source.invalidate_cache()
        with patch.object(source, "_refresh", return_value={"generatedAt": "重建"}):
            self.assertEqual(source.read_cached()["generatedAt"], "重建")

    def test_failed_refresh_is_coalesced_then_retried(self):
        source = SnapshotSource(reader=None)
        with patch("native_server.time.monotonic", return_value=100), patch.object(source, "_refresh", return_value={"generatedAt": "first"}):
            self.assertEqual(source.read()["generatedAt"], "first")
        with patch("native_server.time.monotonic", return_value=104), patch.object(source, "_refresh", side_effect=TimeoutError) as refresh:
            self.assertTrue(source.read()["isStale"])
            self.assertEqual(refresh.call_count, 1)
        with patch("native_server.time.monotonic", return_value=105), patch.object(source, "_refresh") as refresh:
            self.assertTrue(source.read()["isStale"])
            refresh.assert_not_called()
        with patch("native_server.time.monotonic", return_value=108), patch.object(source, "_refresh", return_value={"generatedAt": "second"}):
            self.assertEqual(source.read()["generatedAt"], "second")

    def test_stale_response_requires_client_opt_in(self):
        class StaleSource:
            def read(self):
                return {"isDemo": False, "isStale": True, "generatedAt": "2026-10-28T10:00:00Z", "accounts": [], "balances": []}

        server = ThreadingHTTPServer(("127.0.0.1", 0), make_handler(StaleSource(), "test-secret"))
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            root = f"http://127.0.0.1:{server.server_port}"
            headers = {"Authorization": "Bearer test-secret"}
            with self.assertRaises(HTTPError) as error:
                urlopen(Request(root + "/api/v1/snapshot", headers=headers))
            self.assertEqual(error.exception.code, 503)
            error.exception.close()
            headers["X-TokenBoard-Stale-OK"] = "1"
            for path in ("/api/v1/snapshot", "/api/v1/widget", "/api/v1/snapshot?widget=1"):
                with urlopen(Request(root + path, headers=headers)) as response:
                    body = json.load(response)
                    if path.endswith("widget=1"):
                        self.assertEqual(body["usage"], [])
                        self.assertNotIn("dailyActivity", body)
                    self.assertTrue(body["isStale"])
                    self.assertEqual(body["generatedAt"], "2026-10-28T10:00:00Z")
        finally:
            server.shutdown()
            server.server_close()
            thread.join()

    def test_requires_bearer_and_does_not_serve_legacy_routes(self):
        server = ThreadingHTTPServer(("127.0.0.1", 0), make_handler(StaticSource(), "test-secret"))
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            root = f"http://127.0.0.1:{server.server_port}"
            with self.assertRaises(HTTPError) as error:
                urlopen(root + "/api/v1/snapshot")
            self.assertEqual(error.exception.code, 401)
            error.exception.close()
            with self.assertRaises(HTTPError) as error:
                urlopen(Request(root + "/", headers={"Authorization": "Bearer test-secret"}))
            self.assertEqual(error.exception.code, 404)
            error.exception.close()
            with self.assertRaises(HTTPError) as error:
                urlopen(Request(root + "/api/v1/prices", headers={"Authorization": "Bearer test-secret"}))
            self.assertEqual(error.exception.code, 404)
            error.exception.close()
            with urlopen(Request(root + "/api/v1/snapshot", headers={"Authorization": "Bearer test-secret"})) as response:
                self.assertFalse(json.load(response)["isDemo"])
                self.assertIn("no-store", response.headers["Cache-Control"])
            with self.assertRaises(HTTPError) as error:
                urlopen(root + "/api/v1/widget")
            self.assertEqual(error.exception.code, 401)
            error.exception.close()
            with urlopen(Request(root + "/api/v1/widget", headers={"Authorization": "Bearer test-secret"})) as response:
                self.assertEqual(json.load(response)["version"], 1)
                self.assertIn("no-store", response.headers["Cache-Control"])
        finally:
            server.shutdown()
            server.server_close()
            thread.join()

    def test_widget_contract_preserves_windows_and_unknown_values(self):
        snapshot = {
            "generatedAt": "2026-10-28T10:00:00Z",
            "isDemo": False,
            "accounts": [
                {"id": "codex", "name": "Codex", "plan": "Pro", "observedAt": "2026-10-28T10:00:00Z",
                 "windows": [
                     {"kind": "fiveHour", "usedPercent": 25, "resetAt": "2026-10-28T15:00:00Z", "remaining": 0.75},
                     {"kind": "weekly", "remaining": None}]},
            ],
            "balances": [
                {"id": "relay", "name": "Relay", "value": "12", "unit": "USD", "caption": "余额",
                 "remainingAmount": 12, "totalAmount": 100},
                {"id": "other", "name": "Other", "value": "—", "unit": "GB", "caption": "剩余流量",
                 "remainingAmount": None, "totalAmount": None},
            ],
            "usage": [{"period": "今日", "models": []}],
        }
        result = widget_snapshot(snapshot)
        self.assertEqual([w["kind"] for w in result["accounts"][0]["windows"]], ["fiveHour", "weekly"])
        self.assertEqual(result["accounts"][0]["windows"][0]["resetAt"], "2026-10-28T15:00:00Z")
        self.assertIsNone(result["accounts"][0]["windows"][1]["remaining"])
        self.assertEqual(result["balances"][0]["totalAmount"], 100)
        self.assertIsNone(result["balances"][1]["totalAmount"])
        self.assertNotIn("usage", result)

    def test_package_import(self):
        repo_root = str(Path(__file__).resolve().parents[1])
        if repo_root not in sys.path:
            sys.path.insert(0, repo_root)
        pkg_mod = importlib.import_module("backend.native_server")
        self.assertTrue(callable(getattr(pkg_mod, "make_handler", None)))

    def test_balances_only_skips_usage_and_returns_sources(self):
        with tempfile.TemporaryDirectory() as directory:
            source = SnapshotSource(reader=None, config_dir=Path(directory))
            fetch = lambda: {"id": "api-x", "name": "X", "value": "1", "unit": "USD",
                             "caption": "账户余额", "remainingAmount": 1, "matchKey": {"normalizedHost": "x"}}
            with patch.object(source.source_store, "fetchers", return_value={"api-x": fetch}):
                snap = source.read_balances_only()
            self.assertEqual(snap["accounts"], [])
            self.assertEqual(snap["usage"], [])
            self.assertEqual(snap["balances"][0]["remainingAmount"], 1)
            self.assertEqual(snap["matchKeys"], [{"normalizedHost": "x"}])

    def test_codex_local_quota_endpoint_redacts_and_handles_unavailable(self):
        sample = [
            {
                "label": "local-codex",
                "source": "local_codex",
                "email": "secret@example.com",
                "plan_type": "plus",
                "windows": [
                    {"label": "5小时窗口", "used_percent": 20.0, "remaining_percent": 80.0, "window_seconds": 18000, "reset_at": 1800000000},
                    {"label": "7天窗口", "used_percent": 35.0, "remaining_percent": 65.0, "window_seconds": 604800, "reset_at": 1800500000},
                ],
                "error": None,
            },
            {
                "label": "b#1",
                "source": "pool",
                "email": "other@example.com",
                "plan_type": "pro",
                "windows": [
                    {"label": "5小时窗口", "used_percent": 10.0, "remaining_percent": 90.0, "window_seconds": 18000, "reset_at": 1800000000},
                ],
                "error": None,
            },
        ]
        calls = {"count": 0}

        def runner(_binary):
            calls["count"] += 1
            return sample

        reader = CodexLocalQuotaReader(cache_ttl=60.0, runner=runner, binary_finder=lambda: "/fake/easy-codex")
        server = ThreadingHTTPServer(("127.0.0.1", 0), make_handler(StaticSource(), "test-secret", codex_quota_reader=reader))
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            root = f"http://127.0.0.1:{server.server_port}"
            with self.assertRaises(HTTPError) as error:
                urlopen(root + "/api/v1/codex/quota")
            self.assertEqual(error.exception.code, 401)
            error.exception.close()

            headers = {"Authorization": "Bearer test-secret"}
            with urlopen(Request(root + "/api/v1/codex/quota", headers=headers)) as resp:
                raw = resp.read().decode("utf-8")
                self.assertNotIn("secret@example.com", raw)
                self.assertNotIn("other@example.com", raw)
                data = json.loads(raw)
            self.assertTrue(data["available"])
            self.assertEqual(data["accounts"][0]["id"], "codex")
            self.assertEqual(data["accounts"][0]["plan"], "Plus")
            self.assertAlmostEqual(data["accounts"][0]["windows"][0]["remaining"], 0.8)
            self.assertEqual(data["accounts"][0]["windows"][0]["kind"], "fiveHour")
            self.assertEqual(data["accounts"][0]["windows"][1]["kind"], "weekly")
            self.assertEqual(data["accounts"][1]["id"], "codex@b%231")

            with urlopen(Request(root + "/api/v1/codex/quota", headers=headers)) as resp:
                self.assertTrue(json.load(resp)["available"])
            self.assertEqual(calls["count"], 1)

            with urlopen(Request(root + "/api/v1/codex/quota?force=1", headers=headers)) as resp:
                self.assertTrue(json.load(resp)["available"])
            self.assertEqual(calls["count"], 2)
        finally:
            server.shutdown()
            server.server_close()
            thread.join()

        missing_reader = CodexLocalQuotaReader(binary_finder=lambda: None)
        res = missing_reader.read(force=True)
        self.assertFalse(res["available"])
        self.assertEqual(res["accounts"], [])
        self.assertTrue(res["error"])

    def test_fs_raw_supports_range_and_head(self):
        with tempfile.TemporaryDirectory() as tmp:
            sample = Path(tmp) / "clip.mp4"
            payload = bytes(range(256)) * 4  # 1024 bytes
            sample.write_bytes(payload)
            server = ThreadingHTTPServer(("127.0.0.1", 0), make_handler(StaticSource(), "test-secret"))
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                from urllib.parse import quote
                url = f"http://127.0.0.1:{server.server_port}/api/v1/fs/raw?path={quote(str(sample))}"
                with patch("native_server._fs_resolve", return_value=(sample, None)):
                    head_req = Request(url, headers={"Authorization": "Bearer test-secret"}, method="HEAD")
                    with urlopen(head_req) as resp:
                        self.assertEqual(resp.status, 200)
                        self.assertEqual(resp.headers.get("Accept-Ranges"), "bytes")
                        self.assertEqual(resp.headers.get("Content-Length"), str(len(payload)))
                        self.assertEqual(resp.read(), b"")

                    range_req = Request(url, headers={"Authorization": "Bearer test-secret", "Range": "bytes=10-29"})
                    with urlopen(range_req) as resp:
                        self.assertEqual(resp.status, 206)
                        self.assertEqual(resp.headers.get("Content-Range"), f"bytes 10-29/{len(payload)}")
                        self.assertEqual(resp.read(), payload[10:30])

                    bad_req = Request(url, headers={"Authorization": "Bearer test-secret", "Range": "bytes=5000-6000"})
                    with self.assertRaises(HTTPError) as err:
                        urlopen(bad_req)
                    self.assertEqual(err.exception.code, 416)
                    err.exception.close()
            finally:
                server.shutdown()
                server.server_close()
                thread.join()


if __name__ == "__main__":
    unittest.main()
