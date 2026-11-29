import json
import os
import subprocess
import sys
import tempfile
import unittest
from datetime import datetime, timezone
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "backend"))
import quota_collectors as qc  # noqa: E402
from quota_collectors import collect_codex_account, collect_workbuddy_status  # noqa: E402
from workbuddy_points import WorkBuddyPoints  # noqa: E402


class QuotaCollectorsChecks(unittest.TestCase):
    def setUp(self):
        qc._CLI_CACHE.clear()
        qc._LAST_GOOD_ACCOUNTS.clear()
        qc._AGY_STATE.update({"value": None, "updated": 0.0, "thread": None, "issue": None})

    def tearDown(self):
        qc._CLI_CACHE.clear()
        qc._LAST_GOOD_ACCOUNTS.clear()
        qc._AGY_STATE.update({"value": None, "updated": 0.0, "thread": None, "issue": None})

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
            acc = collect_codex_account(
                codex_cli="/nonexistent/codex",
                sessions_dir=sessions,
            )
            self.assertIsNotNone(acc)
            self.assertEqual(acc["id"], "codex")
            self.assertEqual(acc["plan"], "Plus")
            self.assertAlmostEqual(acc["windows"][0]["remaining"], 0.85)
            self.assertAlmostEqual(acc["windows"][1]["remaining"], 0.20)

            self.assertIsNone(collect_codex_account(
                codex_cli="/nonexistent/codex",
                sessions_dir=Path(directory) / "missing",
            ))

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


class OfficialCLIComplianceChecks(unittest.TestCase):
    """确保所有额度只通过官方 CLI 命令或本地日志获取，绝不读取 OAuth 凭证文件或直连私有端点。"""

    def setUp(self):
        qc._CLI_CACHE.clear()
        qc._LAST_GOOD_ACCOUNTS.clear()
        qc._AGY_STATE.update({"value": None, "updated": 0.0, "thread": None, "issue": None})

    def tearDown(self):
        qc._CLI_CACHE.clear()
        qc._LAST_GOOD_ACCOUNTS.clear()
        qc._AGY_STATE.update({"value": None, "updated": 0.0, "thread": None, "issue": None})

    def test_no_credential_scraping_or_private_endpoints_in_source(self):
        source = (Path(__file__).resolve().parents[1] / "backend" / "quota_collectors.py").read_text(encoding="utf-8")
        for forbidden in ("v1internal", "wham/usage", "cli-chat-proxy.grok.com", "oauth_creds.json", "auth.json", "urllib"):
            self.assertNotIn(forbidden, source)

    def test_grok_cli_usage_unsupported_returns_none_and_json_parses(self):
        with tempfile.TemporaryDirectory() as directory:
            fake_cli = Path(directory) / "grok"
            fake_cli.write_text("#!/bin/sh\nexit 1\n", encoding="utf-8")
            os.chmod(fake_cli, 0o755)

            unsupported = subprocess.CompletedProcess(
                [str(fake_cli), "usage", "--json"], 1, b"",
                b"Error: `grok usage` can't show your plan's usage here yet. Run /usage inside grok instead.\n",
            )
            with mock.patch.object(qc.subprocess, "run", return_value=unsupported):
                self.assertIsNone(qc.collect_grok_account(grok_cli=str(fake_cli)))

            qc._CLI_CACHE.clear()
            ok_payload = json.dumps({
                "subscription_tier_display": "X Premium",
                "config": {"creditUsagePercent": 28, "billingPeriodEnd": "2026-12-02T08:46:21Z"},
            }).encode("utf-8")
            supported = subprocess.CompletedProcess([str(fake_cli), "usage", "--json"], 0, ok_payload, b"")
            with mock.patch.object(qc.subprocess, "run", return_value=supported):
                acc = qc.collect_grok_account(grok_cli=str(fake_cli))
            self.assertIsNotNone(acc)
            self.assertEqual(acc["id"], "grok")
            self.assertEqual(acc["plan"], "X Premium")
            self.assertAlmostEqual(acc["windows"][0]["remaining"], 0.72)
            self.assertEqual(acc["windows"][0]["resetAt"], "2026-12-02T08:46:21Z")

            qc._CLI_CACHE.clear()
            missing_payload = json.dumps({"plan": "X Premium", "currentPeriod": {}}).encode("utf-8")
            missing = subprocess.CompletedProcess([str(fake_cli), "usage", "--json"], 0, missing_payload, b"")
            with mock.patch.object(qc.subprocess, "run", return_value=missing):
                issue = qc.collect_grok_account(grok_cli=str(fake_cli))
            self.assertIsNotNone(issue)
            self.assertEqual(issue["windows"], [])
            self.assertEqual(issue["statusCode"], "upstream_missing_data")
            self.assertEqual(issue["statusMessage"], "官方未下发额度")

    def test_antigravity_cli_json_and_table_parsing(self):
        json_output = json.dumps({
            "status": "SUCCESS",
            "command": {
                "name": "usage",
                "data": {
                    "groups": [
                        {
                            "name": "Gemini Models",
                            "buckets": [
                                {"id": "gemini-weekly", "window": "weekly", "remaining_fraction": 0.2477, "reset_time": "2026-12-03T14:23:09Z"},
                                {"id": "gemini-5h", "window": "5h", "remaining_fraction": 0.6849, "reset_time": "2026-11-29T07:17:47Z"},
                            ],
                        },
                        {
                            "name": "Claude and GPT models",
                            "buckets": [
                                {"id": "3p-weekly", "window": "weekly", "remaining_fraction": 1.0, "reset_time": "1970-01-01T00:00:00Z"},
                            ],
                        },
                    ]
                },
            },
        })
        ag = qc.parse_antigravity_usage(json_output)
        self.assertIsNotNone(ag)
        self.assertEqual(ag["plan"], "")
        windows = {w["id"]: w for w in ag["windows"]}
        self.assertEqual(list(windows), ["gemini-5h", "gemini-weekly"])
        self.assertAlmostEqual(windows["gemini-5h"]["remaining"], 0.6849)
        self.assertAlmostEqual(windows["gemini-weekly"]["remaining"], 0.2477)

        table_output = (
            "Gemini Models\tWeekly Limit Remaining\t59%\t2026-12-03T14:23:09Z\n"
            "Gemini Models\tFive Hour Limit Remaining\t92%\t2026-11-28T06:33:28Z\n"
            "Claude and GPT models\tWeekly Limit Remaining\t100%\t1970-01-01T00:00:00Z\n"
            "Claude and GPT models\tFive Hour Limit Remaining\t100%\t1970-01-01T00:00:00Z\n"
        )
        acc = qc.parse_antigravity_usage(table_output)
        self.assertIsNotNone(acc)
        self.assertEqual(acc["plan"], "")
        t_windows = {w["id"]: w for w in acc["windows"]}
        self.assertEqual(list(t_windows), ["gemini-5h", "gemini-weekly"])
        self.assertAlmostEqual(t_windows["gemini-5h"]["remaining"], 0.92)
        self.assertEqual(t_windows["gemini-weekly"]["resetAt"], "2026-12-03T14:23:09Z")
        self.assertIsNone(qc.parse_antigravity_usage("Usage unavailable"))

    def test_antigravity_cached_and_issue_state(self):
        qc._AGY_STATE.update({
            "value": {"id": "antigravity", "name": "Antigravity", "plan": "", "symbol": "circle", "windows": []},
            "updated": 1e12,
            "thread": None,
            "issue": None,
        })
        acc = qc.collect_antigravity_account()
        self.assertIsNotNone(acc)
        self.assertEqual(acc["id"], "antigravity")

        qc._AGY_STATE.update({
            "value": None,
            "updated": qc.time.monotonic(),
            "thread": None,
            "issue": ("upstream_missing_data", "官方未下发额度"),
        })
        issue = qc.collect_antigravity_account()
        self.assertIsNotNone(issue)
        self.assertEqual(issue["windows"], [])
        self.assertEqual(issue["statusMessage"], "官方未下发额度")


if __name__ == "__main__":
    unittest.main()
