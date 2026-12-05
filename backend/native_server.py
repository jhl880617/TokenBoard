#!/usr/bin/env python3
"""Authenticated loopback JSON service for TokenBoard's iPhone client."""
from __future__ import annotations

import base64
import binascii
import hmac
import json
import math
import os
import re
import secrets
import tempfile
import threading
import time
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import queue
from urllib.error import HTTPError
from urllib.parse import parse_qs, unquote, urlsplit
from urllib.request import HTTPRedirectHandler, Request, build_opener

if __package__:
    from .balance_sources import BalanceSourceStore, fetch_vpn_subscription, probe_source
    from . import chat_service
    from . import code_service
    from .native_usage import (
        AntigravityUsageReader,
        CodexUsageReader,
        GrokUsageReader,
        NativeClaudeCodeUsageReader,
        PiUsageReader,
        WorkBuddyGatewayUsageReader,
        channel_label,
        daily_activity,
        summarize,
    )
    from .pricing import PriceBook, _num
    from .fx_rates import FxRateStore
    from .quota_collectors import collect_native_accounts, kiro_credits, parse_kiro_credits
    from .remote_prices import RemotePriceCatalog
    from .workbuddy_points import WorkBuddyPoints
else:
    from balance_sources import BalanceSourceStore, fetch_vpn_subscription, probe_source
    import chat_service
    import code_service
    from native_usage import (
        AntigravityUsageReader,
        CodexUsageReader,
        GrokUsageReader,
        NativeClaudeCodeUsageReader,
        PiUsageReader,
        WorkBuddyGatewayUsageReader,
        channel_label,
        daily_activity,
        summarize,
    )
    from pricing import PriceBook, _num
    from fx_rates import FxRateStore
    from quota_collectors import collect_native_accounts, kiro_credits, parse_kiro_credits
    from remote_prices import RemotePriceCatalog
    from workbuddy_points import WorkBuddyPoints

HOME = Path.home()
CONF = Path(os.environ.get("TOKENBOARD_CONFIG_DIR", HOME / ".config/tokenboard"))
KIRO_CLI = str(HOME / ".local/bin/kiro-cli")


def _finite(value):
    return isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value)


def kiro_usage(now, root=None):
    """Read Kiro v3 turn summaries only; never retain conversation contents."""
    root = Path(root) if root is not None else HOME / ".kiro/sessions"
    if not root.is_dir():
        return None
    tz = datetime.now().astimezone().tzinfo or timezone(timedelta(hours=8))
    current = now.astimezone(tz)
    today = current.replace(hour=0, minute=0, second=0, microsecond=0)
    week = today - timedelta(days=today.weekday())
    month = today.replace(day=1)
    periods = {"今日": today, "本周": week, "本月": month}
    result = {name: {"period": name, "credits": 0.0, "requests": 0, "turns": 0,
                     "models": []} for name in periods}
    seen = set()
    try:
        for path in root.glob("*/sess_*/messages.jsonl"):
            with path.open(encoding="utf-8") as file:
                pending_usage_command = False
                ignored_turns = set()
                for line in file:
                    try:
                        event = json.loads(line)
                        payload = event.get("payload", {})
                        if payload.get("type") == "user":
                            pending_usage_command = payload.get("content", "").strip() == "/usage"
                            continue
                        if payload.get("type") == "turn_start":
                            if pending_usage_command and payload.get("turnId"):
                                ignored_turns.add(payload["turnId"])
                            pending_usage_command = False
                            continue
                        if payload.get("type") != "usage_summary":
                            continue
                        if payload.get("turnId") in ignored_turns:
                            continue
                        identity = (str(path.parent), payload.get("executionId"), payload.get("turnId"))
                        if not identity[2] or identity in seen:
                            continue
                        when = datetime.fromisoformat(event["timestamp"].replace("Z", "+00:00"))
                        if when.tzinfo is None or when > current:
                            continue
                        credits = sum(float(s["usage"]) for s in payload.get("promptTurnSummaries", [])
                                      if isinstance(s, dict) and s.get("unit") == "credit")
                        if not math.isfinite(credits) or credits < 0:
                            continue
                        ids = payload.get("requestIds")
                        requests = len(set(x for x in ids if isinstance(x, str) and x)) if isinstance(ids, list) else 0
                        seen.add(identity)
                        for name, start in periods.items():
                            if when >= start:
                                item = result[name]
                                item["credits"] += credits
                                item["requests"] += requests
                                item["turns"] += 1
                    except (KeyError, TypeError, ValueError, OverflowError, AttributeError):
                        continue
    except OSError:
        return None
    for item in result.values():
        item["credits"] = round(item["credits"], 4)
        if item["turns"]:
            item["models"] = [{"name": "未知模型", "credits": item["credits"], "requests": item["requests"]}]
    return list(result.values())


def _iso_timestamp(value):
    try:
        if isinstance(value, str):
            when = datetime.fromisoformat(value.replace("Z", "+00:00"))
            if when.tzinfo is None:
                return None
        elif _finite(value):
            when = datetime.fromtimestamp(value, timezone.utc)
        else:
            return None
        if not 2002 <= when.year <= 2100:
            return None
        return when.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    except (ValueError, OverflowError, OSError):
        return None


_MONEY_BALANCE = re.compile(r"^\s*([^0-9+\-.,]*?)\s*([0-9][0-9,]*(?:\.[0-9]+)?)\s*$")
_CURRENCY_CODES = {"¥": "CNY", "￥": "CNY", "$": "USD", "€": "EUR", "£": "GBP"}


def money_balance(account):
    """Keep a provider's prepaid money balance without inventing quota windows."""
    raw = account.get("creditBalance")
    if not isinstance(raw, str):
        return None
    match = _MONEY_BALANCE.fullmatch(raw)
    if not match:
        return None
    try:
        amount = float(match.group(2).replace(",", ""))
    except ValueError:
        return None
    if not math.isfinite(amount) or amount < 0:
        return None
    symbol = match.group(1).strip()
    return {"id": "deepseek", "name": "DeepSeek", "symbol": "circle",
            "value": f"{amount:,.2f}", "unit": _CURRENCY_CODES.get(symbol, symbol or "CNY"),
            "caption": "账户余额", "remainingAmount": amount, "totalAmount": None,
            "observedAt": _iso_timestamp(account.get("observedAt"))}


def merge_schedules(base, override):
    """Merge local schedule overrides while keeping official holiday coverage."""
    merged = {name: dict(value) for name, value in (base or {}).items() if isinstance(value, dict)}
    for name, value in (override or {}).items():
        if not isinstance(value, dict):
            continue
        previous = merged.get(name, {})
        current = {**previous, **value}
        holidays = set(previous.get("holidays") or []) | set(value.get("holidays") or [])
        if holidays:
            current["holidays"] = sorted(holidays)
        merged[name] = current
    return merged


def pulse_accounts(data):
    accounts, balances = [], []
    for account in data.get("accounts", []):
        if not isinstance(account, dict):
            continue
        provider = str(account.get("provider") or "unknown").casefold()
        name = str(account.get("label") or account.get("name") or provider)
        if provider == "codex":
            name = "Codex"
        if provider == "deepseek":
            balance = money_balance(account)
            if balance is not None:
                balances.append(balance)
            continue
        if provider == "workbuddy":
            balance = account.get("balance") or {}
            remaining = balance.get("remaining")
            total = balance.get("denominator")
            valid = _finite(remaining) and _finite(total) and total > 0 and 0 <= remaining <= total
            value = f"{remaining:,.2f}".rstrip("0").rstrip(".") if _finite(remaining) and remaining >= 0 else "—"
            balances.append({"id": provider, "name": name, "symbol": "sparkles", "value": value,
                "unit": "积分", "caption": "剩余积分", "usedCaption": "已用积分",
                "remainingAmount": remaining if valid else None, "totalAmount": total if valid else None,
                "plan": account.get("plan") if isinstance(account.get("plan"), str) else None,
                "observedAt": _iso_timestamp(account.get("observedAt"))})
            continue
        windows = []
        for index, win in enumerate(account.get("windows") or []):
            if not isinstance(win, dict) or win.get("kind") == "balance":
                continue
            used = win.get("usedPercent")
            if not _finite(used) and _finite(win.get("usedFraction")):
                used = win["usedFraction"] * 100
            remaining = max(0, min(1, 1 - used / 100)) if _finite(used) else -1
            reset = win.get("resetsAt")
            try:
                when = datetime.fromisoformat(reset.replace("Z", "+00:00")) if isinstance(reset, str) else None
                if when and (when.tzinfo is None or when.year < 2002):
                    when = None
            except ValueError:
                when = None
            kind = str(win.get("kind") or "quota")
            base_title = {"fiveHour": "5 小时额度", "weekly": "本周额度", "daily": "今日额度",
                          "monthly": "本月额度", "session": "当前会话"}.get(kind, "额度")
            scope = str(win.get("scope") or "").strip()
            if scope:
                scope_label = "Claude & GPT" if scope.lower() == "claude and gpt" else scope
                title = f"{scope_label} · {base_title}"
            else:
                title = base_title
            if kind == "fiveHour" and reset and when is None:
                continue
            windows.append({"id": str(win.get("id") or f"{kind}-{index}"), "kind": kind, "title": title,
                            "remaining": remaining, "resetDescription": "重置时间暂不可用",
                            "resetAt": when.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ") if when else None})
        if windows:
            item = {"id": provider, "name": name, "plan": str(account.get("plan") or "订阅"),
                             "symbol": "circle", "windows": windows,
                             "observedAt": _iso_timestamp(account.get("observedAt"))}
            if provider == "kiro":
                credits = account.get("kiroCredits")
                if isinstance(credits, dict) and _finite(credits.get("remaining")) and _finite(credits.get("total")) and credits["total"] > 0:
                    item["creditRemaining"] = credits["remaining"]
                    item["creditTotal"] = credits["total"]
                    windows[0]["remaining"] = max(0, min(1, credits["remaining"] / credits["total"]))
            accounts.append(item)
    return accounts, balances


class SameHostRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        old, new = urlsplit(req.full_url), urlsplit(newurl)
        if new.scheme != "https" or new.hostname != old.hostname:
            raise HTTPError(newurl, code, "redirect denied", headers, fp)
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def liangxin_balance(config_path=CONF / "liangxin.json"):
    try:
        with Path(config_path).open(encoding="utf-8") as file:
            url = json.load(file).get("url", "")
        return fetch_vpn_subscription(
            url,
            source_id="liangxin",
            name="良心云",
            opener=build_opener(SameHostRedirect()),
        )
    except Exception:
        return {"id": "liangxin", "name": "良心云", "symbol": "cloud", "value": "—", "unit": "GB",
                "caption": "剩余流量", "usedCaption": "已用流量", "remainingAmount": None, "totalAmount": None}


def dashboard(data, records, now, book, balance, points=None, reset_credits=None):
    if isinstance(data, dict) and "nativeAccounts" in data:
        accounts = [dict(a) for a in (data.get("nativeAccounts") or [])]
        balances = [dict(b) for b in (data.get("nativeBalances") or [])]
    else:
        accounts, balances = pulse_accounts(data)
    for account in accounts:
        if account.get("id") == "codex" and reset_credits is not None:
            account["resetCredits"] = reset_credits
    if isinstance(balance, list):
        balances.extend(dict(item) for item in balance if isinstance(item, dict))
    elif balance is not None:
        balances.append(balance)
    stats = summarize(records, now, book)
    usage = []
    labels = {"today": "今日", "week": "本周", "month": "本月"}
    for period, stat in stats.items():
        models = []
        for item in stat["models"]:
            provider_id = item["provider"]
            models.append({"id": provider_id + ":" + item["model"], "name": item["model"].split("/", 1)[-1],
                "providerID": provider_id, "source": channel_label(item["channel"]), "tokenCount": item["total"],
                "estimatedCostUSD": item["cost_usd"] if item["priced"] else None,
                "requestCount": item["requests"], "bucketTokens": item["buckets"],
                "inputTokens": item["input"], "outputTokens": item["output"],
                "cacheReadTokens": item["cache_read"], "cacheWriteTokens": item["cache_write"],
                "reasoningTokens": item["reasoning"] if item["reasoning_complete"] else None,
                "previousTokenCount": item["previous_total"],
                "estimatedPoints": (points or {}).get(period, {}).get(item["model"].split("/", 1)[-1].casefold())
                                   if provider_id == "workbuddy" else None})
        previous = {}
        for provider, total in stat["previous_by_channel"].items():
            previous[provider] = previous.get(provider, 0) + total
        usage.append({"period": labels[period], "models": models, "previousTokenCount": stat["previous_total"],
                      "previousByProvider": previous})
    return {"generatedAt": now.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
            "isDemo": False, "accounts": accounts, "balances": balances, "usage": usage,
            "dailyActivity": daily_activity(records, now, book)}


def widget_snapshot(snapshot):
    """Project the authenticated dashboard into the small-widget data contract."""
    accounts = []
    for account in snapshot.get("accounts", []):
        windows = []
        for window in account.get("windows", []):
            remaining = window.get("remaining")
            windows.append({
                "id": window.get("id"), "kind": window.get("kind", "quota"),
                "title": window.get("title"),
                "remaining": remaining if _finite(remaining) and 0 <= remaining <= 1 else None,
                "resetAt": window.get("resetAt"),
            })
        entry = {"id": account.get("id"), "name": account.get("name"),
                 "plan": account.get("plan"), "observedAt": account.get("observedAt"),
                 "windows": windows}
        if account.get("statusCode"):
            entry["statusCode"] = account.get("statusCode")
        if account.get("statusMessage"):
            entry["statusMessage"] = account.get("statusMessage")
        accounts.append(entry)
    balances = []
    for balance in snapshot.get("balances", []):
        remaining, total = balance.get("remainingAmount"), balance.get("totalAmount")
        has_total = (_finite(remaining) and _finite(total) and total > 0 and 0 <= remaining <= total)
        balances.append({"id": balance.get("id"), "name": balance.get("name"),
                         "plan": balance.get("plan"), "value": balance.get("value"),
                         "unit": balance.get("unit"), "caption": balance.get("caption"),
                         "remainingAmount": remaining if has_total else None,
                         "totalAmount": total if has_total else None,
                         "observedAt": balance.get("observedAt"), "expiresAt": balance.get("expiresAt")})
    return {"version": 1, "generatedAt": snapshot.get("generatedAt"),
            "isStale": bool(snapshot.get("isStale", False)), "accounts": accounts, "balances": balances}


class SnapshotSource:
    def __init__(self, reader, config_dir=CONF, points=None, claude_reader=None, extra_readers=()):
        self.reader, self.config_dir = reader, Path(config_dir)
        self.points = points
        self.claude_reader = claude_reader
        self.extra_readers = tuple(extra_readers)
        self.source_store = BalanceSourceStore(self.config_dir)
        self.remote_catalog = RemotePriceCatalog(self.config_dir)
        self._lock = threading.Lock()
        self._price_lock = threading.Lock()
        self.fx_store = FxRateStore(self.config_dir, lock=self._price_lock)
        self._last = None
        self._last_at = 0
        self._retry_at = 0
        self._balances = None
        self._balances_at = 0

    def read(self):
        with self._lock:
            now = time.monotonic()
            if self._last and now < self._retry_at:
                return {**self._last, "isStale": True}
            if self._last and now - self._last_at < 3:
                return self._last
            try:
                value = self._refresh()
            except Exception:
                if self._last is None:
                    raise
                # Preserve the original timestamp so clients can identify stale data.
                self._retry_at = time.monotonic() + 3
                return {**self._last, "isStale": True}
            self._last, self._last_at = value, time.monotonic()
            self._retry_at = 0
            return value

    def invalidate_cache(self):
        with self._lock:
            self._last = None
            self._last_at = 0
            self._retry_at = 0

    def invalidate_sources_cache(self):
        with self._lock:
            self._balances = None
            self._balances_at = 0
            self._last = None
            self._last_at = 0
            self._retry_at = 0

    def _custom_prices_path(self):
        return self.config_dir / "custom_prices.json"

    @staticmethod
    def _merge_provider_tables(base_providers, overlay_providers, *, mark_custom=False):
        if not isinstance(overlay_providers, dict):
            return
        for prov_key, spec in overlay_providers.items():
            if not isinstance(spec, dict):
                continue
            low_prov = str(prov_key).strip().lower()
            existing_key = next((k for k in base_providers if str(k).lower() == low_prov), low_prov)
            target_spec = base_providers.setdefault(
                existing_key,
                {"currency": str(spec.get("currency") or "USD").upper(), "models": {}},
            )
            if not isinstance(target_spec, dict):
                target_spec = {"currency": "USD", "models": {}}
                base_providers[existing_key] = target_spec
            target_models = target_spec.setdefault("models", {})
            raw_models = spec.get("models") if isinstance(spec.get("models"), dict) else spec
            default_cur = str(spec.get("currency") or target_spec.get("currency") or "USD").upper()
            for mod_name, mod_val in raw_models.items():
                if isinstance(mod_val, str):
                    target_models[str(mod_name)] = mod_val
                    continue
                if not isinstance(mod_val, dict):
                    continue
                entry = dict(mod_val)
                entry.setdefault("currency", default_cur)
                if mark_custom:
                    entry["_custom"] = True
                target_models[str(mod_name)] = entry

    def _load_price_tables(self):
        with Path(__file__).with_name("official_prices.json").open(encoding="utf-8") as file:
            official = json.load(file)
        merged = {"providers": {}, "providerCurrency": {}, "schedules": {}}
        remote_doc = self.remote_catalog.load_cached()
        if isinstance(remote_doc.get("providers"), dict):
            self._merge_provider_tables(merged["providers"], remote_doc["providers"], mark_custom=False)
        if isinstance(official.get("providerCurrency"), dict):
            merged["providerCurrency"].update(official["providerCurrency"])
        if isinstance(official.get("schedules"), dict):
            merged["schedules"] = merge_schedules(merged.get("schedules"), official.get("schedules"))
        self._merge_provider_tables(merged["providers"], official.get("providers"), mark_custom=False)

        # Keep compatibility if a legacy prices.json schedule file exists.
        try:
            with (self.config_dir / "prices.json").open(encoding="utf-8") as file:
                legacy = json.load(file)
            merged["schedules"] = merge_schedules(merged.get("schedules"), legacy.get("schedules"))
        except (OSError, ValueError):
            pass
        custom = {}
        try:
            with self._custom_prices_path().open(encoding="utf-8") as file:
                loaded = json.load(file)
                if isinstance(loaded, dict):
                    custom = loaded
        except (OSError, ValueError):
            custom = {}
        if _num(custom.get("fx_usd_cny")) > 0:
            merged["fx_usd_cny"] = custom["fx_usd_cny"]
        if isinstance(custom.get("providerCurrency"), dict):
            merged.setdefault("providerCurrency", {}).update(custom["providerCurrency"])
        self._merge_provider_tables(merged["providers"], custom.get("providers"), mark_custom=True)
        return official, custom, merged

    @staticmethod
    def _extract_preview_rates(raw, default_currency="USD"):
        if not isinstance(raw, dict):
            return None
        cur = str(raw.get("currency") or default_currency).upper()
        base = raw
        has_schedule = False
        if "peak" in raw or "offpeak" in raw:
            has_schedule = True
            base = raw.get("peak") if isinstance(raw.get("peak"), dict) else raw.get("offpeak")
        if not isinstance(base, dict):
            return None
        return {
            "currency": cur,
            "input": _num(base.get("input")),
            "output": _num(base.get("output")),
            "cacheRead": _num(base.get("cacheRead")),
            "cacheWrite": _num(base.get("cacheWrite")),
            "hasSchedule": has_schedule,
            "hasTiers": isinstance(raw.get("tiers"), list) and bool(raw.get("tiers")),
        }

    def prices_payload(self):
        official, custom, merged = self._load_price_tables()
        book = PriceBook(merged)
        official_list = []
        listed_keys = set()
        off_cur_map = {str(k).lower(): str(v).upper() for k, v in (official.get("providerCurrency") or {}).items()}
        for prov, spec in (official.get("providers") or {}).items():
            if not isinstance(spec, dict):
                continue
            prov_cur = str(spec.get("currency") or off_cur_map.get(str(prov).lower(), "USD")).upper()
            models = spec.get("models") if isinstance(spec.get("models"), dict) else spec
            for mod_name, mod_val in models.items():
                if isinstance(mod_val, str):
                    continue
                rates = self._extract_preview_rates(mod_val, prov_cur)
                if rates:
                    official_list.append({"provider": prov, "model": mod_name,
                                          "source": "builtin", **rates})
                    listed_keys.add((str(prov).casefold(), str(mod_name).casefold()))

        # 线上价格库（litellm / openrouter）也纳入列表：用户能从库里挑模型，而不是手填价格。
        remote_list = []
        for prov, spec in (self.remote_catalog.load_cached().get("providers") or {}).items():
            if not isinstance(spec, dict):
                continue
            prov_cur = str(spec.get("currency") or "USD").upper()
            models = spec.get("models") if isinstance(spec.get("models"), dict) else spec
            for mod_name, mod_val in models.items():
                if (str(prov).casefold(), str(mod_name).casefold()) in listed_keys:
                    continue
                rates = self._extract_preview_rates(mod_val, prov_cur)
                if rates:
                    remote_list.append({"provider": prov, "model": mod_name,
                                        "source": "litellm", **rates})

        custom_list = []
        for prov, spec in (custom.get("providers") or {}).items():
            if not isinstance(spec, dict):
                continue
            prov_cur = str(spec.get("currency") or "USD").upper()
            models = spec.get("models") if isinstance(spec.get("models"), dict) else spec
            for mod_name, mod_val in models.items():
                rates = self._extract_preview_rates(mod_val, prov_cur)
                if rates:
                    custom_list.append({"provider": prov, "model": mod_name,
                                         "source": "custom", **rates})

        unpriced_map = {}
        used_providers = set()
        snap = None
        try:
            snap = self.read()
        except Exception:
            with self._lock:
                snap = self._last
        if isinstance(snap, dict):
            for period_block in snap.get("usage") or []:
                if not isinstance(period_block, dict):
                    continue
                for m in period_block.get("models") or []:
                    if not isinstance(m, dict):
                        continue
                    if str(m.get("providerID") or "").strip():
                        used_providers.add(str(m["providerID"]).strip().lower())
                    if m.get("estimatedCostUSD") is not None:
                        continue
                    prov = str(m.get("providerID") or "").strip()
                    name = str(m.get("name") or "").strip()
                    if not prov or not name:
                        continue
                    key = (prov.casefold(), name.casefold())
                    prev = unpriced_map.get(key)
                    tokens = int(m.get("tokenCount") or 0)
                    reqs = int(m.get("requestCount") or 0)
                    if prev is None or tokens > prev["tokenCount"]:
                        unpriced_map[key] = {
                            "provider": prov,
                            "model": name,
                            "source": str(m.get("source") or prov),
                            "tokenCount": tokens,
                            "requestCount": reqs,
                        }
            for day in (snap.get("dailyActivity") or {}).get("days") or []:
                if not isinstance(day, dict):
                    continue
                for m in day.get("models") or []:
                    # 不再从历史日历收集 provider：那里有半年前的一次性记录，
                    # 会让选择器出现早已不用、也没装的来源。
                    if not isinstance(m, dict) or m.get("estimatedCostUSD") is not None:
                        continue
                    prov = str(m.get("providerID") or "").strip()
                    name = str(m.get("name") or "").strip()
                    if not prov or not name:
                        continue
                    key = (prov.casefold(), name.casefold())
                    if key not in unpriced_map:
                        unpriced_map[key] = {
                            "provider": prov,
                            "model": name,
                            "source": str(m.get("source") or prov),
                            "tokenCount": int(m.get("tokenCount") or 0),
                            "requestCount": int(m.get("requestCount") or 0),
                        }
        unpriced_list = sorted(unpriced_map.values(), key=lambda x: (-x["tokenCount"], x["provider"], x["model"]))
        remote_doc = self.remote_catalog.load_cached()
        fx = self.fx_store.load()
        return {
            "fxUsdCny": book.fx,
            "fxUpdatedAt": fx.get("updatedAt"),
            "fxSource": fx.get("source"),
            "official": official_list,
            "remote": remote_list,
            "custom": custom_list,
            "unpriced": unpriced_list,
            # 实际读到过的 CLI 来源：价格页的 provider 选择只该列这些。
            "providers": sorted(used_providers),
            "remoteSyncedAt": remote_doc.get("syncedAt"),
            "remoteSource": remote_doc.get("source"),
            "remoteModelCount": int(remote_doc.get("modelCount") or 0),
        }

    def sync_remote_prices(self):
        self.remote_catalog.sync(force=True)
        self.fx_store.sync(force=True)
        self.invalidate_cache()
        return self.prices_payload()

    def sources_payload(self):
        return self.source_store.list_public()

    def probe_source_payload(self, body):
        return probe_source(body)

    def save_source_payload(self, body):
        result = self.source_store.upsert(body)
        self.invalidate_sources_cache()
        return result

    def delete_source_payload(self, source_id):
        result = self.source_store.delete(source_id)
        self.invalidate_sources_cache()
        return result

    def _write_custom_prices(self, payload):
        self.config_dir.mkdir(parents=True, exist_ok=True)
        target = self._custom_prices_path()
        data = json.dumps(payload, ensure_ascii=False, indent=2).encode("utf-8")
        fd, tmp_name = tempfile.mkstemp(prefix=".custom_prices_", dir=str(self.config_dir))
        try:
            with os.fdopen(fd, "wb") as handle:
                handle.write(data)
                handle.flush()
                os.fsync(handle.fileno())
            os.chmod(tmp_name, 0o600)
            os.replace(tmp_name, target)
        except BaseException:
            try:
                os.unlink(tmp_name)
            except OSError:
                pass
            raise
        self.invalidate_cache()

    def save_custom_price(self, *, provider, model, currency, rates):
        with self._price_lock:
            _, custom, _ = self._load_price_tables()
            providers = custom.setdefault("providers", {})
            if not isinstance(providers, dict):
                providers = {}
                custom["providers"] = providers
            prov_key = str(provider).strip().lower()
            existing_prov = next((k for k in providers if str(k).lower() == prov_key), prov_key)
            spec = providers.setdefault(existing_prov, {"currency": currency, "models": {}})
            if not isinstance(spec, dict):
                spec = {"currency": currency, "models": {}}
                providers[existing_prov] = spec
            models = spec.setdefault("models", {})
            if not isinstance(models, dict):
                models = {}
                spec["models"] = models
            mod_clean = str(model).strip()
            existing_mod = next((k for k in models if str(k).lower() == mod_clean.lower()), mod_clean)
            models[existing_mod] = {
                "currency": currency,
                "input": float(rates["input"]),
                "output": float(rates["output"]),
                "cacheRead": float(rates["cacheRead"]),
                "cacheWrite": float(rates["cacheWrite"]),
            }
            self._write_custom_prices(custom)
            return self.prices_payload()

    def delete_custom_price(self, *, provider, model):
        with self._price_lock:
            _, custom, _ = self._load_price_tables()
            providers = custom.get("providers")
            if isinstance(providers, dict):
                prov_key = str(provider).strip().lower()
                existing_prov = next((k for k in list(providers.keys()) if str(k).lower() == prov_key), None)
                if existing_prov and isinstance(providers.get(existing_prov), dict):
                    spec = providers[existing_prov]
                    models = spec.get("models") if isinstance(spec.get("models"), dict) else spec
                    mod_low = str(model).strip().lower()
                    existing_mod = next((k for k in list(models.keys()) if str(k).lower() == mod_low), None)
                    if existing_mod is not None:
                        del models[existing_mod]
                    if not models:
                        del providers[existing_prov]
            self._write_custom_prices(custom)
            return self.prices_payload()

    def _hidden_account_ids(self):
        """`hiddenAccounts` in code-config.json hides a quota card without touching the app."""
        try:
            cfg = json.loads((self.config_dir / "code-config.json").read_text(encoding="utf-8"))
        except (OSError, ValueError):
            return set()
        items = cfg.get("hiddenAccounts") if isinstance(cfg, dict) else None
        return {str(item).strip().casefold() for item in items if str(item).strip()} if isinstance(items, list) else set()

    def _refresh(self):
        native_accounts, proxy_balances, wb_snapshot = collect_native_accounts(
            include_workbuddy=self.source_store.local_proxy_enabled()
        )
        hidden = self._hidden_account_ids()
        if hidden:
            native_accounts = [a for a in native_accounts if str(a.get("id", "")).casefold() not in hidden]
        _, _, prices = self._load_price_tables()
        book = PriceBook(prices)
        now = datetime.now(timezone.utc)
        rows = list(self.reader.records(now)) if self.reader is not None else []
        if self.claude_reader is not None:
            try:
                rows = rows + list(self.claude_reader.records(now))
            except (OSError, RuntimeError):
                pass
        for extra in self.extra_readers:
            try:
                rows = rows + list(extra.records(now))
            except (OSError, RuntimeError):
                pass
        points = self.points.calculate(rows, wb_snapshot, now) if self.points else None
        has_valid_bal = isinstance(self._balances, list) and any(
            isinstance(item, dict) and item.get("remainingAmount") is not None for item in self._balances
        )
        ttl = 300 if has_valid_bal else 60
        if self._balances is None or time.monotonic() - self._balances_at >= ttl:
            self._balances = self.source_store.fetch_all()
            self._balances_at = time.monotonic()
        data = {
            "nativeAccounts": native_accounts,
            "nativeBalances": proxy_balances,
        }
        result = dashboard(data, rows, now, book, self._balances, points)
        match_keys = []
        for balance in result["balances"]:
            match_key = balance.pop("matchKey", None)
            if match_key and match_key not in match_keys:
                match_keys.append(match_key)
        if match_keys:
            result["matchKeys"] = match_keys
        if any(a.get("id") == "kiro" for a in native_accounts):
            ku = kiro_usage(now)
            if ku is not None:
                result["kiroUsage"] = ku
        return result


def make_handler(source, secret, chat_store=None, code_svc=None):
    store_lock = threading.Lock()
    store_holder = [chat_store]
    code_lock = threading.Lock()
    code_holder = [code_svc]
    chat_manager = chat_service.ChatRunManager()

    def _chat_store():
        if store_holder[0] is not None:
            return store_holder[0]
        with store_lock:
            if store_holder[0] is None:
                fallback_dir = Path(tempfile.mkdtemp(prefix="tokenboard-chat-"))
                store_holder[0] = chat_service.ChatStore(fallback_dir / "chat_sessions.sqlite3")
            return store_holder[0]

    def _code_svc():
        if code_holder[0] is not None:
            return code_holder[0]
        with code_lock:
            if code_holder[0] is None:
                code_holder[0] = code_service.CodeService()
            return code_holder[0]

    class Handler(BaseHTTPRequestHandler):
        timeout = 30

        def _authorized(self):
            auth = self.headers.get("Authorization", "")
            return hmac.compare_digest(auth.encode("utf-8"), ("Bearer " + secret).encode("utf-8"))

        @staticmethod
        def _chat_session_route(path):
            prefix = "/api/v1/chat/sessions/"
            if not path.startswith(prefix):
                return None, None
            rest = path[len(prefix):]
            if not rest:
                return None, None
            if "/" not in rest:
                return unquote(rest), None
            parts = [unquote(seg) for seg in rest.split("/") if seg]
            if len(parts) == 2:
                return parts[0], parts[1]
            return None, None

        @staticmethod
        def _chat_run_route(path):
            prefix = "/api/v1/chat/runs/"
            if not path.startswith(prefix):
                return None, None
            parts = [unquote(seg) for seg in path[len(prefix):].split("/") if seg]
            if len(parts) == 2:
                return parts[0], parts[1]
            return None, None

        @staticmethod
        def _chat_session_id(path):
            sid, sub = Handler._chat_session_route(path)
            return sid if sub is None else None

        @staticmethod
        def _parse_code_route(path):
            prefix = "/api/v1/code/"
            if not path.startswith(prefix):
                return None
            parts = [unquote(seg) for seg in path[len(prefix):].split("/") if seg]
            return parts

        def _send_json(self, status, payload):
            body = json.dumps(payload, ensure_ascii=False, allow_nan=False).encode("utf-8")
            self._send(status, body)

        def _content_length(self):
            try:
                length = int(self.headers.get("Content-Length") or 0)
            except (TypeError, ValueError):
                self._send(400, b'{"error":"bad length"}')
                return None
            if length < 0:
                self._send(400, b'{"error":"bad length"}')
                return None
            return length

        def _read_json_body(self, max_bytes=256 * 1024):
            length = self._content_length()
            if length is None:
                return None
            if length > max_bytes:
                self._send(413, b'{"error":"too large"}')
                return None
            raw = self.rfile.read(length) if length else b""
            try:
                body = json.loads(raw.decode("utf-8"))
            except (ValueError, UnicodeDecodeError):
                self._send(400, b'{"error":"bad json"}')
                return None
            if not isinstance(body, dict):
                self._send(400, b'{"error":"bad json"}')
                return None
            return body

        def _handle_code_get(self, parts, query_str):
            svc = _code_svc()
            qs = parse_qs(query_str)
            if parts == ["status"]:
                return self._send_json(200, svc.get_status())
            if parts == ["models"]:
                force = (qs.get("force") or [""])[0].strip().lower() in ("1", "true", "yes")
                return self._send_json(200, svc.list_models(force=force, engine=(qs.get("engine") or ["pi"])[0]))
            if parts == ["workspaces"]:
                browse = (qs.get("browse") or [None])[0]
                return self._send_json(200, svc.list_workspaces(browse=browse))
            if parts == ["sessions"]:
                engine = (qs.get("engine") or [None])[0]
                cwd = (qs.get("cwd") or [None])[0]
                q = (qs.get("q") or [None])[0]
                include_archived = (qs.get("includeArchived") or ["0"])[0] == "1"
                force = (qs.get("force") or ["0"])[0] == "1"
                return self._send_json(200, svc.list_sessions(
                    engine=engine, cwd_filter=cwd, query=q, include_archived=include_archived, force=force,
                ))
            if len(parts) == 2 and parts[0] == "sessions":
                with_res = (qs.get("withResources") or [""])[0].strip().lower() in ("1", "true", "yes")
                with_git = (qs.get("withGit") or ["1"])[0] != "0"
                detail = svc.get_session_detail(parts[1], with_resources=with_res, with_git=with_git)
                if detail is None:
                    return self._send(404, b'{"error":"not found"}')
                return self._send_json(200, detail)
            if len(parts) == 3 and parts[0] == "sessions" and parts[2] == "resources":
                res = svc.get_session_resources(parts[1])
                if res is None:
                    return self._send(404, b'{"error":"not found"}')
                return self._send_json(200, res)
            if len(parts) == 3 and parts[0] == "sessions" and parts[2] == "diff":
                rel_path = (qs.get("path") or [None])[0]
                diff = svc.get_session_diff(parts[1], rel_path=rel_path)
                if diff is None:
                    return self._send(404, b'{"error":"not found"}')
                return self._send_json(200, diff)
            if len(parts) == 3 and parts[0] == "sessions" and parts[2] == "events":
                try:
                    after_seq = int((qs.get("afterSeq") or ["0"])[0])
                except ValueError:
                    after_seq = 0
                client_kind = (qs.get("client") or ["ios"])[0]
                return self._handle_code_events(svc, parts[1], after_seq=after_seq, client_kind=client_kind)
            return self._send(404, b"{}")

        def _handle_code_events(self, svc, session_id, *, after_seq=0, client_kind="ios"):
            if not svc.has_session(session_id):
                return self._send(404, b'{"error":"not found"}')
            sub_id, backlog, sub_q = svc.hub.subscribe(
                session_id,
                after_seq=after_seq,
                client_kind=client_kind,
            )
            self.close_connection = True
            self.connection.settimeout(None)
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream; charset=utf-8")
            self.send_header("Cache-Control", "no-cache, no-store, private")
            self.send_header("X-Accel-Buffering", "no")
            self.send_header("X-Content-Type-Options", "nosniff")
            self.send_header("Connection", "close")
            self.end_headers()
            try:
                for evt in backlog:
                    chunk = f"data: {json.dumps(evt, ensure_ascii=False)}\n\n".encode("utf-8")
                    self.wfile.write(chunk)
                self.wfile.flush()
                while True:
                    try:
                        evt = sub_q.get(timeout=code_service.HEARTBEAT_SECONDS)
                    except queue.Empty:
                        evt = {"type": "heartbeat", "sessionId": session_id, "seq": svc.hub.latest_seq(session_id)}
                    chunk = f"data: {json.dumps(evt, ensure_ascii=False)}\n\n".encode("utf-8")
                    self.wfile.write(chunk)
                    self.wfile.flush()
            except (BrokenPipeError, ConnectionResetError, OSError):
                pass
            finally:
                svc.hub.unsubscribe(session_id, sub_id)

        def _handle_code_post(self, parts, body):
            svc = _code_svc()
            src = body.get("client") if isinstance(body.get("client"), str) else "ios"
            src = "cli" if src == "cli" else "ios"
            try:
                if parts == ["sessions"]:
                    cwd = body.get("cwd")
                    if not isinstance(cwd, str) or not cwd.strip():
                        return self._send_json(400, {"error": "请指定有效工作目录 cwd。"})
                    engine = body.get("engine") if isinstance(body.get("engine"), str) else "pi"
                    detail = svc.create_session(
                        cwd=cwd.strip(),
                        engine=engine,
                        model=body.get("model") if isinstance(body.get("model"), str) else None,
                        thinking_level=body.get("thinkingLevel") if isinstance(body.get("thinkingLevel"), str) else None,
                        title=body.get("title") if isinstance(body.get("title"), str) else None,
                        prompt=body.get("prompt") if isinstance(body.get("prompt"), str) else None,
                        source_client=src,
                        with_git=body.get("withGit") is not False,
                    )
                    return self._send_json(201, detail)
                if len(parts) == 3 and parts[0] == "sessions" and parts[2] == "manage":
                    return self._send_json(200, svc.manage_session(parts[1], body.get("action")))
                if len(parts) == 3 and parts[0] == "sessions" and parts[2] == "messages":
                    text = body.get("text") if isinstance(body.get("text"), str) else ""
                    attachments = body.get("attachments") if isinstance(body.get("attachments"), list) else None
                    if not text.strip() and not attachments:
                        return self._send_json(400, {"error": "消息内容不能为空。"})
                    mode = body.get("mode") if isinstance(body.get("mode"), str) else "prompt"
                    if mode not in ("prompt", "steer", "followUp"):
                        return self._send_json(400, {"error": "无效的发送模式。"})
                    return self._send_json(
                        200,
                        svc.send_message(
                            parts[1],
                            text=text.strip(),
                            mode=mode,
                            source_client=src,
                            attachments=attachments,
                        ),
                    )
                if len(parts) == 3 and parts[0] == "sessions" and parts[2] == "abort":
                    return self._send_json(200, svc.abort(parts[1], source_client=src))
                if len(parts) == 4 and parts[0] == "sessions" and parts[2] == "approvals":
                    return self._send_json(200, svc.respond_approval(parts[1], parts[3], decision=body, source_client=src))
            except KeyError as exc:
                return self._send_json(404, {"error": str(exc)})
            except (ValueError, RuntimeError) as exc:
                return self._send_json(400, {"error": str(exc)})
            return self._send(404, b"{}")

        def _handle_code_patch(self, parts, body):
            svc = _code_svc()
            if len(parts) == 3 and parts[0] == "sessions" and parts[2] == "config":
                src = body.get("client") if isinstance(body.get("client"), str) else "ios"
                src = "cli" if src == "cli" else "ios"
                try:
                    updated = svc.update_config(
                        parts[1],
                        model=body.get("model") if isinstance(body.get("model"), str) else None,
                        thinking_level=body.get("thinkingLevel") if isinstance(body.get("thinkingLevel"), str) else None,
                        title=body.get("title") if isinstance(body.get("title"), str) else None,
                        source_client=src,
                    )
                    return self._send_json(200, updated)
                except KeyError as exc:
                    return self._send_json(404, {"error": str(exc)})
                except (ValueError, RuntimeError) as exc:
                    return self._send_json(400, {"error": str(exc)})
            return self._send(404, b"{}")

        def do_GET(self):
            parts = urlsplit(self.path)
            path = parts.path
            if path == "/healthz":
                return self._send(200, b'{"status":"ok"}')
            code_parts = self._parse_code_route(path)
            if code_parts is not None:
                if not self._authorized():
                    return self._send(401, b"{}")
                try:
                    return self._handle_code_get(code_parts, parts.query)
                except KeyError:
                    return self._send_json(404, {"error": "未找到会话。"})
                except (RuntimeError, ValueError, OSError) as exc:
                    return self._send_json(400, {"error": str(exc)})
            chat_sid, chat_sub = self._chat_session_route(path)
            chat_rid, chat_rsub = self._chat_run_route(path)
            is_chat_events = (chat_sid is not None and chat_sub == "events") or (chat_rid is not None and chat_rsub == "events")
            session_id = chat_sid if (chat_sid is not None and chat_sub is None) else None
            if path not in (
                "/api/v1/snapshot",
                "/api/v1/widget",
                "/api/v1/prices",
                "/api/v1/sources",
                "/api/v1/chat/health",
                "/api/v1/chat/profile",
                "/api/v1/chat/sessions",
            ) and session_id is None and not is_chat_events:
                return self._send(404, b"{}")
            if not self._authorized():
                return self._send(401, b"{}")
            if path == "/api/v1/sources":
                if hasattr(source, "sources_payload"):
                    return self._send_json(200, source.sources_payload())
                return self._send_json(200, {"sources": [], "detectedLocalProxy": None})
            if path == "/api/v1/prices":
                if hasattr(source, "prices_payload"):
                    return self._send_json(200, source.prices_payload())
                return self._send_json(200, {"fxUsdCny": 7.0, "official": [], "custom": [], "unpriced": []})
            if path == "/api/v1/chat/health":
                qs = parse_qs(parts.query)
                force_raw = (qs.get("force") or [""])[0].strip().lower()
                force = force_raw in ("1", "true", "yes")
                return self._send_json(200, chat_service.health_status(force=force))
            if path == "/api/v1/chat/profile":
                return self._send_json(200, _chat_store().get_profile())
            if path == "/api/v1/chat/sessions":
                items = []
                for sess in _chat_store().list_sessions():
                    sess["isRunning"] = chat_manager.is_session_running(sess["id"])
                    items.append(sess)
                return self._send_json(200, {"sessions": items})
            if is_chat_events:
                qs = parse_qs(parts.query)
                try:
                    after_seq = int((qs.get("afterSeq") or ["0"])[0])
                except ValueError:
                    after_seq = 0
                return self._handle_chat_events(session_id=chat_sid, run_id=chat_rid, after_seq=after_seq)
            if session_id is not None:
                data = _chat_store().get_session(session_id)
                if data is None:
                    return self._send_json(404, {"error": "会话不存在", "canRetryFirstSubmission": True})
                active_run = chat_manager.active_run_info(session_id)
                if active_run is not None:
                    data["activeRun"] = active_run
                return self._send_json(200, data)
            try:
                snapshot = source.read()
                if snapshot.get("isStale") and self.headers.get("X-TokenBoard-Stale-OK") != "1":
                    return self._send(503, b"{}")
                if path == "/api/v1/widget":
                    snapshot = widget_snapshot(snapshot)
                body = json.dumps(snapshot, ensure_ascii=False, allow_nan=False, separators=(",", ":")).encode()
            except Exception:
                return self._send(503, b"{}")
            self._send(200, body)

        def do_PUT(self):
            path = urlsplit(self.path).path
            if path != "/api/v1/prices":
                return self._send(404, b"{}")
            if not self._authorized():
                return self._send(401, b"{}")
            if not hasattr(source, "save_custom_price"):
                return self._send_json(501, {"error": "价格配置不可用"})
            body = self._read_json_body(max_bytes=64 * 1024)
            if body is None:
                return
            provider = body.get("provider")
            model = body.get("model")
            currency = str(body.get("currency") or "USD").strip().upper()
            if not isinstance(provider, str) or not provider.strip() or len(provider.strip()) > 64:
                return self._send_json(400, {"error": "请填写有效来源 provider"})
            if not isinstance(model, str) or not model.strip() or len(model.strip()) > 200:
                return self._send_json(400, {"error": "请填写有效模型名 model"})
            if currency not in ("USD", "CNY"):
                return self._send_json(400, {"error": "币种仅支持 USD 或 CNY"})
            rates = {}
            for field in ("input", "output", "cacheRead", "cacheWrite"):
                val = body.get(field, 0)
                if isinstance(val, bool) or not isinstance(val, (int, float)) or not math.isfinite(val) or val < 0:
                    return self._send_json(400, {"error": f"价格字段 {field} 必须是非负有限数字"})
                rates[field] = float(val)
            payload = source.save_custom_price(
                provider=provider.strip(),
                model=model.strip(),
                currency=currency,
                rates=rates,
            )
            return self._send_json(200, payload)

        def do_PATCH(self):
            path = urlsplit(self.path).path
            code_parts = self._parse_code_route(path)
            if code_parts is not None:
                if not self._authorized():
                    return self._send(401, b"{}")
                body = self._read_json_body(max_bytes=64 * 1024)
                if body is None:
                    return
                return self._handle_code_patch(code_parts, body)
            if path == "/api/v1/chat/profile":
                if not self._authorized():
                    return self._send(401, b"{}")
                return self._update_profile()
            session_id = self._chat_session_id(path)
            if session_id is None:
                return self._send(404, b"{}")
            if not self._authorized():
                return self._send(401, b"{}")
            body = self._read_json_body(max_bytes=4096)
            if body is None:
                return
            title = body.get("title")
            previous = body.get("previousTitle")
            if not isinstance(title, str) or not isinstance(previous, str) or len(previous) > 500:
                return self._send(400, b'{"error":"bad title"}')
            title = " ".join(title.split())
            if not 1 <= len(title) <= 80:
                return self._send(400, b'{"error":"bad title"}')
            data = _chat_store().update_title_if_unchanged(session_id, title, previous)
            if data is None:
                return self._send(404, b'{"error":"not found"}')
            return self._send_json(200, data)

        def _update_profile(self):
            body = self._read_json_body(max_bytes=420 * 1024)
            if body is None:
                return
            profile = {}
            for field, limit in (("fullName", 120), ("nickname", 80), ("instructions", 8000)):
                value = body.get(field)
                if not isinstance(value, str) or len(value.strip()) > limit:
                    return self._send_json(400, {"error": "个人资料字段超出长度限制。"})
                try:
                    value.encode("utf-8")
                except UnicodeEncodeError:
                    return self._send_json(400, {"error": "个人资料包含无法保存的字符。"})
                profile[field] = value.strip()
            avatar = body.get("avatar")
            if avatar is not None:
                if not isinstance(avatar, str):
                    return self._send_json(400, {"error": "头像格式无效。"})
                try:
                    image = base64.b64decode(avatar, validate=True)
                except (ValueError, binascii.Error):
                    return self._send_json(400, {"error": "头像格式无效。"})
                if len(image) > 256 * 1024 or not image.startswith(b"\xff\xd8\xff") or not image.endswith(b"\xff\xd9"):
                    return self._send_json(400, {"error": "头像格式或大小无效。"})
            profile["avatar"] = avatar
            return self._send_json(200, _chat_store().save_profile(profile))

        def do_DELETE(self):
            parts = urlsplit(self.path)
            path = parts.path
            if path == "/api/v1/sources" or path.startswith("/api/v1/sources/"):
                if not self._authorized():
                    return self._send(401, b"{}")
                if not hasattr(source, "delete_source_payload"):
                    return self._send_json(501, {"error": "来源管理不可用"})
                source_id = unquote(path[len("/api/v1/sources/"):]).strip() if path.startswith("/api/v1/sources/") else None
                if not source_id:
                    qs = parse_qs(parts.query)
                    source_id = (qs.get("id") or [None])[0]
                if not source_id:
                    length = self._content_length()
                    if length is None:
                        return
                    if length > 0:
                        body = self._read_json_body(max_bytes=16 * 1024)
                        if body is None:
                            return
                        source_id = body.get("id")
                if not isinstance(source_id, str) or not source_id.strip():
                    return self._send_json(400, {"error": "请提供有效的来源 id"})
                return self._send_json(200, source.delete_source_payload(source_id.strip()))
            if path == "/api/v1/prices":
                if not self._authorized():
                    return self._send(401, b"{}")
                if not hasattr(source, "delete_custom_price"):
                    return self._send_json(501, {"error": "价格配置不可用"})
                qs = parse_qs(parts.query)
                provider = (qs.get("provider") or [None])[0]
                model = (qs.get("model") or [None])[0]
                if not provider or not model:
                    length = self._content_length()
                    if length is None:
                        return
                    if length > 0:
                        body = self._read_json_body(max_bytes=16 * 1024)
                        if body is None:
                            return
                        provider = body.get("provider")
                        model = body.get("model")
                if not isinstance(provider, str) or not provider.strip() or not isinstance(model, str) or not model.strip():
                    return self._send_json(400, {"error": "请提供 provider 和 model"})
                return self._send_json(200, source.delete_custom_price(provider=provider.strip(), model=model.strip()))
            session_id = self._chat_session_id(path)
            if path != "/api/v1/chat/sessions" and session_id is None:
                return self._send(404, b"{}")
            if not self._authorized():
                return self._send(401, b"{}")
            if path == "/api/v1/chat/sessions":
                chat_manager.abort_all()
                _chat_store().clear_sessions()
                return self._send(200, b'{"ok":true}')
            chat_manager.abort_session(session_id)
            if not _chat_store().delete_session(session_id):
                return self._send(404, b'{"error":"not found"}')
            return self._send(200, b'{"ok":true}')

        def do_POST(self):
            parts = urlsplit(self.path)
            path = parts.path
            code_parts = self._parse_code_route(path)
            if code_parts is not None:
                if not self._authorized():
                    return self._send(401, b"{}")
                is_code_msg = len(code_parts) == 3 and code_parts[0] == "sessions" and code_parts[2] == "messages"
                body = self._read_json_body(max_bytes=(12 * 1024 * 1024 if is_code_msg else 256 * 1024))
                if body is None:
                    return
                return self._handle_code_post(code_parts, body)
            chat_sid, chat_sub = self._chat_session_route(path)
            chat_rid, chat_rsub = self._chat_run_route(path)
            if chat_sid is not None and chat_sub == "abort":
                if not self._authorized():
                    return self._send(401, b"{}")
                return self._send_json(200, {"ok": chat_manager.abort_session(chat_sid)})
            if chat_rid is not None and chat_rsub == "abort":
                if not self._authorized():
                    return self._send(401, b"{}")
                return self._send_json(200, {"ok": chat_manager.abort_run(chat_rid)})
            if path == "/api/v1/prices/sync":
                if not self._authorized():
                    return self._send(401, b"{}")
                if not hasattr(source, "sync_remote_prices"):
                    return self._send_json(501, {"error": "价格同步不可用"})
                return self._send_json(200, source.sync_remote_prices())
            if path == "/api/v1/sources/probe":
                if not self._authorized():
                    return self._send(401, b"{}")
                if not hasattr(source, "probe_source_payload"):
                    return self._send_json(501, {"error": "来源探测不可用"})
                body = self._read_json_body(max_bytes=64 * 1024)
                if body is None:
                    return
                return self._send_json(200, source.probe_source_payload(body))
            if path == "/api/v1/sources":
                if not self._authorized():
                    return self._send(401, b"{}")
                if not hasattr(source, "save_source_payload"):
                    return self._send_json(501, {"error": "来源管理不可用"})
                body = self._read_json_body(max_bytes=64 * 1024)
                if body is None:
                    return
                try:
                    return self._send_json(200, source.save_source_payload(body))
                except ValueError as exc:
                    return self._send_json(400, {"error": str(exc)})
            if path not in ("/api/v1/chat/completions",
                            "/api/v1/chat/completions/edit", "/api/v1/chat/completions/retry"):
                return self._send(404, b"{}")
            if not self._authorized():
                return self._send(401, b"{}")
            body = self._read_json_body()
            if body is None:
                return
            qs = parse_qs(parts.query)
            async_param = (qs.get("async") or [""])[0].strip().lower() in ("1", "true", "yes")
            accept = self.headers.get("Accept", "").lower()
            async_mode = async_param or ("application/json" in accept and "text/event-stream" not in accept)
            return self._handle_chat_completion(
                body,
                editing=path.endswith("/edit"),
                retrying=path.endswith("/retry"),
                async_mode=async_mode,
            )

        def _handle_chat_events(self, *, session_id=None, run_id=None, after_seq=0):
            run = chat_manager.get_run(run_id) if run_id else chat_manager.get_session_run(session_id)
            if run is None:
                if session_id:
                    detail = _chat_store().get_session(session_id)
                    if detail is None:
                        return self._send(404, b'{"error":"not found"}')
                    self.close_connection = True
                    self.send_response(200)
                    self.send_header("Content-Type", "text/event-stream; charset=utf-8")
                    self.send_header("Cache-Control", "no-cache, no-store, private")
                    self.send_header("X-Accel-Buffering", "no")
                    self.send_header("X-Content-Type-Options", "nosniff")
                    self.send_header("Connection", "close")
                    self.end_headers()
                    try:
                        sync_evt = {"type": "sync", "session": detail["session"], "messages": detail["messages"]}
                        self.wfile.write(f"data: {json.dumps(sync_evt, ensure_ascii=False)}\n\n".encode("utf-8"))
                        self.wfile.write(b"data: [DONE]\n\n")
                        self.wfile.flush()
                    except (BrokenPipeError, ConnectionResetError, OSError):
                        pass
                    return
                return self._send(404, b'{"error":"not found"}')

            sub_id, backlog, sub_q, already_finished = run.subscribe(after_seq=after_seq)
            self.close_connection = True
            self.connection.settimeout(None)
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream; charset=utf-8")
            self.send_header("Cache-Control", "no-cache, no-store, private")
            self.send_header("X-Accel-Buffering", "no")
            self.send_header("X-Content-Type-Options", "nosniff")
            self.send_header("Connection", "close")
            self.end_headers()
            try:
                for seq, evt in backlog:
                    payload = {**evt, "seq": seq, "runId": run.run_id}
                    self.wfile.write(f"id: {seq}\ndata: {json.dumps(payload, ensure_ascii=False)}\n\n".encode("utf-8"))
                self.wfile.flush()
                if not already_finished:
                    while True:
                        try:
                            item = sub_q.get(timeout=20.0)
                        except queue.Empty:
                            hb = {"type": "heartbeat", "runId": run.run_id, "seq": run.seq}
                            self.wfile.write(f"data: {json.dumps(hb, ensure_ascii=False)}\n\n".encode("utf-8"))
                            self.wfile.flush()
                            continue
                        if item is None:
                            break
                        seq, evt = item
                        payload = {**evt, "seq": seq, "runId": run.run_id}
                        self.wfile.write(f"id: {seq}\ndata: {json.dumps(payload, ensure_ascii=False)}\n\n".encode("utf-8"))
                        self.wfile.flush()
                self.wfile.write(b"data: [DONE]\n\n")
                self.wfile.flush()
            except (BrokenPipeError, ConnectionResetError, OSError):
                pass
            finally:
                run.unsubscribe(sub_id)

        def _handle_chat_completion(self, body, *, editing=False, retrying=False, async_mode=False):
            session_id = body.get("sessionId")
            if session_id is not None and not isinstance(session_id, str):
                return self._send(400, b'{"error":"bad sessionId"}')
            message = body.get("message")
            if (
                not isinstance(message, str)
                or not message.strip()
                or len(message) > chat_service.MAX_MESSAGE_CHARS
            ):
                return self._send(400, b'{"error":"bad message"}')
            history = body.get("history")
            if history is not None and not isinstance(history, list):
                return self._send(400, b'{"error":"bad history"}')
            incognito = body.get("incognito", False)
            if not isinstance(incognito, bool):
                return self._send(400, b'{"error":"bad incognito"}')
            editing_message_id = body.get("editingMessageId") if editing else None
            if editing and (
                not session_id or incognito or not isinstance(editing_message_id, str) or not editing_message_id
            ):
                return self._send(400, b'{"error":"bad edit request"}')
            retry_message_id = body.get("retryMessageId") if retrying else None
            if retrying and (
                not session_id or incognito or not isinstance(retry_message_id, str) or not retry_message_id
            ):
                return self._send(400, b'{"error":"bad retry request"}')
            thinking = body.get("thinking")
            if thinking is not None:
                if not isinstance(thinking, str) or thinking.strip().lower() not in chat_service.VALID_THINKING_LEVELS:
                    return self._send(400, b'{"error":"bad thinking level"}')
                thinking = thinking.strip().lower()
            web_search = body.get("webSearch", True)
            if not isinstance(web_search, bool):
                return self._send(400, b'{"error":"bad webSearch"}')
            tool_access_mode = body.get("toolAccessMode")
            if tool_access_mode is not None:
                if not isinstance(tool_access_mode, str) or tool_access_mode.strip().lower() not in chat_service.VALID_TOOL_ACCESS_MODES:
                    return self._send(400, b'{"error":"bad toolAccessMode"}')
                tool_access_mode = tool_access_mode.strip().lower()
            project_instructions = body.get("projectInstructions")
            if project_instructions is not None:
                if not isinstance(project_instructions, str) or len(project_instructions) > chat_service.MAX_PROJECT_INSTRUCTIONS_CHARS:
                    return self._send(400, b'{"error":"bad projectInstructions"}')

            new_session_id = body.get("newSessionId")
            options = {}
            start = chat_manager.start_run
            if new_session_id is not None:
                if (session_id or incognito or editing or retrying or not async_mode
                        or not isinstance(new_session_id, str)
                        or re.fullmatch(r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}", new_session_id) is None):
                    return self._send_json(400, {"error": "无效的新会话标识。"})
                options["new_session_id"] = new_session_id
                start = chat_manager.start_new_run
            run = start(
                _chat_store(),
                **options,
                session_id=session_id or None,
                message=message,
                history=history,
                incognito=incognito,
                thinking=thinking,
                editing_message_id=editing_message_id,
                retry_message_id=retry_message_id,
                personalize=not (incognito and body.get("purpose") == "title"),
                web_search=web_search,
                tool_access_mode=tool_access_mode,
                project_instructions=project_instructions,
            )
            if run is None:
                return self._send_json(409, {"error": "会话已保存，请重新同步。"})
            if async_mode:
                return self._send_json(200, {
                    "runId": run.run_id,
                    "sessionId": run.session_id,
                    "title": run.title,
                    "incognito": run.incognito,
                    "userMessageId": run.user_message_id,
                    "copiedMessageIds": run.copied_ids,
                    "assistantMessageId": run.assistant_message_id,
                    "latestSeq": run.seq,
                    "afterSeq": 0,
                })

            sub_id, backlog, sub_q, already_finished = run.subscribe(after_seq=0)
            self.close_connection = True
            self.connection.settimeout(None)
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream; charset=utf-8")
            self.send_header("Cache-Control", "no-cache, no-store, private")
            self.send_header("X-Accel-Buffering", "no")
            self.send_header("X-Content-Type-Options", "nosniff")
            self.send_header("Connection", "close")
            self.end_headers()
            try:
                for _, evt in backlog:
                    chunk = f"data: {json.dumps(evt, ensure_ascii=False)}\n\n".encode("utf-8")
                    self.wfile.write(chunk)
                self.wfile.flush()
                if not already_finished:
                    while True:
                        try:
                            item = sub_q.get(timeout=15.0)
                        except queue.Empty:
                            self.wfile.write(b": heartbeat\n\n")
                            self.wfile.flush()
                            continue
                        if item is None:
                            break
                        _, evt = item
                        chunk = f"data: {json.dumps(evt, ensure_ascii=False)}\n\n".encode("utf-8")
                        self.wfile.write(chunk)
                        self.wfile.flush()
                self.wfile.write(b"data: [DONE]\n\n")
                self.wfile.flush()
            except (BrokenPipeError, ConnectionResetError, OSError):
                pass
            finally:
                run.unsubscribe(sub_id)

        def _send(self, status, body):
            self.send_response(status)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store, private")
            self.send_header("X-Content-Type-Options", "nosniff")
            self.end_headers()
            try:
                self.wfile.write(body)
            except (BrokenPipeError, ConnectionResetError):
                pass

        def log_message(self, *args):
            pass
    return Handler


class _ReusableThreadingHTTPServer(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True


def ensure_api_token(config_dir: Path = CONF) -> str:
    config_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
    secret_path = config_dir / "native-api-token"
    if secret_path.is_symlink():
        raise RuntimeError("native API token permissions are unsafe")
    if not secret_path.exists():
        token_val = secrets.token_urlsafe(48)
        fd = os.open(secret_path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(token_val + "\n")
            handle.flush()
            os.fsync(handle.fileno())
    if secret_path.stat().st_mode & 0o077:
        raise RuntimeError("native API token permissions are unsafe")
    secret = secret_path.read_text(encoding="utf-8").strip()
    if len(secret) < 32:
        raise RuntimeError("native API token is invalid")
    return secret


def build_default_source(config_dir: Path = CONF) -> SnapshotSource:
    wb_reader = WorkBuddyGatewayUsageReader()
    pi_skip = ("workbuddy",) if wb_reader.is_available() else ()
    reader = CodexUsageReader(
        Path(os.environ.get("TOKENBOARD_SESSIONS_DIR", HOME / ".codex/sessions")),
        None,
        config_dir / "native_usage_snapshots.sqlite3",
    )
    wb_status = Path(os.environ.get(
        "TOKENBOARD_WORKBUDDY_STATUS",
        str(HOME / "Library/Application Support/WorkBuddy Gateway/workbuddy-status.json"),
    ))
    points = WorkBuddyPoints(
        config_dir / "native_workbuddy_points.sqlite3",
        wb_status,
        config_dir / "workbuddy_points.json",
    )
    claude_reader = NativeClaudeCodeUsageReader()
    pi_reader = PiUsageReader(
        Path(os.environ.get("TOKENBOARD_PI_SESSIONS_DIR", HOME / ".pi/agent/sessions")),
        skip_providers=pi_skip,
    )
    grok_reader = GrokUsageReader()
    agy_reader = AntigravityUsageReader()
    return SnapshotSource(
        reader,
        config_dir=config_dir,
        points=points,
        claude_reader=claude_reader,
        extra_readers=(pi_reader, grok_reader, agy_reader, wb_reader),
    )


def main(*, host: str | None = None, port: int | None = None):
    secret = ensure_api_token(CONF)
    source = build_default_source(CONF)
    source.remote_catalog.sync_if_stale_async(source.invalidate_cache)
    source.fx_store.sync_if_stale_async(source.invalidate_cache)

    def archive_loop():
        while True:
            try:
                source.remote_catalog.sync_if_stale_async(source.invalidate_cache)
                source.fx_store.sync_if_stale_async(source.invalidate_cache)
                source.read()
            except Exception:
                # The API retries and reports unavailable if archival still fails.
                pass
            time.sleep(60)

    code_svc = code_service.CodeService()
    cfg = code_svc.config.load()
    bind_host = host if host is not None else code_svc.config.bind_host()
    bind_port = int(port if port is not None else os.environ.get("TOKENBOARD_PORT", str(cfg.get("port") or 8766)))
    address = (bind_host, bind_port)
    with _ReusableThreadingHTTPServer(address, BaseHTTPRequestHandler) as server:
        chat_store = chat_service.open_workspace(CONF / "chat_sessions.sqlite3")
        server.RequestHandlerClass = make_handler(source, secret, chat_store=chat_store, code_svc=code_svc)
        threading.Thread(target=archive_loop, name="snapshot-archive", daemon=True).start()
        try:
            server.serve_forever()
        finally:
            code_svc.close()


if __name__ == "__main__":
    main()
