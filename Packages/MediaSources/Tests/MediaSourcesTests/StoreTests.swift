import Foundation
import Testing
@testable import MediaSources

@Suite("Keychain + registry", .serialized)
struct StoreTests {
    /// A throwaway service so tests never touch real FreeFuse items.
    static func testKeychain() -> KeychainStore {
        KeychainStore(service: "com.freefuse.tests.\(UUID().uuidString)")
    }

    @Test func keychainRoundTrip() throws {
        let kc = Self.testKeychain()
        defer { try? kc.deleteEverything() }
        let a = UUID(), b = UUID()
        #expect(try kc.password(for: a) == nil)
        try kc.setPassword("s3cret ✓", for: a)
        try kc.setPassword("other", for: b)
        #expect(try kc.password(for: a) == "s3cret ✓")
        try kc.setPassword("changed", for: a) // update path
        #expect(try kc.password(for: a) == "changed")
        #expect(try kc.password(for: b) == "other")

        try kc.setSession(.init(token: "tok", userID: "uid"), for: a)
        #expect(try kc.session(for: a) == .init(token: "tok", userID: "uid"))
        #expect(try kc.allAccounts().count == 3)

        try kc.deleteAll(for: a)
        #expect(try kc.password(for: a) == nil)
        #expect(try kc.session(for: a) == nil)
        #expect(try kc.password(for: b) == "other")

        try kc.deleteEverything()
        #expect(try kc.allAccounts().isEmpty)
    }

    @Test("sources.json never contains secrets; secrets come back from Keychain")
    func registry() async throws {
        let kc = Self.testKeychain()
        defer { try? kc.deleteEverything() }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ff-reg-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("sources.json")

        let reg = SourceRegistry(fileURL: file, keychain: kc)
        let smb = SourceConfiguration.smb(host: "nas.local", port: 4450, share: "media", username: "alice")
        let dav = SourceConfiguration.webdav(URL(string: "http://nas.local:5005/dav/")!, username: "bob", auth: .digest)
        let jf = SourceConfiguration.jellyfin(URL(string: "http://nas.local:8096")!, username: "carol")
        let plex = SourceConfiguration.plex(URL(string: "http://nas.local:32400")!)
        let local = SourceConfiguration.local(URL(fileURLWithPath: "/Users/Shared/Movies"))
        try await reg.add(smb, password: "SMB-PASSWORD-123")
        try await reg.add(dav, password: "DAV-PASSWORD-456")
        try await reg.add(jf, password: "JF-PASSWORD-789")
        try await reg.add(plex, token: "PLEX-TOKEN-abc")
        try await reg.add(local)

        let text = try String(contentsOf: file, encoding: .utf8)
        for secret in ["SMB-PASSWORD-123", "DAV-PASSWORD-456", "JF-PASSWORD-789", "PLEX-TOKEN-abc"] {
            #expect(!text.contains(secret))
        }
        #expect(!text.lowercased().contains("password"))
        #expect(!text.lowercased().contains("token"))
        let perms = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(perms == 0o600)

        // Fresh registry from disk
        let reg2 = SourceRegistry(fileURL: file, keychain: kc)
        let configs = await reg2.configurations
        #expect(configs.map(\.kind) == [.smb, .webdav, .jellyfin, .plex, .local])
        #expect(configs[0].port == 4450 && configs[0].share == "media")
        #expect(configs[1].webDAVAuth == .digest)

        let s = try await reg2.source(id: smb.id)
        #expect(s.kind == .smb)
        let smbSource = try #require(s as? SMBSource)
        #expect(smbSource.shareURL.absoluteString == "smb://alice@nas.local:4450/media")
        #expect(try kc.password(for: smb.id) == "SMB-PASSWORD-123")
        let p = try #require(try await reg2.source(id: plex.id) as? PlexSource)
        #expect(await p.token == "PLEX-TOKEN-abc")
        let j = try #require(try await reg2.source(id: jf.id) as? JellyfinSource)
        #expect(j.supportsLibraryMode)
        #expect(try await reg2.source(id: jf.id) === j) // cached

        try await reg2.remove(id: smb.id)
        #expect(try kc.password(for: smb.id) == nil)
        #expect(await reg2.configurations.count == 4)
        try await reg2.move(fromOffsets: IndexSet(integer: 3), toOffset: 0)
        #expect(await reg2.configurations.first?.kind == .local)
        let reg3 = SourceRegistry(fileURL: file, keychain: kc)
        #expect(await reg3.configurations.map(\.kind) == [.local, .webdav, .jellyfin, .plex])
    }

    @Test func defaultLocations() {
        #expect(SourceRegistry.defaultFileURL.path.hasSuffix("Library/Application Support/FreeFuse/sources.json"))
        #expect(DownloadManager.defaultDirectory.path.hasSuffix("Movies/FreeFuse"))
    }

    @Test func smbMountStringParsing() throws {
        let p = try #require(SMBSource.parseMountFrom("//ffuser@127.0.0.1:4450/media"))
        #expect(p.user == "ffuser" && p.host == "127.0.0.1" && p.port == 4450 && p.share == "media")
        let q = try #require(SMBSource.parseMountFrom("//WORKGROUP;bob@nas.local/TV%20Shows"))
        #expect(q.user == "bob" && q.host == "nas.local" && q.port == nil && q.share == "TV Shows")
        #expect(SMBSource.parseMountFrom("/dev/disk1s1") == nil)
    }

    @Test func sourceRegistryStripsSignAndMigratesLegacyDirtyURLs() async throws {
        let kc = KeychainStore(service: "dev.freefuse.test." + UUID().uuidString)
        defer { try? kc.deleteEverything() }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ff-reg-sign-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("sources.json")

        let dirty = SourceConfiguration.webdav(
            URL(string: "https://user:secret@nas.local:5006/dav/?sign=abc123&token=xyz&keep=1")!,
            username: "user"
        )
        struct LegacySourcesFile: Encodable {
            let version: Int
            let sources: [SourceConfiguration]
        }
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        let rawData = try enc.encode(LegacySourcesFile(version: 1, sources: [dirty]))
        try rawData.write(to: file)

        let reg = SourceRegistry(fileURL: file, keychain: kc)
        let loaded = try #require(await reg.configurations.first)
        let loadedURL = try #require(loaded.url?.absoluteString)
        #expect(!loadedURL.contains("secret"))
        #expect(!loadedURL.contains("sign="))
        #expect(!loadedURL.contains("token="))
        #expect(loadedURL.contains("keep=1"))

        let migratedText = try String(contentsOf: file, encoding: .utf8)
        #expect(!migratedText.contains("sign="))
        #expect(!migratedText.contains("secret"))
    }
}
