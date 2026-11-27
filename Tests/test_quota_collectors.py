import json
import sys
import tempfile
import unittest
from datetime import datetime, timezone
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "backend"))
from quota_collectors import collect_codex_account, collect_workbuddy_status  # noqa: E402
from workbuddy_points import WorkBuddyPoints  # noqa: E402


class QuotaCollectorsChecks(unittest.TestCase):
    def test_codex_jsonl_fallback_when_cli_absent(self):
        with tempfile.TemporaryDirectory() as directory:
            sessions = Path(directory)
            f = sessions / "rollout.jsonl"
            f.write_text(json.dumps({
                "timestamp": "2026-11-25T02:00:00Z",
                "type": "event_msg",
                "payload": {
                    "type": "token_count",
                    "rate_limits": {
                        "plan_type": "plus",
                        "primary": {"used_percent": 15, "window_minutes": 300, "resets_at": 1795585753},
                        "secondary": {"used_percent": 80, "window_minutes": 10080, "resets_at": 1795596277},
                    },
                },
            }) + "\n", encoding="utf-8")
            acc = collect_codex_account(codex_cli="/nonexistent/codex", sessions_dir=sessions)
            self.assertIsNotNone(acc)
            self.assertEqual(acc["id"], "codex")
            self.assertEqual(acc["plan"], "Plus")
            self.assertAlmostEqual(acc["windows"][0]["remaining"], 0.85)
            self.assertAlmostEqual(acc["windows"][1]["remaining"], 0.20)

            self.assertIsNone(collect_codex_account(codex_cli="/nonexistent/codex", sessions_dir=Path(directory) / "missing"))

    def test_workbuddy_status_direct_and_points_integration(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            status_path = root / "workbuddy-status.json"
            status_path.write_text(json.dumps({
                "updatedAt": 1795575091,
                "accounts": [{
                    "state": "active",
                    "planLabel": "体验版",
                    "quotaTotal": 4050,
                    "quotaRemaining": 2137.13,
                    "lastRefreshTime": "2026-11-25T02:51:31Z",
                }],
                "modelCatalog": [{"id": "deepseek-v4.1-flash", "cnMultiplier": "1x"}],
            }), encoding="utf-8")
            bal, snap = collect_workbuddy_status(status_path)
            self.assertEqual((bal["id"], bal["unit"], bal["remainingAmount"], bal["totalAmount"]), ("workbuddy", "积分", 2137.13, 4050.0))
            tracker = WorkBuddyPoints(root / "points.sqlite3", status_path, root / "missing.json")
            out = tracker.calculate([], snap, datetime(2026, 11, 25, 3, 0, tzinfo=timezone.utc))
            self.assertIn("today", out)


if __name__ == "__main__":
    unittest.main()
