import Foundation

public enum ClosedCaptionSelection: Int, CaseIterable, Codable, Sendable {
    case off, cc1, cc2, cc3, cc4
    case service1 = 101, service2, service3, service4, service5, service6

    public var title: String {
        switch self {
        case .off: "关"
        case .cc1, .cc2, .cc3, .cc4: "CEA-608 CC\(rawValue)"
        default: "CEA-708 服务 \(rawValue - 100)"
        }
    }
}

enum CaptionPresentation: Equatable {
    case empty
    case analog(String)
    case digital([Caption708Cue])

    var text: String {
        switch self {
        case .empty: ""
        case .analog(let text): text
        case .digital(let windows):
            windows.sorted { ($0.anchorY, $0.anchorX, $0.priority, $0.id) < ($1.anchorY, $1.anchorX, $1.priority, $1.id) }
                .map(\.text).filter { !$0.isEmpty }.joined(separator: "\n")
        }
    }

    var hasFlashing: Bool {
        switch self {
        case .empty, .analog: false
        case .digital(let windows): windows.contains(where: \.hasFlashing)
        }
    }
}

/// Decodes ATSC A/53 caption triplets after their associated pictures are in presentation order.
struct ClosedCaptionDecoder {
    var selection: ClosedCaptionSelection
    private var analog = Caption608()
    private var digital = Caption708()

    init(selection: ClosedCaptionSelection) { self.selection = selection }

    var nextDelayTime: Double? { selection.rawValue > 100 ? digital.nextDelayTime : nil }

    mutating func push(_ bytes: Data, at time: Double = 0) -> CaptionPresentation {
        guard selection != .off else { return .empty }
        let b = [UInt8](bytes.prefix(192))
        if b.count >= 3 {
            for i in stride(from: 0, through: b.count - 3, by: 3) where b[i] & 4 != 0 {
                let type = b[i] & 3
                if selection.rawValue < 100, type <= 1 {
                    analog.push(field: Int(type), first: b[i + 1], second: b[i + 2], channel: selection.rawValue)
                } else if selection.rawValue > 100, type >= 2 {
                    digital.push(isStart: type == 3, first: b[i + 1], second: b[i + 2], service: selection.rawValue - 100, at: time)
                }
            }
        }
        return currentPresentation
    }

    mutating func advance(to time: Double) -> [(time: Double, presentation: CaptionPresentation)] {
        guard selection.rawValue > 100 else { return [] }
        return digital.advance(to: time).map { ($0.time, $0.windows.isEmpty ? .empty : .digital($0.windows)) }
    }

    var currentPresentation: CaptionPresentation {
        if selection == .off { return .empty }
        if selection.rawValue < 100 {
            let text = analog.text
            return text.isEmpty ? .empty : .analog(text)
        }
        let visible = digital.visibleWindows
        return visible.isEmpty ? .empty : .digital(visible)
    }
}

private struct Caption608 {
    private enum Mode { case pop, paint, roll }
    private var displayed = ""
    private var pending = ""
    private var mode: Mode = .pop
    private var rollRows = 2
    private var fields = [0, 0]
    private var priorCommand: UInt16?
    private var lastRow: Int?
    private static let rows = [11, 1, 3, 12, 14, 5, 7, 9]
    private static let special = Array("®°½¿™¢£♪à èâêîôû")
    private static let changed: [UInt8: Character] = [42: "á", 92: "é", 94: "í", 95: "ó", 96: "ú",
        123: "ç", 124: "÷", 125: "Ñ", 126: "ñ", 127: "█"]

    var text: String { displayed.trimmingCharacters(in: .whitespacesAndNewlines) }

    mutating func push(field: Int, first: UInt8, second: UInt8, channel: Int) {
        guard (channel - 1) / 2 == field, first.nonzeroBitCount % 2 == 1, second.nonzeroBitCount % 2 == 1 else { return }
        let a = first & 0x7F, b = second & 0x7F
        if (0x10...0x1F).contains(a) { fields[field] = Int(a >> 3 & 1) }
        guard fields[field] == (channel - 1) % 2 else { return }
        if (0x10...0x1F).contains(a) {
            let code = UInt16(a) << 8 | UInt16(b)
            if priorCommand == code { priorCommand = nil; return }
            priorCommand = code
            switch (a & 0x17, b) {
            case (0x14, 0x20), (0x15, 0x20): mode = .pop
            case (0x14, 0x21), (0x15, 0x21): edit { if !$0.isEmpty { $0.removeLast() } }
            case (0x14, 0x25...0x27), (0x15, 0x25...0x27):
                if mode != .roll { displayed = ""; pending = "" }
                mode = .roll; rollRows = Int(b - 0x23)
            case (0x14, 0x29), (0x15, 0x29): mode = .paint
            case (0x14, 0x2C), (0x15, 0x2C): displayed = ""
            case (0x14, 0x2D), (0x15, 0x2D):
                newline()
                if mode == .roll {
                    displayed = displayed.split(separator: "\n", omittingEmptySubsequences: false)
                        .suffix(rollRows).joined(separator: "\n")
                }
            case (0x14, 0x2E), (0x15, 0x2E): pending = ""
            case (0x14, 0x2F), (0x15, 0x2F):
                swap(&displayed, &pending); mode = .pop; lastRow = nil
            case (0x11, 0x20...0x2F): edit { $0.append(" ") }
            case (0x11, 0x30...0x3F): edit { $0.append(Self.special[Int(b - 0x30)]) }
            case (_, 0x40...0x7F):
                let row = Self.rows[Int(a & 7)] + Int(b >> 5 & 1)
                if let lastRow, row != lastRow, mode != .roll { newline() }
                lastRow = row
            default: break
            }
        } else {
            priorCommand = nil
            for value in [a, b] where value >= 0x20 {
                let character = Self.changed[value] ?? Character(UnicodeScalar(value))
                edit { $0.append(character) }
            }
        }
    }

    private mutating func newline() { edit { if !$0.hasSuffix("\n"), !$0.isEmpty { $0.append("\n") } } }
    private mutating func edit(_ body: (inout String) -> Void) {
        if mode == .pop {
            if pending.count < 512 { body(&pending) }
        } else if displayed.count < 512 { body(&displayed) }
    }
}

private struct Caption708 {
    private var windows = [Caption708Window?](repeating: nil, count: 8)
    private var active = 0
    private var packet: [UInt8] = []
    private var payloadSize = 0
    private var sequence: UInt8?
    private var delayUntil: Double?
    private var delayedCommands: [UInt8] = []
    private var pendingHighSurrogate: UInt16?
    private static let maxDelayedBytes = 4096
    private static let extended: [UInt8: Character] = [0x20:" ", 0x21:" ", 0x25:"…", 0x2A:"Š", 0x2C:"Œ",
        0x30:"█", 0x31:"‘", 0x32:"’", 0x33:"“", 0x34:"”", 0x35:"•", 0x39:"™", 0x3A:"š", 0x3C:"œ", 0x3D:"℠", 0x3F:"Ÿ"]

    var visibleWindows: [Caption708Cue] { windows.compactMap { $0?.visible == true ? $0?.cue : nil } }
    var nextDelayTime: Double? { delayedCommands.isEmpty ? nil : delayUntil }

    mutating func push(isStart: Bool, first: UInt8, second: UInt8, service: Int, at time: Double) {
        if isStart {
            let next = first >> 6, size = first & 0x3F
            if let sequence, (sequence + 1) & 3 != next {
                resetServiceState()
            }
            sequence = next
            payloadSize = 2 * (size == 0 ? 64 : Int(size)) - 1
            packet = [second]
        } else {
            guard payloadSize > 0, packet.count + 2 <= payloadSize else { return }
            packet += [first, second]
        }
        guard packet.count == payloadSize else { return }
        let blocks = packet
        packet.removeAll(keepingCapacity: true); payloadSize = 0
        var cursor = 0
        while cursor < blocks.count {
            let header = blocks[cursor]
            cursor += 1
            var number = Int(header >> 5)
            let length = Int(header & 31)
            if number == 7 {
                guard cursor < blocks.count else { break }
                number = Int(blocks[cursor] & 63)
                cursor += 1
            }
            guard length <= blocks.count - cursor else { break }
            if number == service, length > 0 {
                consume(Array(blocks[cursor..<cursor + length]), at: time)
            }
            cursor += length
        }
    }

    mutating func advance(to time: Double) -> [(time: Double, windows: [Caption708Cue])] {
        var steps: [(time: Double, windows: [Caption708Cue])] = []
        while let due = delayUntil, time >= due {
            let queued = delayedCommands
            delayedCommands.removeAll(keepingCapacity: true)
            delayUntil = nil
            if !queued.isEmpty {
                consumeImmediate(queued, at: due)
            }
            steps.append((due, visibleWindows))
        }
        return steps
    }

    private mutating func resetServiceState() {
        windows = [Caption708Window?](repeating: nil, count: 8)
        active = 0
        delayUntil = nil
        delayedCommands.removeAll(keepingCapacity: true)
        pendingHighSurrogate = nil
    }

    private mutating func consume(_ commands: [UInt8], at time: Double) {
        _ = advance(to: time)
        if delayUntil != nil {
            enqueueOrCancelDelay(commands, at: time)
        } else {
            consumeImmediate(commands, at: time)
        }
    }

    private mutating func enqueueOrCancelDelay(_ commands: [UInt8], at time: Double) {
        var index = 0
        while index < commands.count {
            guard let end = Self.nextCommandEnd(in: commands, from: index) else { break }
            let code = commands[index]
            if code == 0x8E { // DLC: cancel active delay and flush queued commands immediately
                delayUntil = nil
                let queued = delayedCommands
                delayedCommands.removeAll(keepingCapacity: true)
                if !queued.isEmpty { consumeImmediate(queued, at: time) }
                let rest = Array(commands[end...])
                if !rest.isEmpty { consume(rest, at: time) }
                return
            } else if code == 0x8F { // RST: reset clears delay queue
                resetServiceState()
                let rest = Array(commands[end...])
                if !rest.isEmpty { consumeImmediate(rest, at: time) }
                return
            } else if delayedCommands.count + (end - index) <= Self.maxDelayedBytes {
                delayedCommands.append(contentsOf: commands[index..<end])
            }
            index = end
        }
    }

    private static func nextCommandEnd(in commands: [UInt8], from index: Int) -> Int? {
        guard index < commands.count else { return nil }
        let code = commands[index]
        var cur = index + 1
        func need(_ n: Int) -> Int? { cur + n <= commands.count ? cur + n : nil }
        switch code {
        case 0x10:
            guard cur < commands.count else { return nil }
            let ext = commands[cur]; cur += 1
            switch ext {
            case 0...7: return cur
            case 8...15: return need(1)
            case 16...23: return need(2)
            case 24...31: return need(3)
            case 0x80...0x87: return need(4)
            case 0x88...0x8F: return need(5)
            case 0x90...0x9F:
                guard cur < commands.count else { return nil }
                let size = Int(commands[cur] & 63); cur += 1
                return need(size)
            default: return cur
            }
        case 0x11...0x17: return need(1)
        case 0x18...0x1F: return need(2)
        case 0x88...0x8D: return need(1)
        case 0x90, 0x92: return need(2)
        case 0x91: return need(3)
        case 0x97: return need(4)
        case 0x98...0x9F: return need(6)
        default: return cur
        }
    }

    private mutating func consumeImmediate(_ commands: [UInt8], at time: Double) {
        var index = 0
        func take(_ count: Int) -> [UInt8]? {
            guard count <= commands.count - index else { index = commands.count; return nil }
            let values = Array(commands[index..<index + count]); index += count
            return values
        }
        while let code = take(1)?.first {
            switch code {
            case 0x08: windows[active]?.backspace()
            case 0x0C: windows[active]?.clear()
            case 0x0D: windows[active]?.newline()
            case 0x0E: windows[active]?.clearLine()
            case 0x10:
                guard let extensionCode = take(1)?.first else { return }
                switch extensionCode {
                case 0...7: break
                case 8...15: _ = take(1)
                case 16...23: _ = take(2)
                case 24...31: _ = take(3)
                case 0x20...0x7F: if let symbol = Self.extended[extensionCode] { windows[active]?.append(symbol) }
                case 0x80...0x87: _ = take(4)
                case 0x88...0x8F: _ = take(5)
                case 0x90...0x9F: if let size = take(1)?.first { _ = take(Int(size & 63)) }
                case 0xA0: windows[active]?.append("㏄")
                default: break
                }
            case 0x11...0x17:
                pendingHighSurrogate = nil
                _ = take(1)
            case 0x18: // P16: 2-byte Unicode / UTF-16BE character
                guard let bytes = take(2) else { return }
                let unit = (UInt16(bytes[0]) << 8) | UInt16(bytes[1])
                if (0xD800...0xDBFF).contains(unit) {
                    pendingHighSurrogate = unit
                } else if (0xDC00...0xDFFF).contains(unit), let hi = pendingHighSurrogate {
                    pendingHighSurrogate = nil
                    let cp = 0x10000 + (UInt32(hi - 0xD800) << 10) + UInt32(unit - 0xDC00)
                    if let scalar = UnicodeScalar(cp) { windows[active]?.append(Character(scalar)) }
                } else {
                    pendingHighSurrogate = nil
                    if unit != 0, let scalar = UnicodeScalar(unit) { windows[active]?.append(Character(scalar)) }
                }
            case 0x19...0x1F:
                pendingHighSurrogate = nil
                _ = take(2)
            case 0x20...0x7F:
                pendingHighSurrogate = nil
                windows[active]?.append(code == 0x7F ? "♪" : Character(UnicodeScalar(code)))
            case 0x80...0x87:
                let id = Int(code - 0x80)
                if windows[id] != nil { active = id }
            case 0x88...0x8C:
                guard let mask = take(1)?.first else { return }
                for id in 0..<8 where mask & (1 << id) != 0 {
                    switch code {
                    case 0x88: windows[id]?.clear()
                    case 0x89: windows[id]?.visible = true
                    case 0x8A: windows[id]?.visible = false
                    case 0x8B: if let visible = windows[id]?.visible { windows[id]?.visible = !visible }
                    default: windows[id] = nil
                    }
                }
            case 0x8D:
                guard let tenths = take(1)?.first else { return }
                delayUntil = time + Double(tenths) * 0.1
                let rest = Array(commands[index...])
                if !rest.isEmpty { enqueueOrCancelDelay(rest, at: time) }
                return
            case 0x8E:
                delayUntil = nil
                delayedCommands.removeAll(keepingCapacity: true)
            case 0x8F:
                resetServiceState()
            case 0x90:
                guard let values = take(2) else { return }
                windows[active]?.pen.setAttributes(values[0], values[1])
            case 0x91:
                guard let values = take(3) else { return }
                windows[active]?.pen.setColors(values[0], values[1], values[2])
            case 0x92:
                guard let values = take(2) else { return }
                windows[active]?.setPosition(row: Int(values[0] & 15), column: Int(values[1] & 63))
            case 0x97:
                guard let values = take(4) else { return }
                windows[active]?.setStyle(.init(values[0], values[1], values[2]))
            case 0x98...0x9F:
                guard let values = take(6) else { return }
                active = Int(code - 0x98)
                var window = windows[active] ?? Caption708Window(id: active)
                window.define(values)
                windows[active] = window
            case 0xA0...0xFF: windows[active]?.append(Character(UnicodeScalar(code)))
            default: break
            }
        }
    }
}

enum CaptionUserData {
    /// H.26x user_data_registered_itu_t_t35, including RBSP emulation-prevention removal.
    static func triplets(in units: [Data], hevc: Bool) -> Data? {
        var captions = Data()
        for unit in units {
            guard let first = unit.first, unit.count <= 64 * 1024 else { continue }
            let type = hevc ? first >> 1 & 63 : first & 31
            guard hevc ? type == 39 || type == 40 : type == 6 else { continue }
            var payload: [UInt8] = []
            var zeros = 0
            for value in unit.dropFirst(hevc ? 2 : 1) {
                if zeros >= 2 && value == 3 { zeros = 0; continue }
                payload.append(value)
                zeros = value == 0 ? zeros + 1 : 0
            }
            var cursor = 0
            func extendedValue() -> Int? {
                var result = 0
                while cursor < payload.count {
                    let value = payload[cursor]; cursor += 1; result += Int(value)
                    if value != 255 { return result }
                }
                return nil
            }
            while let tag = extendedValue(), let size = extendedValue(), size <= payload.count - cursor {
                if tag == 4, size >= 9 {
                    let d = payload[cursor..<cursor + size]
                    let signature: [UInt8] = [0xB5, 0, 0x31, 0x47, 0x41, 0x39, 0x34, 3]
                    if d.starts(with: signature), size >= 10, payload[cursor + 8] & 0x40 != 0 {
                        let count = Int(payload[cursor + 8] & 31) * 3
                        if count <= size - 10, captions.count + count <= 192 {
                            captions.append(contentsOf: payload[cursor + 10..<cursor + 10 + count])
                        }
                    }
                }
                cursor += size
            }
        }
        return captions.isEmpty ? nil : captions
    }
}

/// Small, thread-safe presentation history. Old decoder serials cannot repopulate a cleared seek.
final class ClosedCaptionTimeline: @unchecked Sendable {
    private let lock = NSLock()
    private var decoder: ClosedCaptionDecoder
    private var entries: [(time: Double, presentation: CaptionPresentation)] = []
    private var lastInputTime = -Double.infinity
    private var serial = 0

    init(selection: ClosedCaptionSelection) { decoder = ClosedCaptionDecoder(selection: selection) }

    func reset(minimumSerial: Int) {
        lock.withLock {
            serial = minimumSerial
            lastInputTime = -.infinity
            entries.removeAll(keepingCapacity: true)
            decoder = ClosedCaptionDecoder(selection: decoder.selection)
        }
    }

    func add(_ data: Data, time: Double, serial: Int) {
        guard time.isFinite else { return }
        lock.withLock {
            addLocked(data, time: time, serial: serial)
        }
    }

    func addPreroll(_ batch: [(time: Double, data: Data)], serial: Int) {
        guard !batch.isEmpty else { return }
        let ordered = batch.filter { $0.time.isFinite && !$0.data.isEmpty }.sorted { $0.time < $1.time }
        lock.withLock {
            for item in ordered {
                addLocked(item.data, time: item.time, serial: serial)
            }
        }
    }

    private func addLocked(_ data: Data, time: Double, serial: Int) {
        guard serial >= self.serial, lastInputTime <= time else { return }
        lastInputTime = time
        for step in decoder.advance(to: time) {
            if (entries.last?.presentation ?? .empty) != step.presentation {
                entries.append((step.time, step.presentation))
                if entries.count > 512 { entries.removeFirst(256) }
            }
        }
        let next = decoder.push(data, at: time)
        if (entries.last?.presentation ?? .empty) != next {
            entries.append((time, next))
            if entries.count > 512 { entries.removeFirst(256) }
        }
    }

    func presentation(at time: Double) -> CaptionPresentation {
        lock.withLock {
            var low = 0, high = entries.count
            while low < high {
                let mid = (low + high) / 2
                if entries[mid].time <= time { low = mid + 1 } else { high = mid }
            }
            var result = low > 0 ? entries[low - 1].presentation : .empty
            let latestEntryTime = low > 0 ? entries[low - 1].time : -.infinity
            if let due = decoder.nextDelayTime, due <= time, due >= latestEntryTime {
                var preview = decoder
                for step in preview.advance(to: time) where step.time <= time && step.time >= latestEntryTime {
                    result = step.presentation
                }
            }
            return result
        }
    }
}
