import Foundation

/// Reads Kodi-style sidecar files: `movie.nfo` / `<name>.nfo` /
/// `tvshow.nfo` / episode `<name>.nfo`, plus local artwork
/// (`poster.jpg`, `folder.jpg`, `fanart.jpg`, `<name>-poster.jpg`, …).
public struct NFOProvider: MetadataProvider {
    public let id = "nfo"

    private let localizer: (any MetadataLocalizer)?
    public init(localizer: (any MetadataLocalizer)? = nil) { self.localizer = localizer }

    static let imageExtensions = ["jpg", "jpeg", "png", "webp"]

    // MARK: Movies

    public func movieMetadata(for query: MetadataQuery) async throws -> MovieMetadata? {
        if query.fileURLs.first?.isFileURL == false, let localizer {
            return try await NFOProvider().movieMetadata(for: localizer.localize(query))
        }
        let fm = FileManager.default
        guard let file = query.fileURLs.first(where: \.isFileURL) ?? query.fileURLs.first, file.isFileURL else {
            return nil
        }
        let dir = query.folderURL ?? file.deletingLastPathComponent()
        var searchDirs: [URL] = [dir]
        var stems: [String] = []
        for u in query.fileURLs {
            let lastUpper = u.lastPathComponent.uppercased()
            if lastUpper == "BDMV" || lastUpper == "VIDEO_TS" {
                let parent = u.deletingLastPathComponent()
                if FilenameParser.isDiscNumberFolder(parent.lastPathComponent) {
                    let outer = parent.deletingLastPathComponent()
                    if !outer.lastPathComponent.isEmpty {
                        stems.append(outer.lastPathComponent)
                        if !searchDirs.contains(where: { $0.standardizedFileURL == outer.standardizedFileURL }) {
                            searchDirs.append(outer)
                        }
                    }
                } else if !parent.lastPathComponent.isEmpty {
                    stems.append(parent.lastPathComponent)
                }
            }
            stems.append(u.deletingPathExtension().lastPathComponent)
        }
        var seenStems = Set<String>()
        stems = stems.filter { seenStems.insert($0).inserted }

        var result = MovieMetadata(sources: [id])
        var found = false
        for searchDir in searchDirs {
            // Generic names (movie.nfo, poster.jpg) only count when the folder is
            // dedicated to this movie, not a flat folder full of movies.
            let dedicated = Self.isDedicatedFolder(searchDir, for: query.fileURLs)
            var nfoCandidates = stems.map { searchDir.appendingPathComponent("\($0).nfo") }
            if dedicated { nfoCandidates.append(searchDir.appendingPathComponent("movie.nfo")) }
            if !found,
               let nfo = nfoCandidates.first(where: { fm.fileExists(atPath: $0.path) }),
               let parsed = try? Self.parseMovieNFO(contentsOf: nfo) {
                result = parsed
                found = true
            }
            var posterNames = stems.flatMap { ["\($0)-poster", "\($0).poster"] }
            var fanartNames = stems.flatMap { ["\($0)-fanart", "\($0)-backdrop", "\($0).fanart"] }
            if dedicated {
                posterNames += ["poster", "folder", "cover", "movie"]
                fanartNames += ["fanart", "backdrop", "background", "art"]
            }
            if result.posterURL == nil, let poster = Self.firstImage(in: searchDir, names: posterNames) {
                result.posterURL = poster; found = true
            }
            if result.backdropURL == nil, let fanart = Self.firstImage(in: searchDir, names: fanartNames) {
                result.backdropURL = fanart; found = true
            }
        }
        return found ? result : nil
    }

    // MARK: Series

    public func seriesMetadata(for query: MetadataQuery) async throws -> SeriesMetadata? {
        if query.folderURL?.isFileURL == false, let localizer {
            return try await NFOProvider().seriesMetadata(for: localizer.localize(query))
        }
        guard let dir = query.folderURL, dir.isFileURL else { return nil }
        let fm = FileManager.default
        var result = SeriesMetadata(sources: [id])
        var found = false
        let tvshow = dir.appendingPathComponent("tvshow.nfo")
        if fm.fileExists(atPath: tvshow.path), let parsed = try? Self.parseTVShowNFO(contentsOf: tvshow) {
            result = parsed
            found = true
        }
        if let poster = Self.firstImage(in: dir, names: ["poster", "folder", "cover", "show"]) {
            result.posterURL = poster; found = true
        }
        if let fanart = Self.firstImage(in: dir, names: ["fanart", "backdrop", "background", "art"]) {
            result.backdropURL = fanart; found = true
        }

        // Seasons: season01-poster.jpg in the show folder, or poster/folder.jpg in the season folder.
        var seasons: [Int: SeasonMetadata] = [:]
        for number in Set(query.seasonNumbers + query.episodeFiles.map(\.seasonNumber)) {
            let label = number == 0 ? "season-specials" : String(format: "season%02d", number)
            var poster = Self.firstImage(in: dir, names: ["\(label)-poster", label])
            if poster == nil, let epFile = query.episodeFiles.first(where: { $0.seasonNumber == number }) {
                let seasonDir = epFile.url.deletingLastPathComponent()
                if seasonDir.standardizedFileURL != dir.standardizedFileURL {
                    poster = Self.firstImage(in: seasonDir, names: ["poster", "folder", "cover"])
                }
            }
            if let poster {
                seasons[number] = SeasonMetadata(seasonNumber: number, posterURL: poster)
                found = true
            }
        }
        // Episodes: <name>.nfo next to each file, thumbnail <name>-thumb.jpg.
        for ref in query.episodeFiles where ref.url.isFileURL {
            let base = ref.url.deletingPathExtension()
            let nfo = base.appendingPathExtension("nfo")
            var episode = EpisodeMetadata(seasonNumber: ref.seasonNumber, episodeNumber: ref.episodeNumber)
            var has = false
            if fm.fileExists(atPath: nfo.path),
               let parsed = try? Self.parseEpisodeNFO(contentsOf: nfo, season: ref.seasonNumber, episode: ref.episodeNumber) {
                episode = parsed
                has = true
            }
            if let thumb = Self.firstImage(in: ref.url.deletingLastPathComponent(),
                                           names: ["\(base.lastPathComponent)-thumb", base.lastPathComponent]) {
                episode.stillURL = thumb
                has = true
            }
            guard has else { continue }
            found = true
            seasons[episode.seasonNumber, default: SeasonMetadata(seasonNumber: episode.seasonNumber)]
                .episodes.append(episode)
        }
        if !seasons.isEmpty {
            for season in seasons.values {
                if let i = result.seasons.firstIndex(where: { $0.seasonNumber == season.seasonNumber }) {
                    result.seasons[i].merge(season)
                } else {
                    result.seasons.append(season)
                }
            }
            result.seasons.sort { $0.seasonNumber < $1.seasonNumber }
        }
        return found ? result : nil
    }

    // MARK: Helpers

    static func isDedicatedFolder(_ dir: URL, for files: [URL]) -> Bool {
        guard let contents = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return false }
        let names = Set(files.compactMap { u -> String? in
            let parent = u.deletingLastPathComponent().standardizedFileURL
            if parent == dir.standardizedFileURL { return u.lastPathComponent }
            let upper = u.lastPathComponent.uppercased()
            if (upper == "BDMV" || upper == "VIDEO_TS"),
               FilenameParser.isDiscNumberFolder(parent.lastPathComponent),
               parent.deletingLastPathComponent().standardizedFileURL == dir.standardizedFileURL {
                return parent.lastPathComponent
            }
            return nil
        })
        let videos = contents.filter(FilenameParser.isVideoFile)
        return !names.isEmpty && videos.allSatisfy(names.contains)
    }

    static func firstImage(in dir: URL, names: [String]) -> URL? {
        let fm = FileManager.default
        for name in names {
            for ext in imageExtensions {
                let url = dir.appendingPathComponent("\(name).\(ext)")
                if fm.fileExists(atPath: url.path) { return url }
            }
        }
        return nil
    }

    // MARK: XML parsing (exposed for tests)

    /// Loads an NFO and returns its XML root, tolerating trailing URL lines
    /// that Kodi allows after the document.
    static func loadXML(_ url: URL, root: String) throws -> XMLElement? {
        let text = try readText(url)
        guard let start = text.range(of: "<\(root)"), let end = text.range(of: "</\(root)>", options: .backwards) else {
            return nil
        }
        let xml = String(text[start.lowerBound..<end.upperBound])
        return try XMLDocument(xmlString: xml, options: [.nodeLoadExternalEntitiesNever]).rootElement()
    }

    private static func readText(_ url: URL) throws -> String {
        guard url.isFileURL else { throw MetadataError.invalidResponse }
        let maxBytes = 8 << 20
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maxBytes + 1) ?? Data()
        guard data.count <= maxBytes else { throw MetadataError.invalidResponse }
        return String(decoding: data, as: UTF8.self)
    }

    /// IDs embedded as plain URLs (URL-only NFOs).
    static func idsFromText(_ url: URL) -> (tmdb: Int?, imdb: String?) {
        guard let text = try? readText(url) else { return (nil, nil) }
        let tmdb = text.range(of: #"themoviedb\.org/(?:movie|tv)/(\d+)"#, options: .regularExpression)
            .flatMap { Int(text[$0].split(separator: "/").last ?? "") }
        let imdb = text.range(of: #"tt\d{7,9}"#, options: .regularExpression).map { String(text[$0]) }
        return (tmdb, imdb)
    }

    public static func parseMovieNFO(contentsOf url: URL) throws -> MovieMetadata? {
        guard let root = try loadXML(url, root: "movie") else {
            let ids = idsFromText(url)
            guard ids.tmdb != nil || ids.imdb != nil else { return nil }
            return MovieMetadata(tmdbID: ids.tmdb, imdbID: ids.imdb, sources: ["nfo"])
        }
        let ids = uniqueIDs(root)
        let premiered = root.text("premiered") ?? root.text("releasedate")
        var result = MovieMetadata(
            title: root.text("title"), originalTitle: root.text("originaltitle"),
            year: root.text("year").flatMap { Int($0) } ?? premiered?.leadingYear, releaseDate: premiered,
            overview: root.text("plot") ?? root.text("outline"), tagline: root.text("tagline"),
            rating: rating(root), runtime: root.text("runtime").flatMap { Int($0) },
            genres: root.texts("genre"), credits: credits(root),
            posterURL: thumb(root, aspect: "poster"), backdropURL: fanart(root),
            tmdbID: ids.tmdb, imdbID: ids.imdb,
            collection: collection(root), sources: ["nfo"])
        result.sortTitle = root.text("sorttitle")
        result.nfoDetails = details(root)
        return result
    }

    public static func parseTVShowNFO(contentsOf url: URL) throws -> SeriesMetadata? {
        guard let root = try loadXML(url, root: "tvshow") else {
            let ids = idsFromText(url)
            guard ids.tmdb != nil || ids.imdb != nil else { return nil }
            return SeriesMetadata(tmdbID: ids.tmdb, imdbID: ids.imdb, sources: ["nfo"])
        }
        let ids = uniqueIDs(root)
        let premiered = root.text("premiered")
        var result = SeriesMetadata(
            title: root.text("title"), originalTitle: root.text("originaltitle"),
            year: root.text("year").flatMap { Int($0) } ?? premiered?.leadingYear, firstAirDate: premiered,
            overview: root.text("plot") ?? root.text("outline"), rating: rating(root), status: root.text("status"),
            genres: root.texts("genre"), credits: credits(root),
            posterURL: thumb(root, aspect: "poster"), backdropURL: fanart(root),
            tmdbID: ids.tmdb, tvmazeID: ids.tvmaze, imdbID: ids.imdb, sources: ["nfo"])
        result.sortTitle = root.text("sorttitle")
        result.nfoDetails = details(root)
        return result
    }

    public static func parseEpisodeNFO(contentsOf url: URL, season: Int, episode: Int) throws -> EpisodeMetadata? {
        let roots = try episodeRoots(url)
        let matching = roots.first { root in
            (root.text("season").flatMap(Int.init) ?? season) == season && root.text("episode").flatMap(Int.init) == episode
        }
        let implicit = roots.count == 1 && roots.first?.text("episode") == nil ? roots.first : nil
        return (matching ?? implicit).map { episodeMetadata($0, season: season, episode: episode) }
    }

    public static func parseMultiEpisodeNFO(contentsOf url: URL) throws -> [EpisodeMetadata] {
        try episodeRoots(url).compactMap { root in
            guard let season = root.text("season").flatMap(Int.init),
                  let episode = root.text("episode").flatMap(Int.init),
                  season >= 0, episode >= 0 else { return nil }
            return episodeMetadata(root, season: season, episode: episode)
        }
    }

    private static func episodeRoots(_ url: URL) throws -> [XMLElement] {
        let text = try readText(url)
        guard let start = text.range(of: "<episodedetails"),
              let end = text.range(of: "</episodedetails>", options: .backwards),
              start.lowerBound < end.lowerBound else { return [] }
        let payload = text[start.lowerBound..<end.upperBound]
        let xml = try XMLDocument(xmlString: "<episodes>\(payload)</episodes>", options: [.nodeLoadExternalEntitiesNever])
        return xml.rootElement()?.elements(forName: "episodedetails") ?? []
    }

    private static func episodeMetadata(_ root: XMLElement, season: Int, episode: Int) -> EpisodeMetadata {
        EpisodeMetadata(seasonNumber: season, episodeNumber: episode,
                        title: root.text("title"), overview: root.text("plot"), airDate: root.text("aired"),
                        stillURL: thumb(root, aspect: nil), runtime: root.text("runtime").flatMap(Int.init),
                        rating: rating(root))
    }

    private static func details(_ root: XMLElement) -> NFODetails? {
        var ids: [String: String] = [:]
        for element in root.elements(forName: "uniqueid") {
            guard let type = element.attribute(forName: "type")?.stringValue?.nilIfBlank?.lowercased(),
                  let value = element.stringValue?.nilIfBlank, ids[type] == nil else { continue }
            ids[type] = value
        }
        let lock: Bool? = switch root.text("lockdata")?.lowercased() {
        case "true", "1": true
        case "false", "0": false
        default: nil
        }
        let details = NFODetails(mpaa: root.text("mpaa"), studios: root.texts("studio"),
                                 countries: root.texts("country"), tags: root.texts("tag"), ids: ids, lockData: lock)
        return details == NFODetails() ? nil : details
    }

    private static func collection(_ root: XMLElement) -> CollectionInfo? {
        guard let set = root.elements(forName: "set").first,
              let name = set.text("name") ?? (set.children?.contains(where: { $0.kind == .element }) == true
                                              ? nil : set.stringValue?.nilIfBlank) else { return nil }
        return CollectionInfo(tmdbID: set.text("tmdbid").flatMap(Int.init), name: name)
    }

    private static func uniqueIDs(_ root: XMLElement) -> (tmdb: Int?, imdb: String?, tvmaze: Int?) {
        var tmdb = root.text("tmdbid").flatMap { Int($0) }
        var imdb = root.text("imdbid") ?? root.text("imdb_id")
        var tvmaze: Int?
        for el in root.elements(forName: "uniqueid") {
            let type = el.attribute(forName: "type")?.stringValue?.lowercased()
            let value = el.stringValue?.nilIfBlank
            switch type {
            case "tmdb": tmdb = tmdb ?? value.flatMap { Int($0) }
            case "imdb": imdb = imdb ?? value
            case "tvmaze": tvmaze = value.flatMap { Int($0) }
            default: break
            }
        }
        if imdb == nil, let id = root.text("id"), id.hasPrefix("tt") { imdb = id }
        return (tmdb, imdb, tvmaze)
    }

    private static func rating(_ root: XMLElement) -> Double? {
        if let ratings = root.elements(forName: "ratings").first {
            let all = ratings.elements(forName: "rating")
            let chosen = all.first { $0.attribute(forName: "default")?.stringValue == "true" } ?? all.first
            if let v = chosen?.text("value").flatMap(Double.init) { return v }
        }
        return root.text("rating").flatMap(Double.init)
    }

    private static func credits(_ root: XMLElement) -> [PersonCredit] {
        var result: [PersonCredit] = []
        for (i, actor) in root.elements(forName: "actor").enumerated() {
            guard let name = actor.text("name") else { continue }
            result.append(PersonCredit(name: name, role: .cast, character: actor.text("role"),
                                       order: actor.text("order").flatMap { Int($0) } ?? i,
                                       tmdbID: actor.text("tmdbid").flatMap { Int($0) },
                                       profileURL: actor.text("thumb").flatMap(URL.init(string:))))
        }
        for name in root.texts("director") {
            result.append(PersonCredit(name: name, role: .director, order: result.count))
        }
        for name in root.texts("credits") {
            result.append(PersonCredit(name: name, role: .writer, order: result.count))
        }
        return result
    }

    private static func thumb(_ root: XMLElement, aspect: String?) -> URL? {
        let thumbs = root.elements(forName: "thumb")
        let chosen = thumbs.first { aspect == nil || $0.attribute(forName: "aspect")?.stringValue == aspect }
            ?? (aspect == "poster" ? thumbs.first { $0.attribute(forName: "aspect") == nil } : nil)
        return chosen?.stringValue?.nilIfBlank.flatMap(URL.init(string:))
    }

    private static func fanart(_ root: XMLElement) -> URL? {
        root.elements(forName: "fanart").first?.elements(forName: "thumb").first?.stringValue?.nilIfBlank
            .flatMap(URL.init(string:))
    }
}

private extension XMLElement {
    func text(_ name: String) -> String? {
        elements(forName: name).first?.stringValue?.nilIfBlank
    }

    func texts(_ name: String) -> [String] {
        elements(forName: name).compactMap { $0.stringValue?.nilIfBlank }
    }
}
