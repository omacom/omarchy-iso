import hashlib
import http.server
import importlib.machinery
import importlib.util
import io
import json
import os
import pathlib
import shutil
import socketserver
import subprocess
import tempfile
import threading
import unittest
from contextlib import redirect_stderr, redirect_stdout

ROOT = pathlib.Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "test" / "nsc-iso-artifact"


def load_module():
    loader = importlib.machinery.SourceFileLoader("nsc_iso_artifact", str(SCRIPT))
    spec = importlib.util.spec_from_loader(loader.name, loader)
    mod = importlib.util.module_from_spec(spec)
    loader.exec_module(mod)
    return mod


class FakeRangeServer:
    """Local HTTP server implementing proto3 ResolveArtifact + Range downloads."""

    def __init__(
        self,
        iso_bytes: bytes,
        meta: dict,
        expected_token: str,
        *,
        forbid_first_signed_url: bool = False,
        corrupt_first_iso: bool = False,
        fail_first_resolve_503: bool = False,
        fail_meta_500: bool = False,
    ):
        self.iso_bytes = iso_bytes
        self.iso_sha = hashlib.sha256(iso_bytes).hexdigest()
        self.meta_bytes = json.dumps(meta).encode()
        self.expected_token = expected_token
        self.forbid_first_signed_url = forbid_first_signed_url
        self.corrupt_first_iso = corrupt_first_iso
        self.fail_first_resolve_503 = fail_first_resolve_503
        self.fail_meta_500 = fail_meta_500
        self.resolve_calls = []
        self.iso_resolve_count = 0
        self.iso_gets = 0
        self.server = None
        self.thread = None

    def __enter__(self):
        parent = self

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, fmt, *args):
                pass

            def do_POST(self):
                if self.path != "/namespace.cloud.storage.v1beta.ArtifactsService/ResolveArtifact":
                    self.send_error(404)
                    return
                if self.headers.get("Authorization") != f"Bearer {parent.expected_token}":
                    self.send_error(401)
                    return
                length = int(self.headers.get("Content-Length", "0"))
                req = json.loads(self.rfile.read(length).decode())
                parent.resolve_calls.append(req)
                if parent.fail_first_resolve_503 and len(parent.resolve_calls) == 1:
                    self.send_error(503)
                    return
                path = req.get("path", "")
                base = f"http://127.0.0.1:{parent.server.server_address[1]}"
                if path.endswith(".meta.json"):
                    payload = {
                        "signedDownloadUrl": f"{base}/blob/meta?sig=SECRET_META_SIG",
                        "description": {"size": str(len(parent.meta_bytes)), "labels": []},
                    }
                elif path.endswith(".iso"):
                    parent.iso_resolve_count += 1
                    n = parent.iso_resolve_count
                    payload = {
                        "signedDownloadUrl": f"{base}/blob/iso/{n}?sig=SECRET_ISO_SIG_{n}",
                        "description": {
                            "size": str(len(parent.iso_bytes)),
                            # Proto3 repeated namespace.stdlib.Label JSON wire format
                            "labels": [{"name": "artifact.digest.sha256", "value": parent.iso_sha}],
                        },
                    }
                else:
                    self.send_error(404)
                    return
                raw = json.dumps(payload).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)

            def do_GET(self):
                if self.path.startswith("/blob/meta"):
                    if parent.fail_meta_500:
                        self.send_error(500)
                        return
                    self.send_response(200)
                    self.send_header("Content-Length", str(len(parent.meta_bytes)))
                    self.end_headers()
                    self.wfile.write(parent.meta_bytes)
                    return
                if self.path.startswith("/blob/iso/"):
                    parent.iso_gets += 1
                    if parent.forbid_first_signed_url and "/blob/iso/1?" in self.path:
                        # 403 makes aria2c exit immediately (rc=22), exercising outer fresh-resolve retry
                        self.send_error(403)
                        return
                    data = parent.iso_bytes
                    if parent.corrupt_first_iso and "/blob/iso/1?" in self.path:
                        data = bytes([data[0] ^ 0xFF]) + data[1:]
                    rng = self.headers.get("Range")
                    if rng and rng.startswith("bytes="):
                        s, e = rng[6:].split("-", 1)
                        start = int(s) if s else 0
                        end = int(e) if e else len(data) - 1
                        chunk = data[start : end + 1]
                        self.send_response(206)
                        self.send_header("Accept-Ranges", "bytes")
                        self.send_header("Content-Range", f"bytes {start}-{end}/{len(data)}")
                        self.send_header("Content-Length", str(len(chunk)))
                        self.end_headers()
                        self.wfile.write(chunk)
                        return
                    self.send_response(200)
                    self.send_header("Accept-Ranges", "bytes")
                    self.send_header("Content-Length", str(len(data)))
                    self.end_headers()
                    self.wfile.write(data)
                    return
                self.send_error(404)

        class ThreadedServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
            daemon_threads = True

        self.server = ThreadedServer(("127.0.0.1", 0), Handler)
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        return self

    @property
    def endpoint(self):
        return f"http://127.0.0.1:{self.server.server_address[1]}"

    def __exit__(self, exc_type, exc, tb):
        self.server.shutdown()
        self.server.server_close()


class TestNscIsoArtifact(unittest.TestCase):
    def setUp(self):
        self.assertIsNotNone(shutil.which("aria2c"), "aria2c must be installed to run test_nsc_iso_artifact")

    def test_upload_raw_iso_then_manifest_and_rejects_bad_names(self):
        mod = load_module()
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            (root / "release").mkdir()
            (root / "test-runs").mkdir()
            iso = root / "release" / "omarchy-test-x86_64.iso"
            iso.write_bytes(b"ISO" * 1024)
            (root / "test-runs" / "build-seconds").write_text("142\n")
            (root / "test-runs" / "iso-bytes").write_text(f"{iso.stat().st_size}\n")

            calls = []
            captured_meta = {}

            def fake_run(cmd, **kwargs):
                calls.append(cmd)
                if cmd[0] == "nsc" and cmd[4].endswith(".meta.json"):
                    captured_meta.update(json.loads(pathlib.Path(cmd[3]).read_text()))
                return subprocess.CompletedProcess(cmd, 0)

            old = mod.subprocess.run
            mod.subprocess.run = fake_run
            try:
                mod.upload_iso("iso-12345-x86_64", workdir=root)
            finally:
                mod.subprocess.run = old

            self.assertEqual(len(calls), 2)
            self.assertEqual(calls[0][0:3], ["nsc", "artifact", "upload"])
            self.assertEqual(calls[0][4], "install-test/iso-12345-x86_64.iso")
            self.assertIn("--namespace", calls[0])
            self.assertIn("--expires_in", calls[0])
            self.assertEqual(calls[1][4], "install-test/iso-12345-x86_64.meta.json")
            self.assertEqual(captured_meta["filename"], "omarchy-test-x86_64.iso")
            self.assertEqual(captured_meta["build_seconds"], "142")
            self.assertEqual(captured_meta["iso_bytes"], str(iso.stat().st_size))

            for bad in ("../escape", ".", "a/b", ""):
                with self.assertRaises(ValueError):
                    mod.upload_iso(bad, workdir=root)

    def test_fetch_resolves_proto3_list_labels_uses_10g_aria2_flags_and_hides_secrets(self):
        mod = load_module()
        iso_data = os.urandom(256 * 1024)
        meta = {
            "filename": "omarchy-test-x86_64.iso",
            "size": len(iso_data),
            "build_seconds": "155",
            "iso_bytes": str(len(iso_data)),
        }
        token = "SUPER_SECRET_BEARER_TOKEN_12345"

        with tempfile.TemporaryDirectory() as tmp, FakeRangeServer(iso_data, meta, token) as srv:
            root = pathlib.Path(tmp)
            tok_file = root / "token.json"
            tok_file.write_text(json.dumps({"bearer_token": token}))

            seen_cmd = []
            real_run = subprocess.run

            def spy_run(cmd, **kwargs):
                seen_cmd.append(list(cmd))
                return real_run(cmd, **kwargs)

            old_run = mod.subprocess.run
            old_env = os.environ.copy()
            os.environ["NSC_TOKEN_FILE"] = str(tok_file)
            os.environ["NSC_STORAGE_ENDPOINT"] = srv.endpoint
            mod.subprocess.run = spy_run
            out_buf, err_buf = io.StringIO(), io.StringIO()
            try:
                with redirect_stdout(out_buf), redirect_stderr(err_buf):
                    mod.fetch_iso("iso-999-x86_64", workdir=root)
            finally:
                mod.subprocess.run = old_run
                os.environ.clear()
                os.environ.update(old_env)

            got_iso = root / "release" / "omarchy-test-x86_64.iso"
            self.assertEqual(got_iso.read_bytes(), iso_data)
            self.assertEqual((root / "test-runs" / "build-seconds").read_text().strip(), "155")
            self.assertEqual((root / "test-runs" / "iso-bytes").read_text().strip(), str(len(iso_data)))

            aria_cmd = next(c for c in seen_cmd if c[0] == "aria2c")
            for flag in (
                "--max-connection-per-server=8",
                "--split=8",
                "--min-split-size=16M",
                "--disk-cache=64M",
                "--file-allocation=falloc",
                "--continue=true",
                "--timeout=30",
                "--quiet=true",
                f"--checksum=sha-256={srv.iso_sha}",
            ):
                self.assertIn(flag, aria_cmd, f"missing expected aria2c flag: {flag}")
            self.assertFalse(any(a.startswith("--lowest-speed-limit") for a in aria_cmd))

            combined = out_buf.getvalue() + err_buf.getvalue()
            self.assertNotIn(token, combined)
            self.assertNotIn("SECRET_ISO_SIG", combined)
            self.assertNotIn("SECRET_META_SIG", combined)
            self.assertIn("127.0.0.1", combined)

    def test_fetch_rejects_path_traversal_filename(self):
        mod = load_module()
        iso_data = b"x" * 1024
        meta = {"filename": "../../etc/evil.iso", "size": len(iso_data)}
        with tempfile.TemporaryDirectory() as tmp, FakeRangeServer(iso_data, meta, "TOK") as srv:
            root = pathlib.Path(tmp)
            tok_file = root / "token.json"
            tok_file.write_text(json.dumps({"bearer_token": "TOK"}))
            old_env = os.environ.copy()
            os.environ["NSC_TOKEN_FILE"] = str(tok_file)
            os.environ["NSC_STORAGE_ENDPOINT"] = srv.endpoint
            try:
                with self.assertRaises(ValueError):
                    mod.fetch_iso("iso-999-x86_64", workdir=root)
            finally:
                os.environ.clear()
                os.environ.update(old_env)

    def test_fetch_outer_retry_calls_fresh_resolve_and_recovers_on_new_url(self):
        mod = load_module()
        iso_data = os.urandom(64 * 1024)
        meta = {"filename": "omarchy-retry-x86_64.iso", "size": len(iso_data)}
        with tempfile.TemporaryDirectory() as tmp, FakeRangeServer(
            iso_data, meta, "TOK_RETRY", forbid_first_signed_url=True, fail_first_resolve_503=True
        ) as srv:
            root = pathlib.Path(tmp)
            tok_file = root / "token.json"
            tok_file.write_text(json.dumps({"bearer_token": "TOK_RETRY"}))
            old_env = os.environ.copy()
            old_sleep = mod.time.sleep
            mod.time.sleep = lambda _s: None
            os.environ["NSC_TOKEN_FILE"] = str(tok_file)
            os.environ["NSC_STORAGE_ENDPOINT"] = srv.endpoint
            out_buf, err_buf = io.StringIO(), io.StringIO()
            try:
                with redirect_stdout(out_buf), redirect_stderr(err_buf):
                    mod.fetch_iso("iso-retry-x86_64", workdir=root)
            finally:
                mod.time.sleep = old_sleep
                os.environ.clear()
                os.environ.update(old_env)
            self.assertEqual((root / "release" / "omarchy-retry-x86_64.iso").read_bytes(), iso_data)
            # 2 resolves for meta (first 503 retried) + 2 resolves for ISO (first URL got 403 -> fresh resolve)
            self.assertEqual(srv.iso_resolve_count, 2)
            self.assertEqual(len(srv.resolve_calls), 4)
            self.assertNotIn("SECRET_ISO_SIG", out_buf.getvalue() + err_buf.getvalue())

    def test_fetch_unlinks_corrupt_bytes_on_checksum_failure_and_succeeds(self):
        mod = load_module()
        iso_data = os.urandom(64 * 1024)
        meta = {"filename": "omarchy-corrupt-x86_64.iso", "size": len(iso_data)}
        with tempfile.TemporaryDirectory() as tmp, FakeRangeServer(
            iso_data, meta, "TOK_CORRUPT", corrupt_first_iso=True
        ) as srv:
            root = pathlib.Path(tmp)
            tok_file = root / "token.json"
            tok_file.write_text(json.dumps({"bearer_token": "TOK_CORRUPT"}))
            old_env = os.environ.copy()
            old_sleep = mod.time.sleep
            mod.time.sleep = lambda _s: None
            os.environ["NSC_TOKEN_FILE"] = str(tok_file)
            os.environ["NSC_STORAGE_ENDPOINT"] = srv.endpoint
            try:
                mod.fetch_iso("iso-corrupt-x86_64", workdir=root)
            finally:
                mod.time.sleep = old_sleep
                os.environ.clear()
                os.environ.update(old_env)
            self.assertEqual((root / "release" / "omarchy-corrupt-x86_64.iso").read_bytes(), iso_data)
            self.assertEqual(srv.iso_resolve_count, 2)

    def test_meta_fetch_error_sanitizes_signed_url(self):
        mod = load_module()
        iso_data = b"x" * 1024
        meta = {"filename": "omarchy-x.iso", "size": len(iso_data)}
        with tempfile.TemporaryDirectory() as tmp, FakeRangeServer(
            iso_data, meta, "TOK_ERR", fail_meta_500=True
        ) as srv:
            root = pathlib.Path(tmp)
            tok_file = root / "token.json"
            tok_file.write_text(json.dumps({"bearer_token": "TOK_ERR"}))
            old_env = os.environ.copy()
            old_sleep = mod.time.sleep
            mod.time.sleep = lambda _s: None
            os.environ["NSC_TOKEN_FILE"] = str(tok_file)
            os.environ["NSC_STORAGE_ENDPOINT"] = srv.endpoint
            try:
                with self.assertRaises(RuntimeError) as cm:
                    mod.fetch_iso("iso-err-x86_64", workdir=root)
            finally:
                mod.time.sleep = old_sleep
                os.environ.clear()
                os.environ.update(old_env)
            self.assertNotIn("SECRET_META_SIG", str(cm.exception))
            self.assertIn("HTTP 500", str(cm.exception))


if __name__ == "__main__":
    unittest.main()
