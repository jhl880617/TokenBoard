"""Remote official API price synchronization with local disk cache."""
from __future__ import annotations

import json
import math
import os
import tempfile
import threading
import time
from datetime import datetime, timezone
from pathlib import Path
from urllib.error import URLError
from urllib.request import Request, urlopen

LITELLM_PRICES_URL = "https://raw.githubusercontent.com/BerriAI/litellm/main/model_prices_and_context_window.json"
OPENROUTER_MODELS_URL = "https://openrouter.ai/api/v1/models"

LITELLM_PROVIDER_MAP = {
    "openai": "codex",
    "text-completion-openai": "codex",
    "chatgpt": "codex",
    "anthropic": "claude-code",
    "gemini": "antigravity",
    "google": "antigravity",
    "vertex_ai-language-models": "antigravity",
    "deepseek": "deepseek",
    "xai": "grok",
    "moonshot": "kimi",
    "openrouter": "openrouter",
}

OPENROUTER_PREFIX_MAP = {
    "openai": "codex",
    "anthropic": "claude-code",
    "google": "antigravity",
    "deepseek": "deepseek",
    "x-ai": "grok",
    "moonshotai": "kimi",
}


def _finite_nonneg(value) -> float | None:
    try:
        f = float(value)
    except (TypeError, ValueError):
        return None
    if not math.isfinite(f) or f < 0:
        return None
    return f


def _per_1m(per_token) -> float | None:
    val = _finite_nonneg(per_token)
    if val is None:
        return None
    return round(val * 1_000_000.0, 6)


def parse_litellm_catalog(raw_doc: dict) -> dict[str, dict]:
    providers: dict[str, dict] = {}
    if not isinstance(raw_doc, dict):
        return providers
    for key, spec in raw_doc.items():
        if key == "sample_spec" or not isinstance(spec, dict):
            continue
        raw_prov = str(spec.get("litellm_provider") or "").strip().lower()
        target_prov = LITELLM_PROVIDER_MAP.get(raw_prov)
        if not target_prov:
            continue
        inp = _per_1m(spec.get("input_cost_per_token"))
        out = _per_1m(spec.get("output_cost_per_token"))
        if inp is None or out is None:
            continue
        cache_read = _per_1m(spec.get("cache_read_input_token_cost")) or 0.0
        cache_write = _per_1m(spec.get("cache_creation_input_token_cost")) or 0.0
        model_name = str(key).split("/", 1)[-1].strip()
        if not model_name:
            continue
        bucket = providers.setdefault(target_prov, {"currency": "USD", "models": {}})
        bucket["models"][model_name] = {
            "input": inp,
            "output": out,
            "cacheRead": cache_read,
            "cacheWrite": cache_write,
        }
    return providers


def parse_openrouter_catalog(raw_doc: dict) -> dict[str, dict]:
    providers: dict[str, dict] = {}
    items = raw_doc.get("data") if isinstance(raw_doc, dict) else None
    if not isinstance(items, list):
        return providers
    for item in items:
        if not isinstance(item, dict):
            continue
        raw_id = str(item.get("id") or "").strip()
        if "/" not in raw_id:
            continue
        prefix, model_name = raw_id.split("/", 1)
        target_prov = OPENROUTER_PREFIX_MAP.get(prefix.lower())
        if not target_prov or not model_name:
            continue
        pricing = item.get("pricing") or {}
        if not isinstance(pricing, dict):
            continue
        inp = _per_1m(pricing.get("prompt"))
        out = _per_1m(pricing.get("completion"))
        if inp is None or out is None:
            continue
        cache_read = _per_1m(pricing.get("input_cache_read")) or 0.0
        cache_write = _per_1m(pricing.get("input_cache_write")) or 0.0
        bucket = providers.setdefault(target_prov, {"currency": "USD", "models": {}})
        bucket["models"][model_name] = {
            "input": inp,
            "output": out,
            "cacheRead": cache_read,
            "cacheWrite": cache_write,
        }
    return providers


class RemotePriceCatalog:
    def __init__(self, config_dir: Path, cache_ttl_seconds: float = 86400.0) -> None:
        self.config_dir = Path(config_dir)
        self.cache_path = self.config_dir / "remote_prices_cache.json"
        self.cache_ttl_seconds = float(cache_ttl_seconds)
        self._lock = threading.Lock()
        self._sync_lock = threading.Lock()
        self._syncing = False

    def load_cached(self) -> dict:
        if not self.cache_path.is_file():
            return {}
        try:
            data = json.loads(self.cache_path.read_text(encoding="utf-8"))
            return data if isinstance(data, dict) else {}
        except (OSError, ValueError):
            return {}

    def needs_sync(self) -> bool:
        cached = self.load_cached()
        ts = cached.get("syncedAtEpoch")
        if not isinstance(ts, (int, float)):
            return True
        return (time.time() - float(ts)) >= self.cache_ttl_seconds

    def _write_cache(self, payload: dict) -> None:
        self.config_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
        raw = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        fd, tmp = tempfile.mkstemp(prefix=".remote_prices_", dir=str(self.config_dir))
        try:
            with os.fdopen(fd, "wb") as handle:
                handle.write(raw)
                handle.flush()
                os.fsync(handle.fileno())
            os.chmod(tmp, 0o600)
            os.replace(tmp, self.cache_path)
        except BaseException:
            try:
                os.unlink(tmp)
            except OSError:
                pass
            raise

    @staticmethod
    def _fetch_json(url: str, timeout: float = 10.0) -> dict:
        req = Request(url, headers={"User-Agent": "TokenBoard/1.0", "Accept": "application/json"})
        with urlopen(req, timeout=timeout) as resp:
            raw = resp.read(16 * 1024 * 1024).decode("utf-8", errors="replace")
            data = json.loads(raw)
            if not isinstance(data, dict):
                raise ValueError("invalid catalog JSON")
            return data

    def sync(self, *, force: bool = False) -> dict:
        with self._lock:
            cached = self.load_cached()
            if not force and cached and not self.needs_sync():
                return cached

            providers: dict[str, dict] = {}
            source_name = None
            for name, url, parser in (
                ("litellm", os.environ.get("TOKENBOARD_LITELLM_PRICES_URL", LITELLM_PRICES_URL), parse_litellm_catalog),
                ("openrouter", os.environ.get("TOKENBOARD_OPENROUTER_MODELS_URL", OPENROUTER_MODELS_URL), parse_openrouter_catalog),
            ):
                if not url:
                    continue
                try:
                    raw_doc = self._fetch_json(url, timeout=10.0)
                    parsed = parser(raw_doc)
                    if parsed:
                        providers = parsed
                        source_name = name
                        break
                except (URLError, OSError, ValueError, TimeoutError):
                    continue

            if not providers:
                return cached

            model_count = sum(len(v.get("models") or {}) for v in providers.values())
            now_epoch = time.time()
            payload = {
                "version": 1,
                "syncedAt": datetime.fromtimestamp(now_epoch, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
                "syncedAtEpoch": now_epoch,
                "source": source_name,
                "modelCount": model_count,
                "providers": providers,
            }
            try:
                self._write_cache(payload)
            except OSError:
                pass
            return payload

    def sync_if_stale_async(self, on_updated=None) -> None:
        if not self.needs_sync():
            return
        with self._sync_lock:
            if self._syncing:
                return
            self._syncing = True

        def _worker() -> None:
            try:
                res = self.sync(force=False)
                if res.get("providers") and on_updated is not None:
                    on_updated()
            finally:
                with self._sync_lock:
                    self._syncing = False

        threading.Thread(target=_worker, name="remote-price-sync", daemon=True).start()
