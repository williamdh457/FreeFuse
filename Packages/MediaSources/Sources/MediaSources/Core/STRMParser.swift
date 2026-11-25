import Foundation

public struct STRMTarget: Sendable, Hashable {
    public var url: URL
    public var headers: [String: String]
    public var allowsCrossOriginRedirects: Bool { true }

    public init(url: URL, headers: [String: String] = [:]) {
        self.url = url
        self.headers = headers
    }
}

public enum STRMError: Error, Sendable, Equatable, LocalizedError {
    case empty
    case fileTooLarge
    case invalidEncoding
    case relativePathNotSupported(String)
    case disallowedScheme(String)
    case invalidURL(String)
    case embeddedCredentialsNotAllowed
    case invalidHeader(String)

    public var errorDescription: String? {
        switch self {
        case .empty:
            "STRM 文件为空或不包含有效媒体链接"
        case .fileTooLarge:
            "STRM 文件超过 1 MiB 大小限制"
        case .invalidEncoding:
            "STRM 文件文本编码无效"
        case .relativePathNotSupported(let path):
            "不支持相对路径或本地路径 STRM 目标：\(path)"
        case .disallowedScheme(let scheme):
            "不支持的 STRM 协议类型：\(scheme)"
        case .invalidURL(let raw):
            "无效的 STRM 链接：\(raw)"
        case .embeddedCredentialsNotAllowed:
            "出于安全原因，STRM 链接不允许内嵌用户名或密码"
        case .invalidHeader(let name):
            "无效的 STRM 请求头：\(name)"
        }
    }
}

public enum STRMParser {
    public static let maxFileSize = 1 << 20 // 1 MiB

    public static func parse(fileURL: URL) throws -> STRMTarget {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maxFileSize + 1) ?? Data()
        guard data.count <= maxFileSize else { throw STRMError.fileTooLarge }
        return try parse(data: data)
    }

    public static func parse(data: Data) throws -> STRMTarget {
        guard data.count <= maxFileSize else { throw STRMError.fileTooLarge }
        guard !data.isEmpty else { throw STRMError.empty }
        let text: String
        if data.starts(with: [0xFE, 0xFF]) || data.starts(with: [0xFF, 0xFE]) {
            guard data.count >= 2, (data.count - 2) % 2 == 0,
                  let decoded = String(data: data, encoding: .utf16) else { throw STRMError.invalidEncoding }
            text = decoded
        } else if let decoded = String(data: data, encoding: .utf8) {
            text = decoded
        } else {
            throw STRMError.invalidEncoding
        }
        return try parse(text: text)
    }

    public static func parse(text: String) throws -> STRMTarget {
        var cleaned = text
        if cleaned.hasPrefix("\u{FEFF}") {
            cleaned.removeFirst()
        }
        guard !cleaned.contains("\0") else {
            throw STRMError.invalidURL("null byte")
        }

        var vlcHeaders: [String: String] = [:]
        var mediaLine: String?

        for rawLine in cleaned.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            if line.hasPrefix("#") {
                if let (key, value) = try parseEXTVLCOPT(line) {
                    setHeader(key, value: value, into: &vlcHeaders)
                }
                continue
            }
            mediaLine = line
            break
        }

        guard let mediaLine else { throw STRMError.empty }

        let rawURL: String
        var pipeHeaders: [String: String] = [:]
        if let pipeIndex = mediaLine.firstIndex(of: "|") {
            rawURL = String(mediaLine[..<pipeIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
            let headerSpec = String(mediaLine[mediaLine.index(after: pipeIndex)...])
            pipeHeaders = try parseKodiHeaders(headerSpec)
        } else {
            rawURL = mediaLine
        }

        var mergedHeaders = vlcHeaders
        for (k, v) in pipeHeaders {
            setHeader(k, value: v, into: &mergedHeaders)
        }

        let url = try validateAndBuildURL(rawURL)
        return STRMTarget(url: url, headers: mergedHeaders)
    }

    private static func parseEXTVLCOPT(_ line: String) throws -> (String, String)? {
        let lower = line.lowercased()
        guard lower.hasPrefix("#extvlcopt:") else { return nil }
        let rest = String(line.dropFirst("#extvlcopt:".count)).trimmingCharacters(in: .whitespaces)
        guard let eq = rest.firstIndex(of: "=") else { return nil }
        let option = rest[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
        let value = String(rest[rest.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
        let headerName: String
        switch option {
        case "http-user-agent": headerName = "User-Agent"
        case "http-referrer", "http-referer": headerName = "Referer"
        case "http-cookie": headerName = "Cookie"
        default: return nil
        }
        try validateHeader(name: headerName, value: value)
        return (headerName, value)
    }

    private static func parseKodiHeaders(_ spec: String) throws -> [String: String] {
        var headers: [String: String] = [:]
        for part in spec.split(separator: "&", omittingEmptySubsequences: true) {
            guard let eq = part.firstIndex(of: "=") else {
                throw STRMError.invalidHeader(String(part))
            }
            let rawKey = String(part[..<eq])
            let rawValue = String(part[part.index(after: eq)...])
            guard let decodedKey = rawKey.removingPercentEncoding?.trimmingCharacters(in: .whitespaces),
                  let decodedValue = rawValue.removingPercentEncoding else {
                throw STRMError.invalidHeader(rawKey)
            }
            let canonical = canonicalHeaderName(decodedKey)
            try validateHeader(name: canonical, value: decodedValue)
            setHeader(canonical, value: decodedValue, into: &headers)
        }
        return headers
    }

    private static func canonicalHeaderName(_ name: String) -> String {
        switch name.lowercased() {
        case "user-agent": "User-Agent"
        case "referer", "referrer": "Referer"
        case "cookie": "Cookie"
        case "authorization": "Authorization"
        case "origin": "Origin"
        default: name
        }
    }

    private static func setHeader(_ name: String, value: String, into headers: inout [String: String]) {
        let lower = name.lowercased()
        for existing in Array(headers.keys) where existing.lowercased() == lower {
            headers.removeValue(forKey: existing)
        }
        headers[name] = value
    }

    private static func validateHeader(name: String, value: String) throws {
        guard !name.isEmpty,
              !name.contains(":"),
              !name.unicodeScalars.contains(where: {
                  CharacterSet.whitespacesAndNewlines.contains($0)
                      || $0.value <= 0x1F
                      || $0.value == 0x7F
              }) else {
            throw STRMError.invalidHeader(name)
        }
        guard !value.unicodeScalars.contains(where: {
            ($0.value <= 0x1F && $0.value != 0x09) || $0.value == 0x7F
        }) else {
            throw STRMError.invalidHeader(name)
        }
    }

    private static func validateAndBuildURL(_ rawURL: String) throws -> URL {
        guard !rawURL.isEmpty else { throw STRMError.empty }
        guard !rawURL.unicodeScalars.contains(where: { $0.value == 0x0D || $0.value == 0x0A || $0.value == 0 }) else {
            throw STRMError.invalidURL(rawURL)
        }
        if rawURL.hasPrefix("/") || rawURL.hasPrefix("./") || rawURL.hasPrefix("../") || rawURL.hasPrefix("\\") {
            throw STRMError.relativePathNotSupported(rawURL)
        }
        if rawURL.count >= 2 {
            let second = rawURL[rawURL.index(after: rawURL.startIndex)]
            let first = rawURL[rawURL.startIndex]
            if first.isLetter && second == ":" {
                let afterColon = rawURL.dropFirst(2)
                if afterColon.hasPrefix("\\") || afterColon.hasPrefix("/") {
                    throw STRMError.relativePathNotSupported(rawURL)
                }
            }
        }
        if rawURL.hasPrefix("//") {
            throw STRMError.invalidURL(rawURL)
        }
        guard let colon = rawURL.firstIndex(of: ":") else {
            throw STRMError.relativePathNotSupported(rawURL)
        }
        let candidateScheme = String(rawURL[..<colon])
        guard !candidateScheme.isEmpty,
              candidateScheme.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "+.-".contains($0)) }) else {
            throw STRMError.relativePathNotSupported(rawURL)
        }
        let lowerScheme = candidateScheme.lowercased()
        guard lowerScheme == "http" || lowerScheme == "https" else {
            throw STRMError.disallowedScheme(lowerScheme)
        }

        // Check for embedded userinfo before percent-encoding or URL parsing.
        let encoded = safePercentEncodeURL(rawURL)
        guard let url = URL(string: encoded),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else {
            throw STRMError.invalidURL(rawURL)
        }
        if url.user != nil || url.password != nil {
            throw STRMError.embeddedCredentialsNotAllowed
        }
        return url
    }

    /// Percent-encodes spaces and non-ASCII bytes while preserving valid URL delimiters and existing %XX escapes.
    private static func safePercentEncodeURL(_ raw: String) -> String {
        let allowedASCII: Set<UInt8> = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~:/?#[]@!$&'()*+,;=".utf8)
        let bytes = Array(raw.utf8)
        var out = String()
        out.reserveCapacity(bytes.count)
        var i = 0
        func isHex(_ b: UInt8) -> Bool {
            (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x46) || (b >= 0x61 && b <= 0x66)
        }
        while i < bytes.count {
            let b = bytes[i]
            if b == 0x25 /* '%' */, i + 2 < bytes.count, isHex(bytes[i + 1]), isHex(bytes[i + 2]) {
                out.append(Character(UnicodeScalar(b)))
                out.append(Character(UnicodeScalar(bytes[i + 1])))
                out.append(Character(UnicodeScalar(bytes[i + 2])))
                i += 3
            } else if allowedASCII.contains(b) {
                out.append(Character(UnicodeScalar(b)))
                i += 1
            } else {
                out.append(String(format: "%%%02X", b))
                i += 1
            }
        }
        return out
    }
}
