import Foundation
import GRDB

/// Title helpers shared by the parser, the scanner and the store.
public enum TitleNormalizer {
    /// Lowercased, accent-folded, punctuation-free key used to decide whether
    /// two files are the same work. `"The Matrix" (1999)` → `"the matrix|1999"`.
    public static func matchKey(title: String, year: Int?) -> String {
        let folded = title.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                                   locale: Locale(identifier: "en_US_POSIX"))
        var out = ""
        var lastWasSpace = true
        for scalar in folded.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                out.unicodeScalars.append(scalar)
                lastWasSpace = false
            } else if !lastWasSpace, scalar != "'" && scalar != "’" {
                out.append(" ")
                lastWasSpace = true
            }
        }
        let trimmed = out.trimmingCharacters(in: .whitespaces)
        return year.map { "\(trimmed)|\($0)" } ?? trimmed
    }

    /// Sort title with leading English articles moved out of the way.
    public static func sortTitle(_ title: String) -> String {
        let lower = title.lowercased()
        for article in ["the ", "a ", "an "] where lower.hasPrefix(article) && title.count > article.count {
            return String(title.dropFirst(article.count))
        }
        return title
    }

    static func isCJK(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xAC00...0xD7AF, 0xF900...0xFAFF,
             0x20000...0x2FA1F:
            true
        default:
            false
        }
    }

    static func containsCJK(_ text: String) -> Bool { text.unicodeScalars.contains(where: isCJK) }
}

/// Maintains the `search_index` FTS5 table.
public enum SearchIndex {
    enum Kind: String { case movie, series }

    /// Spaces out CJK characters so unicode61 indexes each one as a token.
    static func tokenizeForIndex(_ text: String?) -> String {
        guard let text else { return "" }
        var out = ""
        for scalar in text.unicodeScalars {
            if TitleNormalizer.isCJK(scalar) {
                out += " \(Character(scalar)) "
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    /// Builds a safe FTS5 MATCH expression from free user input. Every word
    /// becomes a prefix query; CJK runs become phrase queries.
    static func matchExpression(for query: String) -> String? {
        var terms: [String] = []
        var latin = ""
        var cjk: [String] = []
        func flushLatin() {
            let cleaned = latin.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
            if !cleaned.isEmpty { terms.append("\"\(String(String.UnicodeScalarView(cleaned)))\"*") }
            latin = ""
        }
        func flushCJK() {
            if !cjk.isEmpty { terms.append("\"\(cjk.joined(separator: " "))\"") }
            cjk = []
        }
        for scalar in query.unicodeScalars {
            if TitleNormalizer.isCJK(scalar) {
                flushLatin()
                cjk.append(String(Character(scalar)))
            } else if CharacterSet.alphanumerics.contains(scalar) {
                flushCJK()
                latin.unicodeScalars.append(scalar)
            } else {
                flushLatin(); flushCJK()
            }
        }
        flushLatin(); flushCJK()
        return terms.isEmpty ? nil : terms.joined(separator: " ")
    }

    public static func update(movieID: Int64, in db: Database) throws {
        try db.execute(sql: "DELETE FROM search_index WHERE kind = 'movie' AND itemID = ?", arguments: [movieID])
        guard let movie = try Movie.fetchOne(db, key: movieID) else { return }
        let people = try String.fetchAll(db, sql: """
            SELECT p.name FROM credit c JOIN person p ON p.id = c.personID
            WHERE c.movieID = ? ORDER BY c.role = 'cast' DESC, c.sortOrder LIMIT 30
            """, arguments: [movieID])
        try insert(kind: .movie, id: movieID, title: movie.title, originalTitle: movie.originalTitle,
                   people: people, db: db)
    }

    public static func update(seriesID: Int64, in db: Database) throws {
        try db.execute(sql: "DELETE FROM search_index WHERE kind = 'series' AND itemID = ?", arguments: [seriesID])
        guard let series = try Series.fetchOne(db, key: seriesID) else { return }
        let people = try String.fetchAll(db, sql: """
            SELECT p.name FROM credit c JOIN person p ON p.id = c.personID
            WHERE c.seriesID = ? ORDER BY c.role = 'cast' DESC, c.sortOrder LIMIT 30
            """, arguments: [seriesID])
        try insert(kind: .series, id: seriesID, title: series.title, originalTitle: series.originalTitle,
                   people: people, db: db)
    }

    private static func insert(kind: Kind, id: Int64, title: String, originalTitle: String?,
                               people: [String], db: Database) throws {
        try db.execute(sql: """
            INSERT INTO search_index (kind, itemID, title, originalTitle, people) VALUES (?, ?, ?, ?, ?)
            """, arguments: [kind.rawValue, id, tokenizeForIndex(title), tokenizeForIndex(originalTitle),
                             tokenizeForIndex(people.joined(separator: " ; "))])
    }
}
