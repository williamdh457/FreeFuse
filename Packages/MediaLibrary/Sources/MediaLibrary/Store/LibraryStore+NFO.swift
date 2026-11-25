import Foundation
import GRDB

public enum NFOExportError: Error, Sendable, LocalizedError {
    case noLocalMedia
    case writeFailed(file: String, completed: Int, reason: String)

    public var errorDescription: String? {
        switch self {
        case .noLocalMedia:
            "此条目没有可写入资料的在线本地文件。"
        case let .writeFailed(file, completed, reason):
            "无法写入 \(file)（已写入 \(completed) 个 NFO）：\(reason)"
        }
    }
}

extension LibraryStore {
    /// Writes Kodi-compatible sidecars beside one local version. A series writes tvshow.nfo
    /// plus the sidecars for its local episodes under the same show directory.
    @discardableResult
    public func exportNFO(for item: MediaItemRef, fileID: Int64? = nil) async throws -> URL {
        let sidecars = try await database.reader.read { db in
            try NFOExport.sidecars(item, fileID: fileID, db: db)
        }
        guard let first = sidecars.first else { throw NFOExportError.noLocalMedia }
        for (index, file) in sidecars.enumerated() {
            try Task.checkCancellation()
            do { try file.data.write(to: file.url, options: .atomic) }
            catch {
                throw NFOExportError.writeFailed(file: file.url.lastPathComponent, completed: index,
                                                 reason: error.localizedDescription)
            }
        }
        return first.url
    }
}

private enum NFOExport {
    struct Sidecar: Sendable {
        var url: URL
        var data: Data

        init(url: URL, roots: [XMLElement]) {
            self.url = url
            let text = roots.map { $0.xmlString(options: [.nodePrettyPrint]) }.joined(separator: "\n")
            self.data = Data(("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n" + text + "\n").utf8)
        }
    }

    static func sidecars(_ item: MediaItemRef, fileID: Int64?, db: Database) throws -> [Sidecar] {
        switch item {
        case .movie(let id):
            guard let detail = try Queries.movieDetail(db, id: id),
                  let media = localURL(in: detail.versions, fileID: fileID) else { throw NFOExportError.noLocalMedia }
            let movie = detail.movie
            let root = XMLElement(name: "movie")
            common(root, title: movie.title, original: movie.originalTitle, sort: movie.sortTitle,
                   year: movie.year, date: movie.releaseDate, overview: movie.overview, rating: movie.rating,
                   genres: detail.genres, poster: movie.posterURL, backdrop: movie.backdropURL,
                   ids: ["tmdb": movie.tmdbID.map(String.init), "imdb": movie.imdbID], details: movie.nfoDetails)
            root.add("tagline", movie.tagline)
            root.add("runtime", movie.runtime.map(String.init))
            if let collection = detail.collections.first(where: { $0.tmdbCollectionID != nil })
                ?? detail.collections.first {
                let set = XMLElement(name: "set")
                set.add("name", collection.name)
                set.add("tmdbid", collection.tmdbCollectionID.map(String.init))
                root.addChild(set)
            }
            addCredits(detail.cast + detail.crew, root: root)
            let url = movieSidecar(for: media)
            return [Sidecar(url: url, roots: [root])]
        case .episode(let id):
            guard let media = localURL(in: try Queries.versions(db, of: item), fileID: fileID),
                  let focus = try Episode.fetchOne(db, key: id) else { throw NFOExportError.noLocalMedia }
            let matches = try episodeSidecars(focus.seriesID, db: db)
            let eps = matches.filter { $0.value.contains(media) }.map(\.key).sorted(by: episodeOrder)
            let url = media.deletingPathExtension().appendingPathExtension("nfo")
            return [Sidecar(url: url, roots: (eps.isEmpty ? [focus] : eps).map(episodeRoot))]
        case .series(let id):
            guard let detail = try Queries.seriesDetail(db, id: id) else { throw NFOExportError.noLocalMedia }
            let matches = try episodeSidecars(id, db: db)
            let ordered = matches.keys.sorted(by: episodeOrder)
            guard let firstURL = ordered.lazy.compactMap({ matches[$0]?.first }).first else {
                throw NFOExportError.noLocalMedia
            }
            let folder = MetadataManager.seriesFolder(for: firstURL).standardizedFileURL
            var byFile: [URL: [Episode]] = [:]
            for ep in ordered {
                guard let file = matches[ep]?.first(where: {
                    MetadataManager.seriesFolder(for: $0).standardizedFileURL == folder
                }) else { continue }
                byFile[file.deletingPathExtension().appendingPathExtension("nfo"), default: []].append(ep)
            }
            let show = detail.series
            let root = XMLElement(name: "tvshow")
            common(root, title: show.title, original: show.originalTitle, sort: show.sortTitle,
                   year: show.year, date: show.firstAirDate, overview: show.overview, rating: show.rating,
                   genres: detail.genres, poster: show.posterURL, backdrop: show.backdropURL,
                   ids: ["tmdb": show.tmdbID.map(String.init), "imdb": show.imdbID,
                         "tvmaze": show.tvmazeID.map(String.init)], details: show.nfoDetails)
            root.add("status", show.status)
            addCredits(try Queries.credits(db, column: "seriesID", id: id), root: root)
            let showFile = folder.appendingPathComponent("tvshow.nfo")
            // A source video named tvshow.* shares the reserved basename. Keep the series NFO intact.
            byFile.removeValue(forKey: showFile)
            return [Sidecar(url: showFile, roots: [root])] + byFile.keys.sorted(by: { $0.path < $1.path }).map {
                Sidecar(url: $0, roots: byFile[$0, default: []].map(episodeRoot))
            }
        }
    }

    static func localURL(in versions: [MediaVersion], fileID: Int64?) -> URL? {
        versions.first {
            $0.sourceKind == .local && $0.isPlayable && $0.file.fileURL?.isFileURL == true
                && (fileID == nil || $0.file.id == fileID)
        }?.file.fileURL?.standardizedFileURL
    }

    static func episodeSidecars(_ id: Int64, db: Database) throws -> [Episode: [URL]] {
        let episodes = try Episode.filter(Column("seriesID") == id).fetchAll(db)
        let rows = try Row.fetchAll(db, sql: """
            SELECT l.episodeID, f.url
            FROM file_link l JOIN episode e ON l.episodeID = e.id
            JOIN media_file f ON f.id = l.mediaFileID JOIN source s ON f.sourceID = s.id
            WHERE e.seriesID = ? AND s.kind = 'local' AND s.isEnabled = 1 AND s.isOnline = 1 AND f.isMissing = 0
            ORDER BY l.isPrimary DESC, f.id
            """, arguments: [id])
        var byEpisode: [Int64: [URL]] = [:]
        for row in rows {
            let raw: String = row["url"]
            guard let file = URL(string: raw), file.isFileURL else { continue }
            let episodeID: Int64 = row["episodeID"]
            byEpisode[episodeID, default: []].append(file.standardizedFileURL)
        }
        return Dictionary(uniqueKeysWithValues: episodes.compactMap { episode in
            guard let id = episode.id, let files = byEpisode[id] else { return nil }
            return (episode, files)
        })
    }

    static func episodeOrder(_ a: Episode, _ b: Episode) -> Bool {
        (a.seasonNumber, a.episodeNumber) < (b.seasonNumber, b.episodeNumber)
    }

    static func movieSidecar(for media: URL) -> URL {
        guard ["BDMV", "VIDEO_TS"].contains(media.lastPathComponent.uppercased()) else {
            return media.deletingPathExtension().appendingPathExtension("nfo")
        }
        var folder = media.deletingLastPathComponent()
        if FilenameParser.isDiscNumberFolder(folder.lastPathComponent) { folder.deleteLastPathComponent() }
        return folder.appendingPathComponent(folder.lastPathComponent).appendingPathExtension("nfo")
    }

    static func episodeRoot(_ ep: Episode) -> XMLElement {
        let root = XMLElement(name: "episodedetails")
        root.add("title", ep.title)
        root.add("season", String(ep.seasonNumber))
        root.add("episode", String(ep.episodeNumber))
        root.add("plot", ep.overview)
        root.add("aired", ep.airDate)
        root.add("runtime", ep.runtime.map(String.init))
        root.add("rating", ep.rating.map { String($0) })
        root.add("thumb", artwork(ep.stillURL))
        return root
    }

    static func common(_ root: XMLElement, title: String, original: String?, sort: String,
                       year: Int?, date: String?, overview: String?, rating: Double?, genres: [String],
                       poster: String?, backdrop: String?, ids: [String: String?], details: NFODetails?) {
        root.add("title", title)
        root.add("originaltitle", original)
        root.add("sorttitle", sort)
        root.add("year", year.map(String.init))
        root.add("premiered", date)
        root.add("plot", overview)
        root.add("rating", rating.map { String($0) })
        for genre in genres { root.add("genre", genre) }
        root.add("mpaa", details?.mpaa)
        for studio in details?.studios ?? [] { root.add("studio", studio) }
        for country in details?.countries ?? [] { root.add("country", country) }
        for tag in details?.tags ?? [] { root.add("tag", tag) }
        root.add("lockdata", details?.lockData.map { $0 ? "true" : "false" })
        var merged = details?.ids ?? [:]
        for (key, value) in ids { if let value { merged[key] = value } }
        for key in merged.keys.sorted() {
            root.add("uniqueid", merged[key], attribute: ("type", key))
        }
        root.add("thumb", artwork(poster), attribute: ("aspect", "poster"))
        if let url = artwork(backdrop) {
            let fanart = XMLElement(name: "fanart")
            fanart.add("thumb", url)
            root.addChild(fanart)
        }
    }

    static func addCredits(_ credits: [CastEntry], root: XMLElement) {
        for (index, credit) in credits.enumerated() {
            switch credit.role {
            case .cast:
                let actor = XMLElement(name: "actor")
                actor.add("name", credit.person.name)
                actor.add("role", credit.character)
                actor.add("order", String(index))
                actor.add("tmdbid", credit.person.tmdbID.map(String.init))
                actor.add("thumb", artwork(credit.person.profileURL))
                root.addChild(actor)
            case .director: root.add("director", credit.person.name)
            case .writer: root.add("credits", credit.person.name)
            default: break
            }
        }
    }

    /// Requests backed by server auth or signed artwork URLs should not appear in portable sidecars.
    static func artwork(_ raw: String?) -> String? {
        guard let raw, let url = URL(string: raw) else { return nil }
        if url.isFileURL { return url.absoluteString }
        guard ["https", "http"].contains(url.scheme), url.user == nil, url.password == nil,
              url.query == nil, url.host != nil else { return nil }
        return url.absoluteString
    }
}

private extension XMLElement {
    func add(_ name: String, _ value: String?, attribute: (String, String)? = nil) {
        guard let value = value?.nilIfBlank else { return }
        let valid = value.unicodeScalars.filter {
            switch $0.value {
            case 0x9, 0xA, 0xD, 0x20...0xD7FF, 0xE000...0xFFFD, 0x10000...0x10FFFF: true
            default: false
            }
        }
        let element = XMLElement(name: name, stringValue: String(valid))
        if let (key, value) = attribute {
            element.addAttribute(XMLNode.attribute(withName: key, stringValue: value) as! XMLNode)
        }
        addChild(element)
    }
}
