import Foundation

/// A single interactive button parsed from a DVD PCI NAV pack.
public struct DVDButton: Equatable, Sendable {
    public let index: Int
    public let x1: Int
    public let y1: Int
    public let x2: Int
    public let y2: Int
    public let up: Int
    public let down: Int
    public let left: Int
    public let right: Int
    public let command: [UInt8]
    public let colorGroup: Int
    public let autoAction: Bool

    public init(
        index: Int,
        x1: Int,
        y1: Int,
        x2: Int,
        y2: Int,
        up: Int,
        down: Int,
        left: Int,
        right: Int,
        command: [UInt8],
        colorGroup: Int = 0,
        autoAction: Bool = false
    ) {
        self.index = index
        self.x1 = x1
        self.y1 = y1
        self.x2 = x2
        self.y2 = y2
        self.up = up
        self.down = down
        self.left = left
        self.right = right
        self.command = command
        self.colorGroup = colorGroup
        self.autoAction = autoAction
    }
}

/// DVD PCI `btn_coli` entry storing selection and action color/contrast words.
public struct DVDHighlightColorEntry: Equatable, Sendable {
    public let selectColor: UInt32
    public let actionColor: UInt32

    public init(selectColor: UInt32, actionColor: UInt32) {
        self.selectColor = selectColor
        self.actionColor = actionColor
    }
}

/// Timed PCI button set parsed from a VOBU's PCI NAV pack (90 kHz PTM timestamps).
public struct DVDNavButtonSet: Equatable, Sendable {
    public let vobuStartPTM90kHz: UInt32
    public let vobuEndPTM90kHz: UInt32
    public let hliStartPTM90kHz: UInt32
    public let hliEndPTM90kHz: UInt32
    public let buttonSelectEndPTM90kHz: UInt32
    public let forcedSelectedButton: Int
    public let forcedActivatedButton: Int
    public let highlightColorTable: [DVDHighlightColorEntry]
    public let buttons: [DVDButton]

    public init(
        vobuStartPTM90kHz: UInt32,
        vobuEndPTM90kHz: UInt32,
        hliStartPTM90kHz: UInt32,
        hliEndPTM90kHz: UInt32,
        buttonSelectEndPTM90kHz: UInt32 = 0,
        forcedSelectedButton: Int,
        forcedActivatedButton: Int = 0,
        highlightColorTable: [DVDHighlightColorEntry] = [],
        buttons: [DVDButton]
    ) {
        self.vobuStartPTM90kHz = vobuStartPTM90kHz
        self.vobuEndPTM90kHz = vobuEndPTM90kHz
        self.hliStartPTM90kHz = hliStartPTM90kHz
        self.hliEndPTM90kHz = hliEndPTM90kHz
        self.buttonSelectEndPTM90kHz = buttonSelectEndPTM90kHz
        self.forcedSelectedButton = forcedSelectedButton
        self.forcedActivatedButton = forcedActivatedButton
        self.highlightColorTable = highlightColorTable
        self.buttons = buttons
    }

    public var effectiveStartPTM90kHz: UInt32 {
        hliStartPTM90kHz > 0 ? hliStartPTM90kHz : vobuStartPTM90kHz
    }

    public var effectiveEndPTM90kHz: UInt32 {
        if hliEndPTM90kHz > effectiveStartPTM90kHz && hliEndPTM90kHz != UInt32.max {
            return hliEndPTM90kHz
        }
        return vobuEndPTM90kHz
    }
}

/// Parses MPEG-2 Program Stream PCI NAV packets (`0x000001BF` private_stream_2, substream ID `0x00`).
public enum DVDNavPackParser {
    /// Scans `data` for the first valid PCI NAV packet and returns its parsed buttons.
    public static func parse(packet data: Data) -> [DVDButton] {
        let bytes = [UInt8](data)
        return parseAll(bytes: bytes).first?.buttons ?? []
    }

    /// Scans `data` for all PCI NAV packets and returns the first non-empty button set found.
    public static func parseFirstButtonSet(in data: Data) -> [DVDButton] {
        let bytes = [UInt8](data)
        return parseAll(bytes: bytes).first?.buttons ?? []
    }

    /// Scans `data` for all timed PCI NAV button sets (deduplicating consecutive identical sets).
    public static func parseButtonSets(in data: Data) -> [DVDNavButtonSet] {
        let bytes = [UInt8](data)
        return parseAll(bytes: bytes)
    }

    private static func readU32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        (UInt32(bytes[offset]) << 24)
            | (UInt32(bytes[offset + 1]) << 16)
            | (UInt32(bytes[offset + 2]) << 8)
            | UInt32(bytes[offset + 3])
    }

    private static func parseAll(bytes: [UInt8]) -> [DVDNavButtonSet] {
        guard bytes.count >= 0x8E + 7 else { return [] }
        var result: [DVDNavButtonSet] = []
        var i = 0
        while i + 7 < bytes.count {
            if bytes[i] == 0x00 && bytes[i + 1] == 0x00 && bytes[i + 2] == 0x01 && bytes[i + 3] == 0xBF {
                let pesLen = (Int(bytes[i + 4]) << 8) | Int(bytes[i + 5])
                let substreamID = bytes[i + 6]
                let pciStart = i + 7
                let pesEnd = min(bytes.count, i + 6 + pesLen)
                let pciEnd = min(pesEnd, pciStart + 980)
                if substreamID == 0x00, pesLen >= 1 + 0x8E, pciStart + 0x8E <= pciEnd {
                    if let set = parsePCI(bytes: bytes, pciStart: pciStart, pciEnd: pciEnd) {
                        if let last = result.last,
                           last.buttons == set.buttons &&
                           last.forcedSelectedButton == set.forcedSelectedButton &&
                           last.hliStartPTM90kHz == set.hliStartPTM90kHz {
                            // Extend the active VOBU end window for identical consecutive highlight info.
                            result[result.count - 1] = DVDNavButtonSet(
                                vobuStartPTM90kHz: last.vobuStartPTM90kHz,
                                vobuEndPTM90kHz: max(last.vobuEndPTM90kHz, set.vobuEndPTM90kHz),
                                hliStartPTM90kHz: last.hliStartPTM90kHz,
                                hliEndPTM90kHz: max(last.hliEndPTM90kHz, set.hliEndPTM90kHz),
                                buttonSelectEndPTM90kHz: max(last.buttonSelectEndPTM90kHz, set.buttonSelectEndPTM90kHz),
                                forcedSelectedButton: last.forcedSelectedButton,
                                forcedActivatedButton: last.forcedActivatedButton != 0 ? last.forcedActivatedButton : set.forcedActivatedButton,
                                highlightColorTable: last.highlightColorTable,
                                buttons: last.buttons
                            )
                        } else {
                            result.append(set)
                        }
                    }
                }
                i += max(4, pesLen > 0 ? 6 + pesLen : 4)
            } else {
                i += 1
            }
        }
        return result
    }

    private static func parsePCI(bytes: [UInt8], pciStart: Int, pciEnd: Int) -> DVDNavButtonSet? {
        // pci_gi: vobu_s_ptm at +0x0C, vobu_e_ptm at +0x10.
        let vobuStart = (pciStart + 0x14 <= pciEnd) ? readU32(bytes, at: pciStart + 0x0C) : 0
        let vobuEnd = (pciStart + 0x14 <= pciEnd) ? readU32(bytes, at: pciStart + 0x10) : 0

        // hli_gi starts at pciStart + 0x60 (96).
        let hliStart = pciStart + 0x60
        guard hliStart + 46 <= pciEnd else { return nil }

        let hliSS = (Int(bytes[hliStart]) << 8) | Int(bytes[hliStart + 1])
        let hliStartPTM = readU32(bytes, at: hliStart + 2)
        let hliEndPTM = readU32(bytes, at: hliStart + 6)
        let btnSelectEndPTM = readU32(bytes, at: hliStart + 10)
        // btn_ns is at hliStart + 17 (6-bit button count, 0..36).
        let rawBtnCount = Int(bytes[hliStart + 17] & 0x3F)
        let btnCount = min(rawBtnCount, 36)
        let forcedSelected = Int(bytes[hliStart + 20] & 0x3F)
        let forcedActivated = Int(bytes[hliStart + 21] & 0x3F)
        guard btnCount > 0, (hliSS & 0x03) != 0 else { return nil }

        // btn_coli[3] starts at hliStart + 22 (3 groups x 8 bytes = 24 bytes).
        var colorTable: [DVDHighlightColorEntry] = []
        colorTable.reserveCapacity(3)
        for g in 0..<3 {
            let cOff = hliStart + 22 + g * 8
            colorTable.append(DVDHighlightColorEntry(
                selectColor: readU32(bytes, at: cOff),
                actionColor: readU32(bytes, at: cOff + 4)
            ))
        }

        // btnit[36] starts after hli_gi (22 bytes) + btn_coli (24 bytes) = +46 bytes from hliStart (0x8E from pciStart).
        let btnitStart = hliStart + 46
        var buttons: [DVDButton] = []
        buttons.reserveCapacity(btnCount)

        for idx in 0..<btnCount {
            let off = btnitStart + idx * 18
            guard off + 18 <= pciEnd else { break }

            let b0 = Int(bytes[off])
            let b1 = Int(bytes[off + 1])
            let b2 = Int(bytes[off + 2])
            let b3 = Int(bytes[off + 3])
            let b4 = Int(bytes[off + 4])
            let b5 = Int(bytes[off + 5])

            let colorGroup = (b0 >> 6) & 0x03
            let autoAction = ((b3 >> 6) & 0x03) != 0
            let x1 = ((b0 & 0x3F) << 4) | (b1 >> 4)
            let x2 = ((b1 & 0x03) << 8) | b2
            let y1 = ((b3 & 0x3F) << 4) | (b4 >> 4)
            let y2 = ((b4 & 0x03) << 8) | b5

            let up = Int(bytes[off + 6] & 0x3F)
            let down = Int(bytes[off + 7] & 0x3F)
            let left = Int(bytes[off + 8] & 0x3F)
            let right = Int(bytes[off + 9] & 0x3F)
            let cmd = Array(bytes[(off + 10)..<(off + 18)])

            buttons.append(DVDButton(
                index: idx + 1,
                x1: x1,
                y1: y1,
                x2: x2,
                y2: y2,
                up: up,
                down: down,
                left: left,
                right: right,
                command: cmd,
                colorGroup: colorGroup,
                autoAction: autoAction
            ))
        }
        guard !buttons.isEmpty else { return nil }
        return DVDNavButtonSet(
            vobuStartPTM90kHz: vobuStart,
            vobuEndPTM90kHz: vobuEnd,
            hliStartPTM90kHz: hliStartPTM,
            hliEndPTM90kHz: hliEndPTM,
            buttonSelectEndPTM90kHz: btnSelectEndPTM,
            forcedSelectedButton: forcedSelected,
            forcedActivatedButton: forcedActivated,
            highlightColorTable: colorTable,
            buttons: buttons
        )
    }
}

// MARK: - DVD IFO Parser (VMGI TT_SRPT, VTS_PTT_SRPT, VTS_PGCI)

/// Entry from `VIDEO_TS.IFO` `TT_SRPT` mapping a global Title Number (1..99) to a VTS and VTS Title.
public struct DVDTitleEntry: Equatable, Sendable {
    public let titleNumber: Int
    public let vtsn: Int
    public let vtsTitleNumber: Int
    public let pttCount: Int
    public let angles: Int
}

/// Entry from `VTS_xx_0.IFO` `VTS_PTT_SRPT` mapping a Chapter (PTT) to a `(PGCN, PGN)` pair.
public struct DVDPTTEntry: Equatable, Sendable {
    public let chapter: Int
    public let pgcn: Int
    public let pgn: Int
}

/// Inclusive 2048-byte sector range for a single DVD PGC cell.
public struct DVDCellSectorRange: Equatable, Sendable {
    public let firstSector: UInt32
    public let lastSector: UInt32
    public let cellCommandNumber: Int

    public init(firstSector: UInt32, lastSector: UInt32, cellCommandNumber: Int = 0) {
        self.firstSector = firstSector
        self.lastSector = lastSector
        self.cellCommandNumber = cellCommandNumber
    }
}

/// Parsed Program Chain from `VTS_xx_0.IFO` `VTS_PGCI`.
public struct DVDPGCInfo: Equatable, Sendable {
    public let pgcn: Int
    public let entryTitleNumber: Int
    public let isEntryPGC: Bool
    public let programMap: [Int]
    public let cells: [DVDCellSectorRange]
    public let preCommands: [[UInt8]]
    public let postCommands: [[UInt8]]
    public let cellCommands: [[UInt8]]
    public let clut: [UInt32]

    public init(
        pgcn: Int,
        entryTitleNumber: Int,
        isEntryPGC: Bool,
        programMap: [Int],
        cells: [DVDCellSectorRange],
        preCommands: [[UInt8]],
        postCommands: [[UInt8]],
        cellCommands: [[UInt8]],
        clut: [UInt32] = []
    ) {
        self.pgcn = pgcn
        self.entryTitleNumber = entryTitleNumber
        self.isEntryPGC = isEntryPGC
        self.programMap = programMap
        self.cells = cells
        self.preCommands = preCommands
        self.postCommands = postCommands
        self.cellCommands = cellCommands
        self.clut = clut
    }
}

/// Parsed tables from `VTS_xx_0.IFO`.
public struct DVDVTSIFO: Equatable, Sendable {
    public let vtsn: Int
    public let pttSRPT: [Int: [DVDPTTEntry]]
    public let pgcs: [Int: DVDPGCInfo]
    public let menuPGCs: [Int: DVDPGCInfo]

    public init(
        vtsn: Int,
        pttSRPT: [Int: [DVDPTTEntry]],
        pgcs: [Int: DVDPGCInfo],
        menuPGCs: [Int: DVDPGCInfo] = [:]
    ) {
        self.vtsn = vtsn
        self.pttSRPT = pttSRPT
        self.pgcs = pgcs
        self.menuPGCs = menuPGCs
    }
}

/// Bounds-checked parser for `VIDEO_TS.IFO` (`TT_SRPT`) and `VTS_xx_0.IFO` (`VTS_PTT_SRPT` + `VTS_PGCI`).
public enum DVDIFOParser {
    private static func u8(_ bytes: [UInt8], _ offset: Int) -> UInt8? {
        guard offset >= 0, offset < bytes.count else { return nil }
        return bytes[offset]
    }

    private static func u16(_ bytes: [UInt8], _ offset: Int) -> Int? {
        guard offset >= 0, offset + 1 < bytes.count else { return nil }
        return (Int(bytes[offset]) << 8) | Int(bytes[offset + 1])
    }

    private static func u32(_ bytes: [UInt8], _ offset: Int) -> Int? {
        guard offset >= 0, offset + 3 < bytes.count else { return nil }
        return (Int(bytes[offset]) << 24)
            | (Int(bytes[offset + 1]) << 16)
            | (Int(bytes[offset + 2]) << 8)
            | Int(bytes[offset + 3])
    }

    /// Parses `VIDEO_TS.IFO` `TT_SRPT` (sector pointer at `0xC4`).
    public static func parseVMGI(_ data: Data) -> [DVDTitleEntry] {
        guard data.count >= 0xC8, data.count <= 16 << 20 else { return [] }
        let bytes = [UInt8](data)
        guard String(bytes: bytes.prefix(12), encoding: .ascii) == "DVDVIDEO-VMG" else { return [] }
        guard let sector = u32(bytes, 0xC4), sector > 0 else { return [] }
        let table = sector * 2048
        guard table >= 2048, table + 8 <= bytes.count else { return [] }
        guard let count = u16(bytes, table), let lastByte = u32(bytes, table + 4), count > 0, count <= 99 else {
            return []
        }
        let limit = min(bytes.count, table + lastByte + 1)
        var entries: [DVDTitleEntry] = []
        entries.reserveCapacity(count)
        for i in 0..<count {
            let off = table + 8 + i * 12
            guard off + 12 <= limit else { break }
            let angles = Int(bytes[off + 1])
            let pttCount = (Int(bytes[off + 2]) << 8) | Int(bytes[off + 3])
            let vtsn = Int(bytes[off + 6])
            let vtsTTN = Int(bytes[off + 7])
            guard vtsn > 0, vtsTTN > 0 else { continue }
            entries.append(DVDTitleEntry(
                titleNumber: i + 1,
                vtsn: vtsn,
                vtsTitleNumber: vtsTTN,
                pttCount: pttCount,
                angles: angles
            ))
        }
        return entries
    }

    /// Parses `VIDEO_TS.IFO` `VMGM_PGCI_UT` (sector pointer at `0xC8`) for VMGM menu PGCs.
    public static func parseVMGMMenuPGCs(_ data: Data) -> [Int: DVDPGCInfo] {
        guard data.count >= 0xCC, data.count <= 16 << 20 else { return [:] }
        let bytes = [UInt8](data)
        guard String(bytes: bytes.prefix(12), encoding: .ascii) == "DVDVIDEO-VMG" else { return [:] }
        return parsePGCIUT(bytes, sectorOffset: 0xC8)
    }

    /// Parses `VTS_xx_0.IFO` `VTS_PTT_SRPT` (at `0xC8`), `VTS_PGCI` (at `0xCC`), and `VTSM_PGCI_UT` (at `0xD0`).
    public static func parseVTSI(_ data: Data, vtsn: Int) -> DVDVTSIFO? {
        guard data.count >= 0xD0, data.count <= 16 << 20 else { return nil }
        let bytes = [UInt8](data)
        guard String(bytes: bytes.prefix(12), encoding: .ascii) == "DVDVIDEO-VTS" else { return nil }

        let pttSRPT = parseVTSPttSRPT(bytes)
        let pgcs = parseVTSPGCI(bytes)
        let menuPGCs = bytes.count >= 0xD4 ? parsePGCIUT(bytes, sectorOffset: 0xD0) : [:]
        if pttSRPT.isEmpty && pgcs.isEmpty && menuPGCs.isEmpty { return nil }
        return DVDVTSIFO(vtsn: vtsn, pttSRPT: pttSRPT, pgcs: pgcs, menuPGCs: menuPGCs)
    }

    private static func parseVTSPttSRPT(_ bytes: [UInt8]) -> [Int: [DVDPTTEntry]] {
        guard let sector = u32(bytes, 0xC8), sector > 0 else { return [:] }
        let table = sector * 2048
        guard table >= 2048, table + 8 <= bytes.count else { return [:] }
        guard let nrOfSrpts = u16(bytes, table), let lastByte = u32(bytes, table + 4),
              nrOfSrpts > 0, nrOfSrpts <= 99 else { return [:] }
        let tableEnd = min(bytes.count, table + lastByte + 1)
        var offsets: [Int] = []
        offsets.reserveCapacity(nrOfSrpts)
        for i in 0..<nrOfSrpts {
            guard let rel = u32(bytes, table + 8 + i * 4) else { return [:] }
            offsets.append(table + rel)
        }
        var result: [Int: [DVDPTTEntry]] = [:]
        for i in 0..<nrOfSrpts {
            let start = offsets[i]
            let end = (i + 1 < nrOfSrpts) ? min(tableEnd, offsets[i + 1]) : tableEnd
            guard start >= table + 8 + nrOfSrpts * 4, start < end else { continue }
            var chapters: [DVDPTTEntry] = []
            var pos = start
            var chapIdx = 1
            while pos + 4 <= end {
                guard let pgcn = u16(bytes, pos), let pgn = u16(bytes, pos + 2) else { break }
                if pgcn > 0 && pgn > 0 {
                    chapters.append(DVDPTTEntry(chapter: chapIdx, pgcn: pgcn, pgn: pgn))
                }
                chapIdx += 1
                pos += 4
            }
            if !chapters.isEmpty {
                result[i + 1] = chapters
            }
        }
        return result
    }

    private static func parseVTSPGCI(_ bytes: [UInt8]) -> [Int: DVDPGCInfo] {
        guard let sector = u32(bytes, 0xCC), sector > 0 else { return [:] }
        return parsePGCIT(bytes, table: sector * 2048)
    }

    private static func parsePGCIUT(_ bytes: [UInt8], sectorOffset: Int) -> [Int: DVDPGCInfo] {
        guard let sector = u32(bytes, sectorOffset), sector > 0 else { return [:] }
        let table = sector * 2048
        guard table >= 2048, table + 8 <= bytes.count else { return [:] }
        guard let nrOfLUs = u16(bytes, table), let lastByte = u32(bytes, table + 4),
              nrOfLUs > 0, nrOfLUs <= 99 else { return [:] }
        let limit = min(bytes.count, table + lastByte + 1)
        for i in 0..<nrOfLUs {
            let luOff = table + 8 + i * 8
            guard luOff + 8 <= limit else { break }
            guard let rel = u32(bytes, luOff + 4), rel >= 8 + nrOfLUs * 8 else { continue }
            let pgcitTable = table + rel
            let parsed = parsePGCIT(bytes, table: pgcitTable)
            if !parsed.isEmpty {
                return parsed
            }
        }
        return [:]
    }

    private static func parsePGCIT(_ bytes: [UInt8], table: Int) -> [Int: DVDPGCInfo] {
        guard table >= 2048, table + 8 <= bytes.count else { return [:] }
        guard let count = u16(bytes, table), let lastByte = u32(bytes, table + 4),
              count > 0, count <= 4096 else { return [:] }
        let limit = min(bytes.count, table + lastByte + 1)
        var result: [Int: DVDPGCInfo] = [:]

        for i in 0..<count {
            let srpOff = table + 8 + i * 8
            guard srpOff + 8 <= limit else { break }
            let entryID = bytes[srpOff]
            guard let pgcRel = u32(bytes, srpOff + 4) else { continue }
            let pgc = table + pgcRel
            guard pgc >= table + 8 + count * 8, pgc + 236 <= limit else { continue }

            let nrOfPrograms = Int(bytes[pgc + 2])
            let nrOfCells = Int(bytes[pgc + 3])

            // Command table at pgc + u16(pgc + 228)
            var preCommands: [[UInt8]] = []
            var postCommands: [[UInt8]] = []
            var cellCommands: [[UInt8]] = []
            if let cmdRel = u16(bytes, pgc + 228), cmdRel > 0 {
                let cmdTbl = pgc + cmdRel
                if cmdTbl + 8 <= limit,
                   let nrPre = u16(bytes, cmdTbl),
                   let nrPost = u16(bytes, cmdTbl + 2),
                   let nrCell = u16(bytes, cmdTbl + 4) {
                    var cursor = cmdTbl + 8
                    func readCmds(_ n: Int) -> [[UInt8]] {
                        var list: [[UInt8]] = []
                        let bounded = min(n, 256)
                        for _ in 0..<bounded {
                            guard cursor + 8 <= limit else { break }
                            list.append(Array(bytes[cursor..<(cursor + 8)]))
                            cursor += 8
                        }
                        return list
                    }
                    preCommands = readCmds(nrPre)
                    postCommands = readCmds(nrPost)
                    cellCommands = readCmds(nrCell)
                }
            }

            // Program map at pgc + u16(pgc + 230)
            var programMap: [Int] = []
            if nrOfPrograms > 0, let mapRel = u16(bytes, pgc + 230), mapRel > 0 {
                let mapStart = pgc + mapRel
                if mapStart + nrOfPrograms <= limit {
                    programMap = (0..<nrOfPrograms).map { Int(bytes[mapStart + $0]) }
                }
            }

            // PGC CLUT at pgc + 164 (16 entries x 4 bytes: 0x00, Y, Cr, Cb)
            var clut: [UInt32] = []
            if pgc + 164 + 64 <= limit {
                var entries: [UInt32] = []
                entries.reserveCapacity(16)
                var hasNonZero = false
                for idx in 0..<16 {
                    let off = pgc + 164 + idx * 4
                    let val = (UInt32(bytes[off]) << 24)
                        | (UInt32(bytes[off + 1]) << 16)
                        | (UInt32(bytes[off + 2]) << 8)
                        | UInt32(bytes[off + 3])
                    if val != 0 { hasNonZero = true }
                    entries.append(val)
                }
                if hasNonZero {
                    clut = entries
                }
            }

            // Cell playback table at pgc + u16(pgc + 232) (24 bytes per cell)
            var cells: [DVDCellSectorRange] = []
            if nrOfCells > 0, let cellRel = u16(bytes, pgc + 232), cellRel > 0 {
                let cellBase = pgc + cellRel
                if cellBase + nrOfCells * 24 <= limit {
                    cells.reserveCapacity(nrOfCells)
                    for c in 0..<nrOfCells {
                        let entry = cellBase + c * 24
                        guard let first = u32(bytes, entry + 8), let last = u32(bytes, entry + 20),
                              first >= 0, last >= first else { continue }
                        let cellCmdNr = Int(bytes[entry + 2])
                        cells.append(DVDCellSectorRange(
                            firstSector: UInt32(first),
                            lastSector: UInt32(last),
                            cellCommandNumber: cellCmdNr
                        ))
                    }
                }
            }

            let pgcn = i + 1
            result[pgcn] = DVDPGCInfo(
                pgcn: pgcn,
                entryTitleNumber: Int(entryID & 0x7F),
                isEntryPGC: (entryID & 0x80) != 0,
                programMap: programMap,
                cells: cells,
                preCommands: preCommands,
                postCommands: postCommands,
                cellCommands: cellCommands,
                clut: clut
            )
        }
        return result
    }
}

/// High-level navigation action produced by executing a DVD VM instruction.
public enum DVDVMAction: Equatable, Sendable {
    case none
    case jumpTitle(Int)
    case jumpVTSTitle(vts: Int, title: Int)
    case jumpMenu(domain: Int, id: Int)
    case linkPGCN(Int)
    case linkChapter(Int)
    case setStreams(audio: Int?, subtitle: Int?)
    case resume
}

/// Pure-Swift DVD Virtual Machine interpreter (16 GPRMs + 24 SPRMs), aligned with `libdvdnav/src/vm/decoder.c`.
public final class DVDVMInterpreter: @unchecked Sendable {
    private let lock = NSLock()
    public private(set) var gprms: [UInt16] = [UInt16](repeating: 0, count: 16)
    public private(set) var sprms: [UInt16] = {
        var s = [UInt16](repeating: 0, count: 24)
        s[0] = 0x7A68 // "zh" menu language code
        s[1] = 15     // audio stream (none/default)
        s[2] = 62     // subpicture stream (off)
        s[8] = 1024   // highlighted button (1 << 10)
        return s
    }()

    public init() {}

    public func setGPRM(_ index: Int, value: UInt16) {
        guard (0..<16).contains(index) else { return }
        lock.lock()
        gprms[index] = value
        lock.unlock()
    }

    public func gprm(_ index: Int) -> UInt16 {
        guard (0..<16).contains(index) else { return 0 }
        lock.lock()
        defer { lock.unlock() }
        return gprms[index]
    }

    public func setSPRM(_ index: Int, value: UInt16) {
        guard (0..<24).contains(index) else { return }
        lock.lock()
        sprms[index] = value
        lock.unlock()
    }

    public func sprm(_ index: Int) -> UInt16 {
        guard (0..<24).contains(index) else { return 0 }
        lock.lock()
        defer { lock.unlock() }
        return sprms[index]
    }

    /// Executes a single 8-byte DVD VM command per DVD-Video spec (`libdvdnav decoder.c`).
    @discardableResult
    public func execute(_ command: [UInt8]) -> DVDVMAction {
        guard command.count == 8 else { return .none }
        lock.lock()
        defer { lock.unlock() }
        return executeLocked(command)
    }

    private func executeLocked(_ command: [UInt8]) -> DVDVMAction {
        let opType = (command[0] >> 5) & 0x07
        let direct = (command[0] & 0x10) != 0
        let cmpDirect = (command[1] & 0x80) != 0
        let cmpOp = (command[1] >> 4) & 0x07

        switch opType {
        case 0:
            // Special: NOP (0), Goto (1), Break (2), SetTmpPML (3).
            // Condition: eval_if_version_1 -> reg(cmd[3]) vs (cmpDirect ? cmd[4..5] : reg(cmd[5])).
            guard evalIfVersion1(cmpOp: cmpOp, cmpDirect: cmpDirect, command: command) else {
                return .none
            }
            let subOp = command[1] & 0x0F
            if subOp == 3 {
                // SetTmpPML: parental level in command[6] & 0x0F
                sprms[13] = UInt16(command[6] & 0x0F)
            }
            return .none

        case 1:
            // Link (direct == false) / Jump or Call (direct == true).
            let subOp = command[1] & 0x0F
            if direct {
                // Jump / Call: eval_if_version_2 -> reg(cmd[6]) vs reg(cmd[7]).
                guard evalIfVersion2(cmpOp: cmpOp, command: command) else {
                    return .none
                }
            } else {
                // Link: eval_if_version_1 -> reg(cmd[3]) vs (cmpDirect ? cmd[4..5] : reg(cmd[5])).
                guard evalIfVersion1(cmpOp: cmpOp, cmpDirect: cmpDirect, command: command) else {
                    return .none
                }
            }
            return executeLinkJumpCall(subOp: subOp, isJumpOrCall: direct, command: command)

        case 2:
            // SetSystem: SetSTN (1), SetNVTMR (2), SetGPRMMD (3), SetAMXMD (4), SetHL_BTN (6).
            // Opcode is in command[0] & 0x0F; condition is eval_if_version_2 (cmd[6] vs cmd[7]).
            guard evalIfVersion2(cmpOp: cmpOp, command: command) else {
                return .none
            }
            let setSysOp = command[0] & 0x0F
            let action = executeSetSystem(subOp: setSysOp, isImmediate: direct, command: command)
            if (command[1] & 0x0F) == 1 {
                let linkAction = executeLinkSIns(command: command)
                if linkAction != .none { return linkAction }
            }
            return action

        case 3:
            // Set GPRM: setOp = cmd[0] & 0x0F, dst = cmd[3] & 0x0F, rhs = direct ? cmd[4..5] : reg(cmd[5]).
            // Condition: eval_if_version_3 -> reg(cmd[2]) vs (cmpDirect ? cmd[6..7] : reg(cmd[7])).
            guard evalIfVersion3(cmpOp: cmpOp, cmpDirect: cmpDirect, command: command) else {
                return .none
            }
            let dstIdx = Int(command[3] & 0x0F)
            let rhs: UInt16 = direct
                ? ((UInt16(command[4]) << 8) | UInt16(command[5]))
                : readRegister(code: command[5])
            executeSetGPRM(setOp: command[0] & 0x0F, dstIdx: dstIdx, isImmediate: direct, srcCode: command[5], rhs: rhs)
            return .none

        case 4:
            // Set GPRM + LinkSIns (unconditional): dst = cmd[1] & 0x0F, rhs = direct ? cmd[2..3] : reg(cmd[3]).
            let dstIdx = Int(command[1] & 0x0F)
            let rhs: UInt16 = direct
                ? ((UInt16(command[2]) << 8) | UInt16(command[3]))
                : readRegister(code: command[3])
            executeSetGPRM(setOp: command[0] & 0x0F, dstIdx: dstIdx, isImmediate: direct, srcCode: command[3], rhs: rhs)
            return executeLinkSIns(command: command)

        case 5:
            // Compare + Set GPRM + LinkSIns: eval_if_version_4 -> if true, Set + LinkSIns.
            let dstIdx = Int(command[1] & 0x0F)
            guard evalIfVersion4(cmpOp: cmpOp, cmpDirect: cmpDirect, dstIdx: dstIdx, command: command) else {
                return .none
            }
            let rhs: UInt16 = direct
                ? ((UInt16(command[2]) << 8) | UInt16(command[3]))
                : readRegister(code: command[3])
            executeSetGPRM(setOp: command[0] & 0x0F, dstIdx: dstIdx, isImmediate: direct, srcCode: command[3], rhs: rhs)
            return executeLinkSIns(command: command)

        case 6:
            // Set GPRM, then Compare + LinkSIns: Set unconditionally, then eval_if_version_4 -> LinkSIns.
            let dstIdx = Int(command[1] & 0x0F)
            let rhs: UInt16 = direct
                ? ((UInt16(command[2]) << 8) | UInt16(command[3]))
                : readRegister(code: command[3])
            executeSetGPRM(setOp: command[0] & 0x0F, dstIdx: dstIdx, isImmediate: direct, srcCode: command[3], rhs: rhs)
            guard evalIfVersion4(cmpOp: cmpOp, cmpDirect: cmpDirect, dstIdx: dstIdx, command: command) else {
                return .none
            }
            return executeLinkSIns(command: command)

        case 7:
            // Set GPRM, then Compare(GPRM[dst], val) + LinkSIns: eval_if_version_5.
            let dstIdx = Int(command[1] & 0x0F)
            let rhs: UInt16 = direct
                ? ((UInt16(command[2]) << 8) | UInt16(command[3]))
                : readRegister(code: command[3])
            executeSetGPRM(setOp: command[0] & 0x0F, dstIdx: dstIdx, isImmediate: direct, srcCode: command[3], rhs: rhs)
            guard evalIfVersion5(cmpOp: cmpOp, cmpDirect: cmpDirect, dstIdx: dstIdx, command: command) else {
                return .none
            }
            return executeLinkSIns(command: command)

        default:
            return .none
        }
    }

    /// Executes a sequence of 8-byte commands, supporting Goto/Break and stopping on Jump/Link/Resume.
    @discardableResult
    public func executeProgram(_ commands: [[UInt8]]) -> DVDVMAction {
        lock.lock()
        defer { lock.unlock() }
        var lastAction: DVDVMAction = .none
        var pc = 0
        var steps = 0
        while pc < commands.count && steps < 256 {
            steps += 1
            let cmd = commands[pc]
            guard cmd.count == 8 else { pc += 1; continue }
            let opType = (cmd[0] >> 5) & 0x07
            if opType == 0 {
                let cmpDirect = (cmd[1] & 0x80) != 0
                let cmpOp = (cmd[1] >> 4) & 0x07
                if evalIfVersion1(cmpOp: cmpOp, cmpDirect: cmpDirect, command: cmd) {
                    let subOp = cmd[1] & 0x0F
                    if subOp == 1 || subOp == 3 {
                        if subOp == 3 {
                            sprms[13] = UInt16(cmd[6] & 0x0F)
                        }
                        let target = Int(cmd[7])
                        if target >= 1 && target <= commands.count {
                            pc = target - 1
                            continue
                        }
                    } else if subOp == 2 {
                        break
                    }
                }
                pc += 1
                continue
            }
            let action = executeLocked(cmd)
            if action != .none {
                lastAction = action
                switch action {
                case .jumpTitle, .jumpVTSTitle, .jumpMenu, .linkPGCN, .linkChapter, .resume:
                    return action
                case .setStreams, .none:
                    break
                }
            }
            pc += 1
        }
        return lastAction
    }

    private func readRegister(code: UInt8) -> UInt16 {
        if (code & 0x80) != 0 {
            let idx = Int(code & 0x1F)
            return idx < sprms.count ? sprms[idx] : 0
        } else {
            let idx = Int(code & 0x0F)
            return gprms[idx]
        }
    }

    private func compare(_ cmpOp: UInt8, lhs: UInt16, rhs: UInt16) -> Bool {
        switch cmpOp {
        case 0: return true
        case 1: return (lhs & rhs) != 0
        case 2: return lhs == rhs
        case 3: return lhs != rhs
        case 4: return lhs >= rhs
        case 5: return lhs > rhs
        case 6: return lhs <= rhs
        case 7: return lhs < rhs
        default: return false
        }
    }

    /// `libdvdnav eval_if_version_1`: opType 0 (Special) and opType 1 direct=0 (Link).
    private func evalIfVersion1(cmpOp: UInt8, cmpDirect: Bool, command: [UInt8]) -> Bool {
        guard cmpOp != 0 else { return true }
        let lhs = readRegister(code: command[3])
        let rhs: UInt16 = cmpDirect
            ? ((UInt16(command[4]) << 8) | UInt16(command[5]))
            : readRegister(code: command[5])
        return compare(cmpOp, lhs: lhs, rhs: rhs)
    }

    /// `libdvdnav eval_if_version_2`: opType 1 direct=1 (Jump/Call) and opType 2 (SetSystem).
    private func evalIfVersion2(cmpOp: UInt8, command: [UInt8]) -> Bool {
        guard cmpOp != 0 else { return true }
        let lhs = readRegister(code: command[6])
        let rhs = readRegister(code: command[7])
        return compare(cmpOp, lhs: lhs, rhs: rhs)
    }

    /// `libdvdnav eval_if_version_3`: opType 3 (SetGPRM).
    private func evalIfVersion3(cmpOp: UInt8, cmpDirect: Bool, command: [UInt8]) -> Bool {
        guard cmpOp != 0 else { return true }
        let lhs = readRegister(code: command[2])
        let rhs: UInt16 = cmpDirect
            ? ((UInt16(command[6]) << 8) | UInt16(command[7]))
            : readRegister(code: command[7])
        return compare(cmpOp, lhs: lhs, rhs: rhs)
    }

    /// `libdvdnav eval_if_version_4`: opType 5/6 (Compare + Set + LinkSIns).
    private func evalIfVersion4(cmpOp: UInt8, cmpDirect: Bool, dstIdx: Int, command: [UInt8]) -> Bool {
        guard cmpOp != 0 else { return true }
        if cmpDirect {
            let lhs = gprms[dstIdx]
            let rhs = (UInt16(command[4]) << 8) | UInt16(command[5])
            return compare(cmpOp, lhs: lhs, rhs: rhs)
        }
        let lhs = readRegister(code: command[4])
        let rhs = readRegister(code: command[5])
        return compare(cmpOp, lhs: lhs, rhs: rhs)
    }

    /// `libdvdnav eval_if_version_5`: opType 7 (Set + Compare(dst) + LinkSIns).
    private func evalIfVersion5(cmpOp: UInt8, cmpDirect: Bool, dstIdx: Int, command: [UInt8]) -> Bool {
        guard cmpOp != 0 else { return true }
        let lhs = gprms[dstIdx]
        let rhs: UInt16 = cmpDirect
            ? ((UInt16(command[4]) << 8) | UInt16(command[5]))
            : readRegister(code: command[5])
        return compare(cmpOp, lhs: lhs, rhs: rhs)
    }

    private func applyLinkButtonIfPresent(_ command: [UInt8]) {
        let btn = Int((command[6] >> 2) & 0x3F)
        if btn > 0 {
            sprms[8] = UInt16(btn << 10)
        }
    }

    private func executeLinkSIns(command: [UInt8]) -> DVDVMAction {
        applyLinkButtonIfPresent(command)
        let ins = command[7] & 0x1F
        switch ins {
        case 16: return .resume
        case 1, 2, 3, 5, 6, 7: return .linkChapter(Int(ins))
        case 9, 10, 11, 12, 13: return .linkPGCN(Int(ins))
        default: return .none
        }
    }

    private func executeLinkJumpCall(subOp: UInt8, isJumpOrCall: Bool, command: [UInt8]) -> DVDVMAction {
        if !isJumpOrCall {
            switch subOp {
            case 1:
                return executeLinkSIns(command: command)
            case 4: // LinkPGCN
                let pgcn = ((Int(command[6]) & 0x7F) << 8) | Int(command[7])
                return .linkPGCN(pgcn)
            case 5: // LinkPTT
                applyLinkButtonIfPresent(command)
                let ptt = ((Int(command[6]) & 0x03) << 8) | Int(command[7])
                return .linkChapter(ptt)
            case 6: // LinkPGN
                applyLinkButtonIfPresent(command)
                return .linkChapter(Int(command[7] & 0x7F))
            case 7: // LinkCN
                applyLinkButtonIfPresent(command)
                return .linkChapter(Int(command[7]))
            default:
                return .none
            }
        }

        // Jump / Call instructions (opType == 1, direct == 1).
        switch subOp {
        case 2: // JumpTT
            return .jumpTitle(Int(command[5] & 0x7F))
        case 3: // JumpVTS_TT
            return .jumpVTSTitle(vts: Int(command[4]), title: Int(command[5] & 0x7F))
        case 5: // JumpVTS_PTT
            return .jumpVTSTitle(vts: Int(command[4]), title: Int(command[5] & 0x7F))
        case 6: // JumpSS
            let domain = Int((command[5] >> 6) & 0x03)
            let id = Int(command[5] & 0x3F)
            return .jumpMenu(domain: domain, id: id)
        case 8: // CallSS
            let domain = Int((command[5] >> 6) & 0x03)
            let id = Int(command[5] & 0x0F)
            return .jumpMenu(domain: domain, id: id)
        default:
            return .none
        }
    }

    private func executeSetSystem(subOp: UInt8, isImmediate: Bool, command: [UInt8]) -> DVDVMAction {
        switch subOp {
        case 1: // SetSTN
            var audio: Int?
            var subtitle: Int?
            if (command[3] & 0x80) != 0 {
                let a = isImmediate ? Int(command[3] & 0x07) : Int(readRegister(code: command[3] & 0x0F) & 0x07)
                audio = a
                sprms[1] = UInt16(a)
            }
            if (command[4] & 0x80) != 0 {
                let s = isImmediate ? Int(command[4] & 0x7F) : Int(readRegister(code: command[4] & 0x0F) & 0x7F)
                subtitle = s
                sprms[2] = UInt16(s)
            }
            if (command[5] & 0x80) != 0 {
                let angle = isImmediate ? Int(command[5] & 0x0F) : Int(readRegister(code: command[5] & 0x0F) & 0x0F)
                sprms[3] = UInt16(angle)
            }
            return .setStreams(audio: audio, subtitle: subtitle)
        case 6: // SetHL_BTN
            if isImmediate {
                let btn = Int((command[4] >> 2) & 0x3F)
                sprms[8] = UInt16((btn & 0x3F) << 10)
            } else {
                sprms[8] = readRegister(code: command[5])
            }
            return .none
        default:
            return .none
        }
    }

    private func executeSetGPRM(setOp: UInt8, dstIdx: Int, isImmediate: Bool, srcCode: UInt8, rhs: UInt16) {
        let lhs = gprms[dstIdx]
        switch setOp {
        case 1: gprms[dstIdx] = rhs // mov
        case 2: // swp
            if !isImmediate {
                let srcIdx = Int(srcCode & 0x0F)
                gprms[dstIdx] = gprms[srcIdx]
                gprms[srcIdx] = lhs
            }
        case 3: gprms[dstIdx] = lhs &+ rhs // add
        case 4: gprms[dstIdx] = lhs &- rhs // sub
        case 5: gprms[dstIdx] = lhs &* rhs // mul
        case 6: gprms[dstIdx] = rhs == 0 ? 0 : lhs / rhs // div
        case 7: gprms[dstIdx] = rhs == 0 ? 0 : lhs % rhs // mod
        case 8: gprms[dstIdx] = rhs == 0 ? 0 : UInt16.random(in: 1...rhs) // rnd
        case 9: gprms[dstIdx] = lhs & rhs // and
        case 10: gprms[dstIdx] = lhs | rhs // or
        case 11: gprms[dstIdx] = lhs ^ rhs // xor
        default: break
        }
    }
}

/// ByteSource that exposes an ordered list of PGC cell sector slices across a VTS VOB `ConcatSource`.
private final class DVDCellSlicedSource: ByteSource, @unchecked Sendable {
    private let backing: ConcatSource
    private let ranges: [(logical: Int64, physical: Int64, length: Int64)]
    let cellEndBoundaries: [(endOffset: Int64, cellCommandNumber: Int)]
    public let size: Int64?

    init(paths: [String], cells: [DVDCellSectorRange]) throws {
        let concat = try ConcatSource(paths: paths)
        self.backing = concat
        let totalBytes = concat.size ?? 0
        var built: [(logical: Int64, physical: Int64, length: Int64)] = []
        var boundaries: [(endOffset: Int64, cellCommandNumber: Int)] = []
        var logicalOffset: Int64 = 0
        for cell in cells {
            let physical = Int64(cell.firstSector) * 2048
            let length = (Int64(cell.lastSector) - Int64(cell.firstSector) + 1) * 2048
            if physical >= 0, length > 0, physical < totalBytes {
                let clampedLen = min(length, totalBytes - physical)
                if clampedLen > 0 {
                    built.append((logicalOffset, physical, clampedLen))
                    logicalOffset += clampedLen
                    boundaries.append((logicalOffset, cell.cellCommandNumber))
                }
            }
        }
        if built.isEmpty {
            self.ranges = totalBytes > 0 ? [(0, 0, totalBytes)] : []
            self.cellEndBoundaries = []
            self.size = concat.size
        } else {
            self.ranges = built
            self.cellEndBoundaries = boundaries
            self.size = logicalOffset
        }
    }

    func read(at offset: Int64, count: Int) throws -> Data {
        guard offset >= 0, count >= 0 else { throw FFError(code: -1, context: "invalid DVD cell read") }
        guard count > 0, offset < (size ?? 0) else { return Data() }
        var position = offset
        var result = Data()
        while result.count < count,
              let range = ranges.last(where: { $0.logical <= position }),
              position < range.logical + range.length {
            let within = position - range.logical
            let requested = Int(min(Int64(count - result.count), range.length - within))
            let part = try backing.read(at: range.physical + within, count: requested)
            if part.isEmpty { break }
            result.append(part)
            position += Int64(part.count)
        }
        return result
    }

    func cancel() {
        backing.cancel()
    }
}

/// DVD-Video execution domain for VM menu/title jumps.
public enum DVDMenuDomain: Int, Equatable, Sendable {
    case firstPlay = 0
    case vmgm = 1
    case vtsm = 2
    case title = 3
}

/// Pure-Swift interactive DVD menu and VM engine backed by `VIDEO_TS` IFO/VOB files.
public final class DVDMenuSource: ByteSource, DiscMenuController, @unchecked Sendable {
    private enum ProgramTarget: Equatable {
        case menu(domain: DVDMenuDomain, vts: Int, menuID: Int)
        case title(titleNumber: Int, vts: Int, vtsTitle: Int, pgcn: Int, startProgram: Int)
    }

    private let lock = NSLock()
    private let videoTSURL: URL
    public let vm = DVDVMInterpreter()

    private var vmgmMenuVOB: String?
    private var vtsmMenuVOBs: [Int: String] = [:]
    private var menuVOBs: [String] = []
    private var titleVOBSets: [Int: [String]] = [:]
    private var titleEntries: [DVDTitleEntry] = []
    private var vmgmMenuPGCs: [Int: DVDPGCInfo] = [:]
    private var vtsIFOs: [Int: DVDVTSIFO] = [:]
    private var menuButtonSetsByPath: [String: [DVDNavButtonSet]] = [:]
    private var menuButtonSets: [DVDNavButtonSet] = []
    private var activeButtonSetIndex: Int = -1
    private var forcedActivatedForSetIndex: Int = -1
    private var menuStartPTM90kHz: UInt32 = 0

    private var activeSource: ByteSource?
    private var activeCellBoundaries: [(endOffset: Int64, cellCommandNumber: Int)] = []
    private var nextCellBoundaryIndex: Int = 0
    private var pendingPostCommands = false
    private var postCommandsTriggeredForCurrentProgram = false
    private var currentTarget: ProgramTarget = .menu(domain: .vmgm, vts: 0, menuID: 0)
    private var pendingProgramTarget: ProgramTarget?
    private var resumeTarget: ProgramTarget?
    private var _programGeneration: UInt64 = 0
    private var streamOffset: Int64 = 0
    private var buttons: [DVDButton] = []
    private var selectedButtonIndex: Int = 1 // 1-based
    private var inMenu: Bool = false
    private var currentDomain: DVDMenuDomain = .vmgm
    private var currentMenuID: Int = 0
    private var currentTitle: Int = 1
    private var currentVTS: Int = 1
    private var currentVTSTitle: Int = 1
    private var currentPGCN: Int = 1
    private var currentProgram: Int = 1
    private var lastAction: DVDVMAction = .none
    private var cancelled = false
    private var programChangeHandler: ((DiscNavigationAction) -> Void)?

    public private(set) var canvasWidth = 720
    public private(set) var canvasHeight = 480

    public let overlay = DiscMenuOverlay()

    public var isInteractiveStream: Bool { true }

    public var programGeneration: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return _programGeneration
    }

    /// True after a VM navigation instruction has staged a program switch waiting for
    /// the upper layer to stop the old `Demuxer` and call `prepareForProgramSwitch()`.
    public var hasPendingProgramSwitch: Bool {
        lock.lock()
        defer { lock.unlock() }
        return pendingProgramTarget != nil
    }

    /// Currently active DVD domain (VMGM, VTSM, Title, or First Play).
    public var activeDomain: DVDMenuDomain {
        lock.lock()
        defer { lock.unlock() }
        return currentDomain
    }

    /// Currently active DVD menu ID (e.g. 2=Title, 3=Root, 4=Subpicture, 5=Audio, 6=Angle, 7=PTT), or 0 when in a title.
    public var activeMenuID: Int {
        lock.lock()
        defer { lock.unlock() }
        return currentMenuID
    }

    /// Parsed `VIDEO_TS.IFO` `TT_SRPT` entries (1-based title number -> VTS/VTS_TTN).
    public var parsedTitles: [DVDTitleEntry] {
        lock.lock()
        defer { lock.unlock() }
        return titleEntries
    }

    /// Currently active VTS, PGC, and title snapshot for diagnostics and tests.
    public var activeProgram: (inMenu: Bool, title: Int, vts: Int, pgcn: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (inMenu, currentTitle, currentVTS, currentPGCN)
    }

    public var onProgramChange: ((DiscNavigationAction) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return programChangeHandler
        }
        set {
            lock.lock()
            programChangeHandler = newValue
            lock.unlock()
        }
    }

    public var isInMenu: Bool {
        lock.lock()
        defer { lock.unlock() }
        return inMenu
    }

    public var hasInteractiveMenus: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !buttons.isEmpty || !menuVOBs.isEmpty
    }

    public var menuStatusText: String {
        lock.lock()
        defer { lock.unlock() }
        if inMenu {
            return buttons.isEmpty ? "DVD 菜单" : "DVD 菜单 (按钮 \(selectedButtonIndex)/\(buttons.count))"
        }
        return "DVD 标题 \(currentTitle)"
    }

    public var size: Int64? {
        lock.lock()
        let src = activeSource
        lock.unlock()
        return src?.size
    }

    public init(path: String) throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: path)
        let vtsDir: URL
        if root.lastPathComponent.uppercased() == "VIDEO_TS" {
            vtsDir = root
        } else if let child = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil))?
            .first(where: { $0.lastPathComponent.caseInsensitiveCompare("VIDEO_TS") == .orderedSame }) {
            vtsDir = child
        } else {
            vtsDir = root
        }
        guard fm.fileExists(atPath: vtsDir.path) else {
            throw FFError(code: -1, context: "VIDEO_TS not found at \(path)")
        }
        self.videoTSURL = vtsDir

        try discoverDiscStructure()
        if !menuVOBs.isEmpty {
            let initialDomain: DVDMenuDomain = vmgmMenuVOB != nil ? .vmgm : .vtsm
            let initialVTS = vmgmMenuVOB != nil ? 0 : (vtsmMenuVOBs.keys.sorted().first ?? 1)
            let initialMenuID = initialDomain == .vmgm ? 2 : 3
            let initialPaths = resolveMenuPathsLocked(domain: initialDomain, vts: initialVTS)
            if let menuPGC = resolveMenuPGCLocked(domain: initialDomain, vts: initialVTS, menuID: initialMenuID),
               !menuPGC.cells.isEmpty,
               let sliced = try? DVDCellSlicedSource(paths: initialPaths, cells: menuPGC.cells) {
                activeSource = sliced
                activeCellBoundaries = sliced.cellEndBoundaries
                if initialDomain == .vtsm && initialVTS > 0 {
                    currentVTS = initialVTS
                }
                currentPGCN = menuPGC.pgcn
                currentMenuID = initialMenuID
                scanMenuButtonsLocked(from: sliced)
                currentTarget = .menu(domain: initialDomain, vts: initialVTS, menuID: initialMenuID)
                currentDomain = initialDomain
                inMenu = !buttons.isEmpty
            } else {
                scanMenuButtonsLocked(from: initialPaths)
                if let menuSrc = try? ConcatSource(paths: initialPaths) {
                    activeSource = menuSrc
                    activeCellBoundaries = []
                    if initialDomain == .vtsm && initialVTS > 0 {
                        currentVTS = initialVTS
                    }
                    currentMenuID = 0
                    currentTarget = .menu(domain: initialDomain, vts: initialVTS, menuID: 0)
                    currentDomain = initialDomain
                    inMenu = !buttons.isEmpty
                }
            }
        }
        if activeSource == nil {
            if let firstEntry = titleEntries.first {
                let resolved = resolveInitialPGCNLocked(vts: firstEntry.vtsn, vtsTitle: firstEntry.vtsTitleNumber)
                if let src = makeTitleSourceLocked(vts: firstEntry.vtsn, pgcn: resolved.pgcn, startProgram: resolved.pgn) {
                    activeSource = src
                    activeCellBoundaries = (src as? DVDCellSlicedSource)?.cellEndBoundaries ?? []
                    currentTitle = firstEntry.titleNumber
                    currentVTS = firstEntry.vtsn
                    currentVTSTitle = firstEntry.vtsTitleNumber
                    currentPGCN = resolved.pgcn
                    currentProgram = resolved.pgn
                    currentTarget = .title(
                        titleNumber: currentTitle,
                        vts: currentVTS,
                        vtsTitle: currentVTSTitle,
                        pgcn: currentPGCN,
                        startProgram: currentProgram
                    )
                    currentDomain = .title
                    inMenu = false
                }
            } else if let firstVTS = titleVOBSets.keys.sorted().first, let paths = titleVOBSets[firstVTS] {
                activeSource = try ConcatSource(paths: paths)
                currentVTS = firstVTS
                currentTarget = .title(titleNumber: 1, vts: firstVTS, vtsTitle: 1, pgcn: 1, startProgram: 1)
                currentDomain = .title
                inMenu = false
            }
        }
        guard activeSource != nil else {
            throw FFError(code: -1, context: "No playable VOBs in \(vtsDir.path)")
        }
        renderButtonOverlayLocked()
    }

    // MARK: - ByteSource

    public func read(at offset: Int64, count: Int) throws -> Data {
        lock.lock()
        let cancelledNow = cancelled
        let src = activeSource
        var effectiveCount = count
        if nextCellBoundaryIndex < activeCellBoundaries.count {
            for idx in nextCellBoundaryIndex..<activeCellBoundaries.count {
                let boundary = activeCellBoundaries[idx]
                if boundary.cellCommandNumber >= 1, boundary.endOffset > offset {
                    let remaining = boundary.endOffset - offset
                    if remaining < Int64(effectiveCount) {
                        effectiveCount = Int(remaining)
                    }
                    break
                }
            }
        }
        lock.unlock()
        guard !cancelledNow else { throw HTTPSourceError.cancelled }
        guard let src else { return Data() }
        let data = try src.read(at: offset, count: effectiveCount)

        var emitted: [DiscNavigationAction] = []
        var handler: ((DiscNavigationAction) -> Void)?
        lock.lock()
        if activeSource === src {
            if !data.isEmpty {
                let endOffset = offset + Int64(data.count)
                streamOffset = endOffset
                while nextCellBoundaryIndex < activeCellBoundaries.count,
                      endOffset >= activeCellBoundaries[nextCellBoundaryIndex].endOffset {
                    let boundary = activeCellBoundaries[nextCellBoundaryIndex]
                    nextCellBoundaryIndex += 1
                    if boundary.cellCommandNumber >= 1 {
                        emitted.append(contentsOf: executeCellCommandLocked(number: boundary.cellCommandNumber))
                        if pendingProgramTarget != nil {
                            postCommandsTriggeredForCurrentProgram = true
                            break
                        }
                    }
                }
                if !postCommandsTriggeredForCurrentProgram,
                   pendingProgramTarget == nil,
                   let totalSize = src.size,
                   totalSize > 0,
                   endOffset >= totalSize {
                    if let postCmds = currentPGCInfoLocked()?.postCommands, !postCmds.isEmpty {
                        pendingPostCommands = true
                    }
                }
            } else if !postCommandsTriggeredForCurrentProgram, pendingProgramTarget == nil {
                while nextCellBoundaryIndex < activeCellBoundaries.count {
                    let boundary = activeCellBoundaries[nextCellBoundaryIndex]
                    nextCellBoundaryIndex += 1
                    if boundary.cellCommandNumber >= 1 {
                        emitted.append(contentsOf: executeCellCommandLocked(number: boundary.cellCommandNumber))
                        if pendingProgramTarget != nil {
                            postCommandsTriggeredForCurrentProgram = true
                            break
                        }
                    }
                }
                if !postCommandsTriggeredForCurrentProgram, pendingProgramTarget == nil {
                    if let postCmds = currentPGCInfoLocked()?.postCommands, !postCmds.isEmpty {
                        pendingPostCommands = true
                    }
                }
            }
            if !emitted.isEmpty {
                handler = programChangeHandler
            }
        }
        lock.unlock()
        if let handler {
            for action in emitted { handler(action) }
        }
        return data
    }

    public func cancel() {
        lock.lock()
        cancelled = true
        let src = activeSource
        lock.unlock()
        src?.cancel()
    }

    /// Commits any staged `pendingProgramTarget` by rebuilding `activeSource`, updating domain/title state,
    /// and resetting stream offset to 0. Must be called only after stopping the previous `Demuxer`.
    public func applyPendingProgramSwitch() {
        lock.lock()
        applyProgramTargetLocked(pendingProgramTarget ?? currentTarget)
        pendingProgramTarget = nil
        lock.unlock()
    }

    /// Rebuilds the active media slice for the pending (or current) Title/PGC/Menu and resets
    /// cancellation and stream offset to 0 so a fresh `Demuxer` can cleanly open the new program.
    public func prepareForProgramSwitch() {
        applyPendingProgramSwitch()
    }

    public func resumeAfterProbeTimeout() {
        lock.lock()
        cancelled = false
        lock.unlock()
    }

    /// Executes deferred PGC post-commands once the player has actually finished presenting
    /// all queued tail frames and reached playback end.
    public func onPlaybackEnded() {
        var emitted: [DiscNavigationAction] = []
        var handler: ((DiscNavigationAction) -> Void)?
        lock.lock()
        if !cancelled,
           !postCommandsTriggeredForCurrentProgram,
           pendingProgramTarget == nil,
           pendingPostCommands {
            pendingPostCommands = false
            postCommandsTriggeredForCurrentProgram = true
            emitted = executePostCommandsLocked()
            if !emitted.isEmpty {
                handler = programChangeHandler
            }
        }
        lock.unlock()
        if let handler {
            for action in emitted { handler(action) }
        }
    }

    /// Executes the current PGC's post-commands (e.g. when a title PGC reaches EOF) and stages
    /// any resulting program switch without mutating `activeSource` until `prepareForProgramSwitch()`.
    @discardableResult
    public func executePostCommands() -> [DiscNavigationAction] {
        var emitted: [DiscNavigationAction] = []
        var handler: ((DiscNavigationAction) -> Void)?
        lock.lock()
        pendingPostCommands = false
        postCommandsTriggeredForCurrentProgram = true
        emitted = executePostCommandsLocked()
        if !emitted.isEmpty {
            handler = programChangeHandler
        }
        lock.unlock()
        if let handler {
            for action in emitted { handler(action) }
        }
        return emitted
    }

    /// Executes a 1-based cell command from the current PGC's cell command table and stages any
    /// resulting program switch without mutating `activeSource` until `prepareForProgramSwitch()`.
    @discardableResult
    public func executeCellCommand(number: Int) -> [DiscNavigationAction] {
        guard number >= 1 else { return [] }
        var emitted: [DiscNavigationAction] = []
        var handler: ((DiscNavigationAction) -> Void)?
        lock.lock()
        emitted = executeCellCommandLocked(number: number)
        if !emitted.isEmpty {
            handler = programChangeHandler
        }
        lock.unlock()
        if let handler {
            for action in emitted { handler(action) }
        }
        return emitted
    }

    private func currentPGCInfoLocked() -> DVDPGCInfo? {
        switch currentDomain {
        case .vtsm:
            return vtsIFOs[currentVTS]?.menuPGCs[currentPGCN]
        case .vmgm, .firstPlay:
            return vmgmMenuPGCs[currentPGCN]
        case .title:
            return vtsIFOs[currentVTS]?.pgcs[currentPGCN]
        }
    }

    private func executePostCommandsLocked() -> [DiscNavigationAction] {
        guard let postCmds = currentPGCInfoLocked()?.postCommands, !postCmds.isEmpty else { return [] }
        let action = vm.executeProgram(postCmds)
        return applyVMActionLocked(action, depth: 0)
    }

    private func executeCellCommandLocked(number: Int) -> [DiscNavigationAction] {
        guard number >= 1,
              let cellCmds = currentPGCInfoLocked()?.cellCommands,
              number <= cellCmds.count else { return [] }
        let action = vm.execute(cellCmds[number - 1])
        return applyVMActionLocked(action, depth: 0)
    }

    private func applyProgramTargetLocked(_ target: ProgramTarget) {
        cancelled = false
        streamOffset = 0
        activeCellBoundaries = []
        nextCellBoundaryIndex = 0
        pendingPostCommands = false
        postCommandsTriggeredForCurrentProgram = false
        currentTarget = target
        switch target {
        case .menu(let domain, let vts, let menuID):
            let paths = resolveMenuPathsLocked(domain: domain, vts: vts)
            if domain == .vtsm && vts > 0 {
                currentVTS = vts
            }
            currentMenuID = menuID
            if let menuPGC = resolveMenuPGCLocked(domain: domain, vts: vts, menuID: menuID) {
                currentPGCN = menuPGC.pgcn
                if !menuPGC.cells.isEmpty,
                   let sliced = try? DVDCellSlicedSource(paths: paths, cells: menuPGC.cells) {
                    activeSource = sliced
                    activeCellBoundaries = sliced.cellEndBoundaries
                    scanMenuButtonsLocked(from: sliced)
                } else {
                    scanMenuButtonsLocked(from: paths)
                    if let menuSrc = try? ConcatSource(paths: paths) {
                        activeSource = menuSrc
                    }
                }
            } else {
                scanMenuButtonsLocked(from: paths)
                if let menuSrc = try? ConcatSource(paths: paths) {
                    activeSource = menuSrc
                }
            }
            currentDomain = domain
            inMenu = !buttons.isEmpty || !paths.isEmpty
            renderButtonOverlayLocked()
        case .title(let titleNumber, let vts, let vtsTitle, let pgcn, let startProgram):
            currentMenuID = 0
            currentTitle = titleNumber
            currentVTS = vts
            currentVTSTitle = vtsTitle
            currentPGCN = pgcn
            currentProgram = startProgram
            currentDomain = .title
            if let src = makeTitleSourceLocked(vts: vts, pgcn: pgcn, startProgram: startProgram) {
                activeSource = src
                activeCellBoundaries = (src as? DVDCellSlicedSource)?.cellEndBoundaries ?? []
            }
            inMenu = false
            overlay.clear()
        }
    }

    // MARK: - DiscMenuController

    public func sendKey(_ key: DiscMenuKey) {
        var emitted: [DiscNavigationAction] = []
        var handler: ((DiscNavigationAction) -> Void)?
        lock.lock()
        if !cancelled {
            switch key {
            case .up, .down, .left, .right:
                if inMenu, let current = currentButtonLocked() {
                    let nextIdx: Int
                    switch key {
                    case .up: nextIdx = current.up
                    case .down: nextIdx = current.down
                    case .left: nextIdx = current.left
                    case .right: nextIdx = current.right
                    default: nextIdx = 0
                    }
                    if nextIdx >= 1, nextIdx <= buttons.count {
                        selectedButtonIndex = nextIdx
                        vm.setSPRM(8, value: UInt16(nextIdx << 10))
                        renderButtonOverlayLocked()
                        if let newlySelected = currentButtonLocked(), newlySelected.autoAction {
                            let action = vm.execute(newlySelected.command)
                            emitted.append(contentsOf: applyVMActionLocked(action, depth: 0))
                        }
                    }
                }

            case .activate:
                if inMenu, let current = currentButtonLocked() {
                    let action = vm.execute(current.command)
                    emitted.append(contentsOf: applyVMActionLocked(action, depth: 0))
                }

            case .menu, .popupMenu:
                if let navAction = stageMenuJumpLocked(domain: .vmgm, vts: 0, menuID: 2) {
                    emitted.append(navAction)
                }

            case .back:
                if !inMenu, let navAction = stageMenuJumpLocked(domain: .vmgm, vts: 0, menuID: 2) {
                    emitted.append(navAction)
                }

            case .digit(let d):
                if inMenu, d >= 1, d <= buttons.count {
                    selectedButtonIndex = d
                    vm.setSPRM(8, value: UInt16(d << 10))
                    renderButtonOverlayLocked()
                    if let btn = currentButtonLocked() {
                        let action = vm.execute(btn.command)
                        emitted.append(contentsOf: applyVMActionLocked(action, depth: 0))
                    }
                }
            }
            handler = programChangeHandler
        }
        lock.unlock()
        if let handler {
            for action in emitted { handler(action) }
        }
    }

    public func mouseMoved(normalizedX: Double, normalizedY: Double) {
        let mapped = overlay.mapScreenPointToCanvas(normalizedX: normalizedX, normalizedY: normalizedY)
        var emitted: [DiscNavigationAction] = []
        var handler: ((DiscNavigationAction) -> Void)?
        lock.lock()
        if inMenu, !buttons.isEmpty,
           let hit = hitTestLocked(normalizedX: mapped.x, normalizedY: mapped.y),
           hit.index != selectedButtonIndex {
            selectedButtonIndex = hit.index
            vm.setSPRM(8, value: UInt16(hit.index << 10))
            renderButtonOverlayLocked()
            if hit.autoAction {
                let action = vm.execute(hit.command)
                emitted.append(contentsOf: applyVMActionLocked(action, depth: 0))
                handler = programChangeHandler
            }
        }
        lock.unlock()
        if let handler {
            for action in emitted { handler(action) }
        }
    }

    public func mouseClicked(normalizedX: Double, normalizedY: Double) {
        let mapped = overlay.mapScreenPointToCanvas(normalizedX: normalizedX, normalizedY: normalizedY)
        var emitted: [DiscNavigationAction] = []
        var handler: ((DiscNavigationAction) -> Void)?
        lock.lock()
        if inMenu, !buttons.isEmpty, let hit = hitTestLocked(normalizedX: mapped.x, normalizedY: mapped.y) {
            selectedButtonIndex = hit.index
            vm.setSPRM(8, value: UInt16(hit.index << 10))
            renderButtonOverlayLocked()
            let action = vm.execute(hit.command)
            emitted.append(contentsOf: applyVMActionLocked(action, depth: 0))
            handler = programChangeHandler
        }
        lock.unlock()
        if let handler {
            for action in emitted { handler(action) }
        }
    }

    public func openTopMenu() {
        var emitted: DiscNavigationAction?
        var handler: ((DiscNavigationAction) -> Void)?
        lock.lock()
        emitted = stageMenuJumpLocked(domain: .vmgm, vts: 0, menuID: 2)
        handler = programChangeHandler
        lock.unlock()
        if let emitted {
            handler?(emitted)
        }
    }

    public func openPopupMenu() {
        var emitted: DiscNavigationAction?
        var handler: ((DiscNavigationAction) -> Void)?
        lock.lock()
        let targetDomain: DVDMenuDomain = vtsmMenuVOBs[currentVTS] != nil ? .vtsm : .vmgm
        emitted = stageMenuJumpLocked(domain: targetDomain, vts: currentVTS, menuID: 3)
        handler = programChangeHandler
        lock.unlock()
        if let emitted {
            handler?(emitted)
        }
    }

    /// Dynamically updates the active PCI button set, highlight, and forced activation based on VOBU playback time.
    public func updatePresentationPTS(_ seconds: Double) {
        guard seconds.isFinite, seconds >= 0 else { return }
        var emitted: [DiscNavigationAction] = []
        var handler: ((DiscNavigationAction) -> Void)?
        lock.lock()
        if inMenu, !menuButtonSets.isEmpty {
            let relTicks = UInt64((seconds * 90_000.0).rounded())
            let targetPTM = UInt32(min(UInt64(UInt32.max), UInt64(menuStartPTM90kHz) &+ relTicks))

            if menuButtonSets.count > 1 {
                var chosenIndex = activeButtonSetIndex
                if let exact = menuButtonSets.lastIndex(where: { set in
                    let start = set.effectiveStartPTM90kHz
                    let end = set.effectiveEndPTM90kHz
                    if end > start {
                        return targetPTM >= start && targetPTM < end
                    }
                    return targetPTM >= start
                }) {
                    chosenIndex = exact
                } else if let latest = menuButtonSets.lastIndex(where: { targetPTM >= $0.effectiveStartPTM90kHz }) {
                    chosenIndex = latest
                }

                if chosenIndex >= 0, chosenIndex != activeButtonSetIndex {
                    applyButtonSetLocked(index: chosenIndex)
                }
            }

            if menuButtonSets.indices.contains(activeButtonSetIndex),
               forcedActivatedForSetIndex != activeButtonSetIndex {
                let activeSet = menuButtonSets[activeButtonSetIndex]
                if activeSet.forcedActivatedButton > 0,
                   activeSet.buttonSelectEndPTM90kHz > 0,
                   targetPTM >= activeSet.buttonSelectEndPTM90kHz {
                    forcedActivatedForSetIndex = activeButtonSetIndex
                    let targetBtnIdx = activeSet.forcedActivatedButton == 0x3F
                        ? selectedButtonIndex
                        : activeSet.forcedActivatedButton
                    if targetBtnIdx >= 1, targetBtnIdx <= buttons.count {
                        selectedButtonIndex = targetBtnIdx
                        vm.setSPRM(8, value: UInt16(targetBtnIdx << 10))
                        renderButtonOverlayLocked()
                        let action = vm.execute(buttons[targetBtnIdx - 1].command)
                        emitted.append(contentsOf: applyVMActionLocked(action, depth: 0))
                        handler = programChangeHandler
                    }
                }
            }
        }
        lock.unlock()
        if let handler {
            for action in emitted { handler(action) }
        }
    }

    // MARK: - Disc Scanning & Overlay Rendering

    private func discoverDiscStructure() throws {
        let fm = FileManager.default
        let files = try fm.contentsOfDirectory(atPath: videoTSURL.path)
        var menus: [(order: Int, path: String)] = []
        var sets: [Int: [(part: Int, path: String)]] = [:]

        let menuPattern = try! NSRegularExpression(pattern: "^(?:VIDEO_TS|VTS_([0-9]{2})_0)\\.VOB$", options: .caseInsensitive)
        let titlePattern = try! NSRegularExpression(pattern: "^VTS_([0-9]{2})_([1-9][0-9]*)\\.VOB$", options: .caseInsensitive)
        let vtsIFOPattern = try! NSRegularExpression(pattern: "^VTS_([0-9]{2})_0\\.IFO$", options: .caseInsensitive)

        for file in files {
            let full = videoTSURL.appendingPathComponent(file).path
            guard let attrs = try? fm.attributesOfItem(atPath: full),
                  let fsize = (attrs[.size] as? NSNumber)?.int64Value, fsize > 0 else { continue }
            let range = NSRange(file.startIndex..., in: file)
            if file.caseInsensitiveCompare("VIDEO_TS.IFO") == .orderedSame {
                if fsize <= 16 << 20, let data = try? Data(contentsOf: URL(fileURLWithPath: full)) {
                    titleEntries = DVDIFOParser.parseVMGI(data)
                    vmgmMenuPGCs = DVDIFOParser.parseVMGMMenuPGCs(data)
                }
            } else if let m = vtsIFOPattern.firstMatch(in: file, range: range),
                      let r1 = Range(m.range(at: 1), in: file), let vts = Int(file[r1]) {
                if fsize <= 16 << 20, let data = try? Data(contentsOf: URL(fileURLWithPath: full)),
                   let parsed = DVDIFOParser.parseVTSI(data, vtsn: vts) {
                    vtsIFOs[vts] = parsed
                }
            } else if let m = menuPattern.firstMatch(in: file, range: range) {
                let order: Int
                if m.range(at: 1).location != NSNotFound, let r = Range(m.range(at: 1), in: file), let vts = Int(file[r]) {
                    order = vts
                    vtsmMenuVOBs[vts] = full
                } else {
                    order = 0
                    vmgmMenuVOB = full
                }
                menus.append((order, full))
            } else if let m = titlePattern.firstMatch(in: file, range: range),
                      let r1 = Range(m.range(at: 1), in: file), let vts = Int(file[r1]),
                      let r2 = Range(m.range(at: 2), in: file), let part = Int(file[r2]) {
                sets[vts, default: []].append((part, full))
            }
        }

        menuVOBs = menus.sorted { $0.order < $1.order }.map(\.path)
        for (vts, parts) in sets {
            titleVOBSets[vts] = parts.sorted { $0.part < $1.part }.map(\.path)
        }
        detectCanvasDimensions(files: files)
    }

    private func detectCanvasDimensions(files: [String]) {
        let ifoCandidates = ["VIDEO_TS.IFO", "VTS_01_0.IFO"]
        for name in ifoCandidates {
            guard let match = files.first(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) else { continue }
            let url = videoTSURL.appendingPathComponent(match)
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count >= 0x202 else { continue }
            let menuAttr = (data[0x100] >> 4) & 0x03
            let titleAttr = (data[0x200] >> 4) & 0x03
            let tvSystem = menuAttr != 0 ? menuAttr : titleAttr
            if tvSystem == 1 {
                canvasWidth = 720
                canvasHeight = 576
                return
            } else if tvSystem == 0 {
                canvasWidth = 720
                canvasHeight = 480
            }
        }
    }

    private func resolveMenuPathsLocked(domain: DVDMenuDomain, vts: Int) -> [String] {
        switch domain {
        case .vtsm:
            if let vtsm = vtsmMenuVOBs[vts] ?? vtsmMenuVOBs[currentVTS] {
                return [vtsm]
            }
            if let vmgm = vmgmMenuVOB { return [vmgm] }
            return menuVOBs
        case .firstPlay, .vmgm, .title:
            if let vmgm = vmgmMenuVOB { return [vmgm] }
            if let firstVTSM = vtsmMenuVOBs.keys.sorted().first.flatMap({ vtsmMenuVOBs[$0] }) {
                return [firstVTSM]
            }
            return menuVOBs
        }
    }

    private func resolveMenuPGCLocked(domain: DVDMenuDomain, vts: Int, menuID: Int) -> DVDPGCInfo? {
        let table: [Int: DVDPGCInfo]
        switch domain {
        case .vtsm:
            table = vtsIFOs[vts]?.menuPGCs ?? vtsIFOs[currentVTS]?.menuPGCs ?? [:]
        case .firstPlay, .vmgm, .title:
            table = vmgmMenuPGCs
        }
        guard !table.isEmpty else { return nil }
        if menuID > 0 {
            if let entryMatch = table.values.first(where: { $0.isEntryPGC && ($0.entryTitleNumber & 0x0F) == menuID }) {
                return entryMatch
            }
            if let idMatch = table.values.first(where: { ($0.entryTitleNumber & 0x0F) == menuID }) {
                return idMatch
            }
            if let pgcnMatch = table[menuID] {
                return pgcnMatch
            }
        }
        let defaultMenuID = (domain == .vtsm) ? 3 : 2
        if let defaultMatch = table.values.first(where: { $0.isEntryPGC && ($0.entryTitleNumber & 0x0F) == defaultMenuID }) {
            return defaultMatch
        }
        if let anyEntry = table.values.sorted(by: { $0.pgcn < $1.pgcn }).first(where: { $0.isEntryPGC }) {
            return anyEntry
        }
        return table.keys.sorted().first.flatMap { table[$0] }
    }

    private func scanMenuButtonsLocked(from source: ByteSource) {
        let readLimit = min(4 << 20, Int(min(Int64(Int.max), source.size ?? Int64(4 << 20))))
        let chunk = readLimit > 0 ? ((try? source.read(at: 0, count: readLimit)) ?? Data()) : Data()
        let found = DVDNavPackParser.parseButtonSets(in: chunk)
        menuButtonSets = found
        forcedActivatedForSetIndex = -1
        if let first = found.first {
            menuStartPTM90kHz = first.effectiveStartPTM90kHz
            applyButtonSetLocked(index: 0)
        } else {
            activeButtonSetIndex = -1
            buttons = []
            selectedButtonIndex = 1
        }
    }

    private func scanMenuButtonsLocked(from paths: [String]) {
        var collected: [DVDNavButtonSet] = []
        for path in paths {
            if let cached = menuButtonSetsByPath[path] {
                if !cached.isEmpty {
                    collected.append(contentsOf: cached)
                    break
                }
                continue
            }
            guard let handle = FileHandle(forReadingAtPath: path) else { continue }
            defer { try? handle.close() }
            // Read up to 4 MiB of the menu VOB to locate PCI NAV packets.
            let chunk = (try? handle.read(upToCount: 4 << 20)) ?? Data()
            let found = DVDNavPackParser.parseButtonSets(in: chunk)
            menuButtonSetsByPath[path] = found
            if !found.isEmpty {
                collected.append(contentsOf: found)
                break
            }
        }
        menuButtonSets = collected
        forcedActivatedForSetIndex = -1
        if let first = collected.first {
            menuStartPTM90kHz = first.effectiveStartPTM90kHz
            applyButtonSetLocked(index: 0)
        } else {
            activeButtonSetIndex = -1
            buttons = []
            selectedButtonIndex = 1
        }
    }

    private func applyButtonSetLocked(index: Int) {
        guard menuButtonSets.indices.contains(index) else { return }
        activeButtonSetIndex = index
        let set = menuButtonSets[index]
        buttons = set.buttons
        if set.forcedSelectedButton >= 1 && set.forcedSelectedButton <= buttons.count {
            selectedButtonIndex = set.forcedSelectedButton
        } else {
            let sprmBtn = Int((vm.sprm(8) >> 10) & 0x3F)
            if sprmBtn >= 1 && sprmBtn <= buttons.count {
                selectedButtonIndex = sprmBtn
            } else {
                selectedButtonIndex = max(1, min(selectedButtonIndex, buttons.count))
            }
        }
        vm.setSPRM(8, value: UInt16(selectedButtonIndex << 10))
        renderButtonOverlayLocked()
    }

    private func stageMenuJumpLocked(domain: DVDMenuDomain, vts: Int, menuID: Int) -> DiscNavigationAction? {
        let paths = resolveMenuPathsLocked(domain: domain, vts: vts)
        guard !paths.isEmpty else { return nil }
        if case .title = currentTarget {
            resumeTarget = currentTarget
        }
        pendingProgramTarget = .menu(domain: domain, vts: vts, menuID: menuID)
        _programGeneration &+= 1
        return .programChanged(generation: _programGeneration)
    }

    private func currentButtonLocked() -> DVDButton? {
        guard selectedButtonIndex >= 1, selectedButtonIndex <= buttons.count else { return buttons.first }
        return buttons[selectedButtonIndex - 1]
    }

    private func hitTestLocked(normalizedX: Double, normalizedY: Double) -> DVDButton? {
        let px = Int((min(max(normalizedX, 0.0), 1.0) * Double(canvasWidth)).rounded())
        let py = Int((min(max(normalizedY, 0.0), 1.0) * Double(canvasHeight)).rounded())
        return buttons.first { px >= $0.x1 && px <= $0.x2 && py >= $0.y1 && py <= $0.y2 }
    }

    private func resolveInitialPGCNLocked(vts: Int, vtsTitle: Int) -> (pgcn: Int, pgn: Int) {
        if let vtsIFO = vtsIFOs[vts] {
            if let firstPTT = vtsIFO.pttSRPT[vtsTitle]?.first {
                return (firstPTT.pgcn, firstPTT.pgn)
            }
            if let entryPGC = vtsIFO.pgcs.values.first(where: { $0.isEntryPGC && $0.entryTitleNumber == vtsTitle }) {
                return (entryPGC.pgcn, 1)
            }
            if let matchingPGC = vtsIFO.pgcs.values.first(where: { $0.entryTitleNumber == vtsTitle }) {
                return (matchingPGC.pgcn, 1)
            }
            if let firstPGCN = vtsIFO.pgcs.keys.sorted().first {
                return (firstPGCN, 1)
            }
        }
        return (1, 1)
    }

    private func makeTitleSourceLocked(vts: Int, pgcn: Int, startProgram: Int) -> ByteSource? {
        guard let paths = titleVOBSets[vts] ?? titleVOBSets.values.first else { return nil }
        if let pgc = vtsIFOs[vts]?.pgcs[pgcn], !pgc.cells.isEmpty {
            let startCellIdx: Int
            if startProgram >= 1, startProgram <= pgc.programMap.count {
                startCellIdx = max(0, pgc.programMap[startProgram - 1] - 1)
            } else {
                startCellIdx = 0
            }
            let slicedCells = startCellIdx < pgc.cells.count
                ? Array(pgc.cells[startCellIdx...])
                : pgc.cells
            if let sliced = try? DVDCellSlicedSource(paths: paths, cells: slicedCells) {
                return sliced
            }
        }
        return try? ConcatSource(paths: paths)
    }

    private func applyVMActionLocked(_ action: DVDVMAction, depth: Int) -> [DiscNavigationAction] {
        guard depth < 8 else { return [] }
        lastAction = action
        switch action {
        case .jumpTitle(let title):
            let requested = max(1, title)
            let targetVTS: Int
            let targetVTSTitle: Int
            if let entry = titleEntries.first(where: { $0.titleNumber == requested }) {
                targetVTS = entry.vtsn
                targetVTSTitle = entry.vtsTitleNumber
            } else {
                targetVTS = titleVOBSets[requested] != nil ? requested : (titleVOBSets.keys.sorted().first ?? 1)
                targetVTSTitle = 1
            }
            let (pgcn, pgn) = resolveInitialPGCNLocked(vts: targetVTS, vtsTitle: targetVTSTitle)
            return stageTitleSwitchLocked(
                titleNumber: requested,
                vts: targetVTS,
                vtsTitle: targetVTSTitle,
                pgcn: pgcn,
                startProgram: pgn,
                emitJumpTitle: true,
                depth: depth
            )

        case .jumpVTSTitle(let vts, let title):
            let targetVTS = vts > 0 ? vts : currentVTS
            let targetVTSTitle = max(1, title)
            let resolvedTitleNumber: Int
            if let entry = titleEntries.first(where: { $0.vtsn == targetVTS && $0.vtsTitleNumber == targetVTSTitle }) {
                resolvedTitleNumber = entry.titleNumber
            } else {
                resolvedTitleNumber = targetVTSTitle
            }
            let (pgcn, pgn) = resolveInitialPGCNLocked(vts: targetVTS, vtsTitle: targetVTSTitle)
            return stageTitleSwitchLocked(
                titleNumber: resolvedTitleNumber,
                vts: targetVTS,
                vtsTitle: targetVTSTitle,
                pgcn: pgcn,
                startProgram: pgn,
                emitJumpTitle: true,
                depth: depth
            )

        case .jumpMenu(let domainRaw, let id):
            let domain: DVDMenuDomain
            switch domainRaw {
            case 0: domain = .firstPlay
            case 1, 3: domain = .vmgm
            case 2: domain = .vtsm
            default: domain = .vmgm
            }
            let targetVTS = (domain == .vtsm) ? currentVTS : 0
            if let navAction = stageMenuJumpLocked(domain: domain, vts: targetVTS, menuID: id) {
                return [navAction]
            }
            return []

        case .linkPGCN(let pgcn):
            let targetPGCN = max(1, pgcn)
            return stageTitleSwitchLocked(
                titleNumber: currentTitle,
                vts: currentVTS,
                vtsTitle: currentVTSTitle,
                pgcn: targetPGCN,
                startProgram: 1,
                emitJumpTitle: false,
                depth: depth
            )

        case .linkChapter(let chapter):
            let chap = max(1, chapter)
            if let pttList = vtsIFOs[currentVTS]?.pttSRPT[currentVTSTitle],
               let ptt = pttList.first(where: { $0.chapter == chap }) {
                return stageTitleSwitchLocked(
                    titleNumber: currentTitle,
                    vts: currentVTS,
                    vtsTitle: currentVTSTitle,
                    pgcn: ptt.pgcn,
                    startProgram: ptt.pgn,
                    emitJumpTitle: false,
                    depth: depth
                )
            }
            _programGeneration &+= 1
            return [.programChanged(generation: _programGeneration)]

        case .setStreams(let audio, let subtitle):
            var out: [DiscNavigationAction] = []
            if let audio { out.append(.selectAudio(audio, generation: _programGeneration)) }
            if let subtitle { out.append(.selectSubtitle(subtitle >= 62 ? nil : subtitle, generation: _programGeneration)) }
            return out

        case .resume:
            if case .title(let titleNumber, let vts, let vtsTitle, let pgcn, let startProgram) = resumeTarget {
                return stageTitleSwitchLocked(
                    titleNumber: titleNumber,
                    vts: vts,
                    vtsTitle: vtsTitle,
                    pgcn: pgcn,
                    startProgram: startProgram,
                    emitJumpTitle: false,
                    depth: depth,
                    runPreCommands: false
                )
            }
            return stageTitleSwitchLocked(
                titleNumber: currentTitle,
                vts: currentVTS,
                vtsTitle: currentVTSTitle,
                pgcn: currentPGCN,
                startProgram: currentProgram,
                emitJumpTitle: false,
                depth: depth,
                runPreCommands: false
            )

        case .none:
            return []
        }
    }

    /// Stages a title/PGC program switch into `pendingProgramTarget` and runs PGC pre-commands
    /// without mutating `activeSource` so the old `Demuxer` can stop safely before `prepareForProgramSwitch()`.
    private func stageTitleSwitchLocked(
        titleNumber: Int,
        vts: Int,
        vtsTitle: Int,
        pgcn: Int,
        startProgram: Int,
        emitJumpTitle: Bool,
        depth: Int,
        runPreCommands: Bool = true
    ) -> [DiscNavigationAction] {
        var extraActions: [DiscNavigationAction] = []
        if runPreCommands, let pgc = vtsIFOs[vts]?.pgcs[pgcn], !pgc.preCommands.isEmpty {
            let preAction = vm.executeProgram(pgc.preCommands)
            if preAction != .none {
                switch preAction {
                case .setStreams:
                    extraActions.append(contentsOf: applyVMActionLocked(preAction, depth: depth + 1))
                case .jumpTitle, .jumpVTSTitle, .jumpMenu, .linkPGCN, .linkChapter, .resume:
                    return applyVMActionLocked(preAction, depth: depth + 1)
                case .none:
                    break
                }
            }
        }

        let target: ProgramTarget = .title(
            titleNumber: titleNumber,
            vts: vts,
            vtsTitle: vtsTitle,
            pgcn: pgcn,
            startProgram: startProgram
        )
        pendingProgramTarget = target
        _programGeneration &+= 1
        let gen = _programGeneration
        let primary: DiscNavigationAction = emitJumpTitle
            ? .jumpTitle(titleNumber, generation: gen)
            : .programChanged(generation: gen)
        let taggedExtras: [DiscNavigationAction] = extraActions.map { act in
            switch act {
            case .selectAudio(let idx, _): return .selectAudio(idx, generation: gen)
            case .selectSubtitle(let idx, _): return .selectSubtitle(idx, generation: gen)
            default: return act
            }
        }
        return [primary] + taggedExtras
    }

    private func resolveDiscHighlightColorLocked(for button: DVDButton) -> (border: (r: UInt8, g: UInt8, b: UInt8, a: UInt8), fill: (r: UInt8, g: UInt8, b: UInt8, a: UInt8))? {
        guard button.colorGroup >= 1 && button.colorGroup <= 3,
              menuButtonSets.indices.contains(activeButtonSetIndex) else { return nil }
        let table = menuButtonSets[activeButtonSetIndex].highlightColorTable
        guard table.indices.contains(button.colorGroup - 1) else { return nil }
        let slColi = table[button.colorGroup - 1].selectColor
        guard slColi != 0 else { return nil }

        // Find the PGC CLUT (active menu/title PGC first, then current VTS or any VTS with a non-empty CLUT).
        let activeCLUT = currentPGCInfoLocked()?.clut
        let titleCLUT = vtsIFOs[currentVTS]?.pgcs[currentPGCN]?.clut
        let clut = (activeCLUT?.isEmpty == false ? activeCLUT : nil)
            ?? (titleCLUT?.isEmpty == false ? titleCLUT : nil)
            ?? vtsIFOs[currentVTS]?.pgcs.values.first(where: { !$0.clut.isEmpty })?.clut
            ?? vtsIFOs.values.flatMap(\.pgcs.values).first(where: { !$0.clut.isEmpty })?.clut
        guard let clut, clut.count == 16 else { return nil }

        // sl_coli: upper 16 bits = 4x 4-bit color indices (e2,e1,p,b), lower 16 bits = 4x 4-bit contrast (0..15).
        var bestContrast = 0
        var bestColorIdx = 0
        for nibble in 0..<4 {
            let shift = nibble * 4
            let contrast = Int((slColi >> shift) & 0x0F)
            let colorIdx = Int((slColi >> (16 + shift)) & 0x0F)
            if contrast > bestContrast {
                bestContrast = contrast
                bestColorIdx = colorIdx
            }
        }
        guard bestContrast > 0 else { return nil }

        let ycrcb = clut[bestColorIdx]
        let y = UInt8((ycrcb >> 16) & 0xFF)
        let cr = UInt8((ycrcb >> 8) & 0xFF)
        let cb = UInt8(ycrcb & 0xFF)
        let alpha = UInt8(min(255, bestContrast * 17))
        let border = BlurayMenuSource.ycrcbToPremultipliedRGBA(y: y, cr: cr, cb: cb, alpha: alpha, bt709: false)
        let fillAlpha = UInt8(min(70, Int(alpha) / 4))
        let fill = BlurayMenuSource.ycrcbToPremultipliedRGBA(y: y, cr: cr, cb: cb, alpha: fillAlpha, bt709: false)
        return (border, fill)
    }

    private func renderButtonOverlayLocked() {
        guard inMenu, !buttons.isEmpty else {
            overlay.clear()
            return
        }
        var rgba = [UInt8](repeating: 0, count: canvasWidth * canvasHeight * 4)

        for btn in buttons {
            let isSelected = (btn.index == selectedButtonIndex)
            let x1 = max(0, min(canvasWidth - 1, btn.x1))
            let y1 = max(0, min(canvasHeight - 1, btn.y1))
            let x2 = max(0, min(canvasWidth - 1, btn.x2))
            let y2 = max(0, min(canvasHeight - 1, btn.y2))
            guard x2 > x1, y2 > y1 else { continue }

            if isSelected {
                let discColors = resolveDiscHighlightColorLocked(for: btn)
                let fill = discColors?.fill ?? (r: 46, g: 28, b: 6, a: 50)
                let border = discColors?.border ?? (r: 245, g: 166, b: 35, a: 240)
                fillRect(&rgba, x1: x1, y1: y1, x2: x2, y2: y2, r: fill.r, g: fill.g, b: fill.b, a: fill.a)
                strokeRect(&rgba, x1: x1, y1: y1, x2: x2, y2: y2, thickness: 3, r: border.r, g: border.g, b: border.b, a: border.a)
                let dotR = max(3, min(6, (y2 - y1) / 6))
                let cx = min(x2 - dotR - 2, x1 + dotR + 8)
                let cy = (y1 + y2) / 2
                fillRect(&rgba, x1: cx - dotR, y1: cy - dotR, x2: cx + dotR, y2: cy + dotR, r: border.r, g: border.g, b: border.b, a: border.a)
            } else {
                // Subtle 1px outline for unselected buttons.
                strokeRect(&rgba, x1: x1, y1: y1, x2: x2, y2: y2, thickness: 1, r: 90, g: 90, b: 95, a: 100)
            }
        }
        overlay.updateCanvas(width: canvasWidth, height: canvasHeight, rgba: Data(rgba))
    }

    private func fillRect(_ buf: inout [UInt8], x1: Int, y1: Int, x2: Int, y2: Int, r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        let sx = max(0, x1), ex = min(canvasWidth - 1, x2)
        let sy = max(0, y1), ey = min(canvasHeight - 1, y2)
        guard sx <= ex, sy <= ey else { return }
        for y in sy...ey {
            for x in sx...ex {
                let idx = (y * canvasWidth + x) * 4
                buf[idx] = r
                buf[idx + 1] = g
                buf[idx + 2] = b
                buf[idx + 3] = a
            }
        }
    }

    private func strokeRect(_ buf: inout [UInt8], x1: Int, y1: Int, x2: Int, y2: Int, thickness: Int, r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        let t = max(1, thickness)
        fillRect(&buf, x1: x1, y1: y1, x2: x2, y2: min(y2, y1 + t - 1), r: r, g: g, b: b, a: a)
        fillRect(&buf, x1: x1, y1: max(y1, y2 - t + 1), x2: x2, y2: y2, r: r, g: g, b: b, a: a)
        fillRect(&buf, x1: x1, y1: y1, x2: min(x2, x1 + t - 1), y2: y2, r: r, g: g, b: b, a: a)
        fillRect(&buf, x1: max(x1, x2 - t + 1), y1: y1, x2: x2, y2: y2, r: r, g: g, b: b, a: a)
    }
}
