import json
import sys
import tempfile
import threading
import unittest
from hashlib import sha256
from http.server import ThreadingHTTPServer
from pathlib import Path
from unittest.mock import MagicMock
from urllib.error import HTTPError
from urllib.request import Request, urlopen

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "backend"))
from balance_sources import (  # noqa: E402
    BalanceSourceStore,
    detect_api_balance_spec,
    detect_currency,
    extract_balance_path,
    extract_subscription_url,
    fetch_api_balance,
    probe_source,
)
from native_server import SnapshotSource, make_handler  # noqa: E402


class _FakeHTTPResponse:
    def __init__(self, data: dict, status: int = 200, headers: dict | None = None):
        self._raw = json.dumps(data).encode("utf-8")
        self.status = status
        self.headers = headers or {}

    def read(self, _n: int = -1) -> bytes:
        return self._raw

    def __enter__(self):
        return self

    def __exit__(self, *args):
        return None


class _FakeRawResponse:
    def __init__(self, raw: bytes, status: int = 200):
        self._raw = raw
        self.status = status
        self.headers = {}

    def read(self, _n: int = -1) -> bytes:
        return self._raw

    def __enter__(self):
        return self

    def __exit__(self, *args):
        return None


class BalanceSourcesChecks(unittest.TestCase):
    def test_verified_balance_match_key_excludes_secret(self):
        with tempfile.TemporaryDirectory() as directory:
            store = BalanceSourceStore(Path(directory))
            store.upsert({"kind": "api_balance", "name": "测试余额", "baseUrl": "https://API.Example.test/v1",
                          "apiKey": "fake-test-credential", "serviceType": "custom",
                          "balanceUrl": "balance", "balancePath": "balance", "currency": "USD"})
            opener = MagicMock()
            opener.open.return_value = _FakeHTTPResponse({"balance": 10})
            balance = store.fetch_all(opener=opener)[0]
            public = store.list_public()["sources"][0]
            expected = {"normalizedHost": "api.example.test",
                        "keyHashPrefix": sha256(b"fake-test-credential").hexdigest()[:16]}
            self.assertEqual(balance["matchKey"], expected)
            self.assertEqual(public["matchKey"], expected)
            self.assertNotIn("fake-test-credential", json.dumps([balance, public]))
            opener.open.return_value = _FakeHTTPResponse({"balance": 0}, status=403)
            self.assertNotIn("matchKey", store.fetch_all(opener=opener)[0])

    def test_currency_detection_and_path_extraction(self):
        self.assertEqual(detect_currency({"balance_infos": [{"currency": "CNY"}]}, "https://api.deepseek.com"), "CNY")
        self.assertEqual(detect_currency({"data": {"quota": 100}}, "https://relay.example.cn"), "CNY")
        self.assertEqual(detect_currency({"currency": "USD"}, "https://api.example.com"), "USD")
        self.assertEqual(detect_currency({"currency": "USD"}, "https://api.example.com", explicit_currency="EUR"), "EUR")

        path, amt, cur = extract_balance_path({"data": {"total_credits": 25.0, "total_usage": 5.5}}, "https://openrouter.ai")
        self.assertEqual((path, round(amt, 2), cur), ("data.__openrouter_remaining__", 19.5, "USD"))

        path2, amt2, cur2 = extract_balance_path({"data": {"quota": 1_500_000, "quota_per_unit": 500_000}}, "https://newapi.example.com")
        self.assertEqual((path2, round(amt2, 2), cur2), ("data.__newapi_quota__", 3.0, "USD"))

    def test_incomplete_balance_calculations_do_not_fall_back_to_raw_values(self):
        opener = MagicMock()
        for service, path, data in (
            ("openrouter", "data.__openrouter_remaining__", {"total_credits": 25}),
            ("openrouter", "data.__openrouter_remaining__", {"total_credits": 25, "total_usage": "未知"}),
            ("openrouter", "data.__openrouter_remaining__", {"total_usage": 0, "balance": 99}),
            ("newapi", "data.__newapi_quota__", {"quota": 1_500_000}),
            ("newapi", "data.__newapi_quota__", {"quota": 1_500_000, "quota_per_unit": 0}),
            ("newapi", "data.__newapi_quota__", {"quota": 1_500_000, "quota_per_unit": "未知"}),
            ("newapi", "data.__newapi_quota__", {"quota_per_unit": 500_000, "balance": 99}),
        ):
            with self.subTest(service=service, data=data):
                opener.open.return_value = _FakeHTTPResponse({"data": data})
                result = fetch_api_balance({"baseUrl": "https://relay.example.test", "apiKey": "test",
                                            "serviceType": service, "balancePath": path}, opener=opener)
                self.assertIsNone(result["remainingAmount"])
                self.assertEqual(result["value"], "—")
                self.assertIsNone(result.get("observedAt"))

    def test_auto_probe_requires_units_but_keeps_explicit_raw_paths(self):
        for field, raw in (("total_credits", 25), ("total_granted", 25), ("quota", 1_500_000)):
            with self.subTest(field=field):
                opener = MagicMock()
                opener.open.return_value = _FakeHTTPResponse({"data": {field: raw}})
                host = "https://openrouter.ai" if field == "total_credits" else "https://relay.example.test"
                self.assertFalse(detect_api_balance_spec(host, "test", opener=opener)["ok"])
                explicit = {"baseUrl": host, "apiKey": "test", "balanceUrl": "credits", "balancePath": "data." + field}
                self.assertEqual(fetch_api_balance(explicit, opener=opener)["remainingAmount"], raw)

    def test_newapi_uses_only_the_selected_quota_and_its_own_conversion_rate(self):
        opener = MagicMock()
        config = {"baseUrl": "https://relay.example.test", "apiKey": "test", "serviceType": "newapi"}
        opener.open.return_value = _FakeHTTPResponse({"data": {"quota": 1_500_000}})
        self.assertIsNone(fetch_api_balance(config, opener=opener)["remainingAmount"])
        response = {"accounts": [{"quota": "1,500,000", "quota_per_unit": 500_000}]}
        path, amount, _ = extract_balance_path(response)
        self.assertEqual((path, amount), ("accounts.0.__newapi_quota__", 3))
        config["balancePath"] = path
        opener.open.return_value = _FakeHTTPResponse(response)
        self.assertEqual(fetch_api_balance(config, opener=opener)["remainingAmount"], 3)
        opener.open.return_value = _FakeHTTPResponse({"quota": 100, "quota_per_unit": 5})
        self.assertIsNone(fetch_api_balance(config, opener=opener)["remainingAmount"])

    def test_balance_refresh_preserves_last_good_observation_and_recovers_to_zero(self):
        for service, path, good, missing, zero, expected in (
            ("openrouter", "data.__openrouter_remaining__", {"total_credits": 25, "total_usage": 5.5},
             {"total_credits": 25}, {"total_credits": 25, "total_usage": 25}, 19.5),
            ("newapi", "data.__newapi_quota__", {"quota": 1_500_000, "quota_per_unit": 500_000},
             {"quota": 1_500_000}, {"quota": 0, "quota_per_unit": 500_000}, 3),
        ):
            with self.subTest(service=service), tempfile.TemporaryDirectory(dir="/tmp") as directory:
                source = SnapshotSource(config_dir=directory)
                config = {"id": "sample", "baseUrl": "https://relay.example.test", "apiKey": "test",
                          "serviceType": service, "balancePath": path}
                opener = MagicMock()
                opener.open.side_effect = [_FakeHTTPResponse({"data": data}) for data in (missing, good, missing, zero)]
                source.source_store.fetchers = lambda: {"sample": lambda: fetch_api_balance(config, opener=opener)}
                first = source.read(force=True)
                self.assertIsNone(first["balances"][0]["remainingAmount"])
                self.assertEqual(first["staleSources"], ["balance:sample"])
                valid = source.read(force=True)["balances"][0]
                self.assertEqual(valid["remainingAmount"], expected)
                stale = source.read(force=True)
                self.assertEqual(stale["staleSources"], ["balance:sample"])
                self.assertEqual(stale["balances"][0]["remainingAmount"], expected)
                self.assertEqual(stale["balances"][0]["observedAt"], valid["observedAt"])
                self.assertIn("上次成功", stale["balances"][0]["caption"])
                recovered = source.read(force=True)
                self.assertNotIn("staleSources", recovered)
                self.assertEqual(recovered["balances"][0]["remainingAmount"], 0)
                self.assertEqual(recovered["balances"][0]["value"], "0.00")

    def test_probe_detects_generic_relay_and_401_diagnostic(self):
        opener = MagicMock()

        def fake_open(req, timeout=8):
            if req.full_url.endswith("/v1/usage"):
                return _FakeHTTPResponse({"data": {"remaining_balance": "42.50", "currency": "USD"}})
            raise HTTPError(req.full_url, 404, "Not Found", {}, None)

        opener.open.side_effect = fake_open
        res = detect_api_balance_spec("https://relay.example.com/v1", "sk-test", opener=opener)
        self.assertTrue(res["ok"])
        self.assertEqual((res["balanceUrl"], res["balancePath"], res["currency"], res["formattedValue"]),
                         ("v1/usage", "data.remaining_balance", "USD", "42.50"))

        auth_opener = MagicMock()
        auth_opener.open.side_effect = HTTPError("https://api.deepseek.com/user/balance", 401, "Unauthorized", {}, None)
        auth_res = detect_api_balance_spec("https://api.deepseek.com", "bad-key", opener=auth_opener)
        self.assertFalse(auth_res["ok"])
        self.assertIn("访问令牌", auth_res["error"])

    def test_auto_service_type_probes_instead_of_guessing_api_user_info(self):
        # 中转站的 /api/user/info 常返回网站 HTML（200），auto 模式必须走探测器找到真接口
        opener = MagicMock()

        def fake_open(req, timeout=8):
            if req.full_url.endswith("/v1/usage"):
                return _FakeHTTPResponse({"balance": 3.93, "remaining": 3.93, "unit": "USD"})
            return _FakeRawResponse(b"<!doctype html><html><body>app</body></html>")

        opener.open.side_effect = fake_open
        source = {"id": "api-ciyuan", "kind": "api_balance", "name": "Ciyuan",
                  "baseUrl": "https://ciyuanapi.link", "apiKey": "sk-test", "serviceType": "auto"}
        balance = fetch_api_balance(source, opener=opener)
        self.assertEqual((balance["value"], balance["unit"], balance["caption"]), ("3.93", "USD", "账户余额"))
        self.assertAlmostEqual(balance["remainingAmount"], 3.93)

    def test_non_json_200_explains_itself(self):
        opener = MagicMock()
        opener.open.return_value = _FakeRawResponse(b"<!doctype html><html></html>")
        source = {"id": "api-x", "kind": "api_balance", "name": "X", "baseUrl": "https://relay.example.com",
                  "apiKey": "sk-test", "serviceType": "newapi"}
        self.assertIn("不是 JSON", fetch_api_balance(source, opener=opener)["caption"])

    def test_clash_qr_url_extraction_and_liangxin_migration_and_masking(self):
        raw_qr = "clash://install-config?url=https%3A%2F%2Fsub.example.com%2Fapi%3Ftoken%3Dsecret123&name=MyVPN"
        self.assertEqual(extract_subscription_url(raw_qr), "https://sub.example.com/api?token=secret123")

        with tempfile.TemporaryDirectory() as directory:
            conf = Path(directory)
            (conf / "liangxin.json").write_text(json.dumps({"url": "https://sub.example.com/api?token=abcdef123456"}), encoding="utf-8")
            store = BalanceSourceStore(conf)
            pub = store.list_public()
            self.assertEqual(len(pub["sources"]), 1)
            self.assertEqual(pub["sources"][0]["id"], "liangxin")
            self.assertNotIn("abcdef123456", json.dumps(pub))
            self.assertEqual((conf / "sources.json").stat().st_mode & 0o777, 0o600)

    def test_http_sources_crud_endpoints(self):
        with tempfile.TemporaryDirectory() as directory:
            conf = Path(directory)
            source = SnapshotSource(reader=None, config_dir=conf)
            server = ThreadingHTTPServer(("127.0.0.1", 0), make_handler(source, "secret-token-at-least-32-chars"))
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                root = f"http://127.0.0.1:{server.server_port}"
                headers = {"Authorization": "Bearer secret-token-at-least-32-chars", "Content-Type": "application/json"}
                post_body = json.dumps({
                    "kind": "api_balance",
                    "name": "DeepSeek 测试",
                    "baseUrl": "https://api.deepseek.com",
                    "apiKey": "sk-1234567890abcdef",
                    "currency": "CNY",
                }).encode("utf-8")
                with urlopen(Request(root + "/api/v1/sources", data=post_body, method="POST", headers=headers)) as resp:
                    created = json.load(resp)
                self.assertEqual(len(created["sources"]), 1)
                sid = created["sources"][0]["id"]
                self.assertNotIn("1234567890", json.dumps(created))

                with urlopen(Request(root + f"/api/v1/sources/{sid}", method="DELETE", headers=headers)) as resp:
                    after_del = json.load(resp)
                self.assertEqual(after_del["sources"], [])
            finally:
                server.shutdown()
                server.server_close()
                thread.join()

    def test_ssrf_blocks_private_targets_and_hides_response_snippet(self):
        import os
        from unittest.mock import patch

        with patch.dict(os.environ, {}, clear=False):
            os.environ.pop("TOKENBOARD_ALLOW_PRIVATE_PROBE", None)
            for blocked in ("http://127.0.0.1:8766", "http://169.254.169.254", "https://localhost:8443"):
                res = probe_source({
                    "kind": "api_balance",
                    "baseUrl": blocked,
                    "apiKey": "sk-test",
                    "balanceUrl": "latest/meta-data",
                })
                self.assertFalse(res["ok"])
                self.assertIn("安全限制", res["error"])

        opener = MagicMock()
        opener.open.return_value = _FakeHTTPResponse({"unrelated": "secret-snippet-marker"})
        probe_res = detect_api_balance_spec("https://relay.example.com/v1", "sk-test", opener=opener)
        self.assertFalse(probe_res["ok"])
        self.assertNotIn("secret-snippet-marker", probe_res.get("error", ""))


if __name__ == "__main__":
    unittest.main()
