import CryptoKit
import Foundation
import Testing
@testable import MediaSources

private final class CloudStub: URLProtocol, @unchecked Sendable {
    static let handler = Locked<(@Sendable (URLRequest) throws -> (Int, String))?>(nil)
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let handler = try #require(Self.handler.get())
            let (code, body) = try handler(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8)); client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
    static func session(_ handler: @escaping @Sendable (URLRequest) throws -> (Int, String)) -> URLSession {
        Self.handler.set(handler)
        let c = URLSessionConfiguration.ephemeral; c.protocolClasses = [Self.self]
        return URLSession(configuration: c)
    }
}

private struct TestDrive: CloudDriveAPI {
    let provider: CloudProvider = .dropbox
    var listing: @Sendable (CloudItem?, String?) async throws -> CloudPage
    var renameOperation: (@Sendable () -> Void)?
    var deleteOperation: (@Sendable () -> Void)?
    func list(folder: CloudItem?, marker: String?) async throws -> CloudPage { try await listing(folder, marker) }
    func link(for file: CloudItem) async throws -> ResolvedLink { ResolvedLink(url: URL(string: "https://cdn.example/" + file.id)!) }
    func accountName() async throws -> String { "Test" }
    var supportsFileOperations: Bool { renameOperation != nil }
    func rename(_ item: CloudItem, in folder: CloudItem?, to name: String) async throws { renameOperation?() }
    func delete(_ item: CloudItem) async throws { deleteOperation?() }
}

@Suite("Native cloud drives", .serialized)
struct CloudTests {
    func auth(_ p: CloudProvider, session: URLSession, token: OAuthToken? = nil) -> OAuthSession {
        CloudOAuth.session(p, sourceID: UUID(), credential: CloudAppCredential(clientID: "client", clientSecret: "secret"),
                           token: token ?? OAuthToken(accessToken: "access", refreshToken: "refresh"), keychain: nil, urlSession: session)
    }

    @Test("Each available provider parses its public list and download response", arguments: CloudProvider.allCases.filter(\.isAvailable))
    func providers(_ p: CloudProvider) async throws {
        let calls = Locked<[URLRequest]>([])
        let session = CloudStub.session { req in
            calls.update { $0.append(req) }
            let path = req.url!.path
            switch p {
            case .dropbox:
                #expect(req.value(forHTTPHeaderField: "Dropbox-API-Path-Root") == nil) // personal / app-folder root
                if path.hasSuffix("get_current_account") { return (200, #"{"name":{"display_name":"Test"},"root_info":{"root_namespace_id":"ns"}}"#) }
                if path.hasSuffix("get_temporary_link") { return (200, #"{"link":"https://cdn.example/video"}"#) }
                return (200, #"{"entries":[{".tag":"file","id":"f","name":"video.mkv","size":42}],"has_more":false}"#)
            case .oneDrive:
                if !path.hasSuffix("children") { return (200, #"{"@microsoft.graph.downloadUrl":"https://cdn.example/video"}"#) }
                return (200, #"{"value":[{"id":"f","name":"video.mkv","file":{},"size":42}]}"#)
            case .googleDrive:
                return (200, #"{"files":[{"id":"f","name":"video.mkv","mimeType":"video/x-matroska","size":"42"}]}"#)
            case .box:
                return (200, #"{"entries":[{"type":"file","id":"f","name":"video.mkv","size":42}]}"#)
            case .pCloud:
                if path.hasSuffix("getfilelink") { return (200, #"{"result":0,"hosts":["cdn.example"],"path":"/video"}"#) }
                return (200, #"{"result":0,"metadata":{"contents":[{"fileid":9,"name":"video.mkv","isfolder":false,"size":42}]}}"#)
            case .yandex:
                if path.hasSuffix("download") { return (200, #"{"href":"https://cdn.example/video"}"#) }
                return (200, #"{"_embedded":{"total":1,"items":[{"path":"disk:/video.mkv","name":"video.mkv","type":"file","size":42}]}}"#)
            case .aliyun:
                if path.hasSuffix("getDriveInfo") { return (200, #"{"backup_drive_id":"backup"}"#) }
                if path.hasSuffix("getDownloadUrl") { return (200, #"{"url":"https://cdn.example/video"}"#) }
                return (200, #"{"items":[{"file_id":"f","name":"video.mkv","type":"file","size":42}],"next_marker":""}"#)
            case .baidu:
                if path.hasSuffix("multimedia") { return (200, #"{"errno":0,"list":[{"dlink":"https://cdn.example/video"}]}"#) }
                return (200, #"{"errno":0,"list":[{"fs_id":9,"server_filename":"video.mkv","path":"/video.mkv","isdir":0,"size":42}]}"#)
            case .pan115:
                if path.hasSuffix("downurl") { return (200, #"{"state":true,"data":{"9":{"url":{"url":"https://cdn.example/video"}}}}"#) }
                return (200, #"{"state":true,"count":1,"data":[{"fid":"9","fn":"video.mkv","fc":"1","fs":"42","pc":"pick"}]}"#)
            case .pan123:
                if path.hasSuffix("download_info") { return (200, #"{"code":0,"data":{"downloadUrl":"https://cdn.example/video"}}"#) }
                return (200, #"{"code":0,"data":{"fileList":[{"fileId":9,"filename":"video.mkv","type":0,"size":42}],"lastFileId":-1}}"#)
            case .quark:
                #expect(req.value(forHTTPHeaderField: "Cookie") == "__pus=access; _ga=tracker")
                if path.hasSuffix("file/download") { return (200, #"{"status":200,"code":0,"data":[{"download_url":"https://dl-pc.quark.cn/video"}]}"#) }
                return (200, #"{"status":200,"code":0,"data":{"list":[{"fid":"f","file_name":"video.mkv","dir":false,"size":42}]},"metadata":{"_total":1}}"#)
            case .tianyi189:
                #expect(req.value(forHTTPHeaderField: "Cookie") == "access")
                if path.hasSuffix("getFileDownloadUrl.action") { return (200, #"{"res_code":0,"fileDownloadUrl":"https://cdn.example/video"}"#) }
                return (200, #"{"res_code":0,"fileListAO":{"count":1,"folderList":[],"fileList":[{"id":"f","name":"video.mkv","size":42}]}}"#)
            case .guangya: throw MediaSourceError.unsupported("unverified")
            }
        }
        defer { session.invalidateAndCancel() }
        let a = auth(p, session: session, token: p == .quark ? OAuthToken(accessToken: "__pus=access; _ga=tracker", refreshToken: "refresh") : nil)
        let api = try CloudDrives.make(p, auth: a, token: await a.token, credential: a.credential, session: session)
        let page = try await api.list(folder: nil, marker: nil)
        let file = try #require(page.items.first { !$0.isFolder })
        #expect(file.name == "video.mkv" && file.size == 42 && page.next == nil)
        let link = try await api.link(for: file)
        #expect(link.url.scheme == "https")
        if p == .googleDrive || p == .box { #expect(link.headers["Authorization"] == "Bearer access") }
        if p == .quark {
            #expect(link.headers["Cookie"] == "__pus=access")
            #expect(link.headers["Referer"] == "https://pan.quark.cn/")
            #expect(link.headers["User-Agent"]?.isEmpty == false)
        }
        if p == .baidu { #expect(link.url.query?.contains("access_token=access") == true) }
        #expect(calls.get().allSatisfy { $0.url?.scheme == "https" })
        // Every provider must surface an HTTP failure rather than treating it as an empty directory.
        CloudStub.handler.set { _ in (403, #"{"error":"denied"}"#) }
        await #expect(throws: (any Error).self) { _ = try await api.list(folder: nil, marker: nil) }
        CloudStub.handler.set { _ in (200, "{}") }
        await #expect(throws: (any Error).self) { _ = try await api.list(folder: nil, marker: nil) }
    }

    @Test func paginationAndColdPath() async throws {
        let seen = Locked<[String]>([])
        let api = TestDrive { folder, marker in
            seen.update { $0.append("\(folder?.id ?? "root"):\(marker ?? "first")") }
            if folder == nil {
                return CloudPage(items: marker == nil ? [] : [CloudItem(id: "folder", name: "Movies", isFolder: true)], next: marker == nil ? "next" : nil)
            }
            return CloudPage(items: [CloudItem(id: "f", name: "film.mkv", isFolder: false)], next: nil)
        }
        let source = CloudDriveSource(id: UUID(), api: api)
        let playable = try await source.playable(for: SourceEntry(name: "film.mkv", isDirectory: false, path: "/Movies/film.mkv"))
        #expect(playable.url.lastPathComponent == "f")
        #expect(seen.get() == ["root:first", "root:next", "folder:first"])
    }

    @Test("Provider pagination sends the opaque marker to the correct endpoint", arguments: CloudProvider.allCases.filter { $0.isAvailable && $0 != .pCloud })
    func providerPagination(_ p: CloudProvider) async throws {
        let marker: String
        if p == .oneDrive {
            marker = "https://graph.microsoft.com/v1.0/me/drive/root/children?$skiptoken=opaque"
        } else if [CloudProvider.baidu, .pan115, .pan123, .yandex].contains(p) {
            marker = "25"
        } else if p == .quark || p == .tianyi189 {
            marker = "2"
        } else {
            marker = "opaque"
        }
        let session = CloudStub.session { req in
            let q = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)!.queryItems ?? []
            func value(_ key: String) -> String? { q.first { $0.name == key }?.value }
            switch p {
            case .dropbox:
                if req.url!.path.hasSuffix("get_current_account") { return (200, #"{"root_info":{"root_namespace_id":"ns"}}"#) }
                #expect(req.url!.path.hasSuffix("list_folder/continue"))
                return (200, #"{"entries":[],"has_more":false}"#)
            case .oneDrive:
                #expect(value("$skiptoken") == "opaque"); return (200, #"{"value":[]}"#)
            case .googleDrive:
                #expect(value("pageToken") == "opaque"); return (200, #"{"files":[]}"#)
            case .box:
                #expect(value("marker") == "opaque"); return (200, #"{"entries":[]}"#)
            case .yandex:
                #expect(value("offset") == "25"); return (200, #"{"_embedded":{"items":[],"total":25}}"#)
            case .aliyun:
                if req.url!.path.hasSuffix("getDriveInfo") { return (200, #"{"backup_drive_id":"b"}"#) }
                return (200, #"{"items":[],"next_marker":""}"#)
            case .baidu:
                #expect(value("start") == "25"); return (200, #"{"errno":0,"list":[]}"#)
            case .pan115:
                #expect(value("offset") == "25"); return (200, #"{"state":true,"data":[],"count":25}"#)
            case .pan123:
                #expect(value("lastFileId") == "25"); return (200, #"{"code":0,"data":{"fileList":[],"lastFileId":-1}}"#)
            case .quark:
                #expect(value("_page") == "2"); return (200, #"{"status":200,"code":0,"data":{"list":[]},"metadata":{"_total":100}}"#)
            case .tianyi189:
                #expect(value("pageNum") == "2"); return (200, #"{"res_code":0,"fileListAO":{"count":100,"folderList":[],"fileList":[]}}"#)
            default: throw MediaSourceError.unsupported("no pagination")
            }
        }
        defer { session.invalidateAndCancel() }
        let a = auth(p, session: session)
        let api = try CloudDrives.make(p, auth: a, token: await a.token, credential: a.credential, session: session)
        let page = try await api.list(folder: nil, marker: marker)
        #expect(page.items.isEmpty && page.next == nil)
    }

    @Test("115 completes every offset page before publishing the directory")
    func pan115CompletePagination() async throws {
        let offsets = Locked<[Int]>([])
        let session = CloudStub.session { request in
            let query = try #require(URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems)
            let value = try #require(query.first { $0.name == "offset" }?.value)
            let offset = try #require(Int(value))
            offsets.update { $0.append(offset) }
            #expect(request.url?.path == "/open/ufile/files")
            #expect(query.first { $0.name == "limit" }?.value == "1150")
            let rows: [[String: String]] = (offset..<min(offset + 1150, 2301)).map {
                ["fid": "\($0)", "fn": "entry-\($0)", "fc": $0 == 0 ? "0" : "1"]
            }
            return (200, String(decoding: try JSONSerialization.data(withJSONObject: ["state": true, "count": 2301, "data": rows]), as: UTF8.self))
        }
        defer { session.invalidateAndCancel() }
        let api = Pan115API(auth: auth(.pan115, session: session), session: session)
        let source = CloudDriveSource(id: UUID(), api: api, session: session)
        let entries = try await source.list(path: "/")
        #expect(offsets.get() == [0, 1150, 2300])
        #expect(entries.count == 2301)
        #expect(entries.first { $0.name == "entry-0" }?.isDirectory == true)
        #expect(entries.contains { $0.name == "entry-2300" })
    }

    @Test("115 rejects a changed total, overlapping pages, malformed rows and truncated results", arguments: ["changed-total", "duplicate", "malformed", "truncated"])
    func pan115InvalidPagination(_ failure: String) async throws {
        let session = CloudStub.session { request in
            let query = try #require(URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems)
            if query.first(where: { $0.name == "offset" })?.value == "0" {
                return (200, #"{"state":true,"count":2,"data":[{"fid":"a","fn":"first","fc":"1"}]}"#)
            }
            let json: String = switch failure {
            case "changed-total": #"{"state":true,"count":1,"data":[]}"#
            case "duplicate": #"{"state":true,"count":2,"data":[{"fid":"a","fn":"first","fc":"1"}]}"#
            case "malformed": #"{"state":true,"count":2,"data":[{"fid":"b","fn":"last"}]}"#
            default: #"{"state":true,"count":2,"data":[]}"#
            }
            return (200, json)
        }
        defer { session.invalidateAndCancel() }
        let api = Pan115API(auth: auth(.pan115, session: session), session: session)
        let source = CloudDriveSource(id: UUID(), api: api, session: session)
        await #expect(throws: MediaSourceError.self) { _ = try await source.list(path: "/") }
    }

    @Test("Concurrent 115 requests share one token bucket and other providers remain independent")
    func pan115ParallelRateLimit() async throws {
        let limiter = CloudRateLimiter()
        await limiter.configure(provider: .pan115, qps: 5, burst: 1)
        let clock = ContinuousClock()
        let start = clock.now
        async let pan115: [ContinuousClock.Instant] = withThrowingTaskGroup(of: ContinuousClock.Instant.self) { group in
            for _ in 0..<5 {
                group.addTask {
                    try await limiter.acquire(for: .pan115)
                    return clock.now
                }
            }
            var instants: [ContinuousClock.Instant] = []
            for try await instant in group { instants.append(instant) }
            return instants.sorted()
        }
        try await limiter.acquire(for: .box)
        let independent = clock.now
        let instants = try await pan115
        #expect(instants.count == 5)
        let last = try #require(instants.last)
        #expect(independent < last)
        #expect(start.duration(to: last) >= .milliseconds(760))
        for (first, second) in zip(instants, instants.dropFirst()) {
            #expect(first.duration(to: second) >= .milliseconds(160))
        }
    }

    @Test func folderRenameAndDeleteInvalidatesDescendants() async throws {
        let renamed = Locked(false), deleted = Locked(false)
        let api = TestDrive(listing: { folder, _ in
            if folder == nil { return CloudPage(items: deleted.get() ? [] : [CloudItem(id: "folder", name: renamed.get() ? "B" : "A", isFolder: true)], next: nil) }
            return CloudPage(items: [CloudItem(id: "f", name: "film.mkv", isFolder: false)], next: nil)
        }, renameOperation: { renamed.set(true) }, deleteOperation: { deleted.set(true) })
        let source = CloudDriveSource(id: UUID(), api: api)
        let root = try await source.list(path: "/")
        _ = try await source.list(path: "/A")
        let moved = try await source.rename(try #require(root.first), to: "B")
        await #expect(throws: (any Error).self) { _ = try await source.fileItem("/A/film.mkv") }
        #expect(try await source.list(path: "/B").first?.name == "film.mkv")
        try await source.delete(moved)
        await #expect(throws: (any Error).self) { _ = try await source.fileItem("/B/film.mkv") }
    }

    @Test func bearerRejectionRefreshesOnceAndUpdatesStreamingHeaders() async throws {
        let refreshes = Locked(0)
        let session = CloudStub.session { req in
            if req.url!.host == "oauth2.googleapis.com" {
                refreshes.update { $0 += 1 }; return (200, #"{"access_token":"fresh","expires_in":3600}"#)
            }
            if req.value(forHTTPHeaderField: "Authorization") == "Bearer access" { return (401, "{}") }
            return (200, #"{"files":[]}"#)
        }
        defer { session.invalidateAndCancel() }
        let a = auth(.googleDrive, session: session)
        let api = GoogleDriveAPI(auth: a, session: session)
        _ = try await api.list(folder: nil, marker: nil)
        let link = try await api.link(for: CloudItem(id: "f", name: "film.mkv", isFolder: false))
        #expect(link.headers["Authorization"] == "Bearer fresh" && refreshes.get() == 1)
    }

    @Test func dropboxTeamRootRetriesNamespaceMigration() async throws {
        let attempts = Locked(0)
        let session = CloudStub.session { req in
            if req.url!.path.hasSuffix("get_current_account") {
                return (200, #"{"name":{"display_name":"Team member"},"root_info":{".tag":"team","root_namespace_id":"old","home_namespace_id":"home"}}"#)
            }
            let header = try #require(req.value(forHTTPHeaderField: "Dropbox-API-Path-Root"))
            let root = try #require(JSONSerialization.jsonObject(with: Data(header.utf8)) as? [String: String])
            #expect(root[".tag"] == "root")
            attempts.update { $0 += 1 }
            if attempts.get() == 1 {
                #expect(root["root"] == "old")
                return (422, #"{"error":{".tag":"invalid_root","invalid_root":{"root_namespace_id":"new"}}}"#)
            }
            #expect(root["root"] == "new")
            return (200, #"{"entries":[{".tag":"folder","id":"teamfolder","name":"Team Space"}],"has_more":false}"#)
        }
        defer { session.invalidateAndCancel() }
        let a = auth(.dropbox, session: session)
        let page = try await DropboxAPI(auth: a, session: session).list(folder: nil, marker: nil)
        #expect(page.items.first?.name == "Team Space" && attempts.get() == 2)
        #expect(await a.extra["dropboxRoot"] == "new")
    }

    @Test func oneDriveSharedFoldersAndQualifiedDriveIdentities() async throws {
        let share = URL(string: "https://1drv.ms/f/fake-sharing-capability")!
        let requests = Locked<[String]>([])
        let session = CloudStub.session { req in
            let path = req.url!.path; requests.update { $0.append(path) }
            #expect(!path.contains("sharedWithMe"))
            if req.httpMethod == "DELETE" { #expect(path == "/v1.0/me/drive/items/shortcut"); return (204, "") }
            if path.contains("/shares/") {
                #expect(path.contains("u!" + Data(share.absoluteString.utf8).base64URL))
                return (200, #"{"id":"shared-folder","name":"Shared Movies","folder":{},"parentReference":{"driveId":"drive2"}}"#)
            }
            if path.hasSuffix("/me/drives") { return (200, #"{"value":[{"id":"drive1","name":"Personal"},{"id":"drive2","name":"Work"}]}"#) }
            if path.hasSuffix("/items/file") { return (200, #"{"@microsoft.graph.downloadUrl":"https://cdn.example/shared-video"}"#) }
            if path.hasSuffix("/drive2/items/shared-folder/children") {
                return (200, #"{"value":[{"id":"file","name":"Shared.mkv","file":{},"parentReference":{"driveId":"drive2"}}]}"#)
            }
            return (200, #"{"value":[{"id":"file","name":"Owned.mkv","file":{},"parentReference":{"driveId":"drive1"}},{"id":"shortcut","name":"Shortcut.mkv","remoteItem":{"id":"file","name":"Shared.mkv","file":{},"parentReference":{"driveId":"drive2"}}}]}"#)
        }
        defer { session.invalidateAndCancel() }
        let a = auth(.oneDrive, session: session)
        let api = OneDriveAPI(auth: a, session: session)
        let pinned = try await api.addSharedFolder(share)
        #expect(pinned.extra["driveID"] == "drive2")
        #expect(await a.extra["oneDriveSharedRoots"]?.contains(share.absoluteString) == false)
        let source = CloudDriveSource(id: UUID(), api: api)
        let entries = try await source.list(path: "/")
        let files = entries.filter { !$0.isDirectory }
        #expect(files.count == 2 && Set(files.compactMap(\.identity)).count == 2)
        let drives = try await api.list(folder: CloudItem(id: OneDriveAPI.drivesID, name: "drives", isFolder: true), marker: nil)
        #expect(drives.items.map { $0.extra["driveID"] } == ["drive1", "drive2"])
        let shared = try await source.list(path: "/已添加的共享文件夹/Shared Movies")
        #expect(shared.first?.name == "Shared.mkv")
        let item = try #require(shared.first)
        let playable = try await source.playable(for: item)
        #expect(playable.url.lastPathComponent == "shared-video")
        #expect(requests.get().contains("/v1.0/drives/drive2/items/file"))
        let shortcut = try await source.fileItem("/Shortcut.mkv")
        try await api.delete(shortcut) // remove the shortcut, never the owner's target file
        let virtual = try #require(entries.first { $0.name == "其他驱动器" })
        await #expect(throws: (any Error).self) { try await source.delete(virtual) }
        let sharedRoot = try #require(try await source.list(path: "/已添加的共享文件夹").first)
        await #expect(throws: (any Error).self) { try await source.delete(sharedRoot) }
        let before = requests.get().count
        try await api.removeSharedFolder(pinned)
        #expect(try await api.sharedRoots().isEmpty)
        #expect(requests.get().count == before)
    }

    @Test func incompletePaginationThrows() async throws {
        let repeated = TestDrive { _, _ in CloudPage(items: [CloudItem(id: "f", name: "x.mkv", isFolder: false)], next: "same") }
        await #expect(throws: (any Error).self) { _ = try await CloudDriveSource(id: UUID(), api: repeated).list(path: "/") }
        let unending = TestDrive { _, marker in CloudPage(items: [], next: "\((Int(marker ?? "0") ?? 0) + 1)") }
        await #expect(throws: (any Error).self) { _ = try await CloudDriveSource(id: UUID(), api: unending).list(path: "/") }
    }

    @Test func refreshCoalescesAndRotatesToken() async throws {
        let count = Locked(0)
        let auth = OAuthSession(provider: .dropbox, sourceID: UUID(), credential: .init(clientID: "c"),
                                token: .init(accessToken: "old", refreshToken: "r", expiresAt: .distantPast), keychain: nil) { _, _ in
            count.update { $0 += 1 }; try await Task.sleep(for: .milliseconds(30))
            return OAuthToken(accessToken: "new", refreshToken: "rotated", expiresAt: .distantFuture)
        }
        try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<20 { group.addTask { try await auth.accessToken() } }
            for try await token in group { #expect(token == "new") }
        }
        #expect(count.get() == 1)
        #expect(await auth.token.refreshToken == "rotated")
    }

    @Test func staleCloudSessionDoesNotUndoSharedFolderChanges() async throws {
        let sourceID = UUID(), store = KeychainStore(service: "FreeFuse.Test.Cloud.\(UUID())")
        defer { try? store.delete(.oauthToken, for: sourceID) }
        let initial = OAuthToken(accessToken: "old", refreshToken: "r", extra: ["oneDriveSharedRoots": "old-pin"])
        try initial.save(source: sourceID, keychain: store)
        func instance() -> OAuthSession {
            OAuthSession(provider: .oneDrive, sourceID: sourceID, credential: .init(clientID: "test"), token: initial, keychain: store) { old, _ in
                var result = old; result.accessToken = "rotated"; result.refreshToken = "r2"; return result
            }
        }
        let stale = instance(), editor = instance()
        try await editor.persistExtra("oneDriveSharedRoots", "new-pin")
        _ = try await stale.refresh()
        #expect(OAuthToken.load(source: sourceID, keychain: store)?.extra["oneDriveSharedRoots"] == "new-pin")
        try await editor.persistExtra("oneDriveSharedRoots", nil)
        #expect(OAuthToken.load(source: sourceID, keychain: store)?.accessToken == "rotated")
        _ = try await stale.refresh()
        #expect(OAuthToken.load(source: sourceID, keychain: store)?.extra["oneDriveSharedRoots"] == nil)
    }

    @Test func oauthCallbackAndPKCE() async throws {
        let c = CloudAppCredential(clientID: "id")
        let r = try CloudOAuth.authorizationRequest(.dropbox, credential: c)
        let query = URLComponents(url: r.url, resolvingAgainstBaseURL: false)!.queryItems!
        #expect(query.first { $0.name == "code_challenge" }?.value == Data(SHA256.hash(data: Data(r.verifier!.utf8))).base64URL)
        let session = CloudStub.session { req in
            #expect(req.url?.host == "api.dropboxapi.com")
            return (200, #"{"access_token":"a","refresh_token":"r","expires_in":3600}"#)
        }
        defer { session.invalidateAndCancel() }
        let good = URL(string: "\(r.redirectURI)?state=\(r.state)&code=grant")!
        #expect(try await CloudOAuth.exchange(.dropbox, credential: c, request: r, callback: good, session: session).accessToken == "a")
        for bad in ["freefuse-oauth://wrong/callback?state=\(r.state)&code=x", "\(r.redirectURI)?state=bad&code=x", "\(r.redirectURI)?state=\(r.state)&state=bad&code=x"] {
            await #expect(throws: (any Error).self) { _ = try await CloudOAuth.exchange(.dropbox, credential: c, request: r, callback: URL(string: bad)!, session: session) }
        }
    }

    @Test func boundedResponsesAndHTTPS() async throws {
        let s = CloudStub.session { _ in (200, String(repeating: "x", count: 1025)) }
        defer { s.invalidateAndCancel() }
        await #expect(throws: (any Error).self) { _ = try await CloudTransfer.read(URLRequest(url: URL(string: "https://api.example")!), session: s, limit: 1024) }
        await #expect(throws: (any Error).self) { _ = try await CloudTransfer.read(URLRequest(url: URL(string: "http://api.example")!), session: s) }
    }

    @Test func ipv4LoopbackRejectsWrongStateAndCompletesOnce() async throws {
        let server = try await OAuthLoopback.listen()
        let redirect = await server.redirectURI
        #expect(URL(string: redirect)?.host == "127.0.0.1")
        await server.expect(state: "nonce")
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (_, bad) = try await session.data(from: URL(string: redirect + "?state=wrong&code=x")!)
        #expect((bad as? HTTPURLResponse)?.statusCode == 400)
        async let callback = server.wait(timeout: .seconds(5))
        let (_, good) = try await session.data(from: URL(string: redirect + "?state=nonce&code=grant")!)
        #expect((good as? HTTPURLResponse)?.statusCode == 200)
        #expect(try await callback.absoluteString.contains("code=grant"))
        await server.cancel()
        let timeoutServer = try await OAuthLoopback.listen()
        await #expect(throws: (any Error).self) { _ = try await timeoutServer.wait(timeout: .milliseconds(1)) }
    }

    @Test func failedRefreshAndQRTimeout() async throws {
        let s = CloudStub.session { req in
            #expect(!req.url!.path.hasSuffix("deviceCodeToToken"))
            return (401, #"{"error":"invalid_grant"}"#)
        }
        defer { s.invalidateAndCancel() }
        let a = auth(.dropbox, session: s, token: OAuthToken(accessToken: "expired", refreshToken: "r", expiresAt: .distantPast))
        await #expect(throws: (any Error).self) { _ = try await a.accessToken() }
        let pending = Pan115Auth.Pending(qrPayload: "qr", uid: "u", time: "1", sign: "s", verifier: "v")
        await #expect(throws: (any Error).self) { _ = try await Pan115Auth.wait(pending, timeout: .zero, session: s) }
    }

    @Test func qrGrantAndClientCredentials() async throws {
        let verifier = Locked("")
        let session = CloudStub.session { req in
            switch req.url!.path {
            case "/open/authDeviceCode":
                return (200, #"{"state":true,"data":{"uid":"u","qrcode":"qr","time":1,"sign":"s"}}"#)
            case "/get/status", "/get/status/": return (200, #"{"state":1,"data":{"status":2}}"#)
            case "/open/deviceCodeToToken": return (200, #"{"state":true,"data":{"access_token":"qr-access","refresh_token":"r","expires_in":7200}}"#)
            case "/api/v1/access_token": return (200, #"{"code":0,"data":{"accessToken":"client-access","expiredAt":"2099-01-01T00:00:00Z"}}"#)
            default: throw MediaSourceError.notFound(req.url!.path)
            }
        }
        defer { session.invalidateAndCancel() }
        let pending = try await Pan115Auth.start(credential: .init(clientID: "client"), session: session)
        verifier.set(pending.verifier)
        #expect(pending.qrPayload == "qr" && verifier.get().count >= 43)
        #expect(try await Pan115Auth.wait(pending, session: session).accessToken == "qr-access")
        let client = try await CloudOAuth.clientToken(.pan123, credential: .init(clientID: "client", clientSecret: "secret"), session: session)
        #expect(client.accessToken == "client-access" && client.expiresAt! > .now)
    }

    @Test func keychainRegistryAndDownloadPersistence() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let keys = KeychainStore(service: "test.freefuse.cloud.\(UUID())")
        defer { try? keys.deleteEverything() }
        let config = SourceConfiguration.cloud(.dropbox)
        try CloudAppCredential(clientID: "client", clientSecret: "private-client").save(.dropbox, keychain: keys)
        try OAuthToken(accessToken: "private-access", refreshToken: "private-refresh").save(source: config.id, keychain: keys)
        let registry = SourceRegistry(fileURL: dir.appendingPathComponent("sources.json"), keychain: keys)
        try await registry.add(config)
        #expect(try await registry.source(id: config.id) is CloudDriveSource)
        let text = try String(contentsOf: dir.appendingPathComponent("sources.json"), encoding: .utf8)
        #expect(!text.contains("private-"))
        #expect(await SourceRegistry(fileURL: dir.appendingPathComponent("sources.json"), keychain: keys).configuration(id: config.id)?.cloudProvider == .dropbox)
        CloudStub.handler.set { _ in throw URLError(.cannotConnectToHost) }
        let downloadConfig = URLSessionConfiguration.ephemeral; downloadConfig.protocolClasses = [CloudStub.self]
        let manager = DownloadManager(directory: dir.appendingPathComponent("downloads"), configuration: downloadConfig)
        let id = await manager.enqueue(url: URL(string: "https://cdn.example/video?signature=private-signature")!, headers: ["Authorization": "Bearer private-access"])
        let queue = dir.appendingPathComponent("downloads/.freefuse-downloads/queue.json")
        #expect(try !String(contentsOf: queue, encoding: .utf8).contains("private-"))
        await manager.cancel(id: id)
        try await registry.remove(id: config.id)
        #expect(try keys.data(.oauthToken, for: config.id) == nil)
    }

    @Test func quarkAndTianyiCookieSessionOperationsAndIsolation() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let keys = KeychainStore(service: "test.freefuse.china.cloud.\(UUID())")
        defer { try? keys.deleteEverything() }

        #expect(CloudProvider.quark.authStyle == .cookieSession)
        #expect(CloudProvider.tianyi189.authStyle == .cookieSession)
        #expect(!CloudProvider.quark.requiresClientSecret)
        #expect(!CloudProvider.tianyi189.requiresClientSecret)
        #expect(CloudProvider.quark.credentialID.uuidString.hasSuffix("000000000012"))
        #expect(CloudProvider.tianyi189.credentialID.uuidString.hasSuffix("000000000013"))

        #expect(throws: (any Error).self) {
            _ = try CloudOAuth.authorizationRequest(.quark, credential: CloudAppCredential(clientID: ""))
        }

        let cookie = "__pus=secret-session-cookie; _ga=tracking-value"
        let token = try CloudOAuth.cookieToken(cookie)
        let quarkCfg = SourceConfiguration.cloud(.quark)
        let tianyiCfg = SourceConfiguration.cloud(.tianyi189)
        try token.save(source: quarkCfg.id, keychain: keys)
        try token.save(source: tianyiCfg.id, keychain: keys)

        let registry = SourceRegistry(fileURL: dir.appendingPathComponent("sources.json"), keychain: keys)
        try await registry.add(quarkCfg)
        try await registry.add(tianyiCfg)
        let jsonText = try String(contentsOf: dir.appendingPathComponent("sources.json"), encoding: .utf8)
        #expect(!jsonText.contains("secret-session-cookie"))

        let actions = Locked<[String]>([])
        let quarkName = Locked("movie.mkv")
        let tianyiName = Locked("show.mp4")
        let session = CloudStub.session { req in
            let path = req.url!.path
            #expect(req.value(forHTTPHeaderField: "Cookie") == cookie)
            if req.url!.host == "drive-pc.quark.cn" {
                if path.hasSuffix("account/info") { return (200, #"{"status":200,"code":0,"data":{"nickname":"QuarkUser"}}"#) }
                if path.hasSuffix("file/sort") { return (200, "{\"status\":200,\"code\":0,\"data\":{\"list\":[{\"fid\":\"q1\",\"file_name\":\"\(quarkName.get())\",\"dir\":false,\"size\":1024}]},\"metadata\":{\"_total\":1}}") }
                if path.hasSuffix("file/download") { return (200, #"{"status":200,"code":0,"data":[{"download_url":"https://dl-pc.quark.cn/movie.mkv"}]}"#) }
                if path.hasSuffix("file/rename") {
                    quarkName.set("renamed.mkv")
                    actions.update { $0.append("quark:rename") }
                    return (200, #"{"status":200,"code":0}"#)
                }
                if path.hasSuffix("file/delete") { actions.update { $0.append("quark:delete") }; return (200, #"{"status":200,"code":0}"#) }
            } else if req.url!.host == "cloud.189.cn" {
                if path.hasSuffix("getUserInfoForPortal.action") { return (200, #"{"res_code":0,"loginName":"189User"}"#) }
                if path.hasSuffix("listFiles.action") { return (200, "{\"res_code\":0,\"fileListAO\":{\"count\":1,\"folderList\":[],\"fileList\":[{\"id\":\"t1\",\"name\":\"\(tianyiName.get())\",\"size\":2048}]}}") }
                if path.hasSuffix("getFileDownloadUrl.action") { return (200, #"{"res_code":0,"fileDownloadUrl":"https://cdn.189.example/show.mp4"}"#) }
                if path.hasSuffix("renameFile.action") {
                    tianyiName.set("renamed.mp4")
                    actions.update { $0.append("189:rename") }
                    return (200, #"{"res_code":0}"#)
                }
                if path.hasSuffix("createBatchTask.action") { actions.update { $0.append("189:delete") }; return (200, #"{"res_code":0,"taskId":"task-1"}"#) }
                if path.hasSuffix("checkBatchTask.action") { return (200, #"{"res_code":0,"taskStatus":4,"failedCount":0}"#) }
            }
            return (404, "{}")
        }
        defer { session.invalidateAndCancel() }

        let quarkAPI = try CloudDrives.make(.quark, sourceID: quarkCfg.id, keychain: keys, session: session)
        let quarkSource = CloudDriveSource(id: quarkCfg.id, api: quarkAPI, session: session)
        #expect(try await quarkAPI.accountName() == "QuarkUser")
        let qEntries = try await quarkSource.list(path: "/")
        let qFile = try #require(qEntries.first)
        let qPlay = try await quarkSource.playable(for: qFile)
        #expect(qPlay.headers["Cookie"] == "__pus=secret-session-cookie" && qPlay.headers["Referer"] == "https://pan.quark.cn/")
        let qRenamed = try await quarkSource.rename(qFile, to: "renamed.mkv")
        try await quarkSource.delete(qRenamed)

        let tianyiAPI = try CloudDrives.make(.tianyi189, sourceID: tianyiCfg.id, keychain: keys, session: session)
        let tianyiSource = CloudDriveSource(id: tianyiCfg.id, api: tianyiAPI, session: session)
        #expect(try await tianyiAPI.accountName() == "189User")
        let tEntries = try await tianyiSource.list(path: "/")
        let tFile = try #require(tEntries.first)
        let tPlay = try await tianyiSource.playable(for: tFile)
        #expect(tPlay.url.host == "cdn.189.example")
        let tRenamed = try await tianyiSource.rename(tFile, to: "renamed.mp4")
        try await tianyiSource.delete(tRenamed)

        #expect(actions.get() == ["quark:rename", "quark:delete", "189:rename", "189:delete"])
    }

    @Test func quarkCookieOriginPolicyAndRedirectStripping() async throws {
        let keys = KeychainStore(service: "test.freefuse.quark.cookie.\(UUID())")
        defer { try? keys.deleteEverything() }
        let cookie = "__pus=cookie-value; __puus=puus-value; _ga=tracker"
        let cfg = SourceConfiguration.cloud(.quark)
        try CloudOAuth.cookieToken(cookie).save(source: cfg.id, keychain: keys)

        final class RedirectStub: URLProtocol, @unchecked Sendable {
            static let seenCookies = Locked<[String: String]>([:])
            static let seenRequests = Locked<Set<String>>([])
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                let url = request.url!
                let host = url.host ?? ""
                let key = host + url.path
                Self.seenRequests.update { $0.insert(key) }
                if let cookie = request.value(forHTTPHeaderField: "Cookie") {
                    Self.seenCookies.update { $0[key] = cookie }
                }
                if host == "drive-pc.quark.cn" {
                    let body: String
                    if url.path.hasSuffix("file/sort") {
                        body = #"{"status":200,"code":0,"data":{"list":[{"fid":"q1","file_name":"movie.mkv","dir":false,"size":100},{"fid":"q2","file_name":"movie.srt","dir":false,"size":50}]},"metadata":{"_total":2}}"#
                    } else if url.path.hasSuffix("file/download") {
                        let bodyData: Data? = request.httpBody ?? request.httpBodyStream.map { stream in
                            stream.open(); defer { stream.close() }
                            var data = Data(); var buf = [UInt8](repeating: 0, count: 4096)
                            while stream.hasBytesAvailable {
                                let n = stream.read(&buf, maxLength: buf.count)
                                if n <= 0 { break }
                                data.append(buf, count: n)
                            }
                            return data
                        }
                        let reqBody = bodyData.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                        if reqBody.contains("q2") {
                            body = #"{"status":200,"code":0,"data":[{"download_url":"https://dl-pc.quark.cn/sub.srt"}]}"#
                        } else {
                            body = #"{"status":200,"code":0,"data":[{"download_url":"https://thirdparty-cdn.example/movie.mkv"}]}"#
                        }
                    } else {
                        body = #"{"status":200,"code":0}"#
                    }
                    let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                    client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                    client?.urlProtocol(self, didLoad: Data(body.utf8))
                    client?.urlProtocolDidFinishLoading(self)
                    return
                }
                if host == "dl-pc.quark.cn", url.path == "/sub.srt" {
                    let target = URL(string: "https://thirdparty-cdn.example/sub.srt")!
                    let resp = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": target.absoluteString])!
                    client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: resp)
                    return
                }
                if host == "thirdparty-cdn.example", url.path == "/sub.srt" {
                    let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                    client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                    client?.urlProtocol(self, didLoad: Data("1\n00:00:00,000 --> 00:00:01,000\nHi\n".utf8))
                    client?.urlProtocolDidFinishLoading(self)
                    return
                }
                let resp = HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!
                client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                client?.urlProtocolDidFinishLoading(self)
            }
            override func stopLoading() {}
        }

        RedirectStub.seenCookies.set([:])
        RedirectStub.seenRequests.set([])
        let cfgSession = URLSessionConfiguration.ephemeral
        cfgSession.protocolClasses = [RedirectStub.self]
        let session = URLSession(configuration: cfgSession)
        defer { session.invalidateAndCancel() }

        let api = try CloudDrives.make(.quark, sourceID: cfg.id, keychain: keys, session: session)
        let source = CloudDriveSource(id: cfg.id, api: api, session: session)
        let entries = try await source.list(path: "/")
        let video = try #require(entries.first { $0.name == "movie.mkv" })
        let playable = try await source.playable(for: video)
        // Third-party initial download host must NOT receive Cookie.
        #expect(playable.url.host == "thirdparty-cdn.example")
        #expect(playable.headers["Cookie"] == nil)
        #expect(playable.headers["Referer"] == "https://pan.quark.cn/")
        // Sidecar subtitle started on authorized dl-pc.quark.cn (with Cookie) and redirected cross-origin (without Cookie).
        #expect(playable.externalSubtitles.count == 1)
        let seen = RedirectStub.seenCookies.get()
        let requests = RedirectStub.seenRequests.get()
        #expect(requests.contains("dl-pc.quark.cn/sub.srt"))
        #expect(requests.contains("thirdparty-cdn.example/sub.srt"))
        #expect(seen["dl-pc.quark.cn/sub.srt"] == "__pus=cookie-value; __puus=puus-value")
        #expect(seen["thirdparty-cdn.example/sub.srt"] == nil)
    }

    @Test func quarkAndTianyiRequireIdentityAndValidateCookies() async throws {
        #expect(throws: (any Error).self) { _ = try CloudOAuth.cookieToken("") }
        #expect(throws: (any Error).self) { _ = try CloudOAuth.cookieToken("   \n  ") }
        #expect(throws: (any Error).self) { _ = try CloudOAuth.cookieToken("a=1\nb=2") }
        #expect(throws: (any Error).self) { _ = try CloudOAuth.cookieToken("a=1\r\nb=2") }
        #expect(throws: (any Error).self) { _ = try CloudOAuth.cookieToken("a=1\u{0007}") }
        #expect(throws: (any Error).self) { _ = try CloudOAuth.cookieToken("no-equals-sign") }
        #expect(throws: (any Error).self) { _ = try CloudOAuth.cookieToken("a=" + String(repeating: "x", count: 16_500)) }
        #expect(try CloudOAuth.cookieToken("sid=abc; uid=1").accessToken == "sid=abc; uid=1")

        let session = CloudStub.session { req in
            if req.url!.host == "drive-pc.quark.cn" {
                return (200, #"{"status":200,"code":0,"data":{}}"#)
            }
            return (200, #"{"res_code":0}"#)
        }
        defer { session.invalidateAndCancel() }

        let qAuth = auth(.quark, session: session)
        let qAPI = try CloudDrives.make(.quark, auth: qAuth, token: await qAuth.token, credential: qAuth.credential, session: session)
        await #expect(throws: MediaSourceError.self) { _ = try await qAPI.accountName() }

        let tAuth = auth(.tianyi189, session: session)
        let tAPI = try CloudDrives.make(.tianyi189, auth: tAuth, token: await tAuth.token, credential: tAuth.credential, session: session)
        await #expect(throws: MediaSourceError.self) { _ = try await tAPI.accountName() }
    }

    @Test func tianyiPaginationAndBatchDeletePolling() async throws {
        let pollCount = Locked(0)
        let session = CloudStub.session { req in
            let path = req.url!.path
            if path.hasSuffix("listFiles.action") {
                let page = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "pageNum" }?.value
                if page == "1" {
                    // Short page: 2 items returned even though pageSize=100, count=3 indicates 1 more item remains.
                    return (200, #"{"res_code":0,"fileListAO":{"count":3,"folderList":[],"fileList":[{"id":"1","name":"a.mkv","size":10},{"id":"2","name":"b.mkv","size":20}]}}"#)
                }
                return (200, #"{"res_code":0,"fileListAO":{"count":3,"folderList":[],"fileList":[{"id":"3","name":"c.mkv","size":30}]}}"#)
            }
            if path.hasSuffix("createBatchTask.action") {
                return (200, #"{"res_code":0,"taskId":"t-batch"}"#)
            }
            if path.hasSuffix("checkBatchTask.action") {
                let n = pollCount.update { $0 += 1; return $0 }
                if n == 1 { return (200, #"{"res_code":0,"taskStatus":1}"#) }
                return (200, #"{"res_code":0,"taskStatus":2,"failedCount":1}"#)
            }
            return (404, "{}")
        }
        defer { session.invalidateAndCancel() }

        let tAuth = auth(.tianyi189, session: session)
        let tAPI = try CloudDrives.make(.tianyi189, auth: tAuth, token: await tAuth.token, credential: tAuth.credential, session: session)
        let p1 = try await tAPI.list(folder: nil, marker: nil)
        #expect(p1.items.count == 2 && p1.next != nil)
        let p2 = try await tAPI.list(folder: nil, marker: p1.next)
        #expect(p2.items.count == 1 && p2.next == nil)

        await #expect(throws: MediaSourceError.self) {
            try await tAPI.delete(CloudItem(id: "1", name: "a.mkv", isFolder: false))
        }
        #expect(pollCount.get() == 2)
        #expect(Tianyi189API.deletePollDelaysMs.reduce(0, +) == 3000)
    }

    @Test func quarkExactWhitelistAndDownloadManagerRedirectHeaders() async throws {
        // Exact official download host allowlist rejects wildcard/parent domains.
        #expect(QuarkAPI.isAuthorizedDownloadHost("dl-pc.quark.cn"))
        #expect(QuarkAPI.isAuthorizedDownloadHost("dl.quark.cn"))
        #expect(QuarkAPI.isAuthorizedDownloadHost("drive-pc.quark.cn"))
        #expect(QuarkAPI.isAuthorizedDownloadHost("pan.quark.cn"))
        #expect(!QuarkAPI.isAuthorizedDownloadHost("quark.cn"))
        #expect(!QuarkAPI.isAuthorizedDownloadHost("evil.quark.cn"))
        #expect(!QuarkAPI.isAuthorizedDownloadHost("cdn.uc.cn"))
        #expect(!QuarkAPI.isAuthorizedDownloadHost("dl.ucweb.com"))

        // Exact HTTPS origin check: requires https, default port (nil or 443), no userinfo, and exact host allowlist.
        #expect(QuarkAPI.isAuthorizedDownloadOrigin(URL(string: "https://dl-pc.quark.cn/movie.mkv")!))
        #expect(QuarkAPI.isAuthorizedDownloadOrigin(URL(string: "https://dl-pc.quark.cn:443/movie.mkv")!))
        #expect(QuarkAPI.isAuthorizedDownloadOrigin(URL(string: "https://dl.quark.cn/movie.mkv")!))
        #expect(QuarkAPI.isAuthorizedDownloadOrigin(URL(string: "https://drive-pc.quark.cn/movie.mkv")!))
        #expect(QuarkAPI.isAuthorizedDownloadOrigin(URL(string: "https://pan.quark.cn/movie.mkv")!))
        #expect(!QuarkAPI.isAuthorizedDownloadOrigin(URL(string: "http://dl-pc.quark.cn/movie.mkv")!))
        #expect(!QuarkAPI.isAuthorizedDownloadOrigin(URL(string: "https://dl-pc.quark.cn:8443/movie.mkv")!))
        #expect(!QuarkAPI.isAuthorizedDownloadOrigin(URL(string: "https://dl-pc.quark.cn:80/movie.mkv")!))
        #expect(!QuarkAPI.isAuthorizedDownloadOrigin(URL(string: "https://evil.quark.cn/movie.mkv")!))
        #expect(!QuarkAPI.isAuthorizedDownloadOrigin(URL(string: "https://quark.cn/movie.mkv")!))
        #expect(!QuarkAPI.isAuthorizedDownloadOrigin(URL(string: "https://user:pass@dl-pc.quark.cn/movie.mkv")!))

        // Untrusted subdomain or non-default port under quark.cn must NOT receive Cookie from QuarkAPI.link.
        let untrustedSession = CloudStub.session { _ in
            (200, #"{"status":200,"code":0,"data":[{"download_url":"https://untrusted.quark.cn/movie.mkv"}]}"#)
        }
        defer { untrustedSession.invalidateAndCancel() }
        let qAuth = auth(.quark, session: untrustedSession, token: OAuthToken(accessToken: "sid=secret"))
        let qAPI = QuarkAPI(auth: qAuth, session: untrustedSession)
        let untrustedLink = try await qAPI.link(for: CloudItem(id: "f1", name: "movie.mkv", isFolder: false))
        #expect(untrustedLink.headers["Cookie"] == nil)

        let nonDefaultPortSession = CloudStub.session { _ in
            (200, #"{"status":200,"code":0,"data":[{"download_url":"https://dl-pc.quark.cn:8443/movie.mkv"}]}"#)
        }
        defer { nonDefaultPortSession.invalidateAndCancel() }
        let qPortAuth = auth(.quark, session: nonDefaultPortSession, token: OAuthToken(accessToken: "sid=secret"))
        let qPortAPI = QuarkAPI(auth: qPortAuth, session: nonDefaultPortSession)
        let nonDefaultPortLink = try await qPortAPI.link(for: CloudItem(id: "f1", name: "movie.mkv", isFolder: false))
        #expect(nonDefaultPortLink.headers["Cookie"] == nil)

        // DownloadManager: outbound request to authorized dl-pc.quark.cn sends Cookie,
        // cross-origin HTTPS redirect strips Cookie & Authorization, and HTTPS->HTTP downgrade is rejected.
        final class DownloadHeaderStub: URLProtocol, @unchecked Sendable {
            static let seenHeaders = Locked<[String: [String: String]]>([:])
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                let url = request.url!
                let key = "\(url.scheme ?? "")://\(url.host ?? "")\(url.path)"
                Self.seenHeaders.update { $0[key] = request.allHTTPHeaderFields ?? [:] }
                if url.host == "dl-pc.quark.cn", url.path == "/movie.mkv" {
                    let next = URL(string: "https://cdn-other.example/movie.mkv")!
                    let resp = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": next.absoluteString])!
                    client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: next), redirectResponse: resp)
                    return
                }
                if url.host == "cdn-other.example", url.path == "/movie.mkv" {
                    let body = Data("video-bytes".utf8)
                    let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Length": "\(body.count)"])!
                    client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                    client?.urlProtocol(self, didLoad: body)
                    client?.urlProtocolDidFinishLoading(self)
                    return
                }
                if url.host == "dl-pc.quark.cn", url.path == "/downgrade.mkv" {
                    let next = URL(string: "http://cdn-other.example/downgrade.mkv")!
                    let resp = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": next.absoluteString])!
                    client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: next), redirectResponse: resp)
                    return
                }
                let resp = HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!
                client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                client?.urlProtocolDidFinishLoading(self)
            }
            override func stopLoading() {}
        }

        DownloadHeaderStub.seenHeaders.set([:])
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ff-dl-headers-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let dlCfg = URLSessionConfiguration.ephemeral
        dlCfg.protocolClasses = [DownloadHeaderStub.self]
        let manager = DownloadManager(directory: dir, configuration: dlCfg)

        var playable1 = PlayableItem(
            url: URL(string: "https://dl-pc.quark.cn/movie.mkv")!,
            headers: ["Cookie": "sid=secret", "Authorization": "Bearer secret", "Referer": "https://pan.quark.cn/"],
            title: "movie.mkv"
        )
        playable1.allowsCrossOriginRedirects = true
        let id1 = await manager.enqueue(playable1, fileName: "movie.mkv")
        let deadline1 = Date().addingTimeInterval(5)
        while Date() < deadline1 {
            let item = await manager.item(id: id1)
            if item?.state.isFinished == true { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let doneItem = try #require(await manager.item(id: id1))
        guard case .completed = doneItem.state else {
            Issue.record("Expected download to complete, got \(String(describing: doneItem.state))")
            return
        }
        let recorded = DownloadHeaderStub.seenHeaders.get()
        #expect(recorded["https://dl-pc.quark.cn/movie.mkv"]?["Cookie"] == "sid=secret")
        #expect(recorded["https://cdn-other.example/movie.mkv"]?["Cookie"] == nil)
        #expect(recorded["https://cdn-other.example/movie.mkv"]?["Authorization"] == nil)

        // HTTPS -> HTTP downgrade redirect must be blocked.
        var playable2 = PlayableItem(
            url: URL(string: "https://dl-pc.quark.cn/downgrade.mkv")!,
            headers: ["Cookie": "sid=secret"],
            title: "downgrade.mkv"
        )
        playable2.allowsCrossOriginRedirects = true
        let id2 = await manager.enqueue(playable2, fileName: "downgrade.mkv")
        let deadline2 = Date().addingTimeInterval(5)
        while Date() < deadline2 {
            let item = await manager.item(id: id2)
            if item?.state.isFinished == true { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let recordedAfter = DownloadHeaderStub.seenHeaders.get()
        #expect(recordedAfter["http://cdn-other.example/downgrade.mkv"] == nil)
        await manager.cancel(id: id2)
    }

    @Test func tianyiStrictListDeleteAndCookieExpiryMapping() async throws {
        // 1) Missing folderList/fileList rejected.
        let missingSublistSession = CloudStub.session { _ in
            (200, #"{"res_code":0,"fileListAO":{"count":0}}"#)
        }
        let t1 = Tianyi189API(auth: auth(.tianyi189, session: missingSublistSession), session: missingSublistSession)
        await #expect(throws: MediaSourceError.self) { _ = try await t1.list(folder: nil, marker: nil) }
        missingSublistSession.invalidateAndCancel()

        // 2) Malformed row rejected instead of silently dropped.
        let badRowSession = CloudStub.session { _ in
            (200, #"{"res_code":0,"fileListAO":{"count":1,"folderList":[],"fileList":[{"id":"1"}]}}"#)
        }
        let t2 = Tianyi189API(auth: auth(.tianyi189, session: badRowSession), session: badRowSession)
        await #expect(throws: MediaSourceError.self) { _ = try await t2.list(folder: nil, marker: nil) }
        badRowSession.invalidateAndCancel()

        // 3) Empty page before total throws decoding error instead of stopping early.
        let emptyBeforeTotalSession = CloudStub.session { _ in
            (200, #"{"res_code":0,"fileListAO":{"count":10,"folderList":[],"fileList":[]}}"#)
        }
        let t3 = Tianyi189API(auth: auth(.tianyi189, session: emptyBeforeTotalSession), session: emptyBeforeTotalSession)
        await #expect(throws: MediaSourceError.self) { _ = try await t3.list(folder: nil, marker: nil) }
        emptyBeforeTotalSession.invalidateAndCancel()

        // 4) checkBatchTask missing taskStatus or missing failedCount on completion rejected.
        let missingStatusSession = CloudStub.session { req in
            if req.url!.path.hasSuffix("createBatchTask.action") { return (200, #"{"res_code":0,"taskId":"t1"}"#) }
            return (200, #"{"res_code":0}"#)
        }
        let t4 = Tianyi189API(auth: auth(.tianyi189, session: missingStatusSession), session: missingStatusSession)
        await #expect(throws: MediaSourceError.self) { try await t4.delete(CloudItem(id: "1", name: "a.mkv", isFolder: false)) }
        missingStatusSession.invalidateAndCancel()

        let missingFailedCountSession = CloudStub.session { req in
            if req.url!.path.hasSuffix("createBatchTask.action") { return (200, #"{"res_code":0,"taskId":"t1"}"#) }
            return (200, #"{"res_code":0,"taskStatus":4}"#)
        }
        let t5 = Tianyi189API(auth: auth(.tianyi189, session: missingFailedCountSession), session: missingFailedCountSession)
        await #expect(throws: MediaSourceError.self) { try await t5.delete(CloudItem(id: "1", name: "a.mkv", isFolder: false)) }
        missingFailedCountSession.invalidateAndCancel()

        // 5) Cookie expiration errors map directly to MediaSourceError.authenticationFailed.
        let expiredSession = CloudStub.session { _ in
            (200, #"{"errorCode":"InvalidSessionKey","errorMsg":"session expired"}"#)
        }
        let t6 = Tianyi189API(auth: auth(.tianyi189, session: expiredSession), session: expiredSession)
        do {
            _ = try await t6.list(folder: nil, marker: nil)
            Issue.record("Expected authenticationFailed")
        } catch MediaSourceError.authenticationFailed {
            // expected
        }
        expiredSession.invalidateAndCancel()

        let quarkExpiredSession = CloudStub.session { _ in
            (200, #"{"status":200,"code":31001,"message":"require login"}"#)
        }
        let q6 = QuarkAPI(auth: auth(.quark, session: quarkExpiredSession), session: quarkExpiredSession)
        do {
            _ = try await q6.list(folder: nil, marker: nil)
            Issue.record("Expected authenticationFailed")
        } catch MediaSourceError.authenticationFailed {
            // expected
        }
        quarkExpiredSession.invalidateAndCancel()

        // 6) Missing count with non-empty short page does NOT treat it as last page; continues until empty page.
        let missingCountSession = CloudStub.session { req in
            let page = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "pageNum" }?.value
            if page == "1" {
                return (200, #"{"res_code":0,"fileListAO":{"folderList":[],"fileList":[{"id":"1","name":"a.mkv","size":10},{"id":"2","name":"b.mkv","size":20}]}}"#)
            }
            if page == "2" {
                return (200, #"{"res_code":0,"fileListAO":{"folderList":[],"fileList":[{"id":"3","name":"c.mkv","size":30}]}}"#)
            }
            return (200, #"{"res_code":0,"fileListAO":{"folderList":[],"fileList":[]}}"#)
        }
        let t7 = Tianyi189API(auth: auth(.tianyi189, session: missingCountSession), session: missingCountSession)
        let mc1 = try await t7.list(folder: nil, marker: nil)
        #expect(mc1.items.count == 2 && mc1.next != nil)
        let mc2 = try await t7.list(folder: nil, marker: mc1.next)
        #expect(mc2.items.count == 1 && mc2.next != nil)
        let mc3 = try await t7.list(folder: nil, marker: mc2.next)
        #expect(mc3.items.isEmpty && mc3.next == nil)
        missingCountSession.invalidateAndCancel()

        // 7) Invalid negative count throws decoding error.
        let invalidCountSession = CloudStub.session { _ in
            (200, #"{"res_code":0,"fileListAO":{"count":-1,"folderList":[],"fileList":[]}}"#)
        }
        let t8 = Tianyi189API(auth: auth(.tianyi189, session: invalidCountSession), session: invalidCountSession)
        await #expect(throws: MediaSourceError.self) { _ = try await t8.list(folder: nil, marker: nil) }
        invalidCountSession.invalidateAndCancel()
    }

    @Test func quarkStrictHostCanonicalizationAndMinimalDownloadCookie() async throws {
        // Trailing/leading dots and whitespace in host are strictly rejected (no dot trimming).
        #expect(!QuarkAPI.isAuthorizedDownloadHost("dl-pc.quark.cn."))
        #expect(!QuarkAPI.isAuthorizedDownloadHost(".dl-pc.quark.cn"))
        #expect(!QuarkAPI.isAuthorizedDownloadHost(" dl-pc.quark.cn"))
        #expect(!QuarkAPI.isAuthorizedDownloadHost("dl-pc.quark.cn "))
        #expect(!QuarkAPI.isAuthorizedDownloadOrigin(URL(string: "https://dl-pc.quark.cn./movie.mkv")!))
        #expect(!QuarkAPI.isAuthorizedDownloadOrigin(URL(string: "https://.dl-pc.quark.cn/movie.mkv")!))

        // Full cookie: extracts only essential Quark auth keys and drops tracking/unrelated keys.
        let fullRaw = "_ga=GA1.2.1; __pus=pus1; cna=track1; __puus=puus2; __kps=kps3; isg=track2; __kp=kp4; __uid=uid5; b-user-id=b6; tfstk=track3"
        #expect(QuarkAPI.minimalDownloadCookie(from: fullRaw) == "__pus=pus1; __puus=puus2; __kps=kps3; __kp=kp4; __uid=uid5; b-user-id=b6")

        // Partial user-entered cookie (1-2 whitelisted keys + tracking keys): keeps only whitelisted keys.
        let partialRaw = "tracker=xyz; __pus=only-pus; __puus=only-puus; other=abc"
        #expect(QuarkAPI.minimalDownloadCookie(from: partialRaw) == "__pus=only-pus; __puus=only-puus")

        // No known Quark auth keys at all: returns empty string and omits Cookie header on download link.
        #expect(QuarkAPI.minimalDownloadCookie(from: "_ga=123; sid=unknown; tracker=abc") == "")
        #expect(QuarkAPI.minimalDownloadCookie(from: "access") == "")

        let dlSession = CloudStub.session { _ in
            (200, #"{"status":200,"code":0,"data":[{"download_url":"https://dl-pc.quark.cn/movie.mkv"}]}"#)
        }
        defer { dlSession.invalidateAndCancel() }
        let noAuthKeyAuth = auth(.quark, session: dlSession, token: OAuthToken(accessToken: "_ga=123; sid=unknown"))
        let noAuthKeyAPI = QuarkAPI(auth: noAuthKeyAuth, session: dlSession)
        let noCookieLink = try await noAuthKeyAPI.link(for: CloudItem(id: "f1", name: "movie.mkv", isFolder: false))
        #expect(noCookieLink.headers["Cookie"] == nil)

        let trailingDotSession = CloudStub.session { _ in
            (200, #"{"status":200,"code":0,"data":[{"download_url":"https://dl-pc.quark.cn./movie.mkv"}]}"#)
        }
        defer { trailingDotSession.invalidateAndCancel() }
        let dotAuth = auth(.quark, session: trailingDotSession, token: OAuthToken(accessToken: "__pus=pus1"))
        let dotAPI = QuarkAPI(auth: dotAuth, session: trailingDotSession)
        let dotLink = try await dotAPI.link(for: CloudItem(id: "f1", name: "movie.mkv", isFolder: false))
        #expect(dotLink.headers["Cookie"] == nil)
    }

    @Test func cloudJSONRejectsCFBooleanAndFractionalDecimalsAndTianyiDeduplicatesUniqueIDs() async throws {
        // CFBoolean & fractional decimals must be rejected by CloudJSON.number / CloudJSON.integer.
        let jsonObj = try #require(JSONSerialization.jsonObject(with: Data(#"{"boolTrue":true,"boolFalse":false,"frac":1.5,"negFrac":-2.3,"exactInt":42,"strInt":"99","strFrac":"1.5","strBool":"true"}"#.utf8)) as? [String: Any])
        #expect(CloudJSON.number(jsonObj["boolTrue"]) == nil)
        #expect(CloudJSON.number(jsonObj["boolFalse"]) == nil)
        #expect(CloudJSON.integer(jsonObj["boolTrue"]) == nil)
        #expect(CloudJSON.integer(jsonObj["boolFalse"]) == nil)
        #expect(CloudJSON.number(jsonObj["frac"]) == nil)
        #expect(CloudJSON.number(jsonObj["negFrac"]) == nil)
        #expect(CloudJSON.integer(jsonObj["frac"]) == nil)
        #expect(CloudJSON.number(jsonObj["exactInt"]) == 42)
        #expect(CloudJSON.integer(jsonObj["exactInt"]) == 42)
        #expect(CloudJSON.number(jsonObj["strInt"]) == 99)
        #expect(CloudJSON.number(jsonObj["strFrac"]) == nil)
        #expect(CloudJSON.number(jsonObj["strBool"]) == nil)

        // Tianyi rejects boolean or fractional count in listFiles.action.
        let boolCountSession = CloudStub.session { _ in
            (200, #"{"res_code":0,"fileListAO":{"count":true,"folderList":[],"fileList":[]}}"#)
        }
        let tBool = Tianyi189API(auth: auth(.tianyi189, session: boolCountSession), session: boolCountSession)
        await #expect(throws: MediaSourceError.self) { _ = try await tBool.list(folder: nil, marker: nil) }
        boolCountSession.invalidateAndCancel()

        let fracCountSession = CloudStub.session { _ in
            (200, #"{"res_code":0,"fileListAO":{"count":2.5,"folderList":[],"fileList":[{"id":"1","name":"a.mkv","size":10},{"id":"2","name":"b.mkv","size":20}]}}"#)
        }
        let tFrac = Tianyi189API(auth: auth(.tianyi189, session: fracCountSession), session: fracCountSession)
        await #expect(throws: MediaSourceError.self) { _ = try await tFrac.list(folder: nil, marker: nil) }
        fracCountSession.invalidateAndCancel()

        // Tianyi list() accumulates by unique ID across pages: overlapping page 2 must not terminate early.
        let overlapSession = CloudStub.session { req in
            let page = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "pageNum" }?.value
            switch page {
            case "1":
                return (200, #"{"res_code":0,"fileListAO":{"count":4,"folderList":[],"fileList":[{"id":"1","name":"a.mkv","size":10},{"id":"2","name":"b.mkv","size":20}]}}"#)
            case "2":
                // Repeats id=2 alongside new id=3 -> only 3 unique items so far (< 4), must continue!
                return (200, #"{"res_code":0,"fileListAO":{"count":4,"folderList":[],"fileList":[{"id":"2","name":"b.mkv","size":20},{"id":"3","name":"c.mkv","size":30}]}}"#)
            default:
                return (200, #"{"res_code":0,"fileListAO":{"count":4,"folderList":[],"fileList":[{"id":"4","name":"d.mkv","size":40}]}}"#)
            }
        }
        let tOverlap = Tianyi189API(auth: auth(.tianyi189, session: overlapSession), session: overlapSession)
        let op1 = try await tOverlap.list(folder: nil, marker: nil)
        #expect(op1.items.map(\.id) == ["1", "2"] && op1.next != nil)
        let op2 = try await tOverlap.list(folder: nil, marker: op1.next)
        #expect(op2.items.map(\.id) == ["3"] && op2.next != nil)
        let op3 = try await tOverlap.list(folder: nil, marker: op2.next)
        #expect(op3.items.map(\.id) == ["4"] && op3.next == nil)
        overlapSession.invalidateAndCancel()

        // Pure duplicate page before total throws instead of silently stopping or looping.
        let stuckDupSession = CloudStub.session { _ in
            (200, #"{"res_code":0,"fileListAO":{"count":4,"folderList":[],"fileList":[{"id":"1","name":"a.mkv","size":10},{"id":"2","name":"b.mkv","size":20}]}}"#)
        }
        let tStuck = Tianyi189API(auth: auth(.tianyi189, session: stuckDupSession), session: stuckDupSession)
        let sp1 = try await tStuck.list(folder: nil, marker: nil)
        #expect(sp1.next != nil)
        await #expect(throws: MediaSourceError.self) { _ = try await tStuck.list(folder: nil, marker: sp1.next) }
        stuckDupSession.invalidateAndCancel()
    }

    @Test func cloudDriveSourceRetainsFolderAndFileSharingSameID() async throws {
        let api = TestDrive { folder, _ in
            if folder == nil {
                return CloudPage(items: [
                    CloudItem(id: "42", name: "Archive", isFolder: true),
                    CloudItem(id: "42", name: "Archive.mkv", isFolder: false, size: 1234),
                    // Duplicate file with same id should still be deduplicated.
                    CloudItem(id: "42", name: "Archive.mkv", isFolder: false, size: 1234),
                    // Duplicate folder with same id should still be deduplicated.
                    CloudItem(id: "42", name: "Archive", isFolder: true),
                ], next: nil)
            }
            return CloudPage(items: [
                CloudItem(id: "99", name: "inside.mkv", isFolder: false, size: 567),
            ], next: nil)
        }
        let source = CloudDriveSource(id: UUID(), api: api)
        let entries = try await source.list(path: "/")
        #expect(entries.count == 2)
        let folder = try #require(entries.first { $0.isDirectory })
        let file = try #require(entries.first { !$0.isDirectory })
        #expect(folder.name == "Archive")
        #expect(file.name == "Archive.mkv")
        #expect(folder.identity != file.identity)
        #expect(folder.identity?.hasSuffix(":d:42") == true)
        #expect(file.identity?.hasSuffix(":f:42") == true)

        // Both the folder and the file remain navigable / playable.
        let nested = try await source.list(path: folder.path)
        #expect(nested.map(\.name) == ["inside.mkv"])
        let playable = try await source.playable(for: file)
        #expect(playable.url.lastPathComponent == "42")
    }
}
