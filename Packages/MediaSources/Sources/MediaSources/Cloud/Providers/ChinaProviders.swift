import Foundation

private func url(_ s: String) -> URL { URL(string: s)! }
private typealias J = CloudJSON

// MARK: - 阿里云盘 (alipan open platform; backup / resource drives)

struct AliyunAPI: CloudDriveAPI {
    let provider = CloudProvider.aliyun
    let http: CloudHTTP
    let auth: OAuthSession
    static let base = "https://openapi.alipan.com"
    init(auth: OAuthSession, session: URLSession = CloudNetworking.session) {
        self.auth = auth
        http = CloudHTTP(session: session, auth: auth, bodyError: { json in
            guard let code = J.string(json["code"]), !code.isEmpty, json["items"] == nil, json["url"] == nil, json["file_id"] == nil else { return nil }
            return "阿里云盘 \(code): \(J.string(json["message"]) ?? "")"
        })
    }

    /// Drive ids are fetched once and kept with the token.
    func drives() async throws -> (backup: String, resource: String?) {
        let extra = await auth.extra
        if let b = extra["backupDrive"] { return (b, extra["resourceDrive"]) }
        let json = try await http.json("POST", url("\(Self.base)/adrive/v1.0/user/getDriveInfo"), body: .json([:]))
        guard let backup = J.string(json["backup_drive_id"]) ?? J.string(json["default_drive_id"]) else { throw MediaSourceError.decoding("阿里云盘 drive") }
        let resource = J.string(json["resource_drive_id"])
        await auth.setExtra("backupDrive", backup); await auth.setExtra("resourceDrive", resource)
        return (backup, resource)
    }

    func list(folder: CloudItem?, marker: String?) async throws -> CloudPage {
        let d = try await drives()
        // With a resource drive, the root shows both drives as folders (Infuse: 备份盘 / 资源库).
        if folder == nil, let resource = d.resource {
            return CloudPage(items: [CloudItem(id: "root", name: "备份盘", isFolder: true, extra: ["drive": d.backup, "virtualRoot": "1"]),
                                     CloudItem(id: "root", name: "资源库", isFolder: true, extra: ["drive": resource, "virtualRoot": "1"])], next: nil)
        }
        let drive = folder?.extra["drive"] ?? d.backup
        var body: [String: any Sendable] = ["drive_id": drive, "parent_file_id": folder?.id ?? "root", "limit": 100, "order_by": "name", "order_direction": "ASC"]
        if let marker { body["marker"] = marker }
        let json = try await http.json("POST", url("\(Self.base)/adrive/v1.0/openFile/list"), body: .json(body))
        guard json["items"] is [[String: Any]] else { throw MediaSourceError.decoding("Aliyun items missing") }
        let items = J.dicts(json["items"]).compactMap { e -> CloudItem? in
            guard let id = J.string(e["file_id"]), let name = J.string(e["name"]) else { return nil }
            return CloudItem(id: id, name: name, isFolder: e["type"] as? String == "folder", size: J.number(e["size"]),
                             modified: J.date(e["updated_at"]), extra: ["drive": drive])
        }
        let next = J.string(json["next_marker"])
        return CloudPage(items: items, next: next?.isEmpty == false ? next : nil)
    }

    func link(for file: CloudItem) async throws -> ResolvedLink {
        let drive: String
        if let stored = file.extra["drive"] { drive = stored } else { drive = try await drives().backup }
        let json = try await http.json("POST", url("\(Self.base)/adrive/v1.0/openFile/getDownloadUrl"),
                                       body: .json(["drive_id": drive, "file_id": file.id, "expire_sec": 14400]))
        guard let link = J.string(json["url"]).flatMap(J.downloadURL) else { throw MediaSourceError.decoding("阿里云盘 url") }
        return ResolvedLink(url: link, headers: ["Referer": "https://www.alipan.com/"],
                            expires: J.date(json["expiration"]) ?? Date().addingTimeInterval(4 * 3600))
    }

    func accountName() async throws -> String {
        let json = try await http.json("GET", url("\(Self.base)/oauth/users/info"))
        return J.string(json["name"]) ?? J.string(json["nick_name"]) ?? "阿里云盘"
    }

    var supportsFileOperations: Bool { true }
    var deletionIsPermanent: Bool { false }   // recycle bin
    func rename(_ item: CloudItem, in folder: CloudItem?, to name: String) async throws {
        _ = try await http.json("POST", url("\(Self.base)/adrive/v1.0/openFile/update"),
                                body: .json(["drive_id": item.extra["drive"] ?? "", "file_id": item.id, "name": name, "check_name_mode": "refuse"]))
    }
    func delete(_ item: CloudItem) async throws {
        _ = try await http.json("POST", url("\(Self.base)/adrive/v1.0/openFile/recyclebin/trash"),
                                body: .json(["drive_id": item.extra["drive"] ?? "", "file_id": item.id]))
    }
}

// MARK: - 百度网盘 (xpan; path-addressed; dlink needs UA "pan.baidu.com")

struct BaiduAPI: CloudDriveAPI {
    let provider = CloudProvider.baidu
    let http: CloudHTTP
    let auth: OAuthSession
    static let userAgent = "pan.baidu.com"
    static let pageSize = 1000
    init(auth: OAuthSession, session: URLSession = CloudNetworking.session) {
        self.auth = auth
        http = CloudHTTP(session: session, auth: auth, placement: .query("access_token"), extraHeaders: ["User-Agent": Self.userAgent], bodyError: { json in
            guard let e = J.number(json["errno"]), e != 0 else { return nil }
            return e == -6 || e == 111 ? "百度网盘授权已失效" : "百度网盘 errno \(e)"
        })
    }

    func list(folder: CloudItem?, marker: String?) async throws -> CloudPage {
        let start = Int(marker ?? "0") ?? 0
        let json = try await http.json("GET", url("https://pan.baidu.com/rest/2.0/xpan/file"),
                                       query: ["method": "list", "dir": folder?.extra["path"] ?? "/", "start": "\(start)", "limit": "\(Self.pageSize)", "web": "0"])
        guard json["list"] is [[String: Any]] else { throw MediaSourceError.decoding("Baidu list missing") }
        let raw = J.dicts(json["list"])
        let items = raw.compactMap { e -> CloudItem? in
            guard let id = J.string(e["fs_id"]), let name = J.string(e["server_filename"]), let path = J.string(e["path"]) else { return nil }
            return CloudItem(id: id, name: name, isFolder: J.bool(e["isdir"]) == true, size: J.number(e["size"]), modified: J.date(e["server_mtime"]),
                             extra: ["path": path])
        }
        return CloudPage(items: items, next: raw.count == Self.pageSize ? "\(start + raw.count)" : nil)
    }

    func link(for file: CloudItem) async throws -> ResolvedLink {
        let json = try await http.json("GET", url("https://pan.baidu.com/rest/2.0/xpan/multimedia"),
                                       query: ["method": "filemetas", "fsids": "[\(file.id)]", "dlink": "1"])
        guard let dlink = J.string(J.dicts(json["list"]).first?["dlink"]), var c = URLComponents(string: dlink) else {
            throw MediaSourceError.decoding("百度网盘 dlink")
        }
        // The download host requires the token in the query and the pan.baidu.com UA; the URL is held in memory only.
        let token = try await auth.accessToken()
        c.queryItems = (c.queryItems ?? []) + [URLQueryItem(name: "access_token", value: token)]
        return ResolvedLink(url: c.url!, headers: ["User-Agent": Self.userAgent], expires: Date().addingTimeInterval(7 * 3600))
    }
    var linksRedirectCrossOrigin: Bool { true }

    func accountName() async throws -> String {
        J.string(try await http.json("GET", url("https://pan.baidu.com/rest/2.0/xpan/nas"), query: ["method": "uinfo"])["baidu_name"]) ?? "百度网盘"
    }

    var supportsFileOperations: Bool { true }
    var deletionIsPermanent: Bool { false }   // recycle bin
    private func manage(_ opera: String, _ list: Any) async throws {
        let data = try JSONSerialization.data(withJSONObject: list)
        _ = try await http.json("POST", url("https://pan.baidu.com/rest/2.0/xpan/file"), query: ["method": "filemanager", "opera": opera],
                                body: .form(["async": "0", "filelist": String(decoding: data, as: UTF8.self)]))
    }
    func rename(_ item: CloudItem, in folder: CloudItem?, to name: String) async throws {
        try await manage("rename", [["path": item.extra["path"] ?? "", "newname": name]])
    }
    func delete(_ item: CloudItem) async throws { try await manage("delete", [item.extra["path"] ?? ""]) }
}

// MARK: - 115 网盘 (open platform; pick_code → downurl, same UA for download)

struct Pan115API: CloudDriveAPI {
    let provider = CloudProvider.pan115
    let http: CloudHTTP
    static let userAgent = "FreeFuse/1.0"
    static let pageSize = 1150
    init(auth: OAuthSession, session: URLSession = CloudNetworking.session) {
        http = CloudHTTP(session: session, auth: auth, extraHeaders: ["User-Agent": Self.userAgent], bodyError: { json in
            if J.bool(json["state"]) == false { return "115: \(J.string(json["message"]) ?? J.string(json["error"]) ?? "error")" }
            return nil
        })
    }

    func list(folder: CloudItem?, marker: String?) async throws -> CloudPage {
        let offset = Int(marker ?? "0") ?? 0
        let json = try await http.json("GET", url("https://proapi.115.com/open/ufile/files"),
                                       query: ["cid": folder?.id ?? "0", "limit": "\(Self.pageSize)", "offset": "\(offset)", "show_dir": "1", "aid": "1"])
        guard json["data"] is [[String: Any]] else { throw MediaSourceError.decoding("115 data missing") }
        let raw = J.dicts(json["data"])
        let items = raw.compactMap { e -> CloudItem? in
            guard let id = J.string(e["fid"]), let name = J.string(e["fn"]) else { return nil }
            let isFolder = J.string(e["fc"]) == "0"
            return CloudItem(id: id, name: name, isFolder: isFolder, size: J.number(e["fs"]), modified: J.date(e["upt"]),
                             extra: ["pickCode": J.string(e["pc"]) ?? ""])
        }
        let total = Int(J.number(json["count"]) ?? 0)
        return CloudPage(items: items, next: !raw.isEmpty && offset + raw.count < total ? "\(offset + raw.count)" : nil)
    }

    func link(for file: CloudItem) async throws -> ResolvedLink {
        let json = try await http.json("POST", url("https://proapi.115.com/open/ufile/downurl"), body: .form(["pick_code": file.extra["pickCode"] ?? ""]))
        let entry = J.dict(json["data"]).values.compactMap { $0 as? [String: Any] }.first
        guard let link = J.string(J.dict(entry?["url"])["url"]).flatMap(J.downloadURL) else { throw MediaSourceError.decoding("115 downurl") }
        return ResolvedLink(url: link, headers: ["User-Agent": Self.userAgent], expires: Date().addingTimeInterval(3600))
    }

    func accountName() async throws -> String {
        J.string(J.dict(try await http.json("GET", url("https://proapi.115.com/open/user/info"))["data"])["user_name"]) ?? "115"
    }

    var supportsFileOperations: Bool { true }
    var deletionIsPermanent: Bool { false }   // recycle bin
    func rename(_ item: CloudItem, in folder: CloudItem?, to name: String) async throws {
        _ = try await http.json("POST", url("https://proapi.115.com/open/ufile/update"), body: .form(["file_id": item.id, "file_name": name]))
    }
    func delete(_ item: CloudItem) async throws {
        _ = try await http.json("POST", url("https://proapi.115.com/open/ufile/delete"), body: .form(["file_ids": item.id]))
    }
}

// MARK: - 123 云盘 (open platform, client-credentials token)

struct Pan123API: CloudDriveAPI {
    let provider = CloudProvider.pan123
    let http: CloudHTTP
    static let base = "https://open-api.123pan.com"
    static let headers = ["Platform": "open_platform"]
    static let bodyError: @Sendable ([String: Any]) -> String? = { json in
        guard let code = J.number(json["code"]), code != 0 else { return nil }
        return "123 云盘 \(code): \(J.string(json["message"]) ?? "")"
    }
    init(auth: OAuthSession, session: URLSession = CloudNetworking.session) {
        http = CloudHTTP(session: session, auth: auth, extraHeaders: Self.headers, bodyError: Self.bodyError)
    }

    static func clientToken(credential: CloudAppCredential, session: URLSession = CloudNetworking.session) async throws -> OAuthToken {
        let http = CloudHTTP(session: session, auth: nil, placement: .none, extraHeaders: headers, bodyError: bodyError)
        let json = try await http.json("POST", url("\(base)/api/v1/access_token"),
                                       body: .json(["clientID": credential.clientID, "clientSecret": credential.clientSecret ?? ""]))
        return try OAuthToken.from(json)
    }

    func list(folder: CloudItem?, marker: String?) async throws -> CloudPage {
        var q = ["parentFileId": folder?.id ?? "0", "limit": "100"]
        if let marker { q["lastFileId"] = marker }
        let json = try await http.json("GET", url("\(Self.base)/api/v2/file/list"), query: q)
        let data = J.dict(json["data"])
        guard data["fileList"] is [[String: Any]] else { throw MediaSourceError.decoding("123 fileList missing") }
        let items = J.dicts(data["fileList"]).compactMap { e -> CloudItem? in
            guard J.number(e["trashed"]) != 1, let id = J.string(e["fileId"]), let name = J.string(e["filename"]) else { return nil }
            return CloudItem(id: id, name: name, isFolder: J.number(e["type"]) == 1, size: J.number(e["size"]), modified: J.date(e["updateAt"]))
        }
        let last = J.number(data["lastFileId"]) ?? -1
        return CloudPage(items: items, next: last == -1 ? nil : "\(last)")
    }

    func link(for file: CloudItem) async throws -> ResolvedLink {
        let json = try await http.json("GET", url("\(Self.base)/api/v1/file/download_info"), query: ["fileId": file.id])
        guard let link = J.string(J.dict(json["data"])["downloadUrl"]).flatMap(J.downloadURL) else { throw MediaSourceError.decoding("123 downloadUrl") }
        return ResolvedLink(url: link)
    }
    var linksRedirectCrossOrigin: Bool { true }

    func accountName() async throws -> String {
        J.string(J.dict(try await http.json("GET", url("\(Self.base)/api/v1/user/info"))["data"])["nickname"]) ?? "123 云盘"
    }

    var supportsFileOperations: Bool { true }
    var deletionIsPermanent: Bool { false }   // trash
    func rename(_ item: CloudItem, in folder: CloudItem?, to name: String) async throws {
        _ = try await http.json("PUT", url("\(Self.base)/api/v1/file/name"), body: .json(["fileId": Int(item.id) ?? 0, "fileName": name]))
    }
    func delete(_ item: CloudItem) async throws {
        _ = try await http.json("POST", url("\(Self.base)/api/v1/file/trash"), body: .json(["fileIDs": [Int(item.id) ?? 0]]))
    }
}

// MARK: - Factory

public enum CloudDrives {
    /// Builds the API for a stored source: credential + token from the Keychain, refresh wired to the provider.
    public static func make(_ provider: CloudProvider, sourceID: UUID, keychain: KeychainStore, session: URLSession = CloudNetworking.session) throws -> any CloudDriveAPI {
        guard provider.isAvailable else { throw MediaSourceError.unsupported("光鸭云盘公开接口尚未核实") }
        guard let credential = CloudAppCredential.load(provider, keychain: keychain) else {
            throw MediaSourceError.invalidConfiguration("请先在设置里填写 \(provider.displayName) 开发者凭据")
        }
        guard let token = OAuthToken.load(source: sourceID, keychain: keychain) else { throw MediaSourceError.authenticationFailed }
        try credential.validate(for: provider)
        let auth = CloudOAuth.session(provider, sourceID: sourceID, credential: credential, token: token, keychain: keychain, urlSession: session)
        return try make(provider, auth: auth, token: token, credential: credential, session: session)
    }

    public static func make(_ provider: CloudProvider, auth: OAuthSession, token: OAuthToken, credential: CloudAppCredential,
                            session: URLSession = CloudNetworking.session) throws -> any CloudDriveAPI {
        switch provider {
        case .dropbox: DropboxAPI(auth: auth, session: session)
        case .oneDrive: OneDriveAPI(auth: auth, session: session)
        case .googleDrive: GoogleDriveAPI(auth: auth, session: session)
        case .box: BoxAPI(auth: auth, session: session)
        case .pCloud: PCloudAPI(auth: auth, host: token.extra["apiHost"], session: session)
        case .yandex: YandexAPI(auth: auth, session: session)
        case .aliyun: AliyunAPI(auth: auth, session: session)
        case .baidu: BaiduAPI(auth: auth, session: session)
        case .pan115: Pan115API(auth: auth, session: session)
        case .pan123: Pan123API(auth: auth, session: session)
        case .guangya: throw MediaSourceError.unsupported("光鸭云盘公开接口尚未核实")
        }
    }
}
