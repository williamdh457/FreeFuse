import Foundation

/// Small, thread-safe wrapper around `NSRegularExpression` with
/// String-returning capture helpers.
struct Rx: @unchecked Sendable {
    let regex: NSRegularExpression

    init(_ pattern: String, caseInsensitive: Bool = true) {
        var options: NSRegularExpression.Options = []
        if caseInsensitive { options.insert(.caseInsensitive) }
        // Patterns are compile-time constants; a failure is a programmer error.
        regex = try! NSRegularExpression(pattern: pattern, options: options)
    }

    struct Match {
        let range: Range<String.Index>
        let groups: [String?]
        func group(_ i: Int) -> String? { i < groups.count ? groups[i] : nil }
    }

    func firstMatch(in s: String) -> Match? {
        let ns = NSRange(s.startIndex..., in: s)
        guard let m = regex.firstMatch(in: s, range: ns) else { return nil }
        return Self.convert(m, in: s)
    }

    func matches(in s: String) -> [Match] {
        let ns = NSRange(s.startIndex..., in: s)
        return regex.matches(in: s, range: ns).compactMap { Self.convert($0, in: s) }
    }

    func contains(_ s: String) -> Bool { firstMatch(in: s) != nil }

    func replacing(in s: String, with template: String = "") -> String {
        regex.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: template)
    }

    private static func convert(_ m: NSTextCheckingResult, in s: String) -> Match? {
        guard let r = Range(m.range, in: s) else { return nil }
        var groups: [String?] = []
        for i in 0..<m.numberOfRanges {
            if let gr = Range(m.range(at: i), in: s) { groups.append(String(s[gr])) } else { groups.append(nil) }
        }
        return Match(range: r, groups: groups)
    }
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }

    var collapsingWhitespace: String {
        split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }
}
