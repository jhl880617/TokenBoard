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
            import quota_collectors as _qc
            _qc._ENDPOINT_CACHE.clear()
            acc = collect_codex_account(
                codex_cli="/nonexistent/codex",
                sessions_dir=sessions,
                auth_path=sessions / "no-auth.json",
            )
            self.assertIsNotNone(acc)
            self.assertEqual(acc["id"], "codex")
            self.assertEqual(acc["plan"], "Plus")
            self.assertAlmostEqual(acc["windows"][0]["remaining"], 0.85)
            self.assertAlmostEqual(acc["windows"][1]["remaining"], 0.20)

            self.assertIsNone(collect_codex_account(
                codex_cli="/nonexistent/codex",
                sessions_dir=Path(directory) / "missing",
                auth_path=Path(directory) / "no-auth.json",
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


if __name__ == "__main__":
    unittest.main()


class EndpointQuotaChecks(unittest.TestCase):
    """Grok / Antigravity / Codex 官方额度端点：只靠登录态，不需要 API Key。"""

    def setUp(self):
        import os as _os
        from unittest import mock
        self.os = _os
        self.mock = mock
        sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "backend"))
        import quota_collectors as qc
        self.qc = qc
        qc._ENDPOINT_CACHE.clear()
        qc._LAST_GOOD_ACCOUNTS.clear()
        qc._GROK_PLAN_CACHE.clear()
        qc._LAST_HTTP_ERROR.error = None

    def tearDown(self):
        self.qc._ENDPOINT_CACHE.clear()
        self.qc._LAST_GOOD_ACCOUNTS.clear()
        self.qc._GROK_PLAN_CACHE.clear()
        self.qc._LAST_HTTP_ERROR.error = None

    def test_grok_billing_credits(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "auth.json").write_text(json.dumps({"tokens": {"access_token": "abc"}}), encoding="utf-8")
            seen = {}

            def fake_http(url, **kwargs):
                seen["url"] = url
                seen["token"] = kwargs.get("token")
                return {"creditUsagePercent": 28, "plan": "X Premium", "periodEnd": 1796201181}

            with self.mock.patch.object(self.qc, "_http_json", fake_http):
                acc = self.qc.collect_grok_account(root)
            self.assertIsNotNone(acc)
            self.assertEqual(acc["id"], "grok")
            self.assertEqual(acc["plan"], "X Premium")
            self.assertEqual(seen["token"], "abc")
            self.assertIn("/v1/billing", seen["url"])
            self.assertAlmostEqual(acc["windows"][0]["remaining"], 0.72)
            self.assertEqual(acc["windows"][0]["id"], "weekly-0")
            self.assertEqual(acc["windows"][0]["resetAt"], "2026-12-02T08:46:21Z")

    def test_grok_without_login_or_percentage(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.assertIsNone(self.qc.collect_grok_account(root))
            (root / "auth.json").write_text(json.dumps({"access_token": "abc"}), encoding="utf-8")
            with self.mock.patch.object(self.qc, "_http_json", lambda *a, **k: {"creditUsagePercent": 40}):
                self.qc._ENDPOINT_CACHE.clear()
                acc = self.qc.collect_grok_account(root)
            self.assertAlmostEqual(acc["windows"][0]["remaining"], 0.6)
            # 官方 200 但未下发 creditUsagePercent 时，不隐藏卡片，而是带官方状态说明返回空窗口卡
            with self.mock.patch.object(self.qc, "_http_json", lambda *a, **k: {"plan": "X Premium", "currentPeriod": {}}):
                self.qc._ENDPOINT_CACHE.clear()
                issue_acc = self.qc.collect_grok_account(root)
            self.assertIsNotNone(issue_acc)
            self.assertEqual(issue_acc["id"], "grok")
            self.assertEqual(issue_acc["plan"], "X Premium")
            self.assertEqual(issue_acc["windows"], [])
            self.assertEqual(issue_acc["statusCode"], "upstream_missing_data")
            self.assertEqual(issue_acc["statusMessage"], "官方未下发额度")

    def test_grok_upstream_http_error_vs_network_error(self):
        import urllib.error

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "auth.json").write_text(json.dumps({"access_token": "abc"}), encoding="utf-8")

            def raise_401(*args, **kwargs):
                raise urllib.error.HTTPError("https://cli-chat-proxy.grok.com/v1/billing", 401, "Unauthorized", {}, None)

            with self.mock.patch.object(self.qc.urllib.request, "urlopen", side_effect=raise_401):
                acc = self.qc.collect_grok_account(root)
            self.assertIsNotNone(acc)
            self.assertEqual(acc["windows"], [])
            self.assertEqual(acc["statusCode"], "upstream_auth")
            self.assertEqual(acc["statusMessage"], "官方凭证失效")

            def raise_network(*args, **kwargs):
                raise urllib.error.URLError("timed out")

            self.qc._ENDPOINT_CACHE.clear()
            self.qc._LAST_GOOD_ACCOUNTS.clear()
            with self.mock.patch.object(self.qc.urllib.request, "urlopen", side_effect=raise_network):
                net_acc = self.qc.collect_grok_account(root)
            # 本地网络错误不归责为官方故障，但仍保留中性空卡不隐藏
            self.assertIsNotNone(net_acc)
            self.assertEqual(net_acc["windows"], [])
            self.assertNotIn("statusMessage", net_acc)

    def test_antigravity_and_codex_missing_data_keeps_status_card(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "oauth_creds.json").write_text(json.dumps({"access_token": "g-token"}), encoding="utf-8")

            def empty_ag(url, **kwargs):
                if url.endswith("loadCodeAssist"):
                    return {"cloudaicompanionProject": "proj-1", "currentTier": {"name": "Google AI Pro"}}
                return {"buckets": []}

            with self.mock.patch.object(self.qc, "_http_json", empty_ag), \
                 self.mock.patch.object(self.qc, "_agy_cli_path", lambda: None):
                ag = self.qc.collect_antigravity_account(root)
            self.assertIsNotNone(ag)
            self.assertEqual(ag["windows"], [])
            self.assertEqual(ag["plan"], "Google AI Pro")
            self.assertEqual(ag["statusMessage"], "官方未下发额度")

            auth = root / "codex-auth.json"
            auth.write_text(json.dumps({"tokens": {"access_token": "t"}}), encoding="utf-8")
            with self.mock.patch.object(self.qc, "_http_json", lambda *a, **k: {"plan_type": "plus"}):
                codex = self.qc.collect_codex_account(
                    codex_cli="/nonexistent/codex",
                    sessions_dir=root / "missing",
                    auth_path=auth,
                )
            self.assertIsNotNone(codex)
            self.assertEqual(codex["windows"], [])
            self.assertEqual(codex["plan"], "Plus")
            self.assertEqual(codex["statusMessage"], "官方未下发额度")

    def test_antigravity_quota_buckets(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "oauth_creds.json").write_text(json.dumps({"access_token": "g-token"}), encoding="utf-8")
            now = datetime.now(timezone.utc).timestamp()

            def fake_http(url, **kwargs):
                if url.endswith("loadCodeAssist"):
                    return {"cloudaicompanionProject": "proj-1", "currentTier": {"name": "Google AI Pro"}}
                return {"buckets": [
                    {"modelId": "gemini-4-neon", "remainingFraction": 0.92, "resetsAt": now + 3600},
                    {"modelId": "gemini-4-neon", "remainingFraction": 0.59, "resetsAt": now + 5 * 86400},
                    {"modelId": "claude-sonnet", "remainingFraction": 0.8, "resetsAt": now + 3 * 86400},
                    {"modelId": "bad", "remainingFraction": None},
                ]}

            with self.mock.patch.object(self.qc, "_http_json", fake_http):
                acc = self.qc.collect_antigravity_account(root)
            self.assertIsNotNone(acc)
            self.assertEqual(acc["id"], "antigravity")
            self.assertEqual(acc["plan"], "Google AI Pro")
            windows = {w["id"]: w for w in acc["windows"]}
            self.assertEqual(list(windows), ["gemini-5h", "gemini-weekly", "3p-weekly"])
            self.assertAlmostEqual(windows["gemini-5h"]["remaining"], 0.92)
            self.assertAlmostEqual(windows["gemini-weekly"]["remaining"], 0.59)
            self.assertAlmostEqual(windows["3p-weekly"]["remaining"], 0.8)
            self.assertEqual(windows["gemini-5h"]["title"], "5 小时额度")

    def test_codex_usage_endpoint_preferred(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            auth = root / "codex-auth.json"
            auth.write_text(json.dumps({"tokens": {"access_token": "t", "account_id": "acc-1"}}), encoding="utf-8")
            payload = {
                "plan_type": "plus",
                "rate_limit": {
                    "primary_window": {"used_percent": 21, "limit_window_seconds": 18000, "reset_at": 1795851441},
                    "secondary_window": {"used_percent": 44, "limit_window_seconds": 604800, "reset_at": 1796201181},
                },
                "credits": {"available_count": 2},
            }
            seen = {}

            def fake_http(url, **kwargs):
                seen["url"] = url
                seen["headers"] = kwargs.get("headers") or {}
                return payload

            with self.mock.patch.object(self.qc, "_http_json", fake_http):
                acc = self.qc.collect_codex_account(
                    codex_cli="/nonexistent/codex",
                    sessions_dir=root / "missing",
                    auth_path=auth,
                )
            self.assertIn("/backend-api/wham/usage", seen["url"])
            self.assertEqual(seen["headers"].get("chatgpt-account-id"), "acc-1")
            self.assertIsNotNone(acc)
            self.assertEqual(acc["plan"], "Plus")
            self.assertEqual(acc["resetCredits"], 2)
            self.assertAlmostEqual(acc["windows"][0]["remaining"], 0.79)
            self.assertAlmostEqual(acc["windows"][1]["remaining"], 0.56)

    def test_native_accounts_include_endpoint_providers(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            grok = root / "grok"
            gemini = root / "gemini"
            grok.mkdir()
            gemini.mkdir()
            (grok / "auth.json").write_text(json.dumps({"access_token": "g"}), encoding="utf-8")
            (gemini / "oauth_creds.json").write_text(json.dumps({"access_token": "a"}), encoding="utf-8")

            def fake_http(url, **kwargs):
                if url.endswith("loadCodeAssist"):
                    return {"cloudaicompanionProject": "p"}
                if url.endswith("retrieveUserQuota"):
                    return {"buckets": [{"modelId": "gemini-4", "remainingFraction": 1.0}]}
                return {"creditUsagePercent": 0.1, "plan": "X Premium"}

            with self.mock.patch.object(self.qc, "_http_json", fake_http):
                accounts, balances, _ = self.qc.collect_native_accounts(
                    codex_cli="/nonexistent/codex",
                    codex_sessions_dir=root / "missing",
                    kiro_cli="/nonexistent/kiro-cli",
                    kiro_dir=root / "missing",
                    include_workbuddy=False,
                    grok_dir=grok,
                    gemini_dir=gemini,
                )
            ids = [a["id"] for a in accounts]
            self.assertIn("grok", ids)
            self.assertIn("antigravity", ids)
            self.assertEqual(balances, [])

    def test_grok_plan_from_settings_and_antigravity_json(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "auth.json").write_text(json.dumps({"access_token": "tok-settings"}), encoding="utf-8")

            def fake_http(url, **kwargs):
                if url.endswith("/v1/settings"):
                    return {"subscription_tier_display": "X Premium", "allow_access": True}
                return {"config": {"creditUsagePercent": 2.0, "billingPeriodEnd": "2026-12-05T10:36:40Z"}}

            with self.mock.patch.object(self.qc, "_http_json", fake_http):
                acc = self.qc.collect_grok_account(root)
            self.assertIsNotNone(acc)
            self.assertEqual(acc["plan"], "X Premium")
            self.assertAlmostEqual(acc["windows"][0]["remaining"], 0.98)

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
        ag = self.qc.parse_antigravity_usage(json_output)
        self.assertIsNotNone(ag)
        self.assertEqual(ag["plan"], "")
        windows = {w["id"]: w for w in ag["windows"]}
        self.assertEqual(list(windows), ["gemini-5h", "gemini-weekly"])
        self.assertAlmostEqual(windows["gemini-5h"]["remaining"], 0.6849)
        self.assertAlmostEqual(windows["gemini-weekly"]["remaining"], 0.2477)

    def test_antigravity_cli_usage_table(self):
        output = (
            "Gemini Models\tWeekly Limit Remaining\t59%\t2026-12-03T14:23:09Z\n"
            "Gemini Models\tFive Hour Limit Remaining\t92%\t2026-11-28T06:33:28Z\n"
            "Claude and GPT models\tWeekly Limit Remaining\t100%\t1970-01-01T00:00:00Z\n"
            "Claude and GPT models\tFive Hour Limit Remaining\t100%\t1970-01-01T00:00:00Z\n"
        )
        acc = self.qc.parse_antigravity_usage(output)
        self.assertIsNotNone(acc)
        windows = {w["id"]: w for w in acc["windows"]}
        self.assertEqual(list(windows), ["gemini-5h", "gemini-weekly"])
        self.assertAlmostEqual(windows["gemini-5h"]["remaining"], 0.92)
        self.assertEqual(windows["gemini-weekly"]["resetAt"], "2026-12-03T14:23:09Z")
        self.assertIsNone(self.qc.parse_antigravity_usage("Usage unavailable"))
        self.assertIsNone(self.qc.parse_antigravity_usage("Gemini Models\tWeekly Limit Remaining\tn/a\t2026-12-03T14:23:09Z"))

    def test_antigravity_falls_back_to_cli_after_endpoint(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.qc._AGY_STATE.update({"value": {"id": "antigravity", "name": "Antigravity", "plan": "Antigravity",
                                                 "symbol": "circle", "windows": []}, "updated": 1e12, "thread": None})
            acc = self.qc.collect_antigravity_account(root)
            self.assertIsNotNone(acc)
            self.assertEqual(acc["id"], "antigravity")
            self.qc._AGY_STATE.update({"value": None, "updated": 0.0, "thread": None})
