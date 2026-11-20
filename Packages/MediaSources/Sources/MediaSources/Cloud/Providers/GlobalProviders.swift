import Foundation

private func url(_ s: String) -> URL { URL(string: s)! }
private typealias J = CloudJSON

// MARK: - Dropbox (list_folder / get_temporary_link)

struct DropboxAPI: CloudDriveAPI {
    let provider = CloudProvider.dropbox
    let http: CloudHTTP
    let auth: OAuthSession
    init(auth: OAuthSession, session: URLSession = CloudNetworking.session) { self.auth = auth; http = CloudHTTP(session: session, auth: auth) }

    private func account() async throws -> [String: Any] {
        let json = try await http.json("POST", url("https://api.dropboxapi.com/2/users/get_current_account"), body: .raw(Data("null".utf8), "application/json"))
        let info = J.dict(json["root_info"])
        guard let root = J.string(info["root_namespace_id"]) else { throw MediaSourceError.decoding("Dropbox account root missing") }
        let home = J.string(info["home_namespace_id"])
        let team = J.string(info[".tag"]) == "team" || (home != nil && home != root)
        // Personal/App-Folder grants keep the API's default root. A Path-Root override is needed
        // for team spaces, and can be outside an App-Folder token's authorized namespace.
        await auth.setExtra("dropboxRoot", team ? root : nil)
        await auth.setExtra("dropboxNamespaceLoaded", "1")
        return json
    }

    /// User tokens can see their team space through the account's root namespace. A team migration
    /// changes that namespace; retry its documented invalid_root response once with the new root.
    private func scoped(_ endpoint: String, body: CloudHTTP.Body) async throws -> [String: Any] {
        if await auth.extra["dropboxNamespaceLoaded"] == nil { _ = try await account() }
        for attempt in 0...1 {
            var headers: [String: String] = [:]
            if let root = await auth.extra["dropboxRoot"] {
                let value = try JSONSerialization.data(withJSONObject: [".tag": "root", "root": root])
                headers["Dropbox-API-Path-Root"] = String(decoding: value, as: UTF8.self)
            }
            let data = try await http.send("POST", url("https://api.dropboxapi.com/2/\(endpoint)"), body: body,
                                           headers: headers, accepting: [409, 422])
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw MediaSourceError.decoding("Dropbox response") }
            let error = J.dict(json["error"])
            if json["error"] != nil {
                if attempt == 0, J.string(error[".tag"]) == "invalid_root",
                   let root = J.string(J.dict(error["invalid_root"])["root_namespace_id"]) {
                    await auth.setExtra("dropboxRoot", root); continue
                }
                throw MediaSourceError.unsupported("Dropbox 文件访问失败，请重新检测连接或检查应用权限")
            }
            return json
        }
        throw MediaSourceError.authenticationFailed
    }

    func list(folder: CloudItem?, marker: String?) async throws -> CloudPage {
        let json = marker == nil
            ? try await scoped("files/list_folder",
                                  body: .json(["path": folder?.id ?? "", "limit": 2000, "include_non_downloadable_files": false]))
            : try await scoped("files/list_folder/continue", body: .json(["cursor": marker!]))
        guard json["entries"] is [[String: Any]] else { throw MediaSourceError.decoding("cloud entries missing") }
        let items = J.dicts(json["entries"]).compactMap { e -> CloudItem? in
            let tag = e[".tag"] as? String
            guard tag == "file" || tag == "folder", let id = e["id"] as? String, let name = e["name"] as? String else { return nil }
            return CloudItem(id: id, name: name, isFolder: tag == "folder", size: J.number(e["size"]), modified: J.date(e["server_modified"]),
                             extra: ["path": J.string(e["path_display"]) ?? ""])
        }
        return CloudPage(items: items, next: J.bool(json["has_more"]) == true ? J.string(json["cursor"]) : nil)
    }

    func link(for file: CloudItem) async throws -> ResolvedLink {
        let json = try await scoped("files/get_temporary_link", body: .json(["path": file.id]))
        guard let link = J.string(json["link"]).flatMap(J.downloadURL) else { throw MediaSourceError.decoding("Dropbox link") }
        return ResolvedLink(url: link, expires: Date().addingTimeInterval(3.5 * 3600))   // valid for 4 hours
    }

    func accountName() async throws -> String {
        let json = try await account()
        return J.string(J.dict(json["name"])["display_name"]) ?? "Dropbox"
    }

    var supportsFileOperations: Bool { true }
    var deletionIsPermanent: Bool { false }   // restorable from Dropbox's deleted files
    func rename(_ item: CloudItem, in folder: CloudItem?, to name: String) async throws {
        let parent = ((item.extra["path"] ?? "") as NSString).deletingLastPathComponent
        _ = try await scoped("files/move_v2",
                                body: .json(["from_path": item.id, "to_path": (parent == "/" ? "" : parent) + "/" + name]))
    }
    func delete(_ item: CloudItem) async throws {
        _ = try await scoped("files/delete_v2", body: .json(["path": item.id]))
    }
}

// MARK: - Google Drive (REST v3, shared drives)

struct GoogleDriveAPI: CloudDriveAPI {
    let provider = CloudProvider.googleDrive
    let http: CloudHTTP
    let auth: OAuthSession
    static let sharedDrivesID = "drives:"
    static let folderMime = "application/vnd.google-apps.folder"
    init(auth: OAuthSession, session: URLSession = CloudNetworking.session) { self.auth = auth; http = CloudHTTP(session: session, auth: auth) }

    func list(folder: CloudItem?, marker: String?) async throws -> CloudPage {
        if folder?.id == Self.sharedDrivesID {
            var q = ["pageSize": "100"]; if let marker { q["pageToken"] = marker }
            let json = try await http.json("GET", url("https://www.googleapis.com/drive/v3/drives"), query: q)
            guard json["drives"] is [[String: Any]] else { throw MediaSourceError.decoding("Google drives missing") }
            let items = J.dicts(json["drives"]).compactMap { d -> CloudItem? in
                guard let id = J.string(d["id"]), let name = J.string(d["name"]) else { return nil }
                return CloudItem(id: id, name: name, isFolder: true, extra: ["driveId": id, "virtualRoot": "1"])
            }
            return CloudPage(items: items, next: J.string(json["nextPageToken"]))
        }
        let parent = folder?.id ?? "root"
        var q = ["q": "'\(parent.replacingOccurrences(of: "'", with: "\\'"))' in parents and trashed=false",
                 "fields": "nextPageToken,files(id,name,mimeType,size,modifiedTime,shortcutDetails)", "pageSize": "1000",
                 "supportsAllDrives": "true", "includeItemsFromAllDrives": "true", "orderBy": "folder,name"]
        if let drive = folder?.extra["driveId"] { q["corpora"] = "drive"; q["driveId"] = drive }
        if let marker { q["pageToken"] = marker }
        let json = try await http.json("GET", url("https://www.googleapis.com/drive/v3/files"), query: q)
        guard json["files"] is [[String: Any]] else { throw MediaSourceError.decoding("Google files missing") }
        var items = J.dicts(json["files"]).compactMap { f -> CloudItem? in
            guard var id = J.string(f["id"]), let name = J.string(f["name"]), var mime = J.string(f["mimeType"]) else { return nil }
            var extra: [String: String] = [:]
            if mime == "application/vnd.google-apps.shortcut" {
                let s = J.dict(f["shortcutDetails"])
                guard let target = J.string(s["targetId"]), let targetMime = J.string(s["targetMimeType"]) else { return nil }
                extra["shortcutID"] = id
                id = target; mime = targetMime
            }
            let isFolder = mime == Self.folderMime
            // Docs/Sheets etc. have no binary content.
            if !isFolder, mime.hasPrefix("application/vnd.google-apps.") { return nil }
            if let d = folder?.extra["driveId"] { extra["driveId"] = d }
            return CloudItem(id: id, name: name, isFolder: isFolder, size: J.number(f["size"]), modified: J.date(f["modifiedTime"]), extra: extra)
        }
        if folder == nil, marker == nil { items.append(CloudItem(id: Self.sharedDrivesID, name: "共享云端硬盘", isFolder: true, extra: ["virtualRoot": "1"])) }
        return CloudPage(items: items, next: J.string(json["nextPageToken"]))
    }

    /// Range requests go straight to the API with a Bearer header; expiry tracks the access token.
    func link(for file: CloudItem) async throws -> ResolvedLink {
        let token = try await auth.accessToken()
        let expires = await auth.token.expiresAt
        return ResolvedLink(url: url("https://www.googleapis.com/drive/v3/files/\(file.id)?alt=media&supportsAllDrives=true"),
                            headers: ["Authorization": "Bearer \(token)"], expires: expires)
    }

    func accountName() async throws -> String {
        let json = try await http.json("GET", url("https://www.googleapis.com/drive/v3/about"), query: ["fields": "user"])
        return J.string(J.dict(json["user"])["displayName"]) ?? "Google Drive"
    }

    func refreshLink(for file: CloudItem) async throws -> ResolvedLink {
        try await auth.refresh()
        return try await link(for: file)
    }

    var supportsFileOperations: Bool { true }
    var deletionIsPermanent: Bool { false }   // moved to the trash
    func rename(_ item: CloudItem, in folder: CloudItem?, to name: String) async throws {
        _ = try await http.json("PATCH", url("https://www.googleapis.com/drive/v3/files/\(item.extra["shortcutID"] ?? item.id)"), query: ["supportsAllDrives": "true"], body: .json(["name": name]))
    }
    func delete(_ item: CloudItem) async throws {
        _ = try await http.json("PATCH", url("https://www.googleapis.com/drive/v3/files/\(item.extra["shortcutID"] ?? item.id)"), query: ["supportsAllDrives": "true"], body: .json(["trashed": true]))
    }
}

// MARK: - Box

struct BoxAPI: CloudDriveAPI {
    let provider = CloudProvider.box
    let http: CloudHTTP
    let auth: OAuthSession
    init(auth: OAuthSession, session: URLSession = CloudNetworking.session) { self.auth = auth; http = CloudHTTP(session: session, auth: auth) }

    func list(folder: CloudItem?, marker: String?) async throws -> CloudPage {
        var q = ["fields": "id,type,name,size,modified_at", "limit": "1000", "usemarker": "true"]
        if let marker { q["marker"] = marker }
        let json = try await http.json("GET", url("https://api.box.com/2.0/folders/\(folder?.id ?? "0")/items"), query: q)
        guard json["entries"] is [[String: Any]] else { throw MediaSourceError.decoding("cloud entries missing") }
        let items = J.dicts(json["entries"]).compactMap { e -> CloudItem? in
            let type = e["type"] as? String
            guard type == "file" || type == "folder", let id = J.string(e["id"]), let name = J.string(e["name"]) else { return nil }
            return CloudItem(id: id, name: name, isFolder: type == "folder", size: J.number(e["size"]), modified: J.date(e["modified_at"]))
        }
        let next = J.string(json["next_marker"])
        return CloudPage(items: items, next: next?.isEmpty == false ? next : nil)
    }

    /// `/content` answers 302 to a short-lived download host; the player follows it without the Bearer header.
    func link(for file: CloudItem) async throws -> ResolvedLink {
        let token = try await auth.accessToken()
        let expires = await auth.token.expiresAt
        return ResolvedLink(url: url("https://api.box.com/2.0/files/\(file.id)/content"), headers: ["Authorization": "Bearer \(token)"], expires: expires)
    }
    var linksRedirectCrossOrigin: Bool { true }
    func refreshLink(for file: CloudItem) async throws -> ResolvedLink {
        try await auth.refresh()
        return try await link(for: file)
    }

    func accountName() async throws -> String { J.string(try await http.json("GET", url("https://api.box.com/2.0/users/me"))["name"]) ?? "Box" }

    var supportsFileOperations: Bool { true }
    var deletionIsPermanent: Bool { false }   // trash
    func rename(_ item: CloudItem, in folder: CloudItem?, to name: String) async throws {
        _ = try await http.json("PUT", url("https://api.box.com/2.0/\(item.isFolder ? "folders" : "files")/\(item.id)"), body: .json(["name": name]))
    }
    func delete(_ item: CloudItem) async throws {
        _ = try await http.send("DELETE", url("https://api.box.com/2.0/\(item.isFolder ? "folders" : "files")/\(item.id)"),
                                query: item.isFolder ? ["recursive": "true"] : [:])
    }
}

// MARK: - pCloud (regional API host from the OAuth redirect)

struct PCloudAPI: CloudDriveAPI {
    let provider = CloudProvider.pCloud
    let http: CloudHTTP
    let host: String
    init(auth: OAuthSession, host: String?, session: URLSession = CloudNetworking.session) {
        self.host = ["api.pcloud.com", "eapi.pcloud.com"].contains(host ?? "") ? host! : "api.pcloud.com"
        http = CloudHTTP(session: session, auth: auth, bodyError: { json in
            guard let r = J.number(json["result"]), r != 0 else { return nil }
            return "pCloud \(r): \(J.string(json["error"]) ?? "")"
        })
    }
    private func api(_ method: String) -> URL { url("https://\(host)/\(method)") }

    func list(folder: CloudItem?, marker: String?) async throws -> CloudPage {
        let json = try await http.json("GET", api("listfolder"), query: ["folderid": folder?.id ?? "0"])
        guard J.dict(json["metadata"])["contents"] is [[String: Any]] else { throw MediaSourceError.decoding("pCloud contents missing") }
        let items = J.dicts(J.dict(json["metadata"])["contents"]).compactMap { e -> CloudItem? in
            guard let name = J.string(e["name"]) else { return nil }
            let isFolder = J.bool(e["isfolder"]) == true
            guard let id = J.string(isFolder ? e["folderid"] : e["fileid"]) else { return nil }
            return CloudItem(id: id, name: name, isFolder: isFolder, size: J.number(e["size"]), modified: J.date(e["modified"]))
        }
        return CloudPage(items: items, next: nil)
    }

    func link(for file: CloudItem) async throws -> ResolvedLink {
        let json = try await http.json("GET", api("getfilelink"), query: ["fileid": file.id])
        guard let h = (json["hosts"] as? [String])?.first, let path = J.string(json["path"]), let link = J.downloadURL("https://\(h)\(path)") else {
            throw MediaSourceError.decoding("pCloud link")
        }
        return ResolvedLink(url: link, expires: J.date(json["expires"]) ?? Date().addingTimeInterval(3600))
    }

    func accountName() async throws -> String { J.string(try await http.json("GET", api("userinfo"))["email"]) ?? "pCloud" }

    var supportsFileOperations: Bool { true }
    var deletionIsPermanent: Bool { false }   // trash
    func rename(_ item: CloudItem, in folder: CloudItem?, to name: String) async throws {
        _ = try await http.json("GET", api(item.isFolder ? "renamefolder" : "renamefile"), query: [item.isFolder ? "folderid" : "fileid": item.id, "toname": name])
    }
    func delete(_ item: CloudItem) async throws {
        _ = try await http.json("GET", api(item.isFolder ? "deletefolderrecursive" : "deletefile"), query: [item.isFolder ? "folderid" : "fileid": item.id])
    }
}

// MARK: - Yandex.Disk (path-addressed)

struct YandexAPI: CloudDriveAPI {
    let provider = CloudProvider.yandex
    let http: CloudHTTP
    static let pageSize = 200
    init(auth: OAuthSession, session: URLSession = CloudNetworking.session) { http = CloudHTTP(session: session, auth: auth, placement: .oauthPrefix) }

    func list(folder: CloudItem?, marker: String?) async throws -> CloudPage {
        let offset = Int(marker ?? "0") ?? 0
        let json = try await http.json("GET", url("https://cloud-api.yandex.net/v1/disk/resources"),
                                       query: ["path": folder?.id ?? "disk:/", "limit": "\(Self.pageSize)", "offset": "\(offset)"])
        let embedded = J.dict(json["_embedded"])
        guard embedded["items"] is [[String: Any]] else { throw MediaSourceError.decoding("Yandex items missing") }
        let raw = J.dicts(embedded["items"])
        let items = raw.compactMap { e -> CloudItem? in
            guard let path = J.string(e["path"]), let name = J.string(e["name"]) else { return nil }
            return CloudItem(id: path, name: name, isFolder: e["type"] as? String == "dir", size: J.number(e["size"]), modified: J.date(e["modified"]))
        }
        let total = Int(J.number(embedded["total"]) ?? 0)
        return CloudPage(items: items, next: offset + raw.count < total && !raw.isEmpty ? "\(offset + raw.count)" : nil)
    }

    func link(for file: CloudItem) async throws -> ResolvedLink {
        let json = try await http.json("GET", url("https://cloud-api.yandex.net/v1/disk/resources/download"), query: ["path": file.id])
        guard let link = J.string(json["href"]).flatMap(J.downloadURL) else { throw MediaSourceError.decoding("Yandex href") }
        return ResolvedLink(url: link, expires: Date().addingTimeInterval(3600))
    }
    var linksRedirectCrossOrigin: Bool { true }

    func accountName() async throws -> String {
        J.string(J.dict(try await http.json("GET", url("https://cloud-api.yandex.net/v1/disk/"))["user"])["display_name"]) ?? "Yandex.Disk"
    }

    var supportsFileOperations: Bool { true }
    var deletionIsPermanent: Bool { false }   // trash
    func rename(_ item: CloudItem, in folder: CloudItem?, to name: String) async throws {
        let parent = folder?.id ?? "disk:"
        _ = try await http.json("POST", url("https://cloud-api.yandex.net/v1/disk/resources/move"),
                                query: ["from": item.id, "path": (parent.hasSuffix("/") ? parent : parent + "/") + name])
    }
    func delete(_ item: CloudItem) async throws {
        _ = try await http.send("DELETE", url("https://cloud-api.yandex.net/v1/disk/resources"), query: ["path": item.id])
    }
}
