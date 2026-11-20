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
    public var overrideASS = false               // apply style to ASS/SSA tracks too
    public var hdrBrightness: Double = 0.8       // relative to SDR reference white
    public init() {}
}
