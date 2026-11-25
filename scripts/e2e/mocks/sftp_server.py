"""Ephemeral non-root local SFTP server (via /usr/sbin/sshd) and SSH auth-reject stub."""

from __future__ import annotations

import getpass
import os
import shlex
import shutil
import socket
import socketserver
import subprocess
import tempfile
import threading
import time
from pathlib import Path
from typing import Any

from core.config import get_config


def _find_free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


def _sshd_quote_path(path: Path) -> str:
    escaped = str(path).replace('"', '\\"')
    return f'"{escaped}"'


class MockSFTPServer:
    """Real non-root OpenSSH SFTP server bound to 127.0.0.1:<ephemeral> with ed25519 key auth."""

    def __init__(self, root_dir: Path | str) -> None:
        self.root_dir = Path(root_dir).resolve()
        self.username = getpass.getuser()
        self.host = "127.0.0.1"
        self.port = 0

        self._tmp_dir: Path | None = None
        self.private_key_path: Path | None = None
        self.public_key_path: Path | None = None
        self.host_key_fingerprint = ""
        self._proc: subprocess.Popen[bytes] | None = None

    @property
    def url(self) -> str:
        return f"sftp://{self.username}@{self.host}:{self.port}/"

    def __enter__(self) -> "MockSFTPServer":
        self.root_dir.mkdir(parents=True, exist_ok=True)
        cfg = get_config()
        cfg.ensure_dirs()
        tmp_dir = Path(tempfile.mkdtemp(prefix="ff_sftp_", dir=str(cfg.e2e_build_dir / "tmp")))
        self._tmp_dir = tmp_dir

        host_key = tmp_dir / "host_ed25519_key"
        client_key = tmp_dir / "client_ed25519_key"
        auth_keys = tmp_dir / "authorized_keys"
        pid_file = tmp_dir / "sshd.pid"
        cfg_file = tmp_dir / "sshd_config"
        wrapper_script = tmp_dir / "sftp_wrapper.sh"
        escaped_root = str(self.root_dir).replace("%", "%%")
        wrapper_script.write_text(
            f"#!/bin/sh\nexec /usr/libexec/sftp-server -d {shlex.quote(escaped_root)}\n",
            encoding="utf-8",
        )
        os.chmod(wrapper_script, 0o755)

        subprocess.run(
            ["/usr/bin/ssh-keygen", "-t", "ed25519", "-N", "", "-f", str(host_key), "-q"],
            check=True,
        )
        self.host_key_fingerprint = subprocess.check_output(
            ["/usr/bin/ssh-keygen", "-lf", str(host_key.with_suffix(".pub"))], text=True
        ).split()[1]
        subprocess.run(
            ["/usr/bin/ssh-keygen", "-t", "ed25519", "-N", "", "-f", str(client_key), "-q"],
            check=True,
        )
        pub_key = client_key.with_suffix(".pub")
        auth_keys.write_text(pub_key.read_text(encoding="utf-8"), encoding="utf-8")
        os.chmod(host_key, 0o600)
        os.chmod(client_key, 0o600)
        os.chmod(auth_keys, 0o600)

        self.private_key_path = client_key
        self.public_key_path = pub_key
        self.port = _find_free_port()

        cfg_text = "\n".join(
            [
                f"Port {self.port}",
                "ListenAddress 127.0.0.1",
                f"HostKey {_sshd_quote_path(host_key)}",
                f"AuthorizedKeysFile {_sshd_quote_path(auth_keys)}",
                f"PidFile {_sshd_quote_path(pid_file)}",
                "PermitRootLogin no",
                "PasswordAuthentication no",
                "KbdInteractiveAuthentication no",
                "ChallengeResponseAuthentication no",
                "PubkeyAuthentication yes",
                "UsePAM no",
                "StrictModes no",
                "PrintMotd no",
                f"Subsystem sftp {_sshd_quote_path(wrapper_script)}",
                f"AllowUsers {self.username}",
                "",
            ]
        )
        cfg_file.write_text(cfg_text, encoding="utf-8")

        self._proc = subprocess.Popen(
            ["/usr/sbin/sshd", "-D", "-e", "-f", str(cfg_file)],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )

        deadline = time.monotonic() + 3.0
        while time.monotonic() < deadline:
            if self._proc.poll() is not None:
                stderr_out = self._proc.stderr.read().decode("utf-8", errors="replace") if self._proc.stderr else ""
                raise RuntimeError(f"sshd exited prematurely (rc={self._proc.returncode}): {stderr_out}")
            try:
                with socket.create_connection((self.host, self.port), timeout=0.2):
                    return self
            except OSError:
                time.sleep(0.05)

        raise TimeoutError(f"Timed out waiting for MockSFTPServer sshd on 127.0.0.1:{self.port}")

    def __exit__(self, exc_type: Any, exc: Any, tb: Any) -> None:
        if self._proc is not None:
            try:
                if self._proc.poll() is None:
                    self._proc.terminate()
                    try:
                        self._proc.wait(timeout=2.0)
                    except subprocess.TimeoutExpired:
                        self._proc.kill()
                        self._proc.wait(timeout=1.0)
            finally:
                for pipe in (self._proc.stdout, self._proc.stderr):
                    if pipe is not None:
                        try:
                            pipe.close()
                        except OSError:
                            pass
                self._proc = None
        if self._tmp_dir is not None:
            shutil.rmtree(self._tmp_dir, ignore_errors=True)
            self._tmp_dir = None


class _ThreadingTCPServer(socketserver.ThreadingMixIn, socketserver.TCPServer):
    daemon_threads = True
    allow_reuse_address = True


class MockSSHAuthRejectStub:
    """Negative SSH banner/disconnect stub for testing client auth-failure / protocol-error handling."""

    def __init__(self, banner: bytes = b"SSH-2.0-OpenSSH_10.3\r\n") -> None:
        self.banner = banner
        self._lock = threading.Lock()
        self.attempts: list[tuple[str, bytes, float]] = []
        self._srv: _ThreadingTCPServer | None = None
        self._thr: threading.Thread | None = None

    @property
    def host(self) -> str:
        return "127.0.0.1"

    @property
    def port(self) -> int:
        assert self._srv is not None
        return int(self._srv.server_address[1])

    def __enter__(self) -> "MockSSHAuthRejectStub":
        parent = self

        class RejectHandler(socketserver.BaseRequestHandler):
            def handle(self) -> None:
                sock: socket.socket = self.request
                sock.settimeout(1.5)
                client_banner = b""
                try:
                    sock.sendall(parent.banner)
                    client_banner = sock.recv(512)
                except OSError:
                    pass
                with parent._lock:
                    parent.attempts.append((self.client_address[0], client_banner, time.monotonic()))
                # Disconnect immediately during KEX/auth to trigger deterministic auth/protocol failure.
                try:
                    sock.close()
                except OSError:
                    pass

        self._srv = _ThreadingTCPServer(("127.0.0.1", 0), RejectHandler)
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
