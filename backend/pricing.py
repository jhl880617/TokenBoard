"""Price calculation using the existing TokenBoard price table."""
from datetime import datetime
import math
import re
if __package__:
    from .native_usage import TZ
else:
    from native_usage import TZ

def _num(v):
    return float(v) if isinstance(v, (int, float)) and not isinstance(v, bool) else 0.0


# 各家 CLI 给模型名加的“脚手架”后缀：不是模型本身的差别，价格与基座模型一致。
# 例：grok-4.7-build → grok-4.7；gemini-4-hydrogen-tiered-high → gemini-4-hydrogen。
_SCAFFOLD_SUFFIXES = (
    "-tiered-low",
    "-tiered-medium",
    "-tiered-high",
    "-tiered-max",
    "-tiered-xhigh",
    "-build",
    "-agy",
    "-low",
    "-medium",
    "-high",
    "-max",
    "-xhigh",
)


def _strip_scaffold_suffix(core):
    """剥掉一层脚手架后缀；剥不动时返回 None。"""
    low = core.casefold()
    for suffix in _SCAFFOLD_SUFFIXES:
        if low.endswith(suffix) and len(core) > len(suffix):
            return core[: -len(suffix)]
    return None


def _candidate_keys(model):
    """生成模型名查找候选顺序：原始名 → 去 provider/ 前缀 → 数字间 . 与 - 互换 → 逐层剥离脚手架后缀。"""
    raw = str(model or "").strip()
    if not raw:
        return []
    candidates = [raw]

    def add(name):
        if not name:
            return
        for variant in (
            name,
            re.sub(r"(?<=\d)-(?=\d)", ".", name),
            re.sub(r"(?<=\d)\.(?=\d)", "-", name),
        ):
            if variant not in candidates:
                candidates.append(variant)

    bare = raw.split("/", 1)[-1] if "/" in raw else raw
    if bare not in candidates:
        candidates.append(bare)
    add(bare)
    core = bare
    for _ in range(6):
        stripped = _strip_scaffold_suffix(core)
        if not stripped:
            break
        core = stripped
        add(core)
    return candidates


def _lookup_exact_or_ci(mapping, key):
    if key in mapping:
        return mapping[key]
    low = key.casefold()
    for mk, mv in mapping.items():
        if isinstance(mk, str) and mk.casefold() == low:
            return mv
    return None


def _match(mapping, model):
    """价格行查找：精确/大小写/版本号归一化 → 通配（键以 * 结尾）→ 别名（值是字符串就再查一次）。"""
    if not isinstance(mapping, dict) or not model:
        return None
    for initial in _candidate_keys(model):
        key, seen = initial, set()
        for _ in range(5):
            val = _lookup_exact_or_ci(mapping, key)
            if val is not None:
                if isinstance(val, str) and val not in seen:
                    seen.add(val)
                    key = val
                    continue
                return val
            best = None
            low_key = key.casefold()
            for k in mapping:
                if isinstance(k, str) and k.endswith("*") and low_key.startswith(k[:-1].casefold()) and (best is None or len(k) > len(best)):
                    best = k
            if best is None:
                break
            val = mapping[best]
            if isinstance(val, str) and val not in seen:
                seen.add(val)
                key = val
                continue
            return val
    return None


def _rate4(raw):
    if not isinstance(raw, dict):
        return None
    out = {}
    for k in ("input", "output", "cacheRead", "cacheWrite"):
        out[k] = _num(raw.get(k, 0))
    return out


def in_peak(sched, ts_sec):
    """价格表 schedules 规则：该时刻是否属于高峰（DeepSeek 用）。缺规则时按高峰处理（宁高不低）。"""
    if not isinstance(sched, dict):
        return True
    dt = datetime.fromtimestamp(ts_sec, TZ)
    days = sched.get("peakDays")
    if isinstance(days, list) and days and (dt.weekday() + 1) not in days:
        return False
    holidays = sched.get("holidays")
    if isinstance(holidays, list) and dt.strftime("%Y-%m-%d") in holidays:
        return False
    ranges = sched.get("peakRanges")
    if isinstance(ranges, list) and ranges:
        hhmm = dt.strftime("%H:%M")
        for pair in ranges:
            if isinstance(pair, (list, tuple)) and len(pair) == 2 and str(pair[0]) <= hhmm < str(pair[1]):
                return True
        return False
    return True


class PriceBook:
    """价格解析：以 prices.json 为准；只采用本地价格表，不推断未知价格。"""

    def __init__(self, prices=None):
        prices = prices if isinstance(prices, dict) else {}
        configured_fx = _num(prices.get("fx_usd_cny"))
        self.fx_known = math.isfinite(configured_fx) and configured_fx > 0
        self.fx = configured_fx if self.fx_known else 7.0
        self.providers = {str(k).lower(): v for k, v in (prices.get("providers") or {}).items()}
        self.currency_map = {str(k).lower(): str(v).upper() for k, v in (prices.get("providerCurrency") or {}).items()}
        self.schedules = prices.get("schedules") or {}
        self.hidden = {str(x).lower() for x in (prices.get("hiddenProviders") or [])}

    def hidden_provider(self, provider):
        return str(provider or "").lower() in self.hidden

    def resolve(self, provider, model, ts_sec, input_tokens=0.0):
        """→ (rates, currency, source)；找不到价格时返回 None。

        input_tokens 用来判断「长上下文档」：官方规则（xAI / OpenAI）是一旦
        提示词超过阈值，**整条请求**都按高档计费，所以这里需要输入长度。
        """
        low = str(provider or "").lower()
        price_provider = "codex" if low == "openai" else low
        spec = self.providers.get(price_provider)
        raw, source, sched_name = None, None, None
        if isinstance(spec, dict):
            sched_name = spec.get("schedule")
            models = spec.get("models") if isinstance(spec.get("models"), dict) else spec
            raw = _match(models, model)
            if raw is not None:
                source = "custom" if isinstance(raw, dict) and raw.get("_custom") else "prices.json"
        bare = str(model or "").split("/", 1)[-1].casefold()
        if raw is None and bare.startswith("claude-") and price_provider != "claude-code":
            fallback_spec = self.providers.get("claude-code")
            if isinstance(fallback_spec, dict):
                fb_models = fallback_spec.get("models") if isinstance(fallback_spec.get("models"), dict) else fallback_spec
                raw = _match(fb_models, model)
                if raw is not None:
                    spec = fallback_spec
                    sched_name = fallback_spec.get("schedule")
                    price_provider = "claude-code"
                    source = "custom" if isinstance(raw, dict) and raw.get("_custom") else "prices.json"
        if raw is None and low not in ("trytokenfactory",):
            family_fallbacks = ()
            if bare.startswith("claude-"):
                family_fallbacks = ("claude-code", "anthropic", "antigravity")
            elif bare.startswith(("gpt-", "o1-", "o3-", "o4-", "codex-")):
                family_fallbacks = ("codex", "openai")
            elif bare.startswith("gemini-"):
                family_fallbacks = ("antigravity", "gemini")
            elif bare.startswith("grok-"):
                family_fallbacks = ("grok", "xai")
            elif bare.startswith("deepseek-"):
                family_fallbacks = ("deepseek",)
            elif bare.startswith("kimi-"):
                family_fallbacks = ("workbuddy", "kimi")
            for fb_prov in family_fallbacks:
                if fb_prov == price_provider:
                    continue
                fb_spec = self.providers.get(fb_prov)
                if not isinstance(fb_spec, dict):
                    continue
                fb_models = fb_spec.get("models") if isinstance(fb_spec.get("models"), dict) else fb_spec
                hit = _match(fb_models, model)
                if hit is not None:
                    raw = hit
                    spec = fb_spec
                    sched_name = fb_spec.get("schedule")
                    price_provider = fb_prov
                    source = "custom" if isinstance(hit, dict) and hit.get("_custom") else "prices.json"
                    break
        if raw is None:
            return None
        if isinstance(raw, dict) and raw.get("schedule"):
            sched_name = raw.get("schedule")
        rates = self._rates(raw, sched_name, ts_sec, input_tokens)
        if rates is None:
            return None
        currency = None
        if isinstance(raw, dict) and raw.get("currency"):
            currency = str(raw["currency"]).upper()
        if currency is None:
            currency = self.currency_map.get(low) or self.currency_map.get(price_provider)
        if currency is None and isinstance(spec, dict):
            currency = str(spec.get("currency") or "CNY").upper()
        return rates, (currency or "CNY"), source

    def has_custom(self, provider, model):
        low = str(provider or "").lower()
        price_provider = "codex" if low == "openai" else low
        spec = self.providers.get(price_provider)
        if not isinstance(spec, dict):
            return False
        models = spec.get("models") if isinstance(spec.get("models"), dict) else spec
        raw = _match(models, model)
        return isinstance(raw, dict) and bool(raw.get("_custom"))

    def _rates(self, raw, sched_name, ts_sec, input_tokens=0.0):
        """先按峰谷挑一档，再按输入长度套长上下文档。"""
        if not isinstance(raw, dict):
            return _rate4(raw)
        base = raw
        if "peak" in raw or "offpeak" in raw:
            sched = self.schedules.get(sched_name) or {"peakRanges": []}
            base = raw.get("peak") if in_peak(sched, ts_sec) else raw.get("offpeak")
            if base is None:
                base = raw.get("peak") or raw.get("offpeak")
        tiers = raw.get("tiers")
        if isinstance(tiers, list):
            for tier in sorted(tiers, key=lambda x: _num(x.get("overInput") if isinstance(x, dict) else 0), reverse=True):
                if not isinstance(tier, dict):
                    continue
                threshold = _num(tier.get("overInput"))
                hit = input_tokens > threshold if tier.get("strict") else input_tokens >= threshold
                if not hit:
                    continue
                if isinstance(tier.get("rates"), dict):
                    base = tier["rates"]
                elif isinstance(tier.get("multiply"), dict):
                    mult = tier["multiply"]
                    src = base if isinstance(base, dict) else {}
                    base = {k: _num(src.get(k)) * _num(mult.get(k, 1))
                            for k in ("input", "output", "cacheRead", "cacheWrite")}
                break
        return _rate4(base)


