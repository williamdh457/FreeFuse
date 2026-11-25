import CryptoKit
import Darwin
import Foundation
import simd

/// Adobe-style 3D .cube data in red-fastest, then green, then blue order.
public struct CubeLUT: Sendable {
    public static let maximumBytes = 24 << 20
    public static let maximumSize = 65
    public let size: Int
    public let domainMinimum: SIMD3<Float>
    public let domainMaximum: SIMD3<Float>
    let values: [SIMD3<Float>]

    public enum ParseError: LocalizedError, Equatable {
        case invalidFile, oversized, invalidLine(Int), invalidDomain, unsupportedTable, incorrectSampleCount

        public var errorDescription: String? {
            switch self {
            case .invalidFile: "无法读取 .cube 文件"
            case .oversized: "LUT 文件不得大于 24 MB"
            case .invalidLine(let line): "LUT 第 \(line) 行格式无效"
            case .invalidDomain: "LUT 输入范围无效"
            case .unsupportedTable: "仅支持边长 2–65 的独立 3D LUT"
            case .incorrectSampleCount: "LUT 样本数与声明的尺寸不符"
            }
        }
    }

    public static func parse(_ data: Data) throws -> Self {
        guard data.count <= maximumBytes else { throw ParseError.oversized }
        guard var text = String(data: data, encoding: .utf8) else { throw ParseError.invalidFile }
        if text.unicodeScalars.first?.value == 0xFEFF { text.removeFirst() }
        let zero = SIMD3<Float>(repeating: 0), one = SIMD3<Float>(repeating: 1)
        var low = zero, high = one
        var size: Int?
        var table: [SIMD3<Float>] = []
        var titleSeen = false, domainMinSeen = false, domainMaxSeen = false, sharedRangeSeen = false

        func number(_ word: Substring) -> Float? {
            guard let value = Float(word), value.isFinite, abs(value) <= 64 else { return nil }
            return value
        }

        func triple(_ words: ArraySlice<Substring>, line: Int) throws -> SIMD3<Float> {
            guard words.count == 3, let a = number(words[words.startIndex]),
                  let b = number(words[words.startIndex + 1]), let c = number(words[words.startIndex + 2]) else {
                throw ParseError.invalidLine(line)
            }
            return SIMD3(a, b, c)
        }

        var remaining = text[...]
        var line = 0
        while !remaining.isEmpty {
            line += 1
            let separator = remaining.firstIndex(where: \.isNewline) ?? remaining.endIndex
            let raw = remaining[..<separator]
            remaining = separator == remaining.endIndex ? remaining[separator...] : remaining[remaining.index(after: separator)...]
            let trimmed = raw.drop(while: \.isWhitespace)
            if trimmed.hasPrefix("TITLE"), trimmed.dropFirst(5).first?.isWhitespace == true {
                guard table.isEmpty, !titleSeen, trimmed.count <= 1024 else { throw ParseError.invalidLine(line) }
                let value = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
                guard value.first == "\"", let quote = value.dropFirst().firstIndex(of: "\""),
                      value[value.index(after: quote)...].drop(while: \.isWhitespace).first.map({ $0 == "#" }) ?? true else {
                    throw ParseError.invalidLine(line)
                }
                titleSeen = true
                continue
            }
            let body = trimmed.prefix(while: { $0 != "#" })
            guard !body.isEmpty else { continue }
            guard body.utf8.count <= 512 else { throw ParseError.invalidLine(line) }
            let words = body.split(whereSeparator: \.isWhitespace)
            guard let first = words.first else { continue }
            switch first {
            case "LUT_3D_SIZE":
                guard size == nil, table.isEmpty, words.count == 2,
                      let dimension = Int(words[1]), (2...maximumSize).contains(dimension) else { throw ParseError.unsupportedTable }
                size = dimension
                table.reserveCapacity(dimension * dimension * dimension)
            case "LUT_1D_SIZE", "LUT_1D_INPUT_RANGE":
                throw ParseError.unsupportedTable
            case "DOMAIN_MIN", "DOMAIN_MAX":
                guard table.isEmpty, !sharedRangeSeen else { throw ParseError.invalidLine(line) }
                let value = try triple(words.dropFirst(), line: line)
                if first == "DOMAIN_MIN" {
                    guard !domainMinSeen else { throw ParseError.invalidLine(line) }
                    domainMinSeen = true
                    low = value
                } else {
                    guard !domainMaxSeen else { throw ParseError.invalidLine(line) }
                    domainMaxSeen = true
                    high = value
                }
            case "LUT_3D_INPUT_RANGE":
                guard table.isEmpty, !sharedRangeSeen, !domainMinSeen, !domainMaxSeen, words.count == 3,
                      let minimum = number(words[1]), let maximum = number(words[2]) else {
                    throw ParseError.invalidLine(line)
                }
                sharedRangeSeen = true
                low = SIMD3(repeating: minimum); high = SIMD3(repeating: maximum)
            default:
                guard let size else { throw ParseError.invalidLine(line) }
                guard table.count < size * size * size else { throw ParseError.incorrectSampleCount }
                table.append(try triple(words[...], line: line))
            }
        }
        guard let size else { throw ParseError.unsupportedTable }
        guard table.count == size * size * size else { throw ParseError.incorrectSampleCount }
        guard (0..<3).allSatisfy({ high[$0] - low[$0] >= 0.000_001 }) else { throw ParseError.invalidDomain }
        return CubeLUT(size: size, domainMinimum: low, domainMaximum: high, values: table)
    }

    /// Equivalent to Metal's center-addressed trilinear table sampling.
    func value(at input: SIMD3<Float>) -> SIMD3<Float> {
        let pos = simd_clamp((input - domainMinimum) / (domainMaximum - domainMinimum), .zero, SIMD3(repeating: 1))
            * Float(size - 1)
        let base = SIMD3<Int>(Int(pos.x.rounded(.down)), Int(pos.y.rounded(.down)), Int(pos.z.rounded(.down)))
        let next = SIMD3(min(base.x + 1, size - 1), min(base.y + 1, size - 1), min(base.z + 1, size - 1))
        let factor = pos - SIMD3(Float(base.x), Float(base.y), Float(base.z))
        func entry(_ x: Int, _ y: Int, _ z: Int) -> SIMD3<Float> { values[x + y * size + z * size * size] }
        func blend(_ a: SIMD3<Float>, _ b: SIMD3<Float>, by t: Float) -> SIMD3<Float> { a + (b - a) * t }
        let lowY0 = blend(entry(base.x, base.y, base.z), entry(next.x, base.y, base.z), by: factor.x)
        let lowY1 = blend(entry(base.x, next.y, base.z), entry(next.x, next.y, base.z), by: factor.x)
        let highY0 = blend(entry(base.x, base.y, next.z), entry(next.x, base.y, next.z), by: factor.x)
        let highY1 = blend(entry(base.x, next.y, next.z), entry(next.x, next.y, next.z), by: factor.x)
        return blend(blend(lowY0, lowY1, by: factor.y), blend(highY0, highY1, by: factor.y), by: factor.z)
    }
}

public struct CubeLUTSelection: Codable, Equatable, Sendable {
    public let id: String
    public let name: String
}

/// Keeps a verified copy under the app's own support folder. Persist only the digest and
/// display name, so a moved or replaced user file cannot silently change the active LUT.
public struct CubeLUTStore: Sendable {
    public static let applicationStore = CubeLUTStore(directory: FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/FreeFuse/ColorLUTs", isDirectory: true))

    public let directory: URL

    public init(directory: URL) { self.directory = directory }

    public func importFile(at url: URL) throws -> CubeLUTSelection {
        guard url.pathExtension.lowercased() == "cube" else { throw CubeLUT.ParseError.invalidFile }
        let data = try Self.readBounded(url)
        _ = try CubeLUT.parse(data)
        let id = Self.digest(data)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try data.write(to: try managedURL(id), options: .atomic)
        let name = url.deletingPathExtension().lastPathComponent
        return CubeLUTSelection(id: id, name: String(name.prefix(160)))
    }

    public func load(_ selection: CubeLUTSelection) throws -> CubeLUT {
        let data = try Self.readBounded(managedURL(selection.id))
        guard Self.digest(data) == selection.id else { throw CubeLUT.ParseError.invalidFile }
        return try CubeLUT.parse(data)
    }

    private func managedURL(_ id: String) throws -> URL {
        guard id.utf8.count == 64, id.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw CubeLUT.ParseError.invalidFile
        }
        return directory.appendingPathComponent(id).appendingPathExtension("cube")
    }

    private static func readBounded(_ url: URL) throws -> Data {
        guard url.isFileURL else { throw CubeLUT.ParseError.invalidFile }
        let fd = url.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK) } ?? -1
        }
        guard fd >= 0 else { throw CubeLUT.ParseError.invalidFile }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), info.st_size > 0 else {
            throw CubeLUT.ParseError.invalidFile
        }
        guard info.st_size <= CubeLUT.maximumBytes else { throw CubeLUT.ParseError.oversized }
        var data = Data()
        data.reserveCapacity(Int(info.st_size))
        while let chunk = try handle.read(upToCount: 128 << 10), !chunk.isEmpty {
            guard data.count + chunk.count <= CubeLUT.maximumBytes else { throw CubeLUT.ParseError.oversized }
            data.append(chunk)
        }
        return data
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
