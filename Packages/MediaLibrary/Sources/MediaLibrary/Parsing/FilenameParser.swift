import Foundation

/// Result of parsing a media file path.
public struct ParsedMedia: Sendable, Equatable, Codable {
    public var kind: MediaKind
    /// Movie title, series title, or extra title (for `.extra`).
    public var title: String
    public var year: Int?
    public var season: Int?
    public var episode: Int?
    /// Last episode of a multi-episode file (`S01E01-E03` → 3).
    public var episodeEnd: Int?
    public var episodeTitle: String?
    /// Label distinguishing versions of the same work ("2160p", "Director's Cut").
    public var versionLabel: String?
    public var edition: String?
    /// Normalized resolution token found in the name ("2160p", "1080p", …).
    public var resolution: String?
    public var tmdbID: Int?
    public var imdbID: String?
    public var extraKind: ExtraKind?
    /// For extras: the title / year of the work they belong to (from folders).
    public var ownerTitle: String?
    public var ownerYear: Int?
    /// For extras: whether the owner looks like a series (extras inside a show folder).
    public var ownerIsSeries: Bool
    /// Secondary title, e.g. the English half of "霸王别姬 Farewell My Concubine".
    public var alternateTitle: String?
    /// Episode air date in ISO `YYYY-MM-DD` format when parsed from date-based naming.
    public var airDate: String?

    public init(kind: MediaKind, title: String, year: Int? = nil, season: Int? = nil, episode: Int? = nil,
                episodeEnd: Int? = nil, episodeTitle: String? = nil, versionLabel: String? = nil,
                edition: String? = nil, resolution: String? = nil, tmdbID: Int? = nil, imdbID: String? = nil,
                extraKind: ExtraKind? = nil, ownerTitle: String? = nil, ownerYear: Int? = nil,
                ownerIsSeries: Bool = false, alternateTitle: String? = nil, airDate: String? = nil) {
        self.kind = kind; self.title = title; self.year = year; self.season = season; self.episode = episode
        self.episodeEnd = episodeEnd; self.episodeTitle = episodeTitle; self.versionLabel = versionLabel
        self.edition = edition; self.resolution = resolution; self.tmdbID = tmdbID; self.imdbID = imdbID
        self.extraKind = extraKind; self.ownerTitle = ownerTitle; self.ownerYear = ownerYear
        self.ownerIsSeries = ownerIsSeries; self.alternateTitle = alternateTitle; self.airDate = airDate
    }

    /// All episode numbers covered by the file.
    public var episodes: [Int] {
        guard let episode else { return [] }
        guard let end = episodeEnd, end > episode else { return [episode] }
        return Array(episode...end)
    }
}

/// Parses file paths following Plex / Jellyfin / Kodi / Infuse / scene and
/// common Chinese naming conventions.
public enum FilenameParser {
    public static let videoExtensions: Set<String> = [
        "mkv", "mp4", "m4v", "mov", "avi", "wmv", "ts", "m2ts", "mts", "mpg", "mpeg", "webm",
        "flv", "iso", "rmvb", "rm", "vob", "ogv", "3gp", "divx", "asf", "strm",
    ]

    public static func isVideoFile(_ name: String) -> Bool {
        videoExtensions.contains((name as NSString).pathExtension.lowercased())
    }

    static func isDiscNumberFolder(_ name: String) -> Bool {
        P.discFolder.contains(name.trimmed)
    }

    static func isGenericName(_ name: String) -> Bool {
        P.genericName.contains(name.trimmed)
    }

    public static func parse(url: URL) -> ParsedMedia { parse(path: url.path) }

    /// Parses a path. Pass a path *relative to the library root* when
    /// possible so that the root folder name never leaks into titles.
    public static func parse(path: String) -> ParsedMedia {
        var components = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard let fileName = components.popLast() else { return ParsedMedia(kind: .movie, title: "") }
        let dirs = components
        let ext = (fileName as NSString).pathExtension
        var stem = fileName
        if !ext.isEmpty, ext.count <= 5, !ext.contains(" ") { stem = (fileName as NSString).deletingPathExtension }

        // IDs: file name first, then folders from nearest to farthest.
        var tmdbID: Int?
        var imdbID: String?
        for candidate in [stem] + dirs.reversed() {
            if tmdbID == nil, let m = P.tmdbTag.firstMatch(in: candidate), let id = m.group(1).flatMap({ Int($0) }) {
                tmdbID = id
            }
            if imdbID == nil {
                if let m = P.imdbTag.firstMatch(in: candidate) { imdbID = m.group(1)?.lowercased() }
                else if let m = P.bareIMDb.firstMatch(in: candidate) { imdbID = m.group(1)?.lowercased() }
            }
        }

        let resolution = P.resolution.firstMatch(in: stem).flatMap { normalizeResolution($0.group(1)) }
        let edition = detectEdition(in: stem)

        // 1. Extras.
        if let extra = parseExtra(stem: stem, dirs: dirs) {
            var parsed = extra
            parsed.tmdbID = tmdbID; parsed.imdbID = imdbID
            parsed.resolution = resolution
            return parsed
        }

        // 2. Episodes.
        let (stripped, hadLeadingGroup) = stripTagsWithInfo(stem)
        let dirSeason = dirs.last.flatMap(seasonFolderInfo)
        if var ep = parseEpisode(stem: stripped, rawStem: stem, dirs: dirs,
                                 inSeasonFolder: dirSeason != nil, hadLeadingGroup: hadLeadingGroup,
                                 dirSeason: dirSeason) {
            var seriesTitle: String?
            var seriesYear: Int?
            if let dirSeason {
                if let embedded = dirSeason.seriesName, !embedded.isEmpty {
                    (seriesTitle, seriesYear) = cleanTitle(embedded)
                } else if dirs.count >= 2 {
                    (seriesTitle, seriesYear) = cleanTitle(stripTags(dirs[dirs.count - 2]))
                }
            }
            if seriesTitle?.isEmpty ?? true, !ep.prefix.isEmpty {
                (seriesTitle, seriesYear) = cleanTitle(ep.prefix)
            }
            if seriesTitle?.isEmpty ?? true, let parent = dirs.last {
                (seriesTitle, seriesYear) = cleanTitle(stripTags(parent))
            }
            if seriesYear == nil, let parent = dirs.last, let title = seriesTitle, !title.isEmpty {
                let folder = cleanTitle(stripTags(parent))
                if folder.year != nil,
                   TitleNormalizer.matchKey(title: folder.title, year: nil) == TitleNormalizer.matchKey(title: title, year: nil) {
                    seriesYear = folder.year
                }
            }
            if ep.season == nil { ep.season = dirSeason?.season ?? 1 }
            let episodeTitle = cleanEpisodeTitle(ep.suffix)
            return ParsedMedia(
                kind: .episode, title: seriesTitle ?? "", year: seriesYear, season: ep.season,
                episode: ep.episode, episodeEnd: ep.episodeEnd,
                episodeTitle: episodeTitle.isEmpty ? nil : episodeTitle,
                versionLabel: edition ?? resolution, edition: edition, resolution: resolution,
                tmdbID: tmdbID, imdbID: imdbID, airDate: ep.airDate)
        }

        // 3. Movies.
        var versionLabel: String?
        var titlePart = stripped
        if let m = P.versionSuffix.firstMatch(in: stripped), let head = m.group(1), let label = m.group(2) {
            titlePart = head
            versionLabel = label.trimmingCharacters(in: CharacterSet(charactersIn: " -[](){}")).trimmed
        } else if let m = P.plexEdition.firstMatch(in: stem), let label = m.group(1) {
            versionLabel = label
        }
        var (title, year) = cleanTitle(titlePart)
        var alternate: String?
        (title, alternate) = splitBilingual(title)

        // Generic or empty file names: use the folder.
        let parent = dirs.last.map(stripTags)
        if let parent, title.isEmpty || P.genericName.contains(title) || P.genericName.contains(stem) {
            if P.discFolder.contains(parent.trimmed), dirs.count >= 2 {
                let outer = cleanTitle(stripTags(dirs[dirs.count - 2]))
                (title, alternate) = splitBilingual(outer.title)
                year = year ?? outer.year
                if versionLabel == nil { versionLabel = parent.trimmed }
            } else {
                let folder = cleanTitle(parent)
                (title, alternate) = splitBilingual(folder.title)
                year = year ?? folder.year
            }
        } else if year == nil, let parent {
            // "The Matrix (1999)/The Matrix.mkv" → borrow the folder's year.
            let folder = cleanTitle(parent)
            if folder.year != nil,
               TitleNormalizer.matchKey(title: folder.title, year: nil) == TitleNormalizer.matchKey(title: title, year: nil) {
                year = folder.year
            }
        }
        let folderEdition = parent.flatMap(detectEdition)
        return ParsedMedia(
            kind: .movie, title: title, year: year,
            versionLabel: versionLabel ?? edition ?? folderEdition ?? resolution,
            edition: edition ?? folderEdition ?? (versionLabel.flatMap(detectEdition)),
            resolution: resolution ?? versionLabel.flatMap { P.resolution.firstMatch(in: $0) }
                .flatMap { normalizeResolution($0.group(1)) },
            tmdbID: tmdbID, imdbID: imdbID, alternateTitle: alternate)
    }

    // MARK: - Extras

    private static func extraKind(forFolder name: String) -> ExtraKind? {
        let key = name.lowercased().replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: ".", with: " ").replacingOccurrences(of: "-", with: " ").collapsingWhitespace
        return P.extraFolders[key]
    }

    /// "Inception (2010) Extras" → "Inception (2010)".
    private static func strippingExtrasSuffix(_ name: String) -> String? {
        guard let m = P.extrasSuffixFolder.firstMatch(in: name), let head = m.group(1) else { return nil }
        return head.trimmed
    }

    private static func parseExtra(stem: String, dirs: [String]) -> ParsedMedia? {
        // a) Plex-style suffix: "Inception (2010)-trailer.mkv"
        if let m = P.extraSuffix.firstMatch(in: stem), let head = m.group(1), let suffix = m.group(2) {
            let kind = P.extraSuffixKinds[suffix.lowercased()] ?? .other
            let owner = cleanTitle(stripTags(head))
            let ownerTitle = owner.title.isEmpty ? dirs.last.map { cleanTitle(stripTags($0)).title } : owner.title
            return ParsedMedia(kind: .extra, title: kind.defaultTitle, extraKind: kind,
                               ownerTitle: ownerTitle, ownerYear: owner.year ?? dirs.last.flatMap { cleanTitle($0).year })
        }

        // b) Folder-based: nearest extras folder wins.
        var kind: ExtraKind?
        var index = dirs.count - 1
        while index >= 0 {
            if let k = extraKind(forFolder: dirs[index]) {
                if kind == nil { kind = k }   // nearest folder wins
                index -= 1
                continue
            }
            if strippingExtrasSuffix(dirs[index]) != nil {
                kind = kind ?? .other
            }
            break
        }
        guard let kind else { return nil }

        var ownerTitle: String?
        var ownerYear: Int?
        var ownerIsSeries = false
        if index >= 0 {
            var ownerFolder = strippingExtrasSuffix(dirs[index]) ?? dirs[index]
            if seasonFolderInfo(ownerFolder) != nil, index >= 1 {
                ownerIsSeries = true
                ownerFolder = dirs[index - 1]
            }
            (ownerTitle, ownerYear) = cleanTitle(stripTags(ownerFolder))
        }
        let title = stripTags(stem).replacingOccurrences(of: "_", with: " ").collapsingWhitespace
        return ParsedMedia(kind: .extra, title: title, extraKind: kind, ownerTitle: ownerTitle,
                           ownerYear: ownerYear, ownerIsSeries: ownerIsSeries)
    }

    // MARK: - Episodes

    struct EpisodeMatch {
        var season: Int?
        var episode: Int
        var episodeEnd: Int?
        var airDate: String?
        var prefix: String
        var suffix: String
    }

    static func parseEpisode(stem: String, inSeasonFolder: Bool) -> EpisodeMatch? {
        parseEpisode(stem: stem, rawStem: stem, dirs: [], inSeasonFolder: inSeasonFolder, hadLeadingGroup: false, dirSeason: nil)
    }

    static func parseEpisode(stem: String, rawStem: String, dirs: [String],
                             inSeasonFolder: Bool, hadLeadingGroup: Bool, dirSeason: SeasonFolder?) -> EpisodeMatch? {
        func make(_ m: Rx.Match, season: Int?, episode: Int?, rangeText: String?, airDate: String? = nil) -> EpisodeMatch? {
            guard let episode else { return nil }
            var end: Int?
            if let rangeText {
                let numbers = P.digits.matches(in: rangeText).compactMap { $0.group(0).flatMap { Int($0) } }
                if let last = numbers.last, last > episode, last - episode < 100 { end = last }
            }
            return EpisodeMatch(season: season, episode: episode, episodeEnd: end, airDate: airDate,
                                prefix: String(stem[..<m.range.lowerBound]),
                                suffix: String(stem[m.range.upperBound...]))
        }

        if let m = P.sxxexx.firstMatch(in: stem) {
            return make(m, season: m.group(1).flatMap { Int($0) }, episode: m.group(2).flatMap { Int($0) },
                        rangeText: m.group(3))
        }
        if let m = P.nxnn.firstMatch(in: stem) {
            return make(m, season: m.group(1).flatMap { Int($0) }, episode: m.group(2).flatMap { Int($0) },
                        rangeText: m.group(3))
        }
        // Chinese: 第1季 第2集 / 第02集 / 第1-3集 / S01 第2集
        if let em = P.cnEpisode.firstMatch(in: stem) {
            let episode = em.group(1).flatMap(ChineseNumber.parse)
            let end = em.group(2).flatMap(ChineseNumber.parse)
            var season: Int?
            var prefixEnd = em.range.lowerBound
            if let sm = P.cnSeason.firstMatch(in: stem) {
                season = sm.group(1).flatMap(ChineseNumber.parse)
                prefixEnd = min(prefixEnd, sm.range.lowerBound)
            } else if let sm = P.seasonOnly.firstMatch(in: String(stem[..<em.range.lowerBound])) {
                season = sm.group(1).flatMap { Int($0) }
                prefixEnd = min(prefixEnd, sm.range.lowerBound)
            }
            guard let episode else { return nil }
            return EpisodeMatch(season: season, episode: episode,
                                episodeEnd: end.flatMap { $0 > episode ? $0 : nil },
                                prefix: String(stem[..<prefixEnd]), suffix: String(stem[em.range.upperBound...]))
        }
        if let m = P.epOnly.firstMatch(in: stem) {
            guard var match = make(m, season: nil, episode: m.group(1).flatMap { Int($0) }, rangeText: m.group(2))
            else { return nil }
            if let sm = P.seasonOnly.firstMatch(in: match.prefix) {
                match.season = sm.group(1).flatMap { Int($0) }
                match.prefix = String(match.prefix[..<sm.range.lowerBound])
            }
            return match
        }
        // Air-date naming: Show.2024-03-15.1080p.mkv, The.Daily.Show.2024.03.16.720p.mkv
        if let m = P.airDate.firstMatch(in: stem),
           let y = m.group(1).flatMap({ Int($0) }),
           let mo = m.group(3).flatMap({ Int($0) }),
           let d = m.group(4).flatMap({ Int($0) }),
           isValidCalendarDate(year: y, month: mo, day: d) {
            let withoutDate = stem.replacingCharacters(in: m.range, with: " ")
            let hasOtherYear = P.bracketYear.firstMatch(in: withoutDate) != nil
            let hasMovieAncestor = !inSeasonFolder
                && dirs.contains(where: { P.movieRootFolders.contains($0.lowercased()) })
                && !dirs.contains(where: { P.tvRootFolders.contains($0.lowercased()) })
            let prefix = String(stem[..<m.range.lowerBound])
            let hasPrefixTitle = !cleanTitle(prefix).title.isEmpty
            let validParent = dirs.last.map {
                let low = $0.lowercased()
                return !P.movieRootFolders.contains(low) && !P.genericRootFolders.contains(low)
            } ?? false
            if !hasOtherYear && !hasMovieAncestor && (hasPrefixTitle || validParent) {
                let iso = String(format: "%04d-%02d-%02d", y, mo, d)
                return make(m, season: dirSeason?.season ?? y, episode: mo * 100 + d, rangeText: nil, airDate: iso)
            }
        }
        let hasResolutionTag = P.resolution.firstMatch(in: rawStem) != nil
        let hasTVAncestor = dirs.contains(where: { P.tvRootFolders.contains($0.lowercased()) })
        let hasMovieAncestor = !inSeasonFolder
            && dirs.contains(where: { P.movieRootFolders.contains($0.lowercased()) })
            && !hasTVAncestor
        let hasSquareBracketTag = rawStem.contains("[") || rawStem.contains("【")
        // Dash-separated episode number (inside or outside Season folders):
        // "[SubsPlease] Sousou no Frieren - 28 (1080p) [ABCDEF12].mkv", "Show Name - 01.mkv", "Detective Conan - 1120.mkv"
        for m in P.dashNumber.matches(in: stem) {
            guard let rawDigits = m.group(1), let n = Int(rawDigits), !(1900...2099).contains(n) else { continue }
            let prefix = String(stem[..<m.range.lowerBound])
            if P.badNumberPrefix.contains(prefix.trimmed) { continue }
            if !inSeasonFolder && cleanTitle(prefix).title.isEmpty { continue }
            if P.resolutionNumbers.contains(n) && !(inSeasonFolder || hasResolutionTag) { continue }
            if !inSeasonFolder && !hadLeadingGroup && rawDigits.count < 2 { continue }
            return make(m, season: nil, episode: n, rangeText: m.group(2))
        }
        // Bracketed episode number: "[SubGroup][Show Name][01]", "[Sub] Show [12]"
        for m in P.bracketEpisode.matches(in: stem) {
            guard let rawDigits = m.group(1), let n = Int(rawDigits), !(1900...2099).contains(n) else { continue }
            if P.resolutionNumbers.contains(n) && !(inSeasonFolder || hasResolutionTag) { continue }
            let prefix = String(stem[..<m.range.lowerBound])
            if !inSeasonFolder {
                if cleanTitle(prefix).title.isEmpty {
                    let validParent = dirs.last.map {
                        let low = $0.lowercased()
                        return !P.movieRootFolders.contains(low) && !P.genericRootFolders.contains(low)
                    } ?? false
                    guard hadLeadingGroup && P.bracketYear.firstMatch(in: stem) == nil && validParent else { continue }
                }
                if !hadLeadingGroup && rawDigits.count < 2 { continue }
            }
            return make(m, season: nil, episode: n, rangeText: m.group(2))
        }
        // Flat directory 3-4 digit absolute episode number: "One Piece 1085.mkv", "Naruto 220 [1080p].mkv"
        for m in P.absoluteTrailingNumber.matches(in: stem) {
            guard let rawDigits = m.group(1), let n = Int(rawDigits), n >= 100, !(1900...2099).contains(n) else { continue }
            if P.resolutionNumbers.contains(n) && !inSeasonFolder { continue }
            if hasMovieAncestor { continue }
            let prefix = String(stem[..<m.range.lowerBound])
            let suffix = String(stem[m.range.upperBound...])
            let hasVersionSuffix = m.group(2) != nil
            if P.badNumberPrefix.contains(prefix.trimmed) { continue }
            let prefixTitle = cleanTitle(prefix).title
            if prefixTitle.isEmpty { continue }
            let suffixWithoutYear = P.bracketYear.replacing(in: suffix, with: " ")
            if !cleanEpisodeTitle(suffixWithoutYear).isEmpty { continue }
            let hasBracketYear = P.bracketYear.firstMatch(in: stem) != nil
            let stemWithoutBracketYear = P.bracketYear.replacing(in: stem, with: " ")
            let hasBareYear = P.yearToken.firstMatch(in: stemWithoutBracketYear) != nil
            let strongEpisodeContext = inSeasonFolder || hasTVAncestor || hadLeadingGroup
            if hasBareYear && !strongEpisodeContext { continue }
            if hasBracketYear && !strongEpisodeContext {
                guard n >= 1000 && (hasSquareBracketTag || hasVersionSuffix) else { continue }
            }
            if n < 1000 && !strongEpisodeContext && !hasSquareBracketTag && !hasVersionSuffix { continue }
            if !strongEpisodeContext, let parent = dirs.last, P.bracketYear.firstMatch(in: parent) != nil {
                let parentTitle = cleanTitle(stripTags(parent)).title
                let stemTitle = cleanTitle(stem).title
                if !parentTitle.isEmpty {
                    let parentKey = TitleNormalizer.matchKey(title: parentTitle, year: nil)
                    if parentKey == TitleNormalizer.matchKey(title: stemTitle, year: nil)
                        || (n < 1000 && parentKey == TitleNormalizer.matchKey(title: prefixTitle, year: nil)) {
                        continue
                    }
                }
            }
            return EpisodeMatch(season: nil, episode: n, episodeEnd: nil, airDate: nil, prefix: prefix, suffix: "")
        }
        let validTVShowParent = hasTVAncestor && !hasMovieAncestor && (dirs.last.map {
            let low = $0.lowercased()
            return !P.tvRootFolders.contains(low) && !P.movieRootFolders.contains(low) && !P.genericRootFolders.contains(low)
        } ?? false)
        guard inSeasonFolder || validTVShowParent else { return nil }
        // Inside "Season 01" or "TV/Show Name/01.mkv": "02.mkv", "02 - Title.mkv", "1085.mkv"
        if let m = P.leadingNumber.firstMatch(in: stem), let n = m.group(1).flatMap({ Int($0) }), !(1900...2099).contains(n) {
            if !inSeasonFolder && P.resolutionNumbers.contains(n) { return nil }
            if !inSeasonFolder, let parent = dirs.last {
                let parentTitle = cleanTitle(stripTags(parent)).title
                let stemTitle = cleanTitle(stem).title
                if !parentTitle.isEmpty,
                   TitleNormalizer.matchKey(title: parentTitle, year: nil) == TitleNormalizer.matchKey(title: stemTitle, year: nil) {
                    return nil
                }
            }
            return make(m, season: nil, episode: n, rangeText: nil)
        }
        return nil
    }

    private static func isValidCalendarDate(year: Int, month: Int, day: Int) -> Bool {
        guard (1...12).contains(month), day >= 1 else { return false }
        let isLeap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
        let daysInMonth = [31, isLeap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][month - 1]
        return day <= daysInMonth
    }

    struct SeasonFolder {
        var season: Int
        var seriesName: String?
    }

    /// Recognizes "Season 01", "S02", "Specials", "第1季", "第一季",
    /// "Breaking.Bad.S01.1080p", "黑镜 第1季".
    static func seasonFolderInfo(_ name: String) -> SeasonFolder? {
        let n = name.trimmed
        if P.specialsFolder.contains(n) { return SeasonFolder(season: 0) }
        if let m = P.seasonFolder.firstMatch(in: n), let s = m.group(1).flatMap({ Int($0) }) {
            return SeasonFolder(season: s)
        }
        if let m = P.cnSeasonFolder.firstMatch(in: n), let s = m.group(2).flatMap(ChineseNumber.parse) {
            let series = m.group(1)?.trimmed
            return SeasonFolder(season: s, seriesName: (series?.isEmpty ?? true) ? nil : series)
        }
        if let m = P.embeddedSeasonFolder.firstMatch(in: n), let s = (m.group(2) ?? m.group(3)).flatMap({ Int($0) }) {
            return SeasonFolder(season: s, seriesName: m.group(1))
        }
        return nil
    }

    // MARK: - Title cleaning

    /// Removes ID tags, Plex edition tags and leading release-group brackets.
    static func stripTags(_ s: String) -> String {
        stripTagsWithInfo(s).text
    }

    static func stripTagsWithInfo(_ s: String) -> (text: String, hadLeadingGroup: Bool) {
        var out = P.idTags.replacing(in: s, with: " ")
        out = P.plexEditionTag.replacing(in: out, with: " ")

        // Strip inline/trailing pure metadata/tech/CRC32 brackets while preserving years and episode numbers.
        let bracketMatches = P.anyBracketTag.matches(in: out)
        for m in bracketMatches.reversed() {
            guard let full = m.group(0), full.count >= 2 else { continue }
            let inner = String(full.dropFirst().dropLast())
            if isBracketMetadataTag(inner) {
                out.replaceSubrange(m.range, with: " ")
            }
        }

        var hadLeadingGroup = false
        out = out.collapsingWhitespace

        // Strip leading pure metadata brackets first (e.g. 【高清】, 【4月新番】, (BD)).
        while let m = P.leadingAnyBracket.firstMatch(in: out), let full = m.group(0) {
            let inner = String(full.trimmed.dropFirst().dropLast())
            if isBracketMetadataTag(inner) {
                let after = String(out[m.range.upperBound...]).collapsingWhitespace
                if after.isEmpty { break }
                out = after
                hadLeadingGroup = true
            } else {
                break
            }
        }

        // Strip leading release-group bracket [SubGroup] / 【字幕组】 when followed by actual content.
        if let first = P.leadingSquareBracket.firstMatch(in: out) {
            let rest = String(out[first.range.upperBound...]).collapsingWhitespace
            if !rest.isEmpty,
               !P.onlyBracketYear.contains(rest),
               !P.onlyEpisodeBracket.contains(rest),
               !P.startsWithEpisodeMarker.contains(rest) {
                out = rest
                hadLeadingGroup = true
                while true {
                    var joinedByConnector = false
                    var candidate = out
                    if let conn = P.leadingGroupConnector.firstMatch(in: out) {
                        let afterConn = String(out[conn.range.upperBound...]).collapsingWhitespace
                        if P.leadingSquareBracket.firstMatch(in: afterConn) != nil {
                            joinedByConnector = true
                            candidate = afterConn
                        }
                    }
                    guard let next = P.leadingSquareBracket.firstMatch(in: candidate), let full = next.group(0) else {
                        break
                    }
                    let inner = String(full.trimmed.dropFirst().dropLast()).trimmed
                    let after = String(candidate[next.range.upperBound...]).collapsingWhitespace
                    if isBracketMetadataTag(inner) {
                        if after.isEmpty { break }
                        out = after
                        continue
                    }
                    let isPureEpisodeLike = P.pureEpisodeBracketInner.contains(inner)
                    let isYearBracket = P.pureYearInner.contains(inner)
                    if joinedByConnector {
                        if !isPureEpisodeLike && !isYearBracket && !after.isEmpty
                            && !P.onlyBracketYear.contains(after)
                            && !P.onlyEpisodeBracket.contains(after)
                            && !P.startsWithEpisodeMarker.contains(after) {
                            out = after
                            continue
                        }
                        break
                    }
                    let followedByBareText = !after.isEmpty
                        && !after.hasPrefix("[") && !after.hasPrefix("【") && !after.hasPrefix("(")
                        && !P.onlyBracketYear.contains(after)
                        && !P.startsWithEpisodeMarker.contains(after)
                    if !isPureEpisodeLike && !isYearBracket && followedByBareText {
                        out = after
                        continue
                    }
                    break
                }
            }
        }
        return (out.collapsingWhitespace, hadLeadingGroup)
    }

    private static func isBracketMetadataTag(_ content: String) -> Bool {
        let trimmed = content.trimmed
        if trimmed.isEmpty { return true }
        if P.crc32Hex.contains(trimmed) && P.hasHexLetter.contains(trimmed) { return true }
        if P.cjkAnimeTag.contains(trimmed) { return true }
        if P.pureYearInner.contains(trimmed) || P.pureEpisodeBracketInner.contains(trimmed) { return false }
        let tokens = trimmed.split(whereSeparator: { " _|/,+".contains($0) || $0.isWhitespace }).map(String.init)
        guard !tokens.isEmpty else { return true }
        return tokens.allSatisfy(isBracketJunkToken)
    }

    private static func isBracketJunkToken(_ token: String) -> Bool {
        let t = token.trimmingCharacters(in: CharacterSet(charactersIn: "()[]{}-"))
        if t.isEmpty { return false }
        if Int(t) != nil { return false }
        if isJunkToken(t) { return true }
        if P.cjkAnimeTag.contains(t) { return true }
        if P.extraBracketJunkWords.contains(t.lowercased()) { return true }
        if t.contains(".") {
            let parts = t.split(separator: ".").map(String.init)
            if parts.count > 1, parts.allSatisfy({ isJunkToken($0) || P.extraBracketJunkWords.contains($0.lowercased()) }) {
                return true
            }
        }
        return false
    }

    /// Turns "The.Matrix.1999.1080p.BluRay.x264-GRP" into ("The Matrix", 1999).
    static func cleanTitle(_ raw: String) -> (title: String, year: Int?) {
        var s = raw
        // Parenthesised / bracketed year.
        if let m = P.bracketYear.firstMatch(in: s), let y = m.group(1).flatMap({ Int($0) }), m.range.lowerBound > s.startIndex {
            let head = String(s[..<m.range.lowerBound])
            return (finishTitle(head), y)
        }
        s = s.replacingOccurrences(of: "_", with: " ")
        if s.contains(" ") {
            // "Dr. Strangelove" keeps its dot; "Mr.Robot" style dots become spaces.
            s = P.dotNotBeforeSpace.replacing(in: s, with: " ")
        } else {
            s = s.replacingOccurrences(of: ".", with: " ")
        }
        s = s.replacingOccurrences(of: "[", with: " ").replacingOccurrences(of: "]", with: " ")
            .replacingOccurrences(of: "【", with: " ").replacingOccurrences(of: "】", with: " ")
        let tokens = s.split(separator: " ").map(String.init)
        guard !tokens.isEmpty else { return ("", nil) }

        func isYear(_ i: Int) -> Bool {
            tokens[i].count == 4 && Int(tokens[i]).map { (1900...2099).contains($0) } == true
        }
        // The first word is always part of the title ("1917.2019", "Web Therapy").
        let firstJunk = tokens.indices.dropFirst().first(where: { isJunkToken(tokens[$0]) }) ?? tokens.count
        // Year: the last 4-digit token before the junk section, else the first one after it
        // ("Movie.Extended.2010.1080p").
        var yearIndex = (1..<max(firstJunk, 1)).reversed().first(where: isYear)
        if yearIndex == nil, firstJunk < tokens.count {
            yearIndex = (firstJunk..<tokens.count).first(where: isYear)
        }
        let end = min(firstJunk, yearIndex ?? tokens.count)
        let title = finishTitle(tokens[..<end].joined(separator: " "))
        return (title, yearIndex.flatMap { Int(tokens[$0]) })
    }

    private static func finishTitle(_ s: String) -> String {
        var out = s.replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "[", with: " ")
            .replacingOccurrences(of: "]", with: " ")
            .replacingOccurrences(of: "【", with: " ")
            .replacingOccurrences(of: "】", with: " ")
        if !out.contains(" ") || P.sceneDots.contains(out) { out = out.replacingOccurrences(of: ".", with: " ") }
        out = out.collapsingWhitespace
        // Drop junk tail ("Title 1080p") and dangling separators.
        let tokens = out.split(separator: " ").map(String.init)
        if let junk = tokens.firstIndex(where: isJunkToken), junk > 0 {
            out = tokens[..<junk].joined(separator: " ")
        }
        out = out.trimmingCharacters(in: CharacterSet(charactersIn: " -–—_.,:;([{|~"))
        return out
    }

    static func cleanEpisodeTitle(_ raw: String) -> String {
        var s = stripTags(raw)
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "[", with: " ")
            .replacingOccurrences(of: "]", with: " ")
            .replacingOccurrences(of: "【", with: " ")
            .replacingOccurrences(of: "】", with: " ")
        if !s.contains(" ") || P.sceneDots.contains(s) { s = s.replacingOccurrences(of: ".", with: " ") }
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: " -–—_.,:;([{|~")).collapsingWhitespace
        guard !s.isEmpty else { return "" }
        let tokens = s.split(separator: " ").map(String.init)
        let firstJunk = tokens.firstIndex(where: { isJunkToken($0) || P.extraBracketJunkWords.contains($0.lowercased()) }) ?? tokens.count
        let kept = tokens[..<firstJunk].joined(separator: " ")
        return kept.trimmingCharacters(in: CharacterSet(charactersIn: " -–—_.,:;([{|~")).collapsingWhitespace
    }

    static func isJunkToken(_ token: String) -> Bool {
        let t = token.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "()[]{}-"))
        if t.isEmpty { return false }
        if P.junkWords.contains(t) { return true }
        if P.junkPattern.contains(t) { return true }
        if P.cjkJunk.contains(token) { return true }
        return false
    }

    /// "霸王别姬 Farewell My Concubine" → ("霸王别姬", "Farewell My Concubine").
    static func splitBilingual(_ title: String) -> (String, String?) {
        let tokens = title.split(separator: " ").map(String.init)
        guard tokens.count >= 2, TitleNormalizer.containsCJK(tokens[0]) else { return (title, nil) }
        guard let firstLatin = tokens.firstIndex(where: { !TitleNormalizer.containsCJK($0) && $0.contains(where: \.isLetter) }),
              tokens[firstLatin...].allSatisfy({ !TitleNormalizer.containsCJK($0) }) else { return (title, nil) }
        let cjk = tokens[..<firstLatin].joined(separator: " ")
        let latin = tokens[firstLatin...].joined(separator: " ")
        return (cjk, latin)
    }

    static func normalizeResolution(_ token: String?) -> String? {
        guard let t = token?.lowercased() else { return nil }
        switch t {
        case "4k", "uhd", "2160p": return "2160p"
        case "4320p", "8k": return "4320p"
        case "1080i": return "1080i"
        default: return t
        }
    }

    static func detectEdition(in s: String) -> String? {
        if let m = P.plexEdition.firstMatch(in: s), let e = m.group(1) { return e }
        guard let m = P.edition.firstMatch(in: s), let raw = m.group(1) else { return nil }
        let key = raw.lowercased().replacingOccurrences(of: ".", with: " ").replacingOccurrences(of: "_", with: " ")
        if key.hasPrefix("director") { return "Director's Cut" }
        if key.hasPrefix("extended") { return "Extended" }
        if key.hasPrefix("theatrical") { return "Theatrical" }
        if key.hasPrefix("unrated") { return "Unrated" }
        if key.hasPrefix("uncut") { return "Uncut" }
        if key.hasPrefix("remastered") { return "Remastered" }
        if key.hasPrefix("imax") { return "IMAX" }
        if key.hasPrefix("criterion") { return "Criterion" }
        if key.hasPrefix("final") { return "Final Cut" }
        if key.hasPrefix("special") { return "Special Edition" }
        if key.hasPrefix("ultimate") { return "Ultimate Edition" }
        if key.contains("导演剪辑") { return "Director's Cut" }
        if key.contains("加长") { return "Extended" }
        return raw
    }
}

private extension ExtraKind {
    var defaultTitle: String {
        switch self {
        case .featurette: "Featurette"
        case .trailer: "Trailer"
        case .behindTheScenes: "Behind the Scenes"
        case .deletedScene: "Deleted Scene"
        case .interview: "Interview"
        case .scene: "Scene"
        case .short: "Short"
        case .other: "Extra"
        }
    }
}

// MARK: - Patterns

private enum P {
    static let tmdbTag = Rx(#"[\[{(]\s*tmdb(?:id)?\s*[-=: ]\s*(\d+)\s*[\]})]"#)
    static let imdbTag = Rx(#"[\[{(]\s*imdb(?:id)?\s*[-=: ]\s*(tt\d{6,9})\s*[\]})]"#)
    static let bareIMDb = Rx(#"(?<![a-z0-9])(tt\d{7,9})(?![0-9])"#)
    static let idTags = Rx(#"[\[{(]\s*(?:tmdb|tmdbid|imdb|imdbid|tvdb|tvdbid|tvmaze|tvmazeid)\s*[-=: ]\s*[a-z0-9]+\s*[\]})]"#)
    static let plexEditionTag = Rx(#"\{\s*edition\s*[-=]\s*[^}]*\}"#)
    static let plexEdition = Rx(#"\{\s*edition\s*[-=]\s*([^}]+?)\s*\}"#)
    static let leadingGroup = Rx(#"^\s*(?:\[[^\]]*\]|【[^】]*】)\s*"#)
    static let leadingAnyBracket = Rx(#"^\s*(?:\[[^\]]*\]|【[^】]*】|\([^)]*\))\s*"#)
    static let leadingSquareBracket = Rx(#"^\s*(?:\[[^\]]*\]|【[^】]*】)\s*"#)
    static let leadingGroupConnector = Rx(#"^\s*[&+/×＆＋／,、]\s*"#)
    static let anyBracketTag = Rx(#"(\[[^\]]*\]|【[^】]*】|\([^)]*\))"#)
    static let onlyBracketYear = Rx(#"^\s*[\(\[]\s*(?:19|20)\d{2}\s*[\)\]]\s*$"#)
    static let onlyEpisodeBracket = Rx(#"^\s*[\[【]\s*\d{1,4}(?:v\d)?(?:[-~～]\d{1,4})?\s*[\]】]\s*$"#)
    static let pureYearInner = Rx(#"^(?:19|20)\d{2}$"#)
    static let pureEpisodeBracketInner = Rx(#"^\d{1,4}(?:v\d)?(?:[-~～]\d{1,4})?$"#)
    static let startsWithEpisodeMarker = Rx(#"^\s*(?:[-–—~]|s\d{1,4}[ ._-]?e\d{1,4}|\d{1,2}x\d{2,3}|(?:episode|ep|e)[ ._-]?\d{1,4}(?![a-z0-9])|第\s*"# + cnNumber + #"\s*[集话話回期季]|\d{1,4}(?:v\d)?(?:[-~～]\d{1,4})?\s*$)"#)
    static let crc32Hex = Rx(#"^[0-9a-f]{8}$"#)
    static let hasHexLetter = Rx(#"[a-f]"#)
    static let cjkAnimeTag = Rx(#"^(?:\d{1,2}月新番|\d{4}年\d{1,2}月(?:新番)?|新番|完结|连载|全\d+[集话話期]?|简日内嵌|繁日内嵌|简繁内嵌|简日双语|繁日双语|简日外挂|繁日外挂|简日|繁日|内嵌|内封|外挂|无修|无删减|字幕组|压制)$"#)
    static let extraBracketJunkWords: Set<String> = [
        "baha", "bilibili", "ani", "vcb-studio", "ma10p", "raw", "sc", "tc", "jp", "jpn",
        "sub", "ova", "sp", "ass", "srt", "ssa", "mkv", "mp4", "v2", "v3", "end",
    ]
    static let resolution = Rx(#"(?<![a-z0-9])(4320p|2160p|1440p|1080p|1080i|720p|576p|480p|4k|uhd|8k)(?![a-z0-9])"#)
    static let edition = Rx(#"(?<![a-z])(director'?s[ ._-]?cut|extended(?:[ ._-](?:edition|cut|version))?|theatrical(?:[ ._-](?:edition|cut|version))?|unrated|uncut|remastered|imax(?:[ ._-]edition)?|criterion(?:[ ._-]collection)?|final[ ._-]cut|special[ ._-]edition|ultimate[ ._-]edition|导演剪辑版|加长版)(?![a-z])"#)
    /// "Title (Year) - Label" (Plex / Jellyfin multi-version naming).
    static let versionSuffix = Rx(#"^(.*?(?:\(\s*\d{4}\s*\)|\[\s*\d{4}\s*\]))\s*-\s+(\S.*)$"#)
    static let bracketYear = Rx(#"[(\[]\s*((?:19|20)\d{2})\s*[)\]]"#)
    static let yearToken = Rx(#"(?<![a-z0-9])((?:19|20)\d{2})(?![0-9])"#)
    static let dotNotBeforeSpace = Rx(#"\.(?! )"#)
    static let sceneDots = Rx(#"^[^ ]+\.[^ ]+"#)
    static let digits = Rx(#"\d+"#)

    // Episodes
    static let sxxexx = Rx(#"(?<![a-z0-9])s(\d{1,4})[ ._-]?e(\d{1,4})((?:(?:[ ._]*-[ ._]*(?:e|ep)?|[ ._]?(?:e|ep))\d{1,4}(?![0-9pi]))*)"#)
    static let nxnn = Rx(#"(?<![a-z0-9])(\d{1,2})x(\d{2,3})(?![0-9])((?:[ ._]*-[ ._]*(?:\d{1,2}x)?\d{2,3}(?![0-9pi]))*)"#)
    static let cnNumber = #"[0-9０-９一二三四五六七八九十百零〇两]+"#
    static let cnSeason = Rx(#"第\s*("# + cnNumber + #")\s*季"#)
    static let cnEpisode = Rx(#"第\s*("# + cnNumber + #")\s*(?:[-~～至到]\s*("# + cnNumber + #")\s*)?[集话話回期]"#)
    static let epOnly = Rx(#"(?<![a-z0-9])(?:episode[ ._-]?|ep[ ._-]?|e)(\d{1,4})((?:[ ._]*-[ ._]*(?:ep|e)?\d{1,4}(?![0-9pi]))?)(?![0-9pi])"#)
    static let seasonOnly = Rx(#"(?<![a-z0-9])(?:s|season[ ._-]?)(\d{1,2})(?![0-9])"#)
    static let airDate = Rx(#"(?<![0-9])((?:19|20)\d{2})([-._])(0[1-9]|1[0-2])\2(0[1-9]|[12]\d|3[01])(?![0-9])"#)
    static let leadingNumber = Rx(#"^\s*(\d{1,4})(?:v\d)?(?![0-9])(?:\s*[-._ ]|$)"#)
    static let dashNumber = Rx(#"\s-\s(\d{1,4})(?:v\d)?((?:[-~～]\d{1,4})?)(?=\s|$|\[|\()"#)
    static let bracketEpisode = Rx(#"[\[【](\d{1,4})(?:v\d)?(?:[-~～](\d{1,4}))?[\]】]"#)
    static let absoluteTrailingNumber = Rx(#"(?<![a-z0-9.#-])(\d{3,4})(v\d)?(?=$|\s|\[|\()"#)
    static let badNumberPrefix = Rx(#"(?:^|[\s.])(?:h|x|part|pt|vol|volume|disc|disk|cd|book|chapter|no|track|apollo|area|route|room|floor|level|page|step)$"#)
    static let resolutionNumbers: Set<Int> = [360, 480, 576, 720, 1080, 1440, 2160, 4320]
    static let movieRootFolders: Set<String> = ["movies", "movie", "films", "film", "电影"]
    static let tvRootFolders: Set<String> = ["tv", "shows", "tv shows", "series", "anime", "剧集", "电视剧", "综艺", "番剧", "动漫"]
    static let genericRootFolders: Set<String> = ["downloads", "下载", "media", "video", "videos"]
    static let discFolder = Rx(#"^(?:disc|disk|cd|bd|dvd)[ ._-]*(\d{1,2}|[ivx]+)$|^(?:第[一二三四五六七八九十\d]+[碟盘卷])$"#)

    // Season folders
    static let specialsFolder = Rx(#"^(?:specials?|special episodes|sp|特别篇|特別篇|番外)$"#)
    static let seasonFolder = Rx(#"^(?:season|series|staffel|saison|temporada|stagione|s)[ ._-]*(\d{1,4})(?:[ ._-].*)?$"#)
    static let cnSeasonFolder = Rx(#"^(.*?)\s*第\s*("# + cnNumber + #")\s*季.*$"#)
    static let embeddedSeasonFolder = Rx(#"^(.+?)[ ._-]+(?:season[ ._-]*(\d{1,3})|s(\d{1,2}))(?![0-9]|e\d)(?:[ ._-].*)?$"#)

    // Extras
    static let extraFolders: [String: ExtraKind] = [
        // "Other", "Scenes", "Shorts" are deliberately not listed: they are
        // too often used as ordinary library category folders.
        "extras": .other, "extra": .other, "bonus": .other,
        "featurettes": .featurette, "featurette": .featurette,
        "trailers": .trailer, "trailer": .trailer,
        "behind the scenes": .behindTheScenes, "behindthescenes": .behindTheScenes,
        "deleted scenes": .deletedScene, "deleted": .deletedScene, "deletedscenes": .deletedScene,
        "interviews": .interview, "interview": .interview,
        "scenes": .scene, "shorts": .short,
        "花絮": .featurette, "特辑": .featurette, "特典": .other, "预告": .trailer, "预告片": .trailer,
        "幕后": .behindTheScenes, "幕后花絮": .behindTheScenes, "删减片段": .deletedScene, "采访": .interview,
    ]
    static let extrasSuffixFolder = Rx(#"^(.+?)[ ._-]+(?:extras|bonus|featurettes|花絮)$"#)
    static let extraSuffix = Rx(#"^(.*?)[ ._]*-(trailer|featurette|behindthescenes|deleted|interview|scene|short|other|extra)$"#)
    static let extraSuffixKinds: [String: ExtraKind] = [
        "trailer": .trailer, "featurette": .featurette, "behindthescenes": .behindTheScenes,
        "deleted": .deletedScene, "interview": .interview, "scene": .scene, "short": .short,
        "other": .other, "extra": .other,
    ]

    static let genericName = Rx(#"^(?:movie|film|video|main|feature|index|video_ts|bdmv|stream|00000|title\d*)$"#)

    // Junk
    static let junkWords: Set<String> = [
        "bluray", "blu-ray", "bdrip", "brrip", "bdremux", "remux", "bd", "web-dl", "webdl", "webrip", "web",
        "hdtv", "pdtv", "dvdrip", "dvd", "dvdscr", "hdrip", "hdtc", "cam", "ts", "tc", "uhd",
        "x264", "x265", "h264", "h265", "h", "hevc", "avc", "xvid", "divx", "av1", "vp9", "10bit", "8bit", "hi10p",
        "hdr", "hdr10", "hdr10+", "hdr10plus", "dv", "dovi", "hlg", "sdr", "dolby", "vision",
        "dts", "dts-hd", "dts-x", "truehd", "atmos", "aac", "ac3", "eac3", "ddp", "dd", "flac", "mp3", "opus",
        "proper", "repack", "internal", "limited", "multi", "subbed", "dubbed", "complete", "nf", "amzn",
        "dsnp", "hmax", "atvp", "itunes", "chs", "cht", "eng", "chi", "gb", "big5",
        "4k", "8k", "1080p", "1080i", "720p", "2160p", "480p", "576p", "1440p", "4320p",
        "imax", "unrated", "uncut", "extended", "remastered", "theatrical", "criterion",
    ]
    static let junkPattern = Rx(#"^(?:\d{3,4}[pi]|[hx]\.?26[45]|ddp?\d(?:\.\d)?|dts.*|aac\d.*|\d\.\d|\d+bit|bd\d{3,4}p?|web-?dl.*|blu-?ray.*|s\d{1,2}|director'?s|hq|hd)$"#)
    static let cjkJunk = Rx(#"^(?:.*双字.*|.*双语.*|.*中字.*|.*中英.*|.*国英.*|.*简繁.*|.*字幕.*|国语|粤语|.*高清.*|.*蓝光.*|.*导演剪辑版|加长版)$"#)
}

/// Parses Arabic, full-width and Chinese numerals ("12", "１２", "十二", "二十三").
enum ChineseNumber {
    static func parse(_ s: String) -> Int? {
        let fullWidth: [Character: Character] = ["０": "0", "１": "1", "２": "2", "３": "3", "４": "4",
                                                 "５": "5", "６": "6", "７": "7", "８": "8", "９": "9"]
        let ascii = String(s.map { fullWidth[$0] ?? $0 })
        if let n = Int(ascii) { return n }
        let digits: [Character: Int] = ["零": 0, "〇": 0, "一": 1, "二": 2, "两": 2, "三": 3, "四": 4,
                                        "五": 5, "六": 6, "七": 7, "八": 8, "九": 9]
        var total = 0
        var current = 0
        var sawAny = false
        for ch in s {
            if let d = digits[ch] {
                current = d; sawAny = true
            } else if ch == "十" {
                total += (current == 0 ? 1 : current) * 10; current = 0; sawAny = true
            } else if ch == "百" {
                total += (current == 0 ? 1 : current) * 100; current = 0; sawAny = true
            } else {
                return nil
            }
        }
        return sawAny ? total + current : nil
    }
}
