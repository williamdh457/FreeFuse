import Foundation

public struct DanmakuSettings: Equatable, Sendable, Codable {
    public var opacity: Double = 0.85          // 0.2 ... 1.0
    public var fontScale: Double = 1.0         // 0.6 ... 1.6
    public var screenArea: Double = 0.5        // 0.25, 0.5, 0.75, 1.0
    public var scrollDuration: Double = 10.0   // 6 ... 16 seconds across screen
    public var fontName: String = "PingFang SC"
    public var maxDensity: Int = 60
    public var avoidSubtitles = true

    public init(opacity: Double = 0.85, fontScale: Double = 1.0, screenArea: Double = 0.5,
                scrollDuration: Double = 10.0, fontName: String = "PingFang SC", maxDensity: Int = 60,
                avoidSubtitles: Bool = true) {
        self.opacity = opacity
        self.fontScale = fontScale
        self.screenArea = screenArea
        self.scrollDuration = scrollDuration
        self.fontName = fontName
        self.maxDensity = maxDensity
        self.avoidSubtitles = avoidSubtitles
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        opacity = try c.decodeIfPresent(Double.self, forKey: .opacity) ?? 0.85
        fontScale = try c.decodeIfPresent(Double.self, forKey: .fontScale) ?? 1.0
        screenArea = try c.decodeIfPresent(Double.self, forKey: .screenArea) ?? 0.5
        scrollDuration = try c.decodeIfPresent(Double.self, forKey: .scrollDuration) ?? 10.0
        fontName = try c.decodeIfPresent(String.self, forKey: .fontName) ?? "PingFang SC"
        maxDensity = try c.decodeIfPresent(Int.self, forKey: .maxDensity) ?? 60
        avoidSubtitles = try c.decodeIfPresent(Bool.self, forKey: .avoidSubtitles) ?? true
    }
}

public struct DanmakuItem: Sendable, Equatable {
    public let time: Double
    public let mode: Int       // 1/2/3 = scroll, 4 = bottom, 5 = top
    public let fontSize: Int
    public let colorRGB: UInt32
    public let text: String

    public init(time: Double, mode: Int, fontSize: Int, colorRGB: UInt32, text: String) {
        self.time = time
        self.mode = mode
        self.fontSize = fontSize
        self.colorRGB = colorRGB
        self.text = text
    }
}

public enum DanmakuParser {
    public static func parseXML(data: Data) throws -> [DanmakuItem] {
        let delegate = BilibiliXMLDelegate()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        guard parser.parse() else {
            throw parser.parserError ?? FFError(code: -1, context: "failed to parse danmaku XML")
        }
        return delegate.items.sorted { $0.time < $1.time }
    }

    public static func generateASS(items: [DanmakuItem], settings: DanmakuSettings = .init(),
                                   playResX: Int = 1920, playResY: Int = 1080) -> Data {
        let posix = Locale(identifier: "en_US_POSIX")
        let scale = min(2.0, max(0.4, settings.fontScale))
        let baseFontSize = Int((42.0 * scale).rounded())
        let laneHeight = max(24.0, Double(baseFontSize) * 1.18)
        let area = min(1.0, max(0.15, settings.screenArea))
        let bottomReserve = settings.avoidSubtitles ? Double(playResY) * 0.22 : 0
        let availableHeight = max(0, Double(playResY) - bottomReserve)
        let maxScrollLanes = max(0, Int(floor((min(Double(playResY) * area, availableHeight) - 24.0) / laneHeight)))
        let maxFixedLanes = max(0, Int(floor((min(Double(playResY) * 0.45, availableHeight) - 24.0) / laneHeight)))
        let scrollDur = min(20.0, max(4.0, settings.scrollDuration))
        let fixedDur = 4.0
        let alphaByte = min(255, max(0, Int(((1.0 - min(1.0, max(0.05, settings.opacity))) * 255.0).rounded())))
        let alphaHex = String(format: "%02X", locale: posix, alphaByte)
        let densityLimit = max(5, settings.maxDensity)

        var lines: [String] = [
            "[Script Info]",
            "ScriptType: v4.00+",
            "PlayResX: \(playResX)",
            "PlayResY: \(playResY)",
            "ScaledBorderAndShadow: yes",
            "",
            "[V4+ Styles]",
            "Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding",
            "Style: Danmaku,\(settings.fontName),\(baseFontSize),&H\(alphaHex)FFFFFF,&H\(alphaHex)FFFFFF,&H\(alphaHex)000000,&H00000000,1,0,0,0,100,100,0,0,1,2,0.5,7,0,0,0,1",
            "",
            "[Events]",
            "Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text"
        ]

        // Track lane availability: (time when entry edge is clear, time when exit finishes)
        var scrollClearAt = [Double](repeating: -100, count: maxScrollLanes)
        var topClearAt = [Double](repeating: -100, count: maxFixedLanes)
        var bottomClearAt = [Double](repeating: -100, count: maxFixedLanes)
        var activeEndTimes: [Double] = []

        for item in items {
            guard item.time.isFinite, (0...31_536_000).contains(item.time) else { continue }
            // Prune expired items from density window
            activeEndTimes.removeAll { $0 <= item.time }
            if activeEndTimes.count >= densityLimit { continue }

            let escaped = escapeASS(item.text)
            guard !escaped.isEmpty else { continue }
            let scaledFontSize = (Double(item.fontSize) * 1.65 * scale).rounded()
            let itemFontSize = Int(min(Double(baseFontSize), max(16, scaledFontSize)))
            let estWidth = estimateTextWidth(item.text, fontSize: Double(itemFontSize))
            let colorTag = assColorTag(rgb: item.colorRGB)
            let alphaTag = "\\alpha&H\(alphaHex)&"
            let fontTag = itemFontSize != baseFontSize ? "\\fs\(itemFontSize)" : ""

            switch item.mode {
            case 4: // bottom fixed
                guard let lane = pickLane(in: &bottomClearAt, at: item.time, duration: fixedDur) else { continue }
                let y = availableHeight - 24.0 - Double(lane) * laneHeight
                let start = formatASSTime(item.time)
                let end = formatASSTime(item.time + fixedDur)
                activeEndTimes.append(item.time + fixedDur)
                lines.append("Dialogue: 1,\(start),\(end),Danmaku,,0,0,0,,{\\an2\\pos(\(playResX / 2),\(Int(y.rounded())))\(colorTag)\(alphaTag)\(fontTag)}\(escaped)")
            case 5: // top fixed
                guard let lane = pickLane(in: &topClearAt, at: item.time, duration: fixedDur) else { continue }
                let y = 16.0 + Double(lane) * laneHeight
                let start = formatASSTime(item.time)
                let end = formatASSTime(item.time + fixedDur)
                activeEndTimes.append(item.time + fixedDur)
                lines.append("Dialogue: 1,\(start),\(end),Danmaku,,0,0,0,,{\\an8\\pos(\(playResX / 2),\(Int(y.rounded())))\(colorTag)\(alphaTag)\(fontTag)}\(escaped)")
            default: // scrolling right-to-left (1, 2, 3, etc.)
                let totalDist = Double(playResX) + estWidth
                let speed = totalDist / scrollDur
                // Entry clears right edge after (estWidth + 32) / speed seconds
                let entryClearDelay = min(scrollDur, (estWidth + 32.0) / max(1.0, speed))
                guard let lane = pickLane(in: &scrollClearAt, at: item.time, duration: entryClearDelay) else { continue }
                let y = 16.0 + Double(lane) * laneHeight
                let x1 = Double(playResX) + 10.0
                let x2 = -estWidth - 20.0
                let start = formatASSTime(item.time)
                let end = formatASSTime(item.time + scrollDur)
                activeEndTimes.append(item.time + scrollDur)
                lines.append("Dialogue: 0,\(start),\(end),Danmaku,,0,0,0,,{\\an7\\move(\(Int(x1.rounded())),\(Int(y.rounded())),\(Int(x2.rounded())),\(Int(y.rounded())))\(colorTag)\(alphaTag)\(fontTag)}\(escaped)")
            }
        }
        return Data(lines.joined(separator: "\n").utf8)
    }

    private static func pickLane(in lanes: inout [Double], at time: Double, duration: Double) -> Int? {
        guard let lane = lanes.firstIndex(where: { $0 <= time }) else { return nil }
        lanes[lane] = time + duration
        return lane
    }

    private static func estimateTextWidth(_ text: String, fontSize: Double) -> Double {
        var units = 0.0
        for scalar in text.unicodeScalars {
            units += scalar.isASCII ? 0.56 : 1.02
        }
        return max(fontSize, units * fontSize)
    }

    private static func assColorTag(rgb: UInt32) -> String {
        let r = (rgb >> 16) & 0xFF
        let g = (rgb >> 8) & 0xFF
        let b = rgb & 0xFF
        return String(format: "\\c&H%02X%02X%02X&", locale: Locale(identifier: "en_US_POSIX"), b, g, r)
    }

    private static func escapeASS(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "{", with: "｛")
            .replacingOccurrences(of: "}", with: "｝")
            .replacingOccurrences(of: "\\", with: "＼")
            .replacingOccurrences(of: "\r\n", with: "\\N")
            .replacingOccurrences(of: "\n", with: "\\N")
    }

    private static func formatASSTime(_ seconds: Double) -> String {
        let clamped = max(0, seconds)
        let csTotal = Int((clamped * 100.0).rounded())
        let cs = csTotal % 100
        let secTotal = csTotal / 100
        let s = secTotal % 60
        let m = (secTotal / 60) % 60
        let h = secTotal / 3600
        return String(format: "%d:%02d:%02d.%02d", locale: Locale(identifier: "en_US_POSIX"), h, m, s, cs)
    }
}

private final class BilibiliXMLDelegate: NSObject, XMLParserDelegate {
    var items: [DanmakuItem] = []
    private var currentP: String?
    private var currentText = ""

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        if elementName == "d" {
            currentP = attributeDict["p"]
            currentText = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if currentP != nil { currentText += string }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        guard elementName == "d", let p = currentP else { return }
        defer { currentP = nil; currentText = "" }
        let parts = p.split(separator: ",")
        guard parts.count >= 4,
              let time = Double(parts[0]), time.isFinite, time >= 0,
              let mode = Int(parts[1]),
              let size = Int(parts[2]),
              let color = UInt32(parts[3]) else { return }
        let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        items.append(DanmakuItem(time: time, mode: mode, fontSize: size, colorRGB: color, text: trimmed))
    }
}
