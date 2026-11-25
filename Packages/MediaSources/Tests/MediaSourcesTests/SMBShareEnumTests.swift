import Foundation
import Testing
@testable import MediaSources

@Suite("SMBShareEnumerationAndProtocol")
struct SMBShareEnumTests {
    @Test func buildArgumentsNeverIncludesPasswordAndRejectsBadInputs() throws {
        let secret = "SuperSecret!123"
        let args = try SMBSource.buildEnumerateArguments(host: "nas.local", port: 4450, username: "alice", allowPrompt: true)
        #expect(args == ["view", "-f", "//alice@nas.local:4450"])
        #expect(!args.joined(separator: " ").contains(secret))

        let noPrompt = try SMBSource.buildEnumerateArguments(host: "192.168.1.10", port: 445, username: nil, allowPrompt: false)
        #expect(noPrompt == ["view", "-N", "//192.168.1.10"])

        #expect(throws: MediaSourceError.self) {
            try SMBSource.buildEnumerateArguments(host: "-evil", username: "alice")
        }
        #expect(throws: MediaSourceError.self) {
            try SMBSource.buildEnumerateArguments(host: "nas.local", port: 99999, username: "alice")
        }
        #expect(throws: MediaSourceError.self) {
            try SMBSource.buildEnumerateArguments(host: "nas.local", username: "bad@user")
        }
    }

    @Test func parseShareListFiltersAdminAndNonDiskShares() {
        let sample = """
        Share                                           Type       Comments
        -------------------------------
        Movies                                          Disk       4K Library
        TV Shows                                        Disk       Series Archive
        IPC$                                            Pipe       IPC Service
        print$                                          Printer    Printer Drivers
        ADMIN$                                          Disk       Remote Admin
        """
        let filtered = SMBSource.parseShareListOutput(sample)
        #expect(filtered.map(\.name) == ["Movies", "TV Shows"])
        #expect(filtered[0].type == "Disk")
        #expect(filtered[0].comment == "4K Library")

        let all = SMBSource.parseShareListOutput(sample, includeAdministrative: true)
        #expect(all.count == 5)
    }

    @Test func legacySMBProtocolVersionAndSensitiveURLRejection() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ff-smb-proto-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        // Legacy sources.json containing deprecated smbProtocolVersion must still load cleanly.
        let legacyID = UUID()
        let legacyJSON = """
        {
          "version": 1,
          "sources": [
            {
              "id": "\(legacyID.uuidString)",
              "kind": "smb",
              "displayName": "media on nas.local",
              "host": "nas.local",
              "port": 4450,
              "share": "media",
              "username": "ffuser",
              "smbProtocolVersion": "smb3",
              "dateAdded": "2026-01-01T00:00:00Z"
            }
          ]
        }
        """
        let jsonURL = tmp.appendingPathComponent("sources.json")
        try Data(legacyJSON.utf8).write(to: jsonURL)
        let reloaded = SourceRegistry(fileURL: jsonURL)
        let loadedCfg = try #require(await reloaded.configuration(id: legacyID))
        #expect(loadedCfg.share == "media")
        #expect((try await reloaded.source(id: legacyID)) is SMBSource)

        // Sensitive query parameters must never be accepted or persisted in sources.json.
        for badURL in [
            "https://dav.example.com/media?sig=abc",
            "https://dav.example.com/media?X-Amz-Signature=deadbeef",
            "https://dav.example.com/media?jwt=eyJabc",
            "https://user:pass@dav.example.com/media"
        ] {
            let bad = SourceConfiguration.webdav(URL(string: badURL)!, username: "alice")
            await #expect(throws: MediaSourceError.self) {
                try await reloaded.add(bad)
            }
        }
    }

    @Test func timelinePreviewDiskCacheEnforcesTTLandLRU() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ff-tl-cache-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let cache = TimelinePreviewDiskCache(directory: tmp, maximumBytes: 128, ttl: 14 * 86_400)
        let now = Date()
        try await cache.write(Data(repeating: 0xAA, count: 80), forKey: "old", now: now.addingTimeInterval(-15 * 86_400))
        try await cache.write(Data(repeating: 0xBB, count: 80), forKey: "keep1", now: now.addingTimeInterval(-60))
        try await cache.write(Data(repeating: 0xCC, count: 80), forKey: "keep2", now: now)

        // Expired entry is evicted; LRU trims keep1 so keep2 stays within 128-byte cap.
        #expect(await cache.read(key: "old", now: now) == nil)
        #expect(await cache.read(key: "keep1", now: now) == nil)
        #expect(await cache.read(key: "keep2", now: now)?.count == 80)
        #expect(await cache.diskUsage() <= 128)

        // Round 3 P2-12: onWrite hook fires once per write.
        let writeCount = Locked(0)
        await cache.setOnWrite { writeCount.update { $0 += 1 } }
        try await cache.write(Data(repeating: 0xDD, count: 40), forKey: "keep3", now: now)
        for _ in 0..<20 where writeCount.get() == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(writeCount.get() == 1)
    }
}
