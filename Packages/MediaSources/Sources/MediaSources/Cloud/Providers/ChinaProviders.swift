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
        guard let offset = Int(marker ?? "0"), (0...100_000).contains(offset) else {
            throw MediaSourceError.decoding("Invalid 115 page offset")
        }
        let json = try await http.json("GET", url("https://proapi.115.com/open/ufile/files"),
                                       query: ["cid": folder?.id ?? "0", "limit": "\(Self.pageSize)", "offset": "\(offset)", "show_dir": "1", "aid": "1"])
        guard json["data"] is [[String: Any]] else { throw MediaSourceError.decoding("115 data missing") }
        let raw = J.dicts(json["data"])
        let items = raw.compactMap { e -> CloudItem? in
            guard let id = J.string(e["fid"]), !id.isEmpty,
                  let name = J.string(e["fn"]), !name.isEmpty,
                  let kind = J.string(e["fc"]), kind == "0" || kind == "1" else { return nil }
            let isFolder = kind == "0"
            return CloudItem(id: id, name: name, isFolder: isFolder, size: J.number(e["fs"]), modified: J.date(e["upt"]),
                             extra: ["pickCode": J.string(e["pc"]) ?? ""])
        }
        guard items.count == raw.count, let total = J.integer(json["count"]), total >= 0,
              raw.count <= Self.pageSize, offset + raw.count <= total,
              !raw.isEmpty || offset >= total else {
            throw MediaSourceError.decoding("115 returned an incomplete directory page")
        }
        guard total <= 100_000 else { throw MediaSourceError.unsupported("115 目录超过条目限制") }
        var page = CloudPage(items: items, next: offset + raw.count < total ? "\(offset + raw.count)" : nil)
        page.expectedTotal = total
        return page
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

// MARK: - 夸克网盘 (drive-pc.quark.cn; cookie session)

struct QuarkAPI: CloudDriveAPI {
    let provider = CloudProvider.quark
    let http: CloudHTTP
    let auth: OAuthSession
    static let base = "https://drive-pc.quark.cn/1/clouddrive"
    static let referer = "https://pan.quark.cn/"
    static let userAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) quark-cloud-drive/2.5.20 Chrome/100.0.4896.160 Electron/18.3.5.4-b478491100 Safari/537.36"
    static let pageSize = 100

    static let authorizedDownloadHosts: Set<String> = [
        "dl-pc.quark.cn",
        "dl.quark.cn",
        "drive-pc.quark.cn",
        "pan.quark.cn",
    ]

    init(auth: OAuthSession, session: URLSession = CloudNetworking.session) {
        self.auth = auth
        http = CloudHTTP(
            session: session,
            auth: auth,
            placement: .cookie,
            extraHeaders: ["User-Agent": Self.userAgent, "Referer": Self.referer],
            authError: { json in
                if let code = J.number(json["code"]), [401, 403, 31001].contains(code) { return true }
                if let status = J.number(json["status"]), status == 401 || status == 403 { return true }
                return false
            },
            bodyError: { json in
                if let code = J.number(json["code"]), code != 0 {
                    let msg = NASServerValidation.sanitizeErrorMessage(J.string(json["message"]))
                    return "夸克网盘 \(code)\(msg.isEmpty ? "" : ": \(msg)")"
                }
                if let status = J.number(json["status"]), status >= 400 {
                    let msg = NASServerValidation.sanitizeErrorMessage(J.string(json["message"]))
                    return "夸克网盘 HTTP \(status)\(msg.isEmpty ? "" : ": \(msg)")"
                }
                return nil
            }
        )
    }

    func list(folder: CloudItem?, marker: String?) async throws -> CloudPage {
        let page = max(1, Int(marker ?? "1") ?? 1)
        let json = try await http.json("GET", url("\(Self.base)/file/sort"), query: [
            "pr": "ucpro",
            "fr": "pc",
            "uc_param_str": "",
            "pdir_fid": folder?.id ?? "0",
            "_page": "\(page)",
            "_size": "\(Self.pageSize)",
            "_fetch_total": "1",
            "_fetch_sub_dirs": "0",
            "_sort": "file_type:asc,file_name:asc",
        ])
        let data = J.dict(json["data"])
        guard data["list"] is [[String: Any]] else { throw MediaSourceError.decoding("Quark list missing") }
        let raw = J.dicts(data["list"])
        let items = raw.compactMap { e -> CloudItem? in
            guard let id = J.string(e["fid"]), let name = J.string(e["file_name"]) else { return nil }
            let isFolder = J.bool(e["dir"]) ?? (J.number(e["file_type"]) == 0)
            return CloudItem(id: id, name: name, isFolder: isFolder, size: J.number(e["size"]),
                             modified: J.date(e["updated_at"] ?? e["l_updated_at"]))
        }
        let meta = J.dict(json["metadata"])
        let total = Int(J.number(meta["_total"]) ?? J.number(data["_total"]) ?? 0)
        let hasMore = total > 0 ? (page * Self.pageSize < total && !raw.isEmpty) : (raw.count == Self.pageSize)
        return CloudPage(items: items, next: hasMore ? "\(page + 1)" : nil)
    }

    static let essentialDownloadCookieKeys: Set<String> = [
        "__pus",
        "__puus",
        "__kps",
        "__kp",
        "__uid",
        "b-user-id",
    ]

    static func isAuthorizedDownloadHost(_ host: String) -> Bool {
        guard !host.isEmpty,
              !host.hasPrefix("."),
              !host.hasSuffix("."),
              host.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
            return false
        }
        return authorizedDownloadHosts.contains(host.lowercased())
    }

    static func isAuthorizedDownloadOrigin(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https" else { return false }
        guard url.port == nil || url.port == 443 else { return false }
        guard url.user == nil, url.password == nil else { return false }
        guard let host = url.host else { return false }
        return isAuthorizedDownloadHost(host)
    }

    /// Extracts only the minimal Quark authentication cookie keys required for direct download,
    /// stripping unrelated/tracking cookies. Returns an empty string if no known auth keys exist.
    static func minimalDownloadCookie(from rawCookie: String) -> String {
        var kept: [String] = []
        var seenKeys = Set<String>()
        for segment in rawCookie.split(separator: ";") {
            let trimmed = segment.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let eq = trimmed.firstIndex(of: "=") else { continue }
            let key = String(trimmed[..<eq]).trimmingCharacters(in: .whitespacesAndNewlines)
            let value = String(trimmed[trimmed.index(after: eq)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty, !value.isEmpty else { continue }
            let lower = key.lowercased()
            guard essentialDownloadCookieKeys.contains(lower), seenKeys.insert(lower).inserted else { continue }
            kept.append("\(key)=\(value)")
        }
        return kept.joined(separator: "; ")
    }

    func link(for file: CloudItem) async throws -> ResolvedLink {
        let json = try await http.json("POST", url("\(Self.base)/file/download"),
                                       query: ["pr": "ucpro", "fr": "pc"],
                                       body: .json(["fids": [file.id]]))
        let first = (json["data"] as? [[String: Any]])?.first ?? J.dict(json["data"])
        guard let dlink = J.string(first["download_url"]).flatMap(J.downloadURL) else {
            throw MediaSourceError.decoding("夸克网盘 download_url")
        }
        var headers = ["Referer": Self.referer, "User-Agent": Self.userAgent]
        if Self.isAuthorizedDownloadOrigin(dlink) {
            let minimal = Self.minimalDownloadCookie(from: try await auth.accessToken())
            if !minimal.isEmpty {
                headers["Cookie"] = minimal
            }
        }
        return ResolvedLink(url: dlink, headers: headers, expires: Date().addingTimeInterval(3600))
    }
    var linksRedirectCrossOrigin: Bool { true }

    func accountName() async throws -> String {
        let json = try await http.json("GET", url("\(Self.base)/account/info"), query: ["pr": "ucpro", "fr": "pc"])
        let raw = J.string(J.dict(json["data"])["nickname"]) ?? J.string(json["nickname"])
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else { throw MediaSourceError.authenticationFailed }
        return trimmed
    }

    var supportsFileOperations: Bool { true }
    var deletionIsPermanent: Bool { false }
    func rename(_ item: CloudItem, in folder: CloudItem?, to name: String) async throws {
        _ = try await http.json("POST", url("\(Self.base)/file/rename"),
                                query: ["pr": "ucpro", "fr": "pc"],
                                body: .json(["fid": item.id, "file_name": name]))
    }
    func delete(_ item: CloudItem) async throws {
        _ = try await http.json("POST", url("\(Self.base)/file/delete"),
                                query: ["pr": "ucpro", "fr": "pc"],
                                body: .json(["action_type": 2, "filelist": [item.id], "exclude_fids": [String]()]))
    }
}

// MARK: - 天翼云盘 (cloud.189.cn; cookie session)

struct Tianyi189API: CloudDriveAPI {
    private final class PaginationState: @unchecked Sendable {
        private let lock = NSLock()
        private var seenByToken: [String: Set<String>] = [:]

        func record(token: String, keys: [String]) -> (uniqueCount: Int, freshCount: Int, freshIndices: [Int]) {
            lock.withLock {
                if seenByToken.count > 64, seenByToken[token] == nil {
                    seenByToken.removeAll()
                }
                var set = seenByToken[token] ?? []
                let before = set.count
                var freshIndices: [Int] = []
                freshIndices.reserveCapacity(keys.count)
                for (idx, key) in keys.enumerated() where set.insert(key).inserted {
                    freshIndices.append(idx)
                }
                seenByToken[token] = set
                return (set.count, set.count - before, freshIndices)
            }
        }

        func clear(token: String) {
            lock.withLock { _ = seenByToken.removeValue(forKey: token) }
        }
    }

    let provider = CloudProvider.tianyi189
    let http: CloudHTTP
    private let pagination = PaginationState()
    static let base = "https://cloud.189.cn/api/open"
    static let referer = "https://cloud.189.cn/"
    static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
    static let pageSize = 100
    /// Progressive backoff totaling 3,000 ms across 9 intervals (10 checks).
    static let deletePollDelaysMs: [Int] = [50, 100, 150, 200, 300, 400, 500, 600, 700]

    private static func isCookieExpiredError(_ json: [String: Any]) -> Bool {
        if let code = J.number(json["res_code"]), [401, 403, 10001, 10002].contains(code) {
            return true
        }
        if let err = J.string(json["errorCode"])?.lowercased(), !err.isEmpty {
            let exact: Set<String> = [
                "invalidsessionkey", "usernotlogin", "notlogin", "sessionexpired",
                "invalidaccesstoken", "userinvalidopentoken", "unauthorized", "authfailed",
            ]
            if exact.contains(err) || err.contains("notlogin") || err.contains("sessionexpired")
                || err.contains("invalidsession") || err.contains("invalidtoken") {
                return true
            }
        }
        return false
    }

    init(auth: OAuthSession, session: URLSession = CloudNetworking.session) {
        http = CloudHTTP(
            session: session,
            auth: auth,
            placement: .cookie,
            extraHeaders: ["Accept": "application/json;charset=UTF-8", "Referer": Self.referer, "User-Agent": Self.userAgent],
            authError: { json in
                Self.isCookieExpiredError(json)
            },
            bodyError: { json in
                if let code = J.number(json["res_code"]), code != 0 {
                    let msg = NASServerValidation.sanitizeErrorMessage(J.string(json["res_message"]))
                    return "天翼云盘 \(code)\(msg.isEmpty ? "" : ": \(msg)")"
                }
                if let err = J.string(json["errorCode"]), !err.isEmpty {
                    let msg = NASServerValidation.sanitizeErrorMessage(J.string(json["errorMsg"]))
                    return "天翼云盘 \(err)\(msg.isEmpty ? "" : ": \(msg)")"
                }
                return nil
            }
        )
    }

    func list(folder: CloudItem?, marker: String?) async throws -> CloudPage {
        let parts = (marker ?? "1").split(separator: ":")
        let page = max(1, Int(parts.first ?? "1") ?? 1)
        let priorCount = parts.count > 1 ? max(0, Int(parts[1]) ?? 0) : (page - 1) * Self.pageSize
        let sessionToken: String? = if marker == nil {
            UUID().uuidString
        } else if parts.count >= 3 {
            String(parts[2])
        } else {
            nil
        }
        let json = try await http.json("GET", url("\(Self.base)/file/listFiles.action"), query: [
            "folderId": folder?.id ?? "-11",
            "pageNum": "\(page)",
            "pageSize": "\(Self.pageSize)",
            "mediaType": "0",
            "orderBy": "lastOpTime",
            "descending": "true",
            "iconOption": "5",
        ])
        guard let data = json["fileListAO"] as? [String: Any] else {
            throw MediaSourceError.decoding("Tianyi189 fileListAO missing")
        }
        guard let rawFolders = data["folderList"] as? [[String: Any]],
              let rawFiles = data["fileList"] as? [[String: Any]] else {
            throw MediaSourceError.decoding("Tianyi189 folderList/fileList missing or invalid")
        }
        var folders: [CloudItem] = []
        folders.reserveCapacity(rawFolders.count)
        for e in rawFolders {
            guard let id = J.string(e["id"]), !id.isEmpty,
                  let name = J.string(e["name"]), !name.isEmpty else {
                throw MediaSourceError.decoding("Tianyi189 folder row invalid")
            }
            folders.append(CloudItem(id: id, name: name, isFolder: true, modified: J.date(e["lastOpTime"] ?? e["createDate"])))
        }
        var files: [CloudItem] = []
        files.reserveCapacity(rawFiles.count)
        for e in rawFiles {
            guard let id = J.string(e["id"]), !id.isEmpty,
                  let name = J.string(e["name"]), !name.isEmpty else {
                throw MediaSourceError.decoding("Tianyi189 file row invalid")
            }
            files.append(CloudItem(id: id, name: name, isFolder: false, size: J.number(e["size"]),
                                   modified: J.date(e["lastOpTime"] ?? e["createDate"])))
        }
        let rawItems = folders + files
        let keys = rawItems.map { "\($0.isFolder ? "d" : "f"):\($0.id)" }
        let items: [CloudItem]
        let fetched: Int
        let freshCount: Int
        if let sessionToken {
            let rec = pagination.record(token: sessionToken, keys: keys)
            items = rec.freshIndices.map { rawItems[$0] }
            fetched = rec.uniqueCount
            freshCount = rec.freshCount
        } else {
            var seenInPage = Set<String>()
            var unique: [CloudItem] = []
            unique.reserveCapacity(rawItems.count)
            for (item, key) in zip(rawItems, keys) where seenInPage.insert(key).inserted {
                unique.append(item)
            }
            items = unique
            fetched = priorCount + unique.count
            freshCount = unique.count
        }
        let rawCount = data["count"]
        let total: Int?
        if let rawCount, !(rawCount is NSNull) {
            guard let parsed = J.integer(rawCount), parsed >= 0 else {
                throw MediaSourceError.decoding("Tianyi189 count invalid")
            }
            total = parsed
        } else {
            total = nil
        }
        let hasMore: Bool
        if let total, total > 0 {
            if fetched < total && (rawItems.isEmpty || freshCount == 0) {
                if let sessionToken { pagination.clear(token: sessionToken) }
                throw MediaSourceError.decoding("Tianyi189 empty or duplicate page before total")
            }
            hasMore = fetched < total
        } else if total == 0, rawItems.isEmpty {
            hasMore = false
        } else {
            // Missing count (or count == 0 with non-empty rows): never infer last page from a non-empty short page.
            if rawItems.isEmpty {
                hasMore = false
            } else if freshCount == 0 {
                if let sessionToken { pagination.clear(token: sessionToken) }
                throw MediaSourceError.decoding("Tianyi189 duplicate page without progress")
            } else {
                hasMore = true
            }
        }
        if !hasMore, let sessionToken {
            pagination.clear(token: sessionToken)
        }
        let nextMarker: String? = if hasMore {
            if let sessionToken {
                "\(page + 1):\(fetched):\(sessionToken)"
            } else {
                "\(page + 1):\(fetched)"
            }
        } else {
            nil
        }
        return CloudPage(items: items, next: nextMarker)
    }

    func link(for file: CloudItem) async throws -> ResolvedLink {
        let json = try await http.json("GET", url("\(Self.base)/file/getFileDownloadUrl.action"), query: ["fileId": file.id])
        guard let dlink = J.string(json["fileDownloadUrl"]).flatMap(J.downloadURL) else {
            throw MediaSourceError.decoding("天翼云盘 fileDownloadUrl")
        }
        return ResolvedLink(url: dlink, headers: ["User-Agent": Self.userAgent, "Referer": Self.referer],
                            expires: Date().addingTimeInterval(3600))
    }
    var linksRedirectCrossOrigin: Bool { true }

    func accountName() async throws -> String {
        let json = try await http.json("GET", url("\(Self.base)/user/getUserInfoForPortal.action"))
        let raw = J.string(json["loginName"]) ?? J.string(json["userAccount"]) ?? J.string(J.dict(json["data"])["loginName"])
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else { throw MediaSourceError.authenticationFailed }
        return trimmed
    }

    var supportsFileOperations: Bool { true }
    var deletionIsPermanent: Bool { false }
    func rename(_ item: CloudItem, in folder: CloudItem?, to name: String) async throws {
        if item.isFolder {
            _ = try await http.json("POST", url("\(Self.base)/file/renameFolder.action"),
                                    body: .form(["folderId": item.id, "destFolderName": name]))
        } else {
            _ = try await http.json("POST", url("\(Self.base)/file/renameFile.action"),
                                    body: .form(["fileId": item.id, "destFileName": name]))
        }
    }
    func delete(_ item: CloudItem) async throws {
        let payload = try JSONSerialization.data(withJSONObject: [["fileId": item.id, "fileName": item.name, "isFolder": item.isFolder ? 1 : 0]])
        let created = try await http.json("POST", url("\(Self.base)/batch/createBatchTask.action"),
                                          body: .form(["type": "DELETE", "taskInfos": String(decoding: payload, as: UTF8.self), "targetFolderId": ""]))
        let taskID = J.string(created["taskId"]) ?? J.string(J.dict(created["data"])["taskId"])
        guard let taskID, !taskID.isEmpty else {
            throw MediaSourceError.decoding("天翼云盘批量删除 taskId 缺失")
        }
        let maxAttempts = Self.deletePollDelaysMs.count + 1
        for attempt in 0..<maxAttempts {
            try Task.checkCancellation()
            let status = try await http.json("POST", url("\(Self.base)/batch/checkBatchTask.action"),
                                             body: .form(["type": "DELETE", "taskId": taskID]))
            let dataObj = J.dict(status["data"])
            guard let taskStatus = J.number(status["taskStatus"]) ?? J.number(dataObj["taskStatus"]) else {
                throw MediaSourceError.decoding("天翼云盘删除任务状态缺失")
            }
            let rawFailed = status["failedCount"] ?? dataObj["failedCount"]
            let failedCount: Int64?
            if let rawFailed, !(rawFailed is NSNull) {
                guard let parsed = J.number(rawFailed) else {
                    throw MediaSourceError.decoding("天翼云盘删除任务 failedCount 无效")
                }
                failedCount = parsed
            } else {
                failedCount = nil
            }
            if (failedCount ?? 0) > 0 || taskStatus == 2 || taskStatus == 3 || taskStatus == -1 {
                throw MediaSourceError.unsupported("天翼云盘删除任务失败")
            }
            if taskStatus == 4 {
                guard let failedCount else {
                    throw MediaSourceError.decoding("天翼云盘删除任务 failedCount 缺失")
                }
                guard failedCount == 0 else {
                    throw MediaSourceError.unsupported("天翼云盘删除任务失败")
                }
                return
            }
            guard taskStatus == 0 || taskStatus == 1 else {
                throw MediaSourceError.decoding("天翼云盘删除任务未知状态")
            }
            if attempt < Self.deletePollDelaysMs.count {
                try await Task.sleep(for: .milliseconds(Self.deletePollDelaysMs[attempt]))
            }
        }
        throw MediaSourceError.unsupported("天翼云盘删除任务超时")
    }
}

// MARK: - Factory

public enum CloudDrives {
    /// Builds the API for a stored source: credential + token from the Keychain, refresh wired to the provider.
    public static func make(_ provider: CloudProvider, sourceID: UUID, keychain: KeychainStore, session: URLSession = CloudNetworking.session) throws -> any CloudDriveAPI {
        guard provider.isAvailable else { throw MediaSourceError.unsupported("光鸭云盘公开接口尚未核实") }
        let credential: CloudAppCredential
        if provider.authStyle == .cookieSession {
            credential = CloudAppCredential.load(provider, keychain: keychain) ?? CloudAppCredential(clientID: "")
        } else {
            guard let loaded = CloudAppCredential.load(provider, keychain: keychain) else {
                throw MediaSourceError.invalidConfiguration("请先在设置里填写 \(provider.displayName) 开发者凭据")
            }
            credential = loaded
        }
        guard let token = OAuthToken.load(source: sourceID, keychain: keychain),
              !token.accessToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw MediaSourceError.authenticationFailed
        }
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
        case .quark: QuarkAPI(auth: auth, session: session)
        case .tianyi189: Tianyi189API(auth: auth, session: session)
        case .guangya: throw MediaSourceError.unsupported("光鸭云盘公开接口尚未核实")
        }
    }
}
