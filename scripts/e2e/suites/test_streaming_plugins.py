"""E2E-M3 Suite: Streaming, Protocols, Cloud Drives, and PluginHost (F5, F6, F11-NetDL, F12, F14)."""

from __future__ import annotations

import base64
import hashlib
import hmac
import http.server
import json
import os
import plistlib
import shutil
import socket
import socketserver
import struct
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.parse
import uuid
from pathlib import Path
from typing import Any

from core.analyzers import query_sqlite_readonly
from core.cli_driver import (
    PluginHostClient,
    isolated_backend_source,
    launch_app_isolated,
    run_backend_cli,
)
from core.config import E2EConfig, e2e_case, get_config
from core.swift_probe import run_public_swift_probe
from fixtures.sample_factory import SampleFactory
from mocks.ecosystem_servers import (
    MockAListServer,
    MockCloudDriveServer,
    MockHTTPConnectProxy,
    MockSOCKS5Proxy,
)
from mocks.http_streaming import (
    MockMultiCDNHLSServer,
    MockOriginRedirectServer,
    MockStreamingRangeServer,
)
from mocks.media_servers import MockEmbyJellyfinServer, MockPlexServer
from mocks.sftp_server import MockSFTPServer
from suites.test_redlines import check_plaintext_secrets_in_files


# ---------------------------------------------------------------------------
# Local Helpers (stdlib-only)
# ---------------------------------------------------------------------------

def _sha256_hex(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def _swift_escape(text: str) -> str:
    return (
        text.replace("\\", "\\\\")
        .replace('"', '\\"')
        .replace("\n", "\\n")
        .replace("\r", "\\r")
        .replace("\t", "\\t")
    )


def _find_closed_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


def _generate_valid_mp4_bytes(cfg: E2EConfig, ws: Path, *, duration: float = 1.5) -> bytes:
    """Generate a real playable MP4 with video + silent audio for CLI/backend playback tests."""
    out = ws / "valid_stream.mp4"
    subprocess.run(
        [
            cfg.ffmpeg,
            "-v",
            "error",
            "-y",
            "-f",
            "lavfi",
            "-i",
            f"testsrc2=size=320x180:rate=24:duration={duration}",
            "-f",
            "lavfi",
            "-i",
            f"anullsrc=r=48000:cl=stereo:d={duration}",
            "-c:v",
            "libx264",
            "-preset",
            "ultrafast",
            "-pix_fmt",
            "yuv420p",
            "-c:a",
            "aac",
            "-movflags",
            "+faststart",
            str(out),
        ],
        check=True,
        capture_output=True,
    )
    return out.read_bytes()


def _generate_hls_ts_segments(
    cfg: E2EConfig,
    ws: Path,
    *,
    aes_key: bytes | None = None,
) -> dict[str, bytes]:
    """Generate real MPEG-TS segments via ffmpeg (optionally AES-128-CBC encrypted per RFC 8216)."""
    seg_dir = ws / f"hls_segs_{uuid.uuid4().hex[:6]}"
    seg_dir.mkdir(parents=True, exist_ok=True)
    playlist = seg_dir / "out.m3u8"
    subprocess.run(
        [
            cfg.ffmpeg,
            "-v",
            "error",
            "-y",
            "-f",
            "lavfi",
            "-i",
            "testsrc2=size=320x180:rate=24:duration=4.0",
            "-f",
            "lavfi",
            "-i",
            "sine=frequency=440:sample_rate=48000:duration=4.0",
            "-c:v",
            "libx264",
            "-preset",
            "ultrafast",
            "-pix_fmt",
            "yuv420p",
            "-g",
            "48",
            "-keyint_min",
            "48",
            "-c:a",
            "aac",
            "-f",
            "hls",
            "-hls_time",
            "2",
            "-hls_list_size",
            "0",
            "-hls_segment_filename",
            str(seg_dir / "seg_%03d.ts"),
            str(playlist),
        ],
        check=True,
        capture_output=True,
    )
    segments: dict[str, bytes] = {}
    ts_files = sorted(seg_dir.glob("seg_*.ts"))
    if not ts_files:
        raise RuntimeError("ffmpeg produced zero TS segments")
    for idx, ts_file in enumerate(ts_files):
        raw = ts_file.read_bytes()
        if aes_key is not None:
            iv_hex = f"{idx:032x}"
            enc = subprocess.run(
                [
                    cfg.openssl,
                    "enc",
                    "-aes-128-cbc",
                    "-e",
                    "-K",
                    aes_key.hex(),
                    "-iv",
                    iv_hex,
                ],
                input=raw,
                capture_output=True,
                check=True,
            )
            segments[ts_file.name] = enc.stdout
        else:
            segments[ts_file.name] = raw
    return segments


class _QuietHTTPServer(http.server.ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True

    def handle_error(self, request: Any, client_address: Any) -> None:
        _, exc, _ = sys.exc_info()
        if isinstance(exc, (ConnectionResetError, BrokenPipeError, OSError)):
            return
        super().handle_error(request, client_address)


class _EphemeralWebDAVServer:
    """Minimal WebDAV PROPFIND + GET server for black-box WebDAVSource & skipRemoteProbe tests."""

    def __init__(
        self,
        entries: list[dict[str, Any]],
        file_bodies: dict[str, bytes] | None = None,
        *,
        expected_auth: str | None = None,
        redirect_targets: dict[str, str] | None = None,
    ) -> None:
        self.entries = entries
        self.file_bodies = file_bodies or {}
        self.expected_auth = expected_auth
        self.redirect_targets = redirect_targets or {}
        self._lock = threading.Lock()
        self.requests: list[tuple[str, str, dict[str, str]]] = []
        self._srv: _QuietHTTPServer | None = None
        self._thr: threading.Thread | None = None

    @property
    def base_url(self) -> str:
        assert self._srv is not None
        return f"http://127.0.0.1:{self._srv.server_address[1]}/dav/"

    def __enter__(self) -> "_EphemeralWebDAVServer":
        parent = self

        class DAVHandler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
                return

            def _check_auth(self) -> bool:
                hdrs = {k.lower(): v for k, v in self.headers.items()}
                with parent._lock:
                    parent.requests.append((self.command, self.path, hdrs))
                if parent.expected_auth and hdrs.get("authorization") != parent.expected_auth:
                    self.send_response(401)
                    self.send_header("WWW-Authenticate", 'Basic realm="FreeFuseDAV"')
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return False
                return True

            def do_PROPFIND(self) -> None:  # noqa: N802
                if not self._check_auth():
                    return
                clen = int(self.headers.get("Content-Length", "0") or "0")
                if clen > 0:
                    _ = self.rfile.read(clen)
                req_path = urllib.parse.urlparse(self.path).path.rstrip("/")
                responses = [
                    f"<d:response><d:href>{req_path}/</d:href>"
                    "<d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype>"
                    "</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"
                ]
                for item in parent.entries:
                    name = item["name"]
                    size = item.get("size", 0)
                    href = f"{req_path}/{urllib.parse.quote(name)}"
                    responses.append(
                        f"<d:response><d:href>{href}</d:href>"
                        "<d:propstat><d:prop>"
                        "<d:resourcetype/>"
                        f"<d:getcontentlength>{size}</d:getcontentlength>"
                        "<d:getlastmodified>Wed, 25 Nov 2026 00:00:00 GMT</d:getlastmodified>"
                        "</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"
                    )
                xml_body = (
                    '<?xml version="1.0" encoding="utf-8"?>'
                    '<d:multistatus xmlns:d="DAV:">'
                    + "".join(responses)
                    + "</d:multistatus>"
                ).encode("utf-8")
                self.send_response(207)
                self.send_header("Content-Type", "application/xml; charset=utf-8")
                self.send_header("Content-Length", str(len(xml_body)))
                self.end_headers()
                self.wfile.write(xml_body)

            def do_GET(self) -> None:
                if not self._check_auth():
                    return
                p = urllib.parse.urlparse(self.path).path
                fname = urllib.parse.unquote(p.rsplit("/", 1)[-1])
                if fname in parent.redirect_targets:
                    self.send_response(302)
                    self.send_header("Location", parent.redirect_targets[fname])
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                body = parent.file_bodies.get(fname)
                if body is None:
                    self.send_response(404)
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                self.send_response(200)
                self.send_header("Content-Type", "application/octet-stream")
                self.send_header("Accept-Ranges", "bytes")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        self._srv = _QuietHTTPServer(("127.0.0.1", 0), DAVHandler)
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


class _FaultyHTTPServer:
    """Configurable HTTP server for 503 retries, 412/ETag changes, 403 link refresh, or 302 loops."""

    def __init__(self, handler_cls: type[http.server.BaseHTTPRequestHandler]) -> None:
        self._handler_cls = handler_cls
        self._srv: _QuietHTTPServer | None = None
        self._thr: threading.Thread | None = None

    @property
    def base_url(self) -> str:
        assert self._srv is not None
        return f"http://127.0.0.1:{self._srv.server_address[1]}"

    def __enter__(self) -> "_FaultyHTTPServer":
        self._srv = _QuietHTTPServer(("127.0.0.1", 0), self._handler_cls)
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


def _plist_contains_token(obj: Any, token: str) -> bool:
    """Recursively check whether a token appears in any plist key, string, or UTF-8 bytes payload."""
    if isinstance(obj, str):
        return token in obj
    if isinstance(obj, bytes):
        return token.encode("utf-8") in obj
    if isinstance(obj, dict):
        return any(
            _plist_contains_token(k, token) or _plist_contains_token(v, token)
            for k, v in obj.items()
        )
    if isinstance(obj, (list, tuple)):
        return any(_plist_contains_token(item, token) for item in obj)
    return False


# RFC 3526 Group 14 (2048-bit MODP) prime for stdlib password-auth SSH2/SFTP test server
_DH14_PRIME = int(
    "FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD1"
    "29024E088A67CC74020BBEA63B139B22514A08798E3404DD"
    "EF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245"
    "E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7ED"
    "EE386BFB5A899FA5AE9F24117C4B1FE649286651ECE45B3D"
    "C2007CB8A163BF0598DA48361C55D39A69163FA8FD24CF5F"
    "83655D23DCA3AD961C62F356208552BB9ED529077096966D"
    "670C354E4ABC9804F1746C08CA18217C32905E462E36CE3B"
    "E39E772C180E86039B2783A2EC07A28FB5C55DF06F4C52C9"
    "DE2BCBF6955817183995497CEA956AE515D2261898FA0510"
    "15728E5A8AACAA68FFFFFFFFFFFFFFFF",
    16,
)

_AES_SBOX = (
    0x63, 0x7C, 0x77, 0x7B, 0xF2, 0x6B, 0x6F, 0xC5, 0x30, 0x01, 0x67, 0x2B, 0xFE, 0xD7, 0xAB, 0x76,
    0xCA, 0x82, 0xC9, 0x7D, 0xFA, 0x59, 0x47, 0xF0, 0xAD, 0xD4, 0xA2, 0xAF, 0x9C, 0xA4, 0x72, 0xC0,
    0xB7, 0xFD, 0x93, 0x26, 0x36, 0x3F, 0xF7, 0xCC, 0x34, 0xA5, 0xE5, 0xF1, 0x71, 0xD8, 0x31, 0x15,
    0x04, 0xC7, 0x23, 0xC3, 0x18, 0x96, 0x05, 0x9A, 0x07, 0x12, 0x80, 0xE2, 0xEB, 0x27, 0xB2, 0x75,
    0x09, 0x83, 0x2C, 0x1A, 0x1B, 0x6E, 0x5A, 0xA0, 0x52, 0x3B, 0xD6, 0xB3, 0x29, 0xE3, 0x2F, 0x84,
    0x53, 0xD1, 0x00, 0xED, 0x20, 0xFC, 0xB1, 0x5B, 0x6A, 0xCB, 0xBE, 0x39, 0x4A, 0x4C, 0x58, 0xCF,
    0xD0, 0xEF, 0xAA, 0xFB, 0x43, 0x4D, 0x33, 0x85, 0x45, 0xF9, 0x02, 0x7F, 0x50, 0x3C, 0x9F, 0xA8,
    0x51, 0xA3, 0x40, 0x8F, 0x92, 0x9D, 0x38, 0xF5, 0xBC, 0xB6, 0xDA, 0x21, 0x10, 0xFF, 0xF3, 0xD2,
    0xCD, 0x0C, 0x13, 0xEC, 0x5F, 0x97, 0x44, 0x17, 0xC4, 0xA7, 0x7E, 0x3D, 0x64, 0x5D, 0x19, 0x73,
    0x60, 0x81, 0x4F, 0xDC, 0x22, 0x2A, 0x90, 0x88, 0x46, 0xEE, 0xB8, 0x14, 0xDE, 0x5E, 0x0B, 0xDB,
    0xE0, 0x32, 0x3A, 0x0A, 0x49, 0x06, 0x24, 0x5C, 0xC2, 0xD3, 0xAC, 0x62, 0x91, 0x95, 0xE4, 0x79,
    0xE7, 0xC8, 0x37, 0x6D, 0x8D, 0xD5, 0x4E, 0xA9, 0x6C, 0x56, 0xF4, 0xEA, 0x65, 0x7A, 0xAE, 0x08,
    0xBA, 0x78, 0x25, 0x2E, 0x1C, 0xA6, 0xB4, 0xC6, 0xE8, 0xDD, 0x74, 0x1F, 0x4B, 0xBD, 0x8B, 0x8A,
    0x70, 0x3E, 0xB5, 0x66, 0x48, 0x03, 0xF6, 0x0E, 0x61, 0x35, 0x57, 0xB9, 0x86, 0xC1, 0x1D, 0x9E,
    0xE1, 0xF8, 0x98, 0x11, 0x69, 0xD9, 0x8E, 0x94, 0x9B, 0x1E, 0x87, 0xE9, 0xCE, 0x55, 0x28, 0xDF,
    0x8C, 0xA1, 0x89, 0x0D, 0xBF, 0xE6, 0x42, 0x68, 0x41, 0x99, 0x2D, 0x0F, 0xB0, 0x54, 0xBB, 0x16,
)
_AES_RCON = (0x01, 0x02, 0x04, 0x08, 0x10, 0x20, 0x40, 0x80, 0x1B, 0x36)


class _PureAES128CTR:
    def __init__(self, key: bytes, iv: bytes) -> None:
        w = list(key[:16])
        for i in range(4, 44):
            t = w[(i - 1) * 4 : i * 4]
            if i % 4 == 0:
                t = [_AES_SBOX[t[1]] ^ _AES_RCON[i // 4 - 1], _AES_SBOX[t[2]], _AES_SBOX[t[3]], _AES_SBOX[t[0]]]
            w.extend(w[(i - 4) * 4 + j] ^ t[j] for j in range(4))
        self._rks = [w[r * 16 : (r + 1) * 16] for r in range(11)]
        self._ctr = int.from_bytes(iv[:16], "big")

    @staticmethod
    def _xtime(a: int) -> int:
        return ((a << 1) ^ 0x1B) & 0xFF if (a & 0x80) else (a << 1)

    def _encrypt_block(self, block: bytes) -> bytes:
        s = [block[i] ^ self._rks[0][i] for i in range(16)]
        for r in range(1, 11):
            s = [_AES_SBOX[b] for b in s]
            s = [s[0], s[5], s[10], s[15], s[4], s[9], s[14], s[3], s[8], s[13], s[2], s[7], s[12], s[1], s[6], s[11]]
            if r < 10:
                ns: list[int] = []
                for c in range(4):
                    a0, a1, a2, a3 = s[c * 4 : c * 4 + 4]
                    t = a0 ^ a1 ^ a2 ^ a3
                    ns.extend(
                        [
                            a0 ^ t ^ self._xtime(a0 ^ a1),
                            a1 ^ t ^ self._xtime(a1 ^ a2),
                            a2 ^ t ^ self._xtime(a2 ^ a3),
                            a3 ^ t ^ self._xtime(a3 ^ a0),
                        ]
                    )
                s = ns
            for i in range(16):
                s[i] ^= self._rks[r][i]
        return bytes(s)

    def crypt(self, data: bytes) -> bytes:
        out = bytearray(len(data))
        i = 0
        while i < len(data):
            ks = self._encrypt_block(self._ctr.to_bytes(16, "big"))
            self._ctr = (self._ctr + 1) & ((1 << 128) - 1)
            n = min(16, len(data) - i)
            for j in range(n):
                out[i + j] = data[i + j] ^ ks[j]
            i += n
        return bytes(out)


class _EphemeralPasswordSFTPServer:
    """Pure-stdlib SSH2 + SFTPv3 server supporting password authentication."""

    def __init__(self, files: dict[str, bytes], *, username: str = "sftpuser", password: str = "sftppass") -> None:
        self.files = dict(files)
        self.username = username
        self.password = password
        self.host = "127.0.0.1"
        self.port = 0
        self._lock = threading.Lock()
        self.auth_attempts: list[tuple[str, str]] = []
        self._tmp_dir: Path | None = None
        self._srv: socketserver.TCPServer | None = None
        self._thr: threading.Thread | None = None

    @staticmethod
    def _ssh_str(b: bytes) -> bytes:
        return struct.pack(">I", len(b)) + b

    @staticmethod
    def _ssh_mpint(n: int) -> bytes:
        if n == 0:
            return b"\x00\x00\x00\x00"
        b = n.to_bytes((n.bit_length() + 7) // 8, "big")
        if b[0] & 0x80:
            b = b"\x00" + b
        return struct.pack(">I", len(b)) + b

    @staticmethod
    def _read_ssh_str(buf: bytes, off: int) -> tuple[bytes, int]:
        ln = struct.unpack(">I", buf[off : off + 4])[0]
        return buf[off + 4 : off + 4 + ln], off + 4 + ln

    @staticmethod
    def _parse_der_rsa(pem_text: str) -> tuple[int, int, int]:
        b64 = "".join(ln.strip() for ln in pem_text.splitlines() if not ln.startswith("-----"))
        der = base64.b64decode(b64)
        pos = 1
        ln = der[pos]
        pos += 1
        if ln & 0x80:
            nb = ln & 0x7F
            ln = int.from_bytes(der[pos : pos + nb], "big")
            pos += nb
        seq = der[pos : pos + ln]
        vals: list[int] = []
        p = 0
        while p < len(seq):
            p += 1
            vln = seq[p]
            p += 1
            if vln & 0x80:
                nb = vln & 0x7F
                vln = int.from_bytes(seq[p : p + nb], "big")
                p += nb
            vals.append(int.from_bytes(seq[p : p + vln], "big"))
            p += vln
        return vals[1], vals[2], vals[3]

    @staticmethod
    def _rsa_sha256_sign(n: int, d: int, msg: bytes) -> bytes:
        k = (n.bit_length() + 7) // 8
        t = b"\x30\x31\x30\x0d\x06\x09\x60\x86\x48\x01\x65\x03\x04\x02\x01\x05\x00\x04\x20" + hashlib.sha256(msg).digest()
        em = b"\x00\x01" + (b"\xff" * (k - len(t) - 3)) + b"\x00" + t
        return pow(int.from_bytes(em, "big"), d, n).to_bytes(k, "big")

    def __enter__(self) -> "_EphemeralPasswordSFTPServer":
        cfg = get_config()
        cfg.ensure_dirs()
        tmp_dir = Path(tempfile.mkdtemp(prefix="ff_sftp_pw_", dir=str(cfg.e2e_build_dir / "tmp")))
        self._tmp_dir = tmp_dir
        key_path = tmp_dir / "host_rsa"
        subprocess.run(
            ["/usr/bin/ssh-keygen", "-t", "rsa", "-b", "2048", "-m", "PEM", "-N", "", "-f", str(key_path), "-q"],
            check=True,
        )
        n, e, d = self._parse_der_rsa(key_path.read_text(encoding="utf-8"))
        host_blob = self._ssh_str(b"ssh-rsa") + self._ssh_mpint(e) + self._ssh_mpint(n)
        self.host_key_fingerprint = "SHA256:" + base64.b64encode(hashlib.sha256(host_blob).digest()).decode().rstrip("=")
        parent = self

        class _QuietTCPServer(socketserver.ThreadingMixIn, socketserver.TCPServer):
            daemon_threads = True
            allow_reuse_address = True

            def handle_error(self, request: Any, client_address: Any) -> None:
                return

        class _PassSFTPHandler(socketserver.BaseRequestHandler):
            def handle(self) -> None:
                sock: socket.socket = self.request
                sock.settimeout(5.0)
                v_s = b"SSH-2.0-FreeFuseMockSFTP_1.0"
                sock.sendall(v_s + b"\r\n")
                buf = b""
                while b"\n" not in buf:
                    c = sock.recv(1024)
                    if not c:
                        return
                    buf += c
                line, buf = buf.split(b"\n", 1)
                v_c = line.rstrip(b"\r")
                in_seq = 0
                out_seq = 0
                in_cip: _PureAES128CTR | None = None
                out_cip: _PureAES128CTR | None = None
                in_mac = b""
                out_mac = b""

                def recv_exact(cnt: int) -> bytes:
                    nonlocal buf
                    while len(buf) < cnt:
                        chunk = sock.recv(4096)
                        if not chunk:
                            raise EOFError()
                        buf += chunk
                    res = buf[:cnt]
                    buf = buf[cnt:]
                    return res

                def recv_pkt() -> bytes:
                    nonlocal in_seq
                    first = recv_exact(16 if in_cip else 4)
                    if in_cip:
                        first = in_cip.crypt(first)
                        pkt_len = struct.unpack(">I", first[:4])[0]
                        raw = first + in_cip.crypt(recv_exact(4 + pkt_len - 16))
                        mac = recv_exact(32)
                        exp_mac = hmac.new(in_mac, struct.pack(">I", in_seq) + raw, hashlib.sha256).digest()
                        if not hmac.compare_digest(mac, exp_mac):
                            raise EOFError("bad mac")
                    else:
                        pkt_len = struct.unpack(">I", first)[0]
                        raw = first + recv_exact(pkt_len)
                    in_seq += 1
                    return raw[5 : 4 + pkt_len - raw[4]]

                def send_pkt(pl: bytes) -> None:
                    nonlocal out_seq
                    bs = 16 if out_cip else 8
                    pad_len = bs - ((5 + len(pl)) % bs)
                    if pad_len < 4:
                        pad_len += bs
                    raw = struct.pack(">IB", 1 + len(pl) + pad_len, pad_len) + pl + os.urandom(pad_len)
                    if out_cip:
                        mac = hmac.new(out_mac, struct.pack(">I", out_seq) + raw, hashlib.sha256).digest()
                        sock.sendall(out_cip.crypt(raw) + mac)
                    else:
                        sock.sendall(raw)
                    out_seq += 1

                try:
                    i_s = (
                        b"\x14"
                        + os.urandom(16)
                        + parent._ssh_str(b"diffie-hellman-group14-sha256")
                        + parent._ssh_str(b"rsa-sha2-256")
                        + parent._ssh_str(b"aes128-ctr") * 2
                        + parent._ssh_str(b"hmac-sha2-256") * 2
                        + parent._ssh_str(b"none") * 2
                        + parent._ssh_str(b"") * 2
                        + b"\x00\x00\x00\x00\x00"
                    )
                    send_pkt(i_s)
                    i_c = recv_pkt()
                    kexdh = recv_pkt()
                    e_bytes, _ = parent._read_ssh_str(kexdh, 1)
                    e_val = int.from_bytes(e_bytes, "big")
                    y = int.from_bytes(os.urandom(32), "big") | 1
                    f_mpint = parent._ssh_mpint(pow(2, y, _DH14_PRIME))
                    k_mpint = parent._ssh_mpint(pow(e_val, y, _DH14_PRIME))
                    h_in = (
                        parent._ssh_str(v_c)
                        + parent._ssh_str(v_s)
                        + parent._ssh_str(i_c)
                        + parent._ssh_str(i_s)
                        + parent._ssh_str(host_blob)
                        + parent._ssh_str(e_bytes)
                        + f_mpint
                        + k_mpint
                    )
                    h_digest = hashlib.sha256(h_in).digest()
                    sig = parent._ssh_str(b"rsa-sha2-256") + parent._ssh_str(
                        parent._rsa_sha256_sign(n, d, h_digest)
                    )
                    send_pkt(b"\x1f" + parent._ssh_str(host_blob) + f_mpint + parent._ssh_str(sig))
                    send_pkt(b"\x15")
                    if recv_pkt()[0] != 21:
                        return

                    def derive(ch: str, need: int) -> bytes:
                        out = hashlib.sha256(k_mpint + h_digest + ch.encode("ascii") + h_digest).digest()
                        while len(out) < need:
                            out += hashlib.sha256(k_mpint + h_digest + out).digest()
                        return out[:need]

                    in_cip = _PureAES128CTR(derive("C", 16), derive("A", 16))
                    out_cip = _PureAES128CTR(derive("D", 16), derive("B", 16))
                    in_mac = derive("E", 32)
                    out_mac = derive("F", 32)

                    sftp_buf = b""
                    dir_handles: dict[bytes, bool] = {}
                    file_handles: dict[bytes, bytes] = {}
                    next_h = 1
                    client_cid = 0
                    client_win = 1 << 20
                    client_max_pkt = 32768

                    while True:
                        pl = recv_pkt()
                        msg = pl[0]
                        if msg == 5:
                            svc, _ = parent._read_ssh_str(pl, 1)
                            send_pkt(b"\x06" + parent._ssh_str(svc))
                        elif msg == 50:
                            u, p = parent._read_ssh_str(pl, 1)
                            _, p = parent._read_ssh_str(pl, p)
                            meth, p = parent._read_ssh_str(pl, p)
                            if meth == b"password":
                                pw, _ = parent._read_ssh_str(pl, p + 1)
                                u_str = u.decode("utf-8", errors="replace")
                                pw_str = pw.decode("utf-8", errors="replace")
                                with parent._lock:
                                    parent.auth_attempts.append((u_str, pw_str))
                                if u_str == parent.username and pw_str == parent.password:
                                    send_pkt(b"\x34")
                                else:
                                    send_pkt(b"\x33" + parent._ssh_str(b"password") + b"\x00")
                            else:
                                send_pkt(b"\x33" + parent._ssh_str(b"password") + b"\x00")
                        elif msg == 90:
                            _, p = parent._read_ssh_str(pl, 1)
                            if len(pl) >= p + 12:
                                client_cid, client_init_win, client_max_pkt = struct.unpack(">III", pl[p : p + 12])
                            else:
                                client_cid = struct.unpack(">I", pl[p : p + 4])[0]
                                client_init_win = 1 << 20
                                client_max_pkt = 32768
                            if client_max_pkt <= 0:
                                client_max_pkt = 32768
                            client_win = client_init_win
                            send_pkt(struct.pack(">BIIII", 91, client_cid, 0, 4 << 20, 32768))
                        elif msg == 93:
                            if len(pl) >= 9:
                                _, win_add = struct.unpack(">II", pl[1:9])
                                client_win += win_add
                        elif msg == 98:
                            _, p = parent._read_ssh_str(pl, 5)
                            want_reply = bool(pl[p]) if p < len(pl) else True
                            if want_reply:
                                send_pkt(struct.pack(">BI", 99, client_cid))
                        elif msg == 94:
                            chunk, _ = parent._read_ssh_str(pl, 5)
                            sftp_buf += chunk
                            while len(sftp_buf) >= 4:
                                sln = struct.unpack(">I", sftp_buf[:4])[0]
                                if len(sftp_buf) < 4 + sln:
                                    break
                                sp = sftp_buf[4 : 4 + sln]
                                sftp_buf = sftp_buf[4 + sln :]
                                st = sp[0]

                                def send_sftp(body: bytes) -> None:
                                    nonlocal client_win
                                    frame = struct.pack(">I", len(body)) + body
                                    max_chunk = max(1024, min(client_max_pkt, 32768) - 16)
                                    if client_max_pkt < 1040:
                                        max_chunk = max(1, client_max_pkt - 16)
                                    for off in range(0, len(frame), max_chunk):
                                        piece = frame[off : off + max_chunk]
                                        send_pkt(
                                            struct.pack(">BI", 94, client_cid)
                                            + parent._ssh_str(piece)
                                        )
                                        client_win = max(0, client_win - len(piece))

                                if st == 1:
                                    send_sftp(struct.pack(">BI", 2, 3))
                                elif st == 16:
                                    rid = struct.unpack(">I", sp[1:5])[0]
                                    path, _ = parent._read_ssh_str(sp, 5)
                                    send_sftp(
                                        struct.pack(">BII", 104, rid, 1)
                                        + parent._ssh_str(path)
                                        + parent._ssh_str(path)
                                        + struct.pack(">I", 0)
                                    )
                                elif st == 8:
                                    rid = struct.unpack(">I", sp[1:5])[0]
                                    hid, _ = parent._read_ssh_str(sp, 5)
                                    send_sftp(struct.pack(">BIIQI", 105, rid, 5, len(file_handles[hid]), 0o100644))
                                elif st in (7, 17):
                                    rid = struct.unpack(">I", sp[1:5])[0]
                                    fpath, _ = parent._read_ssh_str(sp, 5)
                                    fname = fpath.decode("utf-8", errors="replace").lstrip("/")
                                    if fname in ("", "."):
                                        send_sftp(struct.pack(">BIII", 105, rid, 4, 0o40755))
                                    elif fname in parent.files:
                                        send_sftp(struct.pack(">BIIQI", 105, rid, 5, len(parent.files[fname]), 0o100644))
                                    else:
                                        send_sftp(
                                            struct.pack(">BII", 101, rid, 2)
                                            + parent._ssh_str(b"not found")
                                            + parent._ssh_str(b"en")
                                        )
                                elif st == 11:
                                    rid = struct.unpack(">I", sp[1:5])[0]
                                    hid = f"d{next_h}".encode("ascii")
                                    next_h += 1
                                    dir_handles[hid] = False
                                    send_sftp(struct.pack(">BI", 102, rid) + parent._ssh_str(hid))
                                elif st == 12:
                                    rid = struct.unpack(">I", sp[1:5])[0]
                                    hid, _ = parent._read_ssh_str(sp, 5)
                                    if not dir_handles.get(hid, True):
                                        dir_handles[hid] = True
                                        items_blob = bytearray()
                                        for fname, fdata in parent.files.items():
                                            nb = fname.encode("utf-8")
                                            items_blob.extend(
                                                parent._ssh_str(nb)
                                                + parent._ssh_str(nb)
                                                + struct.pack(">IQI", 5, len(fdata), 0o100644)
                                            )
                                        send_sftp(struct.pack(">BII", 104, rid, len(parent.files)) + bytes(items_blob))
                                    else:
                                        send_sftp(
                                            struct.pack(">BII", 101, rid, 1)
                                            + parent._ssh_str(b"eof")
                                            + parent._ssh_str(b"en")
                                        )
                                elif st == 3:
                                    rid = struct.unpack(">I", sp[1:5])[0]
                                    fpath, _ = parent._read_ssh_str(sp, 5)
                                    fname = fpath.decode("utf-8", errors="replace").lstrip("/")
                                    if fname not in parent.files:
                                        send_sftp(
                                            struct.pack(">BII", 101, rid, 2)
                                            + parent._ssh_str(b"not found")
                                            + parent._ssh_str(b"en")
                                        )
                                    else:
                                        hid = f"f{next_h}".encode("ascii")
                                        next_h += 1
                                        file_handles[hid] = parent.files[fname]
                                        send_sftp(struct.pack(">BI", 102, rid) + parent._ssh_str(hid))
                                elif st == 5:
                                    rid = struct.unpack(">I", sp[1:5])[0]
                                    hid, p2 = parent._read_ssh_str(sp, 5)
                                    off, rlen = struct.unpack(">QI", sp[p2 : p2 + 12])
                                    fdata = file_handles.get(hid, b"")
                                    slice_b = fdata[off : off + rlen]
                                    if slice_b:
                                        send_sftp(struct.pack(">BI", 103, rid) + parent._ssh_str(slice_b))
                                    else:
                                        send_sftp(
                                            struct.pack(">BII", 101, rid, 1)
                                            + parent._ssh_str(b"eof")
                                            + parent._ssh_str(b"en")
                                        )
                                elif st == 4:
                                    rid = struct.unpack(">I", sp[1:5])[0]
                                    hid, _ = parent._read_ssh_str(sp, 5)
                                    dir_handles.pop(hid, None)
                                    file_handles.pop(hid, None)
                                    send_sftp(
                                        struct.pack(">BII", 101, rid, 0)
                                        + parent._ssh_str(b"ok")
                                        + parent._ssh_str(b"en")
                                    )
                                elif st == 8:
                                    rid = struct.unpack(">I", sp[1:5])[0]
                                    hid, _ = parent._read_ssh_str(sp, 5)
                                    fdata = file_handles.get(hid, b"")
                                    send_sftp(struct.pack(">BIIQI", 105, rid, 5, len(fdata), 0o100644))
                        elif msg in (96, 97, 1):
                            break
                except (EOFError, TimeoutError, OSError):
                    return

        self._srv = _QuietTCPServer((self.host, 0), _PassSFTPHandler)
        self.port = int(self._srv.server_address[1])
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
            self._srv = None
        if self._thr is not None:
            self._thr.join(timeout=2.0)
            self._thr = None
        if self._tmp_dir is not None:
            shutil.rmtree(self._tmp_dir, ignore_errors=True)
            self._tmp_dir = None


# ===========================================================================
# F5: P0-2 Emby/Jellyfin/WebDAV 302 Cross-Origin Redirect + .strm Support
# ===========================================================================

class TestF5CrossOriginAndSTRM(unittest.TestCase):
    cfg: E2EConfig
    factory: SampleFactory

    @classmethod
    def setUpClass(cls) -> None:
        cls.cfg = get_config()
        cls.factory = SampleFactory(cls.cfg)

    def _assert_probe(self, name: str, source: str, *, timeout: int = 30) -> str:
        res = run_public_swift_probe(name, source, timeout=timeout, config=self.cfg)
        self.assertTrue(res.compiled, msg=f"[{name}] compile failed:\n{res.compile_error}")
        self.assertEqual(
            res.returncode,
            0,
            msg=f"[{name}] rc={res.returncode}\nstdout={res.stdout}\nstderr={res.stderr}",
        )
        return res.stdout

    @e2e_case(tier="1", feature="F5", case_id="F5-T1-01", scope="non-av")
    def test_f5_t1_01_http_source_cross_origin_302_strips_all_6_auth_headers(self) -> None:
        payload = bytes((i % 241 for i in range(128 * 1024)))
        expected_sha = _sha256_hex(payload)
        token = "sec-tok-f5-01"
        with MockOriginRedirectServer(payload, use_tls=False, expected_token=token) as srv:
            swift_src = f"""
import Foundation
import FuseCore
import CryptoKit

@main struct Probe {{
    static func main() throws {{
        let headers: [String: String] = [
            "Authorization": "Bearer {token}",
            "Cookie": "sid={token}",
            "X-Emby-Token": "{token}",
            "X-Emby-Authorization": "MediaBrowser Token=\\"{token}\\"",
            "X-Plex-Token": "{token}",
            "X-ZSpace-Token": "{token}",
            "Referer": "https://origin-a.local/library"
        ]
        let src = try HTTPSource(
            url: URL(string: "{_swift_escape(srv.stream_url('movie.mp4'))}")!,
            headers: headers,
            allowCrossOriginRedirects: true
        )
        guard src.size == Int64({len(payload)}) else {{ fatalError("unexpected size: \\(String(describing: src.size))") }}
        var collected = Data()
        while collected.count < {len(payload)} {{
            let chunk = try src.read(at: Int64(collected.count), count: 32768)
            if chunk.isEmpty {{ break }}
            collected.append(chunk)
        }}
        let digest = SHA256.hash(data: collected).map {{ String(format: "%02x", $0) }}.joined()
        guard digest == "{expected_sha}" else {{ fatalError("sha mismatch: \\(digest)") }}
        print("OK")
    }}
}}
"""
            self._assert_probe("f5_t1_01", swift_src)
            self.assertGreater(len(srv.origin_a_requests), 0)
            self.assertGreater(len(srv.origin_b_requests), 0)
            srv.assert_no_auth_leakage()
            # Non-auth Referer should be preserved across CDN redirect
            self.assertTrue(
                any(h.get("referer") == "https://origin-a.local/library" for _, _, h in srv.origin_b_requests),
                msg=f"Expected Referer preserved on Origin B: {srv.origin_b_requests}",
            )

    @e2e_case(tier="1", feature="F5", case_id="F5-T1-02", scope="non-av")
    def test_f5_t1_02_webdav_source_302_and_strm_playable_contract(self) -> None:
        payload = bytes((i % 233 for i in range(64 * 1024)))
        expected_sha = _sha256_hex(payload)
        basic_cred = base64.b64encode(b"davuser:davpass").decode("ascii")
        expected_auth = f"Basic {basic_cred}"

        with MockOriginRedirectServer(payload, use_tls=False, require_auth_on_origin_a=False) as redir:
            strm_body = (
                "#EXTVLCOPT:http-user-agent=VLC-Fallback/1.0\n"
                f"{redir.stream_url('dav_movie.mp4')}|User-Agent=KodiDAV%2F2.0\n"
            ).encode("utf-8")
            entries = [
                {"name": "Redirect.Movie.mp4", "size": len(payload)},
                {"name": "Remote.Link.strm", "size": len(strm_body)},
            ]
            with _EphemeralWebDAVServer(
                entries,
                file_bodies={"Remote.Link.strm": strm_body},
                expected_auth=expected_auth,
                redirect_targets={"Redirect.Movie.mp4": redir.stream_url("dav_direct.mp4")},
            ) as dav:
                swift_src = f"""
import Foundation
import MediaSources
import FuseCore
import CryptoKit

@main struct Probe {{
    static func main() async throws {{
        let src = WebDAVSource(
            baseURL: URL(string: "{_swift_escape(dav.base_url)}")!,
            username: "davuser",
            password: "davpass",
            authScheme: .basic
        )
        let listed = try await src.list(path: "/")
        guard let mp4Entry = listed.first(where: {{ $0.name == "Redirect.Movie.mp4" }}),
              let strmEntry = listed.first(where: {{ $0.name == "Remote.Link.strm" }}) else {{
            fatalError("Missing expected WebDAV entries")
        }}
        let pMP4 = try await src.playable(for: mp4Entry)
        let pSTRM = try await src.playable(for: strmEntry)
        guard pMP4.allowsCrossOriginRedirects, pSTRM.allowsCrossOriginRedirects else {{
            fatalError("WebDAVSource must allow cross-origin redirects")
        }}
        guard pSTRM.headers["User-Agent"] == "KodiDAV/2.0" else {{
            fatalError("Unexpected STRM User-Agent: \\(pSTRM.headers)")
        }}
        let httpSrc = try HTTPSource(url: pMP4.url, headers: pMP4.headers, allowCrossOriginRedirects: pMP4.allowsCrossOriginRedirects)
        let data = try httpSrc.read(at: 0, count: {len(payload)})
        let digest = SHA256.hash(data: data).map {{ String(format: "%02x", $0) }}.joined()
        guard digest == "{expected_sha}" else {{ fatalError("sha mismatch: \\(digest)") }}
        print("OK")
    }}
}}
"""
                self._assert_probe("f5_t1_02", swift_src)
                redir.assert_no_auth_leakage()
                self.assertGreater(len(redir.origin_b_requests), 0)

    @e2e_case(tier="1", feature="F5", case_id="F5-T1-03", scope="av-gui")
    def test_f5_t1_03_jellyfin_stream_302_cross_origin_no_token_leak(self) -> None:
        with self.cfg.temp_workspace(prefix="f5_t1_03_") as ws:
            mp4_bytes = _generate_valid_mp4_bytes(self.cfg, ws, duration=1.5)
            with MockOriginRedirectServer(
                mp4_bytes, use_tls=False, require_auth_on_origin_a=False
            ) as redir:
                with MockEmbyJellyfinServer(
                    flavor="jellyfin",
                    username="ffuser",
                    password="ffpassword",
                    redirect_target_url=redir.stream_url("jellyfin_direct.mp4"),
                    media_payload=mp4_bytes,
                ) as jf:
                    data_dir = ws / "data"
                    with isolated_backend_source(
                        data_dir,
                        [
                            "add-jellyfin",
                            jf.base_url,
                            "--user",
                            "ffuser",
                            "--password-env",
                            "FF_E2E_JF_PWD",
                        ],
                        secret_env={"FF_E2E_JF_PWD": "ffpassword"},
                        offline=True,
                        config=self.cfg,
                    ) as (src_id, add_res):
                        self.assertTrue(add_res.ok, msg=add_res.stdout + add_res.stderr)
                        self.assertIsNotNone(src_id)
                        play_res = run_backend_cli(
                            ["play-server", src_id, "item-movie-1", "--duration", "0.6", "--mute"],
                            data_dir=data_dir,
                            offline=True,
                            config=self.cfg,
                        )
                        self.assertTrue(
                            play_res.ok,
                            msg=f"play-server failed: stdout={play_res.stdout}\nstderr={play_res.stderr}",
                        )
                        self.assertIsInstance(play_res.json_data, dict)
                        self.assertFalse(
                            str(play_res.json_data.get("state", "")).startswith("failed"),
                            msg=f"Unexpected failed state: {play_res.json_data}",
                        )
                    self.assertGreater(len(redir.origin_b_requests), 0)
                    redir.assert_no_auth_leakage()

    @e2e_case(tier="1", feature="F5", case_id="F5-T1-04", scope="non-av")
    def test_f5_t1_04_strm_scan_deferred_probe_zero_target_hits(self) -> None:
        with self.cfg.temp_workspace(prefix="f5_t1_04_") as ws:
            mp4_bytes = _generate_valid_mp4_bytes(self.cfg, ws, duration=1.0)
            with MockStreamingRangeServer(mp4_bytes) as range_srv:
                media_dir = ws / "media"
                self.factory.strm_and_anime_and_nfo(
                    target_dir=media_dir,
                    strm_target_url=range_srv.strm_target_url("anti_risk_target.mp4"),
                )
                data_dir = ws / "data"
                with isolated_backend_source(
                    data_dir,
                    ["add-local", str(media_dir), "--name", "STRM-Local"],
                    offline=True,
                    config=self.cfg,
                ) as (src_id, add_res):
                    self.assertTrue(add_res.ok)
                    self.assertIsNotNone(src_id)
                    scan_res = run_backend_cli(
                        ["scan", src_id],
                        data_dir=data_dir,
                        offline=True,
                        config=self.cfg,
                    )
                    self.assertTrue(scan_res.ok, msg=scan_res.stdout + scan_res.stderr)

                    db_path = data_dir / "Library.sqlite"
                    rows = query_sqlite_readonly(
                        db_path,
                        "SELECT fileName, probeState, probedAt FROM media_file WHERE fileName LIKE '%.strm'",
                    )
                    self.assertEqual(len(rows), 1, msg=f"Expected 1 .strm row, got {rows}")
                    self.assertEqual(rows[0]["probeState"], "deferred")
                    self.assertIsNone(rows[0]["probedAt"])
                    self.assertEqual(
                        range_srv.strm_target_probe_count,
                        0,
                        msg="Scan MUST NOT probe .strm target URL",
                    )

    @e2e_case(tier="1", feature="F5", case_id="F5-T1-05", scope="av-gui")
    def test_f5_t1_05_strm_playback_resolves_target_and_sends_custom_headers(self) -> None:
        with self.cfg.temp_workspace(prefix="f5_t1_05_") as ws:
            mp4_bytes = _generate_valid_mp4_bytes(self.cfg, ws, duration=1.5)
            with MockStreamingRangeServer(mp4_bytes) as range_srv:
                media_dir = ws / "media"
                media_dir.mkdir(parents=True, exist_ok=True)
                target_url = range_srv.strm_target_url("playable_strm.mp4")
                strm_path = media_dir / "Direct.Play.Movie.2024.strm"
                strm_path.write_text(
                    "#EXTVLCOPT:http-user-agent=FreeFuseSTRM/2.0\n"
                    f"{target_url}|Referer=https%3A%2F%2Fstrm.example%2Fplay\n",
                    encoding="utf-8",
                )
                data_dir = ws / "data"
                with isolated_backend_source(
                    data_dir,
                    ["add-local", str(media_dir)],
                    offline=True,
                    config=self.cfg,
                ) as (src_id, add_res):
                    self.assertTrue(add_res.ok)
                    self.assertIsNotNone(src_id)
                    scan_res = run_backend_cli(["scan", src_id], data_dir=data_dir, offline=True, config=self.cfg)
                    self.assertTrue(scan_res.ok)
                    self.assertEqual(range_srv.strm_target_probe_count, 0)

                    movies_res = run_backend_cli(["movies"], data_dir=data_dir, offline=True, config=self.cfg)
                    self.assertTrue(movies_res.ok)
                    self.assertTrue(movies_res.json_data, msg=f"No movies indexed: {movies_res.stdout}")
                    movie_id = str(movies_res.json_data[0]["id"])

                    play_res = run_backend_cli(
                        ["play", "movie", movie_id, "--duration", "0.6", "--mute"],
                        data_dir=data_dir,
                        offline=True,
                        config=self.cfg,
                    )
                    self.assertTrue(play_res.ok, msg=play_res.stdout + play_res.stderr)
                    self.assertGreater(range_srv.strm_target_probe_count, 0)
                    self.assertTrue(
                        any(
                            h.get("user-agent") == "FreeFuseSTRM/2.0"
                            and h.get("referer") == "https://strm.example/play"
                            for _, _, h in range_srv.strm_target_requests
                        ),
                        msg=f"Expected EXTVLCOPT + Kodi headers in {range_srv.strm_target_requests}",
                    )

    @e2e_case(tier="1", feature="F5", case_id="F5-T1-06", scope="non-av")
    def test_f5_t1_06_strm_parser_bom_utf16_kodi_precedence_and_encoding(self) -> None:
        swift_src = """
import Foundation
import MediaSources

@main struct Probe {
    static func main() throws {
        // 1) UTF-8 BOM + EXTVLCOPT + Kodi pipe precedence + CJK spaces + %2B preservation
        let text = "\\u{FEFF}#EXTVLCOPT:http-user-agent=OldUA\\n#EXTVLCOPT:http-cookie=a=1\\nhttps://cdn.example.com/电影 2024/a+b%2Bc.mp4|User-Agent=NewUA&Referer=https%3A%2F%2Fref.example%2F\\n"
        let t1 = try STRMParser.parse(text: text)
        guard t1.allowsCrossOriginRedirects else { fatalError("allowsCrossOriginRedirects must be true") }
        guard t1.headers["User-Agent"] == "NewUA" else { fatalError("Pipe must override EXTVLCOPT: \\(t1.headers)") }
        guard t1.headers["Cookie"] == "a=1" else { fatalError("Cookie missing: \\(t1.headers)") }
        guard t1.headers["Referer"] == "https://ref.example/" else { fatalError("Referer mismatch: \\(t1.headers)") }
        guard t1.url.absoluteString.contains("a+b%2Bc.mp4"),
              t1.url.absoluteString.contains("%202024/") else {
            fatalError("URL encoding broken: \\(t1.url.absoluteString)")
        }

        // 2) UTF-16 LE BOM
        let utf16Data = "https://cdn.example.com/utf16/video.mkv\\n".data(using: .utf16LittleEndian)!
        var bomData = Data([0xFF, 0xFE])
        bomData.append(utf16Data)
        let t2 = try STRMParser.parse(data: bomData)
        guard t2.url.absoluteString == "https://cdn.example.com/utf16/video.mkv" else {
            fatalError("UTF-16 URL mismatch: \\(t2.url)")
        }
        print("OK")
    }
}
"""
        self._assert_probe("f5_t1_06", swift_src)

    @e2e_case(tier="1", feature="F5", case_id="F5-T1-07", scope="av-gui")
    def test_f5_t1_07_emby_stream_302_cross_origin_no_token_leak(self) -> None:
        with self.cfg.temp_workspace(prefix="f5_t1_07_") as ws:
            mp4_bytes = _generate_valid_mp4_bytes(self.cfg, ws, duration=1.5)
            with MockOriginRedirectServer(
                mp4_bytes, use_tls=False, require_auth_on_origin_a=False
            ) as redir:
                with MockEmbyJellyfinServer(
                    flavor="emby",
                    username="ffuser",
                    password="ffpassword",
                    redirect_target_url=redir.stream_url("emby_direct.mp4"),
                    media_payload=mp4_bytes,
                ) as emby:
                    data_dir = ws / "data"
                    with isolated_backend_source(
                        data_dir,
                        [
                            "add-emby",
                            emby.base_url,
                            "--user",
                            "ffuser",
                            "--password-env",
                            "FF_E2E_EMBY_PWD",
                        ],
                        secret_env={"FF_E2E_EMBY_PWD": "ffpassword"},
                        offline=True,
                        config=self.cfg,
                    ) as (src_id, add_res):
                        self.assertTrue(add_res.ok, msg=add_res.stdout + add_res.stderr)
                        self.assertIsNotNone(src_id)
                        play_res = run_backend_cli(
                            ["play-server", src_id, "item-movie-1", "--duration", "0.6", "--mute"],
                            data_dir=data_dir,
                            offline=True,
                            config=self.cfg,
                        )
                        self.assertTrue(
                            play_res.ok,
                            msg=f"Emby play-server failed: stdout={play_res.stdout}\nstderr={play_res.stderr}",
                        )
                        self.assertIsInstance(play_res.json_data, dict)
                        self.assertFalse(
                            str(play_res.json_data.get("state", "")).startswith("failed"),
                            msg=f"Unexpected failed state: {play_res.json_data}",
                        )
                    self.assertGreater(len(redir.origin_b_requests), 0)
                    redir.assert_no_auth_leakage()

    @e2e_case(tier="1", feature="F5", case_id="F5-T1-08", scope="av-gui")
    def test_f5_t1_08_webdav_strm_scan_deferred_probe_and_playback(self) -> None:
        with self.cfg.temp_workspace(prefix="f5_t1_08_") as ws:
            mp4_bytes = _generate_valid_mp4_bytes(self.cfg, ws, duration=1.5)
            with MockStreamingRangeServer(mp4_bytes) as range_srv:
                strm_body = (
                    "#EXTVLCOPT:http-user-agent=FreeFuseDAVSTRM/1.0\n"
                    f"{range_srv.strm_target_url('webdav_strm.mp4')}\n"
                ).encode("utf-8")
                with _EphemeralWebDAVServer(
                    [{"name": "WebDAV.Movie.2024.strm", "size": len(strm_body)}],
                    file_bodies={"WebDAV.Movie.2024.strm": strm_body},
                ) as dav:
                    data_dir = ws / "data"
                    swift_scan = f"""
import Foundation
import FreeFuseBackend
import MediaSources
import MediaLibrary
import GRDB

@main struct Probe {{
    static func main() async throws {{
        let dir = URL(fileURLWithPath: "{_swift_escape(str(data_dir))}")
        let backend = try FreeFuseBackend(configuration: BackendConfiguration(
            dataDirectory: dir,
            cacheDirectory: dir.appendingPathComponent("cache"),
            onlineMetadata: false
        ))
        let cfg = SourceConfiguration.webdav(URL(string: "{_swift_escape(dav.base_url)}")!, username: nil, auth: .none, name: "DAV-STRM")
        let cid = try await backend.addSource(cfg)
        _ = try await backend.scan(connectionID: cid)
        let row = try await backend.database.reader.read {{ db in
            try Row.fetchOne(db, sql: "SELECT probeState, probedAt FROM media_file WHERE fileName = 'WebDAV.Movie.2024.strm'")
        }}
        guard let row else {{ fatalError("WebDAV.Movie.2024.strm not indexed in media_file") }}
        let state: String = row["probeState"]
        let probedAt: Date? = row["probedAt"]
        guard state == "deferred", probedAt == nil else {{
            fatalError("Expected deferred probe for WebDAV .strm, got state=\\(state) probedAt=\\(String(describing: probedAt))")
        }}
        let movies = try await backend.store.movies()
        guard let movie = movies.first else {{ fatalError("Expected indexed movie for WebDAV .strm") }}
        print("MOVIE_ID=\\(movie.id)")
    }}
}}
"""
                    scan_out = self._assert_probe("f5_t1_08_scan", swift_scan)
                    dav_gets_during_scan = [r for r in dav.requests if r[0] == "GET"]
                    self.assertEqual(
                        dav_gets_during_scan,
                        [],
                        msg=f"WebDAV .strm scan must not GET .strm file: {dav_gets_during_scan}",
                    )
                    self.assertEqual(
                        range_srv.strm_target_probe_count,
                        0,
                        msg="WebDAV .strm scan must not probe target URL",
                    )

                    movie_id = ""
                    for ln in scan_out.splitlines():
                        if ln.startswith("MOVIE_ID="):
                            movie_id = ln.split("=", 1)[1].strip()
                    self.assertTrue(movie_id.isdigit(), msg=f"Missing MOVIE_ID in output: {scan_out}")

                    play_res = run_backend_cli(
                        ["play", "movie", movie_id, "--duration", "0.6", "--mute"],
                        data_dir=data_dir,
                        offline=True,
                        config=self.cfg,
                    )
                    self.assertTrue(play_res.ok, msg=play_res.stdout + play_res.stderr)
                    self.assertTrue(
                        any(m == "GET" and p.endswith("WebDAV.Movie.2024.strm") for m, p, _ in dav.requests),
                        msg=f"Expected WebDAV GET for .strm during playback: {dav.requests}",
                    )
                    self.assertGreater(range_srv.strm_target_probe_count, 0)

    @e2e_case(tier="2", feature="F5", case_id="F5-T2-01", scope="non-av")
    def test_f5_t2_01_https_to_http_downgrade_blocked_at_redirect_and_socket(self) -> None:
        payload = b"SHOULD_NOT_REACH_PLAINTEXT_ORIGIN_B" * 64
        with MockOriginRedirectServer(payload, use_tls=False, require_auth_on_origin_a=False) as plain_b:
            swift_src = f"""
import Foundation
import MediaSources
import FuseCore

final class DowngradeStubProtocol: URLProtocol {{
    override class func canInit(with request: URLRequest) -> Bool {{
        request.url?.host == "origin-a.invalid"
    }}
    override class func canonicalRequest(for request: URLRequest) -> URLRequest {{ request }}
    override func startLoading() {{
        let url = request.url!
        let resp = HTTPURLResponse(
            url: url,
            statusCode: 302,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": "{_swift_escape(plain_b.origin_b_url)}/cdn/blocked.mp4"]
        )!
        client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: URL(string: "{_swift_escape(plain_b.origin_b_url)}/cdn/blocked.mp4")!), redirectResponse: resp)
        client?.urlProtocolDidFinishLoading(self)
    }}
    override func stopLoading() {{}}
}}

@main struct Probe {{
    static func main() {{
        let httpsOrigin = URL(string: "https://origin-a.invalid/stream/v.mp4")!
        let httpTarget = URL(string: "{_swift_escape(plain_b.origin_b_url)}/cdn/blocked.mp4")!
        guard HTTPHeaderSanitizer.validatedRedirect(
            origin: httpsOrigin,
            previousHop: httpsOrigin,
            newRequest: URLRequest(url: httpTarget),
            allowCrossOrigin: true
        ) == nil else {{
            fatalError("HTTPHeaderSanitizer must block HTTPS->HTTP downgrade")
        }}
        do {{
            _ = try ServerStreamURL.resolve(httpTarget.absoluteString, base: httpsOrigin, allowCrossOrigin: true)
            fatalError("ServerStreamURL must block HTTPS->HTTP downgrade")
        }} catch {{}}

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [DowngradeStubProtocol.self]
        do {{
            _ = try HTTPSource(url: httpsOrigin, configuration: cfg, allowCrossOriginRedirects: true)
            fatalError("HTTPSource must reject HTTPS->HTTP 302 downgrade")
        }} catch let err as HTTPSourceError {{
            guard case .status(302) = err else {{ fatalError("Unexpected HTTPSourceError: \\(err)") }}
        }} catch {{
            fatalError("Unexpected error: \\(error)")
        }}
        print("OK")
    }}
}}
"""
            self._assert_probe("f5_t2_01", swift_src)
            self.assertEqual(
                len(plain_b.origin_b_requests),
                0,
                msg=f"Plaintext Origin B MUST receive 0 requests on HTTPS->HTTP downgrade: {plain_b.origin_b_requests}",
            )

    @e2e_case(tier="2", feature="F5", case_id="F5-T2-02", scope="non-av")
    def test_f5_t2_02_cross_origin_redirect_rejected_when_disabled_by_default(self) -> None:
        with MockOriginRedirectServer(use_tls=False, require_auth_on_origin_a=False) as srv:
            swift_src = f"""
import Foundation
import FuseCore

@main struct Probe {{
    static func main() {{
        do {{
            _ = try HTTPSource(url: URL(string: "{_swift_escape(srv.stream_url('default.mp4'))}")!)
            fatalError("HTTPSource with default allowCrossOriginRedirects=false must reject 302")
        }} catch let err as HTTPSourceError {{
            guard case .status(302) = err else {{ fatalError("Expected .status(302), got \\(err)") }}
        }} catch {{
            fatalError("Unexpected error: \\(error)")
        }}
        print("OK")
    }}
}}
"""
            self._assert_probe("f5_t2_02", swift_src)
            self.assertEqual(len(srv.origin_b_requests), 0)

    @e2e_case(tier="2", feature="F5", case_id="F5-T2-03", scope="non-av")
    def test_f5_t2_03_strm_parser_rejects_malicious_and_oversized_inputs(self) -> None:
        swift_src = """
import Foundation
import MediaSources

@main struct Probe {
    static func expectFail(_ label: String, _ block: () throws -> STRMTarget) {
        do {
            _ = try block()
            fatalError("Expected STRMError for \\(label)")
        } catch is STRMError {
            // expected
        } catch {
            fatalError("Unexpected non-STRMError for \\(label): \\(error)")
        }
    }

    static func main() {
        expectFail("file scheme") { try STRMParser.parse(text: "file:///etc/passwd") }
        expectFail("smb scheme") { try STRMParser.parse(text: "smb://127.0.0.1/share/a.mp4") }
        expectFail("javascript scheme") { try STRMParser.parse(text: "javascript:alert(1)") }
        expectFail("relative path") { try STRMParser.parse(text: "movies/episode01.mp4") }
        expectFail("embedded user:pass") { try STRMParser.parse(text: "https://user:pass@cdn.example.com/v.mp4") }
        expectFail("header CRLF injection") {
            try STRMParser.parse(text: "https://cdn.example.com/v.mp4|User-Agent=ok%0d%0aX-Injected%3A%201")
        }
        expectFail("null byte") { try STRMParser.parse(text: "https://cdn.example.com/v.mp4\\0evil") }
        expectFail("empty") { try STRMParser.parse(text: "   \\n#EXTVLCOPT:http-user-agent=x\\n  ") }
        expectFail("invalid UTF-8") { try STRMParser.parse(data: Data([0xFF, 0xFE, 0x00])) }

        // > 1 MiB payload
        var huge = Data("https://cdn.example.com/".utf8)
        huge.append(Data(repeating: UInt8(ascii: "a"), count: (1 << 20) + 16))
        expectFail("> 1 MiB") { try STRMParser.parse(data: huge) }
        print("OK")
    }
}
"""
        self._assert_probe("f5_t2_03", swift_src)

    @e2e_case(tier="2", feature="F5", case_id="F5-T2-04", scope="av-gui")
    def test_f5_t2_04_strm_circular_and_self_referential_loop_bounded(self) -> None:
        with self.cfg.temp_workspace(prefix="f5_t2_04_") as ws:
            hits_lock = threading.Lock()
            hits = 0

            class LoopSTRMHandler(http.server.BaseHTTPRequestHandler):
                def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
                    return

                def do_GET(self) -> None:
                    nonlocal hits
                    with hits_lock:
                        hits += 1
                    host = self.headers.get("Host", "127.0.0.1")
                    if self.path.endswith("/self.strm"):
                        body = f"http://{host}/self.strm\n".encode("utf-8")
                    elif self.path.endswith("/a.strm"):
                        body = f"http://{host}/b.strm\n".encode("utf-8")
                    else:
                        body = f"http://{host}/a.strm\n".encode("utf-8")
                    self.send_response(200)
                    self.send_header("Content-Type", "text/plain")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)

            with _FaultyHTTPServer(LoopSTRMHandler) as loop_srv:
                media_dir = ws / "media"
                media_dir.mkdir(parents=True, exist_ok=True)
                (media_dir / "Self.Loop.2024.strm").write_text(
                    f"{loop_srv.base_url}/self.strm\n",
                    encoding="utf-8",
                )
                (media_dir / "Mutual.Loop.2024.strm").write_text(
                    f"{loop_srv.base_url}/a.strm\n",
                    encoding="utf-8",
                )
                data_dir = ws / "data"
                with isolated_backend_source(
                    data_dir,
                    ["add-local", str(media_dir)],
                    offline=True,
                    config=self.cfg,
                ) as (src_id, _):
                    self.assertIsNotNone(src_id)
                    scan_res = run_backend_cli(["scan", src_id], data_dir=data_dir, offline=True, config=self.cfg)
                    self.assertTrue(scan_res.ok)
                    self.assertEqual(hits, 0)

                    movies = run_backend_cli(["movies"], data_dir=data_dir, offline=True, config=self.cfg).json_data
                    self.assertGreaterEqual(len(movies), 2)
                    for m in movies:
                        movie_id = str(m["id"])
                        t0 = time.monotonic()
                        play_res = run_backend_cli(
                            ["play", "movie", movie_id, "--duration", "0.5", "--mute"],
                            data_dir=data_dir,
                            offline=True,
                            timeout=15,
                            config=self.cfg,
                        )
                        dt = time.monotonic() - t0
                        self.assertLess(dt, 10.0, msg="Circular .strm must not hang or loop infinitely")
                        self.assertFalse(
                            play_res.ok,
                            msg=f"Circular .strm must fail cleanly instead of playing: {play_res.stdout}",
                        )
                    self.assertLessEqual(hits, 8)

    @e2e_case(tier="2", feature="F5", case_id="F5-T2-05", scope="non-av")
    def test_f5_t2_05_skip_remote_probe_defers_regular_remote_videos(self) -> None:
        payload = bytes((i % 251 for i in range(64 * 1024)))
        with self.cfg.temp_workspace(prefix="f5_t2_05_") as ws:
            with MockStreamingRangeServer(payload) as range_srv:
                with _EphemeralWebDAVServer(
                    [{"name": "Remote.Movie.2024.mkv", "size": len(payload)}],
                    redirect_targets={"Remote.Movie.2024.mkv": range_srv.media_url("Remote.Movie.2024.mkv")},
                ) as dav:
                    swift_src = f"""
import Foundation
import FreeFuseBackend
import MediaSources
import MediaLibrary
import GRDB

@main struct Probe {{
    static func main() async throws {{
        let dir = URL(fileURLWithPath: "{_swift_escape(str(ws))}")
        let backend = try FreeFuseBackend(configuration: BackendConfiguration(
            dataDirectory: dir,
            cacheDirectory: dir.appendingPathComponent("cache"),
            onlineMetadata: false
        ))
        var cfg = SourceConfiguration.webdav(URL(string: "{_swift_escape(dav.base_url)}")!, username: nil, auth: .none, name: "SkipProbeDAV")
        cfg.indexing = SourceIndexingOptions(libraryMode: false, preCacheDetails: true, preCacheArtwork: true, skipRemoteProbe: true)
        let cid = try await backend.addSource(cfg)
        _ = try await backend.scan(connectionID: cid)
        let row = try await backend.database.reader.read {{ db in
            try Row.fetchOne(db, sql: "SELECT probeState, probedAt FROM media_file WHERE fileName = 'Remote.Movie.2024.mkv'")
        }}
        guard let row else {{ fatalError("Remote.Movie.2024.mkv not indexed") }}
        let state: String = row["probeState"]
        let probedAt: Date? = row["probedAt"]
        guard state == "deferred", probedAt == nil else {{
            fatalError("Expected deferred probe, got state=\\(state) probedAt=\\(String(describing: probedAt))")
        }}
        print("OK")
    }}
}}
"""
                    self._assert_probe("f5_t2_05", swift_src)
                    self.assertEqual(
                        range_srv.range_requests,
                        [],
                        msg=f"skipRemoteProbe=true must not fetch video bytes during scan: {range_srv.range_requests}",
                    )

    @e2e_case(tier="2", feature="F5", case_id="F5-T2-06", scope="non-av")
    def test_f5_t2_06_multi_hop_redirect_strips_mixed_case_auth_and_blocks_mid_hop_downgrade(self) -> None:
        swift_src = """
import Foundation
import MediaSources

@main struct Probe {
    static func main() {
        let origin = URL(string: "https://media.example.com/Videos/1/stream")!
        let hop1 = URL(string: "https://cdn1.example.net/part.mp4")!
        var req1 = URLRequest(url: hop1)
        req1.setValue("Bearer tok", forHTTPHeaderField: "AuThOrIzAtIoN")
        req1.setValue("emby-tok", forHTTPHeaderField: "x-EmBy-ToKeN")
        req1.setValue("mb-tok", forHTTPHeaderField: "X-MediaBrowser-Token")
        req1.setValue("plex-tok", forHTTPHeaderField: "X-Plex-Token")
        req1.setValue("zspace-tok", forHTTPHeaderField: "X-ZSpace-Token")
        req1.setValue("s=1", forHTTPHeaderField: "Cookie")
        req1.setValue("CustomUA/1.0", forHTTPHeaderField: "User-Agent")

        guard let out1 = HTTPHeaderSanitizer.validatedRedirect(
            origin: origin,
            previousHop: origin,
            newRequest: req1,
            allowCrossOrigin: true
        ) else {
            fatalError("Hop1 cross-origin HTTPS->HTTPS must succeed")
        }
        let hdrs = out1.allHTTPHeaderFields ?? [:]
        for forbidden in ["authorization", "x-emby-token", "x-mediabrowser-token", "x-plex-token", "x-zspace-token", "cookie"] {
            if hdrs.keys.contains(where: { $0.lowercased() == forbidden }) {
                fatalError("Leaked sensitive header \\(forbidden): \\(hdrs)")
            }
        }
        guard hdrs["User-Agent"] == "CustomUA/1.0" else { fatalError("User-Agent dropped") }

        // Hop 2: HTTPS -> HTTP downgrade on mid-hop must be blocked even if origin was HTTPS
        let hop2Downgrade = URLRequest(url: URL(string: "http://cdn2.example.net/part.mp4")!)
        guard HTTPHeaderSanitizer.validatedRedirect(
            origin: origin,
            previousHop: hop1,
            newRequest: hop2Downgrade,
            allowCrossOrigin: true
        ) == nil else {
            fatalError("Mid-hop HTTPS->HTTP downgrade must be rejected")
        }

        // Hop 2b: Embedded credentials in redirect target must be rejected
        let hop2Creds = URLRequest(url: URL(string: "https://u:p@cdn2.example.net/part.mp4")!)
        guard HTTPHeaderSanitizer.validatedRedirect(
            origin: origin,
            previousHop: hop1,
            newRequest: hop2Creds,
            allowCrossOrigin: true
        ) == nil else {
            fatalError("Redirect target with embedded user:pass must be rejected")
        }
        print("OK")
    }
}
"""
        self._assert_probe("f5_t2_06", swift_src)

    @e2e_case(tier="2", feature="F5", case_id="F5-T2-07", scope="non-av")
    def test_f5_t2_07_real_network_two_hop_302_chain_no_auth_leak(self) -> None:
        payload = bytes((i % 229 for i in range(96 * 1024)))
        expected_sha = _sha256_hex(payload)
        token = "two-hop-secret-tok"
        req_lock = threading.Lock()
        reqs_a: list[tuple[str, str, dict[str, str]]] = []
        reqs_b: list[tuple[str, str, dict[str, str]]] = []
        reqs_c: list[tuple[str, str, dict[str, str]]] = []

        class OriginCHandler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
                return

            def _serve(self, send_body: bool) -> None:
                hdrs = {k.lower(): v for k, v in self.headers.items()}
                with req_lock:
                    reqs_c.append((self.command, self.path, hdrs))
                rng = hdrs.get("range", "")
                if rng.startswith("bytes="):
                    spec = rng[6:].split("-", 1)
                    start = int(spec[0])
                    end = min(len(payload) - 1, int(spec[1]) if spec[1] else len(payload) - 1)
                    chunk = payload[start : end + 1]
                    self.send_response(206)
                    self.send_header("Accept-Ranges", "bytes")
                    self.send_header("Content-Range", f"bytes {start}-{end}/{len(payload)}")
                    self.send_header("Content-Length", str(len(chunk)))
                    self.end_headers()
                    if send_body and chunk:
                        self.wfile.write(chunk)
                else:
                    self.send_response(200)
                    self.send_header("Accept-Ranges", "bytes")
                    self.send_header("Content-Length", str(len(payload)))
                    self.end_headers()
                    if send_body:
                        self.wfile.write(payload)

            def do_HEAD(self) -> None:
                self._serve(send_body=False)

            def do_GET(self) -> None:
                self._serve(send_body=True)

        with _FaultyHTTPServer(OriginCHandler) as srv_c:
            c_url = f"{srv_c.base_url}/cdn-c/final.mp4"

            class OriginBHandler(http.server.BaseHTTPRequestHandler):
                protocol_version = "HTTP/1.1"

                def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
                    return

                def _redir(self) -> None:
                    hdrs = {k.lower(): v for k, v in self.headers.items()}
                    with req_lock:
                        reqs_b.append((self.command, self.path, hdrs))
                    self.send_response(302)
                    self.send_header("Location", c_url)
                    self.send_header("Content-Length", "0")
                    self.end_headers()

                def do_HEAD(self) -> None:
                    self._redir()

                def do_GET(self) -> None:
                    self._redir()

            with _FaultyHTTPServer(OriginBHandler) as srv_b:
                b_url = f"{srv_b.base_url}/hop-b/final.mp4"

                class OriginAHandler(http.server.BaseHTTPRequestHandler):
                    protocol_version = "HTTP/1.1"

                    def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
                        return

                    def _redir(self) -> None:
                        hdrs = {k.lower(): v for k, v in self.headers.items()}
                        with req_lock:
                            reqs_a.append((self.command, self.path, hdrs))
                        auth_blob = " ".join(
                            hdrs.get(k, "")
                            for k in (
                                "authorization",
                                "cookie",
                                "x-emby-token",
                                "x-emby-authorization",
                                "x-plex-token",
                                "x-zspace-token",
                            )
                        )
                        if token not in auth_blob:
                            self.send_response(401)
                            self.send_header("Content-Length", "0")
                            self.end_headers()
                            return
                        self.send_response(302)
                        self.send_header("Location", b_url)
                        self.send_header("Content-Length", "0")
                        self.end_headers()

                    def do_HEAD(self) -> None:
                        self._redir()

                    def do_GET(self) -> None:
                        self._redir()

                with _FaultyHTTPServer(OriginAHandler) as srv_a:
                    swift_src = f"""
import Foundation
import FuseCore
import CryptoKit

@main struct Probe {{
    static func main() throws {{
        let headers: [String: String] = [
            "Authorization": "Bearer {token}",
            "Cookie": "sid={token}",
            "X-Emby-Token": "{token}",
            "X-Emby-Authorization": "MediaBrowser Token=\\"{token}\\"",
            "X-Plex-Token": "{token}",
            "X-ZSpace-Token": "{token}",
            "Referer": "https://origin-a.local/two-hop"
        ]
        let src = try HTTPSource(
            url: URL(string: "{_swift_escape(srv_a.base_url)}/stream/final.mp4")!,
            headers: headers,
            allowCrossOriginRedirects: true
        )
        let data = try src.read(at: 0, count: {len(payload)})
        let digest = SHA256.hash(data: data).map {{ String(format: "%02x", $0) }}.joined()
        guard digest == "{expected_sha}" else {{ fatalError("2-hop sha mismatch: \\(digest)") }}
        print("OK")
    }}
}}
"""
                    self._assert_probe("f5_t2_07", swift_src)
                    self.assertGreater(len(reqs_a), 0)
                    self.assertGreater(len(reqs_b), 0)
                    self.assertGreater(len(reqs_c), 0)
                    sensitive = {
                        "authorization",
                        "cookie",
                        "x-emby-token",
                        "x-emby-authorization",
                        "x-plex-token",
                        "x-zspace-token",
                    }
                    for label, hop_reqs in (("Origin B", reqs_b), ("Origin C", reqs_c)):
                        leaks = [
                            (m, p, {k: v for k, v in h.items() if k in sensitive})
                            for m, p, h in hop_reqs
                            if any(k in sensitive for k in h)
                        ]
                        self.assertEqual(leaks, [], msg=f"{label} leaked auth headers: {leaks}")
                        self.assertTrue(
                            any(h.get("referer") == "https://origin-a.local/two-hop" for _, _, h in hop_reqs),
                            msg=f"{label} dropped non-auth Referer: {hop_reqs}",
                        )

    @e2e_case(tier="2", feature="F5", case_id="F5-T2-08", scope="av-gui")
    def test_f5_t2_08_backend_empty_and_disallowed_scheme_strm_graceful_error(self) -> None:
        with self.cfg.temp_workspace(prefix="f5_t2_08_") as ws:
            media_dir = ws / "media"
            media_dir.mkdir(parents=True, exist_ok=True)
            (media_dir / "Empty.Movie.2024.strm").write_text("   \n#EXTVLCOPT:http-user-agent=x\n  ", encoding="utf-8")
            (media_dir / "Local.Escape.2024.strm").write_text("file:///etc/passwd\n", encoding="utf-8")
            data_dir = ws / "data"
            with isolated_backend_source(
                data_dir,
                ["add-local", str(media_dir), "--name", "Invalid-STRM"],
                offline=True,
                config=self.cfg,
            ) as (src_id, add_res):
                self.assertTrue(add_res.ok, msg=add_res.stdout + add_res.stderr)
                self.assertIsNotNone(src_id)
                scan_res = run_backend_cli(["scan", src_id], data_dir=data_dir, offline=True, config=self.cfg)
                self.assertTrue(scan_res.ok, msg=scan_res.stdout + scan_res.stderr)

                movies_res = run_backend_cli(["movies"], data_dir=data_dir, offline=True, config=self.cfg)
                self.assertTrue(movies_res.ok)
                movies = movies_res.json_data or []
                self.assertGreaterEqual(len(movies), 2, msg=f"Expected both .strm movies indexed: {movies}")
                for m in movies:
                    play_res = run_backend_cli(
                        ["play", "movie", str(m["id"]), "--duration", "0.4", "--mute"],
                        data_dir=data_dir,
                        offline=True,
                        timeout=15,
                        config=self.cfg,
                    )
                    self.assertFalse(
                        play_res.ok,
                        msg=f"Invalid .strm playback must fail gracefully: {play_res.stdout}",
                    )
                    self.assertEqual(
                        play_res.error,
                        "STRMError",
                        msg=f"Expected structured STRMError, got: {play_res.stdout}\n{play_res.stderr}",
                    )


# ===========================================================================
# F6: P0-3 Multi-Thread Concurrent Prefetch + Recovery + Multi-CDN HLS
# ===========================================================================

class TestF6StreamingCacheAndMultiCDNHLS(unittest.TestCase):
    cfg: E2EConfig

    @classmethod
    def setUpClass(cls) -> None:
        cls.cfg = get_config()

    def _assert_probe(self, name: str, source: str, *, timeout: int = 35) -> str:
        res = run_public_swift_probe(name, source, timeout=timeout, config=self.cfg)
        self.assertTrue(res.compiled, msg=f"[{name}] compile failed:\n{res.compile_error}")
        self.assertEqual(
            res.returncode,
            0,
            msg=f"[{name}] rc={res.returncode}\nstdout={res.stdout}\nstderr={res.stderr}",
        )
        return res.stdout

    @e2e_case(tier="1", feature="F6", case_id="F6-T1-01", scope="non-av")
    def test_f6_t1_01_caching_input_multi_worker_concurrent_prefetch(self) -> None:
        payload = bytes((i % 251 for i in range(2 * 1024 * 1024)))
        expected_sha = _sha256_hex(payload)
        with MockStreamingRangeServer(payload, rate_limit_bps=512 * 1024, chunk_size=16384) as srv:
            swift_src = f"""
import Foundation
import FuseCore
import CFFmpeg
import CryptoKit

@main struct Probe {{
    static func main() throws {{
        let src = try HTTPSource(url: URL(string: "{_swift_escape(srv.media_url())}")!)
        let cfg = StreamingCacheConfiguration(mode: .memoryOnly, memoryMB: 16, prefetchConcurrency: 4)
        let cache = CachingInput(source: src, configuration: cfg, chunkSize: 256 * 1024)
        defer {{ cache.close() }}

        guard let avio = cache.avio else {{ fatalError("avio is nil") }}
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 65536)
        while out.count < {len(payload)} {{
            let n = buf.withUnsafeMutableBytes {{ ptr -> Int32 in
                let p = ptr.baseAddress!.assumingMemoryBound(to: UInt8.self)
                return avio.pointee.read_packet(avio.pointee.opaque, p, Int32(ptr.count))
            }}
            if n <= 0 {{ break }}
            out.append(buf, count: Int(n))
        }}
        let digest = SHA256.hash(data: out).map {{ String(format: "%02x", $0) }}.joined()
        guard digest == "{expected_sha}" else {{ fatalError("sha mismatch: got \\(out.count) bytes, sha=\\(digest)") }}
        print("FETCHED=\\(cache.bytesFetched)")
    }}
}}
"""
            self._assert_probe("f6_t1_01", swift_src)
            self.assertGreater(
                srv.peak_workers,
                1,
                msg=f"Expected concurrent prefetch peak_workers > 1, got {srv.peak_workers}",
            )

    @e2e_case(tier="1", feature="F6", case_id="F6-T1-02", scope="non-av")
    def test_f6_t1_02_mid_stream_tcp_rst_auto_recovery_range_resume(self) -> None:
        payload = bytes((i % 247 for i in range(1024 * 1024)))
        expected_sha = _sha256_hex(payload)
        with MockStreamingRangeServer(
            payload, inject_rst_count=2, rst_after_bytes=8192, chunk_size=4096
        ) as srv:
            swift_src = f"""
import Foundation
import FuseCore
import CFFmpeg
import CryptoKit

@main struct Probe {{
    static func main() throws {{
        let policy = HTTPRecoveryPolicy(maximumRetries: 5, requestTimeout: 10, initialBackoff: 0.05)
        let src = try HTTPSource(url: URL(string: "{_swift_escape(srv.media_url())}")!, recoveryPolicy: policy)
        let cfg = StreamingCacheConfiguration(
            mode: .memoryOnly,
            memoryMB: 16,
            prefetchConcurrency: 2,
            recoveryMaxRetries: 6,
            recoveryTimeout: 15,
            recoveryInitialBackoff: 0.05,
            recoveryMaxBackoff: 0.2
        )
        let cache = CachingInput(source: src, configuration: cfg, chunkSize: 256 * 1024)
        defer {{ cache.close() }}
        guard let avio = cache.avio else {{ fatalError("avio nil") }}

        var out = Data()
        var buf = [UInt8](repeating: 0, count: 65536)
        while out.count < {len(payload)} {{
            let n = buf.withUnsafeMutableBytes {{ ptr -> Int32 in
                avio.pointee.read_packet(avio.pointee.opaque, ptr.baseAddress!.assumingMemoryBound(to: UInt8.self), Int32(ptr.count))
            }}
            if n <= 0 {{ break }}
            out.append(buf, count: Int(n))
        }}
        let digest = SHA256.hash(data: out).map {{ String(format: "%02x", $0) }}.joined()
        guard digest == "{expected_sha}" else {{ fatalError("sha mismatch after RST recovery: \\(out.count)") }}
        print("OK")
    }}
}}
"""
            self._assert_probe("f6_t1_02", swift_src)
            self.assertEqual(srv.rst_injected_count, 2)

    @e2e_case(tier="1", feature="F6", case_id="F6-T1-03", scope="non-av")
    def test_f6_t1_03_mid_stream_tcp_eof_auto_recovery_range_resume(self) -> None:
        payload = bytes((i % 239 for i in range(1024 * 1024)))
        expected_sha = _sha256_hex(payload)
        with MockStreamingRangeServer(
            payload, eof_after_bytes=8192, inject_eof_count=2, chunk_size=4096
        ) as srv:
            swift_src = f"""
import Foundation
import FuseCore
import CFFmpeg
import CryptoKit

@main struct Probe {{
    static func main() throws {{
        let policy = HTTPRecoveryPolicy(maximumRetries: 5, requestTimeout: 10, initialBackoff: 0.05)
        let src = try HTTPSource(url: URL(string: "{_swift_escape(srv.media_url())}")!, recoveryPolicy: policy)
        let cfg = StreamingCacheConfiguration(
            mode: .memoryOnly,
            memoryMB: 16,
            prefetchConcurrency: 2,
            recoveryMaxRetries: 6,
            recoveryTimeout: 15,
            recoveryInitialBackoff: 0.05,
            recoveryMaxBackoff: 0.2
        )
        let cache = CachingInput(source: src, configuration: cfg, chunkSize: 256 * 1024)
        defer {{ cache.close() }}
        guard let avio = cache.avio else {{ fatalError("avio nil") }}

        var out = Data()
        var buf = [UInt8](repeating: 0, count: 65536)
        while out.count < {len(payload)} {{
            let n = buf.withUnsafeMutableBytes {{ ptr -> Int32 in
                avio.pointee.read_packet(avio.pointee.opaque, ptr.baseAddress!.assumingMemoryBound(to: UInt8.self), Int32(ptr.count))
            }}
            if n <= 0 {{ break }}
            out.append(buf, count: Int(n))
        }}
        let digest = SHA256.hash(data: out).map {{ String(format: "%02x", $0) }}.joined()
        guard digest == "{expected_sha}" else {{ fatalError("sha mismatch after EOF recovery: \\(out.count)") }}
        print("OK")
    }}
}}
"""
            self._assert_probe("f6_t1_03", swift_src)
            self.assertEqual(srv.eof_injected_count, 2)

    @e2e_case(tier="1", feature="F6", case_id="F6-T1-04", scope="av-gui")
    def test_f6_t1_04_multi_cdn_hls_playback_strips_auth_headers(self) -> None:
        with self.cfg.temp_workspace(prefix="f6_t1_04_") as ws:
            segments = _generate_hls_ts_segments(self.cfg, ws, aes_key=None)
            data_dir = ws / "backend_data"
            with MockMultiCDNHLSServer(segments=segments, segment_duration=2.0) as hls:
                swift_src = f"""
import Foundation
import FreeFuseBackend

@main struct Probe {{
    static func main() async throws {{
        let dd = URL(fileURLWithPath: "{_swift_escape(str(data_dir))}")
        let backend = try FreeFuseBackend(configuration: BackendConfiguration(
            dataDirectory: dd,
            cacheDirectory: dd.appendingPathComponent("cache"),
            onlineMetadata: false
        ))
        let session = await backend.playback(
            url: URL(string: "{_swift_escape(hls.master_url)}")!,
            headers: [
                "Authorization": "Bearer hls-origin-secret",
                "X-Emby-Token": "hls-emby-tok"
            ]
        )
        try await session.start(muted: true)
        try await Task.sleep(for: .milliseconds(900))
        let snap = await session.snapshot()
        try await session.close()
        guard !snap.state.hasPrefix("failed") else {{
            fatalError("Multi-CDN HLS playback failed: \\(snap.state)")
        }}
        print("STATE=\\(snap.state)")
    }}
}}
"""
                self._assert_probe("f6_t1_04", swift_src)
                self.assertIn("/master.m3u8", hls.origin_a_hits)
                self.assertIn("/media.m3u8", hls.origin_a_hits)
                self.assertGreater(len(hls.origin_b_segments_served), 0)
                hls.assert_no_auth_leakage()

    @e2e_case(tier="1", feature="F6", case_id="F6-T1-05", scope="non-av")
    def test_f6_t1_05_multi_cdn_hls_aes128_encrypted_demuxer_cross_origin(self) -> None:
        aes_key = b"0123456789abcdef"
        with self.cfg.temp_workspace(prefix="f6_t1_05_") as ws:
            segments = _generate_hls_ts_segments(self.cfg, ws, aes_key=aes_key)
            with MockMultiCDNHLSServer(segments=segments, aes_key=aes_key, segment_duration=2.0) as hls:
                swift_src = f"""
import Foundation
import FuseCore

@main struct Probe {{
    static func main() throws {{
        var opts = OpenOptions()
        opts.nestedHTTP = true
        opts.allowCrossOriginHLS = true
        opts.headers = [
            "Authorization": "Bearer origin-a-key",
            "X-Plex-Token": "plex-secret-hls"
        ]
        let demuxer = try Demuxer(url: "{_swift_escape(hls.master_url)}", options: opts)
        defer {{ demuxer.stop() }}
        guard !demuxer.info.videoStreams.isEmpty else {{
            fatalError("Expected decoded videoStreams from encrypted multi-CDN HLS")
        }}
        print("STREAMS=\\(demuxer.info.videoStreams.count)")
    }}
}}
"""
                self._assert_probe("f6_t1_05", swift_src)
                self.assertTrue(
                    any(p == "/key.bin" for _, p, _ in hls.origin_b_requests),
                    msg=f"Expected /key.bin fetched on Origin B: {hls.origin_b_requests}",
                )
                self.assertGreater(len(hls.origin_b_segments_served), 0)
                hls.assert_no_auth_leakage()

    @e2e_case(tier="1", feature="F6", case_id="F6-T1-06", scope="non-av")
    def test_f6_t1_06_caching_input_seek_preemption_and_disk_cache_cleanup(self) -> None:
        payload = bytes(((i * 7) % 251 for i in range(2 * 1024 * 1024)))
        seek_off = 1536 * 1024
        expected_slice_sha = _sha256_hex(payload[seek_off : seek_off + 65536])
        with self.cfg.temp_workspace(prefix="f6_t1_06_") as ws:
            cache_dir = ws / "disk_cache"
            cache_dir.mkdir(parents=True, exist_ok=True)
            with MockStreamingRangeServer(payload) as srv:
                swift_src = f"""
import Foundation
import FuseCore
import CFFmpeg
import CryptoKit

@main struct Probe {{
    static func main() throws {{
        let src = try HTTPSource(url: URL(string: "{_swift_escape(srv.media_url())}")!)
        let cfg = StreamingCacheConfiguration(
            mode: .automatic,
            memoryMB: 8,
            diskMB: 32,
            directory: URL(fileURLWithPath: "{_swift_escape(str(cache_dir))}"),
            prefetchConcurrency: 2
        )
        let cache = CachingInput(source: src, configuration: cfg, chunkSize: 256 * 1024)
        guard cache.snapshot.diskAvailable else {{ fatalError("Expected diskAvailable == true") }}
        guard let avio = cache.avio else {{ fatalError("avio nil") }}

        // Read initial 16 KiB
        var head = [UInt8](repeating: 0, count: 16384)
        _ = head.withUnsafeMutableBytes {{ ptr in
            avio.pointee.read_packet(avio.pointee.opaque, ptr.baseAddress!.assumingMemoryBound(to: UInt8.self), Int32(ptr.count))
        }}

        // Forward seek to 1.5 MiB
        let pos = avio.pointee.seek(avio.pointee.opaque, {seek_off}, SEEK_SET)
        guard pos == {seek_off} else {{ fatalError("seek returned \\(pos)") }}

        var tail = Data()
        var buf = [UInt8](repeating: 0, count: 16384)
        while tail.count < 65536 {{
            let n = buf.withUnsafeMutableBytes {{ ptr -> Int32 in
                avio.pointee.read_packet(avio.pointee.opaque, ptr.baseAddress!.assumingMemoryBound(to: UInt8.self), Int32(min(ptr.count, 65536 - tail.count)))
            }}
            if n <= 0 {{ break }}
            tail.append(buf, count: Int(n))
        }}
        let digest = SHA256.hash(data: tail).map {{ String(format: "%02x", $0) }}.joined()
        guard digest == "{expected_slice_sha}" else {{ fatalError("seek slice sha mismatch: \\(digest)") }}
        cache.close()
        print("OK")
    }}
}}
"""
                self._assert_probe("f6_t1_06", swift_src)
                remaining_sessions = list(cache_dir.glob("session-*"))
                self.assertEqual(
                    remaining_sessions,
                    [],
                    msg=f"StreamingDiskCache session dir must be cleaned up on close(): {remaining_sessions}",
                )

    @e2e_case(tier="2", feature="F6", case_id="F6-T2-01", scope="non-av")
    def test_f6_t2_01_allow_cross_origin_hls_false_blocks_origin_b_segments(self) -> None:
        with self.cfg.temp_workspace(prefix="f6_t2_01_") as ws:
            segments = _generate_hls_ts_segments(self.cfg, ws, aes_key=None)
            with MockMultiCDNHLSServer(segments=segments, segment_duration=2.0) as hls:
                swift_src = f"""
import Foundation
import FuseCore

@main struct Probe {{
    static func main() {{
        var opts = OpenOptions()
        opts.nestedHTTP = true
        opts.allowCrossOriginHLS = false
        do {{
            let d = try Demuxer(url: "{_swift_escape(hls.master_url)}", options: opts)
            d.stop()
            fatalError("Expected Demuxer to fail when allowCrossOriginHLS == false")
        }} catch {{
            print("BLOCKED_OK")
        }}
    }}
}}
"""
                self._assert_probe("f6_t2_01", swift_src)
                self.assertEqual(
                    len(hls.origin_b_segments_served),
                    0,
                    msg=f"Origin B must serve 0 segments when allowCrossOriginHLS=false: {hls.origin_b_segments_served}",
                )

    @e2e_case(tier="2", feature="F6", case_id="F6-T2-02", scope="non-av")
    def test_f6_t2_02_recovery_exhaustion_surfaces_error_and_retry_recovers(self) -> None:
        payload = bytes((i % 233 for i in range(768 * 1024)))
        expected_sha = _sha256_hex(payload)
        with MockStreamingRangeServer(
            payload, eof_after_bytes=4096, inject_eof_count=4, chunk_size=4096
        ) as srv:
            swift_src = f"""
import Foundation
import FuseCore
import CFFmpeg
import CryptoKit

@main struct Probe {{
    static func main() throws {{
        let policy = HTTPRecoveryPolicy(maximumRetries: 0, requestTimeout: 5, initialBackoff: 0.02)
        let src = try HTTPSource(url: URL(string: "{_swift_escape(srv.media_url())}")!, recoveryPolicy: policy)
        let cfg = StreamingCacheConfiguration(
            mode: .memoryOnly,
            memoryMB: 8,
            prefetchConcurrency: 1,
            recoveryMaxRetries: 1,
            recoveryTimeout: 10,
            recoveryInitialBackoff: 0.05,
            recoveryMaxBackoff: 0.1
        )
        let cache = CachingInput(source: src, configuration: cfg, chunkSize: 256 * 1024)
        defer {{ cache.close() }}
        guard let avio = cache.avio else {{ fatalError("avio nil") }}

        var out = Data()
        var buf = [UInt8](repeating: 0, count: 65536)
        // First pass should exhaust recoveryMaxRetries=1 on 4 injected EOFs
        while out.count < {len(payload)} {{
            let n = buf.withUnsafeMutableBytes {{ ptr -> Int32 in
                avio.pointee.read_packet(avio.pointee.opaque, ptr.baseAddress!.assumingMemoryBound(to: UInt8.self), Int32(ptr.count))
            }}
            if n <= 0 {{ break }}
            out.append(buf, count: Int(n))
        }}
        guard cache.lastError != nil else {{
            fatalError("Expected lastError != nil after exhausting recoveryMaxRetries=1")
        }}

        // Call retry() repeatedly (draining remaining EOFs until clean) to recover remainder
        for _ in 0..<5 {{
            if out.count >= {len(payload)} {{ break }}
            cache.retry()
            while out.count < {len(payload)} {{
                let n = buf.withUnsafeMutableBytes {{ ptr -> Int32 in
                    avio.pointee.read_packet(avio.pointee.opaque, ptr.baseAddress!.assumingMemoryBound(to: UInt8.self), Int32(ptr.count))
                }}
                if n <= 0 {{ break }}
                out.append(buf, count: Int(n))
            }}
        }}
        let digest = SHA256.hash(data: out).map {{ String(format: "%02x", $0) }}.joined()
        guard digest == "{expected_sha}" else {{
            fatalError("Recovery via retry() incomplete: got \\(out.count)/{len(payload)}, lastErr=\\(String(describing: cache.lastError))")
        }}
        print("OK")
    }}
}}
"""
            self._assert_probe("f6_t2_02", swift_src)
            self.assertGreaterEqual(srv.eof_injected_count, 2)

    @e2e_case(tier="2", feature="F6", case_id="F6-T2-03", scope="non-av")
    def test_f6_t2_03_http_503_transient_backoff_recovers_stream(self) -> None:
        payload = bytes((i % 229 for i in range(256 * 1024)))
        expected_sha = _sha256_hex(payload)
        state_lock = threading.Lock()
        remaining_503 = 2

        class Server503Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
                return

            def do_GET(self) -> None:
                nonlocal remaining_503
                rng = self.headers.get("Range", "bytes=0-0")
                if rng != "bytes=0-0":
                    with state_lock:
                        if remaining_503 > 0:
                            remaining_503 -= 1
                            self.send_response(503)
                            self.send_header("Retry-After", "0")
                            self.send_header("Content-Length", "0")
                            self.end_headers()
                            return
                spec = rng.replace("bytes=", "").split("-", 1)
                start = int(spec[0])
                end = min(len(payload) - 1, int(spec[1]) if spec[1] else len(payload) - 1)
                chunk = payload[start : end + 1]
                self.send_response(206)
                self.send_header("Accept-Ranges", "bytes")
                self.send_header("Content-Range", f"bytes {start}-{end}/{len(payload)}")
                self.send_header("Content-Length", str(len(chunk)))
                self.end_headers()
                self.wfile.write(chunk)

        with _FaultyHTTPServer(Server503Handler) as srv:
            swift_src = f"""
import Foundation
import FuseCore
import CryptoKit

@main struct Probe {{
    static func main() throws {{
        let policy = HTTPRecoveryPolicy(maximumRetries: 4, requestTimeout: 10, initialBackoff: 0.05)
        let src = try HTTPSource(url: URL(string: "{_swift_escape(srv.base_url)}/file.mp4")!, recoveryPolicy: policy)
        let data = try src.read(at: 0, count: {len(payload)})
        let digest = SHA256.hash(data: data).map {{ String(format: "%02x", $0) }}.joined()
        guard digest == "{expected_sha}" else {{ fatalError("sha mismatch: \\(digest)") }}
        guard src.reconnects >= 2 else {{ fatalError("Expected >=2 reconnects after 503, got \\(src.reconnects)") }}
        print("OK")
    }}
}}
"""
            self._assert_probe("f6_t2_03", swift_src)
            self.assertEqual(remaining_503, 0)

    @e2e_case(tier="2", feature="F6", case_id="F6-T2-04", scope="non-av")
    def test_f6_t2_04_http_412_and_416_resource_change_detection(self) -> None:
        payload_v1 = b"VERSION_ONE_" * 4096
        calls_lock = threading.Lock()
        calls = 0

        class ChangedResourceHandler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
                return

            def do_GET(self) -> None:
                nonlocal calls
                with calls_lock:
                    calls += 1
                    cur_call = calls
                if cur_call == 1:
                    self.send_response(206)
                    self.send_header("ETag", '"etag-v1"')
                    self.send_header("Content-Range", f"bytes 0-0/{len(payload_v1)}")
                    self.send_header("Content-Length", "1")
                    self.end_headers()
                    self.wfile.write(payload_v1[:1])
                elif cur_call == 2:
                    self.send_response(412)
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                else:
                    self.send_response(416)
                    self.send_header("Content-Range", "bytes */100")
                    self.send_header("Content-Length", "0")
                    self.end_headers()

        with _FaultyHTTPServer(ChangedResourceHandler) as srv:
            swift_src = f"""
import Foundation
import FuseCore

@main struct Probe {{
    static func main() throws {{
        let src = try HTTPSource(url: URL(string: "{_swift_escape(srv.base_url)}/changing.mp4")!)
        // Beyond EOF read clamps safely to empty Data() without emitting 416
        let eofRead = try src.read(at: Int64({len(payload_v1)} + 512), count: 128)
        guard eofRead.isEmpty else {{ fatalError("Expected empty Data beyond knownSize") }}

        // 412 Precondition Failed must throw .resourceChanged immediately without retrying
        do {{
            _ = try src.read(at: 0, count: 1024)
            fatalError("Expected resourceChanged on 412")
        }} catch let err as HTTPSourceError {{
            guard err == .resourceChanged else {{ fatalError("Expected .resourceChanged, got \\(err)") }}
        }}
        // 416 Range Not Satisfiable on shrunk resource must fail cleanly without silent corruption
        do {{
            _ = try src.read(at: 2048, count: 1024)
            fatalError("Expected status(416) on 416")
        }} catch let err as HTTPSourceError {{
            guard case .status(416) = err else {{ fatalError("Expected .status(416), got \\(err)") }}
        }}
        guard src.reconnects == 0 else {{ fatalError("412/416 must not trigger reconnects: \\(src.reconnects)") }}
        print("OK")
    }}
}}
"""
            self._assert_probe("f6_t2_04", swift_src)

    @e2e_case(tier="2", feature="F6", case_id="F6-T2-05", scope="non-av")
    def test_f6_t2_05_small_file_32kib_and_prefetch_concurrency_clamping(self) -> None:
        small_payload = bytes((i % 211 for i in range(32 * 1024)))
        expected_sha = _sha256_hex(small_payload)
        with MockStreamingRangeServer(small_payload) as srv:
            swift_src = f"""
import Foundation
import FuseCore
import CFFmpeg
import CryptoKit

@main struct Probe {{
    static func main() throws {{
        let clampedHigh = StreamingCacheConfiguration(mode: .memoryOnly, prefetchConcurrency: 99)
        guard clampedHigh.prefetchConcurrency == 8 else {{ fatalError("Expected clamp to 8, got \\(clampedHigh.prefetchConcurrency)") }}
        let clampedLow = StreamingCacheConfiguration(mode: .memoryOnly, prefetchConcurrency: 0)
        guard clampedLow.prefetchConcurrency == 1 else {{ fatalError("Expected clamp to 1") }}

        // 32 KiB file with prefetchConcurrency=4 and chunkSize=256 KiB must NOT produce 416 or errors
        let src = try HTTPSource(url: URL(string: "{_swift_escape(srv.media_url('small.mp4'))}")!)
        let cfg = StreamingCacheConfiguration(mode: .memoryOnly, memoryMB: 8, prefetchConcurrency: 4)
        let cache = CachingInput(source: src, configuration: cfg, chunkSize: 256 * 1024)
        defer {{ cache.close() }}
        guard let avio = cache.avio else {{ fatalError("avio nil") }}

        var out = Data()
        var buf = [UInt8](repeating: 0, count: 16384)
        while true {{
            let n = buf.withUnsafeMutableBytes {{ ptr -> Int32 in
                avio.pointee.read_packet(avio.pointee.opaque, ptr.baseAddress!.assumingMemoryBound(to: UInt8.self), Int32(ptr.count))
            }}
            if n <= 0 {{ break }}
            out.append(buf, count: Int(n))
        }}
        guard cache.lastError == nil else {{ fatalError("Unexpected error on small file: \\(cache.lastError!)") }}
        let digest = SHA256.hash(data: out).map {{ String(format: "%02x", $0) }}.joined()
        guard digest == "{expected_sha}" else {{ fatalError("small file sha mismatch: \\(out.count)") }}
        print("OK")
    }}
}}
"""
            self._assert_probe("f6_t2_05", swift_src)
            # Also verify .legacy mode enforces peak_workers == 1
        large_payload = bytes((i % 211 for i in range(1024 * 1024)))
        with MockStreamingRangeServer(large_payload, rate_limit_bps=512 * 1024, chunk_size=16384) as srv2:
            swift_legacy = f"""
import Foundation
import FuseCore
import CFFmpeg

@main struct Probe {{
    static func main() throws {{
        let src = try HTTPSource(url: URL(string: "{_swift_escape(srv2.media_url())}")!)
        let cache = CachingInput(source: src, configuration: .legacy, chunkSize: 256 * 1024)
        defer {{ cache.close() }}
        guard let avio = cache.avio else {{ fatalError("avio nil") }}
        var buf = [UInt8](repeating: 0, count: 65536)
        var total = 0
        while total < 512 * 1024 {{
            let n = buf.withUnsafeMutableBytes {{ ptr -> Int32 in
                avio.pointee.read_packet(avio.pointee.opaque, ptr.baseAddress!.assumingMemoryBound(to: UInt8.self), Int32(ptr.count))
            }}
            if n <= 0 {{ break }}
            total += Int(n)
        }}
        print("OK")
    }}
}}
"""
            self._assert_probe("f6_t2_05_legacy", swift_legacy)
            self.assertEqual(srv2.peak_workers, 1)

    @e2e_case(tier="2", feature="F6", case_id="F6-T2-06", scope="non-av")
    def test_f6_t2_06_cancellation_token_interrupts_backoff_under_500ms(self) -> None:
        class Always503AfterInitHandler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
                return

            def do_GET(self) -> None:
                rng = self.headers.get("Range", "")
                if rng == "bytes=0-0":
                    self.send_response(206)
                    self.send_header("Accept-Ranges", "bytes")
                    self.send_header("Content-Range", "bytes 0-0/1048576")
                    self.send_header("Content-Length", "1")
                    self.end_headers()
                    self.wfile.write(b"A")
                else:
                    self.send_response(503)
                    self.send_header("Content-Length", "0")
                    self.end_headers()

        with _FaultyHTTPServer(Always503AfterInitHandler) as srv:
            swift_src = f"""
import Foundation
import FuseCore

@main struct Probe {{
    static func main() throws {{
        let token = CancellationToken()
        let policy = HTTPRecoveryPolicy(maximumRetries: 5, requestTimeout: 10, initialBackoff: 2.0)
        let src = try HTTPSource(url: URL(string: "{_swift_escape(srv.base_url)}/slow.mp4")!, cancellationToken: token, recoveryPolicy: policy)
        let start = Date()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) {{
            token.cancel()
        }}
        do {{
            _ = try src.read(at: 0, count: 65536)
            fatalError("Expected HTTPSourceError.cancelled")
        }} catch let err as HTTPSourceError {{
            guard err == .cancelled else {{ fatalError("Expected .cancelled, got \\(err)") }}
        }}
        let elapsed = Date().timeIntervalSince(start)
        guard elapsed < 0.6 else {{ fatalError("Cancel took too long: \\(elapsed)s") }}
        print("ELAPSED=\\(elapsed)")
    }}
}}
"""
            self._assert_probe("f6_t2_06", swift_src)

    @e2e_case(tier="2", feature="F6", case_id="F6-T2-07", scope="non-av")
    def test_f6_t2_07_single_flight_link_refresher_coalesces_concurrent_workers(self) -> None:
        payload = bytes((i % 241 for i in range(1024 * 1024)))
        expected_sha = _sha256_hex(payload)

        class ExpiringHandler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
                return

            def do_GET(self) -> None:
                if self.path.startswith("/expired/"):
                    rng = self.headers.get("Range", "")
                    if rng == "bytes=0-0":
                        self.send_response(206)
                        self.send_header("Accept-Ranges", "bytes")
                        self.send_header("Content-Range", f"bytes 0-0/{len(payload)}")
                        self.send_header("Content-Length", "1")
                        self.end_headers()
                        self.wfile.write(payload[:1])
                        return
                    self.send_response(403)
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                if self.path.startswith("/fresh/"):
                    spec = self.headers.get("Range", "bytes=0-").replace("bytes=", "").split("-", 1)
                    start = int(spec[0])
                    end = min(len(payload) - 1, int(spec[1]) if spec[1] else len(payload) - 1)
                    chunk = payload[start : end + 1]
                    self.send_response(206)
                    self.send_header("Accept-Ranges", "bytes")
                    self.send_header("Content-Range", f"bytes {start}-{end}/{len(payload)}")
                    self.send_header("Content-Length", str(len(chunk)))
                    self.end_headers()
                    self.wfile.write(chunk)
                    return
                self.send_response(404)
                self.send_header("Content-Length", "0")
                self.end_headers()

        with _FaultyHTTPServer(ExpiringHandler) as srv:
            swift_src = f"""
import Foundation
import FuseCore
import CryptoKit

@main struct Probe {{
    static func main() throws {{
        let freshURL = URL(string: "{_swift_escape(srv.base_url)}/fresh/v.mp4")!
        let lock = NSLock()
        var calls = 0
        let refresher: HTTPLinkRefresher = {{
            Thread.sleep(forTimeInterval: 0.1)
            lock.lock(); calls += 1; lock.unlock()
            return (freshURL, ["X-Refreshed": "1"], Date().addingTimeInterval(3600))
        }}
        let src = try HTTPSource(
            url: URL(string: "{_swift_escape(srv.base_url)}/expired/v.mp4")!,
            refresher: refresher
        )
        let group = DispatchGroup()
        let errLock = NSLock()
        var firstError: Error?
        var results = [Int: Data]()
        for idx in 0..<4 {{
            group.enter()
            DispatchQueue.global().async {{
                defer {{ group.leave() }}
                do {{
                    let off = Int64(idx * 262144)
                    let d = try src.read(at: off, count: 262144)
                    errLock.lock(); results[idx] = d; errLock.unlock()
                }} catch {{
                    errLock.lock(); if firstError == nil {{ firstError = error }}; errLock.unlock()
                }}
            }}
        }}
        group.wait()
        if let firstError {{ fatalError("Concurrent refresh read failed: \\(firstError)") }}
        guard calls == 1, src.refreshes == 1 else {{
            fatalError("Expected single-flight refresh == 1, got calls=\\(calls) refreshes=\\(src.refreshes)")
        }}
        var assembled = Data()
        for idx in 0..<4 {{ assembled.append(results[idx]!) }}
        let digest = SHA256.hash(data: assembled).map {{ String(format: "%02x", $0) }}.joined()
        guard digest == "{expected_sha}" else {{ fatalError("sha mismatch") }}
        print("OK")
    }}
}}
"""
            self._assert_probe("f6_t2_07", swift_src)

    @e2e_case(tier="2", feature="F6", case_id="F6-T2-08", scope="non-av")
    def test_f6_t2_08_short_range_protection_vs_clamp_short_range_rst(self) -> None:
        payload = bytes((i % 251 for i in range(64 * 1024)))
        expected_sha = _sha256_hex(payload)
        with MockStreamingRangeServer(
            payload, inject_rst_count=1, rst_after_bytes=4096, clamp_short_range=True, chunk_size=2048
        ) as srv:
            swift_src = f"""
import Foundation
import FuseCore
import CryptoKit

@main struct Probe {{
    static func main() throws {{
        let policy = HTTPRecoveryPolicy(maximumRetries: 3, requestTimeout: 5, initialBackoff: 0.05)
        let src = try HTTPSource(url: URL(string: "{_swift_escape(srv.media_url())}")!, recoveryPolicy: policy)
        let data = try src.read(at: 0, count: {len(payload)})
        let digest = SHA256.hash(data: data).map {{ String(format: "%02x", $0) }}.joined()
        guard digest == "{expected_sha}" else {{ fatalError("sha mismatch: \\(digest)") }}
        print("OK")
    }}
}}
"""
            self._assert_probe("f6_t2_08", swift_src)
            self.assertEqual(srv.rst_injected_count, 1)


# ===========================================================================
# F11 (Net/DL): P1-11a SFTP / AList / HTTP & SOCKS5 Proxy / DownloadManager
# ===========================================================================

class TestF11ProtocolsProxyAndDownload(unittest.TestCase):
    cfg: E2EConfig

    @classmethod
    def setUpClass(cls) -> None:
        cls.cfg = get_config()

    def _assert_probe(self, name: str, source: str, *, timeout: int = 35) -> str:
        res = run_public_swift_probe(name, source, timeout=timeout, config=self.cfg)
        self.assertTrue(res.compiled, msg=f"[{name}] Swift contract not compiled/implemented:\n{res.compile_error}")
        self.assertEqual(
            res.returncode,
            0,
            msg=f"[{name}] rc={res.returncode}\nstdout={res.stdout}\nstderr={res.stderr}",
        )
        return res.stdout

    @e2e_case(tier="1", feature="F11", case_id="F11-T1-01", scope="non-av")
    def test_f11_t1_01_sftp_key_auth_list_and_random_access_read(self) -> None:
        payload = bytes((i % 251 for i in range(128 * 1024)))
        expected_sha = _sha256_hex(payload)
        with self.cfg.temp_workspace(prefix="f11_t1_01_") as ws:
            sftp_root = ws / "sftp_root"
            sftp_root.mkdir(parents=True, exist_ok=True)
            (sftp_root / "SFTP.Sample.2024.mp4").write_bytes(payload)
            with MockSFTPServer(sftp_root) as sftp:
                assert sftp.private_key_path is not None
                swift_src = f"""
import Foundation
import MediaSources
import CryptoKit

@main struct Probe {{
    static func main() async throws {{
        let kind: SourceKind = .sftp
        let src = SFTPSource(
            host: "{_swift_escape(sftp.host)}",
            port: {sftp.port},
            basePath: "{_swift_escape(str(sftp.root_dir))}",
            username: "{_swift_escape(sftp.username)}",
            hostKeyFingerprint: "{sftp.host_key_fingerprint}",
            authentication: .privateKey(
                pem: try String(contentsOfFile: "{_swift_escape(str(sftp.private_key_path))}", encoding: .utf8),
                passphrase: nil
            )
        )
        _ = kind
        try await src.testConnection()
        let entries = try await src.list(path: "/")
        guard let item = entries.first(where: {{ $0.name == "SFTP.Sample.2024.mp4" }}) else {{
            fatalError("Missing SFTP file in listing")
        }}
        let playable = try await src.playable(for: item)
        guard let provider = playable.reader else {{ fatalError("Expected RandomAccessReader from SFTPSource") }}
        let reader = try provider.make()
        let data = try reader.read(at: 0, count: {len(payload)})
        let digest = SHA256.hash(data: data).map {{ String(format: "%02x", $0) }}.joined()
        guard digest == "{expected_sha}" else {{ fatalError("SFTP payload sha mismatch: \\(digest)") }}
        let ranges = [5_000..<5_513, 100..<311, 14_717..<16_891]
        for range in ranges {{
            let bytes = try reader.read(at: Int64(range.lowerBound), count: range.count)
            guard bytes == data.subdata(in: range) else {{ fatalError("SFTP seek returned incorrect bytes") }}
        }}
        reader.cancel()
        do {{
            _ = try reader.read(at: 0, count: 1)
            fatalError("Cancelled SFTP reader accepted another read")
        }} catch MediaSourceError.cancelled {{
            // expected
        }}
        print("OK")
    }}
}}
"""
                self._assert_probe("f11_t1_01", swift_src)

    @e2e_case(tier="1", feature="F11", case_id="F11-T1-02", scope="non-av")
    def test_f11_t1_02_alist_login_list_and_direct_stream_playback(self) -> None:
        payload = bytes((i % 241 for i in range(64 * 1024)))
        expected_sha = _sha256_hex(payload)
        with MockAListServer(payload=payload) as alist:
            swift_src = f"""
import Foundation
import MediaSources
import FuseCore
import CryptoKit

@main struct Probe {{
    static func main() async throws {{
        let kind: SourceKind = .alist
        _ = kind
        let src = AListSource(
            baseURL: URL(string: "{_swift_escape(alist.base_url)}")!,
            username: "admin",
            password: "alist-pass",
            allowInsecureHTTP: true
        )
        try await src.testConnection()
        let entries = try await src.list(path: "/")
        guard let file = entries.first(where: {{ $0.name == "AList.Sample.2024.mp4" }}) else {{
            fatalError("Missing AList file in listing")
        }}
        let playable = try await src.playable(for: file)
        let httpSrc = try HTTPSource(url: playable.url, headers: playable.headers, allowCrossOriginRedirects: playable.allowsCrossOriginRedirects)
        let data = try httpSrc.read(at: 0, count: {len(payload)})
        let digest = SHA256.hash(data: data).map {{ String(format: "%02x", $0) }}.joined()
        guard digest == "{expected_sha}" else {{ fatalError("AList stream mismatch") }}
        print("OK")
    }}
}}
"""
            self._assert_probe("f11_t1_02", swift_src)
            self.assertGreater(len(alist.auth_tokens_issued), 0)

    @e2e_case(tier="1", feature="F11", case_id="F11-T1-03", scope="non-av")
    def test_f11_t1_03_alist_302_cross_origin_redirect_strips_alist_token(self) -> None:
        payload = bytes((i % 239 for i in range(64 * 1024)))
        expected_sha = _sha256_hex(payload)
        with MockOriginRedirectServer(payload, use_tls=False, require_auth_on_origin_a=False) as redir:
            with MockAListServer(
                redirect_to_url=redir.stream_url("alist_cdn.mp4"),
                payload=payload,
                token="alist-secret-jwt-token",
            ) as alist:
                swift_src = f"""
import Foundation
import MediaSources
import FuseCore
import CryptoKit

@main struct Probe {{
    static func main() async throws {{
        let src = AListSource(
            baseURL: URL(string: "{_swift_escape(alist.base_url)}")!,
            username: "admin",
            password: "alist-pass",
            allowInsecureHTTP: true
        )
        let entries = try await src.list(path: "/")
        guard let file = entries.first(where: {{ !$0.isDirectory }}) else {{ fatalError("No file") }}
        let playable = try await src.playable(for: file)
        guard playable.allowsCrossOriginRedirects else {{ fatalError("AList playable must allow cross-origin redirects") }}
        let httpSrc = try HTTPSource(url: playable.url, headers: playable.headers, allowCrossOriginRedirects: true)
        let data = try httpSrc.read(at: 0, count: {len(payload)})
        let digest = SHA256.hash(data: data).map {{ String(format: "%02x", $0) }}.joined()
        guard digest == "{expected_sha}" else {{ fatalError("sha mismatch") }}
        print("OK")
    }}
}}
"""
                self._assert_probe("f11_t1_03", swift_src)
                self.assertIn("alist-secret-jwt-token", alist.download_authorizations)
                redir.assert_no_auth_leakage()
                self.assertGreater(len(redir.origin_b_requests), 0)

    @e2e_case(tier="1", feature="F11", case_id="F11-T1-04", scope="non-av")
    def test_f11_t1_04_http_connect_proxy_routes_traffic_and_audits_bytes(self) -> None:
        payload = bytes((i % 227 for i in range(64 * 1024)))
        expected_sha = _sha256_hex(payload)
        alias = "source-proxy-fixture.invalid"
        with MockHTTPConnectProxy(hosts={alias: "127.0.0.1"}, credentials=("mock-user", "mock-password")) as proxy, MockStreamingRangeServer(payload) as srv:
            target = srv.media_url("proxied_http.mp4").replace("127.0.0.1", alias)
            swift_src = f"""
import Foundation
import MediaSources
import FuseCore
import CryptoKit

@main struct Probe {{
    static func main() throws {{
        let proxyCfg = ProxyConfiguration(kind: .http, host: "{proxy.host}", port: {proxy.port}, username: "mock-user")
        let sessionCfg = try proxyCfg.urlSessionConfiguration(password: "mock-password")
        let src = try HTTPSource(
            url: URL(string: "{_swift_escape(target)}")!,
            configuration: sessionCfg
        )
        let data = try src.read(at: 0, count: {len(payload)})
        let digest = SHA256.hash(data: data).map {{ String(format: "%02x", $0) }}.joined()
        guard digest == "{expected_sha}" else {{ fatalError("sha mismatch") }}
        print("OK")
    }}
}}
"""
            self._assert_probe("f11_t1_04", swift_src)
            self.assertTrue(proxy.connect_targets and all(host == alias for host, _, _ in proxy.connect_targets))
            self.assertGreater(proxy.bytes_relayed, 0)

    @e2e_case(tier="1", feature="F11", case_id="F11-T1-05", scope="non-av")
    def test_f11_t1_05_socks5_proxy_routes_traffic_and_audits_bytes(self) -> None:
        payload = bytes((i % 223 for i in range(64 * 1024)))
        expected_sha = _sha256_hex(payload)
        alias = "source-proxy-fixture.invalid"
        with MockSOCKS5Proxy(hosts={alias: "127.0.0.1"}, credentials=("mock-user", "mock-password")) as proxy, MockStreamingRangeServer(payload) as srv:
            target = srv.media_url("proxied_socks5.mp4").replace("127.0.0.1", alias)
            swift_src = f"""
import Foundation
import MediaSources
import FuseCore
import CryptoKit

@main struct Probe {{
    static func main() throws {{
        let proxyCfg = ProxyConfiguration(kind: .socks5, host: "{proxy.host}", port: {proxy.port}, username: "mock-user")
        let sessionCfg = try proxyCfg.urlSessionConfiguration(password: "mock-password")
        let src = try HTTPSource(
            url: URL(string: "{_swift_escape(target)}")!,
            configuration: sessionCfg
        )
        let data = try src.read(at: 0, count: {len(payload)})
        let digest = SHA256.hash(data: data).map {{ String(format: "%02x", $0) }}.joined()
        guard digest == "{expected_sha}" else {{ fatalError("sha mismatch") }}
        print("OK")
    }}
}}
"""
            self._assert_probe("f11_t1_05", swift_src)
            self.assertTrue(proxy.connect_targets and all(host == alias for host, _, _ in proxy.connect_targets))
            self.assertGreater(proxy.bytes_relayed, 0)

    @e2e_case(tier="1", feature="F11", case_id="F11-T1-06", scope="non-av")
    def test_f11_t1_06_download_manager_cross_restart_resume_with_auth_and_range(self) -> None:
        payload = bytes((i % 251 for i in range(1024 * 1024)))
        expected_sha = _sha256_hex(payload)
        with self.cfg.temp_workspace(prefix="f11_t1_06_") as ws:
            dl_dir = ws / "downloads"
            with MockStreamingRangeServer(payload, rate_limit_bps=128 * 1024, chunk_size=8192) as srv:
                swift_src = f"""
import Foundation
import MediaSources
import CryptoKit

@main struct Probe {{
    static func main() async throws {{
        let dir = URL(fileURLWithPath: "{_swift_escape(str(dl_dir))}")
        let mediaURL = URL(string: "{_swift_escape(srv.media_url('resume_movie.mp4'))}")!
        let authHeaders = ["Authorization": "Bearer dl-restart-token"]
        let keychain = KeychainStore(service: "com.freefuse.e2e.download.\\(UUID().uuidString)")
        defer {{ try? keychain.deleteEverything() }}
        let itemID: UUID
        do {{
            let mgr1 = DownloadManager(directory: dir, maxConcurrent: 1, keychain: keychain)
            itemID = await mgr1.enqueue(url: mediaURL, headers: authHeaders, fileName: "resume_movie.mp4")
            for _ in 0..<100 {{
                if (await mgr1.item(id: itemID)?.bytesReceived ?? 0) > 65_536 {{ break }}
                try await Task.sleep(for: .milliseconds(25))
            }}
            await mgr1.pause(id: itemID)
        }}
        // Recreate DownloadManager simulating app restart; resume via Keychain/sourceID or fresh headers
        let mgr2 = DownloadManager(directory: dir, maxConcurrent: 1, keychain: keychain)
        guard await mgr2.item(id: itemID) != nil else {{ fatalError("Restored item missing") }}
        await mgr2.resume(id: itemID, headers: authHeaders)
        guard let finished = await mgr2.waitUntilFinished(id: itemID),
              finished.state == .completed,
              let localURL = finished.localURL else {{
            let fin = await mgr2.item(id: itemID)
            fatalError("Cross-restart resume did not complete: \\(String(describing: fin?.state))")
        }}
        let data = try Data(contentsOf: localURL)
        let digest = SHA256.hash(data: data).map {{ String(format: "%02x", $0) }}.joined()
        guard digest == "{expected_sha}" else {{ fatalError("Resumed file sha mismatch: \\(digest)") }}
        print("OK")
    }}
}}
"""
                self._assert_probe("f11_t1_06", swift_src, timeout=45)
                self.assertGreater(len(srv.range_requests), 1, msg="Expected Range resume request after restart")

    @e2e_case(tier="1", feature="F11", case_id="F11-T1-07", scope="non-av")
    def test_f11_t1_07_download_manager_sha256_integrity_pass_and_tamper_fail(self) -> None:
        payload = bytes((i % 241 for i in range(64 * 1024)))
        expected_sha = _sha256_hex(payload)
        wrong_sha = "0" * 64
        with self.cfg.temp_workspace(prefix="f11_t1_07_") as ws:
            dl_dir = ws / "downloads"
            with MockStreamingRangeServer(payload) as srv:
                swift_src = f"""
import Foundation
import MediaSources

@main struct Probe {{
    static func main() async throws {{
        let dir = URL(fileURLWithPath: "{_swift_escape(str(dl_dir))}")
        let mgr = DownloadManager(directory: dir, maxConcurrent: 1)
        let goodID = await mgr.enqueue(
            url: URL(string: "{_swift_escape(srv.media_url('good.mp4'))}")!,
            fileName: "good.mp4",
            expectedSHA256: "{expected_sha}"
        )
        guard let goodRes = await mgr.waitUntilFinished(id: goodID),
              goodRes.state == .completed else {{
            fatalError("Expected valid SHA-256 download to complete")
        }}

        let badID = await mgr.enqueue(
            url: URL(string: "{_swift_escape(srv.media_url('tampered.mp4'))}")!,
            fileName: "tampered.mp4",
            expectedSHA256: "{wrong_sha}"
        )
        guard let badRes = await mgr.waitUntilFinished(id: badID),
              case .failed = badRes.state,
              badRes.localURL == nil else {{
            fatalError("Expected mismatched SHA-256 download to fail without localURL")
        }}
        print("OK")
    }}
}}
"""
                self._assert_probe("f11_t1_07", swift_src)

    @e2e_case(tier="1", feature="F11", case_id="F11-T1-08", scope="non-av")
    def test_f11_t1_08_download_manager_downloads_sidecar_external_subtitles(self) -> None:
        payload = bytes((i % 233 for i in range(32 * 1024)))
        srt_bytes = b"1\n00:00:01,000 --> 00:00:02,000\nOffline Subtitle\n"
        expected_srt_sha = _sha256_hex(srt_bytes)
        with self.cfg.temp_workspace(prefix="f11_t1_08_") as ws:
            dl_dir = ws / "downloads"

            class VideoAndSubHandler(http.server.BaseHTTPRequestHandler):
                protocol_version = "HTTP/1.1"

                def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
                    return

                def do_GET(self) -> None:
                    data = srt_bytes if self.path.endswith(".srt") else payload
                    self.send_response(200)
                    self.send_header("Content-Length", str(len(data)))
                    self.end_headers()
                    self.wfile.write(data)

            with _FaultyHTTPServer(VideoAndSubHandler) as srv:
                swift_src = f"""
import Foundation
import MediaSources
import CryptoKit

@main struct Probe {{
    static func main() async throws {{
        let dir = URL(fileURLWithPath: "{_swift_escape(str(dl_dir))}")
        let mgr = DownloadManager(directory: dir, maxConcurrent: 2)
        let playable = PlayableItem(
            url: URL(string: "{_swift_escape(srv.base_url)}/Movie.2024.mp4")!,
            externalSubtitles: [URL(string: "{_swift_escape(srv.base_url)}/Movie.2024.zh.srt")!],
            title: "Movie.2024.mp4"
        )
        let id = await mgr.enqueue(playable, fileName: "Movie.2024.mp4")
        guard let item = await mgr.waitUntilFinished(id: id),
              item.state == .completed,
              let videoLocal = item.localURL else {{
            fatalError("Download with sidecar subtitle failed")
        }}
        guard !item.downloadedSubtitles.isEmpty else {{
            fatalError("Expected downloadedSubtitles to include sidecar .srt")
        }}
        let expectedSub = videoLocal.deletingPathExtension().appendingPathExtension("zh.srt")
        let subURL: URL
        if FileManager.default.fileExists(atPath: expectedSub.path) {{
            subURL = expectedSub
        }} else if let found = item.downloadedSubtitles.first(where: {{ FileManager.default.fileExists(atPath: $0.path) }}) {{
            subURL = found
        }} else {{
            fatalError("Downloaded subtitle file missing on disk")
        }}
        guard subURL.deletingLastPathComponent().standardizedFileURL == videoLocal.deletingLastPathComponent().standardizedFileURL else {{
            fatalError("Downloaded subtitle must reside in same directory as video: \\(subURL.path) vs \\(videoLocal.path)")
        }}
        let subData = try Data(contentsOf: subURL)
        let subDigest = SHA256.hash(data: subData).map {{ String(format: "%02x", $0) }}.joined()
        guard subDigest == "{expected_srt_sha}" else {{
            fatalError("Downloaded subtitle byte mismatch: \\(subDigest)")
        }}

        // Verify same-directory sidecar discoverability via LocalSource
        let local = LocalSource(rootURL: videoLocal.deletingLastPathComponent())
        let entries = try await local.list(path: "/")
        guard let videoEntry = entries.first(where: {{ $0.name == videoLocal.lastPathComponent }}) else {{
            fatalError("Downloaded video missing in LocalSource listing")
        }}
        let relinked = try await local.playable(for: videoEntry)
        guard relinked.externalSubtitles.contains(where: {{ $0.lastPathComponent == subURL.lastPathComponent }}) else {{
            fatalError("Sidecar subtitle not discoverable via same-dir backlink: \\(relinked.externalSubtitles)")
        }}
        print("OK")
    }}
}}
"""
                self._assert_probe("f11_t1_08", swift_src)

    @e2e_case(tier="1", feature="F11", case_id="F11-T1-09", scope="non-av")
    def test_f11_t1_09_sftp_password_auth_list_and_random_access_read(self) -> None:
        payload = bytes((i % 247 for i in range(96 * 1024)))
        expected_sha = _sha256_hex(payload)
        with _EphemeralPasswordSFTPServer(
            {"SFTP.Password.2024.mp4": payload},
            username="sftpuser",
            password="sftppass-secret",
        ) as sftp:
            swift_src = f"""
import Foundation
import MediaSources
import CryptoKit

@main struct Probe {{
    static func main() async throws {{
        let src = SFTPSource(
            host: "{_swift_escape(sftp.host)}",
            port: {sftp.port},
            username: "{_swift_escape(sftp.username)}",
            hostKeyFingerprint: "{sftp.host_key_fingerprint}",
            authentication: .password("{_swift_escape(sftp.password)}")
        )
        try await src.testConnection()
        let entries = try await src.list(path: "/")
        guard let item = entries.first(where: {{ $0.name == "SFTP.Password.2024.mp4" }}) else {{
            fatalError("Missing SFTP file in password-auth listing")
        }}
        let playable = try await src.playable(for: item)
        guard let provider = playable.reader else {{ fatalError("Expected RandomAccessReader from SFTPSource") }}
        let reader = try provider.make()
        let data = try reader.read(at: 0, count: {len(payload)})
        let digest = SHA256.hash(data: data).map {{ String(format: "%02x", $0) }}.joined()
        guard digest == "{expected_sha}" else {{ fatalError("SFTP password-auth payload sha mismatch: \\(digest)") }}
        print("OK")
    }}
}}
"""
            self._assert_probe("f11_t1_09", swift_src)
            self.assertIn(("sftpuser", "sftppass-secret"), sftp.auth_attempts)

    @e2e_case(tier="2", feature="F11", case_id="F11-T2-01", scope="non-av")
    def test_f11_t2_01_sftp_special_path_and_ssh_auth_rejection(self) -> None:
        payload = bytes((i % 241 for i in range(32 * 1024)))
        expected_sha = _sha256_hex(payload)
        special_name = "Movie 'Quoted' $100 %20 [1080p].mp4"
        with self.cfg.temp_workspace(prefix="f11_t2_01_") as ws:
            sftp_root = ws / "dir with 'quotes' $var %20"
            sftp_root.mkdir(parents=True, exist_ok=True)
            (sftp_root / special_name).write_bytes(payload)
            with MockSFTPServer(sftp_root) as sftp:
                assert sftp.private_key_path is not None
                swift_src = f"""
import Foundation
import MediaSources
import CryptoKit

@main struct Probe {{
    static func main() async throws {{
        let src = SFTPSource(
            host: "{_swift_escape(sftp.host)}",
            port: {sftp.port},
            basePath: "{_swift_escape(str(sftp.root_dir))}",
            username: "{_swift_escape(sftp.username)}",
            hostKeyFingerprint: "{sftp.host_key_fingerprint}",
            authentication: .privateKey(
                pem: try String(contentsOfFile: "{_swift_escape(str(sftp.private_key_path))}", encoding: .utf8),
                passphrase: nil
            )
        )
        let entries = try await src.list(path: "/")
        guard let item = entries.first(where: {{ $0.name == "{_swift_escape(special_name)}" }}) else {{
            fatalError("Special-char filename missing in SFTP listing")
        }}
        let p = try await src.playable(for: item)
        let r = try p.reader!.make()
        let data = try r.read(at: 0, count: {len(payload)})
        let digest = SHA256.hash(data: data).map {{ String(format: "%02x", $0) }}.joined()
        guard digest == "{expected_sha}" else {{ fatalError("Special path read mismatch") }}

        let badSrc = SFTPSource(
            host: "{sftp.host}",
            port: {sftp.port},
            username: "{_swift_escape(sftp.username)}",
            hostKeyFingerprint: "{sftp.host_key_fingerprint}",
            authentication: .password("invalid-password")
        )
        do {{
            try await badSrc.testConnection()
            fatalError("Expected authenticationFailed on a key-only server")
        }} catch MediaSourceError.authenticationFailed {{
            // expected
        }}
        let wrongPin = SFTPSource(
            host: "{sftp.host}",
            port: {sftp.port},
            username: "{_swift_escape(sftp.username)}",
            hostKeyFingerprint: "SHA256:" + Data(repeating: 0, count: 32).base64EncodedString(),
            authentication: .password("unused-password")
        )
        do {{
            try await wrongPin.testConnection()
            fatalError("Expected host-key validation to fail")
        }} catch MediaSourceError.invalidConfiguration {{
            // expected
        }}
        print("OK")
    }}
}}
"""
                self._assert_probe("f11_t2_01", swift_src)

    @e2e_case(tier="2", feature="F11", case_id="F11-T2-02", scope="non-av")
    def test_f11_t2_02_sftp_and_proxy_credentials_never_plaintext_in_files(self) -> None:
        uid = uuid.uuid4().hex[:8]
        canary_pwd = f"FF_SFTP_PWD_{uid}"
        canary_key = f"FF_SFTP_PRIVKEY_{uid}"
        canary_proxy_pwd = f"FF_PROXY_PWD_{uid}"
        kc_service = f"com.freefuse.e2e.{uid}"
        with self.cfg.temp_workspace(prefix="f11_t2_02_") as ws:
            swift_src = f"""
import Foundation
import MediaSources

@main struct Probe {{
    static func main() async throws {{
        let dir = URL(fileURLWithPath: "{_swift_escape(str(ws))}")
        let kc = KeychainStore(service: "{kc_service}", useDataProtectionKeychain: false)
        defer {{ try? kc.deleteEverything() }}
        let reg = SourceRegistry(fileURL: dir.appendingPathComponent("sources.json"), keychain: kc)
        let cfg = SourceConfiguration.sftp(
            URL(string: "sftp://127.0.0.1:2222")!, username: "u",
            hostKeyFingerprint: "SHA256:" + Data(repeating: 1, count: 32).base64EncodedString(),
            name: "SFTP-Sec"
        )
        let credentials = SFTPSource.Authentication.privateKey(pem: "{canary_key}", passphrase: "{canary_pwd}")
        try await reg.add(cfg, password: String(decoding: JSONEncoder().encode(credentials), as: UTF8.self))
        var webDAV = SourceConfiguration.webdav(URL(string: "https://source-fixture.invalid/dav")!, username: nil)
        webDAV.proxy = ProxyConfiguration(kind: .socks5, host: "127.0.0.1", port: 1080, username: "pu")
        try await reg.add(webDAV, proxyPassword: "{canary_proxy_pwd}")
        guard try kc.string(.proxyPassword, for: webDAV.id) == "{canary_proxy_pwd}",
              let stored = try kc.password(for: cfg.id), stored.contains("{canary_key}") else {{
            fatalError("Credentials did not reach Keychain")
        }}
        print("OK")
    }}
}}
"""
            self._assert_probe("f11_t2_02", swift_src)
            leaks = check_plaintext_secrets_in_files(ws, [canary_pwd, canary_key, canary_proxy_pwd])
            self.assertEqual(leaks, [], msg="\n".join(leaks))

    @e2e_case(tier="2", feature="F11", case_id="F11-T2-03", scope="non-av")
    def test_f11_t2_03_alist_wrong_password_and_401_token_refresh(self) -> None:
        auth_lock = threading.Lock()
        login_count = 0
        list_auth_headers: list[str] = []

        class AList401RefreshHandler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
                return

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
                nonlocal login_count
                p = urllib.parse.urlparse(self.path).path
                body = self._read_json()
                if p == "/api/auth/login":
                    if body.get("username") == "admin" and body.get("password") == "alist-pass":
                        with auth_lock:
                            login_count += 1
                            tok = f"tok-{login_count}"
                        self._json(200, {"code": 200, "message": "success", "data": {"token": tok}})
                    else:
                        self._json(200, {"code": 400, "message": "password is incorrect", "data": None})
                    return

                if p == "/api/fs/list":
                    auth_hdr = self.headers.get("Authorization", "")
                    with auth_lock:
                        list_auth_headers.append(auth_hdr)
                    if auth_hdr == "tok-1":
                        self._json(401, {"code": 401, "message": "token is expired", "data": None})
                        return
                    if auth_hdr == "tok-2":
                        self._json(
                            200,
                            {
                                "code": 200,
                                "message": "success",
                                "data": {
                                    "content": [
                                        {
                                            "name": "AList.Refreshed.2024.mp4",
                                            "size": 1024,
                                            "is_dir": False,
                                            "modified": "2026-11-25T00:00:00Z",
                                            "sign": "mock-sign",
                                        }
                                    ],
                                    "total": 1,
                                    "provider": "Local",
                                },
                            },
                        )
                        return
                    self._json(401, {"code": 401, "message": "unauthorized", "data": None})
                    return

                self._json(404, {"code": 404, "message": "not found"})

        with MockAListServer(username="admin", password="correct-password") as alist, _FaultyHTTPServer(
            AList401RefreshHandler
        ) as refresh_srv:
            swift_src = f"""
import Foundation
import MediaSources

@main struct Probe {{
    static func main() async throws {{
        let bad = AListSource(
            baseURL: URL(string: "{_swift_escape(alist.base_url)}")!,
            username: "admin",
            password: "wrong-password",
            allowInsecureHTTP: true
        )
        do {{
            try await bad.testConnection()
            fatalError("Expected authenticationFailed on wrong AList password")
        }} catch MediaSourceError.authenticationFailed {{
            // expected
        }}

        let good = AListSource(
            baseURL: URL(string: "{_swift_escape(refresh_srv.base_url)}")!,
            username: "admin",
            password: "alist-pass",
            allowInsecureHTTP: true
        )
        let entries = try await good.list(path: "/")
        guard entries.contains(where: {{ $0.name == "AList.Refreshed.2024.mp4" }}) else {{
            fatalError("Expected AList listing to succeed after 401 token refresh")
        }}
        print("OK")
    }}
}}
"""
            self._assert_probe("f11_t2_03", swift_src)
            self.assertEqual(alist.auth_tokens_issued, [])
            self.assertEqual(login_count, 2, msg=f"Expected 2 AList logins (tok-1 -> tok-2), got {login_count}")
            self.assertEqual(
                list_auth_headers,
                ["tok-1", "tok-2"],
                msg=f"Expected tok-1 then refreshed tok-2 on /api/fs/list, got {list_auth_headers}",
            )

    @e2e_case(tier="2", feature="F11", case_id="F11-T2-04", scope="non-av")
    def test_f11_t2_04_per_source_proxy_routing_isolation(self) -> None:
        name = "ProxyFixture.mp4"
        payload = bytes((i % 211 for i in range(32 * 1024)))
        alias = "source-proxy-fixture.invalid"
        entries = [{"name": name, "is_dir": False, "size": len(payload)}]
        with self.cfg.temp_workspace(prefix="f11_proxy_download_") as ws, MockSOCKS5Proxy(
            hosts={alias: "127.0.0.1"}
        ) as socks, _EphemeralWebDAVServer(entries, {name: payload}) as srv:
            proxied = srv.base_url.replace("127.0.0.1", alias)
            swift_src = f"""
import Foundation
import MediaSources
import FuseCore

@main struct Probe {{
    static func main() async throws {{
        let proxiedCfg = ProxyConfiguration(kind: .socks5, host: "{socks.host}", port: {socks.port})
        let route = try SourceProxyRoute(configuration: proxiedCfg, password: nil)
        let srcA = WebDAVSource(baseURL: URL(string: "{_swift_escape(proxied)}")!, proxyRoute: route)
        let entries = try await srcA.list(path: "/")
        guard let entry = entries.first(where: {{ $0.name == "{name}" }}) else {{ fatalError("Proxy listing failed") }}
        let item = try await srcA.playable(for: entry)
        guard item.proxyRoute == route else {{ fatalError("Lost proxy policy before playback") }}
        let manager = DownloadManager(directory: URL(fileURLWithPath: "{_swift_escape(str(ws))}"))
        let id = await manager.enqueue(item)
        guard let result = await manager.waitUntilFinished(id: id), result.state == .completed,
              let localURL = result.localURL, try Data(contentsOf: localURL).count == {len(payload)} else {{
            fatalError("Proxied offline download failed")
        }}
        let srcB = WebDAVSource(baseURL: URL(string: "{_swift_escape(srv.base_url)}")!)
        let directEntries = try await srcB.list(path: "/")
        guard let direct = directEntries.first(where: {{ $0.name == "{name}" }}) else {{ fatalError("Direct listing failed") }}
        let directItem = try await srcB.playable(for: direct)
        guard directItem.proxyRoute == nil else {{ fatalError("Source B inherited another source's proxy") }}
        print("OK")
    }}
}}
"""
            self._assert_probe("f11_t2_04", swift_src)
            self.assertTrue(socks.connect_targets and all(host == alias for host, _, _ in socks.connect_targets))
            self.assertTrue(any(method == "GET" for method, _, _ in srv.requests))

        alias = "alist-proxy-fixture.local"
        with MockHTTPConnectProxy(hosts={alias: "127.0.0.1"}) as proxy, MockAListServer(payload=payload) as alist:
            base_url = alist.base_url.replace("127.0.0.1", alias)
            swift_src = f"""
import Foundation
import MediaSources
import FuseCore

@main struct Probe {{
    static func main() async throws {{
        let route = try SourceProxyRoute(configuration: .init(kind: .http, host: "{proxy.host}", port: {proxy.port}), password: nil)
        let source = AListSource(
            baseURL: URL(string: "{_swift_escape(base_url)}")!, username: "admin", password: "alist-pass",
            allowInsecureHTTP: true, proxyRoute: route
        )
        let entries = try await source.list(path: "/")
        guard let entry = entries.first(where: {{ !$0.isDirectory }}) else {{ fatalError("AList listing failed") }}
        let item = try await source.playable(for: entry)
        guard item.proxyRoute == route else {{ fatalError("AList did not forward its proxy to the playback stream") }}
        let http = try HTTPSource(
            url: item.url, headers: item.headers, configuration: item.proxyRoute?.sessionConfiguration(),
            allowCrossOriginRedirects: item.allowsCrossOriginRedirects
        )
        guard try http.read(at: 0, count: {len(payload)}).count == {len(payload)} else {{ fatalError("AList proxy range read failed") }}
    }}
}}
"""
            self._assert_probe("f11_t2_04_alist", swift_src)
            self.assertIn(alist.token, alist.download_authorizations)
            self.assertTrue(proxy.connect_targets and all(host == alias for host, _, _ in proxy.connect_targets))

    @e2e_case(tier="2", feature="F11", case_id="F11-T2-05", scope="non-av")
    def test_f11_t2_05_unreachable_proxy_fails_explicitly_without_direct_fallback(self) -> None:
        dead_port = _find_closed_port()
        with MockStreamingRangeServer(b"DIRECT_FALLBACK_FORBIDDEN" * 1024) as srv:
            swift_src = f"""
import Foundation
import MediaSources
import FuseCore

@main struct Probe {{
    static func main() throws {{
        let proxyCfg = ProxyConfiguration(kind: .socks5, host: "127.0.0.1", port: {dead_port})
        let configuration = try proxyCfg.urlSessionConfiguration(timeout: 2)
        let policy = HTTPRecoveryPolicy(maximumRetries: 0, requestTimeout: 2, initialBackoff: 0)
        do {{
            _ = try HTTPSource(
                url: URL(string: "{_swift_escape(srv.media_url('no_fallback.mp4'))}")!,
                configuration: configuration,
                recoveryPolicy: policy
            )
            fatalError("Unreachable proxy must NOT fall back to direct connection")
        }} catch {{
            print("FAILED_AS_EXPECTED")
        }}
        do {{
            _ = try HTTPSource(
                url: URL(string: "{_swift_escape(srv.media_url('no_fallback.mp4').replace('127.0.0.1', 'source-proxy-fixture.invalid'))}")!,
                configuration: configuration,
                recoveryPolicy: policy
            )
            fatalError("Unreachable proxy unexpectedly opened the fixture")
        }} catch {{
            print("PROXY_UNREACHABLE")
        }}
    }}
}}
"""
            self._assert_probe("f11_t2_05", swift_src)
            self.assertEqual(
                srv.range_requests,
                [],
                msg=f"Target server must receive 0 direct fallback requests when proxy fails: {srv.range_requests}",
            )

        alias = "source-proxy-fixture.invalid"
        with MockSOCKS5Proxy(hosts={alias: "127.0.0.1"}) as proxy, MockOriginRedirectServer(
            require_auth_on_origin_a=False,
        ) as redirect:
            target = redirect.stream_url().replace("127.0.0.1", alias)
            swift_src = f"""
import Foundation
import MediaSources
import FuseCore

@main struct Probe {{
    static func main() throws {{
        let proxyCfg = ProxyConfiguration(kind: .socks5, host: "{proxy.host}", port: {proxy.port})
        do {{
            let source = try HTTPSource(
                url: URL(string: "{_swift_escape(target)}")!,
                configuration: proxyCfg.urlSessionConfiguration(timeout: 2),
                recoveryPolicy: HTTPRecoveryPolicy(maximumRetries: 0, requestTimeout: 2, initialBackoff: 0),
                allowCrossOriginRedirects: true
            )
            _ = try source.read(at: 0, count: 8)
            fatalError("Redirect escaped the configured proxy")
        }} catch {{
            print("LOCAL_REDIRECT_BLOCKED")
        }}
    }}
}}
"""
            self._assert_probe("f11_t2_05_local_redirect", swift_src)
            self.assertGreater(len(redirect.origin_a_requests), 0)
            self.assertEqual(redirect.origin_b_requests, [])

    @e2e_case(tier="2", feature="F11", case_id="F11-T2-06", scope="non-av")
    def test_f11_t2_06_download_queue_json_redaction_and_keychain_linked_resume(self) -> None:
        payload = bytes((i % 251 for i in range(512 * 1024)))
        expected_sha = _sha256_hex(payload)
        uid = uuid.uuid4().hex[:8]
        canary_token = f"FF_DL_TOKEN_{uid}"
        kc_service = f"com.freefuse.e2e.{uid}"
        with self.cfg.temp_workspace(prefix="f11_t2_06_") as ws:
            dl_dir = ws / "downloads"
            with MockStreamingRangeServer(payload, rate_limit_bps=128 * 1024, chunk_size=8192) as srv:
                swift_src = f"""
import Foundation
import MediaSources
import CryptoKit

@main struct Probe {{
    static func main() async throws {{
        let dir = URL(fileURLWithPath: "{_swift_escape(str(dl_dir))}")
        let kc = KeychainStore(service: "{kc_service}", useDataProtectionKeychain: false)
        defer {{ try? kc.deleteEverything() }}
        let srcID = UUID()
        try kc.setPassword("{canary_token}", for: srcID)

        let itemID: UUID
        do {{
            let mgr1 = DownloadManager(directory: dir, maxConcurrent: 1, keychain: kc)
            let sourceURL = URL(string: "{_swift_escape(srv.media_url('secret_dl.mp4'))}?token={canary_token}")!
            let sourceEntry = SourceEntry(name: "secret_dl.mp4", isDirectory: false, path: "/secret_dl.mp4")
            itemID = await mgr1.enqueue(
                PlayableItem(url: sourceURL, headers: ["Authorization": "Bearer {canary_token}"]),
                fileName: sourceEntry.name,
                origin: DownloadOrigin(connectionID: srcID, entry: sourceEntry)
            )
            try await Task.sleep(for: .milliseconds(500))
            await mgr1.pause(id: itemID)
        }}

        let qText = try String(contentsOf: dir.appendingPathComponent(".freefuse-downloads/queue.json"))
        let rows = try JSONSerialization.jsonObject(with: Data(qText.utf8)) as? [[String: Any]]
        let restoredURL = (rows?.first?["url"] as? String).flatMap(URL.init(string:))
        guard !qText.contains("{canary_token}"), restoredURL?.scheme == "freefuse-download" else {{
            fatalError("queue.json leaked secret token or missing redaction")
        }}

        // Recreated manager resolves fresh auth from Keychain via persisted sourceID without caller re-passing token
        let mgr2 = DownloadManager(directory: dir, maxConcurrent: 1, keychain: kc) {{ origin in
            guard origin.connectionID == srcID, origin.entry.path == "/secret_dl.mp4",
                  let token = try kc.password(for: origin.connectionID),
                  let url = URL(string: "{_swift_escape(srv.media_url('secret_dl.mp4'))}?token=\\(token)") else {{
                throw MediaSourceError.authenticationFailed
            }}
            return PlayableItem(url: url, headers: ["Authorization": "Bearer \\(token)"])
        }}
        await mgr2.resume(id: itemID)
        guard let fin = await mgr2.waitUntilFinished(id: itemID),
              fin.state == .completed,
              let localURL = fin.localURL else {{
            fatalError("Keychain-backed cross-restart resume failed")
        }}
        let data = try Data(contentsOf: localURL)
        let digest = SHA256.hash(data: data).map {{ String(format: "%02x", $0) }}.joined()
        guard digest == "{expected_sha}" else {{ fatalError("sha mismatch") }}
        print("OK")
    }}
}}
"""
                self._assert_probe("f11_t2_06", swift_src, timeout=45)
                q_json = dl_dir / ".freefuse-downloads" / "queue.json"
                if q_json.exists():
                    self.assertNotIn(canary_token, q_json.read_text(encoding="utf-8", errors="replace"))

    @e2e_case(tier="2", feature="F11", case_id="F11-T2-07", scope="non-av")
    def test_f11_t2_07_download_manager_mid_stream_rst_no_corrupt_final_artifact(self) -> None:
        payload = bytes((i % 241 for i in range(256 * 1024)))
        with self.cfg.temp_workspace(prefix="f11_t2_07_") as ws:
            dl_dir = ws / "downloads"
            with MockStreamingRangeServer(payload, inject_rst_count=3, rst_after_bytes=4096, chunk_size=4096) as srv:
                swift_src = f"""
import Foundation
import MediaSources
import CryptoKit

@main struct Probe {{
    static func main() async throws {{
        let dir = URL(fileURLWithPath: "{_swift_escape(str(dl_dir))}")
        let mgr = DownloadManager(directory: dir, maxConcurrent: 1)
        let id = await mgr.enqueue(
            url: URL(string: "{_swift_escape(srv.media_url('rst_dl.mp4'))}")!,
            fileName: "rst_dl.mp4"
        )
        guard let item = await mgr.waitUntilFinished(id: id) else {{ fatalError("missing item") }}
        switch item.state {{
        case .completed:
            let data = try Data(contentsOf: item.localURL!)
            guard data.count == {len(payload)} else {{ fatalError("Truncated file marked completed!") }}
        case .failed:
            // Must never leave a corrupt partial file at final destination
            let finalDest = dir.appendingPathComponent("rst_dl.mp4")
            guard !FileManager.default.fileExists(atPath: finalDest.path) else {{
                fatalError("Corrupt file left at final destination after failure")
            }}
        default:
            fatalError("Unexpected state: \\(item.state)")
        }}
        print("OK")
    }}
}}
"""
                self._assert_probe("f11_t2_07", swift_src)

    @e2e_case(tier="2", feature="F11", case_id="F11-T2-08", scope="non-av")
    def test_f11_t2_08_download_manager_cancel_cleans_part_and_resume_files(self) -> None:
        payload = bytes((i % 251 for i in range(1024 * 1024)))
        with self.cfg.temp_workspace(prefix="f11_t2_08_") as ws:
            dl_dir = ws / "downloads"
            with MockStreamingRangeServer(payload, rate_limit_bps=64 * 1024, chunk_size=4096) as srv:
                swift_src = f"""
import Foundation
import MediaSources

@main struct Probe {{
    static func main() async throws {{
        let dir = URL(fileURLWithPath: "{_swift_escape(str(dl_dir))}")
        let mgr = DownloadManager(directory: dir, maxConcurrent: 1)
        let id = await mgr.enqueue(
            url: URL(string: "{_swift_escape(srv.media_url('cancel_me.mp4'))}")!,
            fileName: "cancel_me.mp4"
        )
        try await Task.sleep(for: .milliseconds(400))
        await mgr.cancel(id: id)
        guard await mgr.item(id: id) == nil else {{ fatalError("Cancelled item still present") }}
        print("OK")
    }}
}}
"""
                self._assert_probe("f11_t2_08", swift_src)
                state_dir = dl_dir / ".freefuse-downloads"
                leftovers = list(state_dir.glob("*.part")) + list(state_dir.glob("*.resume"))
                self.assertEqual(leftovers, [], msg=f"Leftover .part/.resume files after cancel: {leftovers}")
                self.assertFalse((dl_dir / "cancel_me.mp4").exists())


    @e2e_case(tier="1", feature="F11", case_id="F11-T1-15", scope="non-av")
    def test_f11_t1_15_media_server_proxy_http_and_websocket(self) -> None:
        alias = "proxy-media-fixture.local"
        cdn_alias = "proxy-artwork-cdn-fixture.local"
        for flavor in ("jellyfin", "emby", "plex"):
            fixture = (
                MockPlexServer(bif_frames=[b"preview-bytes"], media_payload=b"media-bytes",
                               artwork_bytes=b"artwork-bytes", subtitle_bytes=b"subtitle-bytes")
                if flavor == "plex"
                else MockEmbyJellyfinServer(
                    flavor=flavor, trickplay_bytes=b"preview-bytes", artwork_bytes=b"artwork-bytes",
                    media_payload=b"media-bytes", subtitle_bytes=b"subtitle-bytes",
                )
            )
            with self.cfg.temp_workspace(prefix=f"proxy_{flavor}_") as ws, fixture as srv, MockHTTPConnectProxy(
                hosts={alias: "127.0.0.1", cdn_alias: "127.0.0.1"}
            ) as proxy:
                base = srv.base_url.replace("127.0.0.1", alias)
                legacy_art = srv.base_url.replace("127.0.0.1", cdn_alias) + "/Items/item-movie-1/Images/Primary"
                swift_src = rf"""
import Foundation
import FreeFuseBackend
import GRDB
import MediaLibrary
import MediaSources

@main struct Probe {{
    static func main() async throws {{
        let dir = URL(fileURLWithPath: "{_swift_escape(str(ws))}", isDirectory: true)
        let origin = URL(string: "{base}")!
        let flavor = "{flavor}"
        let keys = KeychainStore(service: "dev.freefuse.e2e.proxy.\(UUID())")
        defer {{ try? keys.deleteEverything() }}
        let registry = SourceRegistry(fileURL: dir.appendingPathComponent("sources.json"), keychain: keys)
        let backend = try FreeFuseBackend(configuration: .init(dataDirectory: dir, cacheDirectory: dir, onlineMetadata: false),
                                          registry: registry)
        var source = flavor == "plex"
            ? SourceConfiguration.plex(origin)
            : SourceConfiguration.jellyfin(origin, username: "ffuser", emby: flavor == "emby")
        source.proxy = .init(kind: .http, host: "{proxy.host}", port: {proxy.port})
        try await registry.add(source, password: "ffpassword", token: flavor == "plex" ? "plex-test-token" : nil)
        let server = try await backend.server(connectionID: source.id)
        try await server.testConnection()
        let item = try await server.item(id: flavor == "plex" ? "101" : "item-movie-1")
        if let plex = server as? PlexSource {{
            let preview = try await plex.fetchBIFIndex(partID: "1")
            guard preview.image(atSeconds: 0) == Data("preview-bytes".utf8) else {{
                fatalError("Proxy did not return the BIF bytes")
            }}
        }} else if let jelly = server as? JellyfinSource, flavor == "emby" {{
            let preview = try await jelly.fetchEmbyBIF(itemID: item.id)
            guard preview.image(atSeconds: 0) == Data("preview-bytes".utf8) else {{ fatalError("Missing Emby BIF bytes") }}
        }} else if let jelly = server as? JellyfinSource {{
            guard try await jelly.trickplayTile(itemID: item.id, width: 320, index: 0) == Data("preview-bytes".utf8) else {{
                fatalError("Proxy did not return the Trickplay bytes")
            }}
        }}
        let art = ServerArtworkReference.item(item.id, asset: .poster, connectionID: source.id)!
        guard try await backend.readRoutedArtwork(art) == Data("artwork-bytes".utf8) else {{
            fatalError("Proxy did not return the artwork bytes")
        }}
        if flavor == "jellyfin" {{
            let legacy = URL(string: "{legacy_art}")!
            let connectionID = source.id.uuidString
            try await backend.database.writer.write {{ db in
                let movie = try Movie(title: "Legacy artwork", posterURL: legacy.absoluteString).insertAndFetch(db)
                try db.execute(sql: "INSERT INTO server_binding (connectionID, libraryID, itemID, versionID, movieID) VALUES (?, '1', 'item-movie-1', 'legacy', ?)",
                               arguments: [connectionID, movie.id])
            }}
            guard try await backend.readRoutedArtwork(legacy) == Data("artwork-bytes".utf8) else {{
                fatalError("Previously indexed CDN artwork lost its source proxy")
            }}
        }}
        let playable = try await server.playable(for: item, version: nil)
        guard playable.proxyRoute != nil else {{ fatalError("Missing download route") }}
        let manager = DownloadManager(directory: dir.appendingPathComponent("downloads"))
        let job = await manager.enqueue(playable)
        guard let finished = await manager.waitUntilFinished(id: job), finished.state == .completed,
              let local = finished.localURL, try Data(contentsOf: local) == Data("media-bytes".utf8) else {{
            fatalError("Proxy did not return the download bytes")
        }}
        guard let subtitle = finished.downloadedSubtitles.first,
              try Data(contentsOf: subtitle) == Data("subtitle-bytes".utf8) else {{
            fatalError("Proxy did not return the external subtitle bytes")
        }}
        guard let notifier = server as? any ServerChangeNotifying else {{ fatalError("Missing push support") }}
        let events = try await notifier.changeNotifications()
        for try await change in events {{
            guard change.itemIDs.contains("fixture-event") else {{ continue }}
            print("received proxy notification")
            return
        }}
        fatalError("Notification stream unexpectedly ended")
    }}
}}
"""
                done = threading.Event()

                def send_event() -> None:
                    while not done.wait(0.1):
                        if isinstance(srv, MockPlexServer):
                            if srv.ws_push("timeline", {"TimelineEntry": [{"state": 5, "type": 1, "itemID": "fixture-event"}]}):
                                return
                        elif srv.push_library_changed(items_updated=["fixture-event"]):
                            return

                worker = threading.Thread(target=send_event, daemon=True)
                worker.start()
                try:
                    self.assertIn("received proxy notification", self._assert_probe(f"f11_server_proxy_{flavor}", swift_src, timeout=18))
                except AssertionError as error:
                    self.fail(f"{flavor} fixture requests: {srv.requests}\n{error}")
                finally:
                    done.set()
                    worker.join(timeout=1)
                self.assertTrue(proxy.connect_targets)
                targets = {host for host, _, _ in proxy.connect_targets}
                self.assertEqual(targets, {alias, cdn_alias} if flavor == "jellyfin" else {alias})
                ws_path = {"jellyfin": "/socket", "emby": "/embywebsocket", "plex": "/:/websockets/notifications"}[flavor]
                self.assertIn(("GET", ws_path), srv.requests)

    @e2e_case(tier="1", feature="F11", case_id="F11-T1-16", scope="non-av")
    def test_f11_t1_16_nas_media_server_proxy_http(self) -> None:
        alias = "proxy-nas-fixture.local"
        requests: list[tuple[str, str]] = []
        replies = {
            "/v/api/v1/login": {"token": "fn-token", "uid": "1"},
            "/v/api/v1/mediadb/list": [{"guid": "1", "name": "Movies", "type": "movie"}],
            "/v/api/v1/item/detail": {
                "guid": "1", "title": "Fixture", "type": "movie", "poster": "/fn/art",
                "media_list": [{"guid": "1", "name": "Movie", "container": "mkv"}],
            },
            "/v/api/v1/play/info": {"direct_url": "/fn/stream"},
            "/zspace/api/login": {"token": "zs-token", "userId": "1"},
            "/zspace/api/movie/libraries": [{"id": "1", "name": "Movies", "type": "movies"}],
            "/zspace/api/movie/detail": {
                "id": "1", "title": "Fixture", "type": "movie", "poster": "/zs/art",
                "files": [{"id": "1", "name": "Movie", "container": "mkv"}],
            },
            "/zspace/api/movie/play": {"url": "/zs/stream"},
        }

        class Handler(http.server.BaseHTTPRequestHandler):
            def respond(self) -> None:
                path = urllib.parse.urlsplit(self.path).path
                requests.append((self.command, path))
                if path in replies:
                    status, body = 200, json.dumps({"code": 0, "data": replies[path]}).encode()
                elif path in ("/fn/art", "/zs/art", "/fn/stream", "/zs/stream"):
                    field, token = ("Authorization", "fn-token") if path.startswith("/fn") else ("X-ZSpace-Token", "zs-token")
                    status, body = (200, b"raw-bytes") if self.headers.get(field) == token else (401, b"")
                else:
                    status, body = 404, b""
                self.send_response(status)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                if self.command != "HEAD":
                    self.wfile.write(body)

            do_GET = do_POST = do_HEAD = respond

            def log_message(self, *_: Any) -> None:
                pass

        with self.cfg.temp_workspace(prefix="proxy_nas_") as ws, MockSOCKS5Proxy(
            hosts={alias: "127.0.0.1"}
        ) as proxy, http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler) as origin:
            worker = threading.Thread(target=origin.serve_forever, daemon=True)
            worker.start()
            swift_src = rf"""
import Foundation
import FreeFuseBackend
import MediaSources

@main struct Probe {{
    static func main() async throws {{
        let dir = URL(fileURLWithPath: "{_swift_escape(str(ws))}", isDirectory: true)
        let origin = URL(string: "http://{alias}:{origin.server_address[1]}")!
        let keys = KeychainStore(service: "dev.freefuse.e2e.nasproxy.(UUID())")
        defer {{ try? keys.deleteEverything() }}
        let registry = SourceRegistry(fileURL: dir.appendingPathComponent("sources.json"), keychain: keys)
        let backend = try FreeFuseBackend(configuration: .init(dataDirectory: dir, cacheDirectory: dir, onlineMetadata: false),
                                          registry: registry)
        let sources = [SourceConfiguration.fnos(origin, username: "fixture", allowInsecureHTTP: true),
                       SourceConfiguration.zspace(origin, username: "fixture", allowInsecureHTTP: true)]
        for var source in sources {{
            source.proxy = .init(kind: .socks5, host: "{proxy.host}", port: {proxy.port})
            try await registry.add(source, password: "fixture")
            let server = try await backend.server(connectionID: source.id)
            try await server.testConnection()
            let details = try await server.item(id: "1")
            let art = ServerArtworkReference.item(details.id, asset: .poster, connectionID: source.id)!
            guard try await backend.readRoutedArtwork(art) == Data("raw-bytes".utf8) else {{
                fatalError("Missing proxied artwork for (source.kind)")
            }}
            let playable = try await server.playable(for: details, version: nil)
            guard playable.proxyRoute != nil else {{ fatalError("Missing route for (source.kind)") }}
            let manager = DownloadManager(directory: dir.appendingPathComponent(source.kind.rawValue))
            let job = await manager.enqueue(playable)
            guard let result = await manager.waitUntilFinished(id: job), result.state == .completed,
                  let localURL = result.localURL, try Data(contentsOf: localURL) == Data("raw-bytes".utf8) else {{
                fatalError("Missing proxied download for (source.kind)")
            }}
        }}
        print("received NAS proxy bytes")
    }}
}}
"""
            try:
                self.assertIn("received NAS proxy bytes", self._assert_probe("f11_nas_proxy", swift_src))
            finally:
                origin.shutdown()
                worker.join(timeout=1)
            self.assertTrue(proxy.connect_targets)
            self.assertTrue(all(host == alias for host, _, _ in proxy.connect_targets))
            for path in ("/fn/art", "/zs/art", "/fn/stream", "/zs/stream"):
                self.assertIn(("GET", path), requests)

    @e2e_case(tier="1", feature="F11", case_id="F11-T1-17", scope="non-av")
    def test_f11_t1_17_edit_proxy_retires_old_source_connection(self) -> None:
        alias = "proxy-edit-fixture.local"
        payload = b"fixture-bytes"
        entries = [{"name": "Fixture.mkv", "is_dir": False, "size": len(payload)}]
        with self.cfg.temp_workspace(prefix="proxy_edit_") as ws, _EphemeralWebDAVServer(
            entries, {"Fixture.mkv": payload}
        ) as source, MockSOCKS5Proxy(hosts={alias: "127.0.0.1"}) as first, MockSOCKS5Proxy(
            hosts={alias: "127.0.0.1"}, credentials=("changed-user", "new-proxy-password")
        ) as second:
            target = source.base_url.replace("127.0.0.1", alias)
            swift_src = rf"""
import Foundation
import FreeFuseBackend
import MediaSources

@main struct Probe {{
    static func main() async throws {{
        let directory = URL(fileURLWithPath: "{_swift_escape(str(ws))}", isDirectory: true)
        let sourcesFile = directory.appendingPathComponent("sources.json")
        let keys = KeychainStore(service: "dev.freefuse.e2e.proxyedit.\(UUID())")
        defer {{ try? keys.deleteEverything() }}
        let registry = SourceRegistry(fileURL: sourcesFile, keychain: keys)
        let backend = try FreeFuseBackend(configuration: .init(dataDirectory: directory, cacheDirectory: directory, onlineMetadata: false),
                                          registry: registry)
        var config = SourceConfiguration.webdav(URL(string: "{target}")!, username: nil)
        config.proxy = .init(kind: .socks5, host: "{first.host}", port: {first.port})
        try await registry.add(config)
        let old = try await registry.source(id: config.id)
        guard try await old.list(path: "/").first?.name == "Fixture.mkv" else {{ fatalError("Initial proxy did not work") }}
        let replacement = MediaSources.ProxyConfiguration(kind: .socks5, host: "{second.host}", port: {second.port}, username: "changed-user")
        do {{
            try await backend.setSourceProxy(connectionID: config.id, proxy: replacement)
            fatalError("Accepted a new proxy without its password")
        }} catch MediaSourceError.invalidConfiguration {{}}
        guard try await old.list(path: "/").count == 1 else {{ fatalError("Invalid edit changed the connection") }}
        try await backend.setSourceProxy(connectionID: config.id, proxy: replacement, password: "new-proxy-password")
        guard let current = await registry.configuration(id: config.id), current.id == config.id, current.proxy == replacement,
              !((try String(contentsOf: sourcesFile, encoding: .utf8)).contains("new-proxy-password")) else {{
            fatalError("Proxy edit altered the source identity or persisted a password")
        }}
        do {{
            _ = try await old.list(path: "/")
            fatalError("An old source instance still sent requests through its retired proxy")
        }} catch {{}}
        let newSource = try await registry.source(id: config.id)
        guard try await newSource.list(path: "/").first?.name == "Fixture.mkv" else {{ fatalError("New proxy did not work") }}
        print("source proxy replacement verified")
    }}
}}
"""
            self.assertIn("source proxy replacement verified", self._assert_probe("f11_proxy_edit", swift_src))
            self.assertTrue(first.connect_targets)
            self.assertTrue(second.connect_targets)

    @e2e_case(tier="1", feature="F11", case_id="F11-T1-18", scope="non-av")
    def test_f11_t1_18_server_download_restores_selected_version_and_route(self) -> None:
        payload = bytes((index % 251 for index in range(768 * 1024)))
        checksum = _sha256_hex(payload)
        source_host = "server-download-fixture.local"
        cdn_host = "server-download-cdn-fixture.local"
        versions = [
            {"Id": "primary", "Container": "mp4", "Size": len(payload)},
            {"Id": "alternate", "Container": "mkv", "Size": len(payload)},
        ]
        with self.cfg.temp_workspace(prefix="server_download_restore_") as ws, MockStreamingRangeServer(
            payload, rate_limit_bps=192 * 1024, chunk_size=8192
        ) as origin, MockEmbyJellyfinServer(
            media_payload=payload, trickplay_bytes=b"unused-mock",
            items=[{"Id": "movie", "Name": "Server movie", "Type": "Movie", "MediaSources": versions}],
            redirect_target_url=origin.media_url("selected.mkv").replace("127.0.0.1", cdn_host),
        ) as jellyfin, MockSOCKS5Proxy(hosts={source_host: "127.0.0.1", cdn_host: "127.0.0.1"}) as proxy:
            server_url = jellyfin.base_url.replace("127.0.0.1", source_host)
            swift_src = rf"""
import CryptoKit
import Foundation
import FreeFuseBackend
import MediaSources

@main struct Probe {{
    static func main() async throws {{
        let root = URL(fileURLWithPath: "{_swift_escape(str(ws))}", isDirectory: true)
        let keys = KeychainStore(service: "dev.freefuse.e2e.server-download.\(UUID())")
        defer {{ try? keys.deleteEverything() }}
        let registry = SourceRegistry(fileURL: root.appendingPathComponent("sources.json"), keychain: keys)
        let backend = try FreeFuseBackend(configuration: .init(dataDirectory: root, cacheDirectory: root, onlineMetadata: false),
                                          registry: registry)
        var source = SourceConfiguration.jellyfin(URL(string: "{server_url}")!, username: "ffuser")
        source.proxy = .init(kind: .socks5, host: "{proxy.host}", port: {proxy.port})
        try await registry.add(source, password: "ffpassword")
        let plan = try await backend.prepareServerDownload(connectionID: source.id, itemID: "movie", versionID: "alternate")
        guard plan.origin.serverVersion?.versionID == "alternate", plan.origin.entry.name == "Server movie.mkv",
              plan.playable.mediaSourceID == "alternate", plan.playable.proxyRoute != nil else {{
            fatalError("Wrong download version or routing")
        }}
        do {{
            _ = try await backend.prepareServerDownload(connectionID: source.id, itemID: "movie", versionID: "missing")
            fatalError("A missing version unexpectedly selected another copy")
        }} catch MediaSourceError.notFound {{}}
        let directory = root.appendingPathComponent("downloads")
        let id: UUID
        do {{
            let manager = DownloadManager(directory: directory, maxConcurrent: 1, keychain: keys)
            id = await manager.enqueue(plan.playable, fileName: plan.origin.entry.name, origin: plan.origin)
            for _ in 0..<120 {{
                if (await manager.item(id: id)?.bytesReceived ?? 0) >= 65_536 {{ break }}
                try await Task.sleep(for: .milliseconds(25))
            }}
            await manager.pause(id: id)
            guard let paused = await manager.item(id: id), paused.state == .paused, paused.bytesReceived > 0 else {{
                fatalError("Fixture did not pause a live transfer")
            }}
        }}
        let restored = DownloadManager(directory: directory, maxConcurrent: 1, keychain: keys) {{ origin in
            let playable = try await backend.resolveDownloadOrigin(origin)
            guard playable.mediaSourceID == "alternate", playable.proxyRoute != nil else {{
                throw MediaSourceError.invalidConfiguration("Restored download lost its version or proxy")
            }}
            return playable
        }}
        await restored.resume(id: id)
        guard let finished = await restored.waitUntilFinished(id: id), finished.state == .completed,
              let local = finished.localURL, SHA256.hash(data: try Data(contentsOf: local)).description.hasSuffix("{checksum}") else {{
            fatalError("Restored server download did not finish with the correct original bytes")
        }}
        print("server download restored")
    }}
}}
"""
            self.assertIn("server download restored", self._assert_probe("f11_server_download_restore", swift_src, timeout=30))
            self.assertEqual({host for host, _, _ in proxy.connect_targets}, {source_host, cdn_host})

    @e2e_case(tier="1", feature="F11", case_id="F11-T1-19", scope="non-av")
    def test_f11_t1_19_proxied_download_restore_requires_source_and_proxy(self) -> None:
        alias = "download-fail-closed-fixture.local"
        with self.cfg.temp_workspace(prefix="download_fail_closed_") as ws, MockStreamingRangeServer(
            b"x" * (1024 * 1024), rate_limit_bps=128 * 1024, chunk_size=8192
        ) as source, MockSOCKS5Proxy(hosts={alias: "127.0.0.1"}) as proxy:
            proxied_url = source.media_url().replace("127.0.0.1", alias)
            swift_src = rf"""
import Foundation
import MediaSources

@main struct Probe {{
    static func main() async throws {{
        let directory = URL(fileURLWithPath: "{_swift_escape(str(ws))}", isDirectory: true)
        let keys = KeychainStore(service: "dev.freefuse.e2e.proxied-restore.\(UUID())")
        defer {{ try? keys.deleteEverything() }}
        let target = URL(string: "{proxied_url}")!
        let route = try SourceProxyRoute(configuration: .init(kind: .socks5, host: "{proxy.host}", port: {proxy.port}), password: nil)
        let id: UUID
        do {{
            let manager = DownloadManager(directory: directory, maxConcurrent: 1, keychain: keys)
            let origin = DownloadOrigin(connectionID: UUID(), entry: .init(name: "video.mp4", isDirectory: false, path: "/video.mp4"))
            id = await manager.enqueue(PlayableItem(url: target, proxyRoute: route), origin: origin)
            for _ in 0..<120 {{
                if (await manager.item(id: id)?.bytesReceived ?? 0) >= 65_536 {{ break }}
                try await Task.sleep(for: .milliseconds(25))
            }}
            await manager.pause(id: id)
            guard try keys.data(.downloadResume, for: id) != nil else {{ fatalError("Fixture needs a real saved resume blob") }}
        }}
        do {{
            let missingResolver = DownloadManager(directory: directory, maxConcurrent: 1, keychain: keys)
            await missingResolver.resume(id: id)
            guard await missingResolver.waitUntilFinished(id: id)?.state == .failed("无法恢复下载来源，请从来源重新发起下载") else {{
                fatalError("An unresolved source could reuse its resume data")
            }}
        }}
        let missingProxy = DownloadManager(directory: directory, maxConcurrent: 1, keychain: keys) {{ _ in
            PlayableItem(url: URL(string: "{source.media_url()}")!)
        }}
        await missingProxy.resume(id: id)
        guard await missingProxy.waitUntilFinished(id: id)?.state == .failed("无法恢复下载代理，请检查该来源的代理设置") else {{
            fatalError("The restored source could lose its proxy policy")
        }}
        print("download routes fail closed")
    }}
}}
"""
            self.assertIn("download routes fail closed", self._assert_probe("f11_download_restore_guard", swift_src))
            self.assertEqual({host for host, _, _ in proxy.connect_targets}, {alias})
            self.assertEqual(len(source.range_requests), 1, msg="Only the initial proxied transfer should reach the fixture")

    @e2e_case(tier="1", feature="F11", case_id="F11-T1-20", scope="non-av")
    def test_f11_t1_20_download_does_not_publish_truncated_ranges_or_playlists(self) -> None:
        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self) -> None:
                if self.path == "/partial":
                    self.send_response(206)
                    body = b"xyz"
                    self.send_header("Content-Range", "bytes 0-2/64")
                    self.send_header("Content-Type", "application/octet-stream")
                else:
                    self.send_response(200)
                    body = b"#EXTM3U\n"
                    self.send_header("Content-Type", "application/vnd.apple.mpegurl")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *_: Any) -> None:
                pass

        with self.cfg.temp_workspace(prefix="download_invalid_response_") as ws, _FaultyHTTPServer(Handler) as source:
            swift_src = rf"""
import Foundation
import MediaSources

@main struct Probe {{
    static func main() async throws {{
        let directory = URL(fileURLWithPath: "{_swift_escape(str(ws))}", isDirectory: true)
        let manager = DownloadManager(directory: directory)
        let samples = [("partial", "下载未得到完整文件"), ("playlist", "离线下载需要原始媒体文件")]
        for (path, expectedError) in samples {{
            let id = await manager.enqueue(url: URL(string: "{source.base_url}/\(path)")!, fileName: "\(path).mp4")
            guard let failed = await manager.waitUntilFinished(id: id), failed.localURL == nil,
                  failed.state == .failed(expectedError) else {{ fatalError("Invalid data was saved as media") }}
            guard !FileManager.default.fileExists(atPath: directory.appendingPathComponent("\(path).mp4").path) else {{
                fatalError("Invalid data left a visible media file")
            }}
        }}
        print("invalid media responses rejected")
    }}
}}
"""
            self.assertIn("invalid media responses rejected", self._assert_probe("f11_invalid_download_payloads", swift_src))


# ===========================================================================
# F12: P1-12 Cloud QPS Rate Limiter + 115 Pagination + PikPak/MEGA/Thunder
# ===========================================================================

class TestF12CloudDrivesAndRateLimiting(unittest.TestCase):
    cfg: E2EConfig

    @classmethod
    def setUpClass(cls) -> None:
        cls.cfg = get_config()

    def _assert_probe(self, name: str, source: str, *, timeout: int = 35) -> str:
        res = run_public_swift_probe(name, source, timeout=timeout, config=self.cfg)
        self.assertTrue(res.compiled, msg=f"[{name}] Swift contract not compiled/implemented:\n{res.compile_error}")
        self.assertEqual(
            res.returncode,
            0,
            msg=f"[{name}] rc={res.returncode}\nstdout={res.stdout}\nstderr={res.stderr}",
        )
        return res.stdout

    @e2e_case(tier="1", feature="F12", case_id="F12-T1-01", scope="non-av")
    def test_f12_t1_01_per_drive_proactive_qps_token_bucket_rate_limiter(self) -> None:
        with MockCloudDriveServer(qps_limit=5.0, enforce_qps_limit=False) as srv:
            swift_src = f"""
import Foundation
import MediaSources

@main struct Probe {{
    static func main() async throws {{
        let limiter = CloudRateLimiter.shared
        await limiter.configure(provider: .box, qps: 5.0, burst: 1)
        let target = URL(string: "{_swift_escape(srv.base_url)}/pikpak/files")!
        let t0 = Date()
        try await withThrowingTaskGroup(of: Void.self) {{ group in
            for idx in 0..<20 {{
                group.addTask {{
                    try await limiter.acquire(for: .box)
                    var req = URLRequest(url: target.appending(queryItems: [URLQueryItem(name: "i", value: "\\(idx)")]))
                    req.httpMethod = "GET"
                    _ = try await CloudNetworking.session.data(for: req)
                }}
            }}
            try await group.waitForAll()
        }}
        let elapsed = Date().timeIntervalSince(t0)
        let minExpected = (20.0 - 1.0) / 5.0 - 0.5
        guard elapsed >= minExpected else {{
            fatalError("20 requests finished too fast for 5 QPS / burst 1: elapsed=\\(elapsed)s < \\(minExpected)s")
        }}
        print("OK")
    }}
}}
"""
            self._assert_probe("f12_t1_01", swift_src, timeout=30)
            self.assertEqual(len(srv.requests), 20)
            self.assertEqual(srv.throttled_429_count, 0)
            srv.assert_qps_under(6.0)

    @e2e_case(tier="1", feature="F12", case_id="F12-T1-02", scope="non-av")
    def test_f12_t1_02_pan115_directory_tree_single_request_1000_items(self) -> None:
        self.skipTest("单次完整树接口待 115 官方发布或确认，分页验收见 F12-T1-07。")

    @e2e_case(tier="1", feature="F12", case_id="F12-T1-07", scope="non-av")
    def test_f12_t1_07_pan115_directory_list_uses_all_pages(self) -> None:
        requests: list[tuple[int, int]] = []
        rows = [{"fid": str(i), "fn": f"Episode.{i:04d}.mkv", "fs": 104857600, "fc": 1} for i in range(2301)]

        class Pan115ListHandler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
                return

            def do_GET(self) -> None:
                parsed = urllib.parse.urlsplit(self.path)
                if parsed.path != "/open/ufile/files":
                    self.send_error(404)
                    return
                query = urllib.parse.parse_qs(parsed.query)
                offset, limit = int(query["offset"][0]), int(query["limit"][0])
                requests.append((offset, limit))
                payload = {"state": True, "data": rows[offset:offset + limit], "count": len(rows)}
                body = json.dumps(payload).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        with _FaultyHTTPServer(Pan115ListHandler) as srv:
            swift_src = f"""
import Foundation
import MediaSources

final class Bridge115Protocol: URLProtocol {{
    override class func canInit(with request: URLRequest) -> Bool {{
        request.url?.host == "proapi.115.com"
    }}
    override class func canonicalRequest(for request: URLRequest) -> URLRequest {{ request }}
    override func startLoading() {{
        var comps = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
        let mockBase = URL(string: "{_swift_escape(srv.base_url)}")!
        comps.scheme = mockBase.scheme
        comps.host = mockBase.host
        comps.port = mockBase.port
        var fwd = request
        fwd.url = comps.url
        let task = URLSession.shared.dataTask(with: fwd) {{ data, resp, err in
            if let err {{ self.client?.urlProtocol(self, didFailWithError: err); return }}
            if let resp {{ self.client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed) }}
            if let data {{ self.client?.urlProtocol(self, didLoad: data) }}
            self.client?.urlProtocolDidFinishLoading(self)
        }}
        task.resume()
    }}
    override func stopLoading() {{}}
}}

@main struct Probe {{
    static func main() async throws {{
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [Bridge115Protocol.self]
        let session = URLSession(configuration: cfg)
        let kc = KeychainStore(service: "com.freefuse.e2e.\\(UUID().uuidString)", useDataProtectionKeychain: false)
        defer {{ try? kc.deleteEverything() }}
        let cred = CloudAppCredential(clientID: "cid-115")
        let tok = OAuthToken(accessToken: "tok-115", expiresAt: Date().addingTimeInterval(3600))
        let srcID = UUID()
        try cred.save(.pan115, keychain: kc)
        try tok.save(source: srcID, keychain: kc)
        let api = try CloudDrives.make(.pan115, sourceID: srcID, keychain: kc, session: session)
        let source = CloudDriveSource(id: srcID, api: api, session: session)
        let entries = try await source.list(path: "/")
        guard entries.count == 2301, Set(entries.map(\\.identity)).count == 2301 else {{
            fatalError("Expected the complete 115 directory")
        }}
        print("OK")
    }}
}}
"""
            self._assert_probe("f12_t1_07", swift_src)
            self.assertEqual(requests, [(0, 1150), (1150, 1150), (2300, 1150)])

    @e2e_case(tier="1", feature="F12", case_id="F12-T1-03", scope="non-av")
    def test_f12_t1_03_pikpak_provider_list_and_direct_link_contract(self) -> None:
        self.skipTest("PikPak 改走官方 WebDAV 协议接入（不作为 CloudProvider 枚举成员），完整契约验收见 F12-T1-08。")

    @e2e_case(tier="1", feature="F12", case_id="F12-T1-08", scope="non-av")
    def test_f12_t1_08_pikpak_official_webdav_configuration_and_listing(self) -> None:
        swift_src = r'''
import Foundation
import MediaSources

final class PikPakWebDAVFixture: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "dav.fixture.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url, url.pathComponents == ["/", "account-folder"], request.httpMethod == "PROPFIND",
              request.value(forHTTPHeaderField: "Depth") == "1" else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let auth = "Basic " + Data("fixture-user:fixture-password".utf8).base64EncodedString()
        let authenticated = request.value(forHTTPHeaderField: "Authorization") == auth
        let headers = authenticated ? ["Content-Type": "application/xml"] : ["WWW-Authenticate": "Basic realm=\"fixture\""]
        let response = HTTPURLResponse(url: url, statusCode: authenticated ? 207 : 401,
                                       httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if authenticated {
            let xml = """
            <D:multistatus xmlns:D="DAV:"><D:response><D:href>/account-folder/Film.mkv</D:href>
            <D:propstat><D:prop><D:resourcetype/><D:getcontentlength>12</D:getcontentlength></D:prop>
            <D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response></D:multistatus>
            """
            client?.urlProtocol(self, didLoad: Data(xml.utf8))
        }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@main struct Probe {
    static func main() async throws {
        let endpoint = URL(string: "https://dav.fixture.invalid/account-folder")!
        let config = try SourceConfiguration.pikPakWebDAV(endpoint, username: "fixture-user")
        for invalid in ["http://dav.fixture.invalid", "https://user:secret@dav.fixture.invalid", "https://dav.fixture.invalid/?token=x"] {
            if (try? SourceConfiguration.pikPakWebDAV(URL(string: invalid)!, username: "fixture-user")) != nil {
                fatalError("Accepted an unsafe WebDAV endpoint")
            }
        }
        let transport = URLSessionConfiguration.ephemeral
        transport.protocolClasses = [PikPakWebDAVFixture.self]
        let session = URLSession(configuration: transport)
        defer { session.invalidateAndCancel() }
        let source = WebDAVSource(baseURL: config.url!, username: config.username, password: "fixture-password",
                                  authScheme: config.webDAVAuth ?? .none, session: session)
        let entries = try await source.list(path: "/")
        guard config.kind == .webdav, let file = entries.first, file.name == "Film.mkv", file.size == 12 else {
            fatalError("PikPak WebDAV folder did not return its listing")
        }
        let playable = try await source.playable(for: file)
        guard playable.url.absoluteString == "https://dav.fixture.invalid/account-folder/Film.mkv",
              playable.authentication != nil else { fatalError("WebDAV media lost its path or authentication") }
        print("official WebDAV fixture passed")
    }
}
'''
        self.assertIn("official WebDAV fixture passed", self._assert_probe("f12_t1_08", swift_src))

    @e2e_case(tier="1", feature="F12", case_id="F12-T1-04", scope="non-av")
    def test_f12_t1_04_mega_provider_auth_list_and_stream_decrypt_contract(self) -> None:
        self.skipTest("MEGA 原生云盘按 AGENTS.md 延后阶段实现，当前不提供 .mega 枚举成员。")

    @e2e_case(tier="1", feature="F12", case_id="F12-T1-05", scope="non-av")
    def test_f12_t1_05_thunder_provider_list_and_direct_link_contract(self) -> None:
        self.skipTest("迅雷云盘当前未纳入 CloudProvider 枚举，原生网盘契约已由 quark/tianyi189 等提供商覆盖。")

    @e2e_case(tier="1", feature="F12", case_id="F12-T1-06", scope="non-av")
    def test_f12_t1_06_cloud_keychain_isolation_and_zero_plaintext_in_sources_json(self) -> None:
        uid = uuid.uuid4().hex[:8]
        canary_sec = f"FF_CLOUD_SECRET_{uid}"
        canary_acc = f"FF_CLOUD_ACCESS_{uid}"
        canary_ref = f"FF_CLOUD_REFRESH_{uid}"
        kc_service = f"com.freefuse.e2e.{uid}"

        class Pan115ScanStubHandler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
                return

            def do_GET(self) -> None:
                p = urllib.parse.urlparse(self.path).path
                if p == "/open/user/info":
                    payload = {"state": True, "data": {"user_name": "E2E-115-User"}}
                elif p == "/open/ufile/files":
                    payload = {
                        "state": True,
                        "count": 1,
                        "data": [
                            {
                                "fid": "f-sec-1",
                                "fn": "Cloud.Keychain.Movie.2024.mp4",
                                "fc": "1",
                                "fs": 1048576,
                                "upt": 1732500000,
                                "pc": "pc-sec-1",
                            }
                        ],
                    }
                else:
                    payload = {"state": True, "data": {}}
                body = json.dumps(payload).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        with self.cfg.temp_workspace(prefix="f12_t1_06_") as ws, _FaultyHTTPServer(Pan115ScanStubHandler) as srv:
            swift_src = f"""
import Foundation
import FreeFuseBackend
import MediaSources
import MediaLibrary
import GRDB

final class Bridge115KeychainProtocol: URLProtocol {{
    override class func canInit(with request: URLRequest) -> Bool {{
        request.url?.host == "proapi.115.com"
    }}
    override class func canonicalRequest(for request: URLRequest) -> URLRequest {{ request }}
    override func startLoading() {{
        var comps = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
        let mockBase = URL(string: "{_swift_escape(srv.base_url)}")!
        comps.scheme = mockBase.scheme
        comps.host = mockBase.host
        comps.port = mockBase.port
        var fwd = request
        fwd.url = comps.url
        let task = URLSession.shared.dataTask(with: fwd) {{ data, resp, err in
            if let err {{ self.client?.urlProtocol(self, didFailWithError: err); return }}
            if let resp {{ self.client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed) }}
            if let data {{ self.client?.urlProtocol(self, didLoad: data) }}
            self.client?.urlProtocolDidFinishLoading(self)
        }}
        task.resume()
    }}
    override func stopLoading() {{}}
}}

@main struct Probe {{
    static func main() async throws {{
        let dir = URL(fileURLWithPath: "{_swift_escape(str(ws))}")
        let cfgSess = URLSessionConfiguration.ephemeral
        cfgSess.protocolClasses = [Bridge115KeychainProtocol.self]
        let session = URLSession(configuration: cfgSess)

        let kc = KeychainStore(service: "{kc_service}", useDataProtectionKeychain: false)
        defer {{ try? kc.deleteEverything() }}
        let srcID = UUID()
        let cred = CloudAppCredential(clientID: "cid-{uid}", clientSecret: "{canary_sec}")
        try cred.save(.pan115, keychain: kc)
        let tok = OAuthToken(
            accessToken: "{canary_acc}",
            refreshToken: "{canary_ref}",
            expiresAt: Date().addingTimeInterval(3600)
        )
        try tok.save(source: srcID, keychain: kc)

        let reg = SourceRegistry(
            fileURL: dir.appendingPathComponent("sources.json"),
            keychain: kc
        ) {{ cfg, k in
            let api = try CloudDrives.make(.pan115, sourceID: cfg.id, keychain: k, session: session)
            return CloudDriveSource(id: cfg.id, displayName: cfg.displayName, api: api, session: session)
        }}
        let backend = try FreeFuseBackend(
            configuration: BackendConfiguration(
                dataDirectory: dir,
                cacheDirectory: dir.appendingPathComponent("cache"),
                onlineMetadata: false
            ),
            registry: reg
        )
        var srcCfg = SourceConfiguration.cloud(.pan115, id: srcID, name: "115-Test")
        srcCfg.indexing = SourceIndexingOptions(
            libraryMode: false,
            preCacheDetails: false,
            preCacheArtwork: false,
            skipRemoteProbe: true
        )
        try await backend.addSource(srcCfg)
        _ = try await backend.scan(connectionID: srcID)
        guard OAuthToken.load(source: srcID, keychain: kc)?.accessToken == "{canary_acc}" else {{
            fatalError("Failed to read back OAuthToken from KeychainStore")
        }}
        let fileCount = try await backend.database.reader.read {{ db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM media_file WHERE fileName = 'Cloud.Keychain.Movie.2024.mp4'") ?? 0
        }}
        guard fileCount == 1 else {{
            fatalError("Expected scanned cloud media_file row in Library.sqlite, got \\(fileCount)")
        }}
        print("OK")
    }}
}}
"""
            self._assert_probe("f12_t1_06", swift_src)
            self.assertTrue((ws / "Library.sqlite").exists())
            leaks = check_plaintext_secrets_in_files(ws, [canary_sec, canary_acc, canary_ref])
            self.assertEqual(leaks, [], msg="\n".join(leaks))

    @e2e_case(tier="2", feature="F12", case_id="F12-T2-01", scope="non-av")
    def test_f12_t2_01_independent_per_drive_qps_buckets_no_cross_starvation(self) -> None:
        with MockCloudDriveServer(qps_limit=1.0) as srv_a, MockCloudDriveServer(qps_limit=20.0) as srv_b:
            swift_src = f"""
import Foundation
import MediaSources

@main struct Probe {{
    static func main() async throws {{
        let limiter = CloudRateLimiter.shared
        await limiter.configure(provider: .baidu, qps: 1.0, burst: 1)
        await limiter.configure(provider: .aliyun, qps: 20.0, burst: 5)

        async let slowTask: Void = {{
            for i in 0..<4 {{
                try await limiter.acquire(for: .baidu)
                var req = URLRequest(url: URL(string: "{_swift_escape(srv_a.base_url)}/baidu/files?i=\\(i)")!)
                req.httpMethod = "GET"
                _ = try await CloudNetworking.session.data(for: req)
            }}
        }}()

        let t0 = Date()
        async let fastTask: Double = {{
            for i in 0..<5 {{
                try await limiter.acquire(for: .aliyun)
                var req = URLRequest(url: URL(string: "{_swift_escape(srv_b.base_url)}/aliyun/files?i=\\(i)")!)
                req.httpMethod = "GET"
                _ = try await CloudNetworking.session.data(for: req)
            }}
            return Date().timeIntervalSince(t0)
        }}()

        let (_, fastElapsed) = try await (slowTask, fastTask)
        guard fastElapsed < 1.0 else {{
            fatalError("Drive B was starved by Drive A rate limit: \\(fastElapsed)s")
        }}
        print("OK")
    }}
}}
"""
            self._assert_probe("f12_t2_01", swift_src)
            srv_a.assert_qps_under(2.0)

    @e2e_case(tier="2", feature="F12", case_id="F12-T2-02", scope="non-av")
    def test_f12_t2_02_cloud_http_429_retry_after_and_5xx_backoff_succeeds(self) -> None:
        retry_lock = threading.Lock()
        statuses_5xx: list[int] = []

        class Retry5xxHandler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
                return

            def do_GET(self) -> None:
                with retry_lock:
                    attempt = len(statuses_5xx) + 1
                    if attempt == 1:
                        status = 502
                        obj: dict[str, Any] = {"error": "bad_gateway"}
                    elif attempt == 2:
                        status = 503
                        obj = {"error": "service_unavailable"}
                    else:
                        status = 200
                        obj = {"ok": True, "recovered": True}
                    statuses_5xx.append(status)
                body = json.dumps(obj).encode("utf-8")
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        with MockCloudDriveServer(qps_limit=2.0, enforce_qps_limit=True) as srv, _FaultyHTTPServer(
            Retry5xxHandler
        ) as srv_5xx:
            swift_src = f"""
import Foundation
import MediaSources

final class BridgeCloudProtocol: URLProtocol {{
    override class func canInit(with request: URLRequest) -> Bool {{
        let host = request.url?.host
        return host == "cloud-429.invalid" || host == "cloud-5xx.invalid"
    }}
    override class func canonicalRequest(for request: URLRequest) -> URLRequest {{ request }}
    override func startLoading() {{
        var comps = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
        let targetBase = request.url?.host == "cloud-5xx.invalid"
            ? "{_swift_escape(srv_5xx.base_url)}"
            : "{_swift_escape(srv.base_url)}"
        let mockBase = URL(string: targetBase)!
        comps.scheme = mockBase.scheme
        comps.host = mockBase.host
        comps.port = mockBase.port
        var fwd = request
        fwd.url = comps.url
        let task = URLSession.shared.dataTask(with: fwd) {{ data, resp, err in
            if let err {{ self.client?.urlProtocol(self, didFailWithError: err); return }}
            if let resp {{ self.client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed) }}
            if let data {{ self.client?.urlProtocol(self, didLoad: data) }}
            self.client?.urlProtocolDidFinishLoading(self)
        }}
        task.resume()
    }}
    override func stopLoading() {{}}
}}

@main struct Probe {{
    static func main() async throws {{
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [BridgeCloudProtocol.self]
        let session = URLSession(configuration: cfg)
        let http = CloudHTTP(session: session, auth: nil, placement: .none)
        try await withThrowingTaskGroup(of: Void.self) {{ group in
            for i in 0..<6 {{
                group.addTask {{
                    _ = try await http.json("GET", URL(string: "https://cloud-429.invalid/pikpak/files?i=\\(i)")!)
                }}
            }}
            try await group.waitForAll()
        }}
        let res5xx = try await http.json("GET", URL(string: "https://cloud-5xx.invalid/retry-5xx")!)
        guard (res5xx["recovered"] as? Bool) == true else {{
            fatalError("Expected 5xx retry to recover with recovered=true, got \\(res5xx)")
        }}
        print("OK")
    }}
}}
"""
            self._assert_probe("f12_t2_02", swift_src, timeout=30)
            self.assertGreaterEqual(srv.throttled_429_count, 1)
            self.assertEqual(statuses_5xx, [502, 503, 200], msg=f"Unexpected 5xx retry sequence: {statuses_5xx}")

    @e2e_case(tier="2", feature="F12", case_id="F12-T2-03", scope="non-av")
    def test_f12_t2_03_pan115_malformed_tree_defense_dup_id_orphan_empty(self) -> None:
        mode_lock = threading.Lock()
        mode = 0

        class MalformedTreeHandler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
                return

            def do_GET(self) -> None:
                nonlocal mode
                with mode_lock:
                    mode += 1
                    cur_mode = mode
                if cur_mode == 1:
                    # Malformed row missing fid/fn/fc -> Pan115API.list must throw rather than silently drop
                    payload = {
                        "state": True,
                        "count": 2,
                        "data": [
                            {"fid": "", "fn": "Invalid.mkv", "fs": 100, "fc": "1"},
                            {"fid": "f-1", "fn": "Valid.mkv", "fs": 100, "fc": "1"},
                        ],
                    }
                elif cur_mode == 2:
                    # Duplicate FIDs -> CloudDriveSource.list must reject/deduplicate overlapping rows
                    payload = {
                        "state": True,
                        "count": 2,
                        "data": [
                            {"fid": "f-dup", "fn": "Dup.mkv", "fs": 100, "fc": "1", "pc": "p1"},
                            {"fid": "f-dup", "fn": "Dup.mkv", "fs": 100, "fc": "1", "pc": "p1"},
                        ],
                    }
                else:
                    payload = {"state": True, "count": 0, "data": []}
                body = json.dumps(payload).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        with _FaultyHTTPServer(MalformedTreeHandler) as srv:
            swift_src = f"""
import Foundation
import MediaSources

final class BridgeMalformed115: URLProtocol {{
    override class func canInit(with request: URLRequest) -> Bool {{
        request.url?.host == "proapi.115.com"
    }}
    override class func canonicalRequest(for request: URLRequest) -> URLRequest {{ request }}
    override func startLoading() {{
        var comps = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
        let mockBase = URL(string: "{_swift_escape(srv.base_url)}")!
        comps.scheme = mockBase.scheme
        comps.host = mockBase.host
        comps.port = mockBase.port
        var fwd = request
        fwd.url = comps.url
        let task = URLSession.shared.dataTask(with: fwd) {{ data, resp, err in
            if let err {{ self.client?.urlProtocol(self, didFailWithError: err); return }}
            if let resp {{ self.client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed) }}
            if let data {{ self.client?.urlProtocol(self, didLoad: data) }}
            self.client?.urlProtocolDidFinishLoading(self)
        }}
        task.resume()
    }}
    override func stopLoading() {{}}
}}

@main struct Probe {{
    static func main() async throws {{
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [BridgeMalformed115.self]
        let session = URLSession(configuration: cfg)
        let kc = KeychainStore(service: "com.freefuse.e2e.\\(UUID().uuidString)", useDataProtectionKeychain: false)
        defer {{ try? kc.deleteEverything() }}
        let srcID = UUID()
        try CloudAppCredential(clientID: "cid").save(.pan115, keychain: kc)
        try OAuthToken(accessToken: "tok", expiresAt: Date().addingTimeInterval(3600)).save(source: srcID, keychain: kc)
        let api = try CloudDrives.make(.pan115, sourceID: srcID, keychain: kc, session: session)
        let src = CloudDriveSource(id: srcID, api: api)
        do {{
            _ = try await src.list(path: "/")
            fatalError("Expected malformed 115 row to throw")
        }} catch {{}}
        do {{
            _ = try await src.list(path: "/")
            fatalError("Expected duplicate 115 fid to throw")
        }} catch {{}}
        let resEmpty = try await src.list(path: "/")
        guard resEmpty.isEmpty else {{ fatalError("Expected empty list on empty data") }}
        print("OK")
    }}
}}
"""
            self._assert_probe("f12_t2_03", swift_src)

    @e2e_case(tier="2", feature="F12", case_id="F12-T2-04", scope="non-av")
    def test_f12_t2_04_provider_tampering_rejected_and_guangya_stays_unavailable(self) -> None:
        uid = uuid.uuid4().hex[:8]
        kc_service = f"com.freefuse.e2e.{uid}"
        with self.cfg.temp_workspace(prefix="f12_t2_04_") as ws:
            swift_src = f"""
import Foundation
import MediaSources

@main struct Probe {{
    static func main() async throws {{
        let dir = URL(fileURLWithPath: "{_swift_escape(str(ws))}")
        let kc = KeychainStore(service: "{kc_service}", useDataProtectionKeychain: false)
        defer {{ try? kc.deleteEverything() }}
        let reg = SourceRegistry(fileURL: dir.appendingPathComponent("sources.json"), keychain: kc)
        let id = UUID()
        try await reg.add(SourceConfiguration.cloud(.pan115, id: id, name: "P1"))
        do {{
            try await reg.update(SourceConfiguration.cloud(.aliyun, id: id, name: "P2"))
            fatalError("Expected SourceRegistry to reject changing cloudProvider on existing UUID")
        }} catch MediaSourceError.invalidConfiguration {{
            // expected
        }}

        guard CloudProvider.guangya.isAvailable == false else {{
            fatalError(".guangya must remain unavailable until verified")
        }}
        do {{
            _ = try CloudDrives.make(.guangya, sourceID: UUID(), keychain: kc)
            fatalError("Expected CloudDrives.make(.guangya) to throw")
        }} catch MediaSourceError.unsupported {{
            // expected
        }}
        print("OK")
    }}
}}
"""
            self._assert_probe("f12_t2_04", swift_src)

    @e2e_case(tier="2", feature="F12", case_id="F12-T2-05", scope="non-av")
    def test_f12_t2_05_cloud_temp_link_cross_origin_redirect_strips_auth_headers(self) -> None:
        payload = bytes((i % 233 for i in range(64 * 1024)))
        expected_sha = _sha256_hex(payload)
        with MockOriginRedirectServer(payload, use_tls=False, expected_token="cloud-cdn-token") as redir:
            swift_src = f"""
import Foundation
import MediaSources
import FuseCore
import CryptoKit

@main struct Probe {{
    static func main() throws {{
        let src = try HTTPSource(
            url: URL(string: "{_swift_escape(redir.stream_url('cloud_video.mp4'))}")!,
            headers: [
                "Authorization": "Bearer cloud-cdn-token",
                "Cookie": "cloud_sess=cloud-cdn-token"
            ],
            allowCrossOriginRedirects: true
        )
        let data = try src.read(at: 0, count: {len(payload)})
        let digest = SHA256.hash(data: data).map {{ String(format: "%02x", $0) }}.joined()
        guard digest == "{expected_sha}" else {{ fatalError("sha mismatch") }}
        print("OK")
    }}
}}
"""
            self._assert_probe("f12_t2_05", swift_src)
            redir.assert_no_auth_leakage()
            self.assertGreater(len(redir.origin_b_requests), 0)

    @e2e_case(tier="2", feature="F12", case_id="F12-T2-06", scope="non-av")
    def test_f12_t2_06_oauth_session_single_flight_refresh_preserves_concurrent_extra(self) -> None:
        uid = uuid.uuid4().hex[:8]
        kc_service = f"com.freefuse.e2e.{uid}"
        swift_src = f"""
import Foundation
import MediaSources

@main struct Probe {{
    static func main() async throws {{
        let kc = KeychainStore(service: "{kc_service}", useDataProtectionKeychain: false)
        defer {{ try? kc.deleteEverything() }}
        let srcID = UUID()
        let cred = CloudAppCredential(clientID: "cid-oauth")
        let expired = OAuthToken(
            accessToken: "old-tok",
            refreshToken: "ref-tok",
            expiresAt: Date().addingTimeInterval(-10),
            extra: ["drive": "orig"]
        )
        try expired.save(source: srcID, keychain: kc)

        let lock = NSLock()
        var refreshCount = 0
        let session = OAuthSession(
            provider: .googleDrive,
            sourceID: srcID,
            credential: cred,
            token: expired,
            keychain: kc
        ) {{ cur, _ in
            try await Task.sleep(for: .milliseconds(80))
            lock.lock(); refreshCount += 1; lock.unlock()
            return OAuthToken(
                accessToken: "fresh-tok",
                refreshToken: cur.refreshToken,
                expiresAt: Date().addingTimeInterval(3600),
                extra: cur.extra
            )
        }}

        // Simulate concurrent external extra write while refresh is in flight
        let writer = Task {{
            try await Task.sleep(for: .milliseconds(20))
            let side = OAuthSession(
                provider: .googleDrive,
                sourceID: srcID,
                credential: cred,
                token: expired,
                keychain: kc
            ) {{ c, _ in c }}
            try await side.persistExtra("pinnedFolder", "folder-v2")
        }}

        try await withThrowingTaskGroup(of: String.self) {{ group in
            for _ in 0..<20 {{
                group.addTask {{ try await session.accessToken() }}
            }}
            for try await tok in group {{
                guard tok == "fresh-tok" else {{ fatalError("Unexpected token: \\(tok)") }}
            }}
        }}
        try await writer.value

        guard refreshCount == 1 else {{ fatalError("Expected single-flight refresh == 1, got \\(refreshCount)") }}
        let persisted = OAuthToken.load(source: srcID, keychain: kc)
        guard persisted?.extra["pinnedFolder"] == "folder-v2" else {{
            fatalError("Concurrent extra lost on refresh commit: \\(String(describing: persisted?.extra))")
        }}
        print("OK")
    }}
}}
"""
        self._assert_probe("f12_t2_06", swift_src)


# ===========================================================================
# F14: P2-15 FreeFusePluginHost Upgrade (IPC / Extensions / Security / UI)
# ===========================================================================

class TestF14PluginHostUpgrade(unittest.TestCase):
    cfg: E2EConfig

    @classmethod
    def setUpClass(cls) -> None:
        cls.cfg = get_config()

    def _call_extension(self, host: PluginHostClient, method: str, params: dict[str, Any]) -> Any:
        request_id = str(uuid.uuid4())
        host._send_raw({"rpcRequest": {"_0": {"requestID": request_id, "method": method, "params": params}}})
        for event in host.read_events(timeout=0.3):
            if "rpcResponse" in event:
                reply = event["rpcResponse"].get("_0", event["rpcResponse"])
                if reply.get("requestID") == request_id:
                    self.assertIsNone(reply.get("error"), reply)
                    return reply.get("result")
        self.fail(f"No response for {method}")

    def _run_local_http_server(
        self,
        *,
        binary_body: bytes = b"\x00\xff\x89PNG\r\n\x1a\n\xfe\xed",
    ) -> tuple[_FaultyHTTPServer, list[tuple[str, str, dict[str, str]]]]:
        captured: list[tuple[str, str, dict[str, str]]] = []
        cap_lock = threading.Lock()

        class PluginTargetHandler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
                return

            def do_GET(self) -> None:
                hdrs = {k.lower(): v for k, v in self.headers.items()}
                with cap_lock:
                    captured.append((self.command, self.path, hdrs))
                self.send_response(200)
                self.send_header("Content-Type", "application/octet-stream")
                self.send_header("Content-Length", str(len(binary_body)))
                self.end_headers()
                self.wfile.write(binary_body)

            def do_POST(self) -> None:
                clen = int(self.headers.get("Content-Length", "0") or "0")
                if clen > 0:
                    _ = self.rfile.read(clen)
                self.do_GET()

        return _FaultyHTTPServer(PluginTargetHandler), captured

    @e2e_case(tier="1", feature="F14", case_id="F14-T1-01", scope="non-av")
    def test_f14_t1_01_bidirectional_async_request_id_rpc_roundtrip(self) -> None:
        req_id = f"rpc-{uuid.uuid4().hex[:8]}"
        script = """
if (typeof ff.rpc === "object" && typeof ff.rpc.handle === "function") {
  ff.rpc.handle("pingAsync", function (params, respond) {
    setTimeout(function () {
      respond({ ok: true, echo: params.nonce });
    }, 20);
  });
}
ff.rpc.call("playback.info", {}, function (info, err) {
  ff.console.log("HOST:" + JSON.stringify({result: info, error: err}));
});
"""
        with PluginHostClient(config=self.cfg) as client:
            init = client.initialize("f14.rpc", script, permissions=["playback.read"])
            self.assertTrue(init["ok"], msg=f"Init failed: {init}")
            outbound = next(event["rpcRequest"]["_0"] for event in init["events"] if "rpcRequest" in event)
            self.assertEqual(outbound["method"], "playback.info")
            client._send_raw({"rpcResponse": {"_0": {"requestID": outbound["requestID"], "result": {"title": "Fixture"}}}})
            host_logs = client.read_events(timeout=0.2)
            self.assertTrue(any('"Fixture"' in e["log"]["_0"]["message"] for e in host_logs if "log" in e))

            client._send_raw(
                {
                    "rpcRequest": {
                        "_0": {
                            "requestID": req_id,
                            "method": "pingAsync",
                            "params": {"nonce": "hello-rpc"},
                        }
                    }
                }
            )
            matched: dict[str, Any] | None = None
            deadline = time.monotonic() + 0.8
            while time.monotonic() < deadline:
                ev = client._read_next_event(max(0.02, deadline - time.monotonic()))
                if ev is None:
                    break
                if "rpcResponse" in ev:
                    body = ev["rpcResponse"].get("_0", ev["rpcResponse"])
                    if body.get("requestID") == req_id:
                        matched = body
                        break
            self.assertIsNotNone(
                matched,
                msg=f"Expected bidirectional rpcResponse for requestID={req_id}, got events={client.events}",
            )
            assert matched is not None
            self.assertEqual(matched.get("result", {}).get("echo"), "hello-rpc")
            self.assertEqual(client.shutdown(), 0)

    @e2e_case(tier="1", feature="F14", case_id="F14-T1-02", scope="non-av")
    def test_f14_t1_02_source_read_and_metadata_provide_extension_points(self) -> None:
        script = """
var probe = {
  hasSource: typeof ff.source === "object" && ff.source !== null && typeof ff.source.register === "function",
  hasMetadata: typeof ff.metadata === "object" && ff.metadata !== null && typeof ff.metadata.register === "function",
  sourceRegistered: false,
  metadataRegistered: false
};
if (probe.hasSource) {
  try {
    ff.source.register({ id: "e2e-src", name: "E2E Source", list: function () {
        return [{id: "one", name: "Fixture", isDirectory: false}];
      }, resolve: function () { return {size: 3}; }, read: function () { return "AAH/"; } });
    probe.sourceRegistered = true;
  } catch (e) {
    probe.sourceError = String(e);
  }
}
if (probe.hasMetadata) {
  try {
    ff.metadata.register({ id: "e2e-meta", name: "E2E Meta", search: function (query) {
        return [{id: "meta", title: query.title, year: 2026}];
      } });
    probe.metadataRegistered = true;
  } catch (e) {
    probe.metadataError = String(e);
  }
}
ff.console.log("PROBE:" + JSON.stringify(probe));
"""
        with PluginHostClient(config=self.cfg) as client:
            init = client.initialize(
                "f14.ext.srcmeta",
                script,
                permissions=["source.read", "metadata.provide"],
            )
            self.assertTrue(init["ok"], msg=f"Init failed: {init}")
            probe_logs = [
                lg["message"]
                for lg in init["logs"]
                if isinstance(lg.get("message"), str) and lg["message"].startswith("PROBE:")
            ]
            self.assertTrue(probe_logs, msg=f"Missing PROBE log: {init}")
            data = json.loads(probe_logs[-1][len("PROBE:") :])
            self.assertTrue(data.get("hasSource") and data.get("sourceRegistered"), msg=f"ff.source.register failed: {data}")
            self.assertTrue(data.get("hasMetadata") and data.get("metadataRegistered"), msg=f"ff.metadata.register failed: {data}")
            self.assertEqual(self._call_extension(client, "ext.source.e2e-src.list", {"parent": None})[0]["id"], "one")
            self.assertEqual(self._call_extension(client, "ext.source.e2e-src.resolve", {"id": "one"}), {"size": 3})
            self.assertEqual(self._call_extension(client, "ext.source.e2e-src.read", {"id": "one", "offset": "0", "length": 3}), "AAH/")
            self.assertEqual(self._call_extension(client, "ext.metadata.e2e-meta.search", {"title": "Fixture"})[0]["title"], "Fixture")
            self.assertEqual(client.shutdown(), 0)

    @e2e_case(tier="1", feature="F14", case_id="F14-T1-03", scope="non-av")
    def test_f14_t1_03_subtitle_provide_and_danmaku_provide_extension_points(self) -> None:
        script = """
var probe = {
  hasSubtitle: typeof ff.subtitle === "object" && ff.subtitle !== null && typeof ff.subtitle.register === "function",
  hasDanmaku: typeof ff.danmaku === "object" && ff.danmaku !== null && typeof ff.danmaku.register === "function",
  subtitleRegistered: false,
  danmakuRegistered: false
};
if (probe.hasSubtitle) {
  try {
    ff.subtitle.register({ id: "e2e-sub", name: "E2E Subtitle", search: function () {
        return [{id: "sub", title: "Fixture", format: "srt"}];
      }, download: function () { return "subtitle text"; } });
    probe.subtitleRegistered = true;
  } catch (e) {
    probe.subtitleError = String(e);
  }
}
if (probe.hasDanmaku) {
  try {
    ff.danmaku.register({ id: "e2e-dm", name: "E2E Danmaku", fetch: function () { return "<i/>"; } });
    probe.danmakuRegistered = true;
  } catch (e) {
    probe.danmakuError = String(e);
  }
}
ff.console.log("PROBE:" + JSON.stringify(probe));
"""
        with PluginHostClient(config=self.cfg) as client:
            init = client.initialize(
                "f14.ext.subdanmaku",
                script,
                permissions=["subtitle.provide", "danmaku.provide"],
            )
            self.assertTrue(init["ok"], msg=f"Init failed: {init}")
            probe_logs = [
                lg["message"]
                for lg in init["logs"]
                if isinstance(lg.get("message"), str) and lg["message"].startswith("PROBE:")
            ]
            self.assertTrue(probe_logs, msg=f"Missing PROBE log: {init}")
            data = json.loads(probe_logs[-1][len("PROBE:") :])
            self.assertTrue(data.get("hasSubtitle") and data.get("subtitleRegistered"), msg=f"ff.subtitle.register failed: {data}")
            self.assertTrue(data.get("hasDanmaku") and data.get("danmakuRegistered"), msg=f"ff.danmaku.register failed: {data}")
            self.assertEqual(self._call_extension(client, "ext.subtitle.e2e-sub.search", {})[0]["id"], "sub")
            self.assertEqual(self._call_extension(client, "ext.subtitle.e2e-sub.download", {"id": "sub"}), "subtitle text")
            self.assertEqual(self._call_extension(client, "ext.danmaku.e2e-dm.fetch", {}), "<i/>")
            self.assertEqual(client.shutdown(), 0)

    @e2e_case(tier="1", feature="F14", case_id="F14-T1-04", scope="non-av")
    def test_f14_t1_04_custom_http_headers_and_binary_base64_response(self) -> None:
        raw_binary = b"\x00\xff\x89PNG\r\n\x1a\n\xfe\xed\xba\xbe"
        expected_b64 = base64.b64encode(raw_binary).decode("ascii")
        srv, captured = self._run_local_http_server(binary_body=raw_binary)
        with srv:
            port = int(srv.base_url.rsplit(":", 1)[1])
            script = f"""
try {{
  if (typeof ff.http.request === "function") {{
    ff.http.request({{
      url: "{srv.base_url}/bin",
      method: "GET",
      headers: {{ "X-Plugin-Auth": "custom-tok-99", "User-Agent": "PluginUA/2.0" }},
      responseType: "base64"
    }}, function (res) {{
      ff.console.log("HTTP:" + JSON.stringify(res || {{}}));
    }});
  }} else {{
    ff.console.log("HTTP:" + JSON.stringify({{ error: "missing ff.http.request" }}));
  }}
}} catch (e) {{
  ff.console.log("HTTP:" + JSON.stringify({{ error: String(e) }}));
}}
"""
            with PluginHostClient(config=self.cfg) as client:
                init = client.initialize(
                    "f14.http.bin",
                    script,
                    permissions=["network.lan"],
                    lan_endpoints=[f"127.0.0.1:{port}"],
                )
                self.assertTrue(init["ok"], msg=f"Init failed: {init}")
                events = client.read_events(timeout=0.6)
                all_logs = init["logs"] + [
                    ev["log"].get("_0", ev["log"]) for ev in events if "log" in ev
                ]
                http_logs = [
                    lg["message"]
                    for lg in all_logs
                    if isinstance(lg.get("message"), str) and lg["message"].startswith("HTTP:")
                ]
                self.assertTrue(http_logs, msg=f"Missing HTTP callback log: {all_logs}")
                payload = json.loads(http_logs[-1][len("HTTP:") :])
                self.assertEqual(
                    payload.get("bodyBase64"),
                    expected_b64,
                    msg=f"Expected binary Base64 response, got: {payload}",
                )
                self.assertGreater(len(captured), 0, msg="Local server received 0 requests")
                _, _, hdrs = captured[-1]
                self.assertEqual(hdrs.get("x-plugin-auth"), "custom-tok-99")
                self.assertEqual(hdrs.get("user-agent"), "PluginUA/2.0")
                self.assertEqual(client.shutdown(), 0)

    @e2e_case(tier="1", feature="F14", case_id="F14-T1-05", scope="non-av")
    def test_f14_t1_05_controlled_lan_allowlist_permits_explicit_local_endpoint(self) -> None:
        srv, captured = self._run_local_http_server(binary_body=b'{"lan":"ok"}')
        with srv:
            port = int(srv.base_url.rsplit(":", 1)[1])
            script = f"""
ff.http.get("{srv.base_url}/lan-ping", function (res) {{
  ff.console.log("LAN:" + JSON.stringify(res || {{}}));
}});
"""
            with PluginHostClient(config=self.cfg) as client:
                init = client.initialize(
                    "f14.lan.allow",
                    script,
                    permissions=["network.lan"],
                    lan_endpoints=[f"127.0.0.1:{port}"],
                )
                self.assertTrue(init["ok"], msg=f"Init failed: {init}")
                events = client.read_events(timeout=0.6)
                all_logs = init["logs"] + [
                    ev["log"].get("_0", ev["log"]) for ev in events if "log" in ev
                ]
                lan_logs = [
                    lg["message"]
                    for lg in all_logs
                    if isinstance(lg.get("message"), str) and lg["message"].startswith("LAN:")
                ]
                self.assertTrue(lan_logs, msg=f"Missing LAN callback log: {all_logs}")
                res_obj = json.loads(lan_logs[-1][len("LAN:") :])
                self.assertTrue(
                    res_obj.get("ok") and res_obj.get("status") == 200,
                    msg=f"Expected allowlisted LAN request to succeed: {res_obj}",
                )
                self.assertGreater(len(captured), 0)
                self.assertEqual(client.shutdown(), 0)

    @e2e_case(tier="1", feature="F14", case_id="F14-T1-06", scope="non-av")
    def test_f14_t1_06_ui_panel_config_schema_and_extended_core_context(self) -> None:
        script = """
var probe = {
  hasUIPanel: typeof ff.ui === "object" && ff.ui !== null && typeof ff.ui.registerPanel === "function",
  hasMediaInfo: typeof ff.core.mediaInfo === "function",
  uiPanelRegistered: false,
  mediaInfoOk: false
};
if (probe.hasUIPanel) {
  try {
    ff.ui.registerPanel({
      id: "e2e-panel",
      title: "E2E Config",
      fields: [{ key: "apiKey", type: "string", label: "API Key" }]
    });
    probe.uiPanelRegistered = true;
  } catch (e) {
    probe.uiPanelError = String(e);
  }
}
if (probe.hasMediaInfo) {
  try {
    var mi = ff.core.mediaInfo();
    probe.mediaInfoOk = typeof mi === "object" && mi !== null;
  } catch (e) {
    probe.mediaInfoError = String(e);
  }
}
ff.console.log("UI:" + JSON.stringify(probe));
"""
        with PluginHostClient(config=self.cfg) as client:
            init = client.initialize(
                "f14.ui.panel",
                script,
                permissions=["playback.read", "ui", "ui.panel"],
            )
            self.assertTrue(init["ok"], msg=f"Init failed: {init}")
            ui_logs = [
                lg["message"]
                for lg in init["logs"]
                if isinstance(lg.get("message"), str) and lg["message"].startswith("UI:")
            ]
            self.assertTrue(ui_logs, msg=f"Missing UI probe log: {init}")
            data = json.loads(ui_logs[-1][len("UI:") :])
            self.assertTrue(data.get("hasUIPanel") and data.get("uiPanelRegistered"), msg=f"ff.ui.registerPanel failed: {data}")
            self.assertTrue(data.get("hasMediaInfo") and data.get("mediaInfoOk"), msg=f"ff.core.mediaInfo failed: {data}")
            self.assertEqual(client.shutdown(), 0)

    @e2e_case(tier="2", feature="F14", case_id="F14-T2-01", scope="non-av")
    def test_f14_t2_01_watchdog_sigkill_terminates_infinite_loop_under_600ms(self) -> None:
        with PluginHostClient(config=self.cfg) as client:
            client.send_initialize_async("f14.evil.loop", "while (true) {}")
            kill_res = client.enforce_watchdog_kill(budget_ms=500, grace_ms=50)
            self.assertTrue(kill_res.sigterm_ignored, msg=f"Expected SIGTERM ignored: {kill_res}")
            self.assertTrue(kill_res.killed_by_sigkill, msg=f"Expected SIGKILL (-9): {kill_res}")
            self.assertLessEqual(
                kill_res.elapsed_ms,
                600.0,
                msg=f"Watchdog kill exceeded 600ms SLA: {kill_res}",
            )

    @e2e_case(tier="2", feature="F14", case_id="F14-T2-02", scope="non-av")
    def test_f14_t2_02_script_size_boundary_512kib_accepted_and_512kib_plus_1_rejected(self) -> None:
        limit = 512 * 1024
        ok_script = ("//a" + "\n").ljust(limit, " ")
        self.assertEqual(len(ok_script.encode("utf-8")), limit)
        with PluginHostClient(config=self.cfg) as c_ok:
            res_ok = c_ok.initialize("f14.size.ok", ok_script, permissions=["playback.read"])
            self.assertTrue(res_ok["ok"], msg=f"Exact 512 KiB script must pass: {res_ok}")
            self.assertEqual(c_ok.shutdown(), 0)

        bad_script = ok_script + " "
        self.assertEqual(len(bad_script.encode("utf-8")), limit + 1)
        with PluginHostClient(config=self.cfg) as c_bad:
            res_bad = c_bad.initialize("f14.size.bad", bad_script, permissions=["playback.read"])
            self.assertFalse(res_bad["ok"], msg=f"512 KiB + 1 B script must be rejected: {res_bad}")
            self.assertIn("512 KiB", res_bad.get("error") or "")
            self.assertEqual(c_bad.shutdown(), 0)

    @e2e_case(tier="2", feature="F14", case_id="F14-T2-03", scope="av-gui")
    def test_f14_t2_03_tampered_script_sha256_automatically_revokes_approval(self) -> None:
        plugin_id = f"e2e.tamper.{uuid.uuid4().hex[:8]}"
        plugins_root = Path.home() / "Library" / "Application Support" / "FreeFuse" / "Plugins"
        plugin_dir = plugins_root / plugin_id

        with self.cfg.temp_workspace(prefix="f14_t2_03_") as ws:
            backup_plist = ws / "defaults_backup.plist"
            mod_plist = ws / "defaults_mod.plist"

            exp = subprocess.run(
                ["defaults", "export", "dev.freefuse.app", str(backup_plist)],
                capture_output=True,
                text=True,
            )
            had_defaults = exp.returncode == 0 and backup_plist.exists() and backup_plist.stat().st_size > 0
            plist_data: dict[str, Any] = {}
            if had_defaults:
                plist_data = plistlib.loads(backup_plist.read_bytes())

            try:
                plugins_root.mkdir(parents=True, exist_ok=True)
                plugin_dir.mkdir(parents=True, exist_ok=True)
                orig_script = b'ff.console.log("trusted");\n'
                orig_sha = _sha256_hex(orig_script)
                manifest = {
                    "id": plugin_id,
                    "name": "E2E Tamper Test",
                    "version": "1.0.0",
                    "description": "Tamper test",
                    "author": "E2E",
                    "entry": "main.js",
                    "permissions": ["playback.read"],
                }
                (plugin_dir / "manifest.json").write_text(json.dumps(manifest), encoding="utf-8")
                (plugin_dir / "main.js").write_bytes(orig_script)

                # Seed UserDefaults approval matching orig_sha & enabled = True
                raw_records = plist_data.get("FreeFusePluginApprovedRecords_v1")
                records = json.loads(raw_records.decode("utf-8")) if isinstance(raw_records, bytes) else {}
                records[plugin_id] = {
                    "pluginID": plugin_id,
                    "version": "1.0.0",
                    "entrySHA256": orig_sha,
                    "approvedPermissions": ["playback.read"],
                }
                enabled_map = dict(plist_data.get("FreeFusePluginEnabledMap") or {})
                enabled_map[plugin_id] = True

                updated_plist = dict(plist_data)
                updated_plist["FreeFusePluginApprovedRecords_v1"] = json.dumps(records).encode("utf-8")
                updated_plist["FreeFusePluginEnabledMap"] = enabled_map
                mod_plist.write_bytes(plistlib.dumps(updated_plist))
                subprocess.run(["defaults", "import", "dev.freefuse.app", str(mod_plist)], check=True)

                # Tamper script on disk after approval
                (plugin_dir / "main.js").write_bytes(b'ff.console.log("TAMPERED");\n')

                app_data_dir = ws / "app_data"
                with launch_app_isolated(
                    app_data_dir,
                    offline=True,
                    extra_env={
                        "FREEFUSE_NO_ACTIVATE": "1",
                        "FREEFUSE_BACKGROUND_TEST": "1",
                    },
                    config=self.cfg,
                ) as session:
                    ev = session.wait_for_log_event("main-window", timeout=12.0, pid_only=True)
                    self.assertIsNotNone(ev, msg="App did not reach main-window event")
                    # Allow @MainActor Task initializing PluginManager.shared to flush UserDefaults
                    time.sleep(0.8)

                after_exp = subprocess.run(
                    ["defaults", "export", "dev.freefuse.app", "-"],
                    capture_output=True,
                    check=True,
                )
                after_plist = plistlib.loads(after_exp.stdout)
                after_raw_rec = after_plist.get("FreeFusePluginApprovedRecords_v1")
                after_records = json.loads(after_raw_rec.decode("utf-8")) if isinstance(after_raw_rec, bytes) else {}
                after_enabled = after_plist.get("FreeFusePluginEnabledMap") or {}

                self.assertNotIn(
                    plugin_id,
                    after_records,
                    msg=f"Tampered plugin approval record MUST be revoked: {after_records}",
                )
                self.assertFalse(
                    bool(after_enabled.get(plugin_id, True)),
                    msg=f"Tampered plugin MUST be disabled: {after_enabled}",
                )
            finally:
                shutil.rmtree(plugin_dir, ignore_errors=True)
                subprocess.run(["defaults", "delete", "dev.freefuse.app"], capture_output=True, check=False)
                if had_defaults:
                    subprocess.run(["defaults", "import", "dev.freefuse.app", str(backup_plist)], check=False)
                verify_exp = subprocess.run(
                    ["defaults", "export", "dev.freefuse.app", "-"],
                    capture_output=True,
                    check=False,
                )
                if verify_exp.returncode == 0 and verify_exp.stdout:
                    verify_plist = plistlib.loads(verify_exp.stdout)
                    self.assertFalse(
                        _plist_contains_token(verify_plist, plugin_id),
                        msg=f"UserDefaults cleanup left {plugin_id} behind in dev.freefuse.app",
                    )

    @e2e_case(tier="2", feature="F14", case_id="F14-T2-04", scope="non-av")
    def test_f14_t2_04_unauthorized_permissions_and_default_ssrf_private_network_blocked(self) -> None:
        # 1) Without network or playback.control permission
        script_no_perm = """
ff.console.log("HAS_HTTP:" + (typeof ff.http));
ff.core.playPause();
"""
        with PluginHostClient(config=self.cfg) as c1:
            init1 = c1.initialize("f14.noperm", script_no_perm, permissions=["playback.read"])
            self.assertTrue(init1["ok"], msg=f"Init failed: {init1}")
            extra1 = c1.read_events(timeout=0.3)
            all_events1 = init1["events"] + extra1
            all_logs1 = init1["logs"] + [ev["log"].get("_0", ev["log"]) for ev in extra1 if "log" in ev]
            self.assertFalse(any("control" in ev for ev in all_events1), msg=f"Unauthorized control emitted: {all_events1}")
            self.assertTrue(any("HAS_HTTP:undefined" in lg.get("message", "") for lg in all_logs1))
            self.assertTrue(any("playback.control" in lg.get("message", "") for lg in all_logs1))
            self.assertEqual(c1.shutdown(), 0)

        # 2) With network permission but NO LAN allowlist -> SSRF to 127.0.0.1 & 192.168.1.10 must be blocked
        srv, captured = self._run_local_http_server(binary_body=b"SSRF_LEAK")
        with srv:
            script_ssrf = f"""
ff.http.get("https://127.0.0.1:{srv.base_url.rsplit(':', 1)[1]}/secret", function (r1) {{
  ff.console.log("SSRF1:" + JSON.stringify(r1 || {{}}));
}});
ff.http.get("https://192.168.1.10/secret", function (r2) {{
  ff.console.log("SSRF2:" + JSON.stringify(r2 || {{}}));
}});
"""
            with PluginHostClient(config=self.cfg) as c2:
                init2 = c2.initialize("f14.ssrf", script_ssrf, permissions=["network"])
                self.assertTrue(init2["ok"])
                ev2 = c2.read_events(timeout=0.6)
                logs2 = init2["logs"] + [ev["log"].get("_0", ev["log"]) for ev in ev2 if "log" in ev]
                ssrf_msgs = [lg["message"] for lg in logs2 if lg.get("message", "").startswith("SSRF")]
                self.assertEqual(len(ssrf_msgs), 2, msg=f"Expected 2 SSRF rejections, got {logs2}")
                for msg in ssrf_msgs:
                    obj = json.loads(msg.split(":", 1)[1])
                    self.assertFalse(obj.get("ok"), msg=f"Private network request must be blocked: {obj}")
                self.assertEqual(len(captured), 0, msg="SSRF server MUST receive 0 hits")
                self.assertEqual(c2.shutdown(), 0)

    @e2e_case(tier="2", feature="F14", case_id="F14-T2-05", scope="non-av")
    def test_f14_t2_05_non_utf8_http_response_fails_without_body_base64_and_lan_wildcard_rejected(self) -> None:
        raw_binary = b"\x80\x81\xfe\xffBINARY"
        expected_b64 = base64.b64encode(raw_binary).decode("ascii")
        srv, captured = self._run_local_http_server(binary_body=raw_binary)
        with srv:
            port = int(srv.base_url.rsplit(":", 1)[1])

            # Step 1: Wildcard "*" ONLY in lanAllowlist MUST reject local endpoint with 0 server hits
            script_wildcard = f"""
ff.http.get("{srv.base_url}/wildcard-reject", function (res) {{
  ff.console.log("WC:" + JSON.stringify(res || {{}}));
}});
"""
            with PluginHostClient(config=self.cfg) as c_wc:
                init_wc = c_wc.initialize(
                    "f14.lan.wildcard",
                    script_wildcard,
                    permissions=["network", "network.lan"],
                    lan_endpoints=["*"],
                    preferences={"lanAllowlist": [f"127.0.0.1:{port}"]},
                )
                self.assertTrue(init_wc["ok"])
                ev_wc = c_wc.read_events(timeout=0.5)
                logs_wc = init_wc["logs"] + [e["log"].get("_0", e["log"]) for e in ev_wc if "log" in e]
                wc_logs = [lg["message"] for lg in logs_wc if lg.get("message", "").startswith("WC:")]
                self.assertTrue(wc_logs, msg=f"Missing WC log: {logs_wc}")
                wc_obj = json.loads(wc_logs[-1][len("WC:") :])
                self.assertFalse(
                    bool(wc_obj.get("ok")),
                    msg=f"Wildcard '*' lanAllowlist MUST be rejected: {wc_obj}",
                )
                self.assertEqual(
                    len(captured),
                    0,
                    msg=f"Wildcard '*' lanAllowlist MUST not hit local server: {captured}",
                )
                self.assertEqual(c_wc.shutdown(), 0)

            # Step 2: Exact host:port in lanAllowlist permits request, forwards custom header, and returns bodyBase64
            script_exact = f"""
if (typeof ff.http.request === "function") {{
  ff.http.request({{
    url: "{srv.base_url}/raw",
    method: "GET",
    headers: {{ "X-LAN-Header": "exact-allow-77" }},
    responseType: "base64"
  }}, function (res) {{
    ff.console.log("RAW:" + JSON.stringify(res || {{}}));
  }});
}} else {{
  ff.console.log("RAW:" + JSON.stringify({{ ok: false, error: "missing ff.http.request" }}));
}}
"""
            with PluginHostClient(config=self.cfg) as client:
                init = client.initialize(
                    "f14.binary.edge",
                    script_exact,
                    permissions=["network.lan"],
                    lan_endpoints=[f"127.0.0.1:{port}"],
                )
                self.assertTrue(init["ok"])
                ev = client.read_events(timeout=0.5)
                logs = init["logs"] + [e["log"].get("_0", e["log"]) for e in ev if "log" in e]
                raw_logs = [lg["message"] for lg in logs if lg.get("message", "").startswith("RAW:")]
                self.assertTrue(raw_logs, msg=f"Missing RAW log: {logs}")
                obj = json.loads(raw_logs[-1][len("RAW:") :])
                self.assertTrue(obj.get("ok"), msg=f"Expected exact lanAllowlist request to succeed: {obj}")
                self.assertEqual(
                    obj.get("bodyBase64"),
                    expected_b64,
                    msg=f"Binary response missing bodyBase64 or mismatched: {obj}",
                )
                self.assertGreater(len(captured), 0, msg="Local server received 0 requests for exact lanAllowlist")
                _, _, hdrs = captured[-1]
                self.assertEqual(hdrs.get("x-lan-header"), "exact-allow-77")
                self.assertEqual(client.shutdown(), 0)

    @e2e_case(tier="2", feature="F14", case_id="F14-T2-06", scope="non-av")
    def test_f14_t2_06_bidirectional_rpc_unknown_method_and_mismatch_id_isolation(self) -> None:
        req_slow = f"rpc-slow-{uuid.uuid4().hex[:6]}"
        req_fast = f"rpc-fast-{uuid.uuid4().hex[:6]}"
        req_unknown = f"rpc-missing-{uuid.uuid4().hex[:6]}"
        script = """
if (typeof ff.rpc === "object" && typeof ff.rpc.handle === "function") {
  ff.rpc.handle("delayedEcho", function (params, respond) {
    setTimeout(function () {
      respond({ tag: params.tag });
    }, params.delayMs || 10);
  });
}
ff.console.log("ready");
"""
        with PluginHostClient(config=self.cfg) as client:
            init = client.initialize("f14.rpc.edge", script, permissions=["playback.read"])
            self.assertTrue(init["ok"])
            # Send 3 concurrent RPC requests (slow, fast out-of-order, and unknown method)
            client._send_raw(
                {
                    "rpcRequest": {
                        "_0": {
                            "requestID": req_slow,
                            "method": "delayedEcho",
                            "params": {"tag": "slow-1", "delayMs": 60},
                        }
                    }
                }
            )
            client._send_raw(
                {
                    "rpcRequest": {
                        "_0": {
                            "requestID": req_fast,
                            "method": "delayedEcho",
                            "params": {"tag": "fast-2", "delayMs": 10},
                        }
                    }
                }
            )
            client._send_raw(
                {
                    "rpcRequest": {
                        "_0": {
                            "requestID": req_unknown,
                            "method": "nonExistentMethod",
                            "params": {},
                        }
                    }
                }
            )
            responses_by_id: dict[str, dict[str, Any]] = {}
            target_ids = {req_slow, req_fast, req_unknown}
            deadline = time.monotonic() + 1.0
            while time.monotonic() < deadline and not target_ids.issubset(responses_by_id.keys()):
                ev = client._read_next_event(max(0.02, deadline - time.monotonic()))
                if ev is None:
                    break
                if "rpcResponse" in ev:
                    body = ev["rpcResponse"].get("_0", ev["rpcResponse"])
                    rid = body.get("requestID")
                    if isinstance(rid, str) and rid in target_ids:
                        responses_by_id[rid] = body

            self.assertEqual(
                set(responses_by_id.keys()),
                target_ids,
                msg=f"Missing concurrent rpcResponses; got={responses_by_id}, events={client.events}",
            )
            self.assertEqual(responses_by_id[req_slow].get("result", {}).get("tag"), "slow-1")
            self.assertEqual(responses_by_id[req_fast].get("result", {}).get("tag"), "fast-2")
            self.assertFalse(bool(responses_by_id[req_unknown].get("ok", True)))
            self.assertTrue(responses_by_id[req_unknown].get("error"))
            self.assertEqual(client.shutdown(), 0)
