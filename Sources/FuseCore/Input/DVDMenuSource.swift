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
        command: [UInt8]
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
    }
}

/// Parses MPEG-2 Program Stream PCI NAV packets (`0x000001BF` private_stream_2, substream ID `0x00`).
public enum DVDNavPackParser {
    /// Scans `data` for the first valid PCI NAV packet and returns its parsed buttons.
    public static func parse(packet data: Data) -> [DVDButton] {
        let bytes = [UInt8](data)
        return parse(bytes: bytes)
    }

    /// Scans `data` for all PCI NAV packets and returns the first non-empty button set found.
    public static func parseFirstButtonSet(in data: Data) -> [DVDButton] {
        let bytes = [UInt8](data)
        return parse(bytes: bytes)
    }

    private static func parse(bytes: [UInt8]) -> [DVDButton] {
        guard bytes.count >= 0x8E + 7 else { return [] }
        var i = 0
        while i + 7 < bytes.count {
            if bytes[i] == 0x00 && bytes[i + 1] == 0x00 && bytes[i + 2] == 0x01 && bytes[i + 3] == 0xBF {
                let pesLen = (Int(bytes[i + 4]) << 8) | Int(bytes[i + 5])
                let substreamID = bytes[i + 6]
                let pciStart = i + 7
                let pesEnd = min(bytes.count, i + 6 + pesLen)
                let pciEnd = min(pesEnd, pciStart + 980)
                if substreamID == 0x00, pesLen >= 1 + 0x8E, pciStart + 0x8E <= pciEnd {
                    let buttons = parsePCI(bytes: bytes, pciStart: pciStart, pciEnd: pciEnd)
                    if !buttons.isEmpty {
                        return buttons
                    }
                }
                i += max(4, pesLen > 0 ? 6 + pesLen : 4)
            } else {
                i += 1
            }
        }
        return []
    }

    private static func parsePCI(bytes: [UInt8], pciStart: Int, pciEnd: Int) -> [DVDButton] {
        // hli_gi starts at pciStart + 0x60 (96).
        let hliStart = pciStart + 0x60
        guard hliStart + 46 <= pciEnd else { return [] }

        let hliSS = (Int(bytes[hliStart]) << 8) | Int(bytes[hliStart + 1])
        // btn_ns is at hliStart + 17 (6-bit button count, 0..36).
        let rawBtnCount = Int(bytes[hliStart + 17] & 0x3F)
        let btnCount = min(rawBtnCount, 36)
        guard btnCount > 0, (hliSS & 0x03) != 0 else { return [] }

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
                command: cmd
            ))
        }
        return buttons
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

/// Pure-Swift DVD Virtual Machine interpreter (16 GPRMs + 24 SPRMs).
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

        let opType = (command[0] >> 5) & 0x07

        switch opType {
        case 0:
            // Special: NOP (0), Goto (1), Break (2), SetTmpPML (3).
            let cmpOp = command[0] & 0x0F
            guard evaluateCondition(cmpOp: cmpOp, command: command, immBitInByte0: true) else {
                return .none
            }
            let subOp = command[1] & 0x0F
            if subOp == 3 {
                // SetTmpPML: parental level in command[6] & 0x0F
                sprms[13] = UInt16(command[6] & 0x0F)
            }
            return .none

        case 1:
            // Link / Jump / Call: cmd[0] = [001][direct/jump:1][cmp:4], cmd[1] = [cmp_imm?][000][subOp:4]
            let cmpOp = command[0] & 0x0F
            let isJumpOrCall = (command[0] & 0x10) != 0
            let subOp = command[1] & 0x0F
            guard evaluateCondition(cmpOp: cmpOp, command: command, immBitInByte0: false) else {
                return .none
            }
            return executeLinkJumpCall(subOp: subOp, isJumpOrCall: isJumpOrCall, command: command)

        case 2:
            // System Set: SetSTN (1), SetNVTMR (2), SetGPRMMD (3), SetAMXMD (4), SetHL_BTN (6)
            let cmpOp = command[0] & 0x0F
            guard evaluateCondition(cmpOp: cmpOp, command: command, immBitInByte0: true) else {
                return .none
            }
            let subOp = command[1] & 0x0F
            return executeSetSystem(subOp: subOp, isImmediate: (command[0] & 0x10) != 0, command: command)

        case 3:
            // Set GPRM (and optional Set+Link when link sub-op in command[1] & 0x0F or command[7] is non-zero).
            let cmpOp = command[1] & 0x0F
            guard evaluateCondition(cmpOp: cmpOp, command: command, immBitInByte0: false) else {
                return .none
            }
            executeSetGPRM(command: command)
            return .none

        case 4, 5:
            // SetSystem + Link
            let cmpOp = command[0] & 0x0F
            guard evaluateCondition(cmpOp: cmpOp, command: command, immBitInByte0: true) else {
                return .none
            }
            let streamAction = executeSetSystem(subOp: command[1] & 0x0F, isImmediate: (command[0] & 0x10) != 0, command: command)
            if opType == 5 {
                let linkAction = executeLinkJumpCall(subOp: command[7] & 0x0F, isJumpOrCall: false, command: command)
                if linkAction != .none { return linkAction }
            }
            return streamAction

        case 6, 7:
            // SetGPRM + Link
            let cmpOp = command[1] & 0x0F
            guard evaluateCondition(cmpOp: cmpOp, command: command, immBitInByte0: false) else {
                return .none
            }
            executeSetGPRM(command: command)
            if opType == 7 {
                let linkAction = executeLinkJumpCall(subOp: command[7] & 0x0F, isJumpOrCall: false, command: command)
                if linkAction != .none { return linkAction }
            }
            return .none

        default:
            return .none
        }
    }

    /// Executes a sequence of 8-byte commands, supporting Goto/Break and stopping on Jump/Link/Resume.
    @discardableResult
    public func executeProgram(_ commands: [[UInt8]]) -> DVDVMAction {
        var lastAction: DVDVMAction = .none
        var pc = 0
        var steps = 0
        while pc < commands.count && steps < 256 {
            steps += 1
            let cmd = commands[pc]
            guard cmd.count == 8 else { pc += 1; continue }
            let opType = (cmd[0] >> 5) & 0x07
            if opType == 0 {
                let cmpOp = cmd[0] & 0x0F
                if evaluateCondition(cmpOp: cmpOp, command: cmd, immBitInByte0: true) {
                    let subOp = cmd[1] & 0x0F
                    if subOp == 1 {
                        let target = Int(cmd[7])
                        if target >= 1 && target <= commands.count {
                            pc = target - 1
                            continue
                        }
                    } else if subOp == 2 {
                        break
                    }
                }
            }
            let action = execute(cmd)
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

    private func readRegisterOrImm(code: UInt8) -> UInt16 {
        if (code & 0x80) != 0 {
            let idx = Int(code & 0x1F)
            return idx < sprms.count ? sprms[idx] : 0
        } else {
            let idx = Int(code & 0x0F)
            return gprms[idx]
        }
    }

    private func evaluateCondition(cmpOp: UInt8, command: [UInt8], immBitInByte0: Bool) -> Bool {
        guard cmpOp != 0 else { return true }
        let lhs = readRegisterOrImm(code: command[2])
        let isImm = immBitInByte0 ? ((command[0] & 0x10) != 0) : ((command[1] & 0x80) != 0)
        let rhs: UInt16 = isImm
            ? ((UInt16(command[6]) << 8) | UInt16(command[7]))
            : readRegisterOrImm(code: command[3])

        switch cmpOp {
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

    private func executeLinkJumpCall(subOp: UInt8, isJumpOrCall: Bool, command: [UInt8]) -> DVDVMAction {
        switch subOp {
        case 1:
            // LinkSIns: LinkNoLink(0), LinkTopC(1), LinkNextC(2), LinkPrevC(3), LinkTopPG(5),
            // LinkNextPG(6), LinkPrevPG(7), LinkTopPGC(9), LinkNextPGC(10), LinkPrevPGC(11),
            // LinkGoUpPGC(12), LinkTailPGC(13), RSM(16).
            let ins = command[7] & 0x1F
            switch ins {
            case 16: return .resume
            case 1, 2, 3, 5, 6, 7: return .linkChapter(Int(ins))
            case 9, 10, 11, 12, 13: return .linkPGCN(currentPGCNOrDefault(ins))
            default: return .none
            }
        case 2: // JumpTT
            return .jumpTitle(Int(command[5] & 0x7F))
        case 3: // JumpVTS_TT
            return .jumpVTSTitle(vts: Int(command[4]), title: Int(command[5] & 0x7F))
        case 4: // LinkPGCN
            let pgcn = ((Int(command[6]) & 0x7F) << 8) | Int(command[7])
            return .linkPGCN(pgcn)
        case 5: // JumpVTS_PTT (if isJumpOrCall) or LinkPTT
            let ptt = ((Int(command[6]) & 0x03) << 8) | Int(command[7])
            if isJumpOrCall {
                return .jumpVTSTitle(vts: Int(command[4]), title: Int(command[5] & 0x7F))
            }
            return .linkChapter(ptt)
        case 6: // JumpSS (if isJumpOrCall) or LinkPGN
            if isJumpOrCall {
                let domain = Int((command[5] >> 6) & 0x03)
                let id = Int(command[5] & 0x3F)
                return .jumpMenu(domain: domain, id: id)
            }
            return .linkChapter(Int(command[7] & 0x7F))
        case 7: // LinkCN
            return .linkChapter(Int(command[7]))
        case 8: // CallSS
            let domain = Int(command[5] & 0x0F)
            let id = Int(command[3])
            return .jumpMenu(domain: domain, id: id)
        default:
            return .none
        }
    }

    private func currentPGCNOrDefault(_ ins: UInt8) -> Int {
        Int(ins)
    }

    private func executeSetSystem(subOp: UInt8, isImmediate: Bool, command: [UInt8]) -> DVDVMAction {
        switch subOp {
        case 1: // SetSTN
            var audio: Int?
            var subtitle: Int?
            if (command[3] & 0x80) != 0 {
                let a = isImmediate ? Int(command[3] & 0x07) : Int(readRegisterOrImm(code: command[3] & 0x0F) & 0x07)
                audio = a
                sprms[1] = UInt16(a)
            }
            if (command[4] & 0x80) != 0 {
                let s = isImmediate ? Int(command[4] & 0x3F) : Int(readRegisterOrImm(code: command[4] & 0x0F) & 0x3F)
                subtitle = s
                sprms[2] = UInt16(s)
            }
            if (command[5] & 0x80) != 0 {
                let angle = isImmediate ? Int(command[5] & 0x0F) : Int(readRegisterOrImm(code: command[5] & 0x0F) & 0x0F)
                sprms[3] = UInt16(angle)
            }
            return .setStreams(audio: audio, subtitle: subtitle)
        case 6: // SetHL_BTN
            let btn = isImmediate ? Int(command[4] & 0x3F) : Int(readRegisterOrImm(code: command[4] & 0x0F) & 0x3F)
            sprms[8] = UInt16((btn & 0x3F) << 10)
            return .none
        default:
            return .none
        }
    }

    private func executeSetGPRM(command: [UInt8]) {
        let dstIdx = Int(command[3] & 0x0F)
        let isImmediate = (command[0] & 0x10) != 0
        let rhs: UInt16 = isImmediate
            ? ((UInt16(command[4]) << 8) | UInt16(command[5]))
            : readRegisterOrImm(code: command[5])
        let lhs = gprms[dstIdx]
        let setOp = command[0] & 0x0F

        switch setOp {
        case 1: gprms[dstIdx] = rhs // assign
        case 2: // swap
            if !isImmediate {
                let srcIdx = Int(command[5] & 0x0F)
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

/// Pure-Swift interactive DVD menu and VM engine backed by `VIDEO_TS` IFO/VOB files.
public final class DVDMenuSource: ByteSource, DiscMenuController, @unchecked Sendable {
    private let lock = NSLock()
    private let videoTSURL: URL
    private let vm = DVDVMInterpreter()

    private var menuVOBs: [String] = []
    private var titleVOBSets: [Int: [String]] = [:]
    private var activeSource: ConcatSource?
    private var buttons: [DVDButton] = []
    private var selectedButtonIndex: Int = 1 // 1-based
    private var inMenu: Bool = false
    private var currentTitle: Int = 1
    private var currentVTS: Int = 1
    private var currentPGCN: Int = 1
    private var lastAction: DVDVMAction = .none
    private var cancelled = false
    private var programChangeHandler: ((DiscNavigationAction) -> Void)?

    public private(set) var canvasWidth = 720
    public private(set) var canvasHeight = 480

    public let overlay = DiscMenuOverlay()

    public var isInteractiveStream: Bool { true }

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
            scanMenuButtons(from: menuVOBs)
            if let menuSrc = try? ConcatSource(paths: menuVOBs) {
                activeSource = menuSrc
                inMenu = !buttons.isEmpty
            }
        }
        if activeSource == nil, let firstTitle = titleVOBSets.keys.sorted().first, let paths = titleVOBSets[firstTitle] {
            activeSource = try ConcatSource(paths: paths)
            currentVTS = firstTitle
            inMenu = false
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
        lock.unlock()
        guard !cancelledNow else { throw HTTPSourceError.cancelled }
        guard let src else { return Data() }
        return try src.read(at: offset, count: count)
    }

    public func cancel() {
        lock.lock()
        cancelled = true
        let src = activeSource
        lock.unlock()
        src?.cancel()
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
                    }
                }

            case .activate:
                if inMenu, let current = currentButtonLocked() {
                    let action = vm.execute(current.command)
                    emitted.append(contentsOf: applyVMActionLocked(action))
                }

            case .menu, .popupMenu:
                if openTopMenuLocked() {
                    emitted.append(.programChanged)
                }

            case .back:
                if !inMenu, openTopMenuLocked() {
                    emitted.append(.programChanged)
                }

            case .digit(let d):
                if inMenu, d >= 1, d <= buttons.count {
                    selectedButtonIndex = d
                    vm.setSPRM(8, value: UInt16(d << 10))
                    renderButtonOverlayLocked()
                    if let btn = currentButtonLocked() {
                        let action = vm.execute(btn.command)
                        emitted.append(contentsOf: applyVMActionLocked(action))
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
        lock.lock()
        defer { lock.unlock() }
        guard inMenu, !buttons.isEmpty else { return }
        if let hit = hitTestLocked(normalizedX: normalizedX, normalizedY: normalizedY),
           hit.index != selectedButtonIndex {
            selectedButtonIndex = hit.index
            vm.setSPRM(8, value: UInt16(hit.index << 10))
            renderButtonOverlayLocked()
        }
    }

    public func mouseClicked(normalizedX: Double, normalizedY: Double) {
        var emitted: [DiscNavigationAction] = []
        var handler: ((DiscNavigationAction) -> Void)?
        lock.lock()
        if inMenu, !buttons.isEmpty, let hit = hitTestLocked(normalizedX: normalizedX, normalizedY: normalizedY) {
            selectedButtonIndex = hit.index
            vm.setSPRM(8, value: UInt16(hit.index << 10))
            renderButtonOverlayLocked()
            let action = vm.execute(hit.command)
            emitted.append(contentsOf: applyVMActionLocked(action))
            handler = programChangeHandler
        }
        lock.unlock()
        if let handler {
            for action in emitted { handler(action) }
        }
    }

    public func openTopMenu() {
        var switched = false
        var handler: ((DiscNavigationAction) -> Void)?
        lock.lock()
        switched = openTopMenuLocked()
        handler = programChangeHandler
        lock.unlock()
        if switched {
            handler?(.programChanged)
        }
    }

    public func openPopupMenu() {
        openTopMenu()
    }

    // MARK: - Disc Scanning & Overlay Rendering

    private func discoverDiscStructure() throws {
        let fm = FileManager.default
        let files = try fm.contentsOfDirectory(atPath: videoTSURL.path)
        var menus: [(order: Int, path: String)] = []
        var sets: [Int: [(part: Int, path: String)]] = [:]

        let menuPattern = try! NSRegularExpression(pattern: "^(?:VIDEO_TS|VTS_([0-9]{2})_0)\\.VOB$", options: .caseInsensitive)
        let titlePattern = try! NSRegularExpression(pattern: "^VTS_([0-9]{2})_([1-9][0-9]*)\\.VOB$", options: .caseInsensitive)

        for file in files {
            let full = videoTSURL.appendingPathComponent(file).path
            guard let attrs = try? fm.attributesOfItem(atPath: full),
                  let fsize = (attrs[.size] as? NSNumber)?.int64Value, fsize > 0 else { continue }
            let range = NSRange(file.startIndex..., in: file)
            if let m = menuPattern.firstMatch(in: file, range: range) {
                let order: Int
                if m.range(at: 1).location != NSNotFound, let r = Range(m.range(at: 1), in: file), let vts = Int(file[r]) {
                    order = vts
                } else {
                    order = 0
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

    private func scanMenuButtons(from paths: [String]) {
        for path in paths {
            guard let handle = FileHandle(forReadingAtPath: path) else { continue }
            defer { try? handle.close() }
            // Read up to 4 MiB of the menu VOB to locate PCI NAV packets.
            let chunk = (try? handle.read(upToCount: 4 << 20)) ?? Data()
            let found = DVDNavPackParser.parseFirstButtonSet(in: chunk)
            if !found.isEmpty {
                buttons = found
                selectedButtonIndex = 1
                return
            }
        }
    }

    @discardableResult
    private func openTopMenuLocked() -> Bool {
        guard !menuVOBs.isEmpty else { return false }
        if buttons.isEmpty {
            scanMenuButtons(from: menuVOBs)
        }
        if let menuSrc = try? ConcatSource(paths: menuVOBs) {
            activeSource = menuSrc
            inMenu = true
            renderButtonOverlayLocked()
            return true
        }
        return false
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

    private func applyVMActionLocked(_ action: DVDVMAction) -> [DiscNavigationAction] {
        lastAction = action
        switch action {
        case .jumpTitle(let title):
            currentTitle = max(1, title)
            let vts = titleVOBSets[currentTitle] != nil ? currentTitle : (titleVOBSets.keys.sorted().first ?? 1)
            switchToTitleVTSLocked(vts)
            return [.jumpTitle(currentTitle)]
        case .jumpVTSTitle(let vts, let title):
            currentTitle = max(1, title)
            let targetVTS = vts > 0 ? vts : currentVTS
            switchToTitleVTSLocked(targetVTS)
            return [.jumpTitle(currentTitle)]
        case .jumpMenu(_, _):
            return openTopMenuLocked() ? [.programChanged] : []
        case .linkPGCN(let pgcn):
            currentPGCN = max(1, pgcn)
            return [.programChanged]
        case .linkChapter:
            return [.programChanged]
        case .setStreams(let audio, let subtitle):
            var out: [DiscNavigationAction] = []
            if let audio { out.append(.selectAudio(audio)) }
            if let subtitle { out.append(.selectSubtitle(subtitle >= 62 ? nil : subtitle)) }
            return out
        case .resume:
            switchToTitleVTSLocked(currentVTS)
            return [.programChanged]
        case .none:
            return []
        }
    }

    private func switchToTitleVTSLocked(_ vts: Int) {
        guard let paths = titleVOBSets[vts] ?? titleVOBSets.values.first,
              let src = try? ConcatSource(paths: paths) else { return }
        currentVTS = vts
        activeSource = src
        inMenu = false
        overlay.clear()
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
                // Translucent amber fill (premultiplied: RGB * A).
                fillRect(&rgba, x1: x1, y1: y1, x2: x2, y2: y2, r: 46, g: 28, b: 6, a: 50)
                // Crisp 3px amber highlight border.
                strokeRect(&rgba, x1: x1, y1: y1, x2: x2, y2: y2, thickness: 3, r: 245, g: 166, b: 35, a: 240)
                // Small active indicator dot on the left inside the button.
                let dotR = max(3, min(6, (y2 - y1) / 6))
                let cx = min(x2 - dotR - 2, x1 + dotR + 8)
                let cy = (y1 + y2) / 2
                fillRect(&rgba, x1: cx - dotR, y1: cy - dotR, x2: cx + dotR, y2: cy + dotR, r: 245, g: 166, b: 35, a: 240)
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
