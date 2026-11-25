import Foundation
import Testing
@testable import MediaSources

@Suite("Jellyfin decoding (fixtures captured from Jellyfin 12.4)")
struct JellyfinDecodingTests {
    let base = URL(string: "http://jf.lan:8096")!
    let tq: [String: String?] = ["ApiKey": "TOKEN"]

    @Test func auth() throws {
        let r = try Fixture.json(JellyfinDTO.AuthenticationResult.self, "jellyfin_auth.json")
        #expect(r.AccessToken?.count == 32)
        #expect(r.User?.Name == "ffuser")
        #expect(r.User?.Id.isEmpty == false)
    }

    @Test func views() throws {
        let r = try Fixture.json(JellyfinDTO.ItemsResult.self, "jellyfin_views.json")
        let kinds = r.Items.map { JellyfinMapper.libraryKind($0.CollectionType) }
        #expect(r.Items.map(\.Name) == ["Movies", "TV Shows"])
        #expect(kinds == [.movies, .shows])
    }

    @Test func movies() throws {
        let r = try Fixture.json(JellyfinDTO.ItemsResult.self, "jellyfin_movies.json")
        let items = r.Items.map { JellyfinMapper.item($0, base: base, tokenQuery: tq) }
        #expect(items.count == 4)
        #expect(items.allSatisfy { $0.kind == .movie && $0.isPlayable })

        let inception = try #require(items.first { $0.title == "Inception" })
        #expect(inception.year == 2010)
        #expect(inception.rating.map { abs($0 - 8.373) < 0.001 } == true)
        #expect(inception.overview?.isEmpty == false)
        #expect(inception.duration.map { abs($0 - 20.021) < 0.01 } == true)
        let poster = try #require(inception.posterURL)
        #expect(poster.absoluteString.hasPrefix("http://jf.lan:8096/Items/\(inception.id)/Images/Primary?tag="))
        #expect(inception.versions.count == 1)
        #expect(inception.versions[0].videoCodec == "h264")
        #expect(inception.versions[0].subtitleStreams.count == 1)
        #expect(inception.versions[0].subtitleStreams[0].isExternal == false)

        let inter = try #require(items.first { $0.title == "Interstellar" })
        let subs = inter.versions[0].subtitleStreams.filter(\.isExternal)
        #expect(subs.count == 2)
        let su = try #require(subs[0].url)
        #expect(su.path.hasPrefix("/Videos/\(inter.id)/\(inter.versions[0].id)/Subtitles/"))
        #expect(su.path.hasSuffix("/Stream.srt"))
        #expect(su.query?.contains("ApiKey=TOKEN") == true)

        let matrix = try #require(items.first { $0.title.hasPrefix("The Matrix") })
        #expect(matrix.versions.map(\.label) == ["2160p", "1080p"])
        #expect(matrix.versions.map(\.size) == [30_092_878, 12_971_617])
    }

    @Test func multiVersionItem() throws {
        let d = try Fixture.json(JellyfinDTO.BaseItem.self, "jellyfin_item_matrix.json")
        let it = JellyfinMapper.item(d, base: base)
        #expect(it.versions.count == 2)
        #expect(ServerMediaVersion.preferred(it.versions, preferredHeight: nil) != nil)
    }

    @Test func seasonsAndEpisodes() throws {
        let s = try Fixture.json(JellyfinDTO.ItemsResult.self, "jellyfin_seasons.json")
        let seasons = s.Items.map { JellyfinMapper.item($0, base: base) }
        #expect(seasons.count == 1)
        #expect(seasons[0].kind == .season && seasons[0].seasonNumber == 1)
        #expect(seasons[0].seriesTitle == "Breaking Bad")

        let e = try Fixture.json(JellyfinDTO.ItemsResult.self, "jellyfin_episodes.json")
        let eps = e.Items.map { JellyfinMapper.item($0, base: base) }
        #expect(eps.map(\.episodeNumber) == [1, 2, 3])
        #expect(eps.allSatisfy { $0.seasonNumber == 1 && $0.kind == .episode && $0.seriesID != nil })
        #expect(eps[0].title == "Pilot")
        #expect(eps[0].versions.first?.size == 13_063_337)
    }

    @Test func dates() {
        #expect(JellyfinMapper.date("2010-07-15T00:00:00.0000000Z") == Date(timeIntervalSince1970: 1_279_152_000))
        #expect(JellyfinMapper.date("2010-07-15T00:00:00Z") == Date(timeIntervalSince1970: 1_279_152_000))
        #expect(JellyfinMapper.date(nil) == nil)
    }

    @Test func discoveryReply() throws {
        let json = #"{"Address":"http://192.168.1.5:8096","Id":"8666bc758e6b429686c0378b79cc472d","Name":"NAS","EndpointAddress":null}"#
        let s = try #require(Discovery.parseJellyfinReply(Data(json.utf8)))
        #expect(s.name == "NAS")
        #expect(s.url == URL(string: "http://192.168.1.5:8096"))
        #expect(s.host == "192.168.1.5" && s.port == 8096)
        #expect(Discovery.parseJellyfinReply(Data("garbage".utf8)) == nil)
    }

    @Test func authorizationHeader() async {
        let src = JellyfinSource(id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, serverURL: base,
                                 username: "u", accessToken: "T", userID: "U", deviceName: "Mac")
        let h = await src.authHeaders()
        #expect(h["Authorization"] == #"MediaBrowser Client="FreeFuse", Device="Mac", DeviceId="00000000-0000-0000-0000-000000000001", Version="0.1", Token="T""#)
        #expect(h["X-Emby-Authorization"] == h["Authorization"])
        #expect(h["X-Emby-Token"] == "T")
        let emby = JellyfinSource(serverURL: base, username: "u", flavor: .emby, accessToken: "T", userID: "U")
        #expect(await emby.authHeaders()["Authorization"] == nil)
    }
}

@Suite("Plex decoding")
struct PlexDecodingTests {
    let base = URL(string: "http://plex.lan:32400")!

    func items(_ name: String) throws -> [ServerItem] {
        let c = try PlexXML.decode(PlexDTO.Response.self, from: Fixture.data(name)).MediaContainer
        return (c.Metadata ?? []).map { PlexMapper.item($0, base: base, token: "TOK") }
    }

    @Test func sections() throws {
        let c = try PlexXML.decode(PlexDTO.Response.self, from: Fixture.data("plex_sections.json")).MediaContainer
        let dirs = try #require(c.Directory)
        #expect(dirs.map(\.key) == ["1", "2"])
        #expect(dirs.map { PlexMapper.libraryKind($0.type) } == [.movies, .shows])
    }

    @Test func moviesJSON() throws {
        let m = try items("plex_movies.json")
        #expect(m.count == 2)
        let inception = m[0]
        #expect(inception.id == "101" && inception.kind == .movie && inception.year == 2010)
        #expect(inception.rating == 9.1)
        #expect(inception.playbackPosition == 3600)
        #expect(inception.lastPlayedAt == Date(timeIntervalSince1970: 1_730_500_000))
        #expect(inception.duration == 8880)
        #expect(inception.genres == ["Action", "Science Fiction"])
        #expect(inception.posterURL?.absoluteString == "http://plex.lan:32400/library/metadata/101/thumb/1730000001?X-Plex-Token=TOK")
        #expect(inception.versions[0].partKey == "/library/parts/3001/1730000001/file.mkv")
        #expect(inception.versions[0].bitrate == 10_500_000)
        #expect(inception.premiereDate == Date(timeIntervalSince1970: 1_279_152_000))
        let matrix = m[1]
        #expect(matrix.isPlayed && matrix.playCount == 2)
        #expect(matrix.versions.map(\.label) == ["2160p HEVC MKV", "1080p H264 MP4"])
        #expect(ServerMediaVersion.preferred(matrix.versions, preferredHeight: 1080)?.id == "2003")
        #expect(ServerMediaVersion.preferred(matrix.versions)?.id == "2002")
    }

    @Test("XML flavour decodes to the same items as JSON")
    func moviesXML() throws {
        let x = try items("plex_movies.xml")
        let j = try items("plex_movies.json")
        #expect(x == j)
    }

    @Test func showsSeasonsEpisodes() throws {
        let seasons = try items("plex_show_children.json")
        #expect(seasons.count == 1)
        #expect(seasons[0].kind == .season && seasons[0].seasonNumber == 1 && seasons[0].seriesID == "201")
        #expect(seasons[0].unplayedCount == 2 && !seasons[0].isPlayed)

        let eps = try items("plex_season_children.json")
        #expect(eps.map(\.episodeNumber) == [1, 2, 3])
        #expect(eps.allSatisfy { $0.seriesID == "201" && $0.seasonID == "202" && $0.seasonNumber == 1 })
        #expect(eps[0].posterURL?.path == "/library/metadata/201/thumb/1") // series poster for episodes
        #expect(eps[0].isPlayed && !eps[1].isPlayed)
        #expect(eps[1].playbackPosition == 600)
    }

    @Test func detailWithExternalSubtitles() throws {
        let it = try #require(try items("plex_metadata_detail.json").first)
        let v = try #require(it.versions.first)
        #expect(v.height == 800 && v.width == 1920)
        let ext = v.subtitleStreams.filter(\.isExternal)
        #expect(ext.count == 2)
        #expect(ext[1].isForced && ext[1].language == "zh")
        #expect(ext[0].url?.absoluteString == "http://plex.lan:32400/library/streams/4003?X-Plex-Token=TOK")
        #expect(v.subtitleStreams.filter { !$0.isExternal }.count == 1)
    }

    @Test func onDeckAndSearch() throws {
        let deck = try items("plex_ondeck.json")
        #expect(deck.map(\.id) == ["204", "101"])
        #expect(deck[0].kind == .episode && deck[0].seriesTitle == "Breaking Bad")

        let c = try PlexXML.decode(PlexDTO.Response.self, from: Fixture.data("plex_search.json")).MediaContainer
        let found = (c.Hub ?? []).flatMap { $0.Metadata ?? [] }.map { PlexMapper.item($0, base: base, token: nil) }
        #expect(found.map(\.title) == ["The Matrix", "Breaking Bad"])
        #expect(found[1].kind == .show && found[1].isPlayed)
    }

    @Test func pinAndResources() throws {
        let pin = try Fixture.json(PlexDTO.Pin.self, "plex_pin.json")
        #expect(pin.id == 1_234_567_890 && pin.authToken == nil)
        let acct = PlexAccount(client: PlexClientInfo(clientIdentifier: "cid", deviceName: "Mac"))
        let url = acct.authURL(for: pin)
        #expect(url.absoluteString.hasPrefix("https://app.plex.tv/auth#?"))
        #expect(url.absoluteString.contains("code=abcd1234efgh5678ijkl9012m"))
        #expect(url.absoluteString.contains("clientID=cid"))

        let res = try Fixture.json([PlexDTO.Resource].self, "plex_resources.json")
        let servers = res.filter(\.isServer)
        #expect(servers.count == 1)
        #expect(servers[0].accessToken == "server-token-xyz")
    }

    @Test func clientHeaders() {
        let h = PlexClientInfo(clientIdentifier: "cid", deviceName: "Mac").headers(token: "T")
        #expect(h["X-Plex-Token"] == "T" && h["X-Plex-Client-Identifier"] == "cid" && h["X-Plex-Product"] == "FreeFuse")
    }

    @Test("Plex playable keeps the token in the same-origin request header")
    func playableURL() async throws {
        let src = PlexSource(serverURL: base, token: "TOK")
        let it = try #require(try items("plex_movies.json").last)
        let p = try await src.playable(for: it, version: it.versions[1])
        #expect(p.url.absoluteString == "http://plex.lan:32400/library/parts/3003/1730000003/file.mp4")
        #expect(p.mediaSourceID == "2003" && p.itemID == "102")
        #expect(p.headers["X-Plex-Token"] == "TOK")
    }

    @Test("Plex cross-origin stream keeps the CDN signature and strips server authentication")
    func playableCrossOriginPart() async throws {
        let source = PlexSource(serverURL: base, token: "TOK")
        let item = try #require(try items("plex_movies.json").last)
        var version = item.versions[1]
        version.partKey = "https://cdn.example.invalid/file.mp4?X-Plex-Token=TOK&sig=fixture"
        let playable = try await source.playable(for: item, version: version)
        #expect(playable.url.absoluteString == "https://cdn.example.invalid/file.mp4?sig=fixture")
        #expect(playable.headers["X-Plex-Token"] == nil)
    }
}
