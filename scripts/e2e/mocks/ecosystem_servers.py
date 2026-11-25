"""Mock AList/OpenList, HTTP CONNECT/SOCKS5 proxies, Online Subtitles, Bangumi, Cloud drives, and Webhook."""

from __future__ import annotations

import base64
import http.server
import io
import json
import re
import selectors
import socket
import socketserver
import struct
import threading
import time
import urllib.parse
import zipfile
from typing import Any


class _QuietThreadingHTTPServer(http.server.ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True


class _QuietHandler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
        return


class _ThreadingTCPServer(socketserver.ThreadingMixIn, socketserver.TCPServer):
    daemon_threads = True
    allow_reuse_address = True


def _relay_bidirectional(
    client_sock: socket.socket,
    upstream_sock: socket.socket,
    on_bytes: Any,
    stop_event: threading.Event,
    *,
    idle_timeout: float = 30.0,
    max_buf: int = 262144,
) -> None:
    sel = selectors.DefaultSelector()
    client_sock.setblocking(False)
    upstream_sock.setblocking(False)

    peer = {client_sock: upstream_sock, upstream_sock: client_sock}
    out_buf: dict[socket.socket, bytearray] = {client_sock: bytearray(), upstream_sock: bytearray()}
    eof_in: dict[socket.socket, bool] = {client_sock: False, upstream_sock: False}
    shut_wr: dict[socket.socket, bool] = {client_sock: False, upstream_sock: False}
    last_active = time.monotonic()

    def _sync_interest(sock: socket.socket) -> None:
        other = peer[sock]
        want_read = (not eof_in[sock]) and (len(out_buf[other]) < max_buf)
        want_write = len(out_buf[sock]) > 0
        events = (selectors.EVENT_READ if want_read else 0) | (selectors.EVENT_WRITE if want_write else 0)
        try:
            key = sel.get_key(sock)
        except KeyError:
            key = None
        if events == 0:
            if key is not None:
                try:
                    sel.unregister(sock)
                except (KeyError, ValueError, OSError):
                    pass
        elif key is None:
            sel.register(sock, events)
        elif key.events != events:
            sel.modify(sock, events)

    def _maybe_shut_wr(dst: socket.socket) -> None:
        src = peer[dst]
        if eof_in[src] and not out_buf[dst] and not shut_wr[dst]:
            shut_wr[dst] = True
            try:
                dst.shutdown(socket.SHUT_WR)
            except OSError:
                pass

    def _flush_dst(dst: socket.socket) -> bool:
        buf = out_buf[dst]
        while buf:
            try:
                sent = dst.send(buf)
            except (BlockingIOError, InterruptedError):
                return True
            except OSError:
                return False
            if sent == 0:
                return False
            del buf[:sent]
            on_bytes(sent)
        return True

    try:
        _sync_interest(client_sock)
        _sync_interest(upstream_sock)

        while not stop_event.is_set():
            if (eof_in[client_sock] and not out_buf[upstream_sock]) and (
                eof_in[upstream_sock] and not out_buf[client_sock]
            ):
                break
            if not sel.get_map():
                break
            events = sel.select(timeout=0.25)
            if not events:
                if time.monotonic() - last_active >= idle_timeout:
                    break
                continue
            last_active = time.monotonic()
            for key, mask in events:
                sock: socket.socket = key.fileobj  # type: ignore[assignment]
                other = peer[sock]
                if mask & selectors.EVENT_READ:
                    try:
                        data = sock.recv(65536)
                    except (BlockingIOError, InterruptedError):
                        data = None
                    except OSError:
                        eof_in[sock] = True
                        out_buf[other].clear()
                        _maybe_shut_wr(other)
                        data = None
                    if data is not None:
                        if not data:
                            eof_in[sock] = True
                            _maybe_shut_wr(other)
                        else:
                            out_buf[other].extend(data)
                            if not _flush_dst(other):
                                eof_in[sock] = True
                                out_buf[other].clear()
                            _maybe_shut_wr(other)
                if mask & selectors.EVENT_WRITE:
                    if not _flush_dst(sock):
                        eof_in[other] = True
                        out_buf[sock].clear()
                    _maybe_shut_wr(sock)
                _sync_interest(client_sock)
                _sync_interest(upstream_sock)
    except OSError:
        return
    finally:
        sel.close()


class MockHTTPConnectProxy:
    """Real RFC 7231 HTTP CONNECT & absolute-URI HTTP proxy over 127.0.0.1:0."""

    def __init__(self, *, hosts: dict[str, str] | None = None, credentials: tuple[str, str] | None = None) -> None:
        self.hosts = hosts or {}
        self.credentials = credentials
        self._lock = threading.Lock()
        self.connect_targets: list[tuple[str, int, float]] = []
        self.bytes_relayed = 0
        self._stop_event = threading.Event()
        self._srv: _ThreadingTCPServer | None = None
        self._thr: threading.Thread | None = None

    @property
    def host(self) -> str:
        return "127.0.0.1"

    @property
    def port(self) -> int:
        assert self._srv is not None
        return int(self._srv.server_address[1])

    @property
    def proxy_url(self) -> str:
        return f"http://127.0.0.1:{self.port}"

    def _record_bytes(self, n: int) -> None:
        with self._lock:
            self.bytes_relayed += n

    def __enter__(self) -> "MockHTTPConnectProxy":
        parent = self

        class ProxyHandler(socketserver.BaseRequestHandler):
            def handle(self) -> None:
                sock: socket.socket = self.request
                sock.settimeout(5.0)
                buf = bytearray()
                try:
                    while b"\r\n\r\n" not in buf:
                        chunk = sock.recv(4096)
                        if not chunk:
                            return
                        buf.extend(chunk)
                        if len(buf) > 65536:
                            return
                except OSError:
                    return

                hdr_end = buf.find(b"\r\n\r\n") + 4
                head_bytes = bytes(buf[:hdr_end])
                leftover = bytes(buf[hdr_end:])
                lines = head_bytes.decode("latin-1", errors="replace").split("\r\n")
                if not lines:
                    return
                parts = lines[0].split(" ", 2)
                if len(parts) < 2:
                    return
                method, target = parts[0].upper(), parts[1]
                if parent.credentials:
                    expected = "Basic " + base64.b64encode(":".join(parent.credentials).encode()).decode()
                    if not any(ln.partition(":")[0].lower() == "proxy-authorization"
                               and ln.partition(":")[2].strip() == expected for ln in lines[1:]):
                        sock.sendall(
                            b'HTTP/1.1 407 Proxy Authentication Required\r\n'
                            b'Proxy-Authenticate: Basic realm="mock"\r\nContent-Length: 0\r\nConnection: close\r\n\r\n'
                        )
                        return

                upstream: socket.socket | None = None
                try:
                    if method == "CONNECT":
                        if ":" in target:
                            host, port_s = target.rsplit(":", 1)
                            port = int(port_s)
                        else:
                            host, port = target, 443
                        host = host.strip("[]")
                        with parent._lock:
                            parent.connect_targets.append((host, port, time.monotonic()))
                        upstream = socket.create_connection((parent.hosts.get(host, host), port), timeout=5.0)
                        sock.sendall(b"HTTP/1.1 200 Connection Established\r\n\r\n")
                        if leftover:
                            upstream.sendall(leftover)
                            parent._record_bytes(len(leftover))
                    else:
                        parsed = urllib.parse.urlparse(target)
                        host = parsed.hostname or ""
                        port = parsed.port or (443 if parsed.scheme == "https" else 80)
                        if not host:
                            return
                        with parent._lock:
                            parent.connect_targets.append((host, port, time.monotonic()))
                        upstream = socket.create_connection((parent.hosts.get(host, host), port), timeout=5.0)
                        rel_path = parsed.path or "/"
                        if parsed.query:
                            rel_path += f"?{parsed.query}"
                        req_line = f"{method} {rel_path} {parts[2] if len(parts) > 2 else 'HTTP/1.1'}\r\n"
                        fwd_headers = [
                            ln for ln in lines[1:] if ln and not ln.lower().startswith(("proxy-connection:", "proxy-authorization:"))
                        ]
                        outbound = (req_line + "\r\n".join(fwd_headers) + "\r\n\r\n").encode("latin-1") + leftover
                        upstream.sendall(outbound)
                        parent._record_bytes(len(outbound))

                    _relay_bidirectional(sock, upstream, parent._record_bytes, parent._stop_event)
                except OSError:
                    try:
                        sock.sendall(b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n")
                    except OSError:
                        pass
                finally:
                    if upstream is not None:
                        try:
                            upstream.close()
                        except OSError:
                            pass

        self._srv = _ThreadingTCPServer(("127.0.0.1", 0), ProxyHandler)
        self._thr = threading.Thread(target=self._srv.serve_forever, daemon=True)
        self._thr.start()
        return self

    def __exit__(self, exc_type: Any, exc: Any, tb: Any) -> None:
        self._stop_event.set()
        if self._srv is not None:
            try:
                self._srv.shutdown()
                self._srv.server_close()
            except Exception:
                pass
        if self._thr is not None:
            self._thr.join(timeout=2.0)


def _recv_exact(sock: socket.socket, n: int) -> bytes | None:
    buf = bytearray()
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            return None
        buf.extend(chunk)
    return bytes(buf)


class MockSOCKS5Proxy:
    """RFC 1928 SOCKS5 with optional username/password authentication."""

    def __init__(self, *, hosts: dict[str, str] | None = None, credentials: tuple[str, str] | None = None) -> None:
        self.hosts = hosts or {}
        self.credentials = credentials
        self._lock = threading.Lock()
        self.connect_targets: list[tuple[str, int, float]] = []
        self.bytes_relayed = 0
        self._stop_event = threading.Event()
        self._srv: _ThreadingTCPServer | None = None
        self._thr: threading.Thread | None = None

    @property
    def host(self) -> str:
        return "127.0.0.1"

    @property
    def port(self) -> int:
        assert self._srv is not None
        return int(self._srv.server_address[1])

    @property
    def proxy_url(self) -> str:
        return f"socks5://127.0.0.1:{self.port}"

    def _record_bytes(self, n: int) -> None:
        with self._lock:
            self.bytes_relayed += n

    def __enter__(self) -> "MockSOCKS5Proxy":
        parent = self

        class SocksHandler(socketserver.BaseRequestHandler):
            def handle(self) -> None:
                sock: socket.socket = self.request
                sock.settimeout(5.0)
                upstream: socket.socket | None = None
                try:
                    greeting = _recv_exact(sock, 2)
                    if not greeting or greeting[0] != 0x05:
                        return
                    nmethods = greeting[1]
                    methods = _recv_exact(sock, nmethods)
                    method = 0x02 if parent.credentials else 0x00
                    if methods is None or method not in methods:
                        sock.sendall(b"\x05\xff")
                        return
                    sock.sendall(bytes((0x05, method)))
                    if parent.credentials:
                        auth = _recv_exact(sock, 2)
                        if not auth or auth[0] != 0x01:
                            return
                        username = _recv_exact(sock, auth[1])
                        password_length = _recv_exact(sock, 1)
                        password = _recv_exact(sock, password_length[0]) if password_length else None
                        accepted = (username, password) == tuple(part.encode() for part in parent.credentials)
                        sock.sendall(bytes((0x01, 0x00 if accepted else 0x01)))
                        if not accepted:
                            return

                    req_hdr = _recv_exact(sock, 4)
                    if not req_hdr or req_hdr[0] != 0x05 or req_hdr[1] != 0x01:
                        sock.sendall(b"\x05\x07\x00\x01\x00\x00\x00\x00\x00\x00")
                        return
                    atyp = req_hdr[3]
                    if atyp == 0x01:  # IPv4
                        raw_addr = _recv_exact(sock, 4)
                        if raw_addr is None:
                            return
                        host = socket.inet_ntop(socket.AF_INET, raw_addr)
                    elif atyp == 0x03:  # Domain
                        dlen_b = _recv_exact(sock, 1)
                        if not dlen_b:
                            return
                        dbytes = _recv_exact(sock, dlen_b[0])
                        if dbytes is None:
                            return
                        host = dbytes.decode("utf-8", errors="replace")
                    elif atyp == 0x04:  # IPv6
                        raw_addr = _recv_exact(sock, 16)
                        if raw_addr is None:
                            return
                        host = socket.inet_ntop(socket.AF_INET6, raw_addr)
                    else:
                        sock.sendall(b"\x05\x08\x00\x01\x00\x00\x00\x00\x00\x00")
                        return

                    port_b = _recv_exact(sock, 2)
                    if port_b is None:
                        return
                    port = struct.unpack(">H", port_b)[0]

                    with parent._lock:
                        parent.connect_targets.append((host, port, time.monotonic()))

                    upstream = socket.create_connection((parent.hosts.get(host, host), port), timeout=5.0)
                    sock.sendall(b"\x05\x00\x00\x01\x00\x00\x00\x00\x00\x00")
                    _relay_bidirectional(sock, upstream, parent._record_bytes, parent._stop_event)
                except OSError:
                    try:
                        sock.sendall(b"\x05\x05\x00\x01\x00\x00\x00\x00\x00\x00")
                    except OSError:
                        pass
                finally:
                    if upstream is not None:
                        try:
                            upstream.close()
                        except OSError:
                            pass

        self._srv = _ThreadingTCPServer(("127.0.0.1", 0), SocksHandler)
        self._thr = threading.Thread(target=self._srv.serve_forever, daemon=True)
        self._thr.start()
        return self

    def __exit__(self, exc_type: Any, exc: Any, tb: Any) -> None:
        self._stop_event.set()
        if self._srv is not None:
            try:
                self._srv.shutdown()
                self._srv.server_close()
            except Exception:
                pass
        if self._thr is not None:
            self._thr.join(timeout=2.0)


class MockAListServer:
    """Mock AList / OpenList v3 HTTP API server."""

    def __init__(
        self,
        *,
        username: str = "admin",
        password: str = "alist-pass",
        token: str = "alist-mock-token",
        redirect_to_url: str | None = None,
        payload: bytes | None = None,
    ) -> None:
        self.username = username
        self.password = password
        self.token = token
        self.redirect_to_url = redirect_to_url
        self.payload = payload or (b"ALIST_MOCK_VIDEO_" * 1024)

        self._lock = threading.Lock()
        self.requests: list[tuple[str, str]] = []
        self.auth_tokens_issued: list[str] = []
        self.download_authorizations: list[str | None] = []
        self._srv: _QuietThreadingHTTPServer | None = None
        self._thr: threading.Thread | None = None

    @property
    def base_url(self) -> str:
        assert self._srv is not None
        return f"http://127.0.0.1:{self._srv.server_address[1]}"

    def __enter__(self) -> "MockAListServer":
        parent = self

        class AListHandler(_QuietHandler):
            def _json(self, status: int, obj: Any) -> None:
                body = json.dumps(obj).encode("utf-8")
                self.send_response(status)
                self.send_header("Content-Type", "application/json; charset=utf-8")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def _read_json(self) -> dict[str, Any]:
                clen = int(self.headers.get("Content-Length", "0") or "0")
                return json.loads(self.rfile.read(clen).decode("utf-8")) if clen > 0 else {}

            def do_POST(self) -> None:
                p = urllib.parse.urlparse(self.path).path
                with parent._lock:
                    parent.requests.append(("POST", p))
                body = self._read_json()

                if p == "/api/auth/login":
                    if body.get("username") == parent.username and body.get("password") == parent.password:
                        with parent._lock:
                            parent.auth_tokens_issued.append(parent.token)
                        self._json(200, {"code": 200, "message": "success", "data": {"token": parent.token}})
                    else:
                        self._json(200, {"code": 400, "message": "password is incorrect", "data": None})
                    return

                if p == "/api/fs/list":
                    self._json(
                        200,
                        {
                            "code": 200,
                            "message": "success",
                            "data": {
                                "content": [
                                    {
                                        "name": "Movies",
                                        "size": 0,
                                        "is_dir": True,
                                        "modified": "2026-11-25T00:00:00Z",
                                    },
                                    {
                                        "name": "AList.Sample.2024.mp4",
                                        "size": len(parent.payload),
                                        "is_dir": False,
                                        "modified": "2026-11-25T00:00:00Z",
                                        "sign": "mock-sign",
                                    },
                                ],
                                "total": 2,
                                "provider": "Local",
                            },
                        },
                    )
                    return

                if p == "/api/fs/get":
                    req_path = body.get("path", "/AList.Sample.2024.mp4")
                    host = self.headers.get("Host") or urllib.parse.urlparse(parent.base_url).netloc
                    raw_url = f"http://{host}/d{urllib.parse.quote(req_path)}"
                    self._json(
                        200,
                        {
                            "code": 200,
                            "message": "success",
                            "data": {
                                "name": req_path.rsplit("/", 1)[-1] or "AList.Sample.2024.mp4",
                                "size": len(parent.payload),
                                "is_dir": False,
                                "raw_url": raw_url,
                                "provider": "AListDriver",
                            },
                        },
                    )
                    return

                self._json(404, {"code": 404, "message": "not found"})

            def _download(self, *, include_body: bool) -> None:
                p = urllib.parse.urlparse(self.path).path
                with parent._lock:
                    parent.requests.append((self.command, p))
                if p.startswith("/d/"):
                    with parent._lock:
                        parent.download_authorizations.append(self.headers.get("Authorization"))
                    if parent.redirect_to_url:
                        self.send_response(302)
                        self.send_header("Location", parent.redirect_to_url)
                        self.send_header("Content-Length", "0")
                        self.end_headers()
                        return
                    size = len(parent.payload)
                    byte_range = self.headers.get("Range")
                    start, end = 0, size - 1
                    if byte_range:
                        match = re.fullmatch(r"bytes=(\d+)-(\d*)", byte_range)
                        if match:
                            start = int(match[1])
                            end = min(int(match[2]), end) if match[2] else end
                        if match is None or start > end:
                            self.send_response(416)
                            self.send_header("Content-Range", f"bytes */{size}")
                            self.send_header("Content-Length", "0")
                            self.end_headers()
                            return
                    data = parent.payload[start:end + 1]
                    self.send_response(206 if byte_range else 200)
                    if byte_range:
                        self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
                    self.send_header("Content-Type", "video/mp4")
                    self.send_header("Accept-Ranges", "bytes")
                    self.send_header("Content-Length", str(len(data)))
                    self.end_headers()
                    if include_body:
                        self.wfile.write(data)
                    return
                self.send_response(404)
                self.send_header("Content-Length", "0")
                self.end_headers()

            def do_GET(self) -> None:
                self._download(include_body=True)

            def do_HEAD(self) -> None:
                self._download(include_body=False)

        self._srv = _QuietThreadingHTTPServer(("127.0.0.1", 0), AListHandler)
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


class MockOnlineSubtitleServer:
    """Mock Assrt / Shooter / SubDL online subtitle APIs with UTF-8, GB18030, and .zip payloads."""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self.search_calls: list[tuple[str, str, dict[str, str]]] = []
        self.downloads: list[str] = []
        self._srv: _QuietThreadingHTTPServer | None = None
        self._thr: threading.Thread | None = None

    @property
    def base_url(self) -> str:
        assert self._srv is not None
        return f"http://127.0.0.1:{self._srv.server_address[1]}"

    @staticmethod
    def _gb18030_srt_bytes() -> bytes:
        text = "1\n00:00:01,000 --> 00:00:03,000\n中文字幕测试 GB18030\n"
        return text.encode("gb18030")

    @staticmethod
    def _utf8_ass_bytes() -> bytes:
        text = (
            "[Script Info]\nScriptType: v4.00+\nPlayResX: 1920\nPlayResY: 1080\n\n"
            "[V4+ Styles]\nFormat: Name, Fontname, Fontsize, PrimaryColour, BackColour, Alignment, MarginV\n"
            "Style: Default,Arial,48,&H00FFFFFF,&H80000000,2,40\n\n"
            "[Events]\nFormat: Layer, Start, End, Style, Text\n"
            "Dialogue: 0,0:00:01.00,0:00:03.00,Default,UTF8 ASS Subtitle\n"
        )
        return text.encode("utf-8")

    def _zip_bundle_bytes(self) -> bytes:
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w", compression=zipfile.ZIP_DEFLATED) as zf:
            zf.writestr("sub_utf8.ass", self._utf8_ass_bytes())
            zf.writestr("sub_gb18030.srt", self._gb18030_srt_bytes())
        return buf.getvalue()

    def __enter__(self) -> "MockOnlineSubtitleServer":
        parent = self

        class SubHandler(_QuietHandler):
            def _json(self, status: int, obj: Any) -> None:
                body = json.dumps(obj, ensure_ascii=False).encode("utf-8")
                self.send_response(status)
                self.send_header("Content-Type", "application/json; charset=utf-8")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def do_GET(self) -> None:
                parsed = urllib.parse.urlparse(self.path)
                p = parsed.path
                hdrs = {k.lower(): v for k, v in self.headers.items()}

                if p == "/v1/sub/search":
                    with parent._lock:
                        parent.search_calls.append(("assrt", parsed.query, hdrs))
                    self._json(
                        200,
                        {
                            "status": 0,
                            "sub": {
                                "subs": [
                                    {
                                        "id": 1001,
                                        "native_name": "Mock Assrt Sub",
                                        "subtype": "SRT",
                                        "lang": {"desc": "简"},
                                    }
                                ]
                            },
                        },
                    )
                    return

                if p == "/v1/sub/detail":
                    with parent._lock:
                        parent.search_calls.append(("assrt_detail", parsed.query, hdrs))
                    self._json(
                        200,
                        {
                            "status": 0,
                            "sub": {
                                "subs": [
                                    {
                                        "id": 1001,
                                        "filename": "sub_gb18030.srt",
                                        "url": f"{parent.base_url}/dl/sub_gb18030.srt",
                                        "filelist": [
                                            {"f": "sub_gb18030.srt", "url": f"{parent.base_url}/dl/sub_gb18030.srt"}
                                        ],
                                    }
                                ]
                            },
                        },
                    )
                    return

                if p == "/subtitles":
                    with parent._lock:
                        parent.search_calls.append(("opensubtitles", parsed.query, hdrs))
                    self._json(
                        200,
                        {
                            "total_count": 1,
                            "data": [
                                {
                                    "id": "1001",
                                    "type": "subtitle",
                                    "attributes": {
                                        "language": "zh-cn",
                                        "download_count": 120,
                                        "hearing_impaired": False,
                                        "moviehash_match": False,
                                        "release": "Mock OpenSubtitles Release",
                                        "files": [{"file_id": 1001, "file_name": "sub_gb18030.srt"}],
                                    },
                                }
                            ],
                        },
                    )
                    return

                if p == "/api/v1/subtitles":
                    with parent._lock:
                        parent.search_calls.append(("subdl", parsed.query, hdrs))
                    self._json(
                        200,
                        {
                            "status": True,
                            "results": [
                                {
                                    "sd_id": 2001,
                                    "name": "Mock SubDL Bundle",
                                    "lang": "zh",
                                    "url": f"{parent.base_url}/dl/sub_bundle.zip",
                                }
                            ],
                        },
                    )
                    return

                if p.startswith("/dl/"):
                    with parent._lock:
                        parent.downloads.append(p)
                    if p.endswith("sub_gb18030.srt"):
                        data = parent._gb18030_srt_bytes()
                        ctype = "text/plain"
                    elif p.endswith("sub_utf8.ass"):
                        data = parent._utf8_ass_bytes()
                        ctype = "text/plain"
                    elif p.endswith(".zip"):
                        data = parent._zip_bundle_bytes()
                        ctype = "application/zip"
                    else:
                        self.send_response(404)
                        self.send_header("Content-Length", "0")
                        self.end_headers()
                        return
                    self.send_response(200)
                    self.send_header("Content-Type", ctype)
                    self.send_header("Content-Length", str(len(data)))
                    self.end_headers()
                    self.wfile.write(data)
                    return

                self.send_response(404)
                self.send_header("Content-Length", "0")
                self.end_headers()

            def do_POST(self) -> None:
                parsed = urllib.parse.urlparse(self.path)
                p = parsed.path
                hdrs = {k.lower(): v for k, v in self.headers.items()}
                clen = int(self.headers.get("Content-Length", "0") or "0")
                raw_body = self.rfile.read(clen).decode("utf-8", errors="replace") if clen > 0 else ""

                if p == "/api/subapi.php":
                    with parent._lock:
                        parent.search_calls.append(("shooter", raw_body, hdrs))
                    self._json(
                        200,
                        [
                            {
                                "Desc": "Mock Shooter Subtitle",
                                "Delay": 0,
                                "Files": [
                                    {"Ext": "ass", "Link": f"{parent.base_url}/dl/sub_utf8.ass"},
                                ],
                            }
                        ],
                    )
                    return

                self.send_response(404)
                self.send_header("Content-Length", "0")
                self.end_headers()

        self._srv = _QuietThreadingHTTPServer(("127.0.0.1", 0), SubHandler)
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


class MockBangumiServer:
    """Mock Bangumi v0 API server for anime scraping."""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self.requests: list[tuple[str, str]] = []
        self._srv: _QuietThreadingHTTPServer | None = None
        self._thr: threading.Thread | None = None

    @property
    def base_url(self) -> str:
        assert self._srv is not None
        return f"http://127.0.0.1:{self._srv.server_address[1]}"

    def __enter__(self) -> "MockBangumiServer":
        parent = self
        subject = {
            "id": 400602,
            "type": 2,
            "name": "葬送のフリーレン",
            "name_cn": "葬送的芙莉莲",
            "infobox": [{"key": "别名", "value": [{"v": "Sousou no Frieren"}]}],
            "summary": "勇者一行打倒魔王之后的奇幻物语。",
            "date": "2023-09-29",
            "eps": 28,
            "rating": {"score": 8.6, "total": 12000},
            "images": {"large": "https://example.invalid/frieren.jpg"},
            "tags": [{"name": "奇幻", "count": 500}],
        }

        class BgmHandler(_QuietHandler):
            def _json(self, status: int, obj: Any) -> None:
                body = json.dumps(obj, ensure_ascii=False).encode("utf-8")
                self.send_response(status)
                self.send_header("Content-Type", "application/json; charset=utf-8")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def do_GET(self) -> None:
                parsed = urllib.parse.urlparse(self.path)
                p = parsed.path
                with parent._lock:
                    parent.requests.append(("GET", p))
                if p.startswith("/v0/subjects/"):
                    self._json(200, subject)
                    return
                if p == "/v0/episodes":
                    eps = [
                        {
                            "id": 1200000 + i,
                            "sort": i,
                            "ep": i,
                            "name": f"第{i}話",
                            "name_cn": f"第{i}话",
                            "airdate": "2023-10-06",
                        }
                        for i in range(1, 5)
                    ]
                    self._json(200, {"data": eps, "total": len(eps), "limit": 100, "offset": 0})
                    return
                self._json(404, {"error": "not found"})

            def do_POST(self) -> None:
                length = int(self.headers.get("Content-Length", "0") or "0")
                if length > 0:
                    _ = self.rfile.read(length)
                p = urllib.parse.urlparse(self.path).path
                with parent._lock:
                    parent.requests.append(("POST", p))
                if p == "/v0/search/subjects":
                    self._json(200, {"data": [subject], "total": 1, "limit": 20, "offset": 0})
                    return
                self._json(404, {"error": "not found"})

        self._srv = _QuietThreadingHTTPServer(("127.0.0.1", 0), BgmHandler)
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


class MockCloudDriveServer:
    """Mock Cloud drives with QPS sliding-window telemetry, 115 tree scan, and PikPak/MEGA/Thunder stubs."""

    def __init__(
        self,
        *,
        qps_limit: float = 5.0,
        enforce_qps_limit: bool = False,
        tree_count: int = 1000,
        pan115_count: int | None = None,
        pan115_access_token: str | None = None,
        payload: bytes | None = None,
    ) -> None:
        self.qps_limit = qps_limit
        self.enforce_qps_limit = enforce_qps_limit
        self.tree_count = tree_count
        self.pan115_count = pan115_count
        self.pan115_access_token = pan115_access_token
        self.payload = payload or (b"CLOUD_DRIVE_MOCK_DATA_" * 1024)

        self._lock = threading.Lock()
        self.request_timestamps: list[float] = []
        self.requests: list[tuple[str, str, float]] = []
        self.tree_calls = 0
        self.list_calls = 0
        self.pan115_offsets: list[int] = []
        self.throttled_429_count = 0

        self._srv: _QuietThreadingHTTPServer | None = None
        self._thr: threading.Thread | None = None

    @property
    def base_url(self) -> str:
        assert self._srv is not None
        return f"http://127.0.0.1:{self._srv.server_address[1]}"

    def max_window_qps(self, window_sec: float = 1.0) -> float:
        with self._lock:
            ts = list(self.request_timestamps)
        if not ts:
            return 0.0
        best = 0
        left = 0
        for right, t_r in enumerate(ts):
            while t_r - ts[left] > window_sec:
                left += 1
            best = max(best, right - left + 1)
        return best / window_sec

    def min_interval_ms(self) -> float | None:
        with self._lock:
            ts = list(self.request_timestamps)
        if len(ts) < 2:
            return None
        return min((ts[i] - ts[i - 1]) * 1000.0 for i in range(1, len(ts)))

    def assert_qps_under(self, limit: float | None = None, window_sec: float = 1.0) -> None:
        cap = limit if limit is not None else self.qps_limit
        peak = self.max_window_qps(window_sec=window_sec)
        if peak > cap:
            raise AssertionError(
                f"Cloud Drive QPS exceeded limit: measured {peak:.2f} req/s > {cap:.2f} req/s "
                f"(total_requests={len(self.request_timestamps)})"
            )

    def __enter__(self) -> "MockCloudDriveServer":
        parent = self

        class CloudHandler(_QuietHandler):
            def _record_and_check_limit(self, path: str) -> bool:
                now = time.monotonic()
                with parent._lock:
                    parent.request_timestamps.append(now)
                    parent.requests.append((self.command, path, now))
                    if parent.enforce_qps_limit:
                        recent = [t for t in parent.request_timestamps if now - t <= 1.0]
                        if len(recent) > parent.qps_limit:
                            parent.throttled_429_count += 1
                            return True
                return False

            def _json(self, status: int, obj: Any, extra_headers: dict[str, str] | None = None) -> None:
                body = json.dumps(obj).encode("utf-8")
                self.send_response(status)
                self.send_header("Content-Type", "application/json; charset=utf-8")
                for k, v in (extra_headers or {}).items():
                    self.send_header(k, v)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def _handle_any(self) -> None:
                target = urllib.parse.urlparse(self.path)
                p = target.path
                if self._record_and_check_limit(p):
                    self._json(429, {"error": "rate_limited"}, {"Retry-After": "1"})
                    return

                if p == "/open/ufile/files" and parent.pan115_count is not None:
                    if parent.pan115_access_token is not None and self.headers.get("Authorization") != f"Bearer {parent.pan115_access_token}":
                        self._json(401, {"state": False})
                        return
                    query = urllib.parse.parse_qs(target.query)
                    offset = int(query["offset"][0])
                    limit = int(query["limit"][0])
                    with parent._lock:
                        parent.pan115_offsets.append(offset)
                    items = [
                        {"fid": str(i), "fn": f"Episode.{i:04d}.mkv", "fs": 104857600, "fc": 1}
                        for i in range(offset, min(offset + limit, parent.pan115_count))
                    ]
                    self._json(200, {"state": True, "data": items, "count": parent.pan115_count})
                    return

                if p in ("/open/ufile/tree", "/115/tree"):
                    with parent._lock:
                        parent.tree_calls += 1
                    items = [
                        {
                            "fid": f"f-{i:04d}",
                            "pid": f"d-{i // 50:02d}",
                            "n": f"Episode.{i:04d}.mkv",
                            "s": 104857600,
                            "fc": 1,
                        }
                        for i in range(parent.tree_count)
                    ]
                    self._json(200, {"state": True, "code": 0, "data": items, "count": len(items)})
                    return

                if p.endswith("/list") or p.endswith("/files"):
                    with parent._lock:
                        parent.list_calls += 1
                    self._json(
                        200,
                        {
                            "ok": True,
                            "files": [
                                {
                                    "id": "file-001",
                                    "name": "Cloud.Sample.2024.mp4",
                                    "size": len(parent.payload),
                                    "is_dir": False,
                                    "url": f"{parent.base_url}/dl/cloud_sample.mp4",
                                }
                            ],
                        },
                    )
                    return

                if p.startswith("/pikpak/") or p.startswith("/mega/") or p.startswith("/thunder/"):
                    provider = p.strip("/").split("/", 1)[0]
                    self._json(
                        200,
                        {
                            "provider": provider,
                            "ok": True,
                            "access_token": f"{provider}-ephemeral-token",
                            "download_url": f"{parent.base_url}/dl/{provider}_sample.mp4",
                            "files": [
                                {
                                    "id": f"{provider}-1",
                                    "name": f"{provider}_video.mp4",
                                    "size": len(parent.payload),
                                }
                            ],
                        },
                    )
                    return

                if p.startswith("/dl/"):
                    data = parent.payload
                    self.send_response(200)
                    self.send_header("Content-Type", "video/mp4")
                    self.send_header("Accept-Ranges", "bytes")
                    self.send_header("Content-Length", str(len(data)))
                    self.end_headers()
                    if self.command != "HEAD":
                        self.wfile.write(data)
                    return

                self._json(200, {"ok": True, "path": p})

            def do_GET(self) -> None:
                self._handle_any()

            def do_POST(self) -> None:
                clen = int(self.headers.get("Content-Length", "0") or "0")
                if clen > 0:
                    _ = self.rfile.read(clen)
                self._handle_any()

        self._srv = _QuietThreadingHTTPServer(("127.0.0.1", 0), CloudHandler)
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


class MockWebhookServer:
    """Async JSON POST webhook receiver with event wait and secret-leakage verification."""

    def __init__(self, forbidden_secrets: list[str] | None = None) -> None:
        self.forbidden_secrets = list(forbidden_secrets or [])
        self._cond = threading.Condition()
        self.events: list[dict[str, Any]] = []
        self._srv: _QuietThreadingHTTPServer | None = None
        self._thr: threading.Thread | None = None

    @property
    def url(self) -> str:
        assert self._srv is not None
        return f"http://127.0.0.1:{self._srv.server_address[1]}/webhook"

    def wait_for_events(self, count: int, timeout: float = 5.0) -> list[dict[str, Any]]:
        deadline = time.monotonic() + timeout
        with self._cond:
            while len(self.events) < count:
                rem = deadline - time.monotonic()
                if rem <= 0:
                    break
                self._cond.wait(timeout=rem)
            return list(self.events)

    def assert_no_secrets_in_payload(self, extra_secrets: list[str] | None = None) -> None:
        secrets = [s for s in (self.forbidden_secrets + list(extra_secrets or [])) if s]
        if not secrets:
            return
        with self._cond:
            ev_list = list(self.events)
        for ev in ev_list:
            blob = json.dumps(ev, ensure_ascii=False)
            for sec in secrets:
                if sec in blob:
                    raise AssertionError(f"Secret leaked in Webhook payload: {sec!r}")

    def __enter__(self) -> "MockWebhookServer":
        parent = self

        class WebhookHandler(_QuietHandler):
            def do_POST(self) -> None:
                clen = int(self.headers.get("Content-Length", "0") or "0")
                raw = self.rfile.read(clen).decode("utf-8", errors="replace") if clen > 0 else ""
                try:
                    body = json.loads(raw) if raw else {}
                except json.JSONDecodeError:
                    body = {"raw": raw}
                record = {
                    "path": self.path,
                    "headers": {k.lower(): v for k, v in self.headers.items()},
                    "body": body,
                    "raw_text": raw,
                    "received_at": time.monotonic(),
                }
                with parent._cond:
                    parent.events.append(record)
                    parent._cond.notify_all()
                resp = b'{"ok":true}'
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(resp)))
                self.end_headers()
                self.wfile.write(resp)

        self._srv = _QuietThreadingHTTPServer(("127.0.0.1", 0), WebhookHandler)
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
