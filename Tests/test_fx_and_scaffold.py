"""价格库自动补齐：脚手架后缀、汇率自动拉取、payload 字段。"""
import json
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "backend"))
sys.path.insert(0, str(ROOT))

from fx_rates import FxRateStore, parse_fx_payload  # noqa: E402
from pricing import PriceBook, _candidate_keys  # noqa: E402


class ScaffoldSuffixChecks(unittest.TestCase):
    def test_build_suffix_reaches_base_model(self):
        keys = _candidate_keys("grok-4.7-build")
        self.assertIn("grok-4.7", keys)
        self.assertIn("grok-4.7-build", keys)

    def test_tiered_suffix_reaches_base_model(self):
        keys = _candidate_keys("gemini-4-hydrogen-tiered-high")
        self.assertIn("gemini-4-hydrogen", keys)

    def test_provider_prefix_and_version_separator(self):
        keys = _candidate_keys("grok/grok-4.7-build")
        self.assertIn("grok-4.7", keys)
        self.assertIn("grok-4-7", keys)

    def test_pricebook_resolves_cli_alias(self):
        table = {
            "providers": {
                "grok": {"currency": "USD", "models": {"grok-4.7": {"input": 2.0, "output": 6.0, "cacheRead": 0.5}}},
                "antigravity": {"currency": "USD", "models": {"gemini-4-hydrogen": {"input": 3.0, "output": 15.0}}},
            },
            "fx_usd_cny": 6.67,
        }
        book = PriceBook(table)
        self.assertEqual(book.resolve("grok", "grok-4.7-build", 0)[0],
                         {"input": 2.0, "output": 6.0, "cacheRead": 0.5, "cacheWrite": 0})
        self.assertEqual(book.resolve("antigravity", "gemini-4-hydrogen-tiered-high", 0)[0],
                         {"input": 3.0, "output": 15.0, "cacheRead": 0, "cacheWrite": 0})

    def test_unknown_alias_still_misses(self):
        book = PriceBook({"providers": {"antigravity": {"currency": "USD", "models": {"gemini-4-neon": {"input": 1, "output": 2}}}}})
        self.assertIsNone(book.resolve("antigravity", "gemini-pro-orchestrator-neon", 0))


class FxRateChecks(unittest.TestCase):
    def test_parse_payload(self):
        self.assertEqual(parse_fx_payload({"result": "success", "rates": {"CNY": 6.670928}}), 6.670928)
        self.assertIsNone(parse_fx_payload({"rates": {"CNY": 0}}))
        self.assertIsNone(parse_fx_payload({"rates": {"CNY": "abc"}}))
        self.assertIsNone(parse_fx_payload({"rates": {}}))
        self.assertIsNone(parse_fx_payload(None))

    def test_sync_persists_rate_and_keeps_providers(self):
        with tempfile.TemporaryDirectory() as directory:
            conf = Path(directory)
            (conf / "custom_prices.json").write_text(
                json.dumps({"providers": {"workbuddy": {"models": {"x": {"input": 1, "output": 2}}}}}),
                encoding="utf-8",
            )
            store = FxRateStore(conf, fetch=lambda: 6.6544)
            self.assertEqual(store.load()["rate"], None)
            self.assertTrue(store.needs_sync())

            state = store.sync()
            self.assertEqual(state["rate"], 6.6544)
            self.assertEqual(state["source"], "open.er-api.com")
            self.assertIsNotNone(state["updatedAtEpoch"])
            self.assertFalse(store.needs_sync())

            doc = json.loads((conf / "custom_prices.json").read_text(encoding="utf-8"))
            self.assertIn("workbuddy", doc["providers"])
            self.assertEqual(doc["fx_usd_cny"], 6.6544)
            self.assertEqual((conf / "custom_prices.json").stat().st_mode & 0o777, 0o600)

    def test_failed_fetch_keeps_previous_rate(self):
        with tempfile.TemporaryDirectory() as directory:
            conf = Path(directory)
            store = FxRateStore(conf, fetch=lambda: 6.65)
            store.sync()
            broken = FxRateStore(conf, fetch=lambda: None, ttl_seconds=0)
            self.assertEqual(broken.sync()["rate"], 6.65)

    def test_fetch_exception_is_swallowed(self):
        def boom():
            raise TimeoutError("timed out")

        with tempfile.TemporaryDirectory() as directory:
            store = FxRateStore(Path(directory), fetch=boom)
            self.assertIsNone(store.sync()["rate"])

    def test_pricebook_reads_persisted_fx(self):
        with tempfile.TemporaryDirectory() as directory:
            conf = Path(directory)
            FxRateStore(conf, fetch=lambda: 6.67).sync()
            table = json.loads((conf / "custom_prices.json").read_text(encoding="utf-8"))
            self.assertEqual(PriceBook(table).fx, 6.67)


class PricesPayloadChecks(unittest.TestCase):
    def test_payload_exposes_remote_rows_and_fx_meta(self):
        from native_server import SnapshotSource

        with tempfile.TemporaryDirectory() as directory:
            conf = Path(directory)
            (conf / "remote_prices_cache.json").write_text(json.dumps({
                "syncedAt": "2026-11-28T05:33:51Z",
                "source": "litellm",
                "modelCount": 1,
                "providers": {"grok": {"currency": "USD", "models": {"grok-4.7": {
                    "input": 2.0, "output": 6.0, "cacheRead": 0.5, "cacheWrite": 0}}}},
            }), encoding="utf-8")

            class StubReader:
                def read(self):
                    return {"usage": [], "dailyActivity": {"days": []}}

            source = SnapshotSource(StubReader(), config_dir=conf)
            source.fx_store = FxRateStore(conf, fetch=lambda: 6.67)
            source.fx_store.sync()

            payload = source.prices_payload()
            self.assertEqual(payload["fxUsdCny"], 6.67)
            self.assertEqual(payload["fxSource"], "open.er-api.com")
            self.assertIsNotNone(payload["fxUpdatedAt"])
            self.assertEqual(payload["remoteModelCount"], 1)
            self.assertEqual(payload["remote"][0]["model"], "grok-4.7")
            self.assertEqual(payload["remote"][0]["source"], "litellm")
            # builtin 优先：官方表里已有的 provider/model 不再重复列在 remote 里
            builtin_keys = {(row["provider"].casefold(), row["model"].casefold()) for row in payload["official"]}
            remote_keys = {(row["provider"].casefold(), row["model"].casefold()) for row in payload["remote"]}
            self.assertFalse(builtin_keys & remote_keys)


if __name__ == "__main__":
    unittest.main()
