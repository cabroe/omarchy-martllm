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
MAX_LIVE_KEYS = 6
MAX_KEY_LABELS = 64
ALLOWED_SPLITS = {"model", "key", "kind", "tag"}
TZ_RE = re.compile(r"^[A-Za-z0-9_+-]+(?:/[A-Za-z0-9_+-]+){0,3}$")
KEY_ID_RE = re.compile(r"^[A-Za-z0-9._-]{4,80}$")


class SafeHttpsRedirectHandler(urllib.request.HTTPRedirectHandler):
    """Allow redirects only to HTTPS URLs on the fixed MartLLM API host."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        parsed = urllib.parse.urlparse(newurl)
        if parsed.scheme != "https" or parsed.hostname != API_HOST:
            raise urllib.error.URLError("Refused redirect outside api.martllm.com")
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def state_dir() -> Path:
    xdg_state = os.environ.get("XDG_STATE_HOME", "").strip()
    base = Path(xdg_state) if xdg_state else Path.home() / ".local" / "state"
    return base / "omarchy" / "settings"


def state_key_path() -> Path:
    return state_dir() / "martllm-key"


def state_labels_path() -> Path:
    return state_dir() / "martllm-key-labels.json"


def cli_key_path() -> Path:
    return Path.home() / ".uberllm" / "key"


def read_key_from_file(path: Path) -> str:
    try:
        if not path.is_file():
            return ""
        raw = path.read_bytes()[:MAX_KEY_FILE_BYTES]
        text = raw.decode("utf-8", errors="ignore").strip()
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


def load_key_labels() -> dict:
    path = state_labels_path()
    try:
        if not path.is_file():
            return {}
        raw = path.read_bytes()[:16384].decode("utf-8", errors="ignore")
        data = json.loads(raw)
        if not isinstance(data, dict):
            return {}
        out = {}
        for k, v in data.items():
            if len(out) >= MAX_KEY_LABELS:
                break
            ks = str(k).strip()
            vs = str(v).strip()[:48]
            if KEY_ID_RE.match(ks) and vs:
                out[ks] = vs
        return out
    except Exception:
        return {}


def write_private_file(target: Path, content: str) -> None:
    target.parent.mkdir(parents=True, exist_ok=True)
    try:
        os.chmod(target.parent, 0o700)
    except OSError:
        pass

    fd, tmp_name = tempfile.mkstemp(prefix=f".{target.name}-", dir=str(target.parent))
    try:
        os.chmod(tmp_name, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(content)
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
            "User-Agent": "omarchy-martllm/1.1",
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


def extract_split_recency(split_obj: dict):
    """Return (latest_bucket_t, {name: {last_t, latest_cost, recent_2h_cost}})."""
    if not isinstance(split_obj, dict):
        return 0, {}
    names = split_obj.get("names")
    points = split_obj.get("points")
    if not isinstance(names, list) or not isinstance(points, list) or not points:
        return 0, {}

    sorted_pts = sorted(
        (p for p in points if isinstance(p, dict) and isinstance(p.get("t"), (int, float))),
        key=lambda p: p["t"],
    )
    if not sorted_pts:
        return 0, {}

    latest_t = int(sorted_pts[-1]["t"])
    recent_cutoff = latest_t - 3600  # current hour + previous hour
    info = {}
    for idx, raw_name in enumerate(names):
        name = str(raw_name or "").strip()
        if not name:
            continue
        last_t = 0
        latest_cost = 0.0
        recent_cost = 0.0
        for pt in sorted_pts:
            vals = pt.get("values")
            if not isinstance(vals, list) or idx >= len(vals):
                continue
            try:
                val = float(vals[idx] or 0)
            except (TypeError, ValueError):
                val = 0.0
            if val > 0:
                t_val = int(pt["t"])
                if t_val >= last_t:
                    last_t = t_val
                if t_val == latest_t:
                    latest_cost = val
                if t_val >= recent_cutoff:
                    recent_cost += val
        info[name] = {
            "last_t": last_t,
            "latest_cost": latest_cost,
            "recent_cost": recent_cost,
        }
    return latest_t, info


def build_live_activity(day_model_ana: dict, day_key_ana: dict, key_details: dict, key_labels: dict) -> dict:
    """Assemble live key->model usage and active model activity from 24h analytics."""
    latest_model_t, model_recency = extract_split_recency((day_model_ana or {}).get("split"))
    latest_key_t, key_recency = extract_split_recency((day_key_ana or {}).get("split"))
    latest_bucket_t = max(latest_model_t, latest_key_t)
    recent_cutoff = max(0, latest_bucket_t - 3600)

    # Track exact-second latest timestamp per model from `slowest` as an extra freshness signal
    slowest_ts_by_model = {}
    recent_calls = []
    for item in (day_model_ana or {}).get("slowest") or []:
        if not isinstance(item, dict):
            continue
        m_name = str(item.get("model") or "").strip()
        t_val = int(item.get("t") or 0)
        if m_name and t_val > slowest_ts_by_model.get(m_name, 0):
            slowest_ts_by_model[m_name] = t_val
        if m_name and t_val > 0:
            recent_calls.append(
                {
                    "t": t_val,
                    "model": m_name,
                    "latency_ms": float(item.get("latency_ms") or 0),
                    "ttft_ms": float(item.get("ttft_ms") or 0),
                    "in_tokens": int(item.get("in") or 0),
                    "out_tokens": int(item.get("out") or 0),
                }
            )
    recent_calls.sort(key=lambda c: c["t"], reverse=True)

    # Build per-key active model assignments
    model_to_keys = {}
    key_rows = []
    for krow in (day_key_ana or {}).get("by_key") or []:
        if not isinstance(krow, dict):
            continue
        kid = str(krow.get("name") or krow.get("id") or "").strip()
        if not kid:
            continue
        krec = key_recency.get(kid, {})
        k_last_t = int(krec.get("last_t") or 0)
        k_detail = key_details.get(kid) or {}
        _, km_recency = extract_split_recency(k_detail.get("split"))

        # Exact-second timestamp per model for this key from its own slowest list
        km_exact_ts = {}
        for s_item in k_detail.get("slowest") or []:
            if not isinstance(s_item, dict):
                continue
            sm = str(s_item.get("model") or "").strip()
            st = int(s_item.get("t") or 0)
            if sm and st > km_exact_ts.get(sm, 0):
                km_exact_ts[sm] = st
            if st > k_last_t:
                k_last_t = st

        models_for_key = []
        for mrow in k_detail.get("by_model") or []:
            if not isinstance(mrow, dict):
                continue
            m_name = str(mrow.get("name") or mrow.get("model") or "").strip()
            if not m_name:
                continue
            mrec = km_recency.get(m_name, {})
            m_last_t = max(int(mrec.get("last_t") or 0), km_exact_ts.get(m_name, 0))
            m_recent_cost = float(mrec.get("recent_cost") or 0.0)
            m_active_now = (
                (latest_bucket_t > 0 and m_last_t >= latest_bucket_t)
                or float(mrec.get("latest_cost") or 0.0) > 0
            )
            models_for_key.append(
                {
                    "model": m_name,
                    "requests": int(mrow.get("requests") or 0),
                    "cost_usd": float(mrow.get("cost_usd") or 0.0),
                    "recent_cost_usd": m_recent_cost,
                    "last_t": m_last_t,
                    "active_now": m_active_now,
                }
            )
            model_to_keys.setdefault(m_name, []).append(
                {
                    "key_id": kid,
                    "label": key_labels.get(kid, ""),
                    "active_now": m_active_now,
                    "last_t": m_last_t,
                    "requests": int(mrow.get("requests") or 0),
                }
            )

        models_for_key.sort(
            key=lambda m: (1 if m["active_now"] else 0, m["last_t"], m["recent_cost_usd"], m["requests"]),
            reverse=True,
        )

        k_active_now = (
            (latest_bucket_t > 0 and k_last_t >= latest_bucket_t)
            or float(krec.get("latest_cost") or 0.0) > 0
            or any(m["active_now"] for m in models_for_key)
        )
        k_recent = k_active_now or (recent_cutoff > 0 and k_last_t >= recent_cutoff)

        key_rows.append(
            {
                "key_id": kid,
                "label": key_labels.get(kid, ""),
                "requests": int(krow.get("requests") or 0),
                "cost_usd": float(krow.get("cost_usd") or 0.0),
                "recent_cost_usd": float(krec.get("recent_cost") or 0.0),
                "last_t": k_last_t,
                "active_now": k_active_now,
                "recent": k_recent,
                "primary_model": models_for_key[0]["model"] if models_for_key else "",
                "models": models_for_key[:6],
            }
        )

    key_rows.sort(
        key=lambda r: (1 if r["active_now"] else 0, 1 if r["recent"] else 0, r["last_t"], r["requests"]),
        reverse=True,
    )

    # Build active models list (24h) enriched with recency and which keys use each model
    model_rows = []
    for mrow in (day_model_ana or {}).get("by_model") or []:
        if not isinstance(mrow, dict):
            continue
        m_name = str(mrow.get("name") or mrow.get("model") or "").strip()
        if not m_name:
            continue
        mrec = model_recency.get(m_name, {})
        m_last_t = max(int(mrec.get("last_t") or 0), slowest_ts_by_model.get(m_name, 0))
        keys_using = model_to_keys.get(m_name, [])
        keys_using.sort(key=lambda x: (1 if x["active_now"] else 0, x["last_t"], x["requests"]), reverse=True)
        m_active_now = (
            (latest_bucket_t > 0 and m_last_t >= latest_bucket_t)
            or float(mrec.get("latest_cost") or 0.0) > 0
            or any(k["active_now"] for k in keys_using)
        )
        m_recent = m_active_now or (recent_cutoff > 0 and m_last_t >= recent_cutoff)

        model_rows.append(
            {
                "model": m_name,
                "requests": int(mrow.get("requests") or 0),
                "cost_usd": float(mrow.get("cost_usd") or 0.0),
                "recent_cost_usd": float(mrec.get("recent_cost") or 0.0),
                "prompt_tokens": int(mrow.get("prompt_tokens") or 0),
                "completion_tokens": int(mrow.get("completion_tokens") or 0),
                "tps_p50": float(mrow.get("tps_p50") or 0.0),
                "last_t": m_last_t,
                "active_now": m_active_now,
                "recent": m_recent,
                "keys": keys_using[:6],
            }
        )

    model_rows.sort(
        key=lambda r: (1 if r["active_now"] else 0, 1 if r["recent"] else 0, r["last_t"], r["requests"]),
        reverse=True,
    )

    return {
        "latest_bucket_t": latest_bucket_t,
        "keys": key_rows[:12],
        "models": model_rows[:12],
        "recent_calls": recent_calls[:10],
    }


def cmd_fetch(args) -> dict:
    api_key, key_source, has_saved = resolve_api_key(args.key_file or "")
    now_sec = int(time.time())
    days = max(1, min(365, int(args.days)))
    split = args.split if args.split in ALLOWED_SPLITS else "model"
    tz = detect_timezone(args.tz or "")
    include_live = bool(getattr(args, "live", False))
    key_labels = load_key_labels()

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
            "live": None,
            "keyLabels": key_labels,
        }

    query = urllib.parse.urlencode({"days": str(days), "tz": tz, "split": split})
    analytics_path = f"/v1/analytics?{query}"

    day_model_path = "/v1/analytics?" + urllib.parse.urlencode({"days": "1", "tz": tz, "split": "model"})
    day_key_path = "/v1/analytics?" + urllib.parse.urlencode({"days": "1", "tz": tz, "split": "key"})

    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
        bal_future = pool.submit(fetch_json_endpoint, "/v1/balance", api_key)
        ana_future = pool.submit(fetch_json_endpoint, analytics_path, api_key)
        day_model_future = (
            pool.submit(fetch_json_endpoint, day_model_path, api_key)
            if (include_live and not (days == 1 and split == "model"))
            else None
        )
        day_key_future = (
            pool.submit(fetch_json_endpoint, day_key_path, api_key)
            if include_live
            else None
        )

        bal_data, bal_status, bal_err_code, bal_err = bal_future.result()
        ana_data, ana_status, ana_err_code, ana_err = ana_future.result()
        day_model_data = (
            ana_data
            if (include_live and days == 1 and split == "model")
            else (day_model_future.result()[0] if day_model_future else None)
        )
        day_key_data = day_key_future.result()[0] if day_key_future else None

    live_data = None
    if include_live and (day_model_data is not None or day_key_data is not None):
        key_ids = []
        for row in (day_key_data or {}).get("by_key") or []:
            if not isinstance(row, dict):
                continue
            kid = str(row.get("name") or row.get("id") or "").strip()
            if kid and KEY_ID_RE.match(kid) and kid not in key_ids:
                key_ids.append(kid)
            if len(key_ids) >= MAX_LIVE_KEYS:
                break

        key_details = {}
        if key_ids:
            with concurrent.futures.ThreadPoolExecutor(max_workers=min(6, len(key_ids))) as kpool:
                futures = {}
                for kid in key_ids:
                    k_path = "/v1/analytics?" + urllib.parse.urlencode(
                        {"days": "1", "tz": tz, "split": "model", "key": kid}
                    )
                    futures[kid] = kpool.submit(fetch_json_endpoint, k_path, api_key)
                for kid, fut in futures.items():
                    kd, _, _, _ = fut.result()
                    if isinstance(kd, dict):
                        key_details[kid] = kd

        live_data = build_live_activity(day_model_data, day_key_data, key_details, key_labels)

    ok = (bal_data is not None) or (ana_data is not None)
    error_code = ""
    error_msg = ""
    if not ok:
        error_code = bal_err_code or ana_err_code or "fetch_error"
        error_msg = bal_err or ana_err or "Failed to reach MartLLM API"
    elif bal_err_code or ana_err_code:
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
        "live": live_data,
        "keyLabels": key_labels,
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

    try:
        write_private_file(state_key_path(), key + "\n")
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


def cmd_set_key_label(args) -> dict:
    kid = (args.key_id or "").strip()
    if not KEY_ID_RE.match(kid):
        return {"ok": False, "errorCode": "invalid_key_id", "error": "Invalid key id"}

    raw_label = args.label if args.label is not None else sys.stdin.readline(256)
    label = re.sub(r"[\x00-\x1f\x7f<>]+", " ", str(raw_label or "")).strip()[:48]
    labels = load_key_labels()
    if label:
        labels[kid] = label
    else:
        labels.pop(kid, None)

    try:
        write_private_file(state_labels_path(), json.dumps(labels, ensure_ascii=False, indent=2) + "\n")
    except OSError as err:
        return {"ok": False, "errorCode": "save_failed", "error": str(err)[:240]}

    return {"ok": True, "keyId": kid, "label": label, "keyLabels": labels}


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
    p_fetch.add_argument("--live", action="store_true", help="Include 24h live key->model activity")

    sub.add_parser("save-key", help="Save API key from stdin with 0600 permissions")
    sub.add_parser("clear-key", help="Remove saved plugin API key")

    p_label = sub.add_parser("set-key-label", help="Assign or remove a friendly label for a key UUID")
    p_label.add_argument("--key-id", type=str, required=True)
    p_label.add_argument("--label", type=str, default=None)

    p_status = sub.add_parser("key-status", help="Inspect whether an API key is available")
    p_status.add_argument("--key-file", type=str, default="")

    args = parser.parse_args(argv)
    if args.command == "fetch":
        result = cmd_fetch(args)
    elif args.command == "save-key":
        result = cmd_save_key()
    elif args.command == "clear-key":
        result = cmd_clear_key()
    elif args.command == "set-key-label":
        result = cmd_set_key_label(args)
    else:
        result = cmd_key_status(args)

    sys.stdout.write(json.dumps(result, ensure_ascii=False))
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
