import Foundation

/// User subtitle appearance (mirrors Infuse's subtitle settings).
public struct SubtitleStyle: Equatable, Sendable, Codable {
    public enum Background: Int, Codable, Sendable, CaseIterable { case none = 0, p25 = 25, p50 = 50, p75 = 75, opaque = 100 }
    public var fontName = "PingFang SC"
    public var scale: Double = 1.0               // Infuse: 极小…更大
    public var textColor: UInt32 = 0xFFFFFFFF    // RGBA
    public var outlineColor: UInt32 = 0x000000FF
    public var outlineWidth: Double = 1.0        // relative
    public var shadow: Double = 0.5
    public var bold = true
    public var background: Background = .none
    public var verticalPosition: Double = 100    // 100 = default bottom, lower = higher on screen
    public var topAligned = false                // top-center alignment (for secondary bilingual subtitle)
    public var bitmapVerticalOffset: Double = 0   // fraction of video height, positive moves up
    public var bitmapScale: Double = 1
    public var forcedBitmapsOnly = false
    public var overrideASS = false               // apply style to ASS/SSA tracks too
    public var hdrBrightness: Double = 0.8       // relative to SDR reference white
    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        fontName = try c.decodeIfPresent(String.self, forKey: .fontName) ?? "PingFang SC"
        scale = try c.decodeIfPresent(Double.self, forKey: .scale) ?? 1.0
        textColor = try c.decodeIfPresent(UInt32.self, forKey: .textColor) ?? 0xFFFFFFFF
        outlineColor = try c.decodeIfPresent(UInt32.self, forKey: .outlineColor) ?? 0x000000FF
        outlineWidth = try c.decodeIfPresent(Double.self, forKey: .outlineWidth) ?? 1.0
        shadow = try c.decodeIfPresent(Double.self, forKey: .shadow) ?? 0.5
        bold = try c.decodeIfPresent(Bool.self, forKey: .bold) ?? true
        background = try c.decodeIfPresent(Background.self, forKey: .background) ?? .none
        verticalPosition = try c.decodeIfPresent(Double.self, forKey: .verticalPosition) ?? 100
        topAligned = try c.decodeIfPresent(Bool.self, forKey: .topAligned) ?? false
        bitmapVerticalOffset = try c.decodeIfPresent(Double.self, forKey: .bitmapVerticalOffset) ?? 0
        bitmapScale = try c.decodeIfPresent(Double.self, forKey: .bitmapScale) ?? 1
        forcedBitmapsOnly = try c.decodeIfPresent(Bool.self, forKey: .forcedBitmapsOnly) ?? false
        overrideASS = try c.decodeIfPresent(Bool.self, forKey: .overrideASS) ?? false
        hdrBrightness = try c.decodeIfPresent(Double.self, forKey: .hdrBrightness) ?? 0.8
    }
}
