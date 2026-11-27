import json
import sys
import tempfile
import threading
import unittest
from datetime import datetime, timezone
from http.server import ThreadingHTTPServer
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "backend"))
from native_server import SnapshotSource, make_handler  # noqa: E402
from pricing import PriceBook  # noqa: E402
from remote_prices import RemotePriceCatalog, parse_litellm_catalog, parse_openrouter_catalog  # noqa: E402


class RemotePricesChecks(unittest.TestCase):
    def test_parsers_convert_per_token_to_per_1m(self):
        litellm = {
            "sample_spec": {"litellm_provider": "openai"},
            "openai/gpt-6-new": {
                "litellm_provider": "openai",
                "input_cost_per_token": 0.000002,
                "output_cost_per_token": 0.00001,
                "cache_read_input_token_cost": 0.0000002,
            },
        }
        parsed = parse_litellm_catalog(litellm)
        self.assertEqual(parsed["codex"]["models"]["gpt-6-new"], {
            "input": 2.0,
            "output": 10.0,
            "cacheRead": 0.2,
            "cacheWrite": 0.0,
        })

        openrouter = {
            "data": [
                {"id": "x-ai/grok-4.7-build", "pricing": {"prompt": "0.000003", "completion": "0.000015"}},
                {"id": "openrouter/auto", "pricing": {"prompt": "-1", "completion": "-1"}},
            ]
        }
        or_parsed = parse_openrouter_catalog(openrouter)
        self.assertEqual(or_parsed["grok"]["models"]["grok-4.7-build"]["input"], 3.0)
        self.assertNotIn("openrouter", or_parsed)

    def test_catalog_sync_fallback_and_pricebook_tier_suffix_strip(self):
        with tempfile.TemporaryDirectory() as directory:
            conf = Path(directory)
            cat = RemotePriceCatalog(conf)
            sample = {"xai/grok-4.7-build": {"litellm_provider": "xai", "input_cost_per_token": 0.000003, "output_cost_per_token": 0.000015}}
            with patch.object(RemotePriceCatalog, "_fetch_json", return_value=sample):
                synced = cat.sync(force=True)
            self.assertEqual(synced["source"], "litellm")
            self.assertEqual(synced["modelCount"], 1)

            # Verify fallback gracefully preserves cached catalog on network error
            with patch.object(RemotePriceCatalog, "_fetch_json", side_effect=OSError("offline")):
                again = cat.sync(force=True)
            self.assertEqual(again["modelCount"], 1)

            source = SnapshotSource(reader=None, config_dir=conf)
            _, _, merged = source._load_price_tables()
            book = PriceBook(merged)
            ts = datetime(2026, 11, 25, 10, tzinfo=timezone.utc).timestamp()
            # Official effort suffix strip on Antigravity transcript models
            hit = book.resolve("antigravity", "gemini-4-neon-medium", ts)
            self.assertIsNotNone(hit)
            self.assertEqual(hit[0]["input"], 3)
            # Remote Grok price synced
            grok_hit = book.resolve("grok", "grok-4.7-build", ts)
            self.assertIsNotNone(grok_hit)
            self.assertEqual(grok_hit[0]["output"], 15.0)


if __name__ == "__main__":
    unittest.main()
