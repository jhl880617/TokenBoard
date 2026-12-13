import json
import socket
import sys
import threading
import unittest
import tempfile
from unittest.mock import patch
from datetime import datetime, timezone
from http.server import ThreadingHTTPServer
from pathlib import Path
from urllib.error import HTTPError
from urllib.request import Request, urlopen

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "backend"))
from native_server import SnapshotSource, dashboard, make_handler, pulse_accounts, liangxin_balance, widget_snapshot, merge_schedules, parse_kiro_credits, kiro_usage
from native_usage import TZ
from pricing import PriceBook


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

    def test_independent_collectors_overlap(self):
        barrier = threading.Barrier(3, timeout=3)
        class Reader:
            def records(self, now):
                barrier.wait()
                return []
        with tempfile.TemporaryDirectory() as directory:
            source = SnapshotSource(reader=Reader(), config_dir=Path(directory))
            def account():
                barrier.wait()
                return None
            def balance():
                barrier.wait()
                return {"id": "test", "remainingAmount": 0}
            with patch('native_server.native_account_sources', return_value={"test": (account, 10, 4)}), patch.object(
                    source.source_store, 'fetchers', return_value={"test": balance}), patch.object(
                    source.source_store, "local_proxy_enabled", return_value=False):
                snapshot = source.read()
                self.assertEqual(snapshot["accounts"], [])
                self.assertEqual(snapshot["balances"][0]["remainingAmount"], 0)
                self.assertNotIn("staleSources", snapshot)


    def test_kiro_usage_counts_unique_turns_without_inventing_models(self):
        now = datetime(2026, 11, 5, 8, 0, tzinfo=timezone.utc)
        with tempfile.TemporaryDirectory() as directory:
            session = Path(directory) / "workspace" / "sess_test"
            session.mkdir(parents=True)
            def event(turn, stamp, credits, ids):
                return {"timestamp": stamp, "payload": {"type": "usage_summary", "turnId": turn,
                    "executionId": "run", "requestIds": ids,
                    "promptTurnSummaries": [{"unit": "credit", "usage": credits}]}}
            first = event("1", "2026-11-05T07:00:00Z", 0.25, ["a", "b", "a"])
            previous = event("2", "2026-11-03T07:00:00Z", 0.5, ["c"])
            command = {"timestamp": "2026-11-05T07:01:00Z", "payload": {"type": "user", "content": "/usage"}}
            start = {"timestamp": "2026-11-05T07:01:00Z", "payload": {"type": "turn_start", "turnId": "3"}}
            check = event("3", "2026-11-05T07:02:00Z", 0, ["ignored"])
            (session / "messages.jsonl").write_text("\n".join(map(json.dumps, [first, first, previous, command, start, check])) + "\n{broken", encoding="utf-8")
            periods = {x["period"]: x for x in kiro_usage(now, directory)}
            self.assertEqual(periods["今日"]["credits"], 0.25)
            self.assertEqual(periods["今日"]["requests"], 2)
            self.assertEqual(periods["本周"]["credits"], 0.75)
            self.assertEqual(periods["本月"]["turns"], 2)
            self.assertEqual(periods["今日"]["models"][0]["name"], "未知模型")

    def test_kiro_plan_credits_and_unavailable_fallback(self):
        credits = parse_kiro_credits("Credits (3.48 of 50 covered in plan), 7.0%")
        self.assertEqual(credits, {"used": 3.48, "total": 50, "remaining": 46.52})
        self.assertIsNone(parse_kiro_credits("usage unavailable"))
        self.assertIsNone(parse_kiro_credits("Credits (1 of 0 covered in plan)"))
        account = {"provider": "kiro", "windows": [{"kind": "monthly", "usedFraction": 0.2}]}
        fallback, _ = pulse_accounts({"accounts": [account]})
        self.assertAlmostEqual(fallback[0]["windows"][0]["remaining"], 0.8)
        self.assertNotIn("creditRemaining", fallback[0])
        account["kiroCredits"] = credits
        result, _ = pulse_accounts({"accounts": [account]})
        self.assertEqual(result[0]["creditRemaining"], 46.52)
        self.assertAlmostEqual(result[0]["windows"][0]["remaining"], 46.52 / 50)

    def test_hidden_accounts_filters_quota_cards(self):
        with tempfile.TemporaryDirectory() as tmp:
            conf = Path(tmp)
            (conf / "code-config.json").write_text(json.dumps({"hiddenAccounts": ["Codex"]}), encoding="utf-8")
            source = SnapshotSource(reader=None, config_dir=conf)
            self.assertEqual(source._hidden_account_ids(), {"codex"})
            with patch("native_server.native_account_sources", return_value={
                    "codex": (lambda: {"id": "codex"}, 0, 1), "grok": (lambda: {"id": "grok"}, 0, 1)
            }), patch.object(source.source_store, "local_proxy_enabled", return_value=False):
                accounts = source._refresh()["accounts"]
            self.assertEqual([a["id"] for a in accounts], ["grok"])

    def test_failed_refresh_is_coalesced_then_retried(self):
        source = SnapshotSource(reader=None)
        with patch('native_server.time.monotonic', return_value=100), patch.object(source, '_refresh', return_value={'generatedAt': 'first'}):
            self.assertEqual(source.read()['generatedAt'], 'first')
        with patch('native_server.time.monotonic', return_value=104), patch.object(source, '_refresh', side_effect=TimeoutError) as refresh:
            self.assertTrue(source.read()['isStale'])
            self.assertEqual(refresh.call_count, 1)
        with patch('native_server.time.monotonic', return_value=105), patch.object(source, '_refresh') as refresh:
            self.assertTrue(source.read()['isStale'])
            refresh.assert_not_called()
        with patch('native_server.time.monotonic', return_value=108), patch.object(source, '_refresh', return_value={'generatedAt': 'second'}):
            self.assertEqual(source.read()['generatedAt'], 'second')

    def test_source_returns_marked_stale_snapshot_after_refresh_failure(self):
        source = SnapshotSource(reader=None)
        with patch.object(source, "_refresh", return_value={"generatedAt": "2026-10-28T10:00:00Z", "accounts": []}):
            first = source.read()
        source._last_at = -100
        with patch.object(source, "_refresh", side_effect=TimeoutError("upstream timeout")):
            stale = source.read()
        self.assertEqual(stale["generatedAt"], first["generatedAt"])
        self.assertTrue(stale["isStale"])
        self.assertNotIn("isStale", first)
        empty = SnapshotSource(reader=None)
        with patch.object(empty, "_refresh", side_effect=TimeoutError("upstream timeout")):
            with self.assertRaises(TimeoutError): empty.read()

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

    def test_provider_metadata_and_liangxin_expiration(self):
        pulse = {"accounts": [
            {"provider": "grok", "name": "Grok", "plan": "SuperGrok", "observedAt": "2026-10-27T12:34:56Z",
             "windows": [{"kind": "weekly", "usedPercent": 10}]},
            {"provider": "workbuddy", "name": "WorkBuddy", "plan": "Pro", "observedAt": "2026-10-27T12:34:56Z",
             "balance": {"remaining": 80, "denominator": 100}},
            {"provider": "deepSeek", "name": "DeepSeek", "creditBalance": "¥9.41",
             "observedAt": "2026-10-27T12:35:00Z", "windows": []}]}
        accounts, balances = pulse_accounts(pulse)
        self.assertEqual(accounts[0]["observedAt"], "2026-10-27T12:34:56Z")
        self.assertEqual(balances[0]["plan"], "Pro")
        self.assertEqual(balances[0]["observedAt"], "2026-10-27T12:34:56Z")
        self.assertEqual(balances[1]["id"], "deepseek")
        self.assertEqual(balances[1]["value"], "9.41")
        self.assertEqual(balances[1]["unit"], "CNY")
        self.assertEqual(balances[1]["caption"], "账户余额")
        self.assertIsNone(balances[1]["totalAmount"])

        class Response:
            headers = {"subscription-userinfo": "upload=1; download=2; total=100; expire=1795795200"}
            def __enter__(self): return self
            def __exit__(self, *args): return None
        with tempfile.TemporaryDirectory() as directory:
            config = Path(directory) / "liangxin.json"
            config.write_text(json.dumps({"url": "https://example.com/subscription"}))
            with patch("native_server.build_opener") as opener:
                opener.return_value.open.return_value = Response()
                result = liangxin_balance(config)
        self.assertIsNotNone(result["observedAt"])
        self.assertEqual(result["expiresAt"], "2026-11-27T16:00:00Z")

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

    def test_real_quota_and_unpriced_usage(self):
        now = datetime(2026, 10, 27, 10, tzinfo=timezone.utc)
        pulse = {"accounts": [{"provider": "grok", "name": "Grok", "windows": [
            {"id": "w", "kind": "weekly", "usedPercent": 8, "resetsAt": "2026-10-30T00:00:00Z"}]}]}
        rows = [{"at": now.timestamp(), "model": "WorkBuddy/sample", "input": 100,
                 "output": 20, "cache_read": 30, "cache_write": 0, "reasoning": 5, "total": 120}]
        data = dashboard(pulse, rows, now, PriceBook({}), None)
        self.assertEqual(data["accounts"][0]["windows"][0]["remaining"], 0.92)
        self.assertEqual(data["accounts"][0]["windows"][0]["kind"], "weekly")
        self.assertEqual(data["accounts"][0]["windows"][0]["resetAt"], "2026-10-30T00:00:00Z")
        model = data["usage"][0]["models"][0]
        self.assertEqual(model["providerID"], "workbuddy")
        self.assertIsNone(model["estimatedCostUSD"])
        self.assertEqual(model["reasoningTokens"], 5)

    def test_official_price_bands_and_workbuddy_points(self):
        prices = json.loads((Path(__file__).resolve().parents[1] / "backend/official_prices.json").read_text())
        prices["schedules"] = {"utc-peak": {"peakDays": [1, 2, 3, 4, 5],
                                             "peakRanges": [["09:00", "12:00"], ["14:00", "18:00"]]}}
        book = PriceBook(prices)
        peak = datetime(2026, 10, 27, 2, tzinfo=timezone.utc)
        offpeak = datetime(2026, 10, 27, 12, tzinfo=timezone.utc)
        name = "deepseek-deepseek-v4.1-flash-fast"
        self.assertEqual(book.resolve("command-code", name, peak.timestamp())[0]["output"], 1.16)
        self.assertEqual(book.resolve("command-code", name, offpeak.timestamp())[0]["output"], 0.58)
        row = {"at": peak.timestamp(), "model": "WorkBuddy/kimi-k3.1-pro", "input": 100,
               "output": 20, "cache_read": 30, "cache_write": 0, "reasoning": 5, "total": 120}
        pulse = {"accounts": [{"provider": "workbuddy", "balance": {"remaining": 80, "denominator": 100}}]}
        data = dashboard(pulse, [row], peak, book, None, {"today": {"kimi-k3.1-pro": 1.5}})
        model = data["usage"][0]["models"][0]
        self.assertIsNotNone(model["estimatedCostUSD"])
        self.assertEqual(model["estimatedPoints"], 1.5)
        self.assertEqual(data["balances"][0]["unit"], "积分")
        self.assertEqual(data["balances"][0]["remainingAmount"], 80)

    def test_widget_contract_preserves_windows_and_unknown_values(self):
        pulse = {"accounts": [
            {"provider": "codex", "windows": [
                {"kind": "fiveHour", "usedPercent": 25, "resetsAt": "2026-10-28T15:00:00Z"},
                {"kind": "weekly", "usedPercent": 40}, {"kind": "monthly", "usedPercent": 50}]},
            {"provider": "grok", "windows": [{"kind": "weekly"}]},
            {"provider": "workbuddy", "balance": {"remaining": 80, "denominator": 100}},
        ]}
        now = datetime(2026, 10, 28, 10, tzinfo=timezone.utc)
        unknown = {"id": "relay", "name": "Relay", "value": "12", "unit": "USD",
                   "caption": "余额", "remainingAmount": None, "totalAmount": None}
        result = widget_snapshot(dashboard(pulse, [], now, PriceBook({}), unknown))
        self.assertEqual([w["kind"] for w in result["accounts"][0]["windows"]],
                         ["fiveHour", "weekly", "monthly"])
        self.assertEqual(result["accounts"][0]["windows"][0]["resetAt"], "2026-10-28T15:00:00Z")
        self.assertIsNone(result["accounts"][1]["windows"][0]["remaining"])
        self.assertEqual(result["balances"][0]["totalAmount"], 100)
        self.assertIsNone(result["balances"][1]["totalAmount"])
        self.assertNotIn("usage", result)

    def test_deepseek_official_peak_offpeak_and_holiday_prices(self):
        prices = json.loads((Path(__file__).resolve().parents[1] / "backend/official_prices.json").read_text())
        prices["schedules"] = merge_schedules(prices.get("schedules"), {
            "deepseek": {"holidays": ["2026-09-25", "2026-10-01"]}
        })
        book = PriceBook(prices)
        peak = datetime(2026, 11, 2, 10, tzinfo=TZ)
        offpeak = datetime(2026, 11, 2, 12, tzinfo=TZ)
        weekend = datetime(2026, 11, 7, 10, tzinfo=TZ)
        holiday = datetime(2026, 10, 5, 10, tzinfo=TZ)
        expected_peak = {"input": 0.3, "output": 1.2, "cacheRead": 0.006, "cacheWrite": 0}
        expected_offpeak = {"input": 0.15, "output": 0.6, "cacheRead": 0.003, "cacheWrite": 0}
        for at, expected in ((peak, expected_peak), (offpeak, expected_offpeak),
                             (weekend, expected_offpeak), (holiday, expected_offpeak)):
            rates, currency, _ = book.resolve("deepseek", "deepseek-flash", at.timestamp())
            self.assertEqual(currency, "USD")
            self.assertEqual(rates, expected)
        self.assertEqual(book.resolve("deepseek", "deepseek-v4-flash", peak.timestamp())[0], expected_peak)
        self.assertEqual(book.resolve("deepseek", "deepseek-v4-pro", peak.timestamp())[0],
                         {"input": 1.32, "output": 3.96, "cacheRead": 0.044, "cacheWrite": 0})

    def test_prices_endpoints_unpriced_and_custom_override_persistence(self):
        with tempfile.TemporaryDirectory() as directory:
            conf = Path(directory)
            now = datetime(2026, 11, 24, 10, tzinfo=timezone.utc)

            class FakeReader:
                def records(self, current=None):
                    return [{
                        "at": now.timestamp(),
                        "model": "antigravity/gemini-pro-orchestrator-neon",
                        "provider": "antigravity",
                        "price_provider": "antigravity",
                        "channel": "antigravity",
                        "input": 1_000_000,
                        "output": 500_000,
                        "cache_read": 0,
                        "cache_write": 0,
                        "reasoning": 0,
                        "total": 1_500_000,
                        "requests": 2,
                    }]

            source = SnapshotSource(reader=FakeReader(), config_dir=conf)
            pulse = {"accounts": []}

            def fake_refresh(*, force=False):
                _, _, prices = source._load_price_tables()
                return dashboard(pulse, source.reader.records(now), now, PriceBook(prices), None)

            source._refresh = fake_refresh
            server = ThreadingHTTPServer(("127.0.0.1", 0), make_handler(source, "secret-token-at-least-32-chars"))
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                root = f"http://127.0.0.1:{server.server_port}"
                headers = {"Authorization": "Bearer secret-token-at-least-32-chars", "Content-Type": "application/json"}
                with urlopen(Request(root + "/api/v1/prices", headers=headers)) as resp:
                    initial = json.load(resp)
                self.assertEqual(len(initial["unpriced"]), 1)
                self.assertEqual(initial["unpriced"][0]["model"], "gemini-pro-orchestrator-neon")

                put_body = json.dumps({
                    "provider": "antigravity",
                    "model": "gemini-pro-orchestrator-neon",
                    "currency": "USD",
                    "input": 2.0,
                    "output": 10.0,
                    "cacheRead": 0.1,
                    "cacheWrite": 0.0,
                }).encode("utf-8")
                with urlopen(Request(root + "/api/v1/prices", data=put_body, method="PUT", headers=headers)) as resp:
                    updated = json.load(resp)
                self.assertEqual(updated["unpriced"], [])
                self.assertEqual(len(updated["custom"]), 1)
                snap_model = source.read()["usage"][0]["models"][0]
                self.assertAlmostEqual(snap_model["estimatedCostUSD"], 7.0)

                del_body = json.dumps({"provider": "antigravity", "model": "gemini-pro-orchestrator-neon"}).encode("utf-8")
                with urlopen(Request(root + "/api/v1/prices", data=del_body, method="DELETE", headers=headers)) as resp:
                    reverted = json.load(resp)
                self.assertEqual(reverted["custom"], [])
                self.assertEqual(len(reverted["unpriced"]), 1)
            finally:
                server.shutdown()
                server.server_close()
                thread.join()

    def test_package_import_and_cny_custom_price_without_explicit_fx(self):
        import importlib

        repo_root = str(Path(__file__).resolve().parents[1])
        if repo_root not in sys.path:
            sys.path.insert(0, repo_root)
        pkg_mod = importlib.import_module("backend.native_server")
        self.assertTrue(callable(getattr(pkg_mod, "make_handler", None)))

        now = datetime(2026, 11, 5, 8, 0, tzinfo=timezone.utc)
        book = PriceBook({
            "providers": {
                "customrelay": {
                    "currency": "CNY",
                    "models": {
                        "demo-cny-model": {"input": 7.0, "output": 14.0, "cacheRead": 0.0, "cacheWrite": 0.0},
                    },
                }
            }
        })
        rows = [{
            "at": now.timestamp(),
            "channel": "customrelay",
            "provider": "customrelay",
            "model": "demo-cny-model",
            "input": 1_000_000,
            "output": 1_000_000,
            "cache_read": 0,
            "cache_write": 0,
            "reasoning": 0,
            "total": 2_000_000,
        }]
        data = dashboard({"accounts": []}, rows, now, book, None)
        model = data["usage"][0]["models"][0]
        self.assertAlmostEqual(model["estimatedCostUSD"], 3.0)


if __name__ == "__main__":
    unittest.main()
