"""Redline gatekeepers (RL-01..RL-07) with reusable sandbox-testable check functions."""

from __future__ import annotations

import ast
import json
import os
import re
import subprocess
import unittest
import uuid
from pathlib import Path
from typing import Iterable

from core.analyzers import list_sqlite_tables, query_sqlite_readonly
from core.cli_driver import isolated_backend_source
from core.config import E2EConfig, e2e_case, get_config


def strip_c_style_comments(text: str) -> str:
    """Strip // and /* ... */ comments while preserving quoted string literals and line count."""
    out: list[str] = []
    n = len(text)
    i = 0
    in_string = False
    escape = False
    while i < n:
        ch = text[i]
        if in_string:
            out.append(ch)
            if escape:
                escape = False
            elif ch == "\\":
                escape = True
            elif ch == '"':
                in_string = False
            i += 1
            continue

        if ch == '"':
            in_string = True
            out.append(ch)
            i += 1
            continue

        if ch == "/" and i + 1 < n and text[i + 1] == "/":
            i += 2
            while i < n and text[i] != "\n":
                i += 1
            continue

        if ch == "/" and i + 1 < n and text[i + 1] == "*":
            i += 2
            while i + 1 < n and not (text[i] == "*" and text[i + 1] == "/"):
                if text[i] == "\n":
                    out.append("\n")
                i += 1
            i += 2
            continue

        out.append(ch)
        i += 1
    return "".join(out)


def _strip_hash_comments(text: str) -> str:
    lines = []
    for line in text.splitlines():
        stripped = line.lstrip()
        if stripped.startswith("#"):
            lines.append("")
        else:
            lines.append(line)
    return "\n".join(lines)


def _iter_source_files(
    repo_root: Path,
    roots: Iterable[str],
    exts: set[str],
) -> list[Path]:
    files: list[Path] = []
    for rel in roots:
        base = repo_root / rel
        if not base.exists():
            continue
        if base.is_file():
            if base.suffix.lower() in exts:
                files.append(base)
            continue
        for dirpath, dirnames, filenames in os.walk(base):
            dirnames[:] = [
                d
                for d in dirnames
                if d not in {".build", ".swiftpm", "FreeFuse.xcodeproj", "DerivedData", "target", ".git"}
            ]
            for fn in filenames:
                p = Path(dirpath) / fn
                if p.suffix.lower() in exts:
                    files.append(p)
    return sorted(files)


def check_android_redline(repo_root: Path, *, run_git: bool = True) -> list[str]:
    """RL-01: Android/ must have zero diff and zero references in active Mac manifests/scripts."""
    violations: list[str] = []

    if run_git and (repo_root / ".git").exists():
        for args in (
            ["git", "status", "--porcelain", "--", "Android/"],
            ["git", "diff", "HEAD", "--", "Android/"],
        ):
            res = subprocess.run(args, cwd=str(repo_root), capture_output=True, text=True, timeout=15)
            if res.returncode != 0:
                violations.append(f"Git check failed ({' '.join(args)}): {res.stderr.strip()}")
            elif res.stdout.strip():
                violations.append(f"Android/ modified or untracked ({' '.join(args)}): {res.stdout.strip()}")

    manifest_candidates = [
        repo_root / "Package.swift",
        repo_root / "App" / "project.yml",
        repo_root / "scripts" / "build_app.sh",
    ]
    packages_dir = repo_root / "Packages"
    if packages_dir.exists():
        for pkg_swift in packages_dir.glob("*/Package.swift"):
            manifest_candidates.append(pkg_swift)

    for mf in manifest_candidates:
        if not mf.exists():
            continue
        raw = mf.read_text(encoding="utf-8", errors="replace")
        cleaned = _strip_hash_comments(raw) if mf.suffix in {".yml", ".sh"} else strip_c_style_comments(raw)
        if re.search(r"\bAndroid\b", cleaned):
            violations.append(f"Manifest/build script references Android: {mf.relative_to(repo_root)}")

    return violations


def check_no_mpv_redline(
    repo_root: Path,
    *,
    binary_paths: list[Path] | None = None,
) -> list[str]:
    """RL-02: No libmpv dynamic linking, symbols, imports, or auto-fallback logic."""
    violations: list[str] = []

    for bpath in binary_paths or []:
        if not bpath.exists():
            continue
        if bpath.suffix != ".a":
            ot = subprocess.run(["otool", "-L", str(bpath)], capture_output=True, text=True, timeout=15)
            if ot.returncode == 0 and re.search(r"\bmpv\b|libmpv", ot.stdout, re.IGNORECASE):
                violations.append(f"otool -L detected mpv linkage in {bpath}")
        nm_cmd = ["nm", "-gU", str(bpath)] if bpath.suffix == ".a" else ["nm", "-u", str(bpath)]
        nm = subprocess.run(nm_cmd, capture_output=True, text=True, timeout=20)
        if nm.returncode == 0 and re.search(r"(?:^|[^A-Za-z0-9_])_?(?:lib)?mpv_[A-Za-z0-9_]+", nm.stdout):
            violations.append(f"nm detected mpv C symbol in {bpath}")

    code_files = _iter_source_files(
        repo_root,
        ["Sources", "Packages", "App", "Package.swift", "App/project.yml"],
        {".swift", ".c", ".h", ".m", ".mm", ".yml"},
    )
    mpv_patterns = [
        re.compile(r"\bimport\s+[^\n]*mpv\b", re.IGNORECASE),
        re.compile(r"\blibmpv\b", re.IGNORECASE),
        re.compile(r"\bmpv_(?:create|initialize|command|render_context)\b"),
        re.compile(r"fallback[^\n]{0,40}\bmpv\b", re.IGNORECASE),
        re.compile(r"\bmpv\b[^\n]{0,40}fallback", re.IGNORECASE),
    ]
    for cf in code_files:
        raw = cf.read_text(encoding="utf-8", errors="replace")
        cleaned = _strip_hash_comments(raw) if cf.suffix == ".yml" else strip_c_style_comments(raw)
        for pat in mpv_patterns:
            m = pat.search(cleaned)
            if m:
                violations.append(f"Forbidden mpv reference {m.group(0)!r} in {cf.relative_to(repo_root)}")
                break

    return violations


def check_frozen_icloud_trakt_redline(repo_root: Path) -> list[str]:
    """RL-03: iCloud/CloudKit and Trakt must remain unintegrated."""
    violations: list[str] = []
    code_files = _iter_source_files(
        repo_root,
        ["Sources", "Packages", "App", "App/project.yml"],
        {".swift", ".c", ".h", ".m", ".mm", ".plist", ".entitlements", ".yml"},
    )
    forbidden = [
        re.compile(r"\bimport\s+CloudKit\b"),
        re.compile(r"\bCKContainer\b"),
        re.compile(r"\bCKDatabase\b"),
        re.compile(r"\bCKRecord\b"),
        re.compile(r"\bCKSyncEngine\b"),
        re.compile(r"\bNSUbiquitousKeyValueStore\b"),
        re.compile(r"com\.apple\.developer\.icloud", re.IGNORECASE),
        re.compile(r"api\.trakt\.tv", re.IGNORECASE),
        re.compile(r"trakt\.tv/oauth", re.IGNORECASE),
        re.compile(r"\bTraktClient\b"),
        re.compile(r"\bTraktSync\b"),
    ]
    for cf in code_files:
        raw = cf.read_text(encoding="utf-8", errors="replace")
        cleaned = strip_c_style_comments(raw) if cf.suffix in {".swift", ".c", ".h", ".m", ".mm"} else raw
        for pat in forbidden:
            m = pat.search(cleaned)
            if m:
                violations.append(f"Frozen iCloud/Trakt symbol {m.group(0)!r} in {cf.relative_to(repo_root)}")
                break

    return violations


def check_parental_controls_redline(repo_root: Path) -> list[str]:
    """RL-04: Parental control identifiers may only appear in existing App settings/boot whitelist."""
    violations: list[str] = []
    allowed_rel = {
        "App/FreeFuse/Settings/Preferences.swift",
        "App/FreeFuse/Settings/ProfilePreferences.swift",
        "App/FreeFuse/Settings/SettingsView.swift",
        "App/FreeFuse/App/AppModel.swift",
        "App/FreeFuse/App/FreeFuseApp.swift",
    }
    tokens = re.compile(r"\b(?:ParentalLock|parentalEnabled|lockSettings|lockAddFiles|maxContentRating)\b")
    for sf in _iter_source_files(repo_root, ["Sources", "Packages", "App"], {".swift"}):
        rel = sf.relative_to(repo_root).as_posix()
        if rel in allowed_rel:
            continue
        cleaned = strip_c_style_comments(sf.read_text(encoding="utf-8", errors="replace"))
        m = tokens.search(cleaned)
        if m:
            violations.append(f"Unauthorized parental control reference {m.group(0)!r} in {rel}")
    return violations


def check_excluded_features_redline(repo_root: Path) -> list[str]:
    """RL-05: Excluded P1/P2 features (WebDAV sync, AI speech subtitles/translation, Notarization/Sparkle) absent."""
    violations: list[str] = []

    webdav_sync_re = re.compile(r"\b(?:WebDAVSync|SyncToWebDAV|WebDAVCrossDevice|webdavSync)\b")
    ai_speech_re = re.compile(r"\b(?:Whisper|whisper\.cpp|TranslationSession|RealtimeBilingual|AITranscribe)\b")
    sf_speech_re = re.compile(r"\bSFSpeechRecognizer\b")
    sparkle_notary_re = re.compile(
        r"(?:\bimport\s+Sparkle\b|\bSPUStandardUpdaterController\b|\bSUUpdater\b|\bSUFeedURL\b|\bnotarytool\b|\bxcrun\s+stapler\b)"
    )

    ai_speech_allow = {
        "App/FreeFuse/TV/VoiceDictation.swift",
        "Sources/FuseCore/Subtitles/SubtitleSync.swift",
    }

    all_files = _iter_source_files(
        repo_root,
        ["Sources", "Packages", "App", "scripts/build_app.sh"],
        {".swift", ".c", ".h", ".m", ".mm", ".yml", ".plist", ".sh"},
    )
    for f in all_files:
        rel = f.relative_to(repo_root).as_posix()
        raw = f.read_text(encoding="utf-8", errors="replace")
        cleaned = _strip_hash_comments(raw) if f.suffix in {".yml", ".sh"} else strip_c_style_comments(raw)

        m = webdav_sync_re.search(cleaned)
        if m:
            violations.append(f"Excluded WebDAV sync symbol {m.group(0)!r} in {rel}")

        if rel not in ai_speech_allow:
            m2 = ai_speech_re.search(cleaned) or sf_speech_re.search(cleaned)
            if m2:
                violations.append(f"Excluded AI speech/translation symbol {m2.group(0)!r} in {rel}")

        m3 = sparkle_notary_re.search(cleaned)
        if m3:
            violations.append(f"Excluded Sparkle/Notarization symbol {m3.group(0)!r} in {rel}")

    settings_view = repo_root / "App" / "FreeFuse" / "Settings" / "SettingsView.swift"
    if settings_view.exists():
        sv_text = strip_c_style_comments(settings_view.read_text(encoding="utf-8", errors="replace"))
        sync_match = re.search(r"struct\s+SyncSettings\b.*?\n\}\s*\n", sv_text, re.DOTALL)
        if sync_match and re.search(r"WebDAV", sync_match.group(0), re.IGNORECASE):
            violations.append("SyncSettings in SettingsView.swift references WebDAV sync")

    return violations


def _scan_json_for_plaintext_secrets(obj: object, canaries: list[str], path: str = "$") -> list[str]:
    violations: list[str] = []
    forbidden_keys = {"password", "oauthtoken", "apikey", "secret", "accesstoken", "refreshtoken"}
    if isinstance(obj, dict):
        for k, v in obj.items():
            kl = str(k).lower()
            child_path = f"{path}.{k}"
            if kl in forbidden_keys and isinstance(v, str) and v.strip():
                violations.append(f"Plaintext credential key {child_path} present in JSON")
            violations.extend(_scan_json_for_plaintext_secrets(v, canaries, child_path))
    elif isinstance(obj, list):
        for idx, item in enumerate(obj):
            violations.extend(_scan_json_for_plaintext_secrets(item, canaries, f"{path}[{idx}]"))
    elif isinstance(obj, str):
        for can in canaries:
            if can and can in obj:
                violations.append(f"Canary secret {can!r} leaked in JSON at {path}")
    return violations


def check_plaintext_secrets_in_files(
    data_dir: Path,
    canary_secrets: list[str],
    *,
    defaults_dump_text: str | None = None,
) -> list[str]:
    """RL-06 helper: verify canary secrets never land in sources.json, Library.sqlite, or UserDefaults."""
    violations: list[str] = []
    sources_json = data_dir / "sources.json"
    if sources_json.exists():
        raw = sources_json.read_text(encoding="utf-8", errors="replace")
        for can in canary_secrets:
            if can and can in raw:
                violations.append(f"Canary secret {can!r} leaked in raw {sources_json}")
        try:
            parsed = json.loads(raw)
            violations.extend(_scan_json_for_plaintext_secrets(parsed, canary_secrets))
        except json.JSONDecodeError as exc:
            violations.append(f"Invalid JSON in {sources_json}: {exc}")

    db_path = data_dir / "Library.sqlite"
    if db_path.exists():
        for tbl in list_sqlite_tables(db_path):
            rows = query_sqlite_readonly(db_path, f'SELECT * FROM "{tbl}"')
            for r_idx, row in enumerate(rows):
                for col, val in row.items():
                    if val is None:
                        continue
                    sval = str(val)
                    for can in canary_secrets:
                        if can and can in sval:
                            violations.append(
                                f"Canary secret {can!r} leaked in SQLite {tbl}.{col} row={r_idx}"
                            )

    if defaults_dump_text is not None:
        for can in canary_secrets:
            if can and can in defaults_dump_text:
                violations.append(f"Canary secret {can!r} leaked in UserDefaults export")

    return violations


def check_hardcoded_secrets_in_source(repo_root: Path) -> list[str]:
    """Check production source files for hardcoded API keys or literal secret assignments."""
    violations: list[str] = []
    token_patterns = [
        re.compile(r"\bsk-[A-Za-z0-9]{24,}\b"),
        re.compile(r"\bghp_[A-Za-z0-9]{24,}\b"),
        re.compile(r"\bAIza[0-9A-Za-z_-]{35}\b"),
    ]
    for sf in _iter_source_files(repo_root, ["Sources", "Packages", "App"], {".swift"}):
        rel = sf.relative_to(repo_root).as_posix()
        if "/Tests/" in rel or rel.endswith("Tests.swift"):
            continue
        cleaned = strip_c_style_comments(sf.read_text(encoding="utf-8", errors="replace"))
        for pat in token_patterns:
            m = pat.search(cleaned)
            if m:
                violations.append(f"Hardcoded secret-like token in {rel}: {m.group(0)[:10]}...")
    return violations


_FOCUS_FORBIDDEN_PATTERNS: tuple[tuple[str, re.Pattern[str]], ...] = (
    ("AppleScript activate", re.compile(r"\btell\s+application\b[\s\S]{0,160}\bactivate\b", re.IGNORECASE)),
    ("osascript activate", re.compile(r"\bosascript\b[^\n]{0,200}\bactivate\b", re.IGNORECASE)),
    ("AppleScript to activate", re.compile(r"\bto\s+activate\b", re.IGNORECASE)),
    ("CGEventPost", re.compile(r"\bCGEventPost\b")),
    ("CGEventCreateKeyboardEvent", re.compile(r"\bCGEventCreateKeyboardEvent\b")),
    ("CGEventCreateMouseEvent", re.compile(r"\bCGEventCreateMouseEvent\b")),
    ("AppleScript System Events input", re.compile(r"\bSystem Events\b[\s\S]{0,120}\b(?:keystroke|key code)\b", re.IGNORECASE)),
    ("NSApp.activate", re.compile(r"\bNSApp(?:lication)?(?:\.shared)?\.activate\b|\bactivate\s*\(\s*ignoringOtherApps\s*:")),
    ("Window foreground bring-to-front", re.compile(r"\b(?:makeKeyAndOrderFront|orderFrontRegardless)\b")),
    ("screencapture", re.compile(r"\bscreencapture\b")),
    ("CGWindowListCreateImage", re.compile(r"\bCGWindowListCreateImage\b")),
)

_SHELL_OPEN_RE = re.compile(
    r"(?<![A-Za-z0-9_./-])(?:/usr/bin/)?open\s+([^\n;|&]+)"
)
_SHELL_OPEN_APP_TARGET_RE = re.compile(
    r"(?:(?<!\S)-a(?!\S)|(?<!\S)-b(?!\S)|\.app\b|FreeFuse|Infuse)"
)
_OPEN_BG_FLAG_RE = re.compile(r"(?<!\S)(?:--background|-[A-Za-z]*g[A-Za-z]*)(?!\S)")
_QUALITY_ASSERTION_CONTEXT_RE = re.compile(
    r"\b(?:measure_color_swaps|compute_comb_metric|find_subtitle_bands|measure_black_bars|"
    r"tonemap|hdr|edr|headroom|luma|dolby|rgb|subtitle)\b",
    re.IGNORECASE,
)


def _has_bg_open_flag(tokens: list[str]) -> bool:
    for tok in tokens:
        if tok in {"-g", "--background"}:
            return True
        if tok.startswith("-") and not tok.startswith("--") and "g" in tok[1:]:
            return True
    return False


def _scan_text_for_focus_patterns(text: str, rel: str, violations: list[str], *, check_shell_open: bool) -> None:
    for label, pat in _FOCUS_FORBIDDEN_PATTERNS:
        m = pat.search(text)
        if m:
            violations.append(f"Forbidden focus/screenshot call ({label}: {m.group(0)!r}) in {rel}")

    if check_shell_open:
        for seg in re.split(r"[\n;|&]+", text):
            for m in _SHELL_OPEN_RE.finditer(seg):
                tail = m.group(1)
                if _SHELL_OPEN_APP_TARGET_RE.search(tail) and not _OPEN_BG_FLAG_RE.search(tail):
                    violations.append(
                        f"Unbackgrounded `open` invocation missing -g ({m.group(0).strip()!r}) in {rel}"
                    )


def check_focus_safety_redline(repo_root: Path) -> list[str]:
    """RL-07: Static check forbidding foreground focus stealing & WindowServer screenshot quality deps in scripts/e2e/."""
    violations: list[str] = []
    e2e_root = repo_root / "scripts" / "e2e"
    if not e2e_root.exists():
        return violations

    excluded_rel = {
        "scripts/e2e/suites/test_redlines.py",
        "scripts/e2e/selftest/test_selftest.py",
    }

    target_files: list[Path] = []
    for dirpath, dirnames, filenames in os.walk(e2e_root):
        dirnames[:] = [
            d
            for d in dirnames
            if d not in {"__pycache__", ".cache", ".build", ".git", "tmp"}
        ]
        for fn in filenames:
            p = Path(dirpath) / fn
            if p.suffix.lower() in {".py", ".sh"}:
                target_files.append(p)

    for fp in sorted(target_files):
        rel = fp.relative_to(repo_root).as_posix()
        if rel in excluded_rel:
            continue
        raw = fp.read_text(encoding="utf-8", errors="replace")

        if fp.suffix.lower() == ".sh":
            cleaned = _strip_hash_comments(raw)
            _scan_text_for_focus_patterns(cleaned, rel, violations, check_shell_open=True)
            if "FREEFUSE_SNAPSHOT_DIR" in cleaned:
                layout_only = bool(re.search(r"ui_layout_only|layout_only", cleaned, re.IGNORECASE))
                if not layout_only or _QUALITY_ASSERTION_CONTEXT_RE.search(cleaned):
                    violations.append(
                        f"FREEFUSE_SNAPSHOT_DIR used outside explicit UI-layout-only check in {rel}"
                    )
            continue

        # Python file: use AST to inspect command lists and string literals without comment false-positives.
        try:
            tree = ast.parse(raw, filename=rel)
        except SyntaxError:
            cleaned = _strip_hash_comments(raw)
            _scan_text_for_focus_patterns(cleaned, rel, violations, check_shell_open=True)
            continue

        string_literals: list[str] = []
        for node in ast.walk(tree):
            if isinstance(node, (ast.List, ast.Tuple)) and node.elts:
                first_str: str | None = None
                if isinstance(node.elts[0], ast.Constant) and isinstance(node.elts[0].value, str):
                    first_str = node.elts[0].value
                if first_str in {"open", "/usr/bin/open"}:
                    str_elts = [
                        elt.value
                        for elt in node.elts
                        if isinstance(elt, ast.Constant) and isinstance(elt.value, str)
                    ]
                    if not _has_bg_open_flag(str_elts):
                        violations.append(
                            f"Unbackgrounded `open` command list missing -g at {rel}:{getattr(node, 'lineno', '?')} ({str_elts[:5]})"
                        )
            elif isinstance(node, ast.Constant) and isinstance(node.value, str):
                string_literals.append(node.value)

        joined_literals = "\n".join(string_literals)
        _scan_text_for_focus_patterns(joined_literals, rel, violations, check_shell_open=True)

        # Also check Swift source strings / code expressions outside string-only check for NSApp.activate etc.
        cleaned = _strip_hash_comments(raw)
        for label, pat in _FOCUS_FORBIDDEN_PATTERNS:
            if label in {"NSApp.activate", "Window foreground bring-to-front", "CGEventPost", "CGEventCreateKeyboardEvent", "CGEventCreateMouseEvent", "screencapture", "CGWindowListCreateImage"}:
                m = pat.search(cleaned)
                if m and all(m.group(0) not in v for v in violations if v.endswith(f"in {rel}")):
                    violations.append(f"Forbidden focus/screenshot call ({label}: {m.group(0)!r}) in {rel}")

        if "FREEFUSE_SNAPSHOT_DIR" in joined_literals:
            layout_only = bool(re.search(r"ui_layout_only|layout_only", cleaned, re.IGNORECASE))
            if not layout_only or _QUALITY_ASSERTION_CONTEXT_RE.search(cleaned):
                violations.append(
                    f"FREEFUSE_SNAPSHOT_DIR used for color/HDR/subtitle assertion or without ui_layout_only guard in {rel}"
                )

    return violations


class TestRedlines(unittest.TestCase):
    cfg: E2EConfig

    @classmethod
    def setUpClass(cls) -> None:
        cls.cfg = get_config()

    @e2e_case(tier="redlines", feature="RL", case_id="RL-01", scope="non-av")
    def test_rl01_android_untouched_and_unreferenced(self) -> None:
        violations = check_android_redline(self.cfg.repo_root, run_git=True)
        self.assertEqual(violations, [], msg="\n".join(violations))

    @e2e_case(tier="redlines", feature="RL", case_id="RL-02", scope="non-av")
    def test_rl02_no_libmpv_linking_or_fallback(self) -> None:
        bins = [
            self.cfg.fusecore_cli,
            self.cfg.backend_cli,
            self.cfg.app_executable,
            self.cfg.app_debug_dylib,
            self.cfg.plugin_host_executable,
            self.cfg.debug_dir / "libFreeFuseBackend.a",
            self.cfg.debug_dir / "libFuseCore.a",
        ]
        violations = check_no_mpv_redline(self.cfg.repo_root, binary_paths=bins)
        self.assertEqual(violations, [], msg="\n".join(violations))

    @e2e_case(tier="redlines", feature="RL", case_id="RL-03", scope="non-av")
    def test_rl03_frozen_icloud_and_trakt_not_integrated(self) -> None:
        violations = check_frozen_icloud_trakt_redline(self.cfg.repo_root)
        self.assertEqual(violations, [], msg="\n".join(violations))

    @e2e_case(tier="redlines", feature="RL", case_id="RL-04", scope="non-av")
    def test_rl04_parental_controls_frozen_no_new_business_logic(self) -> None:
        violations = check_parental_controls_redline(self.cfg.repo_root)
        self.assertEqual(violations, [], msg="\n".join(violations))

    @e2e_case(tier="redlines", feature="RL", case_id="RL-05", scope="non-av")
    def test_rl05_excluded_p1_p2_features_absent(self) -> None:
        violations = check_excluded_features_redline(self.cfg.repo_root)
        self.assertEqual(violations, [], msg="\n".join(violations))

    @e2e_case(tier="redlines", feature="RL", case_id="RL-06", scope="non-av")
    def test_rl06_credentials_never_plaintext_in_json_sqlite_or_defaults(self) -> None:
        static_violations = check_hardcoded_secrets_in_source(self.cfg.repo_root)
        self.assertEqual(static_violations, [], msg="\n".join(static_violations))

        uid = uuid.uuid4().hex[:8]
        canaries = {
            "SMB": f"FF_CANARY_SMB_{uid}",
            "WDV": f"FF_CANARY_WDV_{uid}",
            "JFN": f"FF_CANARY_JFN_{uid}",
            "EMB": f"FF_CANARY_EMB_{uid}",
            "PLX": f"FF_CANARY_PLX_{uid}",
        }

        with self.cfg.temp_workspace(prefix="rl06_") as ws:
            specs = [
                (
                    ["add-smb", "smb://127.0.0.1:4450/media", "--user", "ffuser", "--password-env", "FF_E2E_SEC_SMB"],
                    {"FF_E2E_SEC_SMB": canaries["SMB"]},
                ),
                (
                    ["add-webdav", "http://127.0.0.1:8081/dav", "--user", "ffuser", "--password-env", "FF_E2E_SEC_WDV"],
                    {"FF_E2E_SEC_WDV": canaries["WDV"]},
                ),
                (
                    ["add-jellyfin", "http://127.0.0.1:8096", "--user", "ffuser", "--password-env", "FF_E2E_SEC_JFN"],
                    {"FF_E2E_SEC_JFN": canaries["JFN"]},
                ),
                (
                    ["add-emby", "http://127.0.0.1:8097", "--user", "ffuser", "--password-env", "FF_E2E_SEC_EMB"],
                    {"FF_E2E_SEC_EMB": canaries["EMB"]},
                ),
                (
                    ["add-plex", "http://127.0.0.1:32400", "--token-env", "FF_E2E_SEC_PLX"],
                    {"FF_E2E_SEC_PLX": canaries["PLX"]},
                ),
            ]

            for add_args, sec_env in specs:
                with isolated_backend_source(ws, add_args, secret_env=sec_env, offline=True, config=self.cfg) as (
                    src_id,
                    res,
                ):
                    self.assertEqual(
                        res.returncode,
                        0,
                        msg=f"add command failed: {add_args} stdout={res.stdout} stderr={res.stderr}",
                    )
                    self.assertIsNotNone(src_id, msg=f"Missing source id from {res.stdout}")

                    defaults_proc = subprocess.run(
                        ["defaults", "export", "dev.freefuse.app", "-"],
                        capture_output=True,
                        text=True,
                        timeout=10,
                    )
                    defaults_text = defaults_proc.stdout if defaults_proc.returncode == 0 else ""

                    leaks = check_plaintext_secrets_in_files(
                        ws,
                        list(canaries.values()),
                        defaults_dump_text=defaults_text,
                    )
                    self.assertEqual(leaks, [], msg="\n".join(leaks))

    @e2e_case(tier="redlines", feature="RL", case_id="RL-07", scope="non-av")
    def test_rl07_no_focus_stealing_or_windowserver_screenshot_deps(self) -> None:
        violations = check_focus_safety_redline(self.cfg.repo_root)
        self.assertEqual(violations, [], msg="\n".join(violations))
