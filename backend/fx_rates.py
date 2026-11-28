"""USD→CNY 汇率：联网查一次、存进 custom_prices.json，之后按 TTL 自动换新。

设计目标：汇率不该由用户手工填。价格库和汇率都落在同一个 custom_prices.json 里，
这样 `_load_price_tables()` 与 PriceBook 无需改动即可直接吃到最新值。
"""
from __future__ import annotations

import json
import os
import tempfile
import threading
import time
from datetime import datetime, timezone
from pathlib import Path
from urllib.error import URLError
from urllib.request import Request, urlopen

FX_API_URL = "https://open.er-api.com/v6/latest/USD"
FX_SOURCE = "open.er-api.com"
FX_TTL_SECONDS = 6 * 3600.0


def _finite_positive(value):
    try:
        f = float(value)
    except (TypeError, ValueError):
        return None
    if f != f or f <= 0 or f > 1000:  # NaN / 离谱值一律丢弃
        return None
    return round(f, 6)


def parse_fx_payload(raw: dict) -> float | None:
    """从 open.er-api.com 的响应里取 USD→CNY；也兼容 frankfurter 风格。"""
    if not isinstance(raw, dict):
        return None
    rates = raw.get("rates")
    if isinstance(rates, dict):
        cny = _finite_positive(rates.get("CNY"))
        if cny is not None:
            return cny
    # frankfurter: {"amount":1.0,"base":"USD","rates":{"CNY":6.65}}
    return None


class FxRateStore:
    """把 USD→CNY 汇率缓存进 custom_prices.json，按 TTL 联网刷新（后台线程，不阻塞请求）。"""

    def __init__(self, config_dir, *, lock=None, ttl_seconds=FX_TTL_SECONDS, fetch=None):
        self.config_dir = Path(config_dir)
        self.path = self.config_dir / "custom_prices.json"
        self._lock = lock if lock is not None else threading.Lock()
        self.ttl_seconds = float(ttl_seconds)
        self._fetch = fetch or self._fetch_remote
        self._sync_lock = threading.Lock()
        self._syncing = False

    # ---- 读 ----
    def _read_doc(self) -> dict:
        try:
            loaded = json.loads(self.path.read_text(encoding="utf-8"))
            return loaded if isinstance(loaded, dict) else {}
        except (OSError, ValueError):
            return {}

    def load(self) -> dict:
        doc = self._read_doc()
        rate = _finite_positive(doc.get("fx_usd_cny"))
        updated_epoch = doc.get("fxUpdatedAtEpoch")
        if not isinstance(updated_epoch, (int, float)):
            updated_epoch = None
        return {
            "rate": rate,
            "updatedAt": doc.get("fxUpdatedAt") if isinstance(doc.get("fxUpdatedAt"), str) else None,
            "updatedAtEpoch": updated_epoch,
            "source": doc.get("fxSource") if isinstance(doc.get("fxSource"), str) else None,
        }

    def needs_sync(self) -> bool:
        state = self.load()
        if state["rate"] is None or state["updatedAtEpoch"] is None:
            return True
        return (time.time() - float(state["updatedAtEpoch"])) >= self.ttl_seconds

    # ---- 写 ----
    def _write_doc(self, doc: dict) -> None:
        self.config_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
        data = json.dumps(doc, ensure_ascii=False, indent=2).encode("utf-8")
        fd, tmp = tempfile.mkstemp(prefix=".custom_prices_", dir=str(self.config_dir))
        try:
            with os.fdopen(fd, "wb") as handle:
                handle.write(data)
                handle.flush()
                os.fsync(handle.fileno())
            os.chmod(tmp, 0o600)
            os.replace(tmp, self.path)
        except BaseException:
            try:
                os.unlink(tmp)
            except OSError:
                pass
            raise

    @staticmethod
    def _fetch_remote(timeout: float = 8.0) -> float | None:
        request = Request(FX_API_URL, headers={"User-Agent": "TokenBoard/1.0", "Accept": "application/json"})
        with urlopen(request, timeout=timeout) as response:
            raw = response.read(512 * 1024).decode("utf-8", errors="replace")
        return parse_fx_payload(json.loads(raw))

    def sync(self, *, force: bool = False) -> dict:
        with self._lock:
            state = self.load()
            if not force and state["rate"] is not None and not self.needs_sync():
                return state
            try:
                rate = self._fetch()
            except (URLError, OSError, ValueError, TimeoutError):
                rate = None
            if rate is None:
                return state
            doc = self._read_doc()
            now_epoch = time.time()
            doc["fx_usd_cny"] = rate
            doc["fxUpdatedAt"] = datetime.fromtimestamp(now_epoch, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
            doc["fxUpdatedAtEpoch"] = now_epoch
            doc["fxSource"] = FX_SOURCE
            try:
                self._write_doc(doc)
            except OSError:
                pass
            return self.load()

    def sync_if_stale_async(self, on_updated=None) -> None:
        """后台刷新；同一时刻只跑一个线程。on_updated 在拿到新汇率后回调（用于清快照缓存）。"""
        if not self.needs_sync():
            return
        with self._sync_lock:
            if self._syncing:
                return
            self._syncing = True

        def _worker() -> None:
            try:
                before = self.load().get("rate")
                after = self.sync(force=False).get("rate")
                if after is not None and after != before and on_updated is not None:
                    on_updated()
            finally:
                with self._sync_lock:
                    self._syncing = False

        threading.Thread(target=_worker, name="fx-rate-sync", daemon=True).start()
