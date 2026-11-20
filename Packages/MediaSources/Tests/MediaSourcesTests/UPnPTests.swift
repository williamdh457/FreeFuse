import Foundation
import Testing
@testable import MediaSources

@Suite("UPnP / DLNA parsing")
struct UPnPParsingTests {
    @Test("device description: embedded ContentDirectory, URLBase and relative control URL")
    func description() throws {
        let xml = """
        <?xml version="1.0"?><root xmlns="urn:schemas-upnp-org:device-1-0"><URLBase>http://10.0.0.5:8200/</URLBase>
        <device><friendlyName>NAS</friendlyName><manufacturer>Justin Maggard</manufacturer><deviceList><device><serviceList>
        <service><serviceType>urn:schemas-upnp-org:service:ConnectionManager:1</serviceType><controlURL>/cm</controlURL></service>
        <service><serviceType>urn:schemas-upnp-org:service:ContentDirectory:1</serviceType><controlURL>ctl/ContentDir</controlURL></service>
        </serviceList></device></deviceList></device></root>
        """
        let s = try #require(UPnPSource.parseDescription(Data(xml.utf8), url: URL(string: "http://10.0.0.5:8200/rootDesc.xml")!))
        #expect(s.controlURL.absoluteString == "http://10.0.0.5:8200/ctl/ContentDir")
        #expect(s.friendlyName == "NAS")
    }

    @Test("DIDL-Lite: containers, video items, subtitles, thumbnails skipped, durations")
    func didl() {
        let xml = """
        <DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/" xmlns:sec="http://www.sec.co.kr/">
        <container id="64$1" parentID="64" childCount="3"><dc:title>TV Shows</dc:title><upnp:class>object.container.storageFolder</upnp:class></container>
        <item id="64$2" parentID="64"><dc:title>Heat (1995)</dc:title><upnp:class>object.item.videoItem</upnp:class>
        <dc:date>1995-12-15</dc:date>
        <res protocolInfo="http-get:*:image/jpeg:DLNA.ORG_PN=JPEG_TN">http://10.0.0.5/thumb.jpg</res>
        <res size="1234" duration="2:50:01.500" protocolInfo="http-get:*:video/x-matroska:*">http://10.0.0.5/MediaItems/2.mkv</res>
        <res protocolInfo="http-get:*:text/srt:*">http://10.0.0.5/Captions/2.srt</res>
        <sec:CaptionInfoEx sec:type="srt">http://10.0.0.5/Captions/2b.srt</sec:CaptionInfoEx></item>
        <item id="64$3"><dc:title>song</dc:title><upnp:class>object.item.audioItem.musicTrack</upnp:class><res protocolInfo="http-get:*:audio/mpeg:*">http://10.0.0.5/a.mp3</res></item>
        </DIDL-Lite>
        """
        let o = DIDL.parse(Data(xml.utf8))
        #expect(o.count == 3)
        #expect(o[0].isContainer && o[0].title == "TV Shows")
        let v = o[1]
        #expect(v.videoResource?.url.absoluteString == "http://10.0.0.5/MediaItems/2.mkv")
        #expect(v.videoResource?.size == 1234)
        #expect(abs((v.videoResource?.duration ?? 0) - 10201.5) < 0.01)
        #expect(v.subtitles.map(\.lastPathComponent) == ["2.srt", "2b.srt"])
        #expect(o[2].videoResource == nil)
        #expect(UPnPSource.fileExtension(mime: "video/mp4", url: URL(string: "http://x/stream?id=1")!) == "mp4")
        #expect(UPnPSource.reachable(URL(string: "http://127.0.0.1:8096/v.mkv?k=1")!, description: URL(string: "http://192.168.1.9:8096/d.xml")!)
            .absoluteString == "http://192.168.1.9:8096/v.mkv?k=1")
        var used = Set<String>()
        #expect([UPnPSource.unique("a.mkv", &used), UPnPSource.unique("a.mkv", &used)] == ["a.mkv", "a (2).mkv"])
        #expect(Discovery.parseSSDPLocation("HTTP/1.1 200 OK\r\nCACHE-CONTROL: max-age=1800\r\nLocation: http://10.0.0.5:8200/rootDesc.xml\r\n\r\n")?.port == 8200)
    }
}

/// Emby's built-in DLNA server (DLNA server enabled in the test container's settings).
@Suite("Integration: UPnP (Emby DLNA)", .enabled(if: Env.integration), .serialized)
struct UPnPIntegrationTests {
    func source() async throws -> UPnPSource {
        let (data, _) = try await URLSession.shared.data(from: URL(string: "http://\(Env.host):8097/emby/System/Info/Public")!)
        let id = try #require((try JSONSerialization.jsonObject(with: data) as? [String: Any])?["Id"] as? String)
        return UPnPSource(descriptionURL: URL(string: "http://\(Env.host):8097/dlna/\(id)/description.xml")!)
    }

    @Test("browse by readable paths, resolve a cold path, stream 1 MB")
    func browseAndStream() async throws {
        let s = try await source()
        let root = try await s.list(path: "/")
        #expect(root.contains { $0.name == "Movies" && $0.isDirectory })
        let folders = try await s.list(path: "/Movies/Movies")
        let dune = try #require(folders.first { $0.name.hasPrefix("Dune") })
        #expect(dune.name.hasSuffix(".mkv")); #expect(dune.size == 22_379_696)
        // A fresh source instance has no id cache: playable() must walk the titles from the root.
        let cold = try await source()
        let item = try await cold.playable(for: SourceEntry(name: dune.name, isDirectory: false, path: dune.path))
        let (status, body, _) = try await readPrefix(item)
        #expect(status == 206 || status == 200)
        #expect(body.count == 1 << 20)
        #expect(body.prefix(4) == Data([0x1A, 0x45, 0xDF, 0xA3]))   // EBML
    }
}

@Suite("NFS")
struct NFSTests {
    @Test("export URL, mount-from parsing, registry round trip")
    func basics() async throws {
        let s = NFSSource(host: "nas.local", export: "volume1/video/")
        #expect(s.exportURL.absoluteString == "nfs://nas.local/volume1/video")
        #expect(NFSSource.parseMountFrom("nas.local:/volume1/video")! == ("nas.local", "/volume1/video"))
        #expect(NFSSource.parseMountFrom("//user@host/share") == nil)
        let config = SourceConfiguration.nfs(host: "nas.local", export: "/volume1/video")
        let made = try SourceRegistry.makeSource(config, keychain: KeychainStore(service: "dev.freefuse.test.nfs"))
        #expect(made.kind == .nfs)
        #expect(s.deletionIsPermanent)
    }
}
