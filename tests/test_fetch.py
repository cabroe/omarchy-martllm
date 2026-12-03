import io
import json
import os
import stat
import sys
import tempfile
import unittest
import urllib.error
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "scripts"))
import martllm_fetch as fetcher


class FakeResponse:
    def __init__(self, body: bytes, status: int = 200):
        self._body = body
        self.status = status

    def read(self, n: int = -1) -> bytes:
        if n < 0:
            return self._body
        return self._body[:n]

    def __enter__(self):
        return self

    def __exit__(self, exc_type, exc, tb):
        return False


class TestMartllmFetch(unittest.TestCase):
    def setUp(self):
        self.tmpdir = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmpdir.cleanup)
        self.orig_env = os.environ.copy()
        os.environ["XDG_STATE_HOME"] = str(Path(self.tmpdir.name) / "state")
        os.environ["HOME"] = str(Path(self.tmpdir.name) / "home")
        os.environ.pop("MARTLLM_API_KEY", None)
        os.environ.pop("UBERLLM_API_KEY", None)
        Path(os.environ["HOME"]).mkdir(parents=True, exist_ok=True)

    def tearDown(self):
        os.environ.clear()
        os.environ.update(self.orig_env)

    def test_save_and_clear_key_uses_0600_and_never_echoes_secret(self):
        secret = "ull_super_secret_test_key_1234567890"
        with mock.patch.object(sys, "stdin", io.StringIO(secret + "\n")):
            res = fetcher.cmd_save_key()
        self.assertTrue(res["ok"])
        self.assertTrue(res["hasSavedKey"])
        self.assertNotIn(secret, json.dumps(res))

        key_path = fetcher.state_key_path()
        self.assertTrue(key_path.is_file())
        mode = stat.S_IMODE(key_path.stat().st_mode)
        self.assertEqual(mode, 0o600)

        resolved, source, has_saved = fetcher.resolve_api_key()
        self.assertEqual(resolved, secret)
        self.assertEqual(source, "plugin")
        self.assertTrue(has_saved)

        cleared = fetcher.cmd_clear_key()
        self.assertTrue(cleared["ok"])
        self.assertFalse(key_path.exists())

    def test_key_resolution_priority(self):
        # 1. CLI fallback ~/.uberllm/key
        cli_path = Path(os.environ["HOME"]) / ".uberllm" / "key"
        cli_path.parent.mkdir(parents=True, exist_ok=True)
        cli_path.write_text("ull_cli_key_12345678\n", encoding="utf-8")
        key, src, _ = fetcher.resolve_api_key()
        self.assertEqual((key, src), ("ull_cli_key_12345678", "cli"))

        # 2. Environment variable beats CLI file
        os.environ["MARTLLM_API_KEY"] = "ull_env_key_12345678"
        key, src, _ = fetcher.resolve_api_key()
        self.assertEqual((key, src), ("ull_env_key_12345678", "env"))

        # 3. Saved plugin key beats environment
        with mock.patch.object(sys, "stdin", io.StringIO("ull_plugin_key_12345\n")):
            fetcher.cmd_save_key()
        key, src, _ = fetcher.resolve_api_key()
        self.assertEqual((key, src), ("ull_plugin_key_12345", "plugin"))

        # 4. Explicit custom file beats plugin key
        custom = Path(self.tmpdir.name) / "custom.key"
        custom.write_text("MARTLLM_API_KEY=ull_custom_file_key9\n", encoding="utf-8")
        key, src, _ = fetcher.resolve_api_key(str(custom))
        self.assertEqual((key, src), ("ull_custom_file_key9", "file"))

    def test_redirect_handler_refuses_foreign_host_and_http(self):
        handler = fetcher.SafeHttpsRedirectHandler()
        req = mock.MagicMock()
        with self.assertRaises(urllib.error.URLError):
            handler.redirect_request(req, None, 302, "Found", {}, "https://evil.example/v1/balance")
        with self.assertRaises(urllib.error.URLError):
            handler.redirect_request(req, None, 302, "Found", {}, "http://api.martllm.com/v1/balance")

    def test_response_size_cap_enforced(self):
        oversized = b"x" * (fetcher.MAX_RESPONSE_BYTES + 10)
        fake_opener = mock.MagicMock()
        fake_opener.open.return_value = FakeResponse(oversized, 200)
        with mock.patch("urllib.request.build_opener", return_value=fake_opener):
            data, status, code, msg = fetcher.fetch_json_endpoint("/v1/balance", "ull_test_key_123456")
        self.assertIsNone(data)
        self.assertEqual(code, "response_too_large")

    def test_error_redacts_api_key(self):
        secret = "ull_never_leak_this_key_9876"
        fake_opener = mock.MagicMock()
        fake_opener.open.side_effect = urllib.error.URLError(f"boom with {secret}")
        with mock.patch("urllib.request.build_opener", return_value=fake_opener):
            data, status, code, msg = fetcher.fetch_json_endpoint("/v1/balance", secret)
        self.assertIsNone(data)
        self.assertEqual(code, "network_error")
        self.assertNotIn(secret, msg)
        self.assertIn("[redacted]", msg)

    def test_fetch_combines_balance_and_analytics(self):
        os.environ["MARTLLM_API_KEY"] = "ull_valid_key_123456"

        def fake_fetch(path_and_query, api_key, timeout=10):
            if path_and_query == "/v1/balance":
                return {"balance_usd": 12.4, "held_usd": 0.35, "available_usd": 12.05}, 200, "", ""
            return {"totals": {"cost_usd": 3.5, "requests": 42}}, 200, "", ""

        args = mock.MagicMock(days=7, tz="Europe/Berlin", split="model", key_file="", live=False)
        with mock.patch.object(fetcher, "fetch_json_endpoint", side_effect=fake_fetch):
            res = fetcher.cmd_fetch(args)
        self.assertTrue(res["ok"])
        self.assertEqual(res["balance"]["available_usd"], 12.05)
        self.assertEqual(res["analytics"]["totals"]["cost_usd"], 3.5)
        self.assertEqual(res["keySource"], "env")
        self.assertNotIn("ull_valid_key_123456", json.dumps(res))

    def test_missing_key_returns_structured_response(self):
        args = mock.MagicMock(days=30, tz="", split="model", key_file="", live=False)
        res = fetcher.cmd_fetch(args)
        self.assertFalse(res["ok"])
        self.assertEqual(res["errorCode"], "missing_key")

    def test_set_and_remove_key_label(self):
        kid = "986d73b6-ef6b-4bc9-a8b1-ecb14adb7ded"
        res = fetcher.cmd_set_key_label(mock.MagicMock(key_id=kid, label="Claude Code <b>"))
        self.assertTrue(res["ok"])
        self.assertNotIn("<", res["label"])
        labels = fetcher.load_key_labels()
        self.assertEqual(labels[kid], res["label"])

        # Empty label removes the alias
        rem = fetcher.cmd_set_key_label(mock.MagicMock(key_id=kid, label=""))
        self.assertTrue(rem["ok"])
        self.assertNotIn(kid, fetcher.load_key_labels())

    def test_build_live_activity_maps_keys_to_models(self):
        day_model = {
            "by_model": [{"name": "deepseek/v4", "requests": 12, "cost_usd": 0.02, "prompt_tokens": 1000, "completion_tokens": 200}],
            "split": {"names": ["deepseek/v4"], "points": [{"t": 1796338800, "values": [0.02]}]},
            "slowest": [{"t": 1796338900, "model": "deepseek/v4", "latency_ms": 900, "in": 500, "out": 100}],
        }
        day_key = {
            "by_key": [{"name": "986d73b6-ef6b-4bc9-a8b1-ecb14adb7ded", "requests": 12, "cost_usd": 0.02}],
            "split": {"names": ["986d73b6-ef6b-4bc9-a8b1-ecb14adb7ded"], "points": [{"t": 1796338800, "values": [0.02]}]},
        }
        key_details = {
            "986d73b6-ef6b-4bc9-a8b1-ecb14adb7ded": {
                "by_model": [{"name": "deepseek/v4", "requests": 12, "cost_usd": 0.02}],
                "split": {"names": ["deepseek/v4"], "points": [{"t": 1796338800, "values": [0.02]}]},
            }
        }
        live = fetcher.build_live_activity(day_model, day_key, key_details, {"986d73b6-ef6b-4bc9-a8b1-ecb14adb7ded": "Claude"})
        self.assertEqual(live["keys"][0]["label"], "Claude")
        self.assertEqual(live["keys"][0]["primary_model"], "deepseek/v4")
        self.assertTrue(live["keys"][0]["active_now"])
        self.assertEqual(live["models"][0]["keys"][0]["label"], "Claude")


if __name__ == "__main__":
    unittest.main()
