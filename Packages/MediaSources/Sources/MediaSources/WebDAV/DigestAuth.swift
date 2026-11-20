import CryptoKit
import Foundation

/// A parsed `WWW-Authenticate` challenge (RFC 7235 auth-param syntax).
public struct HTTPAuthChallenge: Sendable, Hashable {
    public var scheme: String
    /// Parameter names are lower-cased; values are unquoted.
    public var parameters: [String: String]

    public init(scheme: String, parameters: [String: String]) {
        self.scheme = scheme
        self.parameters = parameters
    }

    public subscript(_ key: String) -> String? { parameters[key.lowercased()] }

    /// Parse every challenge in a header value. Handles quoted strings containing commas and
    /// several challenges joined by ", " (which is how HTTPURLResponse merges repeated headers).
    public static func parse(_ header: String) -> [HTTPAuthChallenge] {
        var scanner = AuthScanner(Array(header.unicodeScalars))
        var result: [HTTPAuthChallenge] = []
        var current: HTTPAuthChallenge?
        while true {
            scanner.skip { $0 == " " || $0 == "\t" || $0 == "," }
            guard let token = scanner.token() else { break }
            scanner.skip { $0 == " " || $0 == "\t" }
            if scanner.peek == "=" {
                scanner.advance()
                scanner.skip { $0 == " " || $0 == "\t" }
                let value = scanner.peek == "\"" ? scanner.quoted() : (scanner.token() ?? "")
                current?.parameters[token.lowercased()] = value
            } else {
                if let c = current { result.append(c) }
                current = HTTPAuthChallenge(scheme: token, parameters: [:])
                // token68 form (e.g. "Negotiate abc==") — keep as a single parameter.
                let save = scanner.index
                if let t68 = scanner.token(), scanner.peek != "=" {
                    current?.parameters["token68"] = t68
                } else {
                    scanner.index = save
                }
            }
        }
        if let c = current { result.append(c) }
        return result
    }
}

private struct AuthScanner {
    let s: [Unicode.Scalar]
    var index = 0
    init(_ s: [Unicode.Scalar]) { self.s = s }

    var peek: Unicode.Scalar? { index < s.count ? s[index] : nil }
    mutating func advance() { index += 1 }
    mutating func skip(_ pred: (Unicode.Scalar) -> Bool) {
        while let c = peek, pred(c) { advance() }
    }
    mutating func token() -> String? {
        let start = index
        while let c = peek, c != " ", c != "\t", c != ",", c != "=", c != "\"" { advance() }
        guard index > start else { return nil }
        var str = ""
        str.unicodeScalars.append(contentsOf: s[start..<index])
        return str
    }
    mutating func quoted() -> String {
        advance() // opening quote
        var out = String.UnicodeScalarView()
        while let c = peek {
            advance()
            if c == "\\", let n = peek { out.append(n); advance(); continue }
            if c == "\"" { break }
            out.append(c)
        }
        return String(out)
    }
}

/// RFC 2617 / RFC 7616 Digest response calculator (MD5, MD5-sess, SHA-256, SHA-256-sess; qop=auth or none).
public struct DigestAuthenticator: Sendable {
    public var user: String
    public var password: String
    public var challenge: HTTPAuthChallenge
    /// Nonce count; incremented by `authorization(...)`.
    public private(set) var nonceCount: Int = 0

    public init(user: String, password: String, challenge: HTTPAuthChallenge) {
        self.user = user
        self.password = password
        self.challenge = challenge
    }

    public var realm: String { challenge["realm"] ?? "" }
    public var nonce: String { challenge["nonce"] ?? "" }
    public var algorithm: String { (challenge["algorithm"] ?? "MD5").uppercased() }
    /// The qop we will use: "auth" if offered, nil if the server sent no qop (RFC 2069 mode).
    public var qop: String? {
        guard let q = challenge["qop"] else { return nil }
        let opts = q.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        return opts.contains("auth") ? "auth" : nil
    }

    /// Build the `Authorization` header for one request. `uri` is the request-target
    /// (path + query, as sent on the wire, i.e. percent-encoded).
    public mutating func authorization(method: String, uri: String, cnonce: String? = nil) -> String {
        nonceCount += 1
        return Self.authorization(user: user, password: password, challenge: challenge, method: method,
                                  uri: uri, nonceCount: nonceCount,
                                  cnonce: cnonce ?? Self.makeCnonce())
    }

    public static func makeCnonce() -> String {
        (0..<8).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }

    /// Pure function so tests can check against known vectors.
    public static func authorization(user: String, password: String, challenge: HTTPAuthChallenge,
                                     method: String, uri: String, nonceCount: Int, cnonce: String) -> String {
        let realm = challenge["realm"] ?? ""
        let nonce = challenge["nonce"] ?? ""
        let algorithm = challenge["algorithm"] ?? "MD5"
        let alg = algorithm.uppercased()
        let useSHA = alg.hasPrefix("SHA-256")
        let hash: (String) -> String = { useSHA ? sha256Hex($0) : md5Hex($0) }
        let isSess = alg.hasSuffix("-SESS")
        let qopOptions = (challenge["qop"] ?? "").split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        let qop: String? = qopOptions.contains("auth") ? "auth" : nil
        let nc = String(format: "%08x", nonceCount)

        var ha1 = hash("\(user):\(realm):\(password)")
        if isSess { ha1 = hash("\(ha1):\(nonce):\(cnonce)") }
        let ha2 = hash("\(method):\(uri)")
        let response: String
        if let qop {
            response = hash("\(ha1):\(nonce):\(nc):\(cnonce):\(qop):\(ha2)")
        } else {
            response = hash("\(ha1):\(nonce):\(ha2)")
        }

        var parts = [
            "username=\"\(escape(user))\"",
            "realm=\"\(escape(realm))\"",
            "nonce=\"\(escape(nonce))\"",
            "uri=\"\(escape(uri))\"",
            "response=\"\(response)\"",
        ]
        if challenge["algorithm"] != nil { parts.append("algorithm=\(algorithm)") }
        if let opaque = challenge["opaque"] { parts.append("opaque=\"\(escape(opaque))\"") }
        if let qop {
            parts.append("qop=\(qop)")
            parts.append("nc=\(nc)")
            parts.append("cnonce=\"\(escape(cnonce))\"")
        }
        return "Digest " + parts.joined(separator: ", ")
    }

    private static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }

    static func md5Hex(_ s: String) -> String {
        Insecure.MD5.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func sha256Hex(_ s: String) -> String {
        SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

public enum BasicAuth {
    public static func header(user: String, password: String) -> String {
        "Basic " + Data("\(user):\(password)".utf8).base64EncodedString()
    }
}
