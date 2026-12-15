"""按来源保留上次成功值，单轮只由 SnapshotSource 的一个工作线程调度。"""
from __future__ import annotations

import threading
import time
from concurrent.futures import ALL_COMPLETED, FIRST_COMPLETED, Future, wait
from dataclasses import dataclass
from typing import Callable


@dataclass(frozen=True)
class Source:
    fetch: Callable[[], object]
    ttl: float
    timeout: float
    valid: Callable[[object], bool] = lambda value: True


@dataclass
class _State:
    value: object = None
    expires: float = 0
    failures: int = 0
    flight: Future | None = None
    forced: bool = False
    queued_after: Future | None = None

    def fail(self, now, fallback=None):
        # 首次失败也保留采集器提供的解释，例如“官方未下发额度”。
        if self.value is None:
            self.value = fallback
        self.failures = min(self.failures + 1, 7)
        self.expires = now + min(180, 3 * 2 ** (self.failures - 1))


def _start(fetch, after=None):
    # 不在请求结束时 join 卡住的 CLI。每个来源最多一个在途调用和一个排队强刷。
    result = Future()

    def run():
        try:
            value = fetch()
        except Exception as exc:
            result.set_exception(exc)
        else:
            result.set_result(value)

    def launch(_=None):
        if not result.cancelled():
            threading.Thread(target=run, name="tbcode-collect", daemon=True).start()

    if after is None:
        launch()
    else:
        after.add_done_callback(launch)
    return result


class SourceCache:
    def __init__(self):
        self._states: dict[str, _State] = {}

    def invalidate(self, prefix):
        for key in list(self._states):
            if key.startswith(prefix):
                del self._states[key]

    def collect(self, sources: dict[str, Source], *, force=False):
        """每次产出独立的快照。排队、退避及超时只影响相应来源。"""
        for key in self._states.keys() - sources.keys():
            del self._states[key]
        pending = {}
        deadlines = {}
        now = time.monotonic()
        for key, source in sources.items():
            state = self._states.setdefault(key, _State())
            flight = state.flight
            late_force = flight is not None and state.forced and flight.done()
            if not force and now < state.expires and not late_force:
                continue
            if flight is not None and not flight.done() and not force:
                # 已超时的任务仍在退出，不再占用下一轮预算。
                continue
            if flight is None or (flight.done() and (force or not late_force)):
                flight = _start(source.fetch)
                state.forced = force
                state.queued_after = None
            elif force and (state.queued_after is None or state.queued_after.done()):
                # A previously forced fetch can itself have timed out. Queue
                # a fresh result behind it, but never stack multiple waiting jobs.
                state.queued_after = flight
                flight = _start(source.fetch, after=flight)
                state.forced = True
            state.flight = flight
            pending[flight] = key
            deadlines[key] = now + source.timeout

        # 短暂合并同一批本地结果，避免为每个瞬间完成的空来源重建账本。
        batch_until = now + 0.025
        while True:
            if pending:
                deadline = min(deadlines.values())
                if batch_until:
                    deadline = min(batch_until, deadline)
                wait(pending, timeout=max(0, deadline - time.monotonic()),
                     return_when=FIRST_COMPLETED if not batch_until else ALL_COMPLETED)
                batch_until = None
            now = time.monotonic()
            for flight, key in list(pending.items()):
                state = self._states[key]
                if flight.done():
                    state.flight = None
                    state.queued_after = None
                    try:
                        value = flight.result()
                        if sources[key].valid(value):
                            state.value = value
                            state.failures = 0
                            state.expires = now + sources[key].ttl
                        else:
                            state.fail(now, value)
                    except Exception:
                        state.fail(now)
                elif now >= deadlines[key]:
                    state.fail(now)
                else:
                    continue
                del pending[flight]
                del deadlines[key]
            values = {key: self._states[key].value for key in sources}
            stale = [key for key in sources if self._states[key].failures]
            yield values, list(pending.values()), stale
            if not pending:
                return
