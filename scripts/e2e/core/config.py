"""Configuration, binary discovery, freshness checks, and test case registry."""

from __future__ import annotations

import os
import shutil
import tempfile
from contextlib import contextmanager
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Callable, Iterator, TypeVar

_F = TypeVar("_F", bound=Callable[..., object])

VALID_TIERS = ("1", "2", "3", "4", "redlines", "selftest")
VALID_SCOPES = ("non-av", "av-gui")
VALID_SCOPE_FILTERS = ("non-av", "av-gui", "all")

_REGISTERED_CASES: dict[tuple[str, str], dict[str, Any]] = {}


def e2e_case(
    *,
    tier: str,
    feature: str,
    case_id: str | None = None,
    description: str | None = None,
    scope: str = "non-av",
) -> Callable[[_F], _F]:
    """Attach tier, feature, and scope metadata to a unittest test method."""
    if tier not in VALID_TIERS:
        raise ValueError(f"Invalid E2E tier {tier!r}; expected one of {VALID_TIERS}")
    if scope not in VALID_SCOPES:
        raise ValueError(f"Invalid E2E scope {scope!r}; expected one of {VALID_SCOPES}")

    def decorator(func: _F) -> _F:
        resolved_id = case_id if case_id is not None else func.__name__
        meta: dict[str, Any] = {
            "tier": str(tier),
            "feature": str(feature),
            "scope": str(scope),
            "case_id": str(resolved_id),
            "description": description,
            "module": getattr(func, "__module__", ""),
            "qualname": getattr(func, "__qualname__", func.__name__),
            "method_name": func.__name__,
        }
        setattr(func, "_e2e_meta", dict(meta))
        setattr(func, "__e2e_tier__", str(tier))
        setattr(func, "__e2e_feature__", str(feature))
        setattr(func, "__e2e_scope__", str(scope))
        if case_id is not None:
            setattr(func, "__e2e_id__", case_id)
        if description is not None:
            setattr(func, "__e2e_description__", description)
        _REGISTERED_CASES[(meta["module"], meta["qualname"])] = dict(meta)
        return func

    return decorator


def list_registered_cases(
    *,
    tier: str | None = None,
    feature: str | None = None,
    scope: str | None = None,
) -> list[dict[str, Any]]:
    """Return registered @e2e_case metadata dicts, optionally filtered by tier/feature/scope."""
    if scope is not None and scope not in VALID_SCOPE_FILTERS:
        raise ValueError(f"Invalid E2E scope filter {scope!r}; expected one of {VALID_SCOPE_FILTERS}")
    results: list[dict[str, Any]] = []
    for meta in _REGISTERED_CASES.values():
        if tier is not None and tier != "all" and meta["tier"] != tier:
            continue
        if feature is not None and meta["feature"].upper() != feature.upper():
            continue
        if scope is not None and scope != "all" and meta["scope"] != scope:
            continue
        results.append(dict(meta))
    return results


def _find_tool(preferred: str, fallback_name: str) -> str:
    if os.path.exists(preferred) and os.access(preferred, os.X_OK):
        return preferred
    found = shutil.which(fallback_name)
    return found if found else preferred


@dataclass(frozen=True)
class E2EConfig:
    repo_root: Path
    debug_dir: Path
    release_dir: Path
    dovi_lib_dir: Path
    fusecore_cli: Path
    backend_cli: Path
    app_bundle: Path
    app_executable: Path
    app_debug_dylib: Path
    plugin_host_executable: Path
    samples_dir: Path
    e2e_build_dir: Path
    cache_dir: Path
    app_lock_file: Path
    previews_lock_file: Path
    default_report_path: Path
    launch_log: Path
    ffmpeg: str
    ffprobe: str
    openssl: str
    sqlite3: str
    dv_p5_sample: Path
    dv_p8_sample: Path

    @classmethod
    def from_env(cls, repo_root: Path | None = None) -> "E2EConfig":
        root = (repo_root or Path(__file__).resolve().parents[3]).resolve()
        debug_dir = root / ".build" / "debug"
        release_dir = root / ".build" / "release"
        dovi_lib_dir = root / ".build" / "dovi"
        app_bundle = root / ".build" / "app-dd" / "Build" / "Products" / "Debug" / "FreeFuse.app"
        e2e_build_dir = root / ".build" / "e2e"
        cache_env = os.environ.get("FREEFUSE_E2E_CACHE", "").strip()
        cache_dir = Path(cache_env).resolve() if cache_env else (e2e_build_dir / "cache")
        lock_base = cache_dir.parent if cache_env else e2e_build_dir
        samples_dir = root / "Samples"
        return cls(
            repo_root=root,
            debug_dir=debug_dir,
            release_dir=release_dir,
            dovi_lib_dir=dovi_lib_dir,
            fusecore_cli=debug_dir / "fusecore-cli",
            backend_cli=debug_dir / "freefuse-backend-cli",
            app_bundle=app_bundle,
            app_executable=app_bundle / "Contents" / "MacOS" / "FreeFuse",
            app_debug_dylib=app_bundle / "Contents" / "MacOS" / "FreeFuse.debug.dylib",
            plugin_host_executable=app_bundle / "Contents" / "MacOS" / "FreeFusePluginHost",
            samples_dir=samples_dir,
            e2e_build_dir=e2e_build_dir,
            cache_dir=cache_dir,
            app_lock_file=lock_base / "freefuse_app.lock",
            previews_lock_file=lock_base / "previews.lock",
            default_report_path=e2e_build_dir / "report.json",
            launch_log=Path.home() / "Library" / "Logs" / "FreeFuse" / "launch.log",
            ffmpeg=_find_tool("/opt/homebrew/bin/ffmpeg", "ffmpeg"),
            ffprobe=_find_tool("/opt/homebrew/bin/ffprobe", "ffprobe"),
            openssl=_find_tool("/opt/homebrew/bin/openssl", "openssl"),
            sqlite3=_find_tool("/usr/bin/sqlite3", "sqlite3"),
            dv_p5_sample=samples_dir / "DolbyVision" / "Test Jellyfin 1080p DV P5.mp4",
            dv_p8_sample=samples_dir / "DolbyVision" / "Test Jellyfin 1080p DV P8.1.mp4",
        )

    def ensure_dirs(self) -> None:
        self.e2e_build_dir.mkdir(parents=True, exist_ok=True)
        self.cache_dir.mkdir(parents=True, exist_ok=True)
        self.app_lock_file.parent.mkdir(parents=True, exist_ok=True)
        (self.e2e_build_dir / "tmp").mkdir(parents=True, exist_ok=True)

    @contextmanager
    def temp_workspace(self, prefix: str = "e2e_ws_") -> Iterator[Path]:
        self.ensure_dirs()
        tmp_root = self.e2e_build_dir / "tmp"
        path = Path(tempfile.mkdtemp(prefix=prefix, dir=str(tmp_root)))
        try:
            yield path
        finally:
            shutil.rmtree(path, ignore_errors=True)


_DEFAULT_CONFIG: E2EConfig | None = None


def get_config() -> E2EConfig:
    global _DEFAULT_CONFIG
    if _DEFAULT_CONFIG is None:
        _DEFAULT_CONFIG = E2EConfig.from_env()
    return _DEFAULT_CONFIG


_SOURCE_EXTS = {".swift", ".c", ".h", ".m", ".mm", ".metal", ".rs"}
_APP_EXTS = {".swift", ".c", ".h", ".m", ".mm", ".metal", ".yml", ".plist"}


def _latest_mtime(dirs: list[Path], exts: set[str]) -> tuple[float, Path | None]:
    latest = 0.0
    latest_path: Path | None = None
    for base in dirs:
        if not base.exists():
            continue
        for dirpath, dirnames, filenames in os.walk(base):
            dirnames[:] = [
                d
                for d in dirnames
                if d not in {".build", ".swiftpm", "FreeFuse.xcodeproj", "DerivedData", "target"}
            ]
            for fn in filenames:
                p = Path(dirpath) / fn
                if p.suffix.lower() not in exts:
                    continue
                try:
                    m = p.stat().st_mtime
                except OSError:
                    continue
                if m > latest:
                    latest = m
                    latest_path = p
    return latest, latest_path


def check_binary_freshness(config: E2EConfig | None = None) -> list[str]:
    """Compare source timestamps against .build/debug, .build/app-dd, and .build/release."""
    cfg = config or get_config()
    warnings: list[str] = []

    src_mtime, src_file = _latest_mtime(
        [cfg.repo_root / "Sources", cfg.repo_root / "Packages"],
        _SOURCE_EXTS,
    )
    app_mtime, app_file = _latest_mtime(
        [cfg.repo_root / "App"],
        _APP_EXTS,
    )

    debug_targets = [
        ("fusecore-cli", cfg.fusecore_cli),
        ("freefuse-backend-cli", cfg.backend_cli),
        ("libFreeFuseBackend.a", cfg.debug_dir / "libFreeFuseBackend.a"),
    ]
    for label, path in debug_targets:
        if not path.exists():
            warnings.append(f"Missing debug artifact: {label} ({path}); run `swift build`.")
        elif src_mtime > path.stat().st_mtime + 1.0:
            warnings.append(
                f"Stale debug artifact {label}: older than {src_file}; run `swift build`."
            )

    app_check = cfg.app_debug_dylib if cfg.app_debug_dylib.exists() else cfg.app_executable
    latest_for_app = max(src_mtime, app_mtime)
    newest_app_src = app_file if app_mtime >= src_mtime else src_file
    if not app_check.exists():
        warnings.append(f"Missing FreeFuse.app debug build ({app_check}); run `scripts/build_app.sh`.")
    elif latest_for_app > app_check.stat().st_mtime + 1.0:
        warnings.append(
            f"Stale FreeFuse.app ({app_check.name}): older than {newest_app_src}; run `scripts/build_app.sh`."
        )

    if not cfg.plugin_host_executable.exists():
        warnings.append(
            f"Missing FreeFusePluginHost ({cfg.plugin_host_executable}); run `scripts/build_app.sh`."
        )

    release_cli = cfg.release_dir / "fusecore-cli"
    if release_cli.exists() and src_mtime > release_cli.stat().st_mtime + 1.0:
        warnings.append(
            f"Notice: .build/release/fusecore-cli is stale (older than {src_file}); using .build/debug/."
        )

    return warnings
