"""Ephemeral HTTP streaming, 302 cross-origin redirect, Range/RST, Multi-CDN HLS, and Remote ISO mocks."""

from __future__ import annotations

import hashlib
import http.server
import shutil
import socket
import ssl
import struct
import subprocess
import tempfile
import threading
import time
from pathlib import Path
from typing import Any

from core.config import get_config

AUTH_LEAK_HEADERS: frozenset[str] = frozenset(
    {
        "authorization",
        "cookie",
        "x-emby-token",
        "x-emby-authorization",
        "x-plex-token",
        "x-zspace-token",
    }
)


class _QuietThreadingHTTPServer(http.server.ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True


class _QuietHandler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
        return


def _parse_range_header(range_hdr: str | None, total_len: int) -> tuple[int, int, bool] | None:
    """Return (start, end_inclusive, is_partial) or None if invalid/unsatisfiable."""
    if not range_hdr:
        return 0, max(0, total_len - 1), False
    if not range_hdr.startswith("bytes="):
        return None
    spec = range_hdr[len("bytes=") :].split(",")[0].strip()
    if "-" not in spec:
        return None
    start_s, end_s = spec.split("-", 1)
    if start_s == "":
        suffix = int(end_s)
        if suffix <= 0:
            return None
        start = max(0, total_len - suffix)
        end = total_len - 1
    else:
        start = int(start_s)
        end = int(end_s) if end_s else (total_len - 1)
    if start < 0 or start >= total_len or end < start:
        return None
    end = min(end, total_len - 1)
    return start, end, True


def _headers_lower(headers: Any) -> dict[str, str]:
    return {k.lower(): v for k, v in headers.items()}


def _leaked_headers(headers: dict[str, str]) -> dict[str, str]:
    return {k: v for k, v in headers.items() if k.lower() in AUTH_LEAK_HEADERS}


def _generate_self_signed_cert(cert_dir: Path) -> tuple[Path, Path]:
    openssl = get_config().openssl
    cert_path = cert_dir / "cert.pem"
    key_path = cert_dir / "key.pem"
    subprocess.run(
        [
            openssl,
            "req",
            "-x509",
            "-newkey",
            "rsa:2048",
            "-nodes",
            "-keyout",
            str(key_path),
            "-out",
            str(cert_path),
            "-days",
            "1",
            "-subj",
            "/CN=127.0.0.1",
            "-addext",
            "subjectAltName=IP:127.0.0.1,DNS:localhost",
        ],
        check=True,
        capture_output=True,
        text=True,
    )
    return cert_path, key_path


class MockOriginRedirectServer:
    """Origin A (auth spy) -> 302 -> Origin B (Range CDN) with auth-leak & TLS-downgrade checks."""

    def __init__(
        self,
        payload: bytes | None = None,
        *,
        use_tls: bool = False,
        downgrade_to_http: bool = False,
        require_auth_on_origin_a: bool = True,
        expected_token: str = "secret-origin-token",
    ) -> None:
        self.payload = payload if payload is not None else (b"FREEFUSE_REDIRECT_PAYLOAD_" * 4096)
        self.use_tls = use_tls
        self.downgrade_to_http = downgrade_to_http
        self.require_auth_on_origin_a = require_auth_on_origin_a
        self.expected_token = expected_token

        self._lock = threading.Lock()
        self.origin_a_requests: list[tuple[str, str, dict[str, str]]] = []
        self.origin_b_requests: list[tuple[str, str, dict[str, str]]] = []

        self._cert_dir: Path | None = None
        self._srv_a: _QuietThreadingHTTPServer | None = None
        self._srv_b: _QuietThreadingHTTPServer | None = None
        self._thr_a: threading.Thread | None = None
        self._thr_b: threading.Thread | None = None

    @property
    def ca_cert_path(self) -> Path | None:
        return (self._cert_dir / "cert.pem") if self._cert_dir else None

    @property
    def origin_a_url(self) -> str:
        assert self._srv_a is not None
        scheme = "https" if self.use_tls else "http"
        return f"{scheme}://127.0.0.1:{self._srv_a.server_address[1]}"

    @property
    def origin_b_url(self) -> str:
        assert self._srv_b is not None
        scheme = "https" if (self.use_tls and not self.downgrade_to_http) else "http"
        return f"{scheme}://127.0.0.1:{self._srv_b.server_address[1]}"

    def stream_url(self, name: str = "sample.mp4") -> str:
        return f"{self.origin_a_url}/stream/{name}"

    def assert_no_auth_leakage(self) -> None:
        with self._lock:
            reqs = list(self.origin_b_requests)
        leaks: list[tuple[str, str, dict[str, str]]] = []
        for method, path, hdrs in reqs:
            bad = _leaked_headers(hdrs)
            if bad:
                leaks.append((method, path, bad))
        if leaks:
            raise AssertionError(f"Auth header leaked to cross-origin Origin B: {leaks}")

    def __enter__(self) -> "MockOriginRedirectServer":
        parent = self

        class OriginBHandler(_QuietHandler):
            def _serve(self, send_body: bool) -> None:
                hdrs = _headers_lower(self.headers)
                with parent._lock:
                    parent.origin_b_requests.append((self.command, self.path, hdrs))
                data = parent.payload
                etag = f'"{hashlib.sha256(data).hexdigest()[:16]}"'
                parsed = _parse_range_header(hdrs.get("range"), len(data))
                if parsed is None:
                    self.send_response(416)
                    self.send_header("Content-Range", f"bytes */{len(data)}")
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                start, end, is_partial = parsed
                chunk = data[start : end + 1]
                self.send_response(206 if is_partial else 200)
                self.send_header("Content-Type", "video/mp4")
                self.send_header("Accept-Ranges", "bytes")
                self.send_header("ETag", etag)
                if is_partial:
                    self.send_header("Content-Range", f"bytes {start}-{end}/{len(data)}")
                self.send_header("Content-Length", str(len(chunk)))
                self.end_headers()
                if send_body and chunk:
                    self.wfile.write(chunk)

            def do_HEAD(self) -> None:
                self._serve(send_body=False)

            def do_GET(self) -> None:
                self._serve(send_body=True)

        class OriginAHandler(_QuietHandler):
            def _handle_redirect(self) -> None:
                hdrs = _headers_lower(self.headers)
                with parent._lock:
                    parent.origin_a_requests.append((self.command, self.path, hdrs))

                if parent.require_auth_on_origin_a:
                    auth_vals = " ".join(_leaked_headers(hdrs).values())
                    if parent.expected_token not in auth_vals:
                        body = b'{"error":"unauthorized"}'
                        self.send_response(401)
                        self.send_header("Content-Type", "application/json")
                        self.send_header("Content-Length", str(len(body)))
                        self.end_headers()
                        if self.command != "HEAD":
                            self.wfile.write(body)
                        return

                name = self.path.split("/stream/", 1)[-1] if "/stream/" in self.path else "sample.mp4"
                target = f"{parent.origin_b_url}/cdn/{name}"
                self.send_response(302)
                self.send_header("Location", target)
                self.send_header("Content-Length", "0")
                self.end_headers()

            def do_HEAD(self) -> None:
                self._handle_redirect()

            def do_GET(self) -> None:
                self._handle_redirect()

        self._srv_b = _QuietThreadingHTTPServer(("127.0.0.1", 0), OriginBHandler)
        self._srv_a = _QuietThreadingHTTPServer(("127.0.0.1", 0), OriginAHandler)

        if self.use_tls:
            cfg = get_config()
            cfg.ensure_dirs()
            self._cert_dir = Path(tempfile.mkdtemp(prefix="ff_mock_tls_", dir=str(cfg.e2e_build_dir / "tmp")))
            cert, key = _generate_self_signed_cert(self._cert_dir)
            ctx_a = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            ctx_a.load_cert_chain(certfile=str(cert), keyfile=str(key))
            self._srv_a.socket = ctx_a.wrap_socket(self._srv_a.socket, server_side=True)
            if not self.downgrade_to_http:
                ctx_b = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
                ctx_b.load_cert_chain(certfile=str(cert), keyfile=str(key))
                self._srv_b.socket = ctx_b.wrap_socket(self._srv_b.socket, server_side=True)

        self._thr_b = threading.Thread(target=self._srv_b.serve_forever, daemon=True)
        self._thr_a = threading.Thread(target=self._srv_a.serve_forever, daemon=True)
        self._thr_b.start()
        self._thr_a.start()
        return self

    def __exit__(self, exc_type: Any, exc: Any, tb: Any) -> None:
        for srv in (self._srv_a, self._srv_b):
            if srv is not None:
                try:
                    srv.shutdown()
                    srv.server_close()
                except Exception:
                    pass
        for thr in (self._thr_a, self._thr_b):
            if thr is not None:
                thr.join(timeout=2.0)
        if self._cert_dir is not None:
            shutil.rmtree(self._cert_dir, ignore_errors=True)
            self._cert_dir = None


class MockStreamingRangeServer:
    """Rate-limited Range server with worker concurrency counter, TCP RST/EOF faults, and .strm probe spy."""

    def __init__(
        self,
        payload: bytes | None = None,
        *,
        rate_limit_bps: float | None = None,
        inject_rst_count: int = 0,
        rst_after_bytes: int = 4096,
        eof_after_bytes: int | None = None,
        inject_eof_count: int | None = None,
        clamp_short_range: bool = False,
        chunk_size: int = 8192,
        strm_target_url: str | None = None,
    ) -> None:
        self.payload = payload if payload is not None else bytes((i % 251 for i in range(512 * 1024)))
        self.rate_limit_bps = rate_limit_bps
        self._remaining_rst = inject_rst_count
        self.rst_after_bytes = max(0, rst_after_bytes)
        self.eof_after_bytes = max(0, eof_after_bytes) if eof_after_bytes is not None else None
        self._remaining_eof = inject_eof_count
        self.clamp_short_range = clamp_short_range
        self.chunk_size = max(512, chunk_size)
        self._custom_strm_target = strm_target_url

        self._lock = threading.Lock()
        self.active_workers = 0
        self.peak_workers = 0
        self.range_requests: list[tuple[int, int, float]] = []
        self.rst_injected_count = 0
        self.eof_injected_count = 0
        self.strm_target_probe_count = 0
        self.strm_target_requests: list[tuple[str, str, dict[str, str]]] = []
        self.strm_file_hits = 0

        self._srv: _QuietThreadingHTTPServer | None = None
        self._thr: threading.Thread | None = None

    @property
    def base_url(self) -> str:
        assert self._srv is not None
        return f"http://127.0.0.1:{self._srv.server_address[1]}"

    def media_url(self, filename: str = "video.mp4") -> str:
        return f"{self.base_url}/media/{filename}"

    def strm_url(self, filename: str = "movie.strm") -> str:
        return f"{self.base_url}/media/{filename}"

    def strm_target_url(self, filename: str = "video.mp4") -> str:
        return self._custom_strm_target or f"{self.base_url}/strm_target/{filename}"

    def __enter__(self) -> "MockStreamingRangeServer":
        parent = self
        etag = '"' + hashlib.sha256(self.payload).hexdigest() + '"'

        class RangeHandler(_QuietHandler):
            def _handle(self, send_body: bool) -> None:
                path_only = self.path.split("?", 1)[0]
                hdrs = _headers_lower(self.headers)

                if path_only.endswith(".strm"):
                    with parent._lock:
                        parent.strm_file_hits += 1
                    body = (parent.strm_target_url() + "\n").encode("utf-8")
                    self.send_response(200)
                    self.send_header("Content-Type", "text/plain; charset=utf-8")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    if send_body:
                        self.wfile.write(body)
                    return

                if path_only.startswith("/strm_target/"):
                    with parent._lock:
                        parent.strm_target_probe_count += 1
                        parent.strm_target_requests.append((self.command, path_only, hdrs))

                with parent._lock:
                    parent.active_workers += 1
                    if parent.active_workers > parent.peak_workers:
                        parent.peak_workers = parent.active_workers

                try:
                    data = parent.payload
                    parsed = _parse_range_header(hdrs.get("range"), len(data))
                    if parsed is None:
                        self.send_response(416)
                        self.send_header("Content-Range", f"bytes */{len(data)}")
                        self.send_header("Content-Length", "0")
                        self.end_headers()
                        return
                    start, end, is_partial = parsed
                    total_slice = end - start + 1
                    rst_at: int | None = None
                    eof_at: int | None = None
                    with parent._lock:
                        parent.range_requests.append((start, end, time.monotonic()))
                        if send_body and total_slice > 0:
                            cand_rst: int | None = None
                            if parent._remaining_rst > 0 and (
                                total_slice > parent.rst_after_bytes or parent.clamp_short_range
                            ):
                                cand_rst = min(parent.rst_after_bytes, total_slice - 1)

                            cand_eof: int | None = None
                            if (
                                parent.eof_after_bytes is not None
                                and (parent._remaining_eof is None or parent._remaining_eof > 0)
                                and (total_slice > parent.eof_after_bytes or parent.clamp_short_range)
                            ):
                                cand_eof = min(parent.eof_after_bytes, total_slice - 1)

                            if cand_rst is not None and (cand_eof is None or cand_rst <= cand_eof):
                                parent._remaining_rst -= 1
                                rst_at = cand_rst
                            elif cand_eof is not None:
                                if parent._remaining_eof is not None:
                                    parent._remaining_eof -= 1
                                eof_at = cand_eof

                    self.send_response(206 if is_partial else 200)
                    self.send_header("Content-Type", "video/mp4")
                    self.send_header("Accept-Ranges", "bytes")
                    self.send_header("ETag", etag)
                    if is_partial:
                        self.send_header("Content-Range", f"bytes {start}-{end}/{len(data)}")
                    self.send_header("Content-Length", str(total_slice))
                    self.end_headers()
                    if not send_body:
                        return

                    sent = 0
                    pos = start
                    while pos <= end:
                        step = min(parent.chunk_size, end - pos + 1)
                        if rst_at is not None and sent + step > rst_at:
                            part_len = max(0, rst_at - sent)
                            if part_len > 0:
                                self.wfile.write(data[pos : pos + part_len])
                                self.wfile.flush()
                            with parent._lock:
                                parent.rst_injected_count += 1
                            self.connection.setsockopt(
                                socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0)
                            )
                            self.close_connection = True
                            self.connection.close()
                            return
                        if eof_at is not None and sent + step > eof_at:
                            part_len = max(0, eof_at - sent)
                            if part_len > 0:
                                self.wfile.write(data[pos : pos + part_len])
                                self.wfile.flush()
                            with parent._lock:
                                parent.eof_injected_count += 1
                            self.close_connection = True
                            return

                        chunk = data[pos : pos + step]
                        self.wfile.write(chunk)
                        self.wfile.flush()
                        sent += len(chunk)
                        pos += len(chunk)
                        if parent.rate_limit_bps and parent.rate_limit_bps > 0:
                            time.sleep(len(chunk) / parent.rate_limit_bps)
                except (BrokenPipeError, ConnectionResetError, OSError):
                    return
                finally:
                    with parent._lock:
                        parent.active_workers = max(0, parent.active_workers - 1)

            def do_HEAD(self) -> None:
                self._handle(send_body=False)

            def do_GET(self) -> None:
                self._handle(send_body=True)

        self._srv = _QuietThreadingHTTPServer(("127.0.0.1", 0), RangeHandler)
        self._thr = threading.Thread(target=self._srv.serve_forever, daemon=True)
        self._thr.start()
        return self

    def __exit__(self, exc_type: Any, exc: Any, tb: Any) -> None:
        if self._srv is not None:
            try:
                self._srv.shutdown()
                self._srv.server_close()
            except Exception:
                pass
        if self._thr is not None:
            self._thr.join(timeout=2.0)


class MockMultiCDNHLSServer:
    """Two-origin HLS mock: Origin A hosts playlists, Origin B hosts segments & optional AES key."""

    def __init__(
        self,
        segments: dict[str, bytes] | None = None,
        *,
        aes_key: bytes | None = None,
        segment_duration: float = 2.0,
    ) -> None:
        self.segments = segments or {
            "seg_000.ts": b"\x47\x40\x00\x10" + b"\x00" * 184,
            "seg_001.ts": b"\x47\x40\x00\x11" + b"\x00" * 184,
        }
        self.aes_key = aes_key
        self.segment_duration = segment_duration

        self._lock = threading.Lock()
        self.origin_a_hits: list[str] = []
        self.origin_b_segments_served: list[str] = []
        self.origin_b_requests: list[tuple[str, str, dict[str, str]]] = []

        self._srv_a: _QuietThreadingHTTPServer | None = None
        self._srv_b: _QuietThreadingHTTPServer | None = None
        self._thr_a: threading.Thread | None = None
        self._thr_b: threading.Thread | None = None

    @property
    def master_url(self) -> str:
        assert self._srv_a is not None
        return f"http://127.0.0.1:{self._srv_a.server_address[1]}/master.m3u8"

    @property
    def origin_b_url(self) -> str:
        assert self._srv_b is not None
        return f"http://127.0.0.1:{self._srv_b.server_address[1]}"

    def assert_no_auth_leakage(self) -> None:
        with self._lock:
            reqs = list(self.origin_b_requests)
        for method, path, hdrs in reqs:
            bad = _leaked_headers(hdrs)
            if bad:
                raise AssertionError(f"HLS cross-origin auth leakage on {method} {path}: {bad}")

    def __enter__(self) -> "MockMultiCDNHLSServer":
        parent = self

        class OriginBHandler(_QuietHandler):
            def do_GET(self) -> None:
                path_only = self.path.split("?", 1)[0]
                hdrs = _headers_lower(self.headers)
                with parent._lock:
                    parent.origin_b_requests.append((self.command, path_only, hdrs))
                name = path_only.lstrip("/")
                if name == "key.bin" and parent.aes_key is not None:
                    data = parent.aes_key
                    ctype = "application/octet-stream"
                elif name in parent.segments:
                    data = parent.segments[name]
                    ctype = "video/MP2T"
                    with parent._lock:
                        parent.origin_b_segments_served.append(name)
                else:
                    self.send_response(404)
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                self.send_response(200)
                self.send_header("Content-Type", ctype)
                self.send_header("Accept-Ranges", "bytes")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

        class OriginAHandler(_QuietHandler):
            def do_GET(self) -> None:
                path_only = self.path.split("?", 1)[0]
                with parent._lock:
                    parent.origin_a_hits.append(path_only)
                if path_only == "/master.m3u8":
                    body = (
                        "#EXTM3U\n"
                        "#EXT-X-VERSION:3\n"
                        "#EXT-X-STREAM-INF:BANDWIDTH=2000000,RESOLUTION=1280x720\n"
                        "/media.m3u8\n"
                    ).encode("utf-8")
                elif path_only == "/media.m3u8":
                    lines = [
                        "#EXTM3U",
                        "#EXT-X-VERSION:3",
                        f"#EXT-X-TARGETDURATION:{int(parent.segment_duration) + 1}",
                        "#EXT-X-MEDIA-SEQUENCE:0",
                    ]
                    if parent.aes_key is not None:
                        lines.append(f'#EXT-X-KEY:METHOD=AES-128,URI="{parent.origin_b_url}/key.bin"')
                    for seg_name in parent.segments:
                        lines.append(f"#EXTINF:{parent.segment_duration:.3f},")
                        lines.append(f"{parent.origin_b_url}/{seg_name}")
                    lines.append("#EXT-X-ENDLIST")
                    body = ("\n".join(lines) + "\n").encode("utf-8")
                else:
                    self.send_response(404)
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return

                self.send_response(200)
                self.send_header("Content-Type", "application/vnd.apple.mpegurl")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        self._srv_b = _QuietThreadingHTTPServer(("127.0.0.1", 0), OriginBHandler)
        self._srv_a = _QuietThreadingHTTPServer(("127.0.0.1", 0), OriginAHandler)
        self._thr_b = threading.Thread(target=self._srv_b.serve_forever, daemon=True)
        self._thr_a = threading.Thread(target=self._srv_a.serve_forever, daemon=True)
        self._thr_b.start()
        self._thr_a.start()
        return self

    def __exit__(self, exc_type: Any, exc: Any, tb: Any) -> None:
        for srv in (self._srv_a, self._srv_b):
            if srv is not None:
                try:
                    srv.shutdown()
                    srv.server_close()
                except Exception:
                    pass
        for thr in (self._thr_a, self._thr_b):
            if thr is not None:
                thr.join(timeout=2.0)


class MockRemoteISOServer:
    """HTTP Range server hosting an ISO 9660 file and counting total bytes transferred."""

    def __init__(self, iso_path: Path | str | None = None, *, iso_bytes: bytes | None = None) -> None:
        if iso_path is not None:
            self.iso_path: Path | None = Path(iso_path)
            self.iso_size = self.iso_path.stat().st_size
            self._iso_bytes: bytes | None = None
        elif iso_bytes is not None:
            self.iso_path = None
            self._iso_bytes = iso_bytes
            self.iso_size = len(iso_bytes)
        else:
            raise ValueError("MockRemoteISOServer requires iso_path or iso_bytes")

        self._lock = threading.Lock()
        self.total_bytes_sent = 0
        self.requests: list[tuple[str, int, int, int]] = []
        self._srv: _QuietThreadingHTTPServer | None = None
        self._thr: threading.Thread | None = None

    @property
    def iso_url(self) -> str:
        assert self._srv is not None
        return f"http://127.0.0.1:{self._srv.server_address[1]}/disc.iso"

    def _read_slice(self, start: int, length: int) -> bytes:
        if self._iso_bytes is not None:
            return self._iso_bytes[start : start + length]
        assert self.iso_path is not None
        with self.iso_path.open("rb") as fh:
            fh.seek(start)
            return fh.read(length)

    def __enter__(self) -> "MockRemoteISOServer":
        parent = self

        class ISOHandler(_QuietHandler):
            def _serve(self, send_body: bool) -> None:
                hdrs = _headers_lower(self.headers)
                parsed = _parse_range_header(hdrs.get("range"), parent.iso_size)
                if parsed is None:
                    self.send_response(416)
                    self.send_header("Content-Range", f"bytes */{parent.iso_size}")
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                start, end, is_partial = parsed
                length = end - start + 1
                sent = length if (send_body and length > 0) else 0
                data = parent._read_slice(start, length) if sent > 0 else b""
                with parent._lock:
                    parent.total_bytes_sent += sent
                    parent.requests.append((self.command, start, end, sent))
                self.send_response(206 if is_partial else 200)
                self.send_header("Content-Type", "application/octet-stream")
                self.send_header("Accept-Ranges", "bytes")
                if is_partial:
                    self.send_header("Content-Range", f"bytes {start}-{end}/{parent.iso_size}")
                self.send_header("Content-Length", str(length))
                self.end_headers()
                if data:
                    self.wfile.write(data)

            def do_HEAD(self) -> None:
                self._serve(send_body=False)

            def do_GET(self) -> None:
                self._serve(send_body=True)

        self._srv = _QuietThreadingHTTPServer(("127.0.0.1", 0), ISOHandler)
        self._thr = threading.Thread(target=self._srv.serve_forever, daemon=True)
        self._thr.start()
        return self

    def __exit__(self, exc_type: Any, exc: Any, tb: Any) -> None:
        if self._srv is not None:
            try:
                self._srv.shutdown()
                self._srv.server_close()
            except Exception:
                pass
        if self._thr is not None:
            self._thr.join(timeout=2.0)
