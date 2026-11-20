import Foundation

/// Graph drive-qualified identities support owned drives and explicitly chosen shared folders.
/// sharedWithMe is intentionally unused: Microsoft has deprecated that discovery endpoint.
struct OneDriveAPI: CloudDriveAPI {
    let provider = CloudProvider.oneDrive
    let http: CloudHTTP
    let auth: OAuthSession
    static let graph = "https://graph.microsoft.com/v1.0"
    static let base = graph + "/me/drive"
    static let drivesID = "onedrive:drives", sharedID = "onedrive:shared"
    private typealias J = CloudJSON
    init(auth: OAuthSession, session: URLSession = CloudNetworking.session) {
        self.auth = auth; http = CloudHTTP(session: session, auth: auth)
    }

    private func nextURL(_ marker: String) throws -> URL {
        guard let next = URL(string: marker), next.scheme == "https", next.host == "graph.microsoft.com",
              next.port == nil || next.port == 443, next.user == nil, next.password == nil,
              next.path.hasPrefix("/v1.0/") else { throw MediaSourceError.decoding("OneDrive continuation URL") }
        return next
    }

    private func driveBase(_ item: CloudItem?) -> String {
        if let id = item?.extra["driveID"] { return Self.graph + "/drives/" + URL.encodePathComponent(id) }
        return Self.base
    }
    private func itemURL(_ item: CloudItem) -> URL {
        URL(string: driveBase(item) + "/items/" + URL.encodePathComponent(item.id))!
    }

    func list(folder: CloudItem?, marker: String?) async throws -> CloudPage {
        if folder?.id == Self.sharedID { return CloudPage(items: try await sharedRoots(), next: nil) }
        let drives = folder?.id == Self.drivesID
        let json: [String: Any]
        if let marker { json = try await http.json("GET", nextURL(marker)) }
        else if drives {
            json = try await http.json("GET", URL(string: Self.graph + "/me/drives")!, query: ["$top": "200", "$select": "id,name,driveType"])
        } else {
            let path: String
            if let folder, folder.extra["driveRoot"] != "1" { path = itemURL(folder).absoluteString + "/children" }
            else { path = driveBase(folder) + "/root/children" }
            json = try await http.json("GET", URL(string: path)!, query: ["$top": "200", "$select": "id,name,size,folder,file,remoteItem,parentReference,lastModifiedDateTime"])
        }
        guard let raw = json["value"] as? [[String: Any]] else { throw MediaSourceError.decoding("OneDrive value missing") }
        var items: [CloudItem] = []
        for entry in raw {
            if drives {
                guard let id = J.string(entry["id"]), let name = J.string(entry["name"]) else { throw MediaSourceError.decoding("OneDrive drive identity") }
                items.append(CloudItem(id: "root", name: name, isFolder: true, extra: ["driveID": id, "driveRoot": "1", "virtualRoot": "1"]))
            } else if let item = try parse(entry, drive: folder?.extra["driveID"]) { items.append(item) }
        }
        // A virtual entry survives only if its corresponding endpoint succeeds on navigation. A failed
        // subfolder is unavailable, so the scanner preserves its previously indexed files.
        if folder == nil, marker == nil {
            items.append(CloudItem(id: Self.drivesID, name: "其他驱动器", isFolder: true, extra: ["virtualRoot": "1"]))
            if try await !sharedRoots().isEmpty {
                items.append(CloudItem(id: Self.sharedID, name: "已添加的共享文件夹", isFolder: true, extra: ["virtualRoot": "1"]))
            }
        }
        return CloudPage(items: items, next: J.string(json["@odata.nextLink"]))
    }

    private func parse(_ wrapper: [String: Any], drive: String? = nil) throws -> CloudItem? {
        let remote = J.dict(wrapper["remoteItem"])
        let entry = remote.isEmpty ? wrapper : remote
        guard let id = J.string(entry["id"]), let name = J.string(wrapper["name"]) ?? J.string(entry["name"]) else {
            throw MediaSourceError.decoding("OneDrive item identity")
        }
        let isFolder = entry["folder"] != nil
        guard isFolder || entry["file"] != nil else { return nil }
        var extra: [String: String] = [:]
        if let drive = J.string(J.dict(entry["parentReference"])["driveId"]) ?? drive { extra["driveID"] = drive }
        if !remote.isEmpty, let shortcut = J.string(wrapper["id"]) {
            extra["shortcutID"] = shortcut
            if let drive = J.string(J.dict(wrapper["parentReference"])["driveId"]) ?? drive { extra["shortcutDriveID"] = drive }
        }
        return CloudItem(id: id, name: name, isFolder: isFolder, size: J.number(entry["size"]),
                         modified: J.date(entry["lastModifiedDateTime"]), extra: extra)
    }

    func sharedRoots() async throws -> [CloudItem] {
        guard let saved = await auth.extra["oneDriveSharedRoots"] else { return [] }
        return try JSONDecoder().decode([CloudItem].self, from: Data(saved.utf8)).map {
            var root = $0; root.extra["virtualRoot"] = "1"; return root
        }
    }

    func addSharedFolder(_ link: URL) async throws -> CloudItem {
        guard link.scheme == "https", let host = link.host?.lowercased(),
              host == "1drv.ms" || host == "onedrive.live.com" || host.hasSuffix(".sharepoint.com"),
              link.user == nil, link.password == nil else { throw MediaSourceError.invalidConfiguration("请粘贴 OneDrive / SharePoint 的 HTTPS 共享链接") }
        let token = "u!" + Data(link.absoluteString.utf8).base64URL
        let json = try await http.json("GET", URL(string: Self.graph + "/shares/" + token + "/driveItem")!)
        guard var item = try parse(json), item.isFolder, item.extra["driveID"] != nil else {
            throw MediaSourceError.invalidConfiguration("链接需要指向你有权访问的共享文件夹")
        }
        item.extra["virtualRoot"] = "1"
        var roots = try await sharedRoots()
        roots.removeAll { $0.id == item.id && $0.extra["driveID"] == item.extra["driveID"] }
        guard roots.count < 64 else { throw MediaSourceError.unsupported("共享文件夹数量超过 64 个") }
        roots.append(item)
        try await auth.persistExtra("oneDriveSharedRoots", String(decoding: JSONEncoder().encode(roots), as: UTF8.self))
        return item
    }

    func removeSharedFolder(_ item: CloudItem) async throws {
        let roots = try await sharedRoots().filter { $0.id != item.id || $0.extra["driveID"] != item.extra["driveID"] }
        try await auth.persistExtra("oneDriveSharedRoots", roots.isEmpty ? nil : String(decoding: JSONEncoder().encode(roots), as: UTF8.self))
    }

    func link(for file: CloudItem) async throws -> ResolvedLink {
        let json = try await http.json("GET", itemURL(file), query: ["$select": "id,@microsoft.graph.downloadUrl"])
        guard let link = J.string(json["@microsoft.graph.downloadUrl"]).flatMap(J.downloadURL) else { throw MediaSourceError.decoding("OneDrive downloadUrl") }
        return ResolvedLink(url: link, expires: Date().addingTimeInterval(50 * 60))
    }
    func accountName() async throws -> String {
        J.string(try await http.json("GET", URL(string: Self.graph + "/me")!)["displayName"]) ?? "OneDrive"
    }
    var supportsFileOperations: Bool { true }
    var deletionIsPermanent: Bool { false }
    private func managedItem(_ item: CloudItem) -> CloudItem {
        guard let shortcut = item.extra["shortcutID"] else { return item }
        var wrapper = item; wrapper.id = shortcut; wrapper.extra["driveID"] = item.extra["shortcutDriveID"]
        return wrapper
    }
    func rename(_ item: CloudItem, in folder: CloudItem?, to name: String) async throws {
        _ = try await http.json("PATCH", itemURL(managedItem(item)), body: .json(["name": name]))
    }
    func delete(_ item: CloudItem) async throws { _ = try await http.send("DELETE", itemURL(managedItem(item))) }
}

public extension CloudDrives {
    /// Shared-link capabilities and node information are persisted in the source's Keychain token,
    /// never in sources.json. The caller reloads the source after this succeeds.
    static func addOneDriveSharedFolder(_ link: URL, sourceID: UUID, keychain: KeychainStore) async throws -> String {
        let api = try make(.oneDrive, sourceID: sourceID, keychain: keychain)
        guard let drive = api as? OneDriveAPI else { throw MediaSourceError.unsupported("OneDrive") }
        return try await drive.addSharedFolder(link).name
    }

    static func oneDriveSharedFolders(sourceID: UUID, keychain: KeychainStore) async throws -> [CloudItem] {
        guard let drive = try make(.oneDrive, sourceID: sourceID, keychain: keychain) as? OneDriveAPI else { throw MediaSourceError.unsupported("OneDrive") }
        return try await drive.sharedRoots()
    }

    /// Removes only this app's pin; it never sends a delete request to the shared folder's owner.
    static func removeOneDriveSharedFolder(_ item: CloudItem, sourceID: UUID, keychain: KeychainStore) async throws {
        guard let drive = try make(.oneDrive, sourceID: sourceID, keychain: keychain) as? OneDriveAPI else { throw MediaSourceError.unsupported("OneDrive") }
        try await drive.removeSharedFolder(item)
    }
}
