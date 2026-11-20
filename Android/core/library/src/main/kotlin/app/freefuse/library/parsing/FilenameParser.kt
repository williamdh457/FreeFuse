package app.freefuse.library.parsing

import app.freefuse.model.ExtraKind
import app.freefuse.model.MediaKind
import kotlinx.serialization.Serializable

/** Result of parsing a media file path (port of MediaLibrary.ParsedMedia). */
@Serializable
data class ParsedMedia(
    val kind: MediaKind,
    val title: String,
    val year: Int? = null,
    val season: Int? = null,
    val episode: Int? = null,
    /** Last episode of a multi-episode file (`S01E01-E03` → 3). */
    val episodeEnd: Int? = null,
    val episodeTitle: String? = null,
    /** Label distinguishing versions of the same work ("2160p", "Director's Cut"). */
    val versionLabel: String? = null,
    val edition: String? = null,
    val resolution: String? = null,
    val tmdbID: Int? = null,
    val imdbID: String? = null,
    val extraKind: ExtraKind? = null,
    val ownerTitle: String? = null,
    val ownerYear: Int? = null,
    val ownerIsSeries: Boolean = false,
    /** Secondary title, e.g. the English half of "霸王别姬 Farewell My Concubine". */
    val alternateTitle: String? = null,
) {
    val episodes: List<Int>
        get() {
            val e = episode ?: return emptyList()
            val end = episodeEnd
            return if (end == null || end <= e) listOf(e) else (e..end).toList()
        }
}

private fun rx(p: String) = Regex(p, RegexOption.IGNORE_CASE)
private fun MatchResult.g(i: Int): String? = if (i < groups.size) groups[i]?.value else null
private fun String.collapsingWhitespace(): String = split(Regex("\\s+")).filter { it.isNotEmpty() }.joinToString(" ")
private fun String.trimChars(chars: String): String = trim { it in chars }
private fun String.pathExtension(): String {
    val dot = lastIndexOf('.')
    return if (dot <= 0 || dot == length - 1) "" else substring(dot + 1)
}

/**
 * Parses file paths following Plex / Jellyfin / Kodi / Infuse / scene and common Chinese naming
 * conventions. Line-for-line port of the Swift FilenameParser so both apps group files identically.
 */
object FilenameParser {
    val videoExtensions = setOf(
        "mkv", "mp4", "m4v", "mov", "avi", "wmv", "ts", "m2ts", "mts", "mpg", "mpeg", "webm",
        "flv", "iso", "rmvb", "rm", "vob", "ogv", "3gp", "divx", "asf",
    )

    fun isVideoFile(name: String): Boolean = name.pathExtension().lowercase() in videoExtensions

    /** Pass a path relative to the library root so the root folder never leaks into titles. */
    fun parse(path: String): ParsedMedia {
        val components = path.split('/').filter { it.isNotEmpty() }.toMutableList()
        val fileName = components.removeLastOrNull() ?: return ParsedMedia(MediaKind.MOVIE, "")
        val dirs = components.toList()
        val ext = fileName.pathExtension()
        var stem = fileName
        if (ext.isNotEmpty() && ext.length <= 5 && !ext.contains(' ')) stem = fileName.dropLast(ext.length + 1)

        var tmdbID: Int? = null
        var imdbID: String? = null
        for (candidate in listOf(stem) + dirs.reversed()) {
            if (tmdbID == null) P.tmdbTag.find(candidate)?.g(1)?.toIntOrNull()?.let { tmdbID = it }
            if (imdbID == null) {
                val m = P.imdbTag.find(candidate) ?: P.bareIMDb.find(candidate)
                if (m != null) imdbID = m.g(1)?.lowercase()
            }
        }

        val resolution = P.resolution.find(stem)?.let { normalizeResolution(it.g(1)) }
        val edition = detectEdition(stem)

        parseExtra(stem, dirs)?.let {
            return it.copy(tmdbID = tmdbID, imdbID = imdbID, resolution = resolution)
        }

        val stripped = stripTags(stem)
        val dirSeason = dirs.lastOrNull()?.let(::seasonFolderInfo)
        parseEpisode(stripped, inSeasonFolder = dirSeason != null)?.let { ep0 ->
            var ep = ep0
            var seriesTitle: String? = null
            var seriesYear: Int? = null
            if (dirSeason != null) {
                val embedded = dirSeason.seriesName
                if (!embedded.isNullOrEmpty()) {
                    cleanTitle(embedded).let { seriesTitle = it.first; seriesYear = it.second }
                } else if (dirs.size >= 2) {
                    cleanTitle(stripTags(dirs[dirs.size - 2])).let { seriesTitle = it.first; seriesYear = it.second }
                }
            }
            if (seriesTitle.isNullOrEmpty() && ep.prefix.isNotEmpty()) {
                cleanTitle(ep.prefix).let { seriesTitle = it.first; seriesYear = it.second }
            }
            if (seriesTitle.isNullOrEmpty()) dirs.lastOrNull()?.let { parent ->
                cleanTitle(stripTags(parent)).let { seriesTitle = it.first; seriesYear = it.second }
            }
            if (ep.season == null) ep = ep.copy(season = dirSeason?.season ?: 1)
            val episodeTitle = cleanTitle(ep.suffix).first
            return ParsedMedia(
                kind = MediaKind.EPISODE, title = seriesTitle ?: "", year = seriesYear, season = ep.season,
                episode = ep.episode, episodeEnd = ep.episodeEnd,
                episodeTitle = episodeTitle.ifEmpty { null },
                versionLabel = edition ?: resolution, edition = edition, resolution = resolution,
                tmdbID = tmdbID, imdbID = imdbID,
            )
        }

        // Movies.
        var versionLabel: String? = null
        var titlePart = stripped
        val vs = P.versionSuffix.find(stripped)
        if (vs != null && vs.g(1) != null && vs.g(2) != null) {
            titlePart = vs.g(1)!!
            versionLabel = vs.g(2)!!.trimChars(" -[](){}").trim()
        } else {
            P.plexEdition.find(stem)?.g(1)?.let { versionLabel = it }
        }
        var (title, year) = cleanTitle(titlePart)
        var alternate: String?
        splitBilingual(title).let { title = it.first; alternate = it.second }

        val parent = dirs.lastOrNull()?.let(::stripTags)
        if (parent != null && (title.isEmpty() || P.genericName.containsMatchIn(title) || P.genericName.containsMatchIn(stem))) {
            val folder = cleanTitle(parent)
            splitBilingual(folder.first).let { title = it.first; alternate = it.second }
            year = year ?: folder.second
        } else if (year == null && parent != null) {
            val folder = cleanTitle(parent)
            if (folder.second != null &&
                TitleNormalizer.matchKey(folder.first, null) == TitleNormalizer.matchKey(title, null)
            ) year = folder.second
        }
        val folderEdition = parent?.let(::detectEdition)
        return ParsedMedia(
            kind = MediaKind.MOVIE, title = title, year = year,
            versionLabel = versionLabel ?: edition ?: folderEdition ?: resolution,
            edition = edition ?: folderEdition ?: versionLabel?.let(::detectEdition),
            resolution = resolution ?: versionLabel?.let { P.resolution.find(it) }?.let { normalizeResolution(it.g(1)) },
            tmdbID = tmdbID, imdbID = imdbID, alternateTitle = alternate,
        )
    }

    // ---- Extras

    private fun extraKindForFolder(name: String): ExtraKind? {
        val key = name.lowercase().replace("_", " ").replace(".", " ").replace("-", " ").collapsingWhitespace()
        return P.extraFolders[key]
    }

    private fun strippingExtrasSuffix(name: String): String? = P.extrasSuffixFolder.find(name)?.g(1)?.trim()

    private fun parseExtra(stem: String, dirs: List<String>): ParsedMedia? {
        P.extraSuffix.find(stem)?.let { m ->
            val head = m.g(1); val suffix = m.g(2)
            if (head != null && suffix != null) {
                val kind = P.extraSuffixKinds[suffix.lowercase()] ?: ExtraKind.OTHER
                val owner = cleanTitle(stripTags(head))
                val ownerTitle = owner.first.ifEmpty { dirs.lastOrNull()?.let { cleanTitle(stripTags(it)).first } }
                return ParsedMedia(
                    MediaKind.EXTRA, kind.defaultTitle, extraKind = kind, ownerTitle = ownerTitle,
                    ownerYear = owner.second ?: dirs.lastOrNull()?.let { cleanTitle(it).second },
                )
            }
        }
        var kind: ExtraKind? = null
        var index = dirs.size - 1
        while (index >= 0) {
            val k = extraKindForFolder(dirs[index])
            if (k != null) {
                if (kind == null) kind = k
                index--
                continue
            }
            if (strippingExtrasSuffix(dirs[index]) != null) kind = kind ?: ExtraKind.OTHER
            break
        }
        kind ?: return null
        var ownerTitle: String? = null
        var ownerYear: Int? = null
        var ownerIsSeries = false
        if (index >= 0) {
            var ownerFolder = strippingExtrasSuffix(dirs[index]) ?: dirs[index]
            if (seasonFolderInfo(ownerFolder) != null && index >= 1) {
                ownerIsSeries = true
                ownerFolder = dirs[index - 1]
            }
            cleanTitle(stripTags(ownerFolder)).let { ownerTitle = it.first; ownerYear = it.second }
        }
        val title = stripTags(stem).replace("_", " ").collapsingWhitespace()
        return ParsedMedia(
            MediaKind.EXTRA, title, extraKind = kind, ownerTitle = ownerTitle,
            ownerYear = ownerYear, ownerIsSeries = ownerIsSeries,
        )
    }

    // ---- Episodes

    data class EpisodeMatch(
        val season: Int?,
        val episode: Int,
        val episodeEnd: Int?,
        val prefix: String,
        val suffix: String,
    )

    fun parseEpisode(stem: String, inSeasonFolder: Boolean): EpisodeMatch? {
        fun make(m: MatchResult, season: Int?, episode: Int?, rangeText: String?): EpisodeMatch? {
            episode ?: return null
            var end: Int? = null
            if (rangeText != null) {
                val last = P.digits.findAll(rangeText).mapNotNull { it.value.toIntOrNull() }.lastOrNull()
                if (last != null && last > episode && last - episode < 100) end = last
            }
            return EpisodeMatch(season, episode, end, stem.substring(0, m.range.first), stem.substring(m.range.last + 1))
        }

        P.sxxexx.find(stem)?.let { return make(it, it.g(1)?.toIntOrNull(), it.g(2)?.toIntOrNull(), it.g(3)) }
        P.nxnn.find(stem)?.let { return make(it, it.g(1)?.toIntOrNull(), it.g(2)?.toIntOrNull(), it.g(3)) }
        P.cnEpisode.find(stem)?.let { em ->
            val episode = em.g(1)?.let(ChineseNumber::parse)
            val end = em.g(2)?.let(ChineseNumber::parse)
            var season: Int? = null
            var prefixEnd = em.range.first
            val sm = P.cnSeason.find(stem)
            if (sm != null) {
                season = sm.g(1)?.let(ChineseNumber::parse)
                prefixEnd = minOf(prefixEnd, sm.range.first)
            } else {
                P.seasonOnly.find(stem.substring(0, em.range.first))?.let {
                    season = it.g(1)?.toIntOrNull()
                    prefixEnd = minOf(prefixEnd, it.range.first)
                }
            }
            episode ?: return null
            return EpisodeMatch(
                season, episode, end?.takeIf { it > episode },
                stem.substring(0, prefixEnd), stem.substring(em.range.last + 1),
            )
        }
        P.epOnly.find(stem)?.let { m ->
            var match = make(m, null, m.g(1)?.toIntOrNull(), m.g(2)) ?: return null
            P.seasonOnly.find(match.prefix)?.let { sm ->
                match = match.copy(season = sm.g(1)?.toIntOrNull(), prefix = match.prefix.substring(0, sm.range.first))
            }
            return match
        }
        if (!inSeasonFolder) return null
        P.leadingNumber.find(stem)?.let { m ->
            val n = m.g(1)?.toIntOrNull()
            if (n != null && n !in 1900..2100) return make(m, null, n, null)
        }
        P.dashNumber.find(stem)?.let { m ->
            val n = m.g(1)?.toIntOrNull()
            if (n != null && n !in 1900..2100) return make(m, null, n, null)
        }
        return null
    }

    data class SeasonFolder(val season: Int, val seriesName: String? = null)

    /** Recognizes "Season 01", "S02", "Specials", "第1季", "第一季", "Breaking.Bad.S01.1080p", "黑镜 第1季". */
    fun seasonFolderInfo(name: String): SeasonFolder? {
        val n = name.trim()
        if (P.specialsFolder.containsMatchIn(n)) return SeasonFolder(0)
        P.seasonFolder.find(n)?.g(1)?.toIntOrNull()?.let { return SeasonFolder(it) }
        P.cnSeasonFolder.find(n)?.let { m ->
            val s = m.g(2)?.let(ChineseNumber::parse)
            if (s != null) {
                val series = m.g(1)?.trim()
                return SeasonFolder(s, series?.ifEmpty { null })
            }
        }
        P.embeddedSeasonFolder.find(n)?.let { m ->
            val s = (m.g(2) ?: m.g(3))?.toIntOrNull()
            if (s != null) return SeasonFolder(s, m.g(1))
        }
        return null
    }

    // ---- Title cleaning

    fun stripTags(s: String): String {
        var out = P.idTags.replace(s, " ")
        out = P.plexEditionTag.replace(out, " ")
        out = P.leadingGroup.replace(out, "")
        return out.collapsingWhitespace()
    }

    /** "The.Matrix.1999.1080p.BluRay.x264-GRP" → ("The Matrix", 1999). */
    fun cleanTitle(raw: String): Pair<String, Int?> {
        var s = raw
        P.bracketYear.find(s)?.let { m ->
            val y = m.g(1)?.toIntOrNull()
            if (y != null && m.range.first > 0) return finishTitle(s.substring(0, m.range.first)) to y
        }
        s = s.replace("_", " ")
        s = if (s.contains(' ')) P.dotNotBeforeSpace.replace(s, " ") else s.replace(".", " ")
        s = s.replace("[", " ").replace("]", " ").replace("【", " ").replace("】", " ")
        val tokens = s.split(' ').filter { it.isNotEmpty() }
        if (tokens.isEmpty()) return "" to null

        fun isYear(i: Int) = tokens[i].length == 4 && tokens[i].toIntOrNull()?.let { it in 1900..2099 } == true
        val firstJunk = (1 until tokens.size).firstOrNull { isJunkToken(tokens[it]) } ?: tokens.size
        var yearIndex = (1 until maxOf(firstJunk, 1)).reversed().firstOrNull(::isYear)
        if (yearIndex == null && firstJunk < tokens.size) yearIndex = (firstJunk until tokens.size).firstOrNull(::isYear)
        val end = minOf(firstJunk, yearIndex ?: tokens.size)
        val title = finishTitle(tokens.subList(0, end).joinToString(" "))
        return title to yearIndex?.let { tokens[it].toInt() }
    }

    private fun finishTitle(s: String): String {
        var out = s.replace("_", " ")
        if (!out.contains(' ') || P.sceneDots.containsMatchIn(out)) out = out.replace(".", " ")
        out = out.collapsingWhitespace()
        val tokens = out.split(' ').filter { it.isNotEmpty() }
        val junk = tokens.indexOfFirst(::isJunkToken)
        if (junk > 0) out = tokens.subList(0, junk).joinToString(" ")
        return out.trimChars(" -–—_.,:;([{|~")
    }

    fun isJunkToken(token: String): Boolean {
        val t = token.lowercase().trimChars("()[]{}-")
        if (t.isEmpty()) return false
        if (t in P.junkWords) return true
        if (P.junkPattern.containsMatchIn(t)) return true
        if (P.cjkJunk.containsMatchIn(token)) return true
        return false
    }

    /** "霸王别姬 Farewell My Concubine" → ("霸王别姬", "Farewell My Concubine"). */
    fun splitBilingual(title: String): Pair<String, String?> {
        val tokens = title.split(' ').filter { it.isNotEmpty() }
        if (tokens.size < 2 || !TitleNormalizer.containsCJK(tokens[0])) return title to null
        val firstLatin = tokens.indexOfFirst { !TitleNormalizer.containsCJK(it) && it.any(Char::isLetter) }
        if (firstLatin < 0 || tokens.drop(firstLatin).any(TitleNormalizer::containsCJK)) return title to null
        return tokens.subList(0, firstLatin).joinToString(" ") to tokens.drop(firstLatin).joinToString(" ")
    }

    fun normalizeResolution(token: String?): String? {
        val t = token?.lowercase() ?: return null
        return when (t) {
            "4k", "uhd", "2160p" -> "2160p"
            "4320p", "8k" -> "4320p"
            "1080i" -> "1080i"
            else -> t
        }
    }

    fun detectEdition(s: String): String? {
        P.plexEdition.find(s)?.g(1)?.let { return it }
        val raw = P.edition.find(s)?.g(1) ?: return null
        val key = raw.lowercase().replace(".", " ").replace("_", " ")
        return when {
            key.startsWith("director") -> "Director's Cut"
            key.startsWith("extended") -> "Extended"
            key.startsWith("theatrical") -> "Theatrical"
            key.startsWith("unrated") -> "Unrated"
            key.startsWith("uncut") -> "Uncut"
            key.startsWith("remastered") -> "Remastered"
            key.startsWith("imax") -> "IMAX"
            key.startsWith("criterion") -> "Criterion"
            key.startsWith("final") -> "Final Cut"
            key.startsWith("special") -> "Special Edition"
            key.startsWith("ultimate") -> "Ultimate Edition"
            key.contains("导演剪辑") -> "Director's Cut"
            key.contains("加长") -> "Extended"
            else -> raw
        }
    }
}

private object P {
    val tmdbTag = rx("""[\[{(]\s*tmdb(?:id)?\s*[-=: ]\s*(\d+)\s*[\]})]""")
    val imdbTag = rx("""[\[{(]\s*imdb(?:id)?\s*[-=: ]\s*(tt\d{6,9})\s*[\]})]""")
    val bareIMDb = rx("""(?<![a-z0-9])(tt\d{7,9})(?![0-9])""")
    val idTags = rx("""[\[{(]\s*(?:tmdb|tmdbid|imdb|imdbid|tvdb|tvdbid|tvmaze|tvmazeid)\s*[-=: ]\s*[a-z0-9]+\s*[\]})]""")
    val plexEditionTag = rx("""\{\s*edition\s*[-=]\s*[^}]*\}""")
    val plexEdition = rx("""\{\s*edition\s*[-=]\s*([^}]+?)\s*\}""")
    val leadingGroup = rx("""^\s*(?:\[[^\]]*\]|【[^】]*】)\s*""")
    val resolution = rx("""(?<![a-z0-9])(4320p|2160p|1440p|1080p|1080i|720p|576p|480p|4k|uhd|8k)(?![a-z0-9])""")
    val edition = rx("""(?<![a-z])(director'?s[ ._-]?cut|extended(?:[ ._-](?:edition|cut|version))?|theatrical(?:[ ._-](?:edition|cut|version))?|unrated|uncut|remastered|imax(?:[ ._-]edition)?|criterion(?:[ ._-]collection)?|final[ ._-]cut|special[ ._-]edition|ultimate[ ._-]edition|导演剪辑版|加长版)(?![a-z])""")
    val versionSuffix = rx("""^(.*?(?:\(\s*\d{4}\s*\)|\[\s*\d{4}\s*\]))\s*-\s+(\S.*)$""")
    val bracketYear = rx("""[(\[]\s*((?:19|20)\d{2})\s*[)\]]""")
    val dotNotBeforeSpace = rx("""\.(?! )""")
    val sceneDots = rx("""^[^ ]+\.[^ ]+""")
    val digits = rx("""\d+""")

    val sxxexx = rx("""(?<![a-z0-9])s(\d{1,4})[ ._-]?e(\d{1,4})((?:(?:[ ._]*-[ ._]*(?:e|ep)?|[ ._]?(?:e|ep))\d{1,4}(?![0-9pi]))*)""")
    val nxnn = rx("""(?<![a-z0-9])(\d{1,2})x(\d{2,3})(?![0-9])((?:[ ._]*-[ ._]*(?:\d{1,2}x)?\d{2,3}(?![0-9pi]))*)""")
    private const val CN = "[0-9０-９一二三四五六七八九十百零〇两]+"
    val cnSeason = rx("""第\s*($CN)\s*季""")
    val cnEpisode = rx("""第\s*($CN)\s*(?:[-~～至到]\s*($CN)\s*)?[集话話回期]""")
    val epOnly = rx("""(?<![a-z0-9])(?:episode[ ._-]?|ep[ ._-]?|e)(\d{1,4})((?:[ ._]*-[ ._]*(?:ep|e)?\d{1,4}(?![0-9pi]))?)(?![0-9pi])""")
    val seasonOnly = rx("""(?<![a-z0-9])(?:s|season[ ._-]?)(\d{1,2})(?![0-9])""")
    val leadingNumber = rx("""^\s*(\d{1,3})(?![0-9])(?:\s*[-._ ]|$)""")
    val dashNumber = rx("""\s-\s(\d{1,3})(?:v\d)?(?=\s|$|\[|\()""")

    val specialsFolder = rx("""^(?:specials?|special episodes|sp|特别篇|特別篇|番外)$""")
    val seasonFolder = rx("""^(?:season|series|staffel|saison|temporada|stagione|s)[ ._-]*(\d{1,4})(?:[ ._-].*)?$""")
    val cnSeasonFolder = rx("""^(.*?)\s*第\s*($CN)\s*季.*$""")
    val embeddedSeasonFolder = rx("""^(.+?)[ ._-]+(?:season[ ._-]*(\d{1,3})|s(\d{1,2}))(?![0-9]|e\d)(?:[ ._-].*)?$""")

    val extraFolders: Map<String, ExtraKind> = mapOf(
        "extras" to ExtraKind.OTHER, "extra" to ExtraKind.OTHER, "bonus" to ExtraKind.OTHER,
        "featurettes" to ExtraKind.FEATURETTE, "featurette" to ExtraKind.FEATURETTE,
        "trailers" to ExtraKind.TRAILER, "trailer" to ExtraKind.TRAILER,
        "behind the scenes" to ExtraKind.BEHIND_THE_SCENES, "behindthescenes" to ExtraKind.BEHIND_THE_SCENES,
        "deleted scenes" to ExtraKind.DELETED_SCENE, "deleted" to ExtraKind.DELETED_SCENE, "deletedscenes" to ExtraKind.DELETED_SCENE,
        "interviews" to ExtraKind.INTERVIEW, "interview" to ExtraKind.INTERVIEW,
        "scenes" to ExtraKind.SCENE, "shorts" to ExtraKind.SHORT,
        "花絮" to ExtraKind.FEATURETTE, "特辑" to ExtraKind.FEATURETTE, "特典" to ExtraKind.OTHER,
        "预告" to ExtraKind.TRAILER, "预告片" to ExtraKind.TRAILER,
        "幕后" to ExtraKind.BEHIND_THE_SCENES, "幕后花絮" to ExtraKind.BEHIND_THE_SCENES,
        "删减片段" to ExtraKind.DELETED_SCENE, "采访" to ExtraKind.INTERVIEW,
    )
    val extrasSuffixFolder = rx("""^(.+?)[ ._-]+(?:extras|bonus|featurettes|花絮)$""")
    val extraSuffix = rx("""^(.*?)[ ._]*-(trailer|featurette|behindthescenes|deleted|interview|scene|short|other|extra)$""")
    val extraSuffixKinds: Map<String, ExtraKind> = mapOf(
        "trailer" to ExtraKind.TRAILER, "featurette" to ExtraKind.FEATURETTE,
        "behindthescenes" to ExtraKind.BEHIND_THE_SCENES, "deleted" to ExtraKind.DELETED_SCENE,
        "interview" to ExtraKind.INTERVIEW, "scene" to ExtraKind.SCENE, "short" to ExtraKind.SHORT,
        "other" to ExtraKind.OTHER, "extra" to ExtraKind.OTHER,
    )

    val genericName = rx("""^(?:movie|film|video|main|feature|index|video_ts|bdmv|stream|00000|title\d*)$""")

    val junkWords = setOf(
        "bluray", "blu-ray", "bdrip", "brrip", "bdremux", "remux", "bd", "web-dl", "webdl", "webrip", "web",
        "hdtv", "pdtv", "dvdrip", "dvd", "dvdscr", "hdrip", "hdtc", "cam", "ts", "tc", "uhd",
        "x264", "x265", "h264", "h265", "h", "hevc", "avc", "xvid", "divx", "av1", "vp9", "10bit", "8bit", "hi10p",
        "hdr", "hdr10", "hdr10+", "hdr10plus", "dv", "dovi", "hlg", "sdr", "dolby", "vision",
        "dts", "dts-hd", "dts-x", "truehd", "atmos", "aac", "ac3", "eac3", "ddp", "dd", "flac", "mp3", "opus",
        "proper", "repack", "internal", "limited", "multi", "subbed", "dubbed", "complete", "nf", "amzn",
        "dsnp", "hmax", "atvp", "itunes", "chs", "cht", "eng", "chi", "gb", "big5",
        "4k", "8k", "1080p", "1080i", "720p", "2160p", "480p", "576p", "1440p", "4320p",
        "imax", "unrated", "uncut", "extended", "remastered", "theatrical", "criterion",
    )
    val junkPattern = rx("""^(?:\d{3,4}[pi]|[hx]\.?26[45]|ddp?\d(?:\.\d)?|dts.*|aac\d.*|\d\.\d|\d+bit|bd\d{3,4}p?|web-?dl.*|blu-?ray.*|s\d{1,2}|director'?s|hq|hd)$""")
    val cjkJunk = rx("""^(?:.*双字.*|.*双语.*|.*中字.*|.*中英.*|.*国英.*|.*简繁.*|.*字幕.*|国语|粤语|.*高清.*|.*蓝光.*|.*导演剪辑版|加长版)$""")
}

/** Parses Arabic, full-width and Chinese numerals ("12", "１２", "十二", "二十三"). */
object ChineseNumber {
    private val digits = mapOf(
        '零' to 0, '〇' to 0, '一' to 1, '二' to 2, '两' to 2, '三' to 3, '四' to 4,
        '五' to 5, '六' to 6, '七' to 7, '八' to 8, '九' to 9,
    )

    fun parse(s: String): Int? {
        val ascii = s.map { if (it in '０'..'９') '0' + (it - '０') else it }.joinToString("")
        ascii.toIntOrNull()?.let { return it }
        var total = 0
        var current = 0
        var sawAny = false
        for (ch in s) {
            val d = digits[ch]
            when {
                d != null -> { current = d; sawAny = true }
                ch == '十' -> { total += (if (current == 0) 1 else current) * 10; current = 0; sawAny = true }
                ch == '百' -> { total += (if (current == 0) 1 else current) * 100; current = 0; sawAny = true }
                else -> return null
            }
        }
        return if (sawAny) total + current else null
    }
}
