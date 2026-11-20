#!/bin/sh
# Reproducible local libdovi bridge. Network is opt-in; ask the user before using --download.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
DEPS="$ROOT/.build/dependencies/libdovi-2.3.4"
ARCHIVE="$DEPS/source.tar.gz"
EXPECTED=15b5cb68b3598e51ca968316443c9fb9597b6230e9d692cb4e641d54505a97ec
DOWNLOAD=false
if [ "${1:-}" = --download ]; then DOWNLOAD=true; fi
command -v cargo >/dev/null || { echo 'Rust/Cargo must already be installed.' >&2; exit 1; }
if [ ! -f "$ARCHIVE" ]; then
    if [ "$DOWNLOAD" != true ]; then echo 'Missing pinned source archive; obtain download approval and rerun with --download.' >&2; exit 1; fi
    mkdir -p "$DEPS"
    curl --fail --location --max-filesize 10485760 --max-time 90 -o "$ARCHIVE" https://codeload.github.com/quietvoid/dovi_tool/tar.gz/refs/tags/2.3.4
fi
ACTUAL=$(shasum -a 256 "$ARCHIVE" | cut -d ' ' -f 1)
[ "$ACTUAL" = "$EXPECTED" ] || { echo 'libdovi source checksum mismatch.' >&2; exit 1; }
if [ ! -d "$DEPS/dovi_tool-2.3.4" ]; then tar -xzf "$ARCHIVE" -C "$DEPS"; fi
cd "$ROOT"
if [ "$DOWNLOAD" = true ]; then
    cargo build --locked --release --manifest-path Sources/DoviBridgeRust/Cargo.toml --target-dir .build/dovi-build
else
    cargo build --locked --offline --release --manifest-path Sources/DoviBridgeRust/Cargo.toml --target-dir .build/dovi-build
fi
mkdir -p .build/dovi
cp .build/dovi-build/release/libfreefuse_dovi.a .build/dovi/
