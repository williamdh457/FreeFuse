#!/usr/bin/env python3
"""Bundle all non-system dynamic libraries into FreeFuse.app/Contents/Frameworks
and rewrite install names / rpaths so the app is completely self-contained.
"""

from __future__ import annotations

import collections
import os
import re
import shutil
import stat
import subprocess
import sys
from pathlib import Path

SYSTEM_PREFIXES = ("/System/Library/", "/usr/lib/")
FORBIDDEN_PREFIXES = ("/opt/homebrew", "/usr/local")
MACHO_MAGICS = {
    b"\xfe\xed\xfa\xce",
    b"\xce\xfa\xed\xfe",
    b"\xfe\xed\xfa\xcf",
    b"\xcf\xfa\xed\xfe",
    b"\xca\xfe\xba\xbe",
    b"\xbe\xba\xfe\xca",
}


def run(cmd: list[str]) -> str:
    res = subprocess.run(cmd, check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    return res.stdout


def is_macho(path: Path) -> bool:
    if not path.is_file() or path.is_symlink():
        return False
    try:
        with path.open("rb") as fh:
            return fh.read(4) in MACHO_MAGICS
    except OSError:
        return False


def get_dylib_id(path: Path) -> str | None:
    out = run(["otool", "-D", str(path)])
    lines = [line.strip() for line in out.splitlines() if line.strip()]
    # `otool -D` outputs `<path>:` followed by the ID line (if Mach-O dylib).
    if len(lines) >= 2 and lines[0].endswith(":"):
        return lines[1]
    return None


def get_dependencies(path: Path) -> list[str]:
    out = run(["otool", "-L", str(path)])
    dylib_id = get_dylib_id(path)
    deps: list[str] = []
    for raw in out.splitlines()[1:]:
        line = raw.strip()
        if not line:
            continue
        dep = line.split(" (compatibility version", 1)[0].strip()
        if dylib_id and dep == dylib_id:
            continue
        deps.append(dep)
    return deps


def get_rpaths(path: Path) -> list[str]:
    out = run(["otool", "-l", str(path)])
    rpaths: list[str] = []
    lines = out.splitlines()
    in_rpath = False
    for line in lines:
        stripped = line.strip()
        if stripped.startswith("cmd "):
            in_rpath = stripped == "cmd LC_RPATH"
            continue
        if in_rpath and stripped.startswith("path "):
            m = re.match(r"^path\s+(.+?)\s+\(offset\s+\d+\)$", stripped)
            if m:
                rpaths.append(m.group(1))
            in_rpath = False
    return rpaths


def is_system_lib(dep: str) -> bool:
    return dep.startswith(SYSTEM_PREFIXES)


def resolve_dep(
    dep: str,
    loader_src: Path,
    executable_dir: Path,
    frameworks_dir: Path,
    loader_rpaths: list[str],
) -> Path | None:
    if dep.startswith("@loader_path/"):
        rel = dep[len("@loader_path/") :]
        cand = loader_src.parent / rel
        if cand.exists():
            return cand
    elif dep.startswith("@executable_path/"):
        rel = dep[len("@executable_path/") :]
        cand = executable_dir / rel
        if cand.exists():
            return cand
    elif dep.startswith("@rpath/"):
        rel = dep[len("@rpath/") :]
        search_roots: list[Path] = []
        for rp in loader_rpaths:
            if rp.startswith("@loader_path"):
                rp_resolved = Path(str(loader_src.parent) + rp[len("@loader_path") :])
                search_roots.append(rp_resolved)
            elif rp.startswith("@executable_path"):
                rp_resolved = Path(str(executable_dir) + rp[len("@executable_path") :])
                search_roots.append(rp_resolved)
            else:
                search_roots.append(Path(rp))
        search_roots.extend(
            [
                frameworks_dir,
                loader_src.parent,
                Path("/opt/homebrew/lib"),
                Path("/usr/local/lib"),
            ]
        )
        for root in search_roots:
            cand = root / rel
            if cand.exists():
                return cand
    else:
        cand = Path(dep)
        if cand.exists():
            return cand
    return None


def main() -> int:
    if len(sys.argv) != 2:
        print(f"Usage: {sys.argv[0]} <path/to/FreeFuse.app>", file=sys.stderr)
        return 2

    app_path = Path(sys.argv[1]).resolve()
    macos_dir = app_path / "Contents" / "MacOS"
    frameworks_dir = app_path / "Contents" / "Frameworks"
    frameworks_dir.mkdir(parents=True, exist_ok=True)

    main_bins = [p for p in sorted(macos_dir.iterdir()) if is_macho(p)]
    if not main_bins:
        print(f"No Mach-O binaries found in {macos_dir}", file=sys.stderr)
        return 1

    # Track bundled frameworks: dest_path -> original_source_path (for resolving relative deps).
    bundled_sources: dict[Path, Path] = {}
    queue: collections.deque[tuple[Path, Path]] = collections.deque()

    for b in main_bins:
        queue.append((b, b))
    for fw in sorted(frameworks_dir.glob("*.dylib")):
        if is_macho(fw):
            bundled_sources[fw] = fw
            queue.append((fw, fw))

    processed: set[Path] = set()
    # Map (target_macho_in_bundle, old_dep_string) -> new_dep_string
    rewrites: dict[Path, list[tuple[str, str]]] = collections.defaultdict(list)

    while queue:
        bundle_file, source_file = queue.popleft()
        if bundle_file in processed:
            continue
        processed.add(bundle_file)

        rpaths = get_rpaths(source_file)
        deps = get_dependencies(source_file)
        for dep in deps:
            if is_system_lib(dep):
                continue

            dep_basename = os.path.basename(dep)
            dest_fw = frameworks_dir / dep_basename

            if dest_fw not in bundled_sources:
                resolved = resolve_dep(dep, source_file, macos_dir, frameworks_dir, rpaths)
                if resolved is None:
                    print(
                        f"ERROR: Cannot resolve dependency '{dep}' required by {source_file}",
                        file=sys.stderr,
                    )
                    return 1
                real_src = resolved.resolve()
                shutil.copy2(real_src, dest_fw)
                dest_fw.chmod(
                    dest_fw.stat().st_mode | stat.S_IWUSR | stat.S_IRUSR | stat.S_IXUSR | stat.S_IRGRP | stat.S_IXGRP | stat.S_IROTH | stat.S_IXOTH
                )
                bundled_sources[dest_fw] = real_src
                queue.append((dest_fw, real_src))

            new_dep = f"@rpath/{dep_basename}"
            if dep != new_dep:
                rewrites[bundle_file].append((dep, new_dep))

    # Rewrite IDs, load commands, and rpaths inside the bundle.
    all_bundle_machos = main_bins + sorted(bundled_sources.keys())
    for macho in all_bundle_machos:
        # Ensure writable before install_name_tool
        macho.chmod(macho.stat().st_mode | stat.S_IWUSR)

        if macho.parent == frameworks_dir:
            desired_id = f"@rpath/{macho.name}"
            current_id = get_dylib_id(macho)
            if current_id != desired_id:
                run(["install_name_tool", "-id", desired_id, str(macho)])

        for old_dep, new_dep in rewrites.get(macho, []):
            run(["install_name_tool", "-change", old_dep, new_dep, str(macho)])

        rpaths = get_rpaths(macho)
        for rp in rpaths:
            if rp.startswith(FORBIDDEN_PREFIXES):
                run(["install_name_tool", "-delete_rpath", rp, str(macho)])

        # Refresh rpaths after deletion
        rpaths = get_rpaths(macho)
        desired_rpath = "@executable_path/../Frameworks" if macho.parent == macos_dir else "@loader_path"
        if desired_rpath not in rpaths:
            run(["install_name_tool", "-add_rpath", desired_rpath, str(macho)])

    # Strict verification: zero external/Homebrew references and zero missing @rpath targets.
    errors: list[str] = []
    for macho in all_bundle_machos:
        for rp in get_rpaths(macho):
            if rp.startswith(FORBIDDEN_PREFIXES):
                errors.append(f"{macho}: forbidden LC_RPATH '{rp}' still present")
        for dep in get_dependencies(macho):
            if is_system_lib(dep):
                continue
            if dep.startswith(FORBIDDEN_PREFIXES) or not dep.startswith("@rpath/"):
                errors.append(f"{macho}: non-bundled dependency '{dep}'")
            else:
                target = frameworks_dir / dep[len("@rpath/") :]
                if not target.exists():
                    errors.append(f"{macho}: missing target for '{dep}' at {target}")

    if errors:
        for err in errors:
            print(f"VERIFY ERROR: {err}", file=sys.stderr)
        return 1

    print(f"Bundled {len(bundled_sources)} dylibs into {frameworks_dir} (verified zero external refs).")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
