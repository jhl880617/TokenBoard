"""只用内存采集器和临时目录验证分源刷新。"""
import json
import sys
import tempfile
import threading
import time
import unittest
from concurrent.futures import ThreadPoolExecutor
from http.server import ThreadingHTTPServer
from pathlib import Path
from unittest.mock import Mock, patch
from urllib.request import Request, urlopen

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "backend"))
import native_server as server
from source_refresh import Source, SourceCache, _start


def account(name, amount):
    return {"id": name, "name": name, "plan": "", "symbol": "circle",
            "observedAt": "2026-12-13T12:00:00Z",
            "windows": [{"id": "5h", "title": "额度", "remaining": amount, "resetDescription": ""}]}


class RefreshChecks(unittest.TestCase):
    def setUp(self):
        root = tempfile.TemporaryDirectory(dir="/tmp")
        self.addCleanup(root.cleanup)
        self.source = server.SnapshotSource(None, config_dir=Path(root.name))
        self.jobs = {}
        self.source._jobs = lambda now: self.jobs

    def test_fast_source_visible_before_slow_and_first_snapshot_immutable(self):
        release = threading.Event()

        def slow():
            release.wait(2)
            return account("slow", 0.8)

        self.jobs["quota:slow"] = Source(slow, 60, 1)
        self.jobs["quota:fast"] = Source(lambda: account("fast", 0), 60, 1)
        try:
            first = self.source.read_cached()
            self.assertEqual(first["accounts"], [account("fast", 0)])
            self.assertEqual(first["refreshingSources"], ["quota:slow"])
            self.assertEqual(first, self.source.read_cached())
        finally:
            release.set()
        final = self.source.read()
        self.assertNotIn("refreshingSources", final)
        self.assertEqual(final["accounts"], [account("slow", 0.8), account("fast", 0)])
        self.assertEqual(first["accounts"], [account("fast", 0)])

    def test_timeout_preserves_last_value_then_forced_recovery_discards_late_result(self):
        release = threading.Event()
        slow_started = threading.Event()
        calls = []

        def slow():
            calls.append(1)
            if len(calls) == 2:
                slow_started.set()
                release.wait(2)
                return account("slow", 0.1)
            return account("slow", 0.6 if len(calls) == 1 else 0.9)

        self.jobs["quota:slow"] = Source(slow, 90, 0.09)
        self.jobs["quota:fast"] = Source(lambda: account("fast", 0), 90, 0.1)
        initial = self.source.read()
        start = time.monotonic()
        try:
            failed = self.source.read(force=True)
            self.assertTrue(slow_started.is_set())
            self.assertLess(time.monotonic() - start, 1)
            self.assertEqual(failed["staleSources"], ["quota:slow"])
            self.assertEqual(failed["accounts"][0]["statusCode"], "upstream_stale")
            self.assertEqual(failed["accounts"][0]["windows"][0]["remaining"], 0.6)
            self.assertEqual(failed["accounts"][1], account("fast", 0))
            self.assertNotIn("statusCode", initial["accounts"][0])
            self.assertNotIn("isStale", failed)
            self.assertEqual(self.source._refresh()["staleSources"], ["quota:slow"])
            self.assertEqual(len(calls), 2)
            queued = threading.Event()

            def watch_start(fetch, after=None):
                future = _start(fetch, after=after)
                if fetch is slow and after is not None:
                    queued.set()
                return future

            with patch("source_refresh._start", side_effect=watch_start), ThreadPoolExecutor(max_workers=1) as pool:
                recovery = pool.submit(self.source.read, force=True)
                was_queued = queued.wait(0.8)
                release.set()
                final = recovery.result(timeout=1)
                self.assertTrue(was_queued, "force must queue behind the timed-out forced refresh")
        finally:
            release.set()
        self.assertEqual(len(calls), 3)
        self.assertEqual(final["accounts"][0], account("slow", 0.9))
        self.assertNotIn("staleSources", final)

    def test_cache_backoff_expiration_and_independent_balances(self):
        cache = SourceCache()
        fast = Mock(return_value=0)
        flaky = Mock(side_effect=[OSError(), TimeoutError(), 1])
        sources = {"a": Source(fast, 60, 1), "b": Source(flaky, 60, 1)}

        def collect(at):
            with patch("source_refresh.time.monotonic", return_value=at):
                return list(cache.collect(sources))[-1]

        self.assertEqual(collect(100), ({"a": 0, "b": None}, [], ["b"]))
        collect(102)
        self.assertEqual(flaky.call_count, 1)
        collect(103)
        collect(108)
        self.assertEqual(flaky.call_count, 2)
        self.assertEqual(collect(109), ({"a": 0, "b": 1}, [], []))
        self.assertEqual(fast.call_count, 1)
        collect(160)
        self.assertEqual(fast.call_count, 2)
        self.assertEqual(flaky.call_count, 3)
        del sources["b"]
        self.assertEqual(collect(161), ({"a": 0}, [], []))

    def test_failed_balance_keeps_last_success_and_configuration_removal_clears_it(self):
        good = {"id": "a", "remainingAmount": 0, "observedAt": "2026-12-13T12:00:00Z",
                "caption": "账户余额", "matchKey": {"normalizedHost": "sample", "keyHashPrefix": "demo"}}
        fetch = Mock(side_effect=[good, {"id": "a", "remainingAmount": None}, {**good, "remainingAmount": 9}])
        other = Mock(return_value={"id": "b", "remainingAmount": 1})
        store = server.SnapshotSource(None, config_dir=self.source.config_dir)
        with patch.object(store.source_store, "fetchers", return_value={"a": fetch, "b": other}) as jobs:
            first = store.read_balances_only()
            self.assertEqual(first["matchKeys"], [good["matchKey"]])
            self.assertNotIn("matchKey", first["balances"][0])
            second = store.read(force=True)
            self.assertEqual(second["balances"][0]["remainingAmount"], 0)
            self.assertIn("上次成功", second["balances"][0]["caption"])
            self.assertEqual(second["staleSources"], ["balance:a"])
            self.assertEqual(first["balances"][0]["caption"], "账户余额")
            final = store.read(force=True)
            self.assertEqual(final["balances"][0]["remainingAmount"], 9)
            self.assertNotIn("staleSources", final)
            jobs.return_value = {"b": other}
            store.invalidate_sources_cache()
            cleared = store.read_balances_only()
            self.assertEqual([b["id"] for b in cleared["balances"]], ["b"])
            self.assertNotIn("matchKeys", cleared)

    def test_force_queued_during_normal_read_and_all_forced_callers_share_one_round(self):
        entered, release, queued, forced, finish = (threading.Event() for _ in range(5))
        calls = []
        original = server._Refresh

        def capture(force):
            if force:
                queued.set()
            return original(force)

        def refresh(*, force):
            calls.append(force)
            (forced if force else entered).set()
            (finish if force else release).wait(2)
            return {"force": force}

        with patch.object(self.source, "_refresh", side_effect=refresh), patch("native_server._Refresh", side_effect=capture), \
                ThreadPoolExecutor(max_workers=5) as pool:
            try:
                normal = pool.submit(self.source.read)
                self.assertTrue(entered.wait(1))
                first = pool.submit(self.source.read, force=True)
                self.assertTrue(queued.wait(1))
                release.set()
                self.assertTrue(forced.wait(1))
                self.assertFalse(normal.result(timeout=1)["force"])
                joined = threading.Event()
                original_result = self.source._active.complete.result

                def join(*args, **kwargs):
                    joined.set()
                    return original_result(*args, **kwargs)

                with patch.object(self.source._active.complete, "result", side_effect=join):
                    second = pool.submit(self.source.read, force=True)
                    self.assertTrue(joined.wait(1))
                    finish.set()
                    self.assertTrue(first.result(timeout=1)["force"])
                    self.assertTrue(second.result(timeout=1)["force"])
            finally:
                release.set()
                finish.set()
        self.assertEqual(calls, [False, True])

    def test_http_opt_in_first_response_and_single_settled_read(self):
        release = threading.Event()
        slow = Mock(side_effect=lambda: (release.wait(2), account("slow", 0.8))[1])
        self.jobs = {"quota:slow": Source(slow, 60, 1), "quota:fast": Source(lambda: account("fast", 0.9), 60, 1)}
        httpd = ThreadingHTTPServer(("127.0.0.1", 0), server.make_handler(self.source, "sample"))
        thread = threading.Thread(target=httpd.serve_forever, daemon=True)
        thread.start()

        def load(partial, force):
            url = f"http://127.0.0.1:{httpd.server_port}/api/v1/snapshot?force={force}"
            headers = {"Authorization": "Bearer sample", "X-TokenBoard-Stale-OK": "1", "X-TokenBoard-Partial": partial}
            with urlopen(Request(url, headers=headers), timeout=2) as response:
                return json.load(response)

        try:
            first = load("1", "1")
            self.assertEqual(first["refreshingSources"], ["quota:slow"])
            self.assertEqual([a["id"] for a in first["accounts"]], ["fast"])
            release.set()
            final = load("0", "0")
            self.assertEqual(len(final["accounts"]), 2)
            self.assertNotIn("refreshingSources", final)
            self.assertEqual(slow.call_count, 1)
        finally:
            release.set()
            httpd.shutdown()
            httpd.server_close()
            thread.join(2)

    def test_unknown_balance_does_not_take_the_first_response_before_real_zero(self):
        missing = {"id": "missing", "remainingAmount": None, "caption": "暂时未知"}
        zero = {"id": "fast", "remainingAmount": 0}
        slow = {"id": "slow", "remainingAmount": 7}
        batches = [
            ({"balance:missing": missing}, ["balance:fast", "balance:slow"], ["balance:missing"]),
            ({"balance:missing": missing, "balance:fast": zero}, ["balance:slow"], ["balance:missing"]),
            ({"balance:missing": missing, "balance:fast": zero, "balance:slow": slow}, [], ["balance:missing"]),
        ]
        with patch.object(self.source._sources, "collect", return_value=iter(batches)):
            first = self.source.read_partial()
            final = self.source.read_settled()
        self.assertEqual(first["balances"], [missing, zero])
        self.assertEqual(first["refreshingSources"], ["balance:slow"])
        self.assertEqual(final["balances"], [missing, zero, slow])
        self.assertEqual(final["staleSources"], ["balance:missing"])

    def test_balances_only_partial_and_widget_share_normal_and_forced_rounds(self):
        source = server.SnapshotSource(config_dir=self.source.config_dir)
        release = threading.Event()
        match = {"normalizedHost": "sample", "keyHashPrefix": "demo"}
        fast = Mock(return_value={"id": "fast", "remainingAmount": 0, "matchKey": match})

        def delayed(value):
            def fetch():
                release.wait(2)
                return value
            return Mock(side_effect=fetch)

        slow = delayed({"id": "slow", "remainingAmount": 7})
        invalid = delayed({"id": "missing", "remainingAmount": None, "caption": "暂时未知"})
        httpd = ThreadingHTTPServer(("127.0.0.1", 0), server.make_handler(source, "sample"))
        thread = threading.Thread(target=httpd.serve_forever, daemon=True)
        thread.start()

        def load(query, partial=None):
            url = f"http://127.0.0.1:{httpd.server_port}/api/v1/snapshot?{query}"
            headers = {"Authorization": "Bearer sample", "X-TokenBoard-Stale-OK": "1"}
            if partial is not None:
                headers["X-TokenBoard-Partial"] = partial
            with urlopen(Request(url, headers=headers), timeout=3) as response:
                return json.load(response)

        try:
            with patch.object(source.source_store, "fetchers", return_value={"fast": fast, "slow": slow, "missing": invalid}), \
                    ThreadPoolExecutor(max_workers=1) as pool:
                for count, force in ((1, "0"), (2, "1")):
                    release.clear()
                    first = load("balances_only=1&force=" + force, "1")
                    self.assertEqual(first["refreshingSources"], ["balance:slow", "balance:missing"])
                    self.assertEqual(first["balances"][0], {"id": "fast", "remainingAmount": 0})
                    self.assertEqual(first["matchKeys"], [match])
                    self.assertEqual(first["accounts"], [])
                    self.assertEqual(first["usage"], [])
                    # 小组件必须等待同一轮结果，不能自行启动第二组采集。
                    joined = threading.Event()
                    complete = source._active.complete
                    original = complete.result

                    def join(*args, **kwargs):
                        joined.set()
                        return original(*args, **kwargs)

                    with patch.object(complete, "result", side_effect=join):
                        widget = pool.submit(load, "widget=1", "0")
                        try:
                            self.assertTrue(joined.wait(1))
                        finally:
                            release.set()
                        widget_snapshot = widget.result(timeout=2)
                    # 已超过普通读取缓存和失败退避期，晚到的补拉仍应复用原轮。
                    with patch("native_server.time.monotonic", return_value=time.monotonic() + 10):
                        final = load("balances_only=1", "0")
                    self.assertNotIn("refreshingSources", final)
                    self.assertEqual(final["balances"][1]["remainingAmount"], 7)
                    self.assertIsNone(final["balances"][2]["remainingAmount"])
                    self.assertEqual(final["staleSources"], ["balance:missing"])
                    self.assertEqual(final["matchKeys"], [match])
                    self.assertNotIn("matchKeys", widget_snapshot)
                    self.assertEqual(widget_snapshot["balances"], final["balances"])
                    self.assertEqual(load("widget=1", "0"), widget_snapshot)
                    self.assertEqual(load("balances_only=1"), final)
                    self.assertEqual([job.call_count for job in (fast, slow, invalid)], [count] * 3)
        finally:
            release.set()
            httpd.shutdown()
            httpd.server_close()
            thread.join(2)

    def test_balances_only_timeout_preserves_previous_zero_and_filters_unrelated_status(self):
        release = threading.Event()
        good = {"id": "a", "remainingAmount": 0, "observedAt": "2026-12-13T12:00:00Z", "caption": "账户余额"}
        self.jobs = {
            "balance:a": Source(lambda: good, 60, 1),
            "quota:fast": Source(lambda: account("fast", 0.3), 60, 1),
            "quota:failed": Source(Mock(side_effect=TimeoutError), 60, 1),
        }
        self.assertEqual(self.source.read()["balances"], [good])
        self.jobs["balance:a"] = Source(lambda: (release.wait(2), {**good, "remainingAmount": 5})[1], 60, 0.1)
        try:
            failed = self.source.read_balances_only(force=True)
            self.assertEqual(failed["accounts"], [])
            self.assertEqual(failed["staleSources"], ["balance:a"])
            self.assertEqual(failed["balances"], [{**good, "caption": "账户余额 · 上次成功"}])
            self.assertEqual(self.source.read()["staleSources"], ["balance:a", "quota:failed"])
        finally:
            release.set()

    def test_independent_widget_refresh_collects_after_ttl_and_keeps_source_status(self):
        clock = [100.0]
        calls = []
        values = [
            {**account("codex", 0.5), "observedAt": "2026-12-13T12:00:00Z"},
            {**account("codex", 0.8), "observedAt": "2026-12-13T12:05:00Z"},
        ]
        flaky_calls = []

        def fetch_codex():
            calls.append(1)
            return values[min(len(calls) - 1, len(values) - 1)]

        def fetch_flaky():
            flaky_calls.append(1)
            if len(flaky_calls) == 1:
                return account("claude", 0.4)
            raise OSError("upstream down")

        self.jobs = {
            "quota:codex": Source(fetch_codex, 60, 1),
            "quota:claude": Source(fetch_flaky, 60, 1),
        }
        httpd = ThreadingHTTPServer(("127.0.0.1", 0), server.make_handler(self.source, "sample"))
        thread = threading.Thread(target=httpd.serve_forever, daemon=True)
        thread.start()

        def load(path, partial=None):
            url = f"http://127.0.0.1:{httpd.server_port}{path}"
            headers = {"Authorization": "Bearer sample", "X-TokenBoard-Stale-OK": "1"}
            if partial is not None:
                headers["X-TokenBoard-Partial"] = partial
            with urlopen(Request(url, headers=headers), timeout=2) as response:
                return json.load(response)

        try:
            with patch("native_server.time.monotonic", side_effect=lambda: clock[0]), \
                    patch("source_refresh.time.monotonic", side_effect=lambda: clock[0]):
                first = load("/api/v1/snapshot?widget=1", partial="0")
                self.assertEqual(len(calls), 1)
                self.assertEqual(first["accounts"][0]["observedAt"], "2026-12-13T12:00:00Z")
                self.assertEqual(first["usage"], [])
                self.assertNotIn("dailyActivity", first)

                # 未过期时主应用补拉复用原轮，不新开采集
                clock[0] = 110.0
                reused = load("/api/v1/snapshot", partial="0")
                self.assertEqual(len(calls), 1)
                self.assertEqual(reused["accounts"][0]["observedAt"], "2026-12-13T12:00:00Z")

                # 缓存过期后，仅发小组件独立刷新请求（不启动主应用）应触发新一轮采集并保留 staleSources
                clock[0] = 200.0
                second = load("/api/v1/snapshot?widget=1", partial="0")
                self.assertEqual(len(calls), 2)
                self.assertEqual(second["accounts"][0]["observedAt"], "2026-12-13T12:05:00Z")
                self.assertEqual(second["accounts"][0]["windows"][0]["remaining"], 0.8)
                self.assertEqual(second["staleSources"], ["quota:claude"])
                self.assertEqual(second["usage"], [])
                self.assertNotIn("dailyActivity", second)
        finally:
            httpd.shutdown()
            httpd.server_close()
            thread.join(2)

    def test_empty_source_finishing_first_does_not_preempt_first_valid_partial(self):
        release = threading.Event()

        def slow_valid():
            release.wait(2)
            return account("codex", 0.7)

        self.jobs = {
            "quota:empty": Source(lambda: None, 60, 1),
            "quota:codex": Source(slow_valid, 60, 1),
        }
        with ThreadPoolExecutor(max_workers=1) as pool:
            fut = pool.submit(self.source.read_cached)
            time.sleep(0.08)
            self.assertFalse(fut.done())
            release.set()
            first = fut.result(timeout=1)
        self.assertEqual(first["accounts"], [account("codex", 0.7)])


if __name__ == "__main__":
    unittest.main()
