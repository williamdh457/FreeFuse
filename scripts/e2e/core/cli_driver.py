"""Subprocess drivers for fusecore-cli, freefuse-backend-cli, FreeFuse.app, and FreeFusePluginHost."""

from __future__ import annotations

import base64
import fcntl
import json
import os
import select
import shutil
import signal
import subprocess
import tempfile
import threading
import time
import uuid
from contextlib import contextmanager
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Iterator

from .analyzers import parse_launch_log
from .config import E2EConfig, get_config

_APP_THREAD_LOCK = threading.Lock()
_PREVIEWS_THREAD_LOCK = threading.Lock()


@dataclass
class CLIResult:
    command: list[str]
    returncode: int
    stdout: str
    stderr: str
    duration_s: float

    @property
    def ok(self) -> bool:
        return self.returncode == 0


@dataclass
class BackendCLIResult(CLIResult):
    json_data: Any = None
    error: str | None = None
    error_message: str | None = None


def _format_headers_env(headers: dict[str, str] | None) -> str | None:
    if not headers:
        return None
    return "|".join(f"{k}: {v}" for k, v in headers.items())


def run_fusecore(
    args: list[str | Path],
    *,
    env: dict[str, str] | None = None,
    timeout: int = 60,
    check: bool = False,
    config: E2EConfig | None = None,
) -> CLIResult:
    """Invoke .build/debug/fusecore-cli with deterministic cwd and non-activating background env defaults.

    Note: `window` invocations default to background-safe env (`FREEFUSE_NO_ACTIVATE=1`,
    `FREEFUSE_BACKGROUND_TEST=1`) and must not require `--keep-visible` or foreground focus.
    """
    cfg = config or get_config()
    cfg.ensure_dirs()
    str_args = [str(a) for a in args]
    cmd = [str(cfg.fusecore_cli)] + str_args
    merged_env = os.environ.copy()
    merged_env.setdefault("FC_SILENT_TEST", "1")
    merged_env.setdefault("FREEFUSE_NO_ACTIVATE", "1")
    merged_env.setdefault("FREEFUSE_BACKGROUND_TEST", "1")
    if env:
        merged_env.update(env)

    is_previews = len(str_args) > 0 and str_args[0] == "previews"

    def _exec() -> CLIResult:
        t0 = time.monotonic()
        proc = subprocess.run(
            cmd,
            cwd=str(cfg.repo_root),
            env=merged_env,
            capture_output=True,
            text=True,
            timeout=timeout,
        )
        dt = time.monotonic() - t0
        res = CLIResult(
            command=cmd,
            returncode=proc.returncode,
            stdout=proc.stdout,
            stderr=proc.stderr,
            duration_s=round(dt, 4),
        )
        if check and res.returncode != 0:
            raise RuntimeError(
                f"fusecore-cli failed (rc={res.returncode}): {' '.join(cmd)}\n"
                f"stdout={res.stdout}\nstderr={res.stderr}"
            )
        return res

    if is_previews:
        Path("/tmp/ff").mkdir(parents=True, exist_ok=True)
        with _PREVIEWS_THREAD_LOCK:
            with cfg.previews_lock_file.open("a+") as lk:
                fcntl.flock(lk.fileno(), fcntl.LOCK_EX)
                try:
                    return _exec()
                finally:
                    fcntl.flock(lk.fileno(), fcntl.LOCK_UN)
    return _exec()


def probe_media(path: str | Path, *, timeout: int = 30, config: E2EConfig | None = None) -> CLIResult:
    return run_fusecore(["probe", str(path)], timeout=timeout, config=config)


def extract_frame(
    path: str | Path,
    *,
    at: float = 0.0,
    out_png: str | Path,
    sw: bool = False,
    render: str | None = None,
    decoder: str | None = None,
    sub: str | int | None = None,
    tonemap: str | None = None,
    dynamic_peak: bool = False,
    headroom: float | None = None,
    ref_headroom: float | None = None,
    gamut: str | None = None,
    no_dovi: bool = False,
    display_709: bool = False,
    dump_linear: str | Path | None = None,
    extra_args: list[str] | None = None,
    env: dict[str, str] | None = None,
    timeout: int = 60,
    config: E2EConfig | None = None,
) -> CLIResult:
    out_p = Path(out_png)
    out_p.parent.mkdir(parents=True, exist_ok=True)
    args: list[str | Path] = ["frame", str(path), "--at", str(at), "--out", str(out_p)]
    if sw:
        args.append("--sw")
    if render:
        args += ["--render", render]
    if decoder:
        args += ["--decoder", decoder]
    if sub is not None:
        args += ["--sub", str(sub)]
    if tonemap:
        args += ["--tonemap", tonemap]
    if dynamic_peak:
        args.append("--dynamic-peak")
    if headroom is not None:
        args += ["--headroom", str(headroom)]
    if ref_headroom is not None:
        args += ["--ref-headroom", str(ref_headroom)]
    if gamut:
        args += ["--gamut", gamut]
    if no_dovi:
        args.append("--no-dovi")
    if display_709:
        args.append("--display-709")
    if dump_linear is not None:
        args += ["--dump-linear", str(dump_linear)]
    if extra_args:
        args.extend(extra_args)
    return run_fusecore(args, env=env, timeout=timeout, config=config)


def play_headless(
    path: str | Path,
    *,
    duration: float = 3.0,
    dump_pcm: str | Path | None = None,
    headers: dict[str, str] | None = None,
    start: float | None = None,
    mute: bool = True,
    no_passthrough: bool = False,
    audio_output: str | None = None,
    render: str | None = None,
    decoder: str | None = None,
    rate: float | None = None,
    host_display: bool = False,
    host_hdr: bool = False,
    ffmpeg_http: bool = False,
    sw: bool = False,
    extra_args: list[str] | None = None,
    env: dict[str, str] | None = None,
    timeout: int = 60,
    config: E2EConfig | None = None,
) -> CLIResult:
    args: list[str | Path] = ["play", str(path), "--duration", str(duration)]
    if mute:
        args.append("--mute")
    if no_passthrough:
        args.append("--no-passthrough")
    if dump_pcm is not None:
        Path(dump_pcm).parent.mkdir(parents=True, exist_ok=True)
        args += ["--dump-pcm", str(dump_pcm)]
    if start is not None:
        args += ["--start", str(start)]
    if audio_output:
        args += ["--audio-output", audio_output]
    if render:
        args += ["--render", render]
    if decoder:
        args += ["--decoder", decoder]
    if rate is not None:
        args += ["--rate", str(rate)]
    if host_display:
        args.append("--host-display")
    if host_hdr:
        args.append("--host-hdr")
    if ffmpeg_http:
        args.append("--ffmpeg-http")
    if sw:
        args.append("--sw")
    if extra_args:
        args.extend(extra_args)

    merged_env = dict(env or {})
    hdr_val = _format_headers_env(headers)
    if hdr_val:
        merged_env["FC_HEADERS"] = hdr_val
    return run_fusecore(args, env=merged_env or None, timeout=timeout, config=config)


def seek_test(
    path: str | Path,
    *,
    decoder: str | None = None,
    headers: dict[str, str] | None = None,
    env: dict[str, str] | None = None,
    timeout: int = 60,
    config: E2EConfig | None = None,
) -> CLIResult:
    args: list[str | Path] = ["seek-test", str(path)]
    if decoder:
        args += ["--decoder", decoder]
    merged_env = dict(env or {})
    hdr_val = _format_headers_env(headers)
    if hdr_val:
        merged_env["FC_HEADERS"] = hdr_val
    return run_fusecore(args, env=merged_env or None, timeout=timeout, config=config)


def run_window(
    path: str | Path,
    *,
    duration: float = 4.0,
    mute: bool = True,
    extra_args: list[str] | None = None,
    env: dict[str, str] | None = None,
    timeout: int = 60,
    config: E2EConfig | None = None,
) -> CLIResult:
    """Run `fusecore-cli window` in non-activating background-compatible mode (never forces `--keep-visible`)."""
    args: list[str | Path] = ["window", str(path), "--duration", str(duration)]
    if mute:
        args.append("--mute")
    if extra_args:
        args.extend(extra_args)
    return run_fusecore(args, env=env, timeout=timeout, config=config)


def run_backend_cli(
    args: list[str | Path],
    *,
    data_dir: Path | str,
    offline: bool = True,
    env: dict[str, str] | None = None,
    timeout: int = 60,
    parse_json: bool = True,
    config: E2EConfig | None = None,
) -> BackendCLIResult:
    """Invoke .build/debug/freefuse-backend-cli with mandatory --data-dir isolation."""
    cfg = config or get_config()
    dd = Path(data_dir)
    dd.mkdir(parents=True, exist_ok=True)
    cmd = [str(cfg.backend_cli), "--data-dir", str(dd)]
    if offline:
        cmd.append("--offline")
    cmd.extend(str(a) for a in args)

    merged_env = os.environ.copy()
    if env:
        merged_env.update(env)

    t0 = time.monotonic()
    proc = subprocess.run(
        cmd,
        cwd=str(cfg.repo_root),
        env=merged_env,
        capture_output=True,
        text=True,
        timeout=timeout,
    )
    dt = time.monotonic() - t0

    parsed = None
    err = None
    err_msg = None
    if parse_json and proc.stdout.strip():
        try:
            parsed = json.loads(proc.stdout)
            if isinstance(parsed, dict) and proc.returncode != 0:
                err = parsed.get("error")
                err_msg = parsed.get("message")
        except json.JSONDecodeError:
            parsed = None

    return BackendCLIResult(
        command=cmd,
        returncode=proc.returncode,
        stdout=proc.stdout,
        stderr=proc.stderr,
        duration_s=round(dt, 4),
        json_data=parsed,
        error=err,
        error_message=err_msg,
    )


@contextmanager
def isolated_backend_source(
    data_dir: Path | str,
    add_args: list[str | Path],
    *,
    secret_env: dict[str, str] | None = None,
    offline: bool = True,
    config: E2EConfig | None = None,
) -> Iterator[tuple[str | None, BackendCLIResult]]:
    """Add a source via backend CLI and guarantee `remove <UUID>` cleanup in finally."""
    source_id: str | None = None
    res = run_backend_cli(
        add_args,
        data_dir=data_dir,
        offline=offline,
        env=secret_env,
        config=config,
    )
    if res.returncode == 0 and isinstance(res.json_data, dict):
        source_id = res.json_data.get("id")
    try:
        yield source_id, res
    finally:
        if source_id:
            try:
                run_backend_cli(
                    ["remove", source_id],
                    data_dir=data_dir,
                    offline=offline,
                    config=config,
                )
            except Exception:
                pass


@dataclass
class AppSession:
    proc: subprocess.Popen[bytes]
    launch_log_path: Path
    log_start_offset: int
    data_dir: Path
    stdout_log_path: Path | None = None
    stderr_log_path: Path | None = None

    def read_stdout(self) -> str:
        if self.stdout_log_path is None or not self.stdout_log_path.exists():
            return ""
        return self.stdout_log_path.read_text(encoding="utf-8", errors="replace")

    def read_stderr(self) -> str:
        if self.stderr_log_path is None or not self.stderr_log_path.exists():
            return ""
        return self.stderr_log_path.read_text(encoding="utf-8", errors="replace")

    def read_new_launch_log(self, *, parse: bool = True, pid_only: bool = True) -> list[dict[str, Any]] | str:
        if not self.launch_log_path.exists():
            return [] if parse else ""
        if parse:
            events = parse_launch_log(self.launch_log_path, start_offset=self.log_start_offset)
            if pid_only:
                return [ev for ev in events if ev.get("pid") == self.proc.pid]
            return events
        with self.launch_log_path.open("rb") as fh:
            fh.seek(self.log_start_offset)
            raw = fh.read().decode("utf-8", errors="replace")
        if not pid_only:
            return raw
        pid_token = f" pid={self.proc.pid} "
        filtered = [ln for ln in raw.splitlines() if pid_token in ln]
        return ("\n".join(filtered) + "\n") if filtered else ""

    def wait_for_log_event(
        self,
        event_name: str,
        timeout: float = 10.0,
        *,
        pid_only: bool = True,
    ) -> dict[str, Any] | None:
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            exited = self.proc.poll() is not None
            events = self.read_new_launch_log(parse=True, pid_only=pid_only)
            assert isinstance(events, list)
            for ev in events:
                if ev.get("event") == event_name:
                    return ev
            if exited:
                break
            time.sleep(0.05)
        return None

    def wait_until_exit(self, timeout: float = 10.0) -> int:
        return self.proc.wait(timeout=timeout)

    def background_telemetry_summary(self, *, pid_only: bool = True) -> dict[str, Any]:
        """Inspect launch.log telemetry without treating `active=false` or `occluded` states as failures."""
        events = self.read_new_launch_log(parse=True, pid_only=pid_only)
        assert isinstance(events, list)
        occlusion_events = [ev for ev in events if ev.get("event") == "occlusion"]
        hidden_observed = any("hidden=true" in str(ev.get("detail") or "") for ev in occlusion_events)
        return {
            "event_count": len(events),
            "occlusion_events": occlusion_events,
            "hidden_or_occluded_observed": hidden_observed,
            "background_resilient": True,
        }


def _list_pids_for_executable(exe_path: Path) -> set[int]:
    target = str(exe_path)
    proc = subprocess.run(["ps", "-axo", "pid=,args="], capture_output=True, text=True, timeout=10)
    pids: set[int] = set()
    if proc.returncode != 0:
        return pids
    for line in proc.stdout.splitlines():
        line = line.strip()
        if not line:
            continue
        parts = line.split(None, 1)
        if len(parts) != 2:
            continue
        pid_s, args = parts
        if args.startswith(target):
            try:
                pids.add(int(pid_s))
            except ValueError:
                continue
    return pids


@contextmanager
def launch_app_isolated(
    data_dir: Path | str,
    *,
    offline: bool = True,
    extra_env: dict[str, str] | None = None,
    url_arg: str | None = None,
    use_open: bool = False,
    config: E2EConfig | None = None,
) -> Iterator[AppSession]:
    """Serialize FreeFuse.app debug runs via flock, isolate FREEFUSE_DATA_DIR, and filter launch.log by PID.

    Always injects `FREEFUSE_NO_ACTIVATE=1` and `FREEFUSE_BACKGROUND_TEST=1` by default so the app
    never steals foreground focus and continues running when unfocused/occluded. If `use_open=True`,
    uses `/usr/bin/open -g -j -n -a ...` (strictly background + hidden, never foreground `open`).
    """
    cfg = config or get_config()
    cfg.ensure_dirs()
    dd = Path(data_dir)
    dd.mkdir(parents=True, exist_ok=True)
    app_log_dir = Path(tempfile.mkdtemp(prefix="ff_app_logs_", dir=str(cfg.e2e_build_dir / "tmp")))
    stdout_path = app_log_dir / "stdout.log"
    stderr_path = app_log_dir / "stderr.log"

    with _APP_THREAD_LOCK:
        with cfg.app_lock_file.open("a+") as lk:
            fcntl.flock(lk.fileno(), fcntl.LOCK_EX)
            try:
                log_offset = cfg.launch_log.stat().st_size if cfg.launch_log.exists() else 0
                merged_env = os.environ.copy()
                merged_env["FREEFUSE_DATA_DIR"] = str(dd)
                merged_env.setdefault("FC_SILENT_TEST", "1")
                merged_env["FREEFUSE_NO_ACTIVATE"] = "1"
                merged_env["FREEFUSE_BACKGROUND_TEST"] = "1"
                if offline:
                    merged_env["FREEFUSE_OFFLINE"] = "1"
                if extra_env:
                    merged_env.update(extra_env)

                if use_open:
                    pids_before = _list_pids_for_executable(cfg.app_executable)
                    open_cmd = [
                        "/usr/bin/open",
                        "-g",
                        "-j",
                        "-n",
                        "-a",
                        str(cfg.app_bundle),
                        "--env",
                        f"FREEFUSE_DATA_DIR={dd}",
                        "--env",
                        f"FC_SILENT_TEST={merged_env['FC_SILENT_TEST']}",
                        "--env",
                        f"FREEFUSE_NO_ACTIVATE={merged_env['FREEFUSE_NO_ACTIVATE']}",
                        "--env",
                        f"FREEFUSE_BACKGROUND_TEST={merged_env['FREEFUSE_BACKGROUND_TEST']}",
                    ]
                    if offline:
                        open_cmd.extend(["--env", "FREEFUSE_OFFLINE=1"])
                    if extra_env:
                        for k, v in extra_env.items():
                            open_cmd.extend(["--env", f"{k}={v}"])
                    if url_arg:
                        open_cmd.append(url_arg)
                    open_res = subprocess.run(open_cmd, capture_output=True, text=True, timeout=15)
                    if open_res.returncode != 0:
                        raise RuntimeError(f"/usr/bin/open -g -j failed (rc={open_res.returncode}): {open_res.stderr.strip()}")
                    spawned_pids: set[int] = set()
                    deadline = time.monotonic() + 5.0
                    while time.monotonic() < deadline:
                        diff = _list_pids_for_executable(cfg.app_executable) - pids_before
                        if diff:
                            spawned_pids = diff
                            break
                        time.sleep(0.1)
                    if not spawned_pids:
                        raise RuntimeError("Launched FreeFuse.app via open -g -j -n but could not identify spawned PID")
                    target_pid = sorted(spawned_pids)[0]

                    class _OpenedProcessProxy:
                        def __init__(self, pid: int) -> None:
                            self.pid = pid
                            self.returncode: int | None = None

                        def poll(self) -> int | None:
                            try:
                                os.kill(self.pid, 0)
                                return None
                            except ProcessLookupError:
                                if self.returncode is None:
                                    self.returncode = 0
                                return self.returncode

                        def terminate(self) -> None:
                            try:
                                os.kill(self.pid, signal.SIGTERM)
                            except ProcessLookupError:
                                self.returncode = 0

                        def kill(self) -> None:
                            try:
                                os.kill(self.pid, signal.SIGKILL)
                            except ProcessLookupError:
                                self.returncode = -signal.SIGKILL

                        def wait(self, timeout: float | None = None) -> int:
                            dl = (time.monotonic() + timeout) if timeout is not None else None
                            while self.poll() is None:
                                if dl is not None and time.monotonic() >= dl:
                                    raise subprocess.TimeoutExpired(open_cmd, timeout or 0.0)
                                time.sleep(0.05)
                            return self.returncode or 0

                    proc: Any = _OpenedProcessProxy(target_pid)
                else:
                    cmd = [str(cfg.app_executable)]
                    if url_arg:
                        cmd.append(url_arg)

                    with stdout_path.open("wb") as out_fh, stderr_path.open("wb") as err_fh:
                        proc = subprocess.Popen(
                            cmd,
                            cwd=str(cfg.repo_root),
                            env=merged_env,
                            stdout=out_fh,
                            stderr=err_fh,
                        )
                session = AppSession(
                    proc=proc,
                    launch_log_path=cfg.launch_log,
                    log_start_offset=log_offset,
                    data_dir=dd,
                    stdout_log_path=stdout_path,
                    stderr_log_path=stderr_path,
                )
                try:
                    yield session
                finally:
                    if proc.poll() is None:
                        proc.terminate()
                        try:
                            proc.wait(timeout=2.0)
                        except subprocess.TimeoutExpired:
                            proc.kill()
                            proc.wait(timeout=2.0)
            finally:
                fcntl.flock(lk.fileno(), fcntl.LOCK_UN)
                shutil.rmtree(app_log_dir, ignore_errors=True)


_DEFAULT_SNAPSHOT: dict[str, Any] = {
    "isPlaying": False,
    "position": 0.0,
    "duration": 0.0,
    "rate": 1.0,
    "volume": 1.0,
    "title": "",
    "audioTracks": [],
    "subtitleTracks": [],
}


@dataclass
class WatchdogKillResult:
    elapsed_ms: float
    returncode: int | None
    sigterm_ignored: bool
    killed_by_sigkill: bool


class PluginHostClient:
    """NDJSON IPC client for FreeFusePluginHost with strict Swift `_0` associated-value wrapping."""

    def __init__(
        self,
        *,
        config: E2EConfig | None = None,
        extra_env: dict[str, str] | None = None,
    ) -> None:
        self.cfg = config or get_config()
        self.extra_env = dict(extra_env) if extra_env is not None else {}
        self.proc: subprocess.Popen[bytes] | None = None
        self._buf = bytearray()
        self.events: list[dict[str, Any]] = []

    def __enter__(self) -> "PluginHostClient":
        self.start()
        return self

    def __exit__(self, exc_type: Any, exc: Any, tb: Any) -> None:
        self.close()

    def start(self) -> None:
        if self.proc is not None:
            return
        self.proc = subprocess.Popen(
            [str(self.cfg.plugin_host_executable)],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=self.extra_env,
            bufsize=0,
        )

    def _send_raw(self, payload: dict[str, Any]) -> None:
        assert self.proc is not None and self.proc.stdin is not None
        line = (json.dumps(payload, separators=(",", ":")) + "\n").encode("utf-8")
        self.proc.stdin.write(line)
        self.proc.stdin.flush()

    def _read_next_event(self, timeout: float) -> dict[str, Any] | None:
        assert self.proc is not None and self.proc.stdout is not None
        fd = self.proc.stdout.fileno()
        deadline = time.monotonic() + timeout
        while True:
            nl = self._buf.find(b"\n")
            if nl != -1:
                raw_line = bytes(self._buf[:nl]).decode("utf-8", errors="replace").strip()
                del self._buf[: nl + 1]
                if not raw_line:
                    continue
                ev = json.loads(raw_line)
                self.events.append(ev)
                return ev
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                return None
            readable, _, _ = select.select([fd], [], [], remaining)
            if not readable:
                return None
            chunk = os.read(fd, 65536)
            if not chunk:
                return None
            self._buf.extend(chunk)

    def read_events(self, timeout: float = 0.25) -> list[dict[str, Any]]:
        collected: list[dict[str, Any]] = []
        deadline = time.monotonic() + timeout
        while True:
            rem = deadline - time.monotonic()
            if rem <= 0:
                break
            ev = self._read_next_event(rem)
            if ev is None:
                break
            collected.append(ev)
        return collected

    def initialize(
        self,
        plugin_id: str,
        script: str,
        permissions: list[str] | None = None,
        *,
        entry_name: str = "main.js",
        snapshot: dict[str, Any] | None = None,
        instance_id: str | None = None,
        session_id: str | None = None,
        playback_epoch: str | None = None,
        window_id: int | None = None,
        preferences: dict[str, Any] | None = None,
        lan_endpoints: list[str] | None = None,
        timeout: float = 2.0,
    ) -> dict[str, Any]:
        payload: dict[str, Any] = {
            "pluginID": plugin_id,
            "instanceID": instance_id or str(uuid.uuid4()),
            "entryName": entry_name,
            "scriptBase64": base64.b64encode(script.encode("utf-8")).decode("ascii"),
            "approvedPermissions": list(permissions or []),
            "initialSnapshot": dict(snapshot or _DEFAULT_SNAPSHOT),
            "initialPreferences": dict(preferences or {}),
        }
        if lan_endpoints is not None:
            payload["approvedLANEndpoints"] = lan_endpoints
        if session_id is not None:
            payload["initialSessionID"] = session_id
        if playback_epoch is not None:
            payload["initialPlaybackEpoch"] = playback_epoch
        if window_id is not None:
            payload["initialWindowID"] = window_id

        self._send_raw({"initialize": {"_0": payload}})

        logs: list[dict[str, Any]] = []
        extra: list[dict[str, Any]] = []
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            ev = self._read_next_event(max(0.01, deadline - time.monotonic()))
            if ev is None:
                break
            if "initialized" in ev:
                init_body = ev["initialized"].get("_0", ev["initialized"])
                return {
                    "ok": bool(init_body.get("ok")),
                    "menuItems": init_body.get("menuItems", []),
                    "error": init_body.get("error"),
                    "logs": logs,
                    "events": extra,
                }
            if "log" in ev:
                logs.append(ev["log"].get("_0", ev["log"]))
            else:
                extra.append(ev)
        raise TimeoutError(f"Timed out waiting for PluginHost initialized event (logs={logs})")

    def update_snapshot(
        self,
        snapshot: dict[str, Any],
        *,
        session_id: str | None = None,
        playback_epoch: str | None = None,
        window_id: int | None = None,
    ) -> None:
        payload: dict[str, Any] = {"snapshot": snapshot}
        if session_id is not None:
            payload["sessionID"] = session_id
        if playback_epoch is not None:
            payload["playbackEpoch"] = playback_epoch
        if window_id is not None:
            payload["windowID"] = window_id
        self._send_raw({"updateSnapshot": {"_0": payload}})

    def _wait_ack(self, seq: int, timeout: float) -> dict[str, Any]:
        collected: list[dict[str, Any]] = []
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            ev = self._read_next_event(max(0.01, deadline - time.monotonic()))
            if ev is None:
                break
            if "ack" in ev:
                ack_body = ev["ack"]
                ack_seq = ack_body.get("seq") if isinstance(ack_body, dict) else None
                if ack_seq == seq:
                    return {"ack": ack_seq, "events": collected}
            collected.append(ev)
        raise TimeoutError(f"Timed out waiting for ack seq={seq}")

    def dispatch_event(
        self,
        seq: int,
        name: str,
        payload: dict[str, Any] | None = None,
        *,
        session_id: str | None = None,
        playback_epoch: str | None = None,
        window_id: int | None = None,
        timeout: float = 2.0,
    ) -> dict[str, Any]:
        body: dict[str, Any] = {
            "seq": seq,
            "name": name,
            "payload": dict(payload or {}),
        }
        if session_id is not None:
            body["sessionID"] = session_id
        if playback_epoch is not None:
            body["playbackEpoch"] = playback_epoch
        if window_id is not None:
            body["windowID"] = window_id
        self._send_raw({"dispatchEvent": {"_0": body}})
        return self._wait_ack(seq, timeout)

    def invoke_menu_item(
        self,
        seq: int,
        item_id: str,
        *,
        session_id: str | None = None,
        playback_epoch: str | None = None,
        window_id: int | None = None,
        timeout: float = 2.0,
    ) -> dict[str, Any]:
        body: dict[str, Any] = {"seq": seq, "itemID": item_id}
        if session_id is not None:
            body["sessionID"] = session_id
        if playback_epoch is not None:
            body["playbackEpoch"] = playback_epoch
        if window_id is not None:
            body["windowID"] = window_id
        self._send_raw({"invokeMenuItem": {"_0": body}})
        return self._wait_ack(seq, timeout)

    def send_initialize_async(
        self,
        plugin_id: str,
        script: str,
        permissions: list[str] | None = None,
        *,
        entry_name: str = "main.js",
        instance_id: str | None = None,
    ) -> None:
        payload: dict[str, Any] = {
            "pluginID": plugin_id,
            "instanceID": instance_id or str(uuid.uuid4()),
            "entryName": entry_name,
            "scriptBase64": base64.b64encode(script.encode("utf-8")).decode("ascii"),
            "approvedPermissions": list(permissions or []),
            "initialSnapshot": dict(_DEFAULT_SNAPSHOT),
            "initialPreferences": {},
        }
        self._send_raw({"initialize": {"_0": payload}})

    def enforce_watchdog_kill(self, budget_ms: int = 500, grace_ms: int = 50) -> WatchdogKillResult:
        """Simulate host-side 500ms execution budget + 50ms SIGTERM grace + SIGKILL."""
        assert self.proc is not None
        t0 = time.monotonic()
        time.sleep(budget_ms / 1000.0)
        sigterm_ignored = False
        if self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=grace_ms / 1000.0)
            except subprocess.TimeoutExpired:
                sigterm_ignored = True
                self.proc.kill()
                self.proc.wait(timeout=1.0)
        elapsed_ms = (time.monotonic() - t0) * 1000.0
        rc = self.proc.returncode
        return WatchdogKillResult(
            elapsed_ms=round(elapsed_ms, 2),
            returncode=rc,
            sigterm_ignored=sigterm_ignored,
            killed_by_sigkill=(rc == -signal.SIGKILL),
        )

    def shutdown(self, timeout: float = 1.0) -> int:
        if self.proc is None:
            return 0
        if self.proc.poll() is None:
            try:
                self._send_raw({"shutdown": {}})
                self.proc.wait(timeout=timeout)
            except Exception:
                self.proc.kill()
                self.proc.wait(timeout=1.0)
        return self.proc.returncode if self.proc.returncode is not None else -1

    def close(self) -> None:
        if self.proc is None:
            return
        try:
            if self.proc.poll() is None:
                self.proc.terminate()
                try:
                    self.proc.wait(timeout=0.5)
                except subprocess.TimeoutExpired:
                    self.proc.kill()
                    self.proc.wait(timeout=1.0)
        finally:
            for pipe in (self.proc.stdin, self.proc.stdout, self.proc.stderr):
                if pipe is not None:
                    try:
                        pipe.close()
                    except OSError:
                        pass
            self.proc = None
