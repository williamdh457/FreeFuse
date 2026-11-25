import Foundation

/// Converts one caption state to bounded libass events in a 1920×1080 title-safe grid.
enum CaptionASS {
    static func events(for presentation: CaptionPresentation, widescreen: Bool, flashVisible: Bool = true) -> [String] {
        let layers: [(Int, String)]
        let style: String
        switch presentation {
        case .empty: return []
        case .analog(let text):
            layers = [(0, escape(text))]; style = "Caption"
        case .digital(let cues):
            layers = cues.flatMap { events(for: $0, widescreen: widescreen, flashVisible: flashVisible) }; style = "Caption708"
        }
        return layers.enumerated().map { index, event in
            "\(index),\(event.0),\(style),,0,0,0,,\(event.1)"
        }
    }

    private static func events(for cue: Caption708Cue, widescreen: Bool, flashVisible: Bool) -> [(Int, String)] {
        let layer = (7 - cue.priority) * 24 + (7 - cue.id) * 3
        let safe = CGRect(x: 192, y: 108, width: 1536, height: 864)
        let cellWidth = safe.width / Double(max(widescreen ? 42 : 32, cue.columnCount))
        let cellHeight = safe.height / 15
        let width = cellWidth * Double(cue.columnCount), height = cellHeight * Double(cue.rowCount)
        let xFraction = Double(min(cue.anchorX, cue.relative ? 99 : (widescreen ? 209 : 159)))
            / Double(cue.relative ? 99 : (widescreen ? 209 : 159))
        let yFraction = Double(min(cue.anchorY, cue.relative ? 99 : 74)) / Double(cue.relative ? 99 : 74)
        let x = safe.minX + safe.width * xFraction - width * Double(cue.anchorPoint % 3) / 2
        let y = safe.minY + safe.height * yFraction - height * Double(cue.anchorPoint / 3) / 2
        let bounds = CGRect(x: max(safe.minX, min(safe.maxX - width, x)),
                            y: max(safe.minY, min(safe.maxY - height, y)), width: width, height: height)
        let clip = "\\clip(\(number(bounds.minX)),\(number(bounds.minY)),\(number(bounds.maxX)),\(number(bounds.maxY)))"
        var result: [(Int, String)] = []
        if !cue.style.fill.invisible || cue.style.border > 0 {
            result.append((layer, rectangle(bounds, fill: cue.style.fill, edge: cue.style.border, edgeColor: cue.style.borderColor, flashVisible: flashVisible)))
        }
        if cue.style.printDirection.vertical {
            for column in 0..<cue.columnCount {
                let cells = (0..<cue.rowCount).map { row in cue.rows.indices.contains(row) && cue.rows[row].indices.contains(column) ? cue.rows[row][column] : nil }
                for item in positions(cells, count: cue.rowCount, justify: cue.style.justify) {
                    let cell = CGRect(x: bounds.minX + Double(column) * cellWidth, y: bounds.minY + item.offset * cellHeight,
                                      width: cellWidth, height: cellHeight)
                    addRun(String(item.cell.glyph), pen: item.cell.pen, rect: cell, cellWidth: cellWidth, clip: clip, layer: layer, flashVisible: flashVisible, into: &result)
                }
            }
        } else {
            for (row, cells) in cue.rows.enumerated() {
                let characters = positions(cells, count: cue.columnCount, justify: cue.style.justify)
                var index = 0
                while index < characters.count {
                    let first = characters[index]
                    var end = index + 1
                    while end < characters.count, characters[end].cell.pen == first.cell.pen,
                          abs(characters[end].offset - characters[end - 1].offset - 1) < 0.001 {
                        end += 1
                    }
                    let rect = CGRect(x: bounds.minX + first.offset * cellWidth, y: bounds.minY + Double(row) * cellHeight,
                                      width: Double(end - index) * cellWidth, height: cellHeight)
                    let text = String(characters[index..<end].map { $0.cell.glyph })
                    addRun(text, pen: first.cell.pen, rect: rect, cellWidth: cellWidth, clip: clip, layer: layer, flashVisible: flashVisible, into: &result)
                    index = end
                }
            }
        }
        return result
    }

    private static func positions(_ cells: [Caption708Cell?], count: Int, justify: Caption708WindowStyle.Justify)
        -> [(offset: Double, cell: Caption708Cell)] {
        if justify == .left { return cells.enumerated().compactMap { index, cell in cell.map { (Double(index), $0) } } }
        func isGlyph(_ cell: Caption708Cell?) -> Bool { cell.map { !$0.glyph.isWhitespace } ?? false }
        guard let first = cells.firstIndex(where: isGlyph), let last = cells.lastIndex(where: isGlyph) else { return [] }
        let spare = max(0, count - (last - first + 1))
        let gaps = (first..<last).filter { isGlyph(cells[$0]) && !isGlyph(cells[$0 + 1]) }
        let initialOffset = justify == .right ? Double(spare) : (justify == .center ? Double(spare) / 2 : 0)
        let perGap = justify == .full && !gaps.isEmpty ? Double(spare) / Double(gaps.count) : 0
        return (first...last).compactMap { index in
            guard let cell = cells[index] else { return nil }
            let offset = Double(index - first) + initialOffset + Double(gaps.filter { $0 < index }.count) * perGap
            return (offset, cell)
        }
    }

    private static func addRun(_ text: String, pen: Caption708Pen, rect: CGRect, cellWidth: Double, clip: String,
                               layer: Int, flashVisible: Bool, into events: inout [(Int, String)]) {
        if !pen.background.invisible { events.append((layer + 1, rectangle(rect, fill: pen.background, flashVisible: flashVisible))) }
        guard !pen.foreground.invisible, !text.allSatisfy(\.isWhitespace) else { return }
        let families = ["Menlo", "Courier New", "Times New Roman", "Menlo", "Helvetica Neue", "Comic Sans MS", "Apple Chancery", "Copperplate"]
        let multiplier: Double = pen.size == 0 ? 0.75 : (pen.size == 2 ? 1.25 : 1)
        let size = rect.height * 0.78 * multiplier
        let adjust = pen.offset == 0 ? rect.height * 0.20 : (pen.offset == 2 ? -rect.height * 0.16 : 0)
        let y = rect.minY + (rect.height - size) / 2 + adjust
        let stretch = number(100 * cellWidth / (rect.height * 0.78 * 0.60))
        let formatting = "\\fn\(families[Int(pen.font)])\\fs\(number(size))\\fscx\(stretch)\\i\(pen.italic ? 1 : 0)\\u\(pen.underline ? 1 : 0)"
        let fgHidden = pen.foreground.isFlashing && !flashVisible
        let color = "\\1c\(pen.foreground.assColor)\\1a\(pen.foreground.assAlpha(flashVisible: flashVisible))"
        let placement = "\\an7\\pos(\(number(rect.minX)),\(number(y)))\\q2\(clip)"
        events.append((layer + 2, "{\(placement)\(formatting)\(color)\(edgeTags(pen.edge, color: pen.edgeColor, hidden: fgHidden))}\(escape(text, hardSpaces: true))"))
    }

    private static func rectangle(_ rect: CGRect, fill: Caption708Color, edge: UInt8 = 0, edgeColor: Caption708Color = .black, flashVisible: Bool = true) -> String {
        let width = number(rect.width), height = number(rect.height)
        let placement = "\\an7\\pos(\(number(rect.minX)),\(number(rect.minY)))"
        return "{\(placement)\\1c\(fill.assColor)\\1a\(fill.assAlpha(flashVisible: flashVisible))\(edgeTags(edge, color: edgeColor))\\p1}m 0 0 l \(width) 0 \(width) \(height) 0 \(height){\\p0}"
    }

    private static func edgeTags(_ edge: UInt8, color: Caption708Color, hidden: Bool = false) -> String {
        let edgeAlpha = hidden ? "&HFF&" : "&H00&"
        let colors = "\\3c\(color.assColor)\\3a\(edgeAlpha)\\4c\(color.assColor)\\4a\(edgeAlpha)"
        switch edge {
        case 1: return colors + "\\bord1\\xshad-1\\yshad-1"
        case 2: return colors + "\\bord1\\xshad1\\yshad1"
        case 3: return colors + "\\bord2\\shad0"
        case 4: return colors + "\\bord0\\xshad-2\\yshad2"
        case 5: return colors + "\\bord0\\xshad2\\yshad2"
        default: return "\\bord0\\shad0"
        }
    }

    private static func escape(_ text: String, hardSpaces: Bool = false) -> String {
        let safe = text.replacingOccurrences(of: "\\", with: "＼")
            .replacingOccurrences(of: "{", with: "｛").replacingOccurrences(of: "}", with: "｝")
            .replacingOccurrences(of: "\n", with: "\\N")
        return hardSpaces ? safe.replacingOccurrences(of: " ", with: "\\h") : safe
    }

    private static func number(_ value: Double) -> Int { Int(value.rounded()) }
}
