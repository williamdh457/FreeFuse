"""Mock Emby/Jellyfin and Plex media servers with RFC 6455 WebSocket, Trickplay, and BIF support."""

from __future__ import annotations

import base64
import hashlib
import http.server
import json
import socket
import struct
import subprocess
import threading
import time
import urllib.parse
import xml.etree.ElementTree as ET
from typing import Any

from core.analyzers import encode_png_rgb8
from core.config import get_config

_WS_MAGIC = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
_CACHED_BIF_JPEGS: list[bytes] | None = None
_BIF_CACHE_LOCK = threading.Lock()


class _QuietThreadingHTTPServer(http.server.ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True


class _QuietHandler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
        return


def _ws_encode_frame(opcode: int, payload: bytes) -> bytes:
    header = bytearray([0x80 | (opcode & 0x0F)])
    n = len(payload)
    if n < 126:
        header.append(n)
    elif n < 65536:
        header.append(126)
        header.extend(struct.pack(">H", n))
    else:
        header.append(127)
        header.extend(struct.pack(">Q", n))
    return bytes(header) + payload


def _ws_send_frame(sock: socket.socket, opcode: int, payload: bytes, write_lock: threading.Lock) -> None:
    frame = _ws_encode_frame(opcode, payload)
    with write_lock:
        sock.sendall(frame)


def _ws_send_text(sock: socket.socket, text: str, write_lock: threading.Lock | None = None) -> None:
    frame = _ws_encode_frame(0x1, text.encode("utf-8"))
    if write_lock is not None:
        with write_lock:
            sock.sendall(frame)
    else:
        sock.sendall(frame)


def _recv_exact(sock: socket.socket, n: int) -> bytes | None:
    buf = bytearray()
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            return None
        buf.extend(chunk)
    return bytes(buf)


def _ws_read_frame(sock: socket.socket) -> tuple[int, bytes] | None:
    head = _recv_exact(sock, 2)
    if head is None:
        return None
    b0, b1 = head[0], head[1]
    opcode = b0 & 0x0F
    masked = bool(b1 & 0x80)
    length = b1 & 0x7F
    if length == 126:
        ext = _recv_exact(sock, 2)
        if ext is None:
            return None
        length = struct.unpack(">H", ext)[0]
    elif length == 127:
        ext = _recv_exact(sock, 8)
        if ext is None:
            return None
        length = struct.unpack(">Q", ext)[0]
    mask = _recv_exact(sock, 4) if masked else b""
    if masked and mask is None:
        return None
    payload = _recv_exact(sock, length) if length > 0 else b""
    if payload is None:
        return None
    if masked and mask:
        payload = bytes(payload[i] ^ mask[i % 4] for i in range(len(payload)))
    return opcode, payload


def _default_trickplay_png(width: int = 320, height: int = 180) -> bytes:
    rgb = bytearray(width * height * 3)
    for y in range(height):
        for x in range(width):
            cell = ((x // max(1, width // 4)) + (y // max(1, height // 2)) * 4) % 8
            r = 220 if (cell & 1) else 40
            g = 220 if (cell & 2) else 40
            b = 220 if (cell & 4) else 40
            i = (y * width + x) * 3
            rgb[i] = r
            rgb[i + 1] = g
            rgb[i + 2] = b
    return encode_png_rgb8(width, height, rgb)


def _default_bif_jpegs() -> list[bytes]:
    global _CACHED_BIF_JPEGS
    with _BIF_CACHE_LOCK:
        if _CACHED_BIF_JPEGS is not None:
            return _CACHED_BIF_JPEGS
        ffmpeg = get_config().ffmpeg
        colors = ("0xCC2222", "0x22CC22", "0x2222CC", "0xCCCC22", "0x22CCCC")
        frames: list[bytes] = []
        for c in colors:
            res = subprocess.run(
                [
                    ffmpeg,
                    "-v",
                    "error",
                    "-f",
                    "lavfi",
                    "-i",
                    f"color=c={c}:s=160x90:d=0.04",
                    "-frames:v",
                    "1",
                    "-f",
                    "image2",
                    "-c:v",
                    "mjpeg",
                    "pipe:1",
                ],
                capture_output=True,
                check=True,
            )
            frames.append(res.stdout)
        _CACHED_BIF_JPEGS = frames
        return frames


def build_plex_bif(frames: list[bytes] | None = None, multiplier_ms: int = 1000) -> bytes:
    """Build a valid Plex BIF v0 binary index with distinct JPEG frames."""
    imgs = frames if frames is not None else _default_bif_jpegs()
    n = len(imgs)
    header = b"\x89BIF\r\n\x1a\n" + struct.pack("<III", 0, n, multiplier_ms) + (b"\x00" * 44)
    table_size = (n + 1) * 8
    offset = len(header) + table_size
    index_entries = bytearray()
    for idx, img in enumerate(imgs):
        index_entries.extend(struct.pack("<II", idx, offset))
        offset += len(img)
    index_entries.extend(struct.pack("<II", 0xFFFFFFFF, offset))
    return header + bytes(index_entries) + b"".join(imgs)


class MockEmbyJellyfinServer:
    """Mock Emby/Jellyfin server with HTTP endpoints, 302 stream redirect, Trickplay, and RFC6455 /socket WS."""

    def __init__(
        self,
        *,
        flavor: str = "jellyfin",
        username: str = "ffuser",
        password: str = "ffpassword",
        server_id: str = "ff-mock-server-01",
        user_id: str = "user-001",
        access_token: str = "mock-emby-jellyfin-token",
        items: list[dict[str, Any]] | None = None,
        redirect_target_url: str | None = None,
        media_payload: bytes | None = None,
        trickplay_bytes: bytes | None = None,
        artwork_bytes: bytes | None = None,
        subtitle_bytes: bytes | None = None,
    ) -> None:
        self.flavor = flavor
        self.username = username
        self.password = password
        self.server_id = server_id
        self.user_id = user_id
        self.access_token = access_token
        self.redirect_target_url = redirect_target_url
        self.media_payload = media_payload or (b"MOCK_MEDIA_STREAM_" * 2048)
        self.trickplay_bytes = trickplay_bytes or _default_trickplay_png()
        self.artwork_bytes = artwork_bytes
        self.subtitle_bytes = subtitle_bytes

        self.items: list[dict[str, Any]] = items or [
            {
                "Id": "item-movie-1",
                "Name": "Mock Movie One",
                "Type": "Movie",
                "ProductionYear": 2024,
                "PremiereDate": "2024-05-01T00:00:00Z",
                "RunTimeTicks": 1200_0000000,
                "Path": "/media/Mock.Movie.One.2024.mkv",
                "ParentId": "lib-movies",
                "ImageTags": {"Primary": "fixture-poster"},
                "MediaSources": [
                    {
                        "Id": "ms-movie-1",
                        "Name": "1080p HEVC",
                        "Container": "mkv",
                        "Size": len(self.media_payload),
                        "SupportsDirectPlay": True,
                        "SupportsDirectStream": True,
                        "MediaStreams": [
                            {"Index": 0, "Type": "Video", "Codec": "hevc", "Width": 1920, "Height": 1080},
                            {"Index": 1, "Type": "Audio", "Codec": "aac", "Channels": 2, "Language": "eng"},
                        ],
                    }
                ],
            }
        ]
        if subtitle_bytes is not None and items is None:
            self.items[0]["MediaSources"][0]["MediaStreams"].append(
                {"Index": 2, "Type": "Subtitle", "Codec": "srt", "Language": "eng", "IsExternal": True}
            )

        self._lock = threading.Lock()
        self._ws_clients: dict[socket.socket, threading.Lock] = {}
        self.ws_clients_connected = 0
        self.ws_received: list[str] = []
        self.playback_reports: list[tuple[str, dict[str, Any]]] = []
        self.trickplay_requests: list[str] = []
        self.requests: list[tuple[str, str]] = []

        self._srv: _QuietThreadingHTTPServer | None = None
        self._thr: threading.Thread | None = None

    @property
    def base_url(self) -> str:
        assert self._srv is not None
        return f"http://127.0.0.1:{self._srv.server_address[1]}"

    def push_event(self, msg_type: str, data: dict[str, Any]) -> int:
        payload = json.dumps({"MessageType": msg_type, "Data": data})
        dead: list[socket.socket] = []
        sent = 0
        with self._lock:
            clients = list(self._ws_clients.items())
        for sock, write_lock in clients:
            try:
                _ws_send_text(sock, payload, write_lock)
                sent += 1
            except OSError:
                dead.append(sock)
        if dead:
            with self._lock:
                for sock in dead:
                    self._ws_clients.pop(sock, None)
                self.ws_clients_connected = len(self._ws_clients)
        return sent

    def push_library_changed(
        self,
        *,
        items_updated: list[str] | None = None,
        items_added: list[str] | None = None,
        folders_added: list[str] | None = None,
    ) -> int:
        return self.push_event(
            "LibraryChanged",
            {
                "ItemsUpdated": items_updated or [],
                "ItemsAdded": items_added or [],
                "FoldersAddedTo": folders_added or [],
            },
        )

    def push_user_data_changed(self, item_id: str, played: bool = True, position_ticks: int = 0) -> int:
        return self.push_event(
            "UserDataChanged",
            {
                "UserId": self.user_id,
                "UserDataList": [
                    {
                        "ItemId": item_id,
                        "Played": played,
                        "PlaybackPositionTicks": position_ticks,
                    }
                ],
            },
        )

    def __enter__(self) -> "MockEmbyJellyfinServer":
        parent = self

        class MediaHandler(_QuietHandler):
            def _json(self, status: int, obj: Any) -> None:
                body = json.dumps(obj).encode("utf-8")
                self.send_response(status)
                self.send_header("Content-Type", "application/json; charset=utf-8")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                if self.command != "HEAD":
                    self.wfile.write(body)

            def _read_json(self) -> dict[str, Any]:
                clen = int(self.headers.get("Content-Length", "0") or "0")
                if clen <= 0:
                    return {}
                raw = self.rfile.read(clen)
                return json.loads(raw.decode("utf-8"))

            def _handle_websocket(self) -> None:
                ws_key = self.headers.get("Sec-WebSocket-Key", "")
                accept = base64.b64encode(hashlib.sha1((ws_key + _WS_MAGIC).encode("ascii")).digest()).decode("ascii")
                resp = (
                    "HTTP/1.1 101 Switching Protocols\r\n"
                    "Upgrade: websocket\r\n"
                    "Connection: Upgrade\r\n"
                    f"Sec-WebSocket-Accept: {accept}\r\n\r\n"
                ).encode("ascii")
                self.connection.sendall(resp)
                self.close_connection = True
                write_lock = threading.Lock()
                with parent._lock:
                    parent._ws_clients[self.connection] = write_lock
                    parent.ws_clients_connected = len(parent._ws_clients)
                try:
                    while True:
                        frame = _ws_read_frame(self.connection)
                        if frame is None:
                            break
                        opcode, payload = frame
                        if opcode == 0x8:
                            try:
                                _ws_send_frame(self.connection, 0x8, b"", write_lock)
                            except OSError:
                                pass
                            break
                        if opcode == 0x9:
                            _ws_send_frame(self.connection, 0xA, payload, write_lock)
                        elif opcode in (0x1, 0x2):
                            with parent._lock:
                                parent.ws_received.append(payload.decode("utf-8", errors="replace"))
                except OSError:
                    pass
                finally:
                    with parent._lock:
                        parent._ws_clients.pop(self.connection, None)
                        parent.ws_clients_connected = len(parent._ws_clients)

            def do_GET(self) -> None:
                parsed = urllib.parse.urlparse(self.path)
                p = parsed.path
                with parent._lock:
                    parent.requests.append(("GET", p))

                if self.headers.get("Upgrade", "").lower() == "websocket" and p in ("/socket", "/embywebsocket"):
                    self._handle_websocket()
                    return

                if p == "/System/Info/Public":
                    self._json(
                        200,
                        {
                            "ServerName": f"FreeFuse Mock {parent.flavor.title()}",
                            "Version": "10.9.0" if parent.flavor == "jellyfin" else "4.8.0",
                            "Id": parent.server_id,
                            "ProductName": "Jellyfin Server" if parent.flavor == "jellyfin" else "Emby Server",
                            "StartupWizardCompleted": True,
                        },
                    )
                    return

                if p in (f"/Users/{parent.user_id}/Views", "/UserViews"):
                    self._json(
                        200,
                        {
                            "Items": [
                                {"Id": "lib-movies", "Name": "Movies", "CollectionType": "movies", "Type": "CollectionFolder"},
                            ],
                            "TotalRecordCount": 1,
                        },
                    )
                    return

                if p in ("/Items", f"/Users/{parent.user_id}/Items"):
                    self._json(200, {"Items": parent.items, "TotalRecordCount": len(parent.items)})
                    return

                if p in (f"/Users/{parent.user_id}/Items/Resume", "/Shows/NextUp"):
                    self._json(200, {"Items": parent.items, "TotalRecordCount": len(parent.items)})
                    return

                if parent.artwork_bytes is not None and p.startswith("/Items/") and "/Images/" in p:
                    self.send_response(200)
                    self.send_header("Content-Type", "application/octet-stream")
                    self.send_header("Content-Length", str(len(parent.artwork_bytes)))
                    self.end_headers()
                    self.wfile.write(parent.artwork_bytes)
                    return

                if p.startswith(f"/Users/{parent.user_id}/Items/") or p.startswith("/Items/"):
                    item_id = p.rsplit("/", 1)[-1]
                    found = next((it for it in parent.items if it["Id"] == item_id), None)
                    if found:
                        self._json(200, found)
                    else:
                        self._json(404, {"error": "not found"})
                    return

                if p.startswith("/Shows/") and p.endswith("/Seasons"):
                    self._json(200, {"Items": [], "TotalRecordCount": 0})
                    return

                if p.startswith("/Shows/") and p.endswith("/Episodes"):
                    self._json(200, {"Items": [], "TotalRecordCount": 0})
                    return

                if p.startswith("/Videos/") and "/Trickplay/" in p:
                    with parent._lock:
                        parent.trickplay_requests.append(p)
                    img = parent.trickplay_bytes
                    ctype = "image/jpeg" if img[:2] == b"\xff\xd8" else "image/png"
                    self.send_response(200)
                    self.send_header("Content-Type", ctype)
                    self.send_header("Content-Length", str(len(img)))
                    self.end_headers()
                    self.wfile.write(img)
                    return

                if p.startswith("/Videos/") and p.endswith("/index.bif"):
                    data = build_plex_bif([parent.trickplay_bytes])
                    self.send_response(200)
                    self.send_header("Content-Type", "application/octet-stream")
                    self.send_header("Content-Length", str(len(data)))
                    self.end_headers()
                    self.wfile.write(data)
                    return

                if parent.subtitle_bytes is not None and p.endswith("/Subtitles/2/Stream.srt"):
                    self.send_response(200)
                    self.send_header("Content-Length", str(len(parent.subtitle_bytes)))
                    self.end_headers()
                    self.wfile.write(parent.subtitle_bytes)
                    return

                if p.startswith("/Videos/") and p.endswith("/stream"):
                    if parent.redirect_target_url:
                        self.send_response(302)
                        self.send_header("Location", parent.redirect_target_url)
                        self.send_header("Content-Length", "0")
                        self.end_headers()
                        return
                    data = parent.media_payload
                    self.send_response(200)
                    self.send_header("Content-Type", "video/x-matroska")
                    self.send_header("Accept-Ranges", "bytes")
                    self.send_header("Content-Length", str(len(data)))
                    self.end_headers()
                    self.wfile.write(data)
                    return

                self._json(404, {"error": f"unhandled GET {p}"})

            def do_POST(self) -> None:
                parsed = urllib.parse.urlparse(self.path)
                p = parsed.path
                with parent._lock:
                    parent.requests.append(("POST", p))

                if p == "/Users/AuthenticateByName":
                    body = self._read_json()
                    if body.get("Username") != parent.username or body.get("Pw") != parent.password:
                        self._json(401, {"error": "invalid credentials"})
                        return
                    self._json(
                        200,
                        {
                            "AccessToken": parent.access_token,
                            "ServerId": parent.server_id,
                            "User": {"Id": parent.user_id, "Name": parent.username, "ServerId": parent.server_id},
                        },
                    )
                    return

                if p.startswith("/Items/") and p.endswith("/PlaybackInfo"):
                    item_id = p.split("/")[2]
                    found = next((it for it in parent.items if it["Id"] == item_id), parent.items[0])
                    sources = found.get("MediaSources", [])
                    self._json(
                        200,
                        {
                            "MediaSources": sources,
                            "PlaySessionId": "play-session-001",
                        },
                    )
                    return

                if p in ("/Sessions/Playing", "/Sessions/Playing/Progress", "/Sessions/Playing/Stopped"):
                    body = self._read_json()
                    with parent._lock:
                        parent.playback_reports.append((p, body))
                    self.send_response(204)
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return

                if p.startswith(f"/Users/{parent.user_id}/PlayedItems/"):
                    body = self._read_json()
                    with parent._lock:
                        parent.playback_reports.append((p, body))
                    self._json(200, {"Played": True})
                    return

                self._json(404, {"error": f"unhandled POST {p}"})

            def do_DELETE(self) -> None:
                parsed = urllib.parse.urlparse(self.path)
                p = parsed.path
                with parent._lock:
                    parent.requests.append(("DELETE", p))
                if p == "/Videos/ActiveEncodings" or p.startswith(f"/Users/{parent.user_id}/PlayedItems/"):
                    self.send_response(204)
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                self._json(404, {"error": f"unhandled DELETE {p}"})

        self._srv = _QuietThreadingHTTPServer(("127.0.0.1", 0), MediaHandler)
        self._thr = threading.Thread(target=self._srv.serve_forever, daemon=True)
        self._thr.start()
        return self

    def __exit__(self, exc_type: Any, exc: Any, tb: Any) -> None:
        with self._lock:
            clients = list(self._ws_clients.keys())
        for sock in clients:
            try:
                sock.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            try:
                sock.close()
            except OSError:
                pass
        if self._srv is not None:
            try:
                self._srv.shutdown()
                self._srv.server_close()
            except Exception:
                pass
        if self._thr is not None:
            self._thr.join(timeout=2.0)


class MockPlexServer:
    """Mock Plex server supporting XML/JSON, BIF binary index, and /:/websockets/notifications."""

    def __init__(
        self,
        *,
        token: str = "plex-test-token",
        server_name: str = "FreeFuse Mock Plex",
        machine_id: str = "plex-machine-01",
        bif_frames: list[bytes] | None = None,
        media_payload: bytes | None = None,
        artwork_bytes: bytes | None = None,
        subtitle_bytes: bytes | None = None,
    ) -> None:
        self.token = token
        self.server_name = server_name
        self.machine_id = machine_id
        self.bif_frames = bif_frames
        self.media_payload = media_payload or (b"PLEX_MOCK_STREAM_" * 2048)
        self.artwork_bytes = artwork_bytes
        self.subtitle_bytes = subtitle_bytes

        self._lock = threading.Lock()
        self._ws_clients: dict[socket.socket, threading.Lock] = {}
        self.bif_requests: list[str] = []
        self.timeline_events: list[dict[str, str]] = []
        self.requests: list[tuple[str, str]] = []

        self._srv: _QuietThreadingHTTPServer | None = None
        self._thr: threading.Thread | None = None

    @property
    def base_url(self) -> str:
        assert self._srv is not None
        return f"http://127.0.0.1:{self._srv.server_address[1]}"

    def ws_push(self, notification_type: str, payload: dict[str, Any]) -> int:
        msg = json.dumps({"NotificationContainer": {"type": notification_type, **payload}})
        dead: list[socket.socket] = []
        sent = 0
        with self._lock:
            clients = list(self._ws_clients.items())
        for sock, write_lock in clients:
            try:
                _ws_send_text(sock, msg, write_lock)
                sent += 1
            except OSError:
                dead.append(sock)
        if dead:
            with self._lock:
                for sock in dead:
                    self._ws_clients.pop(sock, None)
        return sent

    def __enter__(self) -> "MockPlexServer":
        parent = self

        def _wants_json(headers: Any) -> bool:
            return "application/json" in (headers.get("Accept") or "").lower()

        def _xml_doc(tag: str, attrs: dict[str, str], children: list[tuple[str, dict[str, str]]] | None = None) -> bytes:
            root = ET.Element(tag, attrs)
            for ctag, cattrs in children or []:
                ET.SubElement(root, ctag, cattrs)
            return ET.tostring(root, encoding="utf-8", xml_declaration=True)

        class PlexHandler(_QuietHandler):
            def _send_media_container(self, json_obj: dict[str, Any], xml_bytes: bytes) -> None:
                if _wants_json(self.headers):
                    body = json.dumps({"MediaContainer": json_obj}).encode("utf-8")
                    ctype = "application/json; charset=utf-8"
                else:
                    body = xml_bytes
                    ctype = "application/xml; charset=utf-8"
                self.send_response(200)
                self.send_header("Content-Type", ctype)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                if self.command != "HEAD":
                    self.wfile.write(body)

            def _handle_ws(self) -> None:
                ws_key = self.headers.get("Sec-WebSocket-Key", "")
                accept = base64.b64encode(hashlib.sha1((ws_key + _WS_MAGIC).encode("ascii")).digest()).decode("ascii")
                self.connection.sendall(
                    (
                        "HTTP/1.1 101 Switching Protocols\r\n"
                        "Upgrade: websocket\r\n"
                        "Connection: Upgrade\r\n"
                        f"Sec-WebSocket-Accept: {accept}\r\n\r\n"
                    ).encode("ascii")
                )
                self.close_connection = True
                write_lock = threading.Lock()
                with parent._lock:
                    parent._ws_clients[self.connection] = write_lock
                try:
                    while True:
                        frame = _ws_read_frame(self.connection)
                        if frame is None:
                            break
                        op, pl = frame
                        if op == 0x8:
                            try:
                                _ws_send_frame(self.connection, 0x8, b"", write_lock)
                            except OSError:
                                pass
                            break
                        if op == 0x9:
                            _ws_send_frame(self.connection, 0xA, pl, write_lock)
                except OSError:
                    pass
                finally:
                    with parent._lock:
                        parent._ws_clients.pop(self.connection, None)

            def do_GET(self) -> None:
                parsed = urllib.parse.urlparse(self.path)
                p = parsed.path
                qs = {k: v[0] for k, v in urllib.parse.parse_qs(parsed.query).items()}
                with parent._lock:
                    parent.requests.append(("GET", p))

                if self.headers.get("Upgrade", "").lower() == "websocket" and p == "/:/websockets/notifications":
                    self._handle_ws()
                    return

                if p == "/":
                    self._send_media_container(
                        {"friendlyName": parent.server_name, "machineIdentifier": parent.machine_id},
                        _xml_doc("MediaContainer", {"friendlyName": parent.server_name, "machineIdentifier": parent.machine_id}),
                    )
                    return

                if p == "/library/sections":
                    sec = {"key": "1", "title": "Movies", "type": "movie"}
                    self._send_media_container(
                        {"size": 1, "Directory": [sec]},
                        _xml_doc("MediaContainer", {"size": "1"}, [("Directory", sec)]),
                    )
                    return

                movie_meta = {
                    "ratingKey": "101",
                    "key": "/library/metadata/101",
                    "type": "movie",
                    "title": "Mock Plex Movie",
                    "year": "2024",
                    "duration": "120000",
                }

                if p in ("/library/sections/1/all", "/library/metadata/101", "/library/onDeck", "/hubs/search"):
                    part = {"id": "1", "key": "/library/parts/1/file.mp4"}
                    if parent.subtitle_bytes is not None:
                        part["Stream"] = [{"id": "2", "streamType": 3, "index": 2, "key": "/library/streams/2.srt"}]
                    json_meta = {**movie_meta, "Media": [
                        {"id": "1", "container": "mp4", "Part": [part]},
                    ]}
                    if parent.artwork_bytes is not None:
                        json_meta["thumb"] = "/library/metadata/101/thumb/1"
                    self._send_media_container(
                        {"size": 1, "Metadata": [json_meta]},
                        _xml_doc("MediaContainer", {"size": "1"}, [("Video", movie_meta)]),
                    )
                    return

                if parent.artwork_bytes is not None and p == "/library/metadata/101/thumb/1":
                    self.send_response(200)
                    self.send_header("Content-Type", "application/octet-stream")
                    self.send_header("Content-Length", str(len(parent.artwork_bytes)))
                    self.end_headers()
                    self.wfile.write(parent.artwork_bytes)
                    return

                if parent.subtitle_bytes is not None and p == "/library/streams/2.srt":
                    self.send_response(200)
                    self.send_header("Content-Length", str(len(parent.subtitle_bytes)))
                    self.end_headers()
                    self.wfile.write(parent.subtitle_bytes)
                    return

                if p.startswith("/library/parts/") and p.endswith("/indexes/sd"):
                    with parent._lock:
                        parent.bif_requests.append(p)
                    bif_data = build_plex_bif(parent.bif_frames)
                    self.send_response(200)
                    self.send_header("Content-Type", "application/octet-stream")
                    self.send_header("Content-Length", str(len(bif_data)))
                    self.end_headers()
                    self.wfile.write(bif_data)
                    return

                if p.startswith("/library/parts/"):
                    data = parent.media_payload
                    self.send_response(200)
                    self.send_header("Content-Type", "video/mp4")
                    self.send_header("Accept-Ranges", "bytes")
                    self.send_header("Content-Length", str(len(data)))
                    self.end_headers()
                    self.wfile.write(data)
                    return

                if p in ("/:/timeline", "/:/scrobble", "/:/unscrobble"):
                    with parent._lock:
                        parent.timeline_events.append({"path": p, **qs})
                    self.send_response(200)
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return

                self.send_response(404)
                self.send_header("Content-Length", "0")
                self.end_headers()

        self._srv = _QuietThreadingHTTPServer(("127.0.0.1", 0), PlexHandler)
        self._thr = threading.Thread(target=self._srv.serve_forever, daemon=True)
        self._thr.start()
        return self

    def __exit__(self, exc_type: Any, exc: Any, tb: Any) -> None:
        with self._lock:
            clients = list(self._ws_clients.keys())
        for sock in clients:
            try:
                sock.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            try:
                sock.close()
            except OSError:
                pass
        if self._srv is not None:
            try:
                self._srv.shutdown()
                self._srv.server_close()
            except Exception:
                pass
        if self._thr is not None:
            self._thr.join(timeout=2.0)
