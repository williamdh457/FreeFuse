"""Isolated per-feature opaque-box Swift probe compiler and runner (no @testable import)."""

from __future__ import annotations

import fcntl
import hashlib
import os
import platform
import re
import subprocess
import time
from dataclasses import dataclass
from pathlib import Path

from .config import E2EConfig, get_config

_TESTABLE_RE = re.compile(r"@testable\s+import\b")

_SYSTEM_FRAMEWORKS = (
    "Metal",
    "MetalFX",
    "CoreVideo",
    "VideoToolbox",
    "CoreMedia",
    "AVFoundation",
    "QuartzCore",
    "AppKit",
    "NetFS",
    "Security",
    "Network",
)


@dataclass
class ProbeResult:
    probe_name: str
    compiled: bool
    compile_error: str
    returncode: int
    stdout: str
    stderr: str
    compile_time_s: float
    run_time_s: float
    binary_path: Path

    @property
    def ok(self) -> bool:
        return self.compiled and self.returncode == 0


def _detect_target_triple() -> str:
    arch = platform.machine() or "arm64"
    mac_ver = platform.mac_ver()[0]
    major = mac_ver.split(".")[0] if mac_ver else "15"
    if not major.isdigit():
        major = "15"
    return f"{arch}-apple-macosx{major}.0"


def _ensure_symlink(link_path: Path, target_path: Path) -> None:
    if not target_path.exists():
        return
    if link_path.is_symlink():
        if link_path.resolve() == target_path.resolve():
            return
        link_path.unlink()
    elif link_path.exists():
        return
    link_path.symlink_to(target_path)


def run_public_swift_probe(
    probe_name: str,
    swift_source: str,
    *,
    env: dict[str, str] | None = None,
    timeout: int = 30,
    config: E2EConfig | None = None,
) -> ProbeResult:
    """Compile and run an isolated Swift probe against .build/debug/libFreeFuseBackend.a without @testable."""
    if _TESTABLE_RE.search(swift_source):
        raise RuntimeError("Forbidden @testable import in opaque-box E2E probe")

    cfg = config or get_config()
    cfg.ensure_dirs()
    lib_backend = cfg.debug_dir / "libFreeFuseBackend.a"
    lib_mtime = str(lib_backend.stat().st_mtime) if lib_backend.exists() else "missing"
    target_triple = _detect_target_triple()

    safe_name = re.sub(r"[^A-Za-z0-9_.-]+", "_", probe_name)
    key = hashlib.sha256(
        f"{swift_source}\n--mtime={lib_mtime}\n--target={target_triple}".encode("utf-8")
    ).hexdigest()[:16]

    probe_dir = cfg.cache_dir / "probes" / f"{safe_name}_{key}"
    probe_dir.mkdir(parents=True, exist_ok=True)
    src_path = probe_dir / "probe.swift"
    bin_path = probe_dir / "probe_bin"
    lock_path = probe_dir / "compile.lock"

    _ensure_symlink(probe_dir / "FuseCore_FuseCore.bundle", cfg.debug_dir / "FuseCore_FuseCore.bundle")
    _ensure_symlink(probe_dir / "GRDB_GRDB.bundle", cfg.debug_dir / "GRDB_GRDB.bundle")

    compile_time = 0.0
    with lock_path.open("a+") as lk:
        fcntl.flock(lk.fileno(), fcntl.LOCK_EX)
        try:
            if not bin_path.exists() or not src_path.exists() or src_path.read_text(encoding="utf-8") != swift_source:
                src_path.write_text(swift_source, encoding="utf-8")
                if bin_path.exists():
                    bin_path.unlink()

                cmd = [
                    "swiftc",
                    "-parse-as-library",
                    "-target",
                    target_triple,
                    "-I",
                    str(cfg.debug_dir),
                    "-I",
                    str(cfg.repo_root / "Sources" / "CFFmpeg"),
                    "-I",
                    str(cfg.repo_root / "Sources" / "CLibass"),
                    "-I",
                    str(cfg.repo_root / "Sources" / "CDoviBridge"),
                    "-I",
                    str(cfg.repo_root / "Packages" / "MediaSources" / "Sources" / "CCurl"),
                    "-I",
                    str(cfg.repo_root / "Packages" / "MediaSources" / "Sources" / "CLibSSH2"),
                    "-I",
                    str(cfg.repo_root / ".build" / "checkouts" / "GRDB.swift" / "Sources" / "GRDBSQLite"),
                    "-Xcc",
                    "-I/opt/homebrew/include",
                    "-L",
                    str(cfg.debug_dir),
                    "-L",
                    str(cfg.dovi_lib_dir),
                    "-L",
                    "/opt/homebrew/lib",
                    "-Xlinker",
                    "-rpath",
                    "-Xlinker",
                    "/opt/homebrew/lib",
                    "-lFreeFuseBackend",
                    "-lfreefuse_dovi",
                    "-lavcodec",
                    "-lavfilter",
                    "-lavformat",
                    "-lavutil",
                    "-lswresample",
                    "-lswscale",
                    "-lass",
                    "-lbluray",
                    "-ludfread",
                    "-lcurl",
                    "-lsqlite3",
                    "-lc++",
                ]
                for fw in _SYSTEM_FRAMEWORKS:
                    cmd.extend(["-framework", fw])
                cmd.extend(["-o", str(bin_path), str(src_path)])

                t0 = time.monotonic()
                comp = subprocess.run(
                    cmd,
                    cwd=str(probe_dir),
                    capture_output=True,
                    text=True,
                    timeout=30,
                )
                compile_time = time.monotonic() - t0
                if comp.returncode != 0:
                    return ProbeResult(
                        probe_name=probe_name,
                        compiled=False,
                        compile_error=comp.stderr.strip() or comp.stdout.strip(),
                        returncode=comp.returncode,
                        stdout=comp.stdout,
                        stderr=comp.stderr,
                        compile_time_s=round(compile_time, 4),
                        run_time_s=0.0,
                        binary_path=bin_path,
                    )
        finally:
            fcntl.flock(lk.fileno(), fcntl.LOCK_UN)

    merged_env = os.environ.copy()
    if env:
        merged_env.update(env)

    t1 = time.monotonic()
    run_res = subprocess.run(
        [str(bin_path)],
        cwd=str(probe_dir),
        env=merged_env,
        capture_output=True,
        text=True,
        timeout=timeout,
    )
    run_time = time.monotonic() - t1

    return ProbeResult(
        probe_name=probe_name,
        compiled=True,
        compile_error="",
        returncode=run_res.returncode,
        stdout=run_res.stdout,
        stderr=run_res.stderr,
        compile_time_s=round(compile_time, 4),
        run_time_s=round(run_time, 4),
        binary_path=bin_path,
    )
