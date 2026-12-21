"""Session authentication for the control app.

A device links once with the pairing token and then holds a signed cookie. The
token and the HMAC key live in SSM SecureStrings; nothing here logs them.
"""

import base64
import hashlib
import hmac
import re
import time

COOKIE_NAME = "__Host-ahs"
PLACEHOLDER = "REPLACE_ME"
MIN_SECRET_LENGTH = 32
SECRET_TTL_SECONDS = 300
FAILED_LOGIN_DELAY_SECONDS = 0.3
CLOCK_SKEW_SECONDS = 300

# Replaceable in tests.
monotonic = time.monotonic
_sleep = time.sleep

_secret_cache = {}


def clear_cache():
    _secret_cache.clear()


def secret_usable(value):
    if not isinstance(value, str):
        return False
    stripped = value.strip()
    return bool(stripped) and stripped != PLACEHOLDER and len(stripped) >= MIN_SECRET_LENGTH


def get_secret(name, fetch):
    """Return the secret value, cached for SECRET_TTL_SECONDS.

    `fetch(name)` raises on SSM errors; errors are never cached.
    """
    now = monotonic()
    cached = _secret_cache.get(name)
    if cached is not None and now - cached[1] < SECRET_TTL_SECONDS:
        return cached[0]
    value = fetch(name)
    _secret_cache[name] = (value, now)
    return value


def _b64(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")


def _sign(key, exp):
    message = ("v1." + str(exp)).encode("ascii")
    return _b64(hmac.new(key.encode("utf-8"), message, hashlib.sha256).digest())


def _cookie(value, max_age):
    return (
        f"{COOKIE_NAME}={value}; Path=/; Secure; HttpOnly; "
        f"SameSite=Strict; Max-Age={max_age}"
    )


def issue_cookie(key, now, session_days):
    lifetime = session_days * 86400
    exp = int(now) + lifetime
    return _cookie(f"v1.{exp}.{_sign(key, exp)}", lifetime)


def expired_cookie():
    return _cookie("", 0)


def verify_cookie(value, key, now, session_days):
    try:
        parts = value.split(".")
        if len(parts) != 3 or parts[0] != "v1":
            return False
        if not re.fullmatch(r"[0-9]{1,12}", parts[1]):
            return False
        exp = int(parts[1])
        if not (now < exp <= now + session_days * 86400 + CLOCK_SKEW_SECONDS):
            return False
        return hmac.compare_digest(parts[2].encode("ascii"), _sign(key, exp).encode("ascii"))
    except Exception:  # noqa: BLE001 - any malformed input is simply invalid
        return False


def check_token(presented, expected):
    if not isinstance(presented, str) or not 1 <= len(presented) <= 256:
        return False
    if not isinstance(expected, str):
        return False
    return hmac.compare_digest(
        hashlib.sha256(presented.encode("utf-8")).digest(),
        hashlib.sha256(expected.encode("utf-8")).digest(),
    )


def failed_login_delay():
    _sleep(FAILED_LOGIN_DELAY_SECONDS)


def lower_headers(event):
    return {str(k).lower(): v for k, v in (event.get("headers") or {}).items()}


def parse_cookies(event):
    """Cookie values by name, from the payload 2.0 list or the header."""
    raw = list(event.get("cookies") or [])
    header = lower_headers(event).get("cookie")
    if header:
        raw.extend(str(header).split(";"))
    found = {}
    for item in raw:
        name, sep, value = str(item).strip().partition("=")
        if sep and name and name not in found:
            found[name] = value
    return found


def csrf_ok(event):
    headers = lower_headers(event)
    domain = (event.get("requestContext") or {}).get("domainName")
    if not domain or headers.get("origin") != "https://" + domain:
        return False
    content_type = str(headers.get("content-type", "")).split(";")[0].strip().lower()
    if content_type != "application/json":
        return False
    return headers.get("x-agent-host") == "1"
