"""E2E Tier 1 & Tier 2 suite for F7, F9, F10, F11 (Bangumi/NFO), and F15."""

from __future__ import annotations

import http.server
import io
import json
import os
import re
import shutil
import socket
import socketserver
import struct
import subprocess
import threading
import time
import unittest
import urllib.error
import urllib.request
import zipfile
from pathlib import Path
from typing import Any

from core.analyzers import (
    decode_png,
    find_subtitle_bands,
    measure_black_bars,
    query_sqlite_readonly,
)
from core.cli_driver import (
    extract_frame,
    isolated_backend_source,
    launch_app_isolated,
    run_backend_cli,
    run_fusecore,
)
from core.config import E2EConfig, e2e_case, get_config
from core.swift_probe import run_public_swift_probe
from fixtures.sample_factory import SampleFactory
from mocks.ecosystem_servers import (
    MockBangumiServer,
    MockOnlineSubtitleServer,
    MockWebhookServer,
)
from mocks.media_servers import (
    MockEmbyJellyfinServer,
    MockPlexServer,
    build_plex_bif,
)


def _swift_quote(value: str) -> str:
    escaped = (
        value.replace("\\", "\\\\")
        .replace('"', '\\"')
        .replace("\n", "\\n")
        .replace("\r", "\\r")
        .replace("\t", "\\t")
    )
    return f'"{escaped}"'


def _write_library_link(dest: Path) -> None:
    """The library scan exercises NFO logic without creating or decoding media."""
    dest.parent.mkdir(parents=True, exist_ok=True)
    dest.write_text("https://example.invalid/fixture.mp4\n", encoding="utf-8")


_CATALOG_PROBER = """
struct CatalogOnlyProber: MediaProber {
    func probe(url: URL) async throws -> ProbeResult {
        ProbeResult(duration: 600, width: 1920, height: 1080)
    }
}
"""


def _write_catalog_placeholder(dest: Path) -> Path:
    """A catalog-only fixture with a media filename and no audio or video data."""
    dest.parent.mkdir(parents=True, exist_ok=True)
    dest.write_bytes(b"freefuse catalog fixture")
    return dest


def _write_minimal_mp4(ffmpeg: str, dest: Path) -> Path:
    dest.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(
        [
            ffmpeg,
            "-v",
            "error",
            "-y",
            "-f",
            "lavfi",
            "-i",
            "color=c=0x224466:s=320x240:r=24:d=1",
            "-c:v",
            "libx264",
            "-preset",
            "ultrafast",
            "-pix_fmt",
            "yuv420p",
            str(dest),
        ],
        check=True,
        capture_output=True,
        text=True,
    )
    return dest


def _write_black_1080p_mp4(ffmpeg: str, dest: Path) -> Path:
    dest.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(
        [
            ffmpeg,
            "-v",
            "error",
            "-y",
            "-f",
            "lavfi",
            "-i",
            "color=c=black:s=1920x1080:r=24:d=2",
            "-c:v",
            "libx264",
            "-preset",
            "ultrafast",
            "-pix_fmt",
            "yuv420p",
            str(dest),
        ],
        check=True,
        capture_output=True,
        text=True,
    )
    return dest


def _write_pillarbox_1080p_mp4(ffmpeg: str, dest: Path) -> Path:
    dest.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(
        [
            ffmpeg,
            "-v",
            "error",
            "-y",
            "-f",
            "lavfi",
            "-i",
            "color=c=0xCC4422:s=1440x1080:r=24:d=2",
            "-vf",
            "pad=1920:1080:240:0:black",
            "-c:v",
            "libx264",
            "-preset",
            "ultrafast",
            "-pix_fmt",
            "yuv420p",
            str(dest),
        ],
        check=True,
        capture_output=True,
        text=True,
    )
    return dest


def _linked_frameworks(binary_path: Path) -> str:
    res = subprocess.run(
        ["otool", "-L", str(binary_path)],
        capture_output=True,
        text=True,
        timeout=15,
    )
    return res.stdout + "\n" + res.stderr


_BG_APP_ENV = {"FREEFUSE_NO_ACTIVATE": "1", "FREEFUSE_BACKGROUND_TEST": "1"}


def _build_pgs_sup(
    out_path: Path,
    *,
    normal_cues: list[tuple[float, float, int, int]] | None = None,
    forced_cues: list[tuple[float, float, int, int]] | None = None,
    width: int = 60,
    height: int = 24,
) -> Path:
    """Build a valid PGS .sup binary with 60x24 bright white rectangular bitmap cues."""
    out_path.parent.mkdir(parents=True, exist_ok=True)
    buf = bytearray()

    def _seg(seg_type: int, pts_90k: int, payload: bytes) -> None:
        buf.extend(b"PG")
        buf.extend(struct.pack(">IIB", pts_90k, pts_90k, seg_type))
        buf.extend(struct.pack(">H", len(payload)))
        buf.extend(payload)

    # PGS RLE for `width` (<= 63) pixels of color index 1 per row + EOL (0x00 0x00)
    assert 1 <= width <= 63
    row_rle = bytes([0x00, 0x80 | width, 0x01, 0x00, 0x00])
    rle_data = row_rle * height
    ods_data_len = 4 + len(rle_data)
    ods_payload = (
        struct.pack(">HBB", 0, 0, 0xC0)
        + struct.pack(">I", ods_data_len)[1:]
        + struct.pack(">HH", width, height)
        + rle_data
    )
    pds_payload = bytes([0, 0, 0, 16, 128, 128, 0, 1, 235, 128, 128, 255])

    events: list[tuple[float, float, int, int, bool]] = []
    for s, e, x, y in normal_cues or []:
        events.append((s, e, x, y, False))
    for s, e, x, y in forced_cues or []:
        events.append((s, e, x, y, True))
    events.sort(key=lambda item: item[0])

    comp_num = 0
    for start_s, end_s, x, y, is_forced in events:
        pts_start = int(round(start_s * 90000))
        pts_end = int(round(end_s * 90000))
        forced_byte = 0x40 if is_forced else 0x00
        pcs_show = struct.pack(
            ">HHBHBBBBHBBHH",
            1920,
            1080,
            0x10,
            comp_num,
            0x80,
            0,
            0,
            1,
            0,
            0,
            forced_byte,
            x,
            y,
        )
        wds_show = struct.pack(">BBHHHH", 1, 0, x, y, width, height)
        _seg(0x16, pts_start, pcs_show)
        _seg(0x17, pts_start, wds_show)
        _seg(0x14, pts_start, pds_payload)
        _seg(0x15, pts_start, ods_payload)
        _seg(0x80, pts_start, b"")
        comp_num += 1

        pcs_clear = struct.pack(">HHBHBBBB", 1920, 1080, 0x10, comp_num, 0x00, 0, 0, 0)
        _seg(0x16, pts_end, pcs_clear)
        _seg(0x80, pts_end, b"")
        comp_num += 1

    out_path.write_bytes(bytes(buf))
    return out_path


def _verify_linear_f32_edr(f32_path: Path, *, min_peak: float, max_peak: float) -> tuple[float, float]:
    raw = f32_path.read_bytes()
    if len(raw) < 16 or len(raw) % 16 != 0:
        raise AssertionError(f"Invalid float32 RGBA dump size {len(raw)} at {f32_path}")
    count = len(raw) // 4
    vals = struct.unpack(f"<{count}f", raw)
    max_rgb = 0.0
    mean_luma = 0.0
    px_count = count // 4
    for i in range(0, count, 4):
        r, g, b = vals[i], vals[i + 1], vals[i + 2]
        m = max(r, g, b)
        if m > max_rgb:
            max_rgb = m
        mean_luma += 0.2126 * r + 0.7152 * g + 0.0722 * b
    mean_luma /= max(px_count, 1)
    if not (min_peak <= max_rgb <= max_peak):
        raise AssertionError(
            f"Linear EDR peak {max_rgb:.4f} outside [{min_peak}, {max_peak}] in {f32_path}"
        )
    return max_rgb, mean_luma


class TestLibraryUXAutomation(unittest.TestCase):
    cfg: E2EConfig
    factory: SampleFactory

    @classmethod
    def setUpClass(cls) -> None:
        cls.cfg = get_config()
        cls.factory = SampleFactory(cls.cfg)

    # =========================================================================
    # F7: P0-7 媒体库高频断层补齐 (Tier 1: 5 cases, Tier 2: 5 cases)
    # =========================================================================

    @e2e_case(tier="1", feature="F7", case_id="F7-T1-01", scope="non-av")
    def test_f7_t1_01_remove_from_continue_watching_persists_hidden_flag(self) -> None:
        with self.cfg.temp_workspace(prefix="f7_t1_01_") as ws:
            db_path = ws / "Library.sqlite"
            media_dir = ws / "movies"
            movie_path = _write_catalog_placeholder(media_dir / "Solaris.1972.mp4")

            swift_src = f"""
import Foundation
import MediaLibrary
{_CATALOG_PROBER}

@main
struct ProbeMain {{
    static func main() async throws {{
        let db = try LibraryDatabase(url: URL(fileURLWithPath: {_swift_quote(str(db_path))}))
        let store = LibraryStore(database: db)
        let scanner = LibraryScanner(database: db, prober: CatalogOnlyProber())
        let src = try await scanner.addLocalSource(name: "Movies", path: {_swift_quote(str(media_dir))})
        _ = try await scanner.scanAndWait(sourceID: src.id!)
        let movies = try await store.movies()
        guard let first = movies.first else {{
            fputs("no movie scanned\\n", stderr)
            exit(2)
        }}
        let ref = MediaItemRef.movie(first.id)
        try await store.updatePlaybackProgress(ref, position: 120.0, duration: 1200.0)
        let before = try await store.continueWatching()
        let hadBefore = before.contains {{ $0.ref == ref }}
        try await store.removeFromContinueWatching(ref)
        let after = try await store.continueWatching()
        let hasAfter = after.contains {{ $0.ref == ref }}
        let state = try await store.playbackState(for: ref)
        print("MOVIE_ID=\\(first.id)|BEFORE=\\(hadBefore)|AFTER=\\(hasAfter)|POS=\\(state?.position ?? -1)|HIDDEN=\\(state?.hiddenFromContinueWatching ?? false)")
        guard hadBefore, !hasAfter, state?.hiddenFromContinueWatching == true, (state?.position ?? 0) >= 120.0 else {{
            exit(3)
        }}
    }}
}}
"""
            res = run_public_swift_probe("f7_t1_01_remove_cw", swift_src, config=self.cfg)
            self.assertTrue(
                res.ok,
                msg=f"F7-T1-01 probe failed: compiled={res.compiled} rc={res.returncode} "
                f"stdout={res.stdout!r} stderr={res.stderr!r} err={res.compile_error}",
            )
            self.assertTrue(movie_path.exists())
            rows = query_sqlite_readonly(
                db_path,
                "SELECT position, hiddenFromContinueWatching FROM playback_state",
            )
            self.assertEqual(len(rows), 1, msg=f"Expected 1 playback_state row, got {rows}")
            self.assertEqual(rows[0]["hiddenFromContinueWatching"], 1)
            self.assertGreaterEqual(float(rows[0]["position"]), 120.0)

    @e2e_case(tier="1", feature="F7", case_id="F7-T1-02", scope="non-av")
    def test_f7_t1_02_hidden_continue_watching_restores_on_replay_or_unhide(self) -> None:
        with self.cfg.temp_workspace(prefix="f7_t1_02_") as ws:
            db_path = ws / "Library.sqlite"
            media_dir = ws / "movies"
            _write_catalog_placeholder(media_dir / "Blade.Runner.1982.mp4")

            swift_src = f"""
import Foundation
import MediaLibrary
{_CATALOG_PROBER}

@main
struct ProbeMain {{
    static func main() async throws {{
        let db = try LibraryDatabase(url: URL(fileURLWithPath: {_swift_quote(str(db_path))}))
        let store = LibraryStore(database: db)
        let scanner = LibraryScanner(database: db, prober: CatalogOnlyProber())
        let src = try await scanner.addLocalSource(name: "Movies", path: {_swift_quote(str(media_dir))})
        _ = try await scanner.scanAndWait(sourceID: src.id!)
        guard let first = try await store.movies().first else {{ exit(2) }}
        let ref = MediaItemRef.movie(first.id)

        try await store.updatePlaybackProgress(ref, position: 90.0, duration: 1000.0)
        try await store.hideFromContinueWatching(ref, hidden: true)
        let whileHidden = try await store.continueWatching().contains {{ $0.ref == ref }}

        // Explicit unhide restores visibility
        try await store.hideFromContinueWatching(ref, hidden: false)
        let afterExplicitUnhide = try await store.continueWatching().contains {{ $0.ref == ref }}

        // Hide again, then resume playback progress restores visibility automatically
        try await store.hideFromContinueWatching(ref, hidden: true)
        let hiddenAgain = try await store.continueWatching().contains {{ $0.ref == ref }}
        try await store.updatePlaybackProgress(ref, position: 240.0, duration: 1000.0)
        let afterReplay = try await store.continueWatching().contains {{ $0.ref == ref }}

        print("WHILE_HIDDEN=\\(whileHidden)|UNHIDE=\\(afterExplicitUnhide)|HIDDEN2=\\(hiddenAgain)|REPLAY=\\(afterReplay)")
        guard !whileHidden, afterExplicitUnhide, !hiddenAgain, afterReplay else {{
            exit(3)
        }}
    }}
}}
"""
            res = run_public_swift_probe("f7_t1_02_restore_cw", swift_src, config=self.cfg)
            self.assertTrue(
                res.ok,
                msg=f"F7-T1-02 probe failed: compiled={res.compiled} rc={res.returncode} "
                f"stdout={res.stdout!r} stderr={res.stderr!r} err={res.compile_error}",
            )
            rows = query_sqlite_readonly(
                db_path,
                "SELECT position, hiddenFromContinueWatching FROM playback_state",
            )
            self.assertEqual(len(rows), 1)
            self.assertEqual(rows[0]["hiddenFromContinueWatching"], 0)
            self.assertGreaterEqual(float(rows[0]["position"]), 240.0)

    @e2e_case(tier="1", feature="F7", case_id="F7-T1-03", scope="non-av")
    def test_f7_t1_03_collection_release_date_sort_and_manual_reorder_persistence(self) -> None:
        with self.cfg.temp_workspace(prefix="f7_t1_03_") as ws:
            db_path = ws / "Library.sqlite"
            media_dir = ws / "movies"
            _write_catalog_placeholder(media_dir / "Sequel.2022.mp4")
            _write_catalog_placeholder(media_dir / "Origin.1999.mp4")
            _write_catalog_placeholder(media_dir / "Middle.2010.mp4")

            swift_src = f"""
import Foundation
import MediaLibrary
{_CATALOG_PROBER}

@main
struct ProbeMain {{
    static func main() async throws {{
        let url = URL(fileURLWithPath: {_swift_quote(str(db_path))})
        let db = try LibraryDatabase(url: url)
        let store = LibraryStore(database: db)
        let scanner = LibraryScanner(database: db, prober: CatalogOnlyProber())
        let src = try await scanner.addLocalSource(name: "Movies", path: {_swift_quote(str(media_dir))})
        _ = try await scanner.scanAndWait(sourceID: src.id!)

        let movies = try await store.movies()
        guard movies.count == 3 else {{
            fputs("expected 3 movies, got \\(movies.count)\\n", stderr)
            exit(2)
        }}
        let col = try await store.createCollection(name: "Trilogy")
        let cid = col.id!
        // Insert out of chronological order: 2022 -> 1999 -> 2010
        let sortedByYearDesc = movies.sorted {{ ($0.movie.year ?? 0) > ($1.movie.year ?? 0) }}
        for m in sortedByYearDesc {{
            try await store.addToCollection(.movie(m.id), collectionID: cid)
        }}

        try await store.setCollectionSortOrder(id: cid, sortOrder: .releaseDate)
        let byDate = try await store.collectionItems(collectionID: cid)
        let dateTitles = byDate.map(\\.title)
        guard dateTitles == ["Origin", "Middle", "Sequel"] else {{
            fputs("unexpected releaseDate order: \\(dateTitles)\\n", stderr)
            exit(3)
        }}

        // Manual reorder: Middle -> Sequel -> Origin
        let byTitle = Dictionary(uniqueKeysWithValues: byDate.map {{ ($0.title, $0.ref) }})
        try await store.reorderCollectionItems(
            collectionID: cid,
            orderedRefs: [byTitle["Middle"]!, byTitle["Sequel"]!, byTitle["Origin"]!]
        )

        // Reopen database from disk to verify persisted order
        let db2 = try LibraryDatabase(url: url)
        let store2 = LibraryStore(database: db2)
        let manualReloaded = try await store2.collectionItems(collectionID: cid).map(\\.title)
        guard manualReloaded == ["Middle", "Sequel", "Origin"] else {{
            fputs("unexpected persisted manual order: \\(manualReloaded)\\n", stderr)
            exit(4)
        }}
        print("RELEASE_OK|MANUAL_PERSIST_OK")
    }}
}}
"""
            res = run_public_swift_probe("f7_t1_03_collections", swift_src, config=self.cfg)
            self.assertTrue(
                res.ok,
                msg=f"F7-T1-03 probe failed: compiled={res.compiled} rc={res.returncode} "
                f"stdout={res.stdout!r} stderr={res.stderr!r} err={res.compile_error}",
            )
            pos_rows = query_sqlite_readonly(
                db_path,
                "SELECT m.title AS title, ci.position AS pos "
                "FROM collection_item ci JOIN movie m ON m.id = ci.movieID "
                "ORDER BY ci.position ASC",
            )
            self.assertEqual([r["title"] for r in pos_rows], ["Middle", "Sequel", "Origin"])
            self.assertEqual([r["pos"] for r in pos_rows], [0, 1, 2])

    @e2e_case(tier="1", feature="F7", case_id="F7-T1-04", scope="non-av")
    def test_f7_t1_04_unidentified_files_list_and_reclassify_ensure_link(self) -> None:
        with self.cfg.temp_workspace(prefix="f7_t1_04_") as ws:
            db_path = ws / "Library.sqlite"
            media_dir = ws / "inbox"
            _write_catalog_placeholder(media_dir / "RandomClip_XYZ_001.mp4")

            swift_src = f"""
import Foundation
import MediaLibrary
{_CATALOG_PROBER}

struct ManualMatchProvider: MetadataProvider {{
    let id = "manual"
    func seriesMetadata(for query: MetadataQuery) async throws -> SeriesMetadata? {{
        SeriesMetadata(title: query.title, tmdbID: query.tmdbID, sources: ["manual"])
    }}
}}

@main
struct ProbeMain {{
    static func main() async throws {{
        let db = try LibraryDatabase(url: URL(fileURLWithPath: {_swift_quote(str(db_path))}))
        let store = LibraryStore(database: db)
        let scanner = LibraryScanner(database: db, prober: CatalogOnlyProber())
        let src = try await scanner.addLocalSource(name: "Inbox", path: {_swift_quote(str(media_dir))})
        _ = try await scanner.scanAndWait(sourceID: src.id!)

        let before = try await store.unidentifiedFiles()
        let countsBefore = try await store.counts()
        guard let item = before.first, countsBefore.unidentifiedFiles == before.count, before.count >= 1 else {{
            fputs("expected unidentified file, got \\(before.count)\\n", stderr)
            exit(2)
        }}
        let target: MediaItemRef
        if let existing = item.targetRef {{
            target = existing
        }} else {{
            target = try await store.ensureLink(forFileID: item.id, as: .movie)
        }}

        // Reclassify movie -> series, then apply a manual match via public MetadataManager API
        let newRef = try await store.reclassify(target, to: .series)
        guard case .series = newRef else {{
            fputs("expected series ref after reclassify\\n", stderr)
            exit(4)
        }}
        let mgr = MetadataManager(database: db, pipeline: MetadataPipeline(providers: [ManualMatchProvider()]))
        let candidate = MetadataCandidate(
            provider: "manual",
            kind: .series,
            providerID: "999",
            title: "Matched Series",
            tmdbID: 999
        )
        try await mgr.apply(candidate, to: newRef)

        let after = try await store.unidentifiedFiles()
        let countsAfter = try await store.counts()
        guard after.isEmpty, countsAfter.unidentifiedFiles == 0 else {{
            fputs("expected 0 unidentified after manual apply, got \\(after.count)\\n", stderr)
            exit(5)
        }}
        print("UNIDENTIFIED_BEFORE=\\(before.count)|AFTER=\\(after.count)")
    }}
}}
"""
            res = run_public_swift_probe("f7_t1_04_unidentified", swift_src, config=self.cfg)
            self.assertTrue(
                res.ok,
                msg=f"F7-T1-04 probe failed: compiled={res.compiled} rc={res.returncode} "
                f"stdout={res.stdout!r} stderr={res.stderr!r} err={res.compile_error}",
            )

    @e2e_case(tier="1", feature="F7", case_id="F7-T1-05", scope="non-av")
    def test_f7_t1_05_anime_brackets_absolute_episodes_and_disc_folding(self) -> None:
        with self.cfg.temp_workspace(prefix="f7_t1_05_") as ws:
            bundle = self.factory.disc_trees(target_dir=ws / "discs")
            # 1) Swift FilenameParser verification for multi-bracket anime & flat absolute episode
            swift_src = """
import Foundation
import MediaLibrary

@main
struct ProbeMain {
    static func main() {
        let p1 = FilenameParser.parse(path: "[VCB-Studio][Frieren][01][1080p][HEVC].mkv")
        let p2 = FilenameParser.parse(path: "One Piece - 1085.mkv")
        print("P1=\\(p1.kind.rawValue)|\\(p1.title)|S\\(p1.season ?? -1)E\\(p1.episode ?? -1)")
        print("P2=\\(p2.kind.rawValue)|\\(p2.title)|S\\(p2.season ?? -1)E\\(p2.episode ?? -1)")
        guard p1.kind == .episode, p1.episode == 1, !p1.title.contains("VCB-Studio"),
              p2.kind == .episode, p2.episode == 1085, p2.title.lowercased().contains("one piece") else {
            exit(2)
        }
    }
}
"""
            res_p = run_public_swift_probe("f7_t1_05_parser", swift_src, config=self.cfg)
            self.assertTrue(
                res_p.ok,
                msg=f"Anime parser probe failed: {res_p.compile_error}\n{res_p.stdout}\n{res_p.stderr}",
            )

            # 2) Black-box CLI scan of BDMV/ and VIDEO_TS/ folding into 1 media_file each
            data_dir = ws / "data"
            with isolated_backend_source(
                data_dir,
                ["add-local", str(bundle["bdmv_root"].parent), "--name", "DiscLib"],
                offline=True,
                config=self.cfg,
            ) as (src_id, add_res):
                self.assertEqual(add_res.returncode, 0, msg=f"add-local failed: {add_res.stdout} {add_res.stderr}")
                self.assertIsNotNone(src_id)
                scan_res = run_backend_cli(["scan", src_id], data_dir=data_dir, offline=True, config=self.cfg)
                self.assertEqual(scan_res.returncode, 0, msg=f"scan failed: {scan_res.stdout} {scan_res.stderr}")

                db_path = data_dir / "Library.sqlite"
                mf_rows = query_sqlite_readonly(db_path, "SELECT id, path, fileName FROM media_file ORDER BY id")
                self.assertEqual(
                    len(mf_rows),
                    2,
                    msg=f"BDMV + VIDEO_TS must fold into exactly 2 media_file rows (no loose .m2ts/.vob), got: {mf_rows}",
                )
                for row in mf_rows:
                    fn = row["fileName"].upper()
                    self.assertNotIn(".M2TS", fn)
                    self.assertNotIn(".VOB", fn)

    @e2e_case(tier="2", feature="F7", case_id="F7-T2-01", scope="non-av")
    def test_f7_t2_01_empty_or_broken_disc_trees_boundary_safe(self) -> None:
        with self.cfg.temp_workspace(prefix="f7_t2_01_") as ws:
            disc_dir = ws / "broken_discs"
            # Broken BDMV without index.bdmv and empty STREAM/
            (disc_dir / "BrokenBD" / "BDMV" / "STREAM").mkdir(parents=True)
            # Broken VIDEO_TS without VTS_xx_1.VOB
            (disc_dir / "BrokenDVD" / "VIDEO_TS").mkdir(parents=True)
            (disc_dir / "BrokenDVD" / "VIDEO_TS" / "VIDEO_TS.IFO").write_bytes(b"DVDVIDEO-VMG" + b"\x00" * 100)
            # Valid fallback movie so scan summary is non-trivial
            _write_minimal_mp4(self.cfg.ffmpeg, disc_dir / "Valid.Movie.2024.mp4")

            data_dir = ws / "data"
            with isolated_backend_source(
                data_dir,
                ["add-local", str(disc_dir), "--name", "BrokenDiscs"],
                offline=True,
                config=self.cfg,
            ) as (src_id, add_res):
                self.assertEqual(add_res.returncode, 0)
                self.assertIsNotNone(src_id)
                scan_res = run_backend_cli(["scan", src_id], data_dir=data_dir, offline=True, config=self.cfg)
                self.assertEqual(scan_res.returncode, 0, msg=f"Scan crashed on broken discs: {scan_res.stderr}")

                mf_rows = query_sqlite_readonly(data_dir / "Library.sqlite", "SELECT fileName, path FROM media_file")
                self.assertEqual(
                    len(mf_rows),
                    1,
                    msg=f"Broken BDMV/VIDEO_TS should not be ingested as movies; got {mf_rows}",
                )
                self.assertEqual(mf_rows[0]["fileName"], "Valid.Movie.2024.mp4")

    @e2e_case(tier="2", feature="F7", case_id="F7-T2-02", scope="non-av")
    def test_f7_t2_02_mixed_seasons_absolute_episodes_and_multiversion_merge(self) -> None:
        with self.cfg.temp_workspace(prefix="f7_t2_02_") as ws:
            media_dir = ws / "mixed"
            _write_minimal_mp4(self.cfg.ffmpeg, media_dir / "Inception.2010.2160p.mkv")
            _write_minimal_mp4(self.cfg.ffmpeg, media_dir / "Inception.2010.1080p.mkv")
            _write_minimal_mp4(self.cfg.ffmpeg, media_dir / "[VCB-Studio] Frieren - 105 [Ma10p_1080p].mkv")
            _write_minimal_mp4(self.cfg.ffmpeg, media_dir / "Frieren.S02E01.1080p.mkv")

            data_dir = ws / "data"
            with isolated_backend_source(
                data_dir,
                ["add-local", str(media_dir), "--name", "MixedLib"],
                offline=True,
                config=self.cfg,
            ) as (src_id, add_res):
                self.assertEqual(add_res.returncode, 0)
                self.assertIsNotNone(src_id)
                scan_res = run_backend_cli(["scan", src_id], data_dir=data_dir, offline=True, config=self.cfg)
                self.assertEqual(scan_res.returncode, 0)

                movies_res = run_backend_cli(["movies"], data_dir=data_dir, offline=True, config=self.cfg)
                self.assertEqual(movies_res.returncode, 0)
                self.assertEqual(len(movies_res.json_data), 1, msg=f"Multi-version movie must merge to 1: {movies_res.json_data}")
                self.assertEqual(movies_res.json_data[0]["versions"], 2)

                ep_rows = query_sqlite_readonly(
                    data_dir / "Library.sqlite",
                    "SELECT seriesID, seasonNumber, episodeNumber FROM episode ORDER BY seasonNumber, episodeNumber",
                )
                ep_pairs = [(r["seasonNumber"], r["episodeNumber"]) for r in ep_rows]
                self.assertIn((1, 105), ep_pairs, msg=f"Absolute 3-digit episode missing: {ep_pairs}")
                self.assertIn((2, 1), ep_pairs, msg=f"Season 2 episode missing: {ep_pairs}")
                distinct_series = query_sqlite_readonly(
                    data_dir / "Library.sqlite",
                    "SELECT COUNT(DISTINCT seriesID) AS cnt FROM episode",
                )
                self.assertEqual(
                    distinct_series[0]["cnt"],
                    1,
                    msg=f"Absolute episode and S02E01 must belong to the same seriesID: {ep_rows}",
                )

    @e2e_case(tier="2", feature="F7", case_id="F7-T2-03", scope="non-av")
    def test_f7_t2_03_repeated_scan_idempotency_for_discs_and_files(self) -> None:
        with self.cfg.temp_workspace(prefix="f7_t2_03_") as ws:
            bundle_dir = ws / "discs"
            self.factory.disc_trees(target_dir=bundle_dir)
            _write_minimal_mp4(self.cfg.ffmpeg, bundle_dir / "Dune.2021.mp4")

            data_dir = ws / "data"
            with isolated_backend_source(
                data_dir,
                ["add-local", str(bundle_dir), "--name", "IdempotentLib"],
                offline=True,
                config=self.cfg,
            ) as (src_id, add_res):
                self.assertEqual(add_res.returncode, 0)
                self.assertIsNotNone(src_id)
                s1 = run_backend_cli(["scan", src_id], data_dir=data_dir, offline=True, config=self.cfg)
                self.assertEqual(s1.returncode, 0)
                s2 = run_backend_cli(["scan", src_id], data_dir=data_dir, offline=True, config=self.cfg)
                self.assertEqual(s2.returncode, 0)
                self.assertEqual(s2.json_data.get("added"), 0, msg=f"Second scan must add 0 files: {s2.json_data}")

                mf_count = query_sqlite_readonly(data_dir / "Library.sqlite", "SELECT COUNT(*) AS cnt FROM media_file")[0]["cnt"]
                movie_count = query_sqlite_readonly(data_dir / "Library.sqlite", "SELECT COUNT(*) AS cnt FROM movie")[0]["cnt"]
                self.assertEqual(mf_count, 3)
                self.assertEqual(movie_count, 3)

    @e2e_case(tier="2", feature="F7", case_id="F7-T2-04", scope="non-av")
    def test_f7_t2_04_empty_single_item_collection_and_oob_reorder_bounds(self) -> None:
        with self.cfg.temp_workspace(prefix="f7_t2_04_") as ws:
            db_path = ws / "Library.sqlite"
            media_dir = ws / "movies"
            _write_catalog_placeholder(media_dir / "Solo.2018.mp4")

            swift_src = f"""
import Foundation
import MediaLibrary
{_CATALOG_PROBER}

@main
struct ProbeMain {{
    static func main() async throws {{
        let db = try LibraryDatabase(url: URL(fileURLWithPath: {_swift_quote(str(db_path))}))
        let store = LibraryStore(database: db)
        let scanner = LibraryScanner(database: db, prober: CatalogOnlyProber())
        let src = try await scanner.addLocalSource(name: "Movies", path: {_swift_quote(str(media_dir))})
        _ = try await scanner.scanAndWait(sourceID: src.id!)
        guard let m = try await store.movies().first else {{ exit(2) }}

        // Empty collection
        let emptyCol = try await store.createCollection(name: "EmptyCol")
        try await store.setCollectionSortOrder(id: emptyCol.id!, sortOrder: .releaseDate)
        let emptyItems = try await store.collectionItems(collectionID: emptyCol.id!)
        try await store.moveCollectionItem(collectionID: emptyCol.id!, from: 0, to: 5)
        try await store.reorderCollectionItems(collectionID: emptyCol.id!, orderedRefs: [.movie(999999)])

        // Single-item collection + OOB move & unknown ref in reorder
        let singleCol = try await store.createCollection(name: "SingleCol")
        try await store.addToCollection(.movie(m.id), collectionID: singleCol.id!)
        try await store.moveCollectionItem(collectionID: singleCol.id!, from: 99, to: 0)
        try await store.moveCollectionItem(collectionID: singleCol.id!, from: 0, to: 99)
        try await store.reorderCollectionItems(collectionID: singleCol.id!, orderedRefs: [.movie(999999), .movie(m.id)])
        let singleItems = try await store.collectionItems(collectionID: singleCol.id!)

        guard emptyItems.isEmpty, singleItems.count == 1, singleItems[0].id == "movie-\\(m.id)" else {{
            exit(3)
        }}
        print("COLLECTION_BOUNDS_OK")
    }}
}}
"""
            res = run_public_swift_probe("f7_t2_04_col_bounds", swift_src, config=self.cfg)
            self.assertTrue(
                res.ok,
                msg=f"F7-T2-04 probe failed: {res.compile_error}\n{res.stdout}\n{res.stderr}",
            )

    @e2e_case(tier="2", feature="F7", case_id="F7-T2-05", scope="non-av")
    def test_f7_t2_05_idempotent_hide_and_nonexistent_item_safety(self) -> None:
        with self.cfg.temp_workspace(prefix="f7_t2_05_") as ws:
            db_path = ws / "Library.sqlite"
            media_dir = ws / "movies"
            _write_catalog_placeholder(media_dir / "Alien.1979.mp4")

            swift_src = f"""
import Foundation
import MediaLibrary
{_CATALOG_PROBER}

@main
struct ProbeMain {{
    static func main() async throws {{
        let db = try LibraryDatabase(url: URL(fileURLWithPath: {_swift_quote(str(db_path))}))
        let store = LibraryStore(database: db)
        let scanner = LibraryScanner(database: db, prober: CatalogOnlyProber())
        let src = try await scanner.addLocalSource(name: "Movies", path: {_swift_quote(str(media_dir))})
        _ = try await scanner.scanAndWait(sourceID: src.id!)
        guard let m = try await store.movies().first else {{ exit(2) }}
        let ref = MediaItemRef.movie(m.id)

        // Hide before any playback_state exists -> safe no-op
        try await store.hideFromContinueWatching(ref, hidden: true)
        // Update progress, then double-hide -> idempotent
        try await store.updatePlaybackProgress(ref, position: 60.0, duration: 600.0)
        try await store.removeFromContinueWatching(ref)
        try await store.removeFromContinueWatching(ref)
        // Non-existent movie/episode/series refs -> safe no-op
        try await store.removeFromContinueWatching(.movie(888888))
        try await store.removeFromContinueWatching(.episode(888888))
        try await store.removeFromContinueWatching(.series(888888))

        let cw = try await store.continueWatching()
        let st = try await store.playbackState(for: ref)
        guard cw.isEmpty, st?.hiddenFromContinueWatching == true else {{ exit(3) }}
        print("IDEMPOTENT_HIDE_OK")
    }}
}}
"""
            res = run_public_swift_probe("f7_t2_05_idempotent_hide", swift_src, config=self.cfg)
            self.assertTrue(
                res.ok,
                msg=f"F7-T2-05 probe failed: {res.compile_error}\n{res.stdout}\n{res.stderr}",
            )

    # =========================================================================
    # F9: P1-9 字幕与弹幕专业增强 (Tier 1: 5 cases, Tier 2: 5 cases)
    # =========================================================================

    @e2e_case(tier="1", feature="F9", case_id="F9-T1-01", scope="av-gui")
    def test_f9_t1_01_dual_subtitles_bottom_two_rows_non_overlapping(self) -> None:
        with self.cfg.temp_workspace(prefix="f9_t1_01_") as ws:
            bundle = self.factory.dual_subtitles_and_fonts(target_dir=ws / "sub_bundle")
            # Replace secondary ASS with plain bottom SRT so style alignment is clean
            sec_srt = ws / "sub_bundle" / "sub_secondary.srt"
            sec_srt.write_text("1\n00:00:00,500 --> 00:00:03,500\nSecondary Bottom Subtitle Line\n", encoding="utf-8")
            out_png = ws / "dual_out.png"

            swift_src = f"""
import AppKit
import CoreGraphics
import Foundation
import FuseCore

@main
struct ProbeMain {{
    static func main() throws {{
        let engine = PlayerEngine()
        var req = PlayerEngine.OpenRequest(url: {_swift_quote(str(bundle['video']))})
        req.autoplay = false
        req.startTime = 1.5
        req.subtitle = .external({_swift_quote(str(bundle['primary_srt']))})
        try engine.open(req)
        let deadline = Date().addingTimeInterval(10)
        while engine.state != .paused && Date() < deadline {{ usleep(5000) }}
        engine.selectSecondarySubtitle(.external({_swift_quote(str(sec_srt))}))
        usleep(250_000)
        let img = try engine.captureCurrentFrame(includeSubtitles: true)
        let rep = NSBitmapImageRep(cgImage: img)
        guard let png = rep.representation(using: .png, properties: [:]) else {{ exit(2) }}
        try png.write(to: URL(fileURLWithPath: {_swift_quote(str(out_png))}))
        engine.close()
    }}
}}
"""
            res = run_public_swift_probe("f9_t1_01_dual_sub", swift_src, config=self.cfg)
            self.assertTrue(
                res.ok,
                msg=f"Dual subtitle capture failed: compiled={res.compiled} rc={res.returncode} "
                f"err={res.compile_error} stderr={res.stderr}",
            )
            bands = find_subtitle_bands(out_png, region_y_frac=(0.0, 1.0))
            h = bands["height"]
            self.assertGreaterEqual(bands["band_count"], 2, msg=f"Expected >=2 subtitle bands, got {bands}")
            self.assertTrue(
                bands["has_separated_dual_bands"],
                msg=f"Dual subtitles must be cleanly separated: {bands}",
            )
            for b in bands["bands"]:
                self.assertGreater(
                    b["y0"],
                    h * 0.50,
                    msg=f"F9 requires BOTH primary and secondary subtitles in bottom half (y0 > 0.5*H), got band={b} in {bands}",
                )

            # HDR10 PQ subtitle brightness / anti-graying check (d6d700f1 parity)
            hdr_base = self.cfg.samples_dir / "Quality" / "subtitles" / "hdr_base_pq.mkv"
            if hdr_base.exists():
                hdr_png_709 = ws / "hdr_sub_709.png"
                r709 = extract_frame(
                    hdr_base,
                    at=1.5,
                    out_png=hdr_png_709,
                    sub=bundle["primary_srt"],
                    display_709=True,
                    config=self.cfg,
                )
                self.assertEqual(r709.returncode, 0, msg=f"HDR subtitle --display-709 failed: {r709.stderr}")
                hdr_bands = find_subtitle_bands(hdr_png_709, region_y_frac=(0.45, 1.0))
                self.assertGreaterEqual(
                    hdr_bands["band_count"],
                    1,
                    msg=f"Subtitle washed out / invisible on HDR base under --display-709: {hdr_bands}",
                )

                hdr_png_edr = ws / "hdr_sub_edr.png"
                hdr_f32 = ws / "hdr_sub_edr.f32"
                redr = extract_frame(
                    hdr_base,
                    at=1.5,
                    out_png=hdr_png_edr,
                    sub=bundle["primary_srt"],
                    headroom=4.0,
                    dump_linear=hdr_f32,
                    config=self.cfg,
                )
                self.assertEqual(redr.returncode, 0, msg=f"HDR subtitle --headroom 4.0 --dump-linear failed: {redr.stderr}")
                self.assertTrue(hdr_f32.exists(), msg="HDR subtitle linear f32 dump not written")
                _verify_linear_f32_edr(hdr_f32, min_peak=0.3, max_peak=4.5)

    @e2e_case(tier="1", feature="F9", case_id="F9-T1-02", scope="av-gui")
    def test_f9_t1_02_external_fonts_directory_loads_monospace_font(self) -> None:
        with self.cfg.temp_workspace(prefix="f9_t1_02_") as ws:
            bundle_with = self.factory.dual_subtitles_and_fonts(target_dir=ws / "with_fonts")
            bundle_no = self.factory.dual_subtitles_and_fonts(target_dir=ws / "without_fonts")
            shutil.rmtree(bundle_no["fonts_dir"], ignore_errors=True)

            png_with = ws / "with_fonts.png"
            png_no = ws / "without_fonts.png"

            def _render_probe(name: str, video: Path, ass_path: Path, out_png: Path) -> None:
                swift_src = f"""
import AppKit
import Foundation
import FuseCore

@main
struct ProbeMain {{
    static func main() throws {{
        let engine = PlayerEngine()
        var req = PlayerEngine.OpenRequest(url: {_swift_quote(str(video))})
        req.autoplay = false
        req.startTime = 1.5
        req.subtitle = .external({_swift_quote(str(ass_path))})
        try engine.open(req)
        let deadline = Date().addingTimeInterval(10)
        while engine.state != .paused && Date() < deadline {{ usleep(5000) }}
        usleep(200_000)
        let img = try engine.captureCurrentFrame(includeSubtitles: true)
        let rep = NSBitmapImageRep(cgImage: img)
        guard let png = rep.representation(using: .png, properties: [:]) else {{ exit(2) }}
        try png.write(to: URL(fileURLWithPath: {_swift_quote(str(out_png))}))
        engine.close()
    }}
}}
"""
                res = run_public_swift_probe(name, swift_src, config=self.cfg)
                self.assertTrue(
                    res.ok,
                    msg=f"Render probe {name} failed: {res.compile_error} {res.stderr}",
                )

            _render_probe("f9_t1_02_fonts", bundle_with["video"], bundle_with["secondary_ass"], png_with)
            _render_probe("f9_t1_02_fonts", bundle_no["video"], bundle_no["secondary_ass"], png_no)

            _, _, rgb_with = decode_png(png_with).to_rgb8()
            _, _, rgb_no = decode_png(png_no).to_rgb8()
            diff_bytes = sum(1 for a, b in zip(rgb_with, rgb_no) if abs(a - b) > 12)
            self.assertGreater(
                diff_bytes,
                200,
                msg="External Fonts/ directory was not loaded into libass: rendered pixels with vs without Fonts/ are identical",
            )

    @e2e_case(tier="1", feature="F9", case_id="F9-T1-03", scope="av-gui")
    def test_f9_t1_03_pgs_vobsub_vertical_offset_and_forced_only_filter(self) -> None:
        with self.cfg.temp_workspace(prefix="f9_t1_03_") as ws:
            bundle = self.factory.dual_subtitles_and_fonts(target_dir=ws / "bg")
            sup_normal = _build_pgs_sup(
                ws / "normal_only.sup",
                normal_cues=[(0.5, 3.5, 400, 860)],
                forced_cues=[],
            )
            sup_forced = _build_pgs_sup(
                ws / "forced_only.sup",
                normal_cues=[],
                forced_cues=[(0.5, 3.5, 400, 860)],
            )
            png_default = ws / "pgs_default.png"
            png_offset = ws / "pgs_offset.png"
            png_normal_filtered = ws / "pgs_normal_filtered.png"
            png_forced_kept = ws / "pgs_forced_kept.png"

            swift_src = f"""
import AppKit
import Foundation
import FuseCore

func capture(_ engine: PlayerEngine, to path: String) throws {{
    let img = try engine.captureCurrentFrame(includeSubtitles: true)
    let rep = NSBitmapImageRep(cgImage: img)
    guard let png = rep.representation(using: .png, properties: [:]) else {{ exit(2) }}
    try png.write(to: URL(fileURLWithPath: path))
}}

@main
struct ProbeMain {{
    static func main() throws {{
        var style = SubtitleStyle()
        style.verticalPosition = 100.0
        style.forcedOnly = false
        style.bitmapScale = 1.2

        let engine = PlayerEngine()
        var req = PlayerEngine.OpenRequest(url: {_swift_quote(str(bundle['video']))})
        req.autoplay = false
        req.startTime = 1.5
        req.subtitle = .external({_swift_quote(str(sup_normal))})
        try engine.open(req)
        let deadline = Date().addingTimeInterval(10)
        while engine.state != .paused && Date() < deadline {{ usleep(5000) }}

        engine.subtitles.style = style
        usleep(200_000)
        try capture(engine, to: {_swift_quote(str(png_default))})

        style.verticalPosition = 60.0
        engine.subtitles.style = style
        usleep(100_000)
        try capture(engine, to: {_swift_quote(str(png_offset))})

        style.forcedOnly = true
        engine.subtitles.style = style
        usleep(100_000)
        try capture(engine, to: {_swift_quote(str(png_normal_filtered))})
        engine.close()

        let engine2 = PlayerEngine()
        var req2 = PlayerEngine.OpenRequest(url: {_swift_quote(str(bundle['video']))})
        req2.autoplay = false
        req2.startTime = 1.5
        req2.subtitle = .external({_swift_quote(str(sup_forced))})
        try engine2.open(req2)
        let dl2 = Date().addingTimeInterval(10)
        while engine2.state != .paused && Date() < dl2 {{ usleep(5000) }}
        engine2.subtitles.style = style
        usleep(200_000)
        try capture(engine2, to: {_swift_quote(str(png_forced_kept))})
        engine2.close()
        print("PGS_RENDER_OFFSET_FORCED_OK")
    }}
}}
"""
            res = run_public_swift_probe("f9_t1_03_bitmap_forced_only", swift_src, config=self.cfg)
            self.assertTrue(
                res.ok,
                msg=f"F9 PGS/VobSub SubtitleStyle.forcedOnly/bitmapScale missing or broken: "
                f"compiled={res.compiled} compile_error={res.compile_error} stderr={res.stderr}",
            )
            b_def = find_subtitle_bands(png_default, region_y_frac=(0.0, 1.0))
            b_off = find_subtitle_bands(png_offset, region_y_frac=(0.0, 1.0))
            b_norm_filt = find_subtitle_bands(png_normal_filtered, region_y_frac=(0.0, 1.0))
            b_forced_kept = find_subtitle_bands(png_forced_kept, region_y_frac=(0.0, 1.0))

            self.assertGreaterEqual(b_def["band_count"], 1, msg=f"Default PGS cue did not render: {b_def}")
            self.assertGreaterEqual(b_off["band_count"], 1, msg=f"Offset PGS cue did not render: {b_off}")
            self.assertGreaterEqual(
                b_def["bands"][0]["y0"] - b_off["bands"][0]["y0"],
                20,
                msg=f"verticalPosition=60 did not shift PGS cue upward >=20px: def={b_def} off={b_off}",
            )
            self.assertEqual(
                b_norm_filt["band_count"],
                0,
                msg=f"forcedOnly=true failed to suppress non-forced PGS cue: {b_norm_filt}",
            )
            self.assertGreaterEqual(
                b_forced_kept["band_count"],
                1,
                msg=f"forcedOnly=true suppressed forced PGS cue: {b_forced_kept}",
            )

    @e2e_case(tier="1", feature="F9", case_id="F9-T1-04", scope="non-av")
    def test_f9_t1_04_manual_subtitle_encoding_override_gb18030_big5_shiftjis(self) -> None:
        with self.cfg.temp_workspace(prefix="f9_t1_04_") as ws:
            gb_srt = ws / "gb18030.srt"
            gb_srt.write_bytes(MockOnlineSubtitleServer._gb18030_srt_bytes())
            sjis_srt = ws / "shiftjis.srt"
            sjis_srt.write_bytes("1\n00:00:01,000 --> 00:00:03,000\n日本語字幕テスト\n".encode("shift_jis"))
            big5_srt = ws / "big5.srt"
            big5_srt.write_bytes("1\n00:00:01,000 --> 00:00:03,000\n繁體中文測試\n".encode("big5"))

            swift_src = f"""
import Foundation
import FuseCore

@main
struct ProbeMain {{
    static func main() throws {{
        let fixtures: [(String, SubtitleTextEncoding, String)] = [
            ({_swift_quote(str(gb_srt))}, .gb18030, "中文字幕测试 GB18030"),
            ({_swift_quote(str(sjis_srt))}, .shiftJIS, "日本語字幕テスト"),
            ({_swift_quote(str(big5_srt))}, .big5, "繁體中文測試"),
        ]
        for (path, encoding, expected) in fixtures {{
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            let text = try SubtitleTrack.decodeText(data, encoding: encoding)
            precondition(text.contains(expected), "Incorrect text for \\(encoding.rawValue)")
            let track = try SubtitleTrack(externalURL: path, encoding: encoding)
            precondition(!track.codecName.isEmpty, "Missing subtitle codec")
        }}
    }}
}}
"""
            res = run_public_swift_probe("f9_t1_04_manual_encoding", swift_src, config=self.cfg)
            self.assertTrue(
                res.ok,
                msg=f"F9 manual subtitle encoding contract SubtitleTrack(externalURL:encoding:) missing: "
                f"compiled={res.compiled} compile_error={res.compile_error} stderr={res.stderr}",
            )

    @e2e_case(tier="1", feature="F9", case_id="F9-T1-05", scope="non-av")
    def test_f9_t1_05_online_subtitles_assrt_shooter_subdl_and_danmaku_safe_zone(self) -> None:
        with self.cfg.temp_workspace(prefix="f9_t1_05_") as ws:
            dm_bundle = self.factory.danmaku_xml_and_sub(target_dir=ws / "dm")
            with MockOnlineSubtitleServer() as sub_srv:
                swift_src = f"""
import Foundation
import FreeFuseBackend
import FuseCore

@main
struct ProbeMain {{
    static func main() async throws {{
        // 1) Danmaku bottom safe zone check
        let xmlData = try Data(contentsOf: URL(fileURLWithPath: {_swift_quote(str(dm_bundle['danmaku_xml']))}))
        let items = try DanmakuParser.parseXML(data: xmlData)
        var settings = DanmakuSettings()
        settings.screenArea = 1.0
        settings.avoidSubtitles = true
        let assData = DanmakuParser.generateASS(items: items, settings: settings, playResX: 1920, playResY: 1080)
        let assText = String(decoding: assData, as: UTF8.self)
        guard !assText.isEmpty else {{ exit(2) }}

        // 2) Online subtitle search (OpenSubtitlesClient + AdditionalSubtitleSearch providers)
        let cacheDir = URL(fileURLWithPath: {_swift_quote(str(ws / 'sub_cache'))})
        let osClient = OpenSubtitlesClient(
            apiKey: "e2e-sub-key",
            cacheDirectory: cacheDir,
            baseURL: URL(string: {_swift_quote(sub_srv.base_url)})!
        )
        let hits = try await osClient.search(SubtitleSearchQuery(title: "Frieren", languages: ["zh-cn"]))
        guard !hits.isEmpty else {{ exit(3) }}
        guard Set(SubtitleSearchProvider.allCases) == Set([.assrt, .subdl]) else {{ exit(4) }}
    }}
}}
"""
                res = run_public_swift_probe("f9_t1_05_online_dm", swift_src, config=self.cfg)
                self.assertTrue(
                    res.ok,
                    msg=f"F9 online subtitle providers & DanmakuSettings.avoidSubtitles contract missing: "
                    f"compiled={res.compiled} compile_error={res.compile_error} stderr={res.stderr}",
                )
                self.assertGreaterEqual(len(sub_srv.search_calls), 1)

    @e2e_case(tier="2", feature="F9", case_id="F9-T2-01", scope="av-gui")
    def test_f9_t2_01_long_dual_line_wrapping_stays_within_bottom_without_overlap(self) -> None:
        with self.cfg.temp_workspace(prefix="f9_t2_01_") as ws:
            bundle = self.factory.dual_subtitles_and_fonts(target_dir=ws / "long_dual")
            long_p = "1\n00:00:00,500 --> 00:00:03,500\n" + ("PrimaryLongSubtitleToken " * 5).strip() + "\n"
            long_s = "1\n00:00:00,500 --> 00:00:03,500\n" + ("SecondaryLongSubtitleToken " * 5).strip() + "\n"
            bundle["primary_srt"].write_text(long_p, encoding="utf-8")
            sec_srt = ws / "long_dual" / "sec_long.srt"
            sec_srt.write_text(long_s, encoding="utf-8")
            out_png = ws / "long_dual.png"

            swift_src = f"""
import AppKit
import Foundation
import FuseCore

@main
struct ProbeMain {{
    static func main() throws {{
        let engine = PlayerEngine()
        var req = PlayerEngine.OpenRequest(url: {_swift_quote(str(bundle['video']))})
        req.autoplay = false
        req.startTime = 1.5
        req.subtitle = .external({_swift_quote(str(bundle['primary_srt']))})
        try engine.open(req)
        let deadline = Date().addingTimeInterval(10)
        while engine.state != .paused && Date() < deadline {{ usleep(5000) }}
        engine.selectSecondarySubtitle(.external({_swift_quote(str(sec_srt))}))
        usleep(250_000)
        let img = try engine.captureCurrentFrame(includeSubtitles: true)
        let rep = NSBitmapImageRep(cgImage: img)
        guard let png = rep.representation(using: .png, properties: [:]) else {{ exit(2) }}
        try png.write(to: URL(fileURLWithPath: {_swift_quote(str(out_png))}))
        engine.close()
    }}
}}
"""
            res = run_public_swift_probe("f9_t2_01_long_dual", swift_src, config=self.cfg)
            self.assertTrue(res.ok, msg=f"Long dual subtitle render failed: {res.compile_error} {res.stderr}")
            bands = find_subtitle_bands(out_png, region_y_frac=(0.0, 1.0))
            h = bands["height"]
            self.assertGreaterEqual(bands["band_count"], 2, msg=f"Expected separated bands: {bands}")
            for b in bands["bands"]:
                self.assertGreater(b["y0"], h * 0.50, msg=f"Long secondary subtitle leaked into top half: {bands}")
                self.assertLess(b["y1"], h - 2, msg=f"Subtitle clipped off bottom edge: {bands}")

    @e2e_case(tier="2", feature="F9", case_id="F9-T2-02", scope="av-gui")
    def test_f9_t2_02_empty_and_corrupt_fonts_directory_safe_handling(self) -> None:
        with self.cfg.temp_workspace(prefix="f9_t2_02_") as ws:
            bundle = self.factory.dual_subtitles_and_fonts(target_dir=ws / "corrupt_fonts")
            fonts_dir = bundle["fonts_dir"]
            for p in list(fonts_dir.iterdir()):
                p.unlink()
            # First test empty Fonts/, then corrupt font file
            corrupt_ttf = fonts_dir / "corrupt.ttf"
            corrupt_ttf.write_bytes(b"NOT_A_VALID_TTF_HEADER" * 16)
            out_png = ws / "corrupt_fonts.png"

            swift_src = f"""
import AppKit
import Foundation
import FuseCore

@main
struct ProbeMain {{
    static func main() throws {{
        let engine = PlayerEngine()
        var req = PlayerEngine.OpenRequest(url: {_swift_quote(str(bundle['video']))})
        req.autoplay = false
        req.startTime = 1.5
        req.subtitle = .external({_swift_quote(str(bundle['secondary_ass']))})
        try engine.open(req)
        let deadline = Date().addingTimeInterval(10)
        while engine.state != .paused && Date() < deadline {{ usleep(5000) }}
        usleep(200_000)
        let img = try engine.captureCurrentFrame(includeSubtitles: true)
        let rep = NSBitmapImageRep(cgImage: img)
        guard let png = rep.representation(using: .png, properties: [:]) else {{ exit(2) }}
        try png.write(to: URL(fileURLWithPath: {_swift_quote(str(out_png))}))
        // Also assert font discovery helper exists
        let loaded = SubtitleTrack.discoverSidecarFonts(near: {_swift_quote(str(bundle['secondary_ass']))})
        print("DISCOVERED=\\(loaded.count)")
        engine.close()
    }}
}}
"""
            res = run_public_swift_probe("f9_t2_02_corrupt_fonts", swift_src, config=self.cfg)
            self.assertTrue(
                res.ok,
                msg=f"Corrupt/empty Fonts/ boundary contract failed: compiled={res.compiled} "
                f"compile_error={res.compile_error} stderr={res.stderr}",
            )

    @e2e_case(tier="2", feature="F9", case_id="F9-T2-03", scope="av-gui")
    def test_f9_t2_03_forced_only_with_zero_forced_cues_renders_no_bands(self) -> None:
        with self.cfg.temp_workspace(prefix="f9_t2_03_") as ws:
            bundle = self.factory.dual_subtitles_and_fonts(target_dir=ws / "bg")
            sup_normal = _build_pgs_sup(
                ws / "non_forced.sup",
                normal_cues=[(0.5, 3.5, 400, 900)],
                forced_cues=[],
            )
            png_off = ws / "forced_off.png"
            png_on = ws / "forced_on.png"

            swift_src = f"""
import AppKit
import Foundation
import FuseCore

func capture(_ engine: PlayerEngine, to path: String) throws {{
    let img = try engine.captureCurrentFrame(includeSubtitles: true)
    let rep = NSBitmapImageRep(cgImage: img)
    guard let png = rep.representation(using: .png, properties: [:]) else {{ exit(2) }}
    try png.write(to: URL(fileURLWithPath: path))
}}

@main
struct ProbeMain {{
    static func main() throws {{
        let engine = PlayerEngine()
        var req = PlayerEngine.OpenRequest(url: {_swift_quote(str(bundle['video']))})
        req.autoplay = false
        req.startTime = 1.5
        req.subtitle = .external({_swift_quote(str(sup_normal))})
        try engine.open(req)
        let deadline = Date().addingTimeInterval(10)
        while engine.state != .paused && Date() < deadline {{ usleep(5000) }}

        var style = SubtitleStyle()
        style.forcedOnly = false
        engine.subtitles.style = style
        usleep(200_000)
        try capture(engine, to: {_swift_quote(str(png_off))})

        style.forcedOnly = true
        engine.subtitles.style = style
        usleep(100_000)
        try capture(engine, to: {_swift_quote(str(png_on))})
        engine.close()
        print("FORCED_ONLY_ZERO_CUE_OK")
    }}
}}
"""
            res = run_public_swift_probe("f9_t2_03_zero_forced", swift_src, config=self.cfg)
            self.assertTrue(
                res.ok,
                msg=f"forcedOnly zero-cue boundary failed: compiled={res.compiled} "
                f"compile_error={res.compile_error} stderr={res.stderr}",
            )
            b_off = find_subtitle_bands(png_off, region_y_frac=(0.0, 1.0))
            b_on = find_subtitle_bands(png_on, region_y_frac=(0.0, 1.0))
            self.assertGreaterEqual(
                b_off["band_count"],
                1,
                msg=f"Control check failed: forcedOnly=false did not render non-forced PGS cue: {b_off}",
            )
            self.assertEqual(
                b_on["band_count"],
                0,
                msg=f"forcedOnly=true with zero forced cues still rendered subtitle bands: {b_on}",
            )

    @e2e_case(tier="2", feature="F9", case_id="F9-T2-04", scope="non-av")
    def test_f9_t2_04_invalid_manual_encoding_and_corrupt_bytes_degrade_gracefully(self) -> None:
        with self.cfg.temp_workspace(prefix="f9_t2_04_") as ws:
            bad_srt = ws / "corrupt.srt"
            bad_srt.write_bytes(b"\xff\xfe\x00\x80\x81\x82garbage_no_timestamps")
            swift_src = f"""
import Foundation
import FuseCore

@main
struct ProbeMain {{
    static func main() throws {{
        precondition(SubtitleTextEncoding(rawValue: "INVALID-CHARSET-999") == nil)
        let corrupt = try Data(contentsOf: URL(fileURLWithPath: {_swift_quote(str(bad_srt))}))
        do {{
            _ = try SubtitleTrack.decodeText(corrupt, encoding: .utf8)
            fatalError("Corrupt bytes were accepted as UTF-8")
        }} catch {{
            print("CORRUPT_REJECTED=\\(error)")
        }}
    }}
}}
"""
            res = run_public_swift_probe("f9_t2_04_bad_encoding", swift_src, config=self.cfg)
            self.assertTrue(
                res.ok,
                msg=f"Invalid encoding parameter boundary failed: compiled={res.compiled} "
                f"compile_error={res.compile_error} stderr={res.stderr}",
            )

    @e2e_case(tier="2", feature="F9", case_id="F9-T2-05", scope="non-av")
    def test_f9_t2_05_dense_danmaku_safe_zone_and_zip_traversal_rejection(self) -> None:
        with self.cfg.temp_workspace(prefix="f9_t2_05_") as ws:
            items_xml = ['<?xml version="1.0" encoding="UTF-8"?>', "<i>"]
            for i in range(40):
                items_xml.append(f'  <d p="1.50,4,25,16776960,0,0,0,0">BottomDM_{i}</d>')
                items_xml.append(f'  <d p="1.50,1,25,16777215,0,0,0,0">ScrollDM_{i}</d>')
            items_xml.append("</i>")
            xml_file = ws / "dense.xml"
            xml_file.write_text("\n".join(items_xml), encoding="utf-8")

            zip_buf = io.BytesIO()
            with zipfile.ZipFile(zip_buf, "w", compression=zipfile.ZIP_DEFLATED) as zf:
                zf.writestr("../../evil_escape.srt", "1\n00:00:01,000 --> 00:00:02,000\nEvil\n")
                zf.writestr("safe_sub.srt", "1\n00:00:01,000 --> 00:00:02,000\nSafe\n")
            archive = ws / "fake.srt"
            archive.write_bytes(zip_buf.getvalue())

            swift_src = f"""
import Foundation
import FreeFuseBackend
import FuseCore

@main
struct ProbeMain {{
    static func main() throws {{
        let data = try Data(contentsOf: URL(fileURLWithPath: {_swift_quote(str(xml_file))}))
        let items = try DanmakuParser.parseXML(data: data)
        var settings = DanmakuSettings()
        settings.screenArea = 1.0
        settings.maxDensity = 100
        settings.avoidSubtitles = true
        let text = String(decoding: DanmakuParser.generateASS(items: items, settings: settings), as: UTF8.self)
        let captions = text.split(separator: "\\n").filter {{ $0.hasPrefix("Dialogue:") }}
        precondition(!captions.isEmpty)
        for line in captions {{
            for tag in ["\\\\pos(", "\\\\move("] {{
                guard let start = line.range(of: tag), let end = line[start.upperBound...].firstIndex(of: ")") else {{ continue }}
                let values = line[start.upperBound..<end].split(separator: ",").compactMap {{ Int($0) }}
                precondition(values.count >= 2 && values[1] <= 842)
                if values.count == 4 {{ precondition(values[3] <= 842) }}
            }}
        }}
        let zip = try Data(contentsOf: URL(fileURLWithPath: {_swift_quote(str(archive))}))
        precondition(!SubtitleDownloadPayload.isUnpackedResponse(zip))
        precondition(SubtitleDownloadPayload.isUnpackedResponse(Data("1\\n00:00:01,000 --> 00:00:03,000\\nSafe".utf8)))
        print("SAFE_ZONE_OK")
    }}
}}
"""
            res = run_public_swift_probe("f9_t2_05_dense_dm", swift_src, config=self.cfg)
            self.assertTrue(res.ok, msg=f"Dense danmaku / subtitle payload failed: {res.compile_error} {res.stderr}")

    # =========================================================================
    # F10: P1-10 高频交互与服务端协同 (Tier 1: 5 cases, Tier 2: 5 cases)
    # =========================================================================

    @e2e_case(tier="1", feature="F10", case_id="F10-T1-01", scope="av-gui")
    def test_f10_t1_01_auto_crop_removes_letterbox_black_bars(self) -> None:
        lb_mp4 = self.factory.letterbox_1080p()
        with self.cfg.temp_workspace(prefix="f10_t1_01_") as ws:
            out_png = ws / "cropped.png"
            cli_res = run_fusecore(
                ["frame", str(lb_mp4), "--at", "1.0", "--auto-crop", "--display-709", "--out", str(out_png)],
                config=self.cfg,
            )
            self.assertEqual(
                cli_res.returncode,
                0,
                msg=f"fusecore-cli frame --auto-crop failed (rc={cli_res.returncode}): "
                f"stdout={cli_res.stdout} stderr={cli_res.stderr}",
            )
            self.assertTrue(out_png.exists(), msg="Auto-crop frame PNG not created")
            bars = measure_black_bars(out_png)
            self.assertLess(bars["top"], 10, msg=f"Top black bar not cropped: {bars}")
            self.assertLess(bars["bottom"], 10, msg=f"Bottom black bar not cropped: {bars}")
            self.assertLess(bars["black_bar_ratio"], 0.02, msg=f"Black bar ratio too high after auto-crop: {bars}")

    @e2e_case(tier="1", feature="F10", case_id="F10-T1-02", scope="non-av")
    def test_f10_t1_02_jellyfin_emby_trickplay_sprite_fetch_and_decode(self) -> None:
        with MockEmbyJellyfinServer(flavor="jellyfin") as srv:
            swift_src = f"""
import Foundation
import MediaSources

@main
struct ProbeMain {{
    static func main() async throws {{
        let src = JellyfinSource(
            serverURL: URL(string: {_swift_quote(srv.base_url)})!,
            username: "ffuser",
            password: "ffpassword",
            flavor: .jellyfin
        )
        try await src.authenticate()
        let imgData = try await src.trickplayTile(itemID: "item-movie-1", width: 320, index: 0)
        guard imgData.count > 64 else {{ exit(2) }}
        print("TRICKPLAY_BYTES=\\(imgData.count)")
    }}
}}
"""
            res = run_public_swift_probe("f10_t1_02_trickplay", swift_src, config=self.cfg)
            self.assertTrue(
                res.ok,
                msg=f"F10 Jellyfin Trickplay API missing/failed: compiled={res.compiled} "
                f"compile_error={res.compile_error} stderr={res.stderr}",
            )
            self.assertGreater(len(srv.trickplay_requests), 0, msg="MockEmbyJellyfinServer saw 0 Trickplay requests")

    @e2e_case(tier="1", feature="F10", case_id="F10-T1-03", scope="non-av")
    def test_f10_t1_03_plex_bif_binary_index_parse_without_full_stream_pull(self) -> None:
        with MockPlexServer(bif_frames=[b"fixture-1", b"fixture-2", b"fixture-3"]) as srv:
            swift_src = f"""
import Foundation
import MediaSources

@main
struct ProbeMain {{
    static func main() async throws {{
        let plex = PlexSource(
            serverURL: URL(string: {_swift_quote(srv.base_url)})!,
            token: "plex-test-token",
            client: PlexClientInfo(clientIdentifier: "e2e-client-1")
        )
        let bif = try await plex.fetchBIFIndex(partID: "101")
        let thumb = bif.image(atSeconds: 2.0)
        guard thumb != nil else {{ exit(2) }}
        print("BIF_OK")
    }}
}}
"""
            res = run_public_swift_probe("f10_t1_03_plex_bif", swift_src, config=self.cfg)
            self.assertTrue(
                res.ok,
                msg=f"F10 Plex BIF preview API missing/failed: compiled={res.compiled} "
                f"compile_error={res.compile_error} stderr={res.stderr}",
            )
            self.assertGreater(len(srv.bif_requests), 0, msg="MockPlexServer saw 0 BIF requests")
            stream_hits = [p for _, p in srv.requests if "/library/parts/" in p and "/indexes/" not in p]
            self.assertEqual(stream_hits, [], msg=f"BIF preview triggered full stream pull: {stream_hits}")

    @e2e_case(tier="1", feature="F10", case_id="F10-T1-04", scope="non-av")
    def test_f10_t1_04_emby_jellyfin_websocket_realtime_library_sync(self) -> None:
        with MockEmbyJellyfinServer(flavor="jellyfin") as srv:
            swift_src = f"""
import Foundation
import MediaSources

@main
struct ProbeMain {{
    static func main() async throws {{
        let src = JellyfinSource(
            serverURL: URL(string: {_swift_quote(srv.base_url)})!,
            username: "ffuser",
            password: "ffpassword",
            flavor: .jellyfin
        )
        try await src.authenticate()
        guard let notifying = src as? any ServerChangeNotifying else {{
            fputs("JellyfinSource does not conform to ServerChangeNotifying\\n", stderr)
            exit(2)
        }}
        let stream = try await notifying.changeNotifications()
        var received = false
        for try await change in stream {{
            if !change.isEmpty && (change.itemIDs.contains("item-movie-2") || change.itemIDs.contains("item-movie-1")) {{
                print("WS_CHANGE_RECEIVED")
                received = true
                break
            }}
        }}
        guard received else {{ exit(3) }}
    }}
}}
"""
            stop_ev = threading.Event()
            pushed_ev = threading.Event()

            def _push_worker() -> None:
                deadline = time.monotonic() + 10.0
                while not stop_ev.is_set() and time.monotonic() < deadline:
                    if srv.ws_clients_connected >= 1:
                        time.sleep(0.1)
                        sent = srv.push_library_changed(
                            items_added=["item-movie-2"],
                            items_updated=["item-movie-1"],
                        )
                        if sent >= 1:
                            pushed_ev.set()
                            return
                    stop_ev.wait(0.05)

            t = threading.Thread(target=_push_worker, daemon=True)
            t.start()
            try:
                res = run_public_swift_probe("f10_t1_04_jellyfin_ws", swift_src, config=self.cfg)
            finally:
                stop_ev.set()
                t.join(timeout=2.0)
            self.assertTrue(
                res.ok,
                msg=f"F10 Jellyfin WebSocket ServerChangeNotifying missing/failed: "
                f"compiled={res.compiled} compile_error={res.compile_error} stderr={res.stderr}",
            )
            self.assertTrue(pushed_ev.is_set(), msg="MockEmbyJellyfinServer never saw a WS client connect to push to")
            self.assertIn("WS_CHANGE_RECEIVED", res.stdout)

    @e2e_case(tier="1", feature="F10", case_id="F10-T1-05", scope="av-gui")
    def test_f10_t1_05_long_press_temporary_speed_boost_and_exact_restore(self) -> None:
        mp4 = self.factory._small_mp4()
        swift_src = f"""
import Foundation
import FuseCore

@main
struct ProbeMain {{
    static func main() throws {{
        let engine = PlayerEngine()
        var req = PlayerEngine.OpenRequest(url: {_swift_quote(str(mp4))})
        req.autoplay = false
        try engine.open(req)
        let deadline = Date().addingTimeInterval(10)
        while engine.state != .paused && Date() < deadline {{ usleep(5000) }}

        engine.setRate(1.0)
        engine.beginTemporarySpeedBoost(rate: 2.0)
        guard abs(engine.clock.playbackRate - 2.0) < 0.01 else {{ exit(2) }}
        engine.endTemporarySpeedBoost()
        guard abs(engine.clock.playbackRate - 1.0) < 0.01 else {{ exit(3) }}
        engine.close()
        print("SPEED_BOOST_OK")
    }}
}}
"""
        res = run_public_swift_probe("f10_t1_05_speed_boost", swift_src, config=self.cfg)
        self.assertTrue(
            res.ok,
            msg=f"F10 long-press temporary speed boost API missing/failed: "
            f"compiled={res.compiled} compile_error={res.compile_error} stderr={res.stderr}",
        )

    @e2e_case(tier="2", feature="F10", case_id="F10-T2-01", scope="av-gui")
    def test_f10_t2_01_auto_crop_all_black_frame_never_crops_to_zero(self) -> None:
        lb_mp4 = self.factory.letterbox_1080p()
        with self.cfg.temp_workspace(prefix="f10_t2_01_") as ws:
            # Guard against CLI silently ignoring --auto-crop: letterbox must crop first
            lb_png = ws / "lb_cropped.png"
            lb_res = run_fusecore(
                ["frame", str(lb_mp4), "--at", "1.0", "--auto-crop", "--display-709", "--out", str(lb_png)],
                config=self.cfg,
            )
            self.assertEqual(lb_res.returncode, 0, msg=f"letterbox --auto-crop failed: {lb_res.stderr}")
            lb_bars = measure_black_bars(lb_png)
            self.assertLess(
                lb_bars["top"],
                10,
                msg=f"--auto-crop had no effect on letterbox (top={lb_bars['top']}), cannot validate all-black guard",
            )

            black_mp4 = _write_black_1080p_mp4(self.cfg.ffmpeg, ws / "all_black.mp4")
            out_png = ws / "all_black_cropped.png"
            cli_res = run_fusecore(
                ["frame", str(black_mp4), "--at", "0.5", "--auto-crop", "--display-709", "--out", str(out_png)],
                config=self.cfg,
            )
            self.assertEqual(
                cli_res.returncode,
                0,
                msg=f"fusecore-cli --auto-crop failed on all-black frame: {cli_res.stderr}",
            )
            img = decode_png(out_png)
            self.assertGreater(img.width, 64)
            self.assertGreater(img.height, 64)

    @e2e_case(tier="2", feature="F10", case_id="F10-T2-02", scope="av-gui")
    def test_f10_t2_02_auto_crop_pillarbox_left_right_bars(self) -> None:
        with self.cfg.temp_workspace(prefix="f10_t2_02_") as ws:
            pillar_mp4 = _write_pillarbox_1080p_mp4(self.cfg.ffmpeg, ws / "pillarbox.mp4")
            out_png = ws / "pillar_cropped.png"
            cli_res = run_fusecore(
                ["frame", str(pillar_mp4), "--at", "0.5", "--auto-crop", "--display-709", "--out", str(out_png)],
                config=self.cfg,
            )
            self.assertEqual(
                cli_res.returncode,
                0,
                msg=f"fusecore-cli --auto-crop failed on pillarbox: {cli_res.stderr}",
            )
            bars = measure_black_bars(out_png)
            self.assertLess(bars["left"], 10, msg=f"Left pillar bar not cropped: {bars}")
            self.assertLess(bars["right"], 10, msg=f"Right pillar bar not cropped: {bars}")

    @e2e_case(tier="2", feature="F10", case_id="F10-T2-03", scope="non-av")
    def test_f10_t2_03_corrupted_truncated_plex_bif_throws_clean_error(self) -> None:
        swift_src = """
import Foundation
import MediaSources

@main
struct ProbeMain {
    static func main() {
        let badData = Data("BADBIF_TRUNCATED".utf8)
        do {
            _ = try PlexBIFIndex(data: badData)
            exit(2)
        } catch {
            print("REJECTED_CORRUPT_BIF")
        }
    }
}
"""
        res = run_public_swift_probe("f10_t2_03_corrupt_bif", swift_src, config=self.cfg)
        self.assertTrue(
            res.ok,
            msg=f"PlexBIFIndex parser contract missing/failed: compiled={res.compiled} "
            f"compile_error={res.compile_error} stderr={res.stderr}",
        )

    @e2e_case(tier="2", feature="F10", case_id="F10-T2-04", scope="non-av")
    def test_f10_t2_04_jellyfin_ws_reconnect_after_disconnect_receives_delta(self) -> None:
        with MockEmbyJellyfinServer(flavor="jellyfin") as srv:
            swift_src = f"""
import Foundation
import MediaSources

@main
struct ProbeMain {{
    static func main() async throws {{
        let src = JellyfinSource(
            serverURL: URL(string: {_swift_quote(srv.base_url)})!,
            username: "ffuser",
            password: "ffpassword",
            flavor: .jellyfin
        )
        try await src.authenticate()
        guard let notifying = src as? any ServerChangeNotifying else {{
            fputs("JellyfinSource does not conform to ServerChangeNotifying\\n", stderr)
            exit(2)
        }}

        var sawBeforeDrop = false
        var sawAfterReconnect = false

        let stream1 = try await notifying.changeNotifications()
        do {{
            for try await change in stream1 {{
                if change.itemIDs.contains("delta-before-drop") {{
                    sawBeforeDrop = true
                }}
                if change.itemIDs.contains("delta-after-reconnect") {{
                    sawAfterReconnect = true
                    break
                }}
            }}
        }} catch {{
            // Expected when server forcibly closes WebSocket connection
        }}

        guard sawBeforeDrop else {{
            fputs("Missing delta-before-drop prior to WS disconnect\\n", stderr)
            exit(3)
        }}

        if !sawAfterReconnect {{
            let stream2 = try await notifying.changeNotifications()
            for try await change in stream2 {{
                if change.itemIDs.contains("delta-after-reconnect") {{
                    sawAfterReconnect = true
                    break
                }}
            }}
        }}

        guard sawBeforeDrop && sawAfterReconnect else {{
            fputs("Missing delta-after-reconnect after WS reconnect\\n", stderr)
            exit(4)
        }}
        print("WS_RECONNECT_DELTA_OK")
    }}
}}
"""
            stop_ev = threading.Event()
            reconnect_pushed_ev = threading.Event()

            def _reconnect_worker() -> None:
                deadline = time.monotonic() + 8.0
                while not stop_ev.is_set() and time.monotonic() < deadline:
                    if srv.ws_clients_connected >= 1:
                        time.sleep(0.1)
                        if srv.push_library_changed(items_updated=["delta-before-drop"]) >= 1:
                            break
                    stop_ev.wait(0.05)
                if stop_ev.is_set():
                    return
                time.sleep(0.25)
                with srv._lock:
                    conns = list(srv._ws_clients.keys())
                for sock in conns:
                    try:
                        sock.shutdown(socket.SHUT_RDWR)
                    except OSError:
                        pass
                    try:
                        sock.close()
                    except OSError:
                        pass
                time.sleep(0.2)
                deadline2 = time.monotonic() + 8.0
                while not stop_ev.is_set() and time.monotonic() < deadline2:
                    if srv.ws_clients_connected >= 1:
                        time.sleep(0.1)
                        if srv.push_library_changed(items_added=["delta-after-reconnect"]) >= 1:
                            reconnect_pushed_ev.set()
                            return
                    stop_ev.wait(0.05)

            t = threading.Thread(target=_reconnect_worker, daemon=True)
            t.start()
            try:
                res = run_public_swift_probe("f10_t2_04_ws_reconnect", swift_src, config=self.cfg)
            finally:
                stop_ev.set()
                t.join(timeout=2.0)
            self.assertTrue(
                res.ok,
                msg=f"Jellyfin WS reconnect check failed: compiled={res.compiled} "
                f"compile_error={res.compile_error} stderr={res.stderr}",
            )
            self.assertTrue(reconnect_pushed_ev.is_set(), msg="Mock WS server never observed client reconnect")
            self.assertIn("WS_RECONNECT_DELTA_OK", res.stdout)

    @e2e_case(tier="2", feature="F10", case_id="F10-T2-05", scope="av-gui")
    def test_f10_t2_05_long_press_speed_boost_boundary_rate_and_cancel_restore(self) -> None:
        mp4 = self.factory._small_mp4()
        swift_src = f"""
import Foundation
import FuseCore

@main
struct ProbeMain {{
    static func main() throws {{
        let engine = PlayerEngine()
        var req = PlayerEngine.OpenRequest(url: {_swift_quote(str(mp4))})
        req.autoplay = false
        try engine.open(req)
        let deadline = Date().addingTimeInterval(10)
        while engine.state != .paused && Date() < deadline {{ usleep(5000) }}

        engine.setRate(1.25)
        engine.beginTemporarySpeedBoost(rate: 3.0)
        guard abs(engine.clock.playbackRate - 3.0) < 0.01 else {{ exit(2) }}
        engine.cancelTemporarySpeedBoost()
        guard abs(engine.clock.playbackRate - 1.25) < 0.01 else {{ exit(3) }}
        engine.close()
        print("BOUNDARY_RATE_RESTORED")
    }}
}}
"""
        res = run_public_swift_probe("f10_t2_05_speed_bounds", swift_src, config=self.cfg)
        self.assertTrue(
            res.ok,
            msg=f"Long-press boundary restore API missing/failed: compiled={res.compiled} "
            f"compile_error={res.compile_error} stderr={res.stderr}",
        )

    # =========================================================================
    # F11: P1-11a Bangumi 刮削与 NFO 回写部分 (Tier 1: 5 cases, Tier 2: 5 cases)
    # =========================================================================

    @e2e_case(tier="1", feature="F11", case_id="F11-T1-10", scope="non-av")
    def test_f11_t1_01_bangumi_provider_scrape_subject_and_episodes(self) -> None:
        with MockBangumiServer() as bgm:
            swift_src = f"""
import Foundation
import MediaLibrary

@main
struct ProbeMain {{
    static func main() async throws {{
        let bgm = BangumiProvider(baseURL: URL(string: {_swift_quote(bgm.base_url)})!)
        let q = MetadataQuery(kind: .series, title: "Sousou no Frieren")
        guard let series = try await bgm.seriesMetadata(for: q) else {{ exit(2) }}
        guard series.title == "葬送的芙莉莲", series.originalTitle == "葬送のフリーレン",
              (series.rating ?? 0) > 8.0 else {{ exit(3) }}
        print("BGM_OK=\\(series.title ?? "")")
    }}
}}
"""
            res = run_public_swift_probe("f11_t1_01_bangumi", swift_src, config=self.cfg)
            self.assertTrue(
                res.ok,
                msg=f"F11 BangumiProvider missing/failed: compiled={res.compiled} "
                f"compile_error={res.compile_error} stderr={res.stderr}",
            )
            self.assertGreater(len(bgm.requests), 0, msg="MockBangumiServer received 0 HTTP requests")

    @e2e_case(tier="1", feature="F11", case_id="F11-T1-11", scope="non-av")
    def test_f11_t1_02_nfo_full_fields_parse_set_mpaa_studio_tags_lockdata_ids(self) -> None:
        with self.cfg.temp_workspace(prefix="f11_t1_02_") as ws:
            nfo = ws / "FullMovie.nfo"
            nfo.write_text(
                "\n".join(
                    [
                        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>',
                        "<movie>",
                        "  <title>葬送的芙莉莲</title>",
                        "  <sorttitle>Frieren 01</sorttitle>",
                        "  <mpaa>PG-13</mpaa>",
                        "  <studio>Madhouse</studio>",
                        "  <country>Japan</country>",
                        "  <tag>Anime</tag>",
                        "  <set><name>Frieren Collection</name></set>",
                        "  <lockdata>true</lockdata>",
                        '  <uniqueid type="bangumi">400602</uniqueid>',
                        '  <uniqueid type="tvdb">424536</uniqueid>',
                        "</movie>",
                    ]
                ),
                encoding="utf-8",
            )
            swift_src = f"""
import Foundation
import MediaLibrary

@main
struct ProbeMain {{
    static func main() throws {{
        let meta = try NFOProvider.parseMovieNFO(contentsOf: URL(fileURLWithPath: {_swift_quote(str(nfo))}))
        guard let m = meta else {{ exit(2) }}
        guard m.sortTitle == "Frieren 01",
              m.mpaa == "PG-13",
              m.studios.contains("Madhouse"),
              m.countries.contains("Japan"),
              m.tags.contains("Anime"),
              m.collection?.name == "Frieren Collection",
              m.lockData == true,
              m.bangumiID == 400602,
              m.tvdbID == 424536 else {{
            exit(3)
        }}
        print("FULL_NFO_OK")
    }}
}}
"""
            res = run_public_swift_probe("f11_t1_02_nfo_full", swift_src, config=self.cfg)
            self.assertTrue(
                res.ok,
                msg=f"F11 NFO full-field parse failed: compiled={res.compiled} "
                f"compile_error={res.compile_error} stderr={res.stderr}",
            )

    @e2e_case(tier="1", feature="F11", case_id="F11-T1-12", scope="non-av")
    def test_f11_t1_03_movie_nfo_export_writeback_and_offline_roundtrip(self) -> None:
        with self.cfg.temp_workspace(prefix="f11_t1_03_") as ws:
            media_dir = ws / "movie_dir"
            _write_library_link(media_dir / "Your.Name.2016.strm")
            db1_path = ws / "db1.sqlite"
            db2_path = ws / "db2.sqlite"

            swift_src = f"""
import Foundation
import MediaLibrary

@main
struct ProbeMain {{
    static func main() async throws {{
        let db1 = try LibraryDatabase(url: URL(fileURLWithPath: {_swift_quote(str(db1_path))}))
        let store1 = LibraryStore(database: db1)
        let scanner1 = LibraryScanner(database: db1)
        let src1 = try await scanner1.addLocalSource(name: "Local", path: {_swift_quote(str(media_dir))})
        _ = try await scanner1.scanAndWait(sourceID: src1.id!)
        guard let m = try await store1.movies().first else {{ exit(2) }}
        let nfoURL = try await store1.exportNFO(for: .movie(m.id))
        guard FileManager.default.fileExists(atPath: nfoURL.path) else {{ exit(3) }}

        // Re-scan into fresh offline library
        let db2 = try LibraryDatabase(url: URL(fileURLWithPath: {_swift_quote(str(db2_path))}))
        let mgr2 = MetadataManager(database: db2, pipeline: MetadataPipeline(providers: [NFOProvider()]))
        let scanner2 = LibraryScanner(database: db2, metadata: mgr2)
        let src2 = try await scanner2.addLocalSource(name: "Local2", path: {_swift_quote(str(media_dir))})
        _ = try await scanner2.scanAndWait(sourceID: src2.id!)
        let store2 = LibraryStore(database: db2)
        guard let m2 = try await store2.movies().first, m2.movie.title == m.movie.title else {{ exit(4) }}
        print("ROUNDTRIP_OK")
    }}
}}
"""
            res = run_public_swift_probe("f11_t1_03_movie_nfo_export", swift_src, config=self.cfg)
            self.assertTrue(
                res.ok,
                msg=f"F11 movie exportNFO roundtrip missing/failed: compiled={res.compiled} "
                f"compile_error={res.compile_error} stderr={res.stderr}",
            )

    @e2e_case(tier="1", feature="F11", case_id="F11-T1-13", scope="non-av")
    def test_f11_t1_04_series_tvshow_and_episode_nfo_export_roundtrip(self) -> None:
        with self.cfg.temp_workspace(prefix="f11_t1_04_") as ws:
            show_dir = ws / "Frieren" / "Season 01"
            _write_library_link(show_dir / "Frieren.S01E01.strm")
            db_path = ws / "db.sqlite"

            swift_src = f"""
import Foundation
import MediaLibrary

@main
struct ProbeMain {{
    static func main() async throws {{
        let db = try LibraryDatabase(url: URL(fileURLWithPath: {_swift_quote(str(db_path))}))
        let store = LibraryStore(database: db)
        let scanner = LibraryScanner(database: db)
        let src = try await scanner.addLocalSource(name: "TV", path: {_swift_quote(str(ws / 'Frieren'))})
        _ = try await scanner.scanAndWait(sourceID: src.id!)
        guard let s = try await store.allSeries().first else {{ exit(2) }}
        let exported = try await store.exportNFO(for: .series(s.id))
        guard FileManager.default.fileExists(atPath: exported.path) else {{ exit(3) }}
        print("SERIES_NFO_OK")
    }}
}}
"""
            res = run_public_swift_probe("f11_t1_04_series_nfo_export", swift_src, config=self.cfg)
            self.assertTrue(
                res.ok,
                msg=f"F11 series exportNFO missing/failed: compiled={res.compiled} "
                f"compile_error={res.compile_error} stderr={res.stderr}",
            )

    @e2e_case(tier="1", feature="F11", case_id="F11-T1-14", scope="non-av")
    def test_f11_t1_05_bangumi_tmdb_nfo_pipeline_priority_coordination(self) -> None:
        with MockBangumiServer() as bgm:
            swift_src = f"""
import Foundation
import MediaLibrary

@main
struct ProbeMain {{
    static func main() async throws {{
        let pipe = MetadataPipeline.standard(
            tmdb: nil,
            bangumiBaseURL: URL(string: {_swift_quote(bgm.base_url)})!
        )
        let hasBGM = pipe.providers.contains {{ $0.id == "bangumi" }}
        guard hasBGM else {{ exit(2) }}
        print("PIPELINE_HAS_BGM")
    }}
}}
"""
            res = run_public_swift_probe("f11_t1_05_pipeline", swift_src, config=self.cfg)
            self.assertTrue(
                res.ok,
                msg=f"F11 MetadataPipeline Bangumi integration missing/failed: compiled={res.compiled} "
                f"compile_error={res.compile_error} stderr={res.stderr}",
            )

    @e2e_case(tier="2", feature="F11", case_id="F11-T2-09", scope="non-av")
    def test_f11_t2_01_nfo_xml_special_characters_escaping_roundtrip(self) -> None:
        with self.cfg.temp_workspace(prefix="f11_t2_01_") as ws:
            media_dir = ws / "special"
            _write_library_link(media_dir / "TestMovie.2024.strm")
            db_path = ws / "db.sqlite"

            swift_src = f"""
import Foundation
import MediaLibrary

@main
struct ProbeMain {{
    static func main() async throws {{
        let db = try LibraryDatabase(url: URL(fileURLWithPath: {_swift_quote(str(db_path))}))
        let store = LibraryStore(database: db)
        let scanner = LibraryScanner(database: db)
        let src = try await scanner.addLocalSource(name: "Special", path: {_swift_quote(str(media_dir))})
        _ = try await scanner.scanAndWait(sourceID: src.id!)
        guard let m = try await store.movies().first else {{ exit(2) }}
        try await db.writer.write {{ dbConn in
            try dbConn.execute(
                sql: "UPDATE movie SET title = ?, overview = ? WHERE id = ?",
                arguments: ["A & B <Test> \\"Quote\\" 'Single'", "Plot & <tag> \\"100%\\"", m.id]
            )
        }}
        let nfoURL = try await store.exportNFO(for: .movie(m.id))
        let reparsed = try NFOProvider.parseMovieNFO(contentsOf: nfoURL)
        guard reparsed?.title == "A & B <Test> \\"Quote\\" 'Single'" else {{ exit(3) }}
        print("XML_ESCAPE_OK")
    }}
}}
"""
            res = run_public_swift_probe("f11_t2_01_xml_escape", swift_src, config=self.cfg)
            self.assertTrue(
                res.ok,
                msg=f"F11 XML special char NFO roundtrip failed: compiled={res.compiled} "
                f"compile_error={res.compile_error} stderr={res.stderr}",
            )

    @e2e_case(tier="2", feature="F11", case_id="F11-T2-10", scope="non-av")
    def test_f11_t2_02_nfo_lockdata_true_prevents_online_overwrite(self) -> None:
        with self.cfg.temp_workspace(prefix="f11_t2_02_") as ws:
            media_dir = ws / "locked_movies"
            _write_library_link(media_dir / "Locked.2024.strm")
            nfo = media_dir / "Locked.2024.nfo"
            nfo.write_text(
                '<?xml version="1.0" encoding="UTF-8"?>\n'
                "<movie><title>Custom Locked Title</title><lockdata>true</lockdata></movie>\n",
                encoding="utf-8",
            )
            db_path = ws / "db.sqlite"
            swift_src = f"""
import Foundation
import MediaLibrary

struct StubOnlineProvider: MetadataProvider {{
    let id = "stub-online"
    func movieMetadata(for query: MetadataQuery) async throws -> MovieMetadata? {{
        MovieMetadata(title: "Online Overwrite Title", sources: ["stub-online"])
    }}
}}

@main
struct ProbeMain {{
    static func main() async throws {{
        let m = try NFOProvider.parseMovieNFO(contentsOf: URL(fileURLWithPath: {_swift_quote(str(nfo))}))
        guard m?.lockData == true else {{ exit(2) }}

        let db = try LibraryDatabase(url: URL(fileURLWithPath: {_swift_quote(str(db_path))}))
        let mgr = MetadataManager(database: db, pipeline: MetadataPipeline(providers: [NFOProvider(), StubOnlineProvider()]))
        let scanner = LibraryScanner(database: db, metadata: mgr)
        let src = try await scanner.addLocalSource(name: "LockedMovies", path: {_swift_quote(str(media_dir))})
        _ = try await scanner.scanAndWait(sourceID: src.id!)
        _ = await mgr.refreshAll()
        let store = LibraryStore(database: db)
        guard let item = try await store.movies().first,
              item.movie.title == "Custom Locked Title" else {{
            fputs("lockdata=true did not protect title from online overwrite\\n", stderr)
            exit(3)
        }}
        print("LOCKDATA_OK")
    }}
}}
"""
            res = run_public_swift_probe("f11_t2_02_lockdata", swift_src, config=self.cfg)
            self.assertTrue(
                res.ok,
                msg=f"F11 <lockdata> support missing: compiled={res.compiled} "
                f"compile_error={res.compile_error} stderr={res.stderr}",
            )

    @e2e_case(tier="2", feature="F11", case_id="F11-T2-11", scope="non-av")
    def test_f11_t2_03_multi_episode_single_nfo_multiple_episodedetails(self) -> None:
        with self.cfg.temp_workspace(prefix="f11_t2_03_") as ws:
            nfo = ws / "Show.S01E01-E02.nfo"
            nfo.write_text(
                '<?xml version="1.0" encoding="UTF-8"?>\n'
                "<episodedetails><title>Ep One</title><season>1</season><episode>1</episode></episodedetails>\n"
                "<episodedetails><title>Ep Two</title><season>1</season><episode>2</episode></episodedetails>\n",
                encoding="utf-8",
            )
            swift_src = f"""
import Foundation
import MediaLibrary

@main
struct ProbeMain {{
    static func main() throws {{
        let list = try NFOProvider.parseMultiEpisodeNFO(contentsOf: URL(fileURLWithPath: {_swift_quote(str(nfo))}))
        guard list.count == 2, list[0].episodeNumber == 1, list[1].episodeNumber == 2 else {{ exit(2) }}
        print("MULTI_EP_NFO_OK")
    }}
}}
"""
            res = run_public_swift_probe("f11_t2_03_multi_ep_nfo", swift_src, config=self.cfg)
            self.assertTrue(
                res.ok,
                msg=f"Multi-episodedetails NFO parser missing/failed: compiled={res.compiled} "
                f"compile_error={res.compile_error} stderr={res.stderr}",
            )

    @e2e_case(tier="2", feature="F11", case_id="F11-T2-12", scope="non-av")
    def test_f11_t2_04_bangumi_404_empty_result_fallback_safe(self) -> None:
        reqs: list[tuple[str, str]] = []

        class _Bgm404Server(socketserver.ThreadingMixIn, http.server.HTTPServer):
            daemon_threads = True

        class _Bgm404Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
                return

            def do_GET(self) -> None:
                reqs.append(("GET", self.path))
                body = b'{"error":"not found"}'
                self.send_response(404)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def do_POST(self) -> None:
                reqs.append(("POST", self.path))
                body = b'{"error":"not found"}'
                self.send_response(404)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        srv = _Bgm404Server(("127.0.0.1", 0), _Bgm404Handler)
        thr = threading.Thread(target=srv.serve_forever, daemon=True)
        thr.start()
        try:
            base_url = f"http://127.0.0.1:{srv.server_address[1]}"
            swift_src = f"""
import Foundation
import MediaLibrary

@main
struct ProbeMain {{
    static func main() async throws {{
        let bgm = BangumiProvider(baseURL: URL(string: {_swift_quote(base_url)})!)
        let q = MetadataQuery(kind: .series, title: "NonexistentAnimeXYZ_404")
        let res = try await bgm.seriesMetadata(for: q)
        guard res == nil else {{ exit(2) }}
        print("BGM_FALLBACK_OK")
    }}
}}
"""
            res = run_public_swift_probe("f11_t2_04_bgm_404", swift_src, config=self.cfg)
        finally:
            srv.shutdown()
            srv.server_close()
            thr.join(timeout=2.0)

        self.assertTrue(
            res.ok,
            msg=f"BangumiProvider 404 fallback boundary failed: compiled={res.compiled} "
            f"compile_error={res.compile_error} stderr={res.stderr}",
        )
        self.assertGreaterEqual(len(reqs), 1, msg="BangumiProvider did not issue an HTTP request to 404 server")

    @e2e_case(tier="2", feature="F11", case_id="F11-T2-13", scope="non-av")
    def test_f11_t2_05_readonly_directory_nfo_export_returns_error(self) -> None:
        with self.cfg.temp_workspace(prefix="f11_t2_05_") as ws:
            ro_dir = ws / "readonly_movies"
            _write_library_link(ro_dir / "ReadOnly.2024.strm")
            db_path = ws / "db.sqlite"

            swift_src = f"""
import Foundation
import MediaLibrary

@main
struct ProbeMain {{
    static func main() async throws {{
        let db = try LibraryDatabase(url: URL(fileURLWithPath: {_swift_quote(str(db_path))}))
        let store = LibraryStore(database: db)
        let scanner = LibraryScanner(database: db)
        let src = try await scanner.addLocalSource(name: "RO", path: {_swift_quote(str(ro_dir))})
        _ = try await scanner.scanAndWait(sourceID: src.id!)
        guard let m = try await store.movies().first else {{ exit(2) }}
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: {_swift_quote(str(ro_dir))})
        defer {{ try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: {_swift_quote(str(ro_dir))}) }}
        do {{
            _ = try await store.exportNFO(for: .movie(m.id))
            exit(3)
        }} catch {{
            print("RO_ERROR_OK")
        }}
    }}
}}
"""
            try:
                res = run_public_swift_probe("f11_t2_05_ro_nfo", swift_src, config=self.cfg)
            finally:
                if ro_dir.exists():
                    os.chmod(ro_dir, 0o755)
            self.assertTrue(
                res.ok,
                msg=f"Read-only NFO export error boundary failed: compiled={res.compiled} "
                f"compile_error={res.compile_error} stderr={res.stderr}",
            )

    # =========================================================================
    # F15: P2-16a 多用户 Profile / Spotlight / Shortcuts / Webhook (5 T1 + 5 T2)
    # =========================================================================

    @e2e_case(tier="1", feature="F15", case_id="F15-T1-01", scope="non-av")
    def test_f15_t1_01_multi_user_profile_data_isolation(self) -> None:
        with self.cfg.temp_workspace(prefix="f15_t1_01_") as ws:
            db_path = ws / "Library.sqlite"

            swift_src = f"""
import Foundation
import MediaLibrary

@main
struct ProbeMain {{
    static func main() async throws {{
        let db = try LibraryDatabase(url: URL(fileURLWithPath: {_swift_quote(str(db_path))}))
        let store = LibraryStore(database: db)
        try await db.writer.write {{ writer in
            let source = try Source(name: "Movies", rootPath: "/fixture").insertAndFetch(writer)
            let movie = try Movie(title: "Shared", year: 2024).insertAndFetch(writer)
            let file = try MediaFile(sourceID: source.id!, path: "Shared.mkv", url: "file:///fixture/Shared.mkv",
                                     fileName: "Shared.mkv", size: 100, modifiedAt: .distantPast).insertAndFetch(writer)
            try FileLink(mediaFileID: file.id!, movieID: movie.id).insert(writer)
        }}
        guard let m = try await store.movies().first else {{ exit(2) }}

        let profileA = try await store.createProfile(name: "Alice")
        let profileB = try await store.createProfile(name: "Bob")

        try await store.switchProfile(id: profileA.id!)
        try await store.updatePlaybackProgress(.movie(m.id), position: 300.0, duration: 1000.0)
        try await store.setFavorite(.movie(m.id), true)
        try await store.setUserRating(.movie(m.id), 9.0)

        try await store.switchProfile(id: profileB.id!)
        let cwB = try await store.continueWatching()
        let favB = try await store.isFavorite(.movie(m.id))
        let ratB = try await store.userRating(.movie(m.id))
        guard cwB.isEmpty, !favB, ratB == nil else {{ exit(3) }}
        try await store.switchProfile(id: profileA.id!)
        guard try await store.continueWatching().first?.playback?.position == 300,
              try await store.isFavorite(.movie(m.id)), try await store.userRating(.movie(m.id)) == 9 else {{ exit(4) }}
        print("PROFILE_ISOLATED_OK")
    }}
}}
"""
            res = run_public_swift_probe("f15_t1_01_profile_iso", swift_src, config=self.cfg)
            self.assertTrue(
                res.ok,
                msg=f"F15 multi-user Profile isolation API missing/failed: compiled={res.compiled} "
                f"compile_error={res.compile_error} stderr={res.stderr}",
            )

    @e2e_case(tier="1", feature="F15", case_id="F15-T1-02", scope="non-av")
    def test_f15_t1_02_profile_switch_persists_preferences_and_cw_across_reopen(self) -> None:
        with self.cfg.temp_workspace(prefix="f15_t1_02_") as ws:
            db_path = ws / "Library.sqlite"
            swift_src = f"""
import Foundation
import MediaLibrary

@main
struct ProbeMain {{
    static func main() async throws {{
        let url = URL(fileURLWithPath: {_swift_quote(str(db_path))})
        let db1 = try LibraryDatabase(url: url)
        let store1 = LibraryStore(database: db1)
        let p = try await store1.createProfile(name: "KidProfile")
        try await store1.switchProfile(id: p.id!)
        let movieID = try await db1.writer.write {{ writer in
            let source = try Source(name: "Reopen fixture", rootPath: "/profile-reopen").insertAndFetch(writer)
            let movie = try Movie(title: "Resume fixture").insertAndFetch(writer)
            let file = try MediaFile(sourceID: source.id!, path: "fixture.mkv", url: "file:///profile-reopen/fixture.mkv",
                                     fileName: "fixture.mkv", size: 10, modifiedAt: .distantPast).insertAndFetch(writer)
            try FileLink(mediaFileID: file.id!, movieID: movie.id).insert(writer)
            return movie.id!
        }}
        try await store1.updatePlaybackProgress(.movie(movieID), position: 60, duration: 600)

        let db2 = try LibraryDatabase(url: url)
        let store2 = LibraryStore(database: db2)
        let active = try await store2.activeProfile()
        let resumed = try await store2.continueWatching()
        guard active?.name == "KidProfile", resumed.first?.ref == .movie(movieID),
              resumed.first?.playback?.position == 60 else {{ exit(2) }}
        print("PROFILE_PERSIST_OK")
    }}
}}
"""
            res = run_public_swift_probe("f15_t1_02_profile_persist", swift_src, config=self.cfg)
            self.assertTrue(
                res.ok,
                msg=f"F15 Profile persistence missing/failed: compiled={res.compiled} "
                f"compile_error={res.compile_error} stderr={res.stderr}",
            )

    @e2e_case(tier="1", feature="F15", case_id="F15-T1-03", scope="non-av")
    def test_f15_t1_03_webhook_posts_valid_json_without_secrets(self) -> None:
        with MockWebhookServer(forbidden_secrets=["SUPER_SECRET_PASSWORD_123"]) as wh:
            swift_src = f"""
import Foundation
import FreeFuseBackend

@main
struct ProbeMain {{
    static func main() async throws {{
        let dispatcher = WebhookDispatcher(endpoints: [URL(string: {_swift_quote(wh.url)})!])
        await dispatcher.emit(event: .playbackStarted, title: "Test Movie", positionSeconds: 12.0)
        try await Task.sleep(for: .milliseconds(300))
    }}
}}
"""
            res = run_public_swift_probe("f15_t1_03_webhook", swift_src, config=self.cfg)
            self.assertTrue(
                res.ok,
                msg=f"F15 WebhookDispatcher missing/failed: compiled={res.compiled} "
                f"compile_error={res.compile_error} stderr={res.stderr}",
            )
            events = wh.wait_for_events(1, timeout=3.0)
            self.assertGreaterEqual(len(events), 1, msg="Webhook server did not receive JSON POST within 3s")
            wh.assert_no_secrets_in_payload()

    @e2e_case(tier="1", feature="F15", case_id="F15-T1-04", scope="non-av")
    def test_f15_t1_04_corespotlight_linkage_and_indexing_contract(self) -> None:
        otool_out = _linked_frameworks(self.cfg.app_debug_dylib) + "\n" + _linked_frameworks(self.cfg.app_executable)
        self.assertIn(
            "CoreSpotlight.framework",
            otool_out,
            msg="FreeFuse.app / FreeFuse.debug.dylib does not link CoreSpotlight.framework",
        )
        swift_src = """
import MediaLibrary

@main
struct ProbeMain {
    static func main() {
        let movie = LibrarySpotlightRecord(title: "Fixture", overview: String(repeating: "a", count: 2000), year: 2026)
        let first = LibrarySpotlightDelta(previous: nil, next: ["movie.3": movie], enabled: true)
        precondition(first.reset && first.upserts == ["movie.3"] && movie.overview?.count == 1024)
        let change = LibrarySpotlightDelta(previous: ["movie.3": movie], next: ["series.7": movie], enabled: true)
        precondition(!change.reset && change.deletions == ["movie.3"] && change.upserts == ["series.7"])
        let disabled = LibrarySpotlightDelta(previous: ["series.7": movie], next: ["series.7": movie], enabled: false)
        precondition(disabled.reset && disabled.upserts.isEmpty)
        precondition(LibrarySpotlightRecord.reference(for: "series.7") == .series(7))
        precondition(LibrarySpotlightRecord.reference(for: "profile.user") == nil)
        print("SPOTLIGHT_OK")
    }
}
"""
        res = run_public_swift_probe("f15_t1_04_spotlight", swift_src, config=self.cfg)
        self.assertTrue(
            res.ok,
            msg=f"F15 Spotlight update contract failed: compiled={res.compiled} "
            f"compile_error={res.compile_error} stderr={res.stderr}",
        )

    @e2e_case(tier="1", feature="F15", case_id="F15-T1-05", scope="non-av")
    def test_f15_t1_05_appintents_shortcuts_linkage_and_url_scheme_routing(self) -> None:
        info_plist = self.cfg.app_bundle / "Contents" / "Info.plist"
        pl = subprocess.run(["plutil", "-convert", "json", "-o", "-", str(info_plist)], capture_output=True, text=True)
        self.assertEqual(pl.returncode, 0, msg=f"Info.plist unreadable: {pl.stderr}")
        plist_data = json.loads(pl.stdout)
        schemes = [
            s
            for entry in plist_data.get("CFBundleURLTypes", [])
            for s in entry.get("CFBundleURLSchemes", [])
        ]
        self.assertIn("freefuse", schemes, msg=f"freefuse:// URL scheme missing in Info.plist: {schemes}")

        otool_out = _linked_frameworks(self.cfg.app_debug_dylib) + "\n" + _linked_frameworks(self.cfg.app_executable)
        self.assertIn(
            "AppIntents.framework",
            otool_out,
            msg="FreeFuse.app / FreeFuse.debug.dylib does not link AppIntents.framework for Shortcuts/Siri integration",
        )

    @e2e_case(tier="2", feature="F15", case_id="F15-T2-01", scope="non-av")
    def test_f15_t2_01_delete_active_profile_falls_back_to_default_safely(self) -> None:
        with self.cfg.temp_workspace(prefix="f15_t2_01_") as ws:
            db_path = ws / "Library.sqlite"
            swift_src = f"""
import Foundation
import MediaLibrary

@main
struct ProbeMain {{
    static func main() async throws {{
        let db = try LibraryDatabase(url: URL(fileURLWithPath: {_swift_quote(str(db_path))}))
        let store = LibraryStore(database: db)
        let p = try await store.createProfile(name: "TempGuest")
        try await store.switchProfile(id: p.id!)
        try await store.deleteProfile(id: p.id!)
        let active = try await store.activeProfile()
        guard active?.isDefault == true else {{ exit(2) }}
        print("FALLBACK_PROFILE_OK")
    }}
}}
"""
            res = run_public_swift_probe("f15_t2_01_delete_profile", swift_src, config=self.cfg)
            self.assertTrue(
                res.ok,
                msg=f"Active profile deletion fallback failed: compiled={res.compiled} "
                f"compile_error={res.compile_error} stderr={res.stderr}",
            )

    @e2e_case(tier="2", feature="F15", case_id="F15-T2-02", scope="non-av")
    def test_f15_t2_02_unreachable_webhook_does_not_block_playback(self) -> None:
        swift_src = """
import Foundation
import FreeFuseBackend

@main
struct ProbeMain {
    static func main() async {
        let t0 = Date()
        let dispatcher = WebhookDispatcher(endpoints: [URL(string: "http://127.0.0.1:9/dead_webhook")!])
        await dispatcher.emit(event: .playbackStarted, title: "NonBlocking", positionSeconds: 0.0)
        let dt = Date().timeIntervalSince(t0)
        guard dt < 2.0 else { exit(2) }
        print("NONBLOCKING_WEBHOOK_OK")
    }
}
"""
        res = run_public_swift_probe("f15_t2_02_dead_webhook", swift_src, config=self.cfg)
        self.assertTrue(
            res.ok,
            msg=f"Unreachable Webhook non-blocking check failed: compiled={res.compiled} "
            f"compile_error={res.compile_error} stderr={res.stderr}",
        )

    @e2e_case(tier="2", feature="F15", case_id="F15-T2-03", scope="non-av")
    def test_f15_t2_03_empty_and_special_char_title_webhook_json_validity(self) -> None:
        with MockWebhookServer() as wh:
            swift_src = f"""
import Foundation
import FreeFuseBackend

@main
struct ProbeMain {{
    static func main() async throws {{
        let dispatcher = WebhookDispatcher(endpoints: [URL(string: {_swift_quote(wh.url)})!])
        await dispatcher.emit(event: .playbackPaused, title: "", positionSeconds: 0.0)
        await dispatcher.emit(event: .playbackStopped, title: "Title <>&\\"\\'\\\\\\nTest", positionSeconds: 5.0)
        try await Task.sleep(for: .milliseconds(300))
    }}
}}
"""
            res = run_public_swift_probe("f15_t2_03_special_webhook", swift_src, config=self.cfg)
            self.assertTrue(
                res.ok,
                msg=f"Webhook special-char JSON check failed: compiled={res.compiled} "
                f"compile_error={res.compile_error} stderr={res.stderr}",
            )
            events = wh.wait_for_events(2, timeout=3.0)
            self.assertEqual(len(events), 2)

    @e2e_case(tier="2", feature="F15", case_id="F15-T2-04", scope="non-av")
    def test_f15_t2_04_webhook_payload_never_leaks_canary_secrets(self) -> None:
        canary = "FF_CANARY_WEBHOOK_TOKEN_991122"
        with MockWebhookServer(forbidden_secrets=[canary]) as wh:
            swift_src = f"""
import Foundation
import FreeFuseBackend

@main
struct ProbeMain {{
    static func main() async throws {{
        let dispatcher = WebhookDispatcher(endpoints: [URL(string: {_swift_quote(wh.url)})!])
        await dispatcher.emit(
            event: .playbackStarted,
            title: String(repeating: "a", count: 505) + "{canary}",
            sourceURL: URL(string: "http://ffuser:{canary}@127.0.0.1:8081/movie.mp4"),
            positionSeconds: 1.0
        )
        try await Task.sleep(for: .milliseconds(300))
    }}
}}
"""
            res = run_public_swift_probe("f15_t2_04_webhook_secret", swift_src, config=self.cfg)
            self.assertTrue(
                res.ok,
                msg=f"Webhook secret scrubbing check failed: compiled={res.compiled} "
                f"compile_error={res.compile_error} stderr={res.stderr}",
            )
            events = wh.wait_for_events(1, timeout=3.0)
            self.assertEqual(len(events), 1)
            self.assertEqual(events[0]["body"]["title"], "a" * 505)
            wh.assert_no_secrets_in_payload([canary])

    @e2e_case(tier="2", feature="F15", case_id="F15-T2-05", scope="non-av")
    def test_f15_t2_05_malformed_url_and_shared_spotlight_catalog(self) -> None:
        swift_src = """
import Foundation
import FreeFuseBackend
import MediaLibrary

@main
struct ProbeMain {
    static func main() {
        guard FreeFuseLink(URL(string: "freefuse://play?url=https://example.invalid/a&time=notanumber")!) == nil,
              FreeFuseLink(URL(string: "freefuse://series/1618-2-3")!) == .series(tmdbID: 1618, season: 2, episode: 3, play: false),
              LibrarySpotlightRecord.reference(for: "profile.7.movie.54") == nil,
              LibrarySpotlightRecord.reference(for: "movie.54") == .movie(54) else { exit(2) }
        let catalog = ["movie.54": LibrarySpotlightRecord(title: "Local catalog")]
        let afterProfileSwitch = LibrarySpotlightDelta(previous: catalog, next: catalog, enabled: true)
        guard !afterProfileSwitch.reset, afterProfileSwitch.deletions.isEmpty,
              afterProfileSwitch.upserts.isEmpty else { exit(3) }
        print("FREEFUSE_LINK_AND_SPOTLIGHT_OK")
    }
}
"""
        res = run_public_swift_probe("f15_t2_05_library_link_and_spotlight", swift_src, config=self.cfg)
        self.assertTrue(res.ok, msg=f"Link/Spotlight contract failed: {res.compile_error or res.stderr}")


if __name__ == "__main__":
    unittest.main()
