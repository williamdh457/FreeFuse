import Foundation

struct Caption708Color: Equatable {
    var packed: UInt8
    static let black = Self(packed: 0)
    static let white = Self(packed: 0x3F)
    static let clear = Self(packed: 0xC0)

    var assColor: String {
        let red = (packed >> 4 & 3) * 85, green = (packed >> 2 & 3) * 85, blue = (packed & 3) * 85
        return String(format: "&H%02X%02X%02X&", blue, green, red)
    }
    var invisible: Bool { packed >> 6 == 3 }
    var isFlashing: Bool { packed >> 6 == 1 }
    var assAlpha: String { assAlpha(flashVisible: true) }
    func assAlpha(flashVisible: Bool) -> String {
        switch packed >> 6 {
        case 1: flashVisible ? "&H00&" : "&HFF&"
        case 2: "&H80&"
        case 3: "&HFF&"
        default: "&H00&"
        }
    }
}

struct Caption708Pen: Equatable {
    var foreground = Caption708Color.white
    var background = Caption708Color.black
    var edgeColor = Caption708Color.black
    var size: UInt8 = 1
    var offset: UInt8 = 1
    var font: UInt8 = 0
    var edge: UInt8 = 0
    var italic = false
    var underline = false

    mutating func setAttributes(_ first: UInt8, _ second: UInt8) {
        size = first & 3; offset = first >> 2 & 3
        italic = second & 0x80 != 0; underline = second & 0x40 != 0
        edge = second >> 3 & 7; font = second & 7
    }

    mutating func setColors(_ foreground: UInt8, _ background: UInt8, _ edge: UInt8) {
        self.foreground = .init(packed: foreground)
        self.background = .init(packed: background)
        edgeColor = .init(packed: edge & 0x3F)
    }

    init() {}

    init(preset: UInt8) {
        font = preset <= 5 ? preset - 1 : preset - 3
        if preset >= 6 { edge = 3; background = .clear }
    }
}

struct Caption708WindowStyle: Equatable {
    enum Direction: UInt8 { case right, left, down, up
        var vertical: Bool { self == .down || self == .up }
        var step: Int { self == .right || self == .down ? 1 : -1 }
    }
    enum Justify: UInt8 { case left, right, center, full }

    var fill = Caption708Color.black
    var borderColor = Caption708Color.black
    var border: UInt8 = 0
    var printDirection: Direction = .right
    var scrollDirection: Direction = .up
    var justify: Justify = .left
    var wrap = false

    init() {}

    init(preset: UInt8) {
        if preset == 2 || preset == 5 { fill = .clear }
        if (4...6).contains(preset) { wrap = true }
        if preset == 6 { justify = .center }
        if preset == 7 { printDirection = .down; scrollDirection = .left }
    }

    init(_ fill: UInt8, _ border: UInt8, _ layout: UInt8) {
        self.fill = .init(packed: fill)
        borderColor = .init(packed: border & 0x3F)
        self.border = (layout >> 5 & 4) | (border >> 6)
        wrap = layout & 0x40 != 0
        printDirection = Direction(rawValue: layout >> 4 & 3) ?? .right
        scrollDirection = Direction(rawValue: layout >> 2 & 3) ?? .up
        justify = Justify(rawValue: layout & 3) ?? .left
    }
}

struct Caption708Cell: Equatable {
    let glyph: Character
    let pen: Caption708Pen
}

struct Caption708Cue: Equatable {
    let id: Int
    var priority = 0
    var relative = false
    var anchorX = 0
    var anchorY = 0
    var anchorPoint = 0
    var rowCount = 4
    var columnCount = 42
    var style = Caption708WindowStyle()
    var rows: [[Caption708Cell?]] = []

    var text: String {
        rows.map { String($0.map { $0?.glyph ?? " " }).trimmingCharacters(in: .whitespaces) }
            .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var hasFlashing: Bool {
        if style.fill.isFlashing { return true }
        for row in rows {
            for cell in row {
                if let cell, cell.pen.foreground.isFlashing || cell.pen.background.isFlashing {
                    return true
                }
            }
        }
        return false
    }
}

struct Caption708Window {
    private(set) var cue: Caption708Cue
    var visible = false
    var pen = Caption708Pen()
    private var row = 0
    private var column = 0
    private var rowLock = true
    private var columnLock = true
    private var definition: [UInt8] = []
    private var windowPreset: UInt8 = 0
    private var penPreset: UInt8 = 0

    init(id: Int) { cue = .init(id: id) }

    mutating func define(_ values: [UInt8]) {
        guard values != definition else { return }
        let isNew = definition.isEmpty
        definition = values
        visible = values[0] & 0x20 != 0
        rowLock = values[0] & 0x10 != 0; columnLock = values[0] & 0x08 != 0
        cue.priority = Int(values[0] & 7)
        cue.relative = values[1] & 0x80 != 0
        cue.anchorY = Int(values[1] & 0x7F); cue.anchorX = Int(values[2])
        let anchorPoint = Int(values[3] >> 4)
        cue.anchorPoint = anchorPoint < 9 ? anchorPoint : 0
        cue.rowCount = min(15, Int(values[3] & 15) + 1)
        cue.columnCount = Int(values[4] & 63) + 1
        let windowPreset = values[5] >> 3 & 7, penPreset = values[5] & 7
        if windowPreset > 0, windowPreset != self.windowPreset {
            cue.style = .init(preset: windowPreset); self.windowPreset = windowPreset
        }
        if penPreset > 0, penPreset != self.penPreset {
            pen = .init(preset: penPreset); self.penPreset = penPreset
        }
        cue.rows = cue.rows.prefix(cue.rowCount).map { Array($0.prefix(cue.columnCount)) }
        if isNew { resetCursor() }
        else { setPosition(row: row, column: column) }
    }

    mutating func setStyle(_ style: Caption708WindowStyle) {
        cue.style = style
        if cue.rows.allSatisfy({ $0.allSatisfy { $0 == nil } }) { resetCursor() }
    }

    mutating func setPosition(row: Int, column: Int) {
        if !rowLock { cue.rowCount = max(cue.rowCount, min(15, row + 1)) }
        if !columnLock { cue.columnCount = max(cue.columnCount, min(64, column + 1)) }
        self.row = min(cue.rowCount - 1, max(0, row))
        self.column = min(cue.columnCount - 1, max(0, column))
        if cue.style.justify != .left {
            if cue.style.printDirection.vertical { self.row = inlineOrigin }
            else { self.column = inlineOrigin }
        }
    }

    mutating func append(_ glyph: Character) {
        if !containsCursor {
            if row >= cue.rowCount, !rowLock, row < 15 { cue.rowCount = row + 1 }
            if column >= cue.columnCount, !columnLock, column < 64 { cue.columnCount = column + 1 }
        }
        if !containsCursor {
            guard cue.style.wrap else { return }
            wrapLine(before: glyph)
            if glyph == " " { return }
        }
        write(Caption708Cell(glyph: glyph, pen: pen))
    }

    mutating func backspace() {
        let last = cue.style.printDirection.step
        if cue.style.printDirection.vertical { row -= last } else { column -= last }
        guard containsCursor else {
            if cue.style.printDirection.vertical { row += last } else { column += last }
            return
        }
        if cue.rows.indices.contains(row), cue.rows[row].indices.contains(column) { cue.rows[row][column] = nil }
    }

    mutating func newline() {
        let vertical = cue.style.printDirection.vertical
        let scroll = cue.style.scrollDirection
        let step = vertical ? (scroll == .right ? -1 : 1) : (scroll == .down ? -1 : 1)
        if vertical {
            row = inlineOrigin
            column += step
            if column == cue.columnCount, !columnLock, cue.columnCount < 64 { cue.columnCount += 1 }
            if !containsCursor { scrollGrid(rowShift: 0, columnShift: -step); column -= step }
        } else {
            column = inlineOrigin
            row += step
            if row == cue.rowCount, !rowLock, cue.rowCount < 15 { cue.rowCount += 1 }
            if !containsCursor { scrollGrid(rowShift: -step, columnShift: 0); row -= step }
        }
    }

    mutating func clearLine() {
        if cue.style.printDirection.vertical {
            for index in cue.rows.indices where cue.rows[index].indices.contains(column) { cue.rows[index][column] = nil }
            row = inlineOrigin
        } else {
            if cue.rows.indices.contains(row) { cue.rows[row] = [] }
            column = inlineOrigin
        }
    }

    mutating func clear() { cue.rows.removeAll(keepingCapacity: true); resetCursor() }

    private var inlineOrigin: Int {
        let direction = cue.style.printDirection
        guard direction.step == -1 else { return 0 }
        return (direction.vertical ? cue.rowCount : cue.columnCount) - 1
    }

    private var containsCursor: Bool {
        (0..<cue.rowCount).contains(row) && (0..<cue.columnCount).contains(column)
    }

    private mutating func resetCursor() {
        if cue.style.printDirection.vertical {
            row = inlineOrigin; column = cue.style.scrollDirection == .right ? cue.columnCount - 1 : 0
        } else {
            column = inlineOrigin; row = cue.style.scrollDirection == .down ? cue.rowCount - 1 : 0
        }
    }

    private mutating func write(_ cell: Caption708Cell) {
        Self.store(cell, row: row, column: column, in: &cue.rows)
        if cue.style.printDirection.vertical { row += cue.style.printDirection.step }
        else { column += cue.style.printDirection.step }
    }

    private static func store(_ cell: Caption708Cell, row: Int, column: Int, in rows: inout [[Caption708Cell?]]) {
        while rows.count <= row { rows.append([]) }
        while rows[row].count <= column { rows[row].append(nil) }
        rows[row][column] = cell
    }

    private mutating func scrollGrid(rowShift: Int, columnShift: Int) {
        var next: [[Caption708Cell?]] = []
        for (r, line) in cue.rows.enumerated() where (0..<cue.rowCount).contains(r + rowShift) {
            for (c, cell) in line.enumerated() where (0..<cue.columnCount).contains(c + columnShift) {
                if let cell { Self.store(cell, row: r + rowShift, column: c + columnShift, in: &next) }
            }
        }
        cue.rows = next
    }

    private mutating func wrapLine(before glyph: Character) {
        // Preserve the styled trailing word of an LTR row when there's an earlier break point.
        var suffix: [Caption708Cell] = []
        if glyph != " ", cue.style.printDirection == .right, cue.rows.indices.contains(row),
           let breakColumn = cue.rows[row].lastIndex(where: { $0?.glyph == " " }), breakColumn > 0 {
            suffix = cue.rows[row][(breakColumn + 1)...].compactMap { $0 }
            cue.rows[row].removeSubrange(breakColumn...)
        }
        newline()
        for cell in suffix { write(cell) }
    }
}
