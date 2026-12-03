#!/usr/bin/env python3
"""Secure MartLLM API fetcher and key store helper for the Omarchy plugin.

Security invariants:
- Only communicates over HTTPS with https://api.martllm.com.
- Refuses cross-host or scheme-downgrade redirects.
- Enforces strict request timeouts and response size caps.
- Never accepts API keys as command-line arguments (reads stdin for save-key).
- Never echoes or logs the API key in stdout, stderr, or error messages.
"""

import argparse
import concurrent.futures
import json
import os
import re
import ssl
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

API_HOST = "api.martllm.com"
API_BASE = f"https://{API_HOST}"
REQUEST_TIMEOUT_SEC = 10
MAX_RESPONSE_BYTES = 512 * 1024
MAX_KEY_FILE_BYTES = 4096
ALLOWED_SPLITS = {"model", "key", "kind", "tag"}
TZ_RE = re.compile(r"^[A-Za-z0-9_+-]+(?:/[A-Za-z0-9_+-]+){0,3}$")


class SafeHttpsRedirectHandler(urllib.request.HTTPRedirectHandler):
    """Allow redirects only to HTTPS URLs on the fixed MartLLM API host."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        parsed = urllib.parse.urlparse(newurl)
        if parsed.scheme != "https" or parsed.hostname != API_HOST:
            raise urllib.error.URLError("Refused redirect outside api.martllm.com")
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def state_key_path() -> Path:
    xdg_state = os.environ.get("XDG_STATE_HOME", "").strip()
    base = Path(xdg_state) if xdg_state else Path.home() / ".local" / "state"
    return base / "omarchy" / "settings" / "martllm-key"


def cli_key_path() -> Path:
    return Path.home() / ".uberllm" / "key"


def read_key_from_file(path: Path) -> str:
    try:
        if not path.is_file():
            return ""
        raw = path.read_bytes()[:MAX_KEY_FILE_BYTES]
        text = raw.decode("utf-8", errors="ignore").strip()
        # Handle files that contain KEY=... or multiple lines by taking first non-comment token
        for line in text.splitlines():
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            if "=" in line and line.split("=", 1)[0].strip() in {
                "MARTLLM_API_KEY",
                "UBERLLM_API_KEY",
                "API_KEY",
            }:
                line = line.split("=", 1)[1].strip().strip('"').strip("'")
            if is_valid_key_format(line):
                return line
        return ""
    except OSError:
        return ""


def is_valid_key_format(value: str) -> bool:
    if not isinstance(value, str):
        return False
    if len(value) < 8 or len(value) > 512:
        return False
    if any(ch.isspace() or ord(ch) < 32 or ord(ch) == 127 for ch in value):
        return False
    return True


def resolve_api_key(custom_key_file: str = ""):
    """Return (api_key, source_name, has_saved_key)."""
    saved_path = state_key_path()
    saved_key = read_key_from_file(saved_path)
    has_saved = bool(saved_key)

    if custom_key_file:
        expanded = Path(os.path.expanduser(custom_key_file.strip()))
        key = read_key_from_file(expanded)
        if key:
            return key, "file", has_saved

    if saved_key:
        return saved_key, "plugin", True

    for env_name in ("MARTLLM_API_KEY", "UBERLLM_API_KEY"):
        env_val = os.environ.get(env_name, "").strip()
        if is_valid_key_format(env_val):
            return env_val, "env", has_saved

    cli_key = read_key_from_file(cli_key_path())
    if cli_key:
        return cli_key, "cli", has_saved

    return "", "", has_saved


def detect_timezone(override: str = "") -> str:
    candidate = (override or "").strip()
    if candidate and TZ_RE.match(candidate):
        return candidate

    env_tz = os.environ.get("TZ", "").strip().lstrip(":")
    if env_tz and TZ_RE.match(env_tz):
        return env_tz

    try:
        etc_tz = Path("/etc/timezone")
        if etc_tz.is_file():
            val = etc_tz.read_text(encoding="utf-8", errors="ignore").strip()
            if val and TZ_RE.match(val):
                return val
    except OSError:
        pass

    try:
        localtime = Path("/etc/localtime")
        if localtime.is_symlink():
            target = str(localtime.resolve())
            marker = "/zoneinfo/"
            idx = target.find(marker)
            if idx != -1:
                val = target[idx + len(marker) :]
                if val and TZ_RE.match(val):
                    return val
    except OSError:
        pass

    return "UTC"


def redact_secret(text: str, secret: str) -> str:
    if not text:
        return ""
    cleaned = str(text)
    if secret:
        cleaned = cleaned.replace(secret, "[redacted]")
    return cleaned[:240]


def fetch_json_endpoint(path_and_query: str, api_key: str, timeout: int = REQUEST_TIMEOUT_SEC):
    if not path_and_query.startswith("/v1/"):
        return None, 0, "invalid_endpoint", "Endpoint outside /v1/"

    url = API_BASE + path_and_query
    req = urllib.request.Request(
        url,
        method="GET",
        headers={
            "Authorization": f"Bearer {api_key}",
            "Accept": "application/json",
            "User-Agent": "omarchy-martllm/1.0",
        },
    )

    ssl_ctx = ssl.create_default_context()
    opener = urllib.request.build_opener(
        SafeHttpsRedirectHandler(),
        urllib.request.HTTPSHandler(context=ssl_ctx),
    )

    try:
        with opener.open(req, timeout=timeout) as resp:
            status = getattr(resp, "status", 200)
            raw = resp.read(MAX_RESPONSE_BYTES + 1)
            if len(raw) > MAX_RESPONSE_BYTES:
                return None, status, "response_too_large", "API response exceeded size limit"
            try:
                data = json.loads(raw.decode("utf-8"))
            except (UnicodeDecodeError, json.JSONDecodeError):
                return None, status, "invalid_json", "API returned malformed JSON"
            if not isinstance(data, dict):
                return None, status, "invalid_payload", "Unexpected API response shape"
            return data, status, "", ""
    except urllib.error.HTTPError as err:
        status = getattr(err, "code", 0)
        err_code = f"http_{status}" if status else "http_error"
        err_msg = f"HTTP {status}" if status else "HTTP error"
        try:
            body = err.read(8192).decode("utf-8", errors="ignore")
            parsed = json.loads(body)
            if isinstance(parsed, dict) and isinstance(parsed.get("error"), dict):
                api_err = parsed["error"]
                if api_err.get("code"):
                    err_code = str(api_err["code"])[:64]
                if api_err.get("message"):
                    err_msg = str(api_err["message"])
        except Exception:
            pass
        return None, status, err_code, redact_secret(err_msg, api_key)
    except urllib.error.URLError as err:
        reason = getattr(err, "reason", err)
        return None, 0, "network_error", redact_secret(str(reason), api_key)
    except TimeoutError:
        return None, 0, "timeout", "Request timed out"
    except Exception as err:
        return None, 0, "fetch_error", redact_secret(str(err), api_key)


def cmd_fetch(args) -> dict:
    api_key, key_source, has_saved = resolve_api_key(args.key_file or "")
    now_sec = int(time.time())
    days = max(1, min(365, int(args.days)))
    split = args.split if args.split in ALLOWED_SPLITS else "model"
    tz = detect_timezone(args.tz or "")

    if not api_key:
        return {
            "ok": False,
            "errorCode": "missing_key",
            "error": "No MartLLM API key configured",
            "keySource": "",
            "hasSavedKey": has_saved,
            "days": days,
            "tz": tz,
            "fetchedAt": now_sec,
            "balance": None,
            "analytics": None,
        }

    query = urllib.parse.urlencode({"days": str(days), "tz": tz, "split": split})
    analytics_path = f"/v1/analytics?{query}"

    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
        bal_future = pool.submit(fetch_json_endpoint, "/v1/balance", api_key)
        ana_future = pool.submit(fetch_json_endpoint, analytics_path, api_key)
        bal_data, bal_status, bal_err_code, bal_err = bal_future.result()
        ana_data, ana_status, ana_err_code, ana_err = ana_future.result()

    ok = (bal_data is not None) or (ana_data is not None)
    error_code = ""
    error_msg = ""
    if not ok:
        error_code = bal_err_code or ana_err_code or "fetch_error"
        error_msg = bal_err or ana_err or "Failed to reach MartLLM API"
    elif bal_err_code or ana_err_code:
        # Partial success: report warning code while returning available data
        error_code = bal_err_code or ana_err_code
        error_msg = bal_err or ana_err

    return {
        "ok": ok,
        "status": bal_status or ana_status,
        "errorCode": error_code,
        "error": error_msg,
        "keySource": key_source,
        "hasSavedKey": has_saved,
        "days": days,
        "tz": tz,
        "fetchedAt": now_sec,
        "balance": bal_data,
        "analytics": ana_data,
    }


def cmd_save_key() -> dict:
    raw = sys.stdin.readline(MAX_KEY_FILE_BYTES + 1)
    key = raw.strip()
    if not is_valid_key_format(key):
        return {
            "ok": False,
            "errorCode": "invalid_key_format",
            "error": "API key must be 8-512 printable non-whitespace characters",
            "hasSavedKey": bool(read_key_from_file(state_key_path())),
        }

    target = state_key_path()
    try:
        target.parent.mkdir(parents=True, exist_ok=True)
        try:
            os.chmod(target.parent, 0o700)
        except OSError:
            pass

        fd, tmp_name = tempfile.mkstemp(prefix=".martllm-key-", dir=str(target.parent))
        try:
            os.chmod(tmp_name, 0o600)
            with os.fdopen(fd, "w", encoding="utf-8") as handle:
                handle.write(key + "\n")
                handle.flush()
                os.fsync(handle.fileno())
            os.replace(tmp_name, target)
            os.chmod(target, 0o600)
        except Exception:
            try:
                os.unlink(tmp_name)
            except OSError:
                pass
            raise
    except OSError as err:
        return {
            "ok": False,
            "errorCode": "save_failed",
            "error": redact_secret(str(err), key),
            "hasSavedKey": False,
        }

    return {
        "ok": True,
        "hasSavedKey": True,
        "keySource": "plugin",
    }


def cmd_clear_key() -> dict:
    target = state_key_path()
    try:
        if target.exists() or target.is_symlink():
            target.unlink()
    except OSError as err:
        return {
            "ok": False,
            "errorCode": "clear_failed",
            "error": str(err)[:240],
            "hasSavedKey": target.exists(),
        }
    return {
        "ok": True,
        "hasSavedKey": False,
    }


def cmd_key_status(args) -> dict:
    api_key, key_source, has_saved = resolve_api_key(args.key_file or "")
    return {
        "ok": True,
        "hasKey": bool(api_key),
        "hasSavedKey": has_saved,
        "keySource": key_source,
    }


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description="MartLLM API helper for Omarchy")
    sub = parser.add_subparsers(dest="command", required=True)

    p_fetch = sub.add_parser("fetch", help="Fetch balance and analytics JSON")
    p_fetch.add_argument("--days", type=int, default=30)
    p_fetch.add_argument("--tz", type=str, default="")
    p_fetch.add_argument("--split", type=str, default="model")
    p_fetch.add_argument("--key-file", type=str, default="")

    sub.add_parser("save-key", help="Save API key from stdin with 0600 permissions")
    sub.add_parser("clear-key", help="Remove saved plugin API key")

    p_status = sub.add_parser("key-status", help="Inspect whether an API key is available")
    p_status.add_argument("--key-file", type=str, default="")

    args = parser.parse_args(argv)
    if args.command == "fetch":
        result = cmd_fetch(args)
    elif args.command == "save-key":
        result = cmd_save_key()
    elif args.command == "clear-key":
        result = cmd_clear_key()
    else:
        result = cmd_key_status(args)

    sys.stdout.write(json.dumps(result, ensure_ascii=False))
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
