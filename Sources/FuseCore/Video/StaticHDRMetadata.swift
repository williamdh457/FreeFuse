import Foundation

/// Persistent MDCV/CLL SEI state for a coded sequence. Captured per access unit before asynchronous VT submission.
/// Luminance units and payload sizes follow H.264/H.265 mastering_display_colour_volume/content_light_level_info.
struct StaticHDRMetadata {
    private var mastering: MasteringDisplay?
    private var contentLight: ContentLightLevel?

    mutating func reset() { mastering = nil; contentLight = nil }

    mutating func color(for units: [Data], hevc: Bool, base: ColorInfo) -> ColorInfo {
        for unit in units {
            guard let first = unit.first else { continue }
            let type = hevc ? Int(first >> 1 & 63) : Int(first & 31)
            // These persistent static metadata messages belong to prefix SEI in HEVC.
            guard hevc ? type == 39 : type == 6 else { continue }
            for (type, payload) in messages(unit, header: hevc ? 2 : 1) {
                if type == 137, payload.count == 24 {
                    let maximum = Double(integer(payload, at: 16, bytes: 4)) / 10000
                    let minimum = Double(integer(payload, at: 20, bytes: 4)) / 10000
                    if maximum > 0, maximum <= 10000, minimum >= 0, minimum < maximum {
                        mastering = MasteringDisplay(minLuminance: minimum, maxLuminance: maximum)
                    }
                } else if type == 144, payload.count == 4 {
                    let cll = Double(integer(payload, at: 0, bytes: 2))
                    let fall = Double(integer(payload, at: 2, bytes: 2))
                    if cll <= 10000, fall <= 10000 {
                        // Zero means unspecified, and must not suppress another usable peak value.
                        contentLight = ContentLightLevel(maxCLL: cll, maxFALL: fall)
                    }
                }
            }
        }
        var color = base
        if let mastering { color.mastering = mastering }
        if let contentLight { color.contentLight = contentLight }
        return color
    }

    private func integer(_ bytes: [UInt8], at offset: Int, bytes count: Int) -> UInt32 {
        bytes[offset..<offset + count].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    }

    private func messages(_ unit: Data, header: Int) -> [(Int, [UInt8])] {
        // Metadata is tiny. Bound malformed/user-data SEI before allocating or parsing it.
        guard unit.count > header, unit.count <= 1024 * 1024 else { return [] }
        var rbsp: [UInt8] = []; var zeros = 0
        for byte in unit.dropFirst(header) {
            if zeros >= 2 && byte == 3 { zeros = 0; continue }
            rbsp.append(byte); zeros = byte == 0 ? zeros + 1 : 0
        }
        var result: [(Int, [UInt8])] = []; var i = 0
        while i + 1 < rbsp.count {
            var type = 0, length = 0
            while i < rbsp.count && rbsp[i] == 255 { type += 255; i += 1 }
            guard i < rbsp.count else { break }; type += Int(rbsp[i]); i += 1
            while i < rbsp.count && rbsp[i] == 255 { length += 255; i += 1 }
            guard i < rbsp.count else { break }; length += Int(rbsp[i]); i += 1
            guard length <= rbsp.count - i else { break }
            if (type == 137 && length == 24) || (type == 144 && length == 4) {
                result.append((type, Array(rbsp[i..<i + length])))
            }
            i += length
        }
        return result
    }
}
