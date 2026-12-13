"""Universal balance, relay quota, local proxy, and VPN subscription probing & storage.

Standard-library Python implementation with safe redirects, secret masking, and zero personal hardcoding.
"""
from __future__ import annotations

import hashlib
import ipaddress
import json
import math
import os
import re
import secrets
import socket
import ssl
import tempfile
import threading
import time
from datetime import datetime, timezone
from pathlib import Path
from urllib.error import HTTPError, URLError
from urllib.parse import parse_qs, unquote, urlsplit
from urllib.request import HTTPRedirectHandler, Request, build_opener

if __package__:
    from .quota_collectors import collect_workbuddy_status, iso_timestamp
else:
    from quota_collectors import collect_workbuddy_status, iso_timestamp

HOME = Path.home()
DEFAULT_CONF = Path(os.environ.get("TOKENBOARD_CONFIG_DIR", HOME / ".config/tokenboard"))

CURRENCY_SYMBOLS = {
    "USD": "$",
    "CNY": "¥",
    "RMB": "¥",
    "EUR": "€",
    "GBP": "£",
}

SYMBOL_CURRENCIES = {
    "$": "USD",
    "US$": "USD",
    "¥": "CNY",
    "￥": "CNY",
    "€": "EUR",
    "£": "GBP",
}

PROBE_CANDIDATES = (
    "v1/usage",
    "user/balance",
    "api/user/info",
    "user/info",
    "v1/user/balance",
    "v1/users/me/balance",
    "dashboard/billing/credit_grants",
    "api/v1/credits",
    "credit",
    "api/credit",
    "billing/credit",
)

BALANCE_KEY_PRIORITY = (
    "total_available_credits",
    "available_credits",
    "available_balance",
    "remaining_balance",
    "remaining",
    "balance",
    "total_balance",
    "totalBalance",
    "available",
    "left",
    "quota",
    "credit",
    "total_credits",
    "total_granted",
    "money",
    "amount",
)

CNY_HOST_HINTS = (
    "deepseek.com",
    "moonshot.cn",
    "siliconflow.cn",
    "bigmodel.cn",
    "dashscope.aliyuncs.com",
    "volces.com",
    "hunyuan.cloud.tencent.com",
)


def _normalized_port(parsed) -> int | None:
    try:
        if parsed.port is not None:
            return parsed.port
    except ValueError:
        return None
    if parsed.scheme == "http":
        return 80
    if parsed.scheme == "https":
        return 443
    return None


# Clash / Surge 等 TUN 模式的 fake-ip 段：本地 DNS 会把所有域名解析到这里（198.18.0.0/15），
# 真实出网仍由代理完成，因此放行；10/8、172.16/12、192.168/16、127/8、链路本地等真实内网段继续拒绝。
_FAKE_IP_NETWORK = ipaddress.ip_network("198.18.0.0/15")


def _describe_fetch_error(exc: BaseException) -> str:
    """把异常压成能显示在卡片副标题上的一句中文。"""
    if isinstance(exc, (TimeoutError, socket.timeout)):
        return "请求超时"
    if isinstance(exc, socket.gaierror):
        return "域名解析失败"
    if isinstance(exc, ssl.SSLError):
        return "TLS 校验失败"
    if isinstance(exc, HTTPError) and getattr(exc, "code", None):
        return f"HTTP {exc.code}"
    if isinstance(exc, URLError):
        return f"网络错误：{getattr(exc, 'reason', exc)}"
    text = str(exc).strip() or exc.__class__.__name__
    return text if len(text) <= 40 else text[:40] + "…"


def _assert_safe_public_url(url: str) -> None:
    if os.environ.get("TOKENBOARD_ALLOW_PRIVATE_PROBE") == "1":
        return
    parsed = urlsplit(url)
    host = (parsed.hostname or "").strip().rstrip(".")
    if not host:
        raise ValueError("URL 缺少有效主机名")
    low = host.lower()
    if low in ("localhost", "localhost.localdomain") or low.endswith(".local"):
        raise ValueError("出于安全限制，默认禁止访问本机或局域网地址")
    port = _normalized_port(parsed) or 443
    try:
        infos = socket.getaddrinfo(host, port, type=socket.SOCK_STREAM)
    except OSError as exc:
        raise ValueError(f"无法解析主机 {host}: {exc}") from exc
    if not infos:
        raise ValueError(f"无法解析主机 {host}")
    for info in infos:
        raw_ip = info[4][0].split("%", 1)[0]
        ip = ipaddress.ip_address(raw_ip)
        unwrapped = getattr(ip, "ipv4_mapped", None) or ip
        if unwrapped.version == 4 and unwrapped in _FAKE_IP_NETWORK:
            continue
        if not unwrapped.is_global:
            raise ValueError(f"出于安全限制，默认禁止访问内网/保留地址（{host}）")


class SameHostRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        old, new = urlsplit(req.full_url), urlsplit(newurl)
        if (
            new.scheme != "https"
            or new.hostname != old.hostname
            or _normalized_port(new) != _normalized_port(old)
        ):
            raise HTTPError(newurl, code, "redirect denied", headers, fp)
        _assert_safe_public_url(newurl)
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def normalize_base_url(raw: str) -> str:
    s = str(raw or "").strip().rstrip("/")
    if not s:
        return ""
    if not s.startswith(("http://", "https://")):
        s = "https://" + s
    if s.lower().endswith("/v1"):
        s = s[:-3]
    return s.rstrip("/")


def balance_match_key(base_url: str, api_key: str) -> dict | None:
    try:
        host = (urlsplit(normalize_base_url(base_url)).hostname or "").lower().strip(".")
        host = host.encode("idna").decode("ascii")
    except (ValueError, UnicodeError):
        return None
    key = api_key.strip()
    if not host or not key:
        return None
    return {"normalizedHost": host, "keyHashPrefix": hashlib.sha256(key.encode("utf-8")).hexdigest()[:16]}


def extract_subscription_url(raw: str) -> str:
    """Support plain https URLs as well as clash://install-config?url=... QR payloads."""
    s = str(raw or "").strip()
    if not s:
        return ""
    parsed = urlsplit(s)
    if parsed.scheme.lower() == "clash":
        qs = parse_qs(parsed.query)
        target = (qs.get("url") or [""])[0].strip()
        if target:
            return unquote(target)
    return s


def _mask_secret(secret: str) -> str:
    s = str(secret or "").strip()
    if not s:
        return ""
    if len(s) <= 8:
        return "••••"
    return f"{s[:4]}••••{s[-4:]}"


def _mask_url(url: str) -> str:
    raw = str(url or "").strip()
    if not raw:
        return ""
    parsed = urlsplit(raw)
    if not parsed.scheme or not parsed.hostname:
        return raw
    base = f"{parsed.scheme}://{parsed.hostname}"
    if parsed.port:
        base += f":{parsed.port}"
    path = parsed.path or ""
    if len(path) > 16:
        path = path[:10] + "…" + path[-4:]
    suffix = "?••••" if parsed.query else ""
    return f"{base}{path}{suffix}"


def currency_symbol_for(code: str | None) -> str | None:
    if not code:
        return None
    up = str(code).strip().upper()
    return CURRENCY_SYMBOLS.get(up)


def _to_number_and_symbol(value) -> tuple[float | None, str | None]:
    if isinstance(value, (int, float)) and not isinstance(value, bool):
        f = float(value)
        return (f, None) if math.isfinite(f) else (None, None)
    if isinstance(value, str):
        text = value.strip()
        if not text:
            return None, None
        sym = None
        for prefix, code in sorted(SYMBOL_CURRENCIES.items(), key=lambda x: -len(x[0])):
            if text.startswith(prefix):
                sym = code
                text = text[len(prefix):].strip()
                break
        cleaned = text.replace(",", "")
        try:
            f = float(cleaned)
            return (f, sym) if math.isfinite(f) else (None, None)
        except ValueError:
            return None, None
    return None, None


def resolve_json_path(obj, path: str) -> tuple[float | None, str | None]:
    if not path:
        return None, None
    cur = obj
    for part in path.split("."):
        if isinstance(cur, list):
            try:
                idx = int(part)
                cur = cur[idx]
            except (ValueError, IndexError):
                return None, None
        elif isinstance(cur, dict):
            if part in cur:
                cur = cur[part]
            else:
                low = part.casefold()
                match = next((v for k, v in cur.items() if str(k).casefold() == low), None)
                if match is None:
                    return None, None
                cur = match
        else:
            return None, None
    return _to_number_and_symbol(cur)


def _normalize_currency_code(raw) -> str | None:
    if not isinstance(raw, str):
        return None
    up = raw.strip().upper()
    if not up:
        return None
    if up in SYMBOL_CURRENCIES:
        return SYMBOL_CURRENCIES[up]
    if up == "RMB":
        return "CNY"
    if up in ("USD", "CNY", "EUR", "GBP"):
        return up
    return up if len(up) <= 6 and up.isalpha() else None


def detect_currency(json_obj, base_url: str = "", explicit_currency: str = "AUTO", value_hint: str | None = None) -> str:
    explicit = _normalize_currency_code(explicit_currency)
    if explicit and explicit != "AUTO":
        return explicit
    if value_hint:
        norm = _normalize_currency_code(value_hint)
        if norm:
            return norm
    if isinstance(json_obj, dict):
        # DeepSeek balance_infos[0].currency
        infos = json_obj.get("balance_infos")
        if isinstance(infos, list) and infos and isinstance(infos[0], dict):
            c = _normalize_currency_code(infos[0].get("currency"))
            if c:
                return c
        data = json_obj.get("data")
        if isinstance(data, dict):
            c = _normalize_currency_code(data.get("currency") or data.get("unit"))
            if c:
                return c
        c = _normalize_currency_code(json_obj.get("currency"))
        if c:
            return c
    host = (urlsplit(normalize_base_url(base_url)).hostname or "").lower()
    if host.endswith(".cn") or any(h in host for h in CNY_HOST_HINTS):
        return "CNY"
    return "USD"


def extract_balance_path(json_obj: dict, base_url: str = "") -> tuple[str | None, float | None, str]:
    """Identify numeric balance path & currency from arbitrary JSON payloads."""
    # OpenRouter /api/v1/credits style: data.total_credits - data.total_usage
    data = json_obj.get("data") if isinstance(json_obj.get("data"), dict) else None
    if data and "total_credits" in data and "total_usage" in data:
        tot, _ = _to_number_and_symbol(data.get("total_credits"))
        used, _ = _to_number_and_symbol(data.get("total_usage"))
        if tot is not None and used is not None:
            return "data.__openrouter_remaining__", max(0.0, tot - used), detect_currency(json_obj, base_url)

    def _check_dict(d: dict, prefix: str) -> tuple[str, float, str | None] | None:
        # NewAPI / OneAPI style: quota + quota_per_unit
        if "quota" in d and "quota_per_unit" in d:
            q, _ = _to_number_and_symbol(d.get("quota"))
            per, _ = _to_number_and_symbol(d.get("quota_per_unit"))
            if q is not None and per is not None and per > 0:
                return (f"{prefix}__newapi_quota__" if prefix else "__newapi_quota__", q / per, None)
        for key in BALANCE_KEY_PRIORITY:
            if key in d:
                val, hint = _to_number_and_symbol(d[key])
                if val is not None:
                    full_path = f"{prefix}{key}" if prefix else key
                    return full_path, val, hint
        return None

    found = _check_dict(json_obj, "")
    if found is None:
        for k, v in json_obj.items():
            if isinstance(v, dict):
                found = _check_dict(v, f"{k}.")
                if found is not None:
                    break
            elif isinstance(v, list) and v and isinstance(v[0], dict):
                found = _check_dict(v[0], f"{k}.0.")
                if found is not None:
                    break
    if found is None:
        return None, None, detect_currency(json_obj, base_url)
    path, amt, hint = found
    currency = detect_currency(json_obj, base_url, value_hint=hint)
    return path, amt, currency


def _build_url_candidates(base_url: str, sub_path: str) -> str:
    base = normalize_base_url(base_url)
    sub = "/" + str(sub_path or "").strip().lstrip("/")
    return base + sub


def _request_json(url: str, api_key: str, *, timeout: float = 12.0, opener=None) -> tuple[int, dict | None, str]:
    parsed = urlsplit(url)
    if parsed.scheme not in ("http", "https") or not parsed.hostname or parsed.username or parsed.password:
        raise ValueError("URL 格式无效或包含不安全字符")
    if opener is None:
        _assert_safe_public_url(url)
    headers = {
        "Accept": "application/json",
        "User-Agent": "TokenBoard/1.0",
    }
    if api_key:
        headers["Authorization"] = f"Bearer {api_key}"
    req = Request(url, headers=headers, method="GET")
    client = opener or build_opener(SameHostRedirect())
    try:
        with client.open(req, timeout=timeout) as resp:
            status = getattr(resp, "status", 200)
            raw = resp.read(256 * 1024).decode("utf-8", errors="replace")
            try:
                parsed_json = json.loads(raw)
            except ValueError:
                parsed_json = None
            return status, parsed_json if isinstance(parsed_json, dict) else None, raw[:180]
    except HTTPError as exc:
        try:
            body = exc.read(180).decode("utf-8", errors="replace")
        except Exception:
            body = ""
        finally:
            exc.close()
        return exc.code, None, body


def detect_api_balance_spec(base_url: str, api_key: str = "", *, opener=None) -> dict:
    """Auto-detect endpoint path, JSON field path, and currency for an API / relay base URL."""
    base = normalize_base_url(base_url)
    if not base:
        return {"ok": False, "error": "请填写有效的 Base URL"}
    host = (urlsplit(base).hostname or "").lower()

    def _try_spec(service_type: str, sub: str, path: str, currency: str, note: str) -> dict | None:
        if not api_key.strip():
            return {
                "ok": True,
                "serviceType": service_type,
                "balanceUrl": sub,
                "balancePath": path,
                "currency": currency,
                "currencySymbol": currency_symbol_for(currency),
                "note": note,
            }
        url = _build_url_candidates(base, sub)
        try:
            status, payload, raw_snippet = _request_json(url, api_key.strip(), timeout=8.0, opener=opener)
        except (ValueError, URLError, OSError) as exc:
            return {"ok": False, "serviceType": service_type, "balanceUrl": sub, "balancePath": path,
                    "currency": currency, "error": f"连接失败: {exc}"}
        if status in (401, 403):
            return {"ok": False, "serviceType": service_type, "balanceUrl": sub, "balancePath": path,
                    "currency": currency,
                    "error": f"HTTP {status}（鉴权失败：中转站余额接口可能需要用户访问令牌，而非聊天用的 API Key）"}
        if not (200 <= status < 300) or payload is None:
            return None
        amt, cur = _evaluate_json_amount(payload, service_type=service_type, balance_path=path, base_url=base, explicit_currency="AUTO")
        if amt is None:
            return None
        return {
            "ok": True,
            "serviceType": service_type,
            "balanceUrl": sub,
            "balancePath": path,
            "currency": cur,
            "currencySymbol": currency_symbol_for(cur),
            "amount": amt,
            "formattedValue": f"{amt:,.2f}",
            "note": note,
        }

    if "deepseek.com" in host:
        res = _try_spec("deepseek", "user/balance", "balance_infos.0.total_balance", "CNY", "已识别：DeepSeek 官方")
        if res is not None:
            return res
    if "openai.com" in host:
        res = _try_spec("openai", "dashboard/billing/credit_grants", "total_available_credits", "USD", "已识别：OpenAI 官方")
        if res is not None:
            return res
    if "openrouter.ai" in host:
        res = _try_spec("openrouter", "api/v1/credits", "data.__openrouter_remaining__", "USD", "已识别：OpenRouter 官方")
        if res is not None:
            return res
    if "moonshot.cn" in host or "moonshot.ai" in host:
        cur = "CNY" if "moonshot.cn" in host else "USD"
        res = _try_spec("custom", "v1/users/me/balance", "data.available_balance", cur, "已识别：Moonshot / Kimi")
        if res is not None:
            return res
    if "siliconflow.cn" in host:
        res = _try_spec("custom", "v1/user/info", "data.totalBalance", "CNY", "已识别：SiliconFlow")
        if res is not None:
            return res

    first_200 = None
    first_auth_err = None
    for sub in PROBE_CANDIDATES:
        url = _build_url_candidates(base, sub)
        try:
            status, payload, raw_snippet = _request_json(url, api_key.strip(), timeout=8.0, opener=opener)
        except (ValueError, URLError, OSError):
            continue
        if status in (401, 403) and first_auth_err is None:
            first_auth_err = (sub, status)
            continue
        if not (200 <= status < 300) or payload is None:
            continue
        path, amt, cur = extract_balance_path(payload, base)
        if path and amt is not None:
            svc_type = "newapi" if sub in ("api/user/info", "user/info") else "custom"
            return {
                "ok": True,
                "serviceType": svc_type,
                "balanceUrl": sub,
                "balancePath": path,
                "currency": cur,
                "currencySymbol": currency_symbol_for(cur),
                "amount": amt,
                "formattedValue": f"{amt:,.2f}",
                "note": f"已自动探测（/{sub}）",
            }
        if first_200 is None:
            first_200 = (sub, raw_snippet)

    if first_200 is not None:
        sub, _ = first_200
        return {
            "ok": False,
            "serviceType": "custom",
            "balanceUrl": sub,
            "balancePath": "",
            "currency": detect_currency({}, base),
            "error": f"探测到 /{sub} 返回 200，但未识别出余额字段（请手动填写 JSON 字段路径）。",
        }
    if first_auth_err is not None:
        sub, status = first_auth_err
        return {
            "ok": False,
            "serviceType": "newapi",
            "balanceUrl": sub,
            "balancePath": "data.balance",
            "currency": detect_currency({}, base),
            "error": f"HTTP {status}（鉴权失败：中转站余额接口可能需要用户访问令牌，而非聊天用的 API Key）",
        }
    return {
        "ok": False,
        "serviceType": "newapi",
        "balanceUrl": "api/user/info",
        "balancePath": "data.balance",
        "currency": detect_currency({}, base),
        "error": "未能自动探测，已按 New API / One API 兜底；可手动填写接口路径与 JSON 字段。",
    }


def _evaluate_json_amount(
    json_obj: dict,
    *,
    service_type: str,
    balance_path: str,
    base_url: str,
    explicit_currency: str,
) -> tuple[float | None, str]:
    currency = detect_currency(json_obj, base_url, explicit_currency=explicit_currency)
    if balance_path == "data.__openrouter_remaining__":
        d = json_obj.get("data") or {}
        tot, _ = _to_number_and_symbol(d.get("total_credits"))
        used, _ = _to_number_and_symbol(d.get("total_usage"))
        if tot is not None and used is not None:
            return max(0.0, tot - used), currency
    if balance_path.endswith("__newapi_quota__"):
        prefix = balance_path[:-len("__newapi_quota__")].rstrip(".")
        target = json_obj.get(prefix) if prefix and isinstance(json_obj.get(prefix), dict) else json_obj
        q, _ = _to_number_and_symbol(target.get("quota"))
        per, _ = _to_number_and_symbol(target.get("quota_per_unit"))
        if q is not None and per is not None and per > 0:
            return q / per, currency

    if balance_path:
        amt, hint = resolve_json_path(json_obj, balance_path)
        if amt is not None:
            return amt, detect_currency(json_obj, base_url, explicit_currency=explicit_currency, value_hint=hint)

    if service_type == "deepseek":
        infos = json_obj.get("balance_infos")
        if isinstance(infos, list) and infos and isinstance(infos[0], dict):
            amt, hint = _to_number_and_symbol(infos[0].get("total_balance"))
            if amt is not None:
                return amt, detect_currency(json_obj, base_url, explicit_currency=explicit_currency, value_hint=hint)
    elif service_type == "newapi":
        d = json_obj.get("data")
        if isinstance(d, dict):
            for key in ("balance", "quota", "available_balance", "remaining"):
                if key in d:
                    amt, hint = _to_number_and_symbol(d.get(key))
                    if amt is not None:
                        if key == "quota":
                            per, _ = _to_number_and_symbol(d.get("quota_per_unit"))
                            if per and per > 0:
                                amt = amt / per
                        return amt, detect_currency(json_obj, base_url, explicit_currency=explicit_currency, value_hint=hint)
    # Fallback smart scan
    _, amt, auto_cur = extract_balance_path(json_obj, base_url)
    if amt is not None:
        final_cur = explicit_currency if explicit_currency and explicit_currency != "AUTO" else auto_cur
        return amt, final_cur
    return None, currency


def fetch_api_balance(source: dict, *, opener=None) -> dict:
    source_id = str(source.get("id") or "api")
    name = str(source.get("name") or "API 余额")
    base = normalize_base_url(source.get("baseUrl", ""))
    service_type = str(source.get("serviceType") or "auto").lower()
    sub = str(source.get("balanceUrl") or "").strip().lstrip("/")
    if not sub:
        sub = {"deepseek": "user/balance", "newapi": "api/user/info", "openai": "dashboard/billing/credit_grants", "openrouter": "api/v1/credits"}.get(service_type, "")
    balance_path = str(source.get("balancePath") or "").strip()
    explicit_cur = str(source.get("currency") or "AUTO").upper()
    api_key = str(source.get("apiKey") or "").strip()

    symbol = "circle" if "deepseek" in base.lower() or "deepseek" in name.lower() else "creditcard"
    base_result = {
        "id": source_id,
        "name": name,
        "symbol": symbol,
        "value": "—",
        "unit": explicit_cur if explicit_cur != "AUTO" else "USD",
        "caption": "账户余额",
        "remainingAmount": None,
        "totalAmount": None,
    }
    def failed(reason: str) -> dict:
        # 保留占位数值，但把原因写进 caption，避免界面只剩一个「—」。
        return {**base_result, "caption": f"账户余额 · {reason}"}

    def success(amount: float, currency: str, symbol_hint: str = "") -> dict:
        return {
            "id": source_id,
            "name": name,
            "symbol": symbol,
            "value": f"{amount:,.2f}",
            "unit": currency,
            "currencySymbol": symbol_hint or currency_symbol_for(currency),
            "caption": "账户余额",
            "remainingAmount": amount,
            "totalAmount": None,
            "observedAt": iso_timestamp(time.time()),
        }

    if not base or not api_key:
        return failed("未配置地址或 API Key")

    if not sub and not balance_path:
        # 中转站余额路径各家不同，auto 模式交给探测器；不能默认去猜 api/user/info（多数站点该路径返回网站 HTML，状态仍是 200）
        detected = detect_api_balance_spec(base, api_key, opener=opener)
        if detected.get("ok") and detected.get("amount") is not None:
            return success(float(detected["amount"]), str(detected.get("currency") or "USD"),
                           str(detected.get("currencySymbol") or ""))
        if not detected.get("ok"):
            return failed(str(detected.get("error") or "未能自动探测余额接口"))
    if not sub:
        sub = "api/user/info"

    url = _build_url_candidates(base, sub)
    try:
        status, payload, snippet = _request_json(url, api_key, timeout=12.0, opener=opener)
    except Exception as exc:
        return failed(_describe_fetch_error(exc))
    if not (200 <= status < 300):
        hint = "（需用户访问令牌）" if status in (401, 403) else ""
        return failed(f"HTTP {status}{hint}")
    if payload is None:
        return failed(f"HTTP {status} 返回的不是 JSON")
    amt, cur = _evaluate_json_amount(
        payload,
        service_type=service_type,
        balance_path=balance_path,
        base_url=base,
        explicit_currency=explicit_cur,
    )
    if amt is None:
        return failed("未能在返回的 JSON 中解析出余额")
    return success(amt, cur)


def fetch_vpn_subscription(url: str, *, source_id: str = "vpn", name: str = "订阅流量", opener=None) -> dict:
    clean_url = extract_subscription_url(url)
    result = {
        "id": source_id,
        "name": name or "订阅流量",
        "symbol": "cloud",
        "value": "—",
        "unit": "GB",
        "caption": "剩余流量",
        "usedCaption": "已用流量",
        "remainingAmount": None,
        "totalAmount": None,
    }
    parsed = urlsplit(clean_url)
    if parsed.scheme != "https" or not parsed.hostname or parsed.username or parsed.password:
        return {**result, "caption": "剩余流量 · 仅支持 https 订阅链接"}
    if opener is None:
        _assert_safe_public_url(clean_url)
    client = opener or build_opener(SameHostRedirect())
    with client.open(Request(clean_url, headers={"User-Agent": "Clash"}), timeout=8) as response:
        header = response.headers.get("subscription-userinfo", "")
    if not header.strip():
        raise ValueError("订阅响应缺少 subscription-userinfo 头")
    parts = dict(part.strip().split("=", 1) for part in header.split(";") if "=" in part)
    try:
        total, upload, download = (int(parts[x]) for x in ("total", "upload", "download"))
    except KeyError as exc:
        raise ValueError(f"订阅响应缺少 {exc.args[0]} 字段") from exc
    except (ValueError, TypeError) as exc:
        raise ValueError("订阅响应中的流量数值无法解析") from exc
    if min(upload, download) < 0 or total < 0:
        raise ValueError("订阅响应中的流量数值为负数")
    try:
        expires_at = iso_timestamp(int(parts.get("expire", "0")))
    except (ValueError, TypeError, OverflowError):
        expires_at = None
    if total == 0:
        # 部分机场用 total=0 表示不限量，此时只能展示已用流量。
        used_gb = (upload + download) / 1024**3
        return {
            **result,
            "value": f"{used_gb:,.2f}",
            "caption": "已用流量 · 不限量",
            "observedAt": iso_timestamp(time.time()),
            "expiresAt": expires_at,
        }
    if upload + download > total:
        raise ValueError("订阅返回的已用流量超过总量")
    remaining_gb = (total - upload - download) / 1024**3
    total_gb = total / 1024**3
    result.update(
        value=f"{remaining_gb:,.2f}",
        remainingAmount=remaining_gb,
        totalAmount=total_gb,
        observedAt=iso_timestamp(time.time()),
        expiresAt=expires_at,
    )
    return result


class BalanceSourceStore:
    """Persist custom API balance, VPN subscription, and local proxy configs safely."""

    def __init__(self, config_dir: Path | None = None) -> None:
        self.config_dir = Path(config_dir or DEFAULT_CONF)
        self.path = self.config_dir / "sources.json"
        self._lock = threading.Lock()

    def _write(self, doc: dict) -> None:
        self.config_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
        raw = json.dumps(doc, ensure_ascii=False, indent=2).encode("utf-8")
        fd, tmp = tempfile.mkstemp(prefix=".sources_", dir=str(self.config_dir))
        try:
            with os.fdopen(fd, "wb") as handle:
                handle.write(raw)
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

    def _load_unlocked(self) -> dict:
        if self.path.is_file():
            try:
                data = json.loads(self.path.read_text(encoding="utf-8"))
                if isinstance(data, dict) and isinstance(data.get("sources"), list):
                    return data
            except (OSError, ValueError):
                pass

        sources = []
        # Lossless automatic migration from legacy personal liangxin.json without deleting it
        legacy_lx = self.config_dir / "liangxin.json"
        if legacy_lx.is_file():
            try:
                lx_url = str(json.loads(legacy_lx.read_text(encoding="utf-8")).get("url") or "").strip()
                if urlsplit(lx_url).scheme == "https":
                    sources.append({
                        "id": "liangxin",
                        "kind": "vpn_subscription",
                        "name": "良心云",
                        "url": lx_url,
                        "enabled": True,
                    })
            except (OSError, ValueError):
                pass
        doc = {"version": 1, "sources": sources}
        if sources:
            try:
                self._write(doc)
            except OSError:
                pass
        return doc

    def load(self) -> dict:
        with self._lock:
            return self._load_unlocked()

    def _public_payload(self, doc: dict, *, workbuddy_status_path: Path | None = None) -> dict:
        items = []
        for s in doc["sources"]:
            if not isinstance(s, dict):
                continue
            kind = str(s.get("kind") or "")
            pub = {
                "id": str(s.get("id") or ""),
                "kind": kind,
                "name": str(s.get("name") or ""),
                "enabled": bool(s.get("enabled", True)),
            }
            if kind == "api_balance":
                pub.update({
                    "baseUrl": normalize_base_url(s.get("baseUrl", "")),
                    "serviceType": s.get("serviceType") or "auto",
                    "balanceUrl": s.get("balanceUrl") or "",
                    "balancePath": s.get("balancePath") or "",
                    "currency": s.get("currency") or "AUTO",
                    "hasSecret": bool(s.get("apiKey")),
                    "maskedSecret": _mask_secret(s.get("apiKey", "")),
                    "matchKey": balance_match_key(s.get("baseUrl", ""), s.get("apiKey", "")),
                })
            elif kind == "vpn_subscription":
                pub.update({
                    "hasSecret": bool(s.get("url")),
                    "maskedSecret": _mask_url(s.get("url", "")),
                })
            elif kind == "local_proxy":
                pub.update({"statusPath": s.get("statusPath") or ""})
            items.append(pub)

        wb_balance, _ = collect_workbuddy_status(status_path=workbuddy_status_path)
        return {
            "sources": items,
            "detectedLocalProxy": wb_balance,
        }

    def list_public(self, *, workbuddy_status_path: Path | None = None) -> dict:
        doc = self.load()
        return self._public_payload(doc, workbuddy_status_path=workbuddy_status_path)

    def upsert(self, payload: dict) -> dict:
        kind = str(payload.get("kind") or "").strip()
        if kind not in ("api_balance", "vpn_subscription", "local_proxy"):
            raise ValueError("来源类型仅支持 api_balance、vpn_subscription 或 local_proxy")
        name = str(payload.get("name") or "").strip()
        if not name or len(name) > 64:
            raise ValueError("请填写 1-64 字的来源名称")

        with self._lock:
            doc = self._load_unlocked()
            sources = list(doc.get("sources") or [])
            src_id = str(payload.get("id") or "").strip()
            existing_idx = next((i for i, item in enumerate(sources) if item.get("id") == src_id), None) if src_id else None
            existing = dict(sources[existing_idx]) if existing_idx is not None else {}

            if not src_id:
                prefix = "vpn" if kind == "vpn_subscription" else "api" if kind == "api_balance" else "proxy"
                src_id = f"{prefix}-{secrets.token_hex(4)}"

            entry: dict = {
                "id": src_id,
                "kind": kind,
                "name": name,
                "enabled": bool(payload.get("enabled", True)),
            }
            if kind == "api_balance":
                base_url = normalize_base_url(payload.get("baseUrl") or existing.get("baseUrl") or "")
                parsed = urlsplit(base_url)
                if parsed.scheme not in ("http", "https") or not parsed.hostname:
                    raise ValueError("请填写有效的 http(s) Base URL")
                api_key = str(payload.get("apiKey") or "").strip() or str(existing.get("apiKey") or "").strip()
                if not api_key:
                    raise ValueError("请填写 API Key / 访问令牌")
                cur = str(payload.get("currency") or existing.get("currency") or "AUTO").upper()
                if cur not in ("AUTO", "USD", "CNY", "EUR", "GBP"):
                    raise ValueError("不支持的币种类型")
                entry.update({
                    "baseUrl": base_url,
                    "apiKey": api_key,
                    "serviceType": str(payload.get("serviceType") or existing.get("serviceType") or "auto"),
                    "balanceUrl": str(payload.get("balanceUrl") or existing.get("balanceUrl") or "").strip().lstrip("/"),
                    "balancePath": str(payload.get("balancePath") or existing.get("balancePath") or "").strip(),
                    "currency": cur,
                })
            elif kind == "vpn_subscription":
                raw_url = str(payload.get("url") or "").strip() or str(existing.get("url") or "").strip()
                clean_url = extract_subscription_url(raw_url)
                parsed = urlsplit(clean_url)
                if parsed.scheme != "https" or not parsed.hostname or parsed.username or parsed.password:
                    raise ValueError("请填写有效的 https:// 订阅链接")
                entry["url"] = clean_url
            elif kind == "local_proxy":
                entry["statusPath"] = str(payload.get("statusPath") or existing.get("statusPath") or "").strip()

            if existing_idx is not None:
                sources[existing_idx] = entry
            else:
                sources.append(entry)
            doc["sources"] = sources
            self._write(doc)
        return self._public_payload(doc)

    def delete(self, source_id: str) -> dict:
        with self._lock:
            doc = self._load_unlocked()
            sources = [item for item in (doc.get("sources") or []) if item.get("id") != source_id]
            doc["sources"] = sources
            self._write(doc)
        return self._public_payload(doc)

    def local_proxy_enabled(self) -> bool:
        doc = self.load()
        for item in doc.get("sources") or []:
            if item.get("kind") == "local_proxy":
                return bool(item.get("enabled", True))
        return True

    def fetchers(self, *, opener=None):
        """一个配置对应一个采集任务，便于分别缓存、超时和重试。"""
        return {
            str(src["id"]): (lambda src=src: self._fetch_one(src, opener=opener))
            for src in self.load().get("sources") or []
            if isinstance(src, dict) and src.get("id") and src.get("enabled", True)
            and src.get("kind") in ("vpn_subscription", "api_balance")
        }

    def fetch_all(self, *, opener=None) -> list[dict]:
        return [fetch() for fetch in self.fetchers(opener=opener).values()]

    @staticmethod
    def _fetch_one(src, *, opener=None):
        kind = src.get("kind")
        if kind == "vpn_subscription":
            try:
                return fetch_vpn_subscription(
                    src.get("url", ""),
                    source_id=str(src.get("id") or "vpn"),
                    name=str(src.get("name") or "订阅流量"),
                    opener=opener,
                )
            except Exception as exc:
                return {
                    "id": str(src.get("id") or "vpn"),
                    "name": str(src.get("name") or "订阅流量"),
                    "symbol": "cloud",
                    "value": "—",
                    "unit": "GB",
                    "caption": f"剩余流量 · {_describe_fetch_error(exc)}",
                    "usedCaption": "已用流量",
                    "remainingAmount": None,
                    "totalAmount": None,
                }
        elif kind == "api_balance":
            balance = fetch_api_balance(src, opener=opener)
            if balance.get("remainingAmount") is not None:
                balance["matchKey"] = balance_match_key(src.get("baseUrl", ""), src.get("apiKey", ""))
            return balance


def probe_source(payload: dict, *, opener=None) -> dict:
    kind = str(payload.get("kind") or "api_balance").strip()
    if kind == "vpn_subscription":
        raw_url = extract_subscription_url(payload.get("url") or "")
        parsed = urlsplit(raw_url)
        if parsed.scheme != "https" or not parsed.hostname or parsed.username or parsed.password:
            return {"ok": False, "kind": kind, "error": "仅支持合法的 https:// 订阅链接"}
        try:
            bal = fetch_vpn_subscription(raw_url, source_id="probe", name=str(payload.get("name") or "订阅流量"), opener=opener)
        except Exception as exc:
            return {"ok": False, "kind": kind, "error": f"订阅请求失败: {_describe_fetch_error(exc)}"}
        if bal.get("remainingAmount") is None:
            if bal.get("value", "—") == "—":
                return {"ok": False, "kind": kind, "error": bal.get("caption") or "未能从响应头 subscription-userinfo 解析剩余流量"}
            used = float(str(bal["value"]).replace(",", ""))
            return {
                "ok": True,
                "kind": kind,
                "resolvedUrl": raw_url,
                "amount": used,
                "formattedValue": bal["value"],
                "unit": bal["unit"],
                "expiresAt": bal.get("expiresAt"),
                "note": f"订阅不限量，已用 {bal['value']} GB",
            }
        return {
            "ok": True,
            "kind": kind,
            "resolvedUrl": raw_url,
            "amount": bal["remainingAmount"],
            "totalAmount": bal.get("totalAmount"),
            "formattedValue": bal["value"],
            "unit": bal["unit"],
            "expiresAt": bal.get("expiresAt"),
            "note": f"剩余 {bal['value']} GB / 共 {bal.get('totalAmount', 0):.2f} GB",
        }

    base_url = str(payload.get("baseUrl") or "").strip()
    api_key = str(payload.get("apiKey") or "").strip()
    explicit_cur = str(payload.get("currency") or "AUTO").upper()
    custom_sub = str(payload.get("balanceUrl") or "").strip().lstrip("/")
    custom_path = str(payload.get("balancePath") or "").strip()
    if custom_sub:
        base = normalize_base_url(base_url)
        try:
            status, body_json, snippet = _request_json(_build_url_candidates(base, custom_sub), api_key, timeout=8.0, opener=opener)
        except Exception as exc:
            return {"ok": False, "kind": "api_balance", "error": f"请求失败: {exc}"}
        if not (200 <= status < 300):
            hint = "（鉴权失败：中转站余额接口可能需要用户访问令牌，而非聊天用的 API Key）" if status in (401, 403) else ""
            return {"ok": False, "kind": "api_balance", "error": f"HTTP {status}{hint}"}
        if body_json is None:
            return {"ok": False, "kind": "api_balance", "balanceUrl": custom_sub, "balancePath": custom_path,
                    "error": f"/{custom_sub} 返回 {status} 但不是 JSON（请确认接口路径）"}
        amt, cur = _evaluate_json_amount(body_json, service_type="custom", balance_path=custom_path, base_url=base, explicit_currency=explicit_cur)
        if amt is None:
            return {"ok": False, "kind": "api_balance", "balanceUrl": custom_sub, "balancePath": custom_path, "currency": cur,
                    "error": f"未能在 /{custom_sub} 解析出数字余额（请检查 JSON 字段路径）。"}
        return {
            "ok": True,
            "kind": "api_balance",
            "serviceType": "custom",
            "balanceUrl": custom_sub,
            "balancePath": custom_path,
            "currency": cur,
            "currencySymbol": currency_symbol_for(cur),
            "amount": amt,
            "formattedValue": f"{amt:,.2f}",
            "note": f"自定义路径 /{custom_sub} 探测成功",
        }
    res = detect_api_balance_spec(base_url, api_key, opener=opener)
    res["kind"] = "api_balance"
    return res
