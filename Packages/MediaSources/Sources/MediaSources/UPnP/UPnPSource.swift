import Foundation

/// UPnP / DLNA media server (Infuse: FCUPnPBrowser over ohNet; we speak the protocol directly):
/// device description → ContentDirectory `Browse` (BrowseDirectChildren, paged) → DIDL-Lite.
/// UPnP addresses objects by id, but the library and filename parser want readable folder paths,
/// so paths are built from titles and resolved back to ids through a cache (walking from the root on a miss).
public final class UPnPSource: MediaSource, @unchecked Sendable {
    public let id: UUID
    public let kind: SourceKind = .upnp
    public let displayName: String
    /// Device description URL (SSDP LOCATION).
    public let descriptionURL: URL
    let session: URLSession
    private let lock = NSLock()
    private var service: Service?
    private var containers: [String: String] = ["/": "0"]
    private var items: [String: Item] = [:]
    static let pageSize = 200
    static let maxChildren = 20_000

    struct Service: Sendable {
        var controlURL: URL
        var friendlyName: String
        var manufacturer: String
    }

    struct Item: Sendable {
        var objectID: String
        var url: URL
        var size: Int64?
        var duration: Double?
        var subtitles: [URL]
    }

    public init(id: UUID = UUID(), displayName: String? = nil, descriptionURL: URL, session: URLSession? = nil) {
        self.id = id
        self.descriptionURL = descriptionURL
        self.displayName = displayName ?? descriptionURL.host() ?? "UPnP"
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        self.session = session ?? URLSession(configuration: config)
    }

    public func testConnection() async throws {
        _ = try await list(path: "/")
    }

    /// Friendly name / manufacturer from the device description (e.g. to warn about Plex DLNA).
    public func deviceInfo() async throws -> (name: String, manufacturer: String) {
        let s = try await resolveService()
        return (s.friendlyName, s.manufacturer)
    }

    public func list(path: String) async throws -> [SourceEntry] {
        let dir = SourcePath.normalize(path)
        let objectID = try await containerID(for: dir)
        return try await browse(objectID: objectID, path: dir)
    }

    public func playable(for entry: SourceEntry) async throws -> PlayableItem {
        let path = SourcePath.normalize(entry.path)
        var item = cachedItem(path)
        if item == nil {
            _ = try await list(path: SourcePath.parent(path))
            item = cachedItem(path)
        }
        guard let item else { throw MediaSourceError.notFound(path) }
        return PlayableItem(url: item.url, externalSubtitles: item.subtitles, title: entry.name)
    }

    // MARK: Path ↔ object id

    private func cachedItem(_ path: String) -> Item? { lock.lock(); defer { lock.unlock() }; return items[path] }
    private func cachedContainer(_ path: String) -> String? { lock.lock(); defer { lock.unlock() }; return containers[path] }

    private func containerID(for path: String) async throws -> String {
        if let id = cachedContainer(path) { return id }
        let parent = SourcePath.parent(path)
        guard parent != path else { return "0" }
        let parentID = try await containerID(for: parent)
        _ = try await browse(objectID: parentID, path: parent)
        guard let id = cachedContainer(path) else { throw MediaSourceError.notFound(path) }
        return id
    }

    private func browse(objectID: String, path: String) async throws -> [SourceEntry] {
        let service = try await resolveService()
        var objects: [DIDL.Object] = []
        var start = 0
        while start < Self.maxChildren {
            let page = try await browsePage(service: service, objectID: objectID, start: start)
            objects += page.objects
            start += page.returned
            if page.returned == 0 || (page.total > 0 && start >= page.total) || (page.total == 0 && page.returned < Self.pageSize) { break }
        }
        var entries: [SourceEntry] = []
        var used = Set<String>()
        var newContainers: [String: String] = [:], newItems: [String: Item] = [:]
        for o in objects {
            if o.isContainer {
                let name = Self.unique(Self.sanitize(o.title), &used)
                let p = SourcePath.join(path, name)
                newContainers[p] = o.id
                entries.append(SourceEntry(name: name, isDirectory: true, path: p))
                continue
            }
            guard let res = o.videoResource else { continue }
            let url = Self.reachable(res.url, description: descriptionURL)
            var name = Self.sanitize(o.title)
            let ext = Self.fileExtension(mime: res.mime, url: url)
            if let ext, (name as NSString).pathExtension.lowercased() != ext { name += "." + ext }
            name = Self.unique(name, &used)
            let p = SourcePath.join(path, name)
            newItems[p] = Item(objectID: o.id, url: url, size: res.size, duration: res.duration,
                               subtitles: o.subtitles.map { Self.reachable($0, description: descriptionURL) })
            entries.append(SourceEntry(name: name, isDirectory: false, size: res.size, modified: o.date, path: p, identity: o.id))
        }
        lock.withLock {
            containers.merge(newContainers) { $1 }
            items.merge(newItems) { $1 }
        }
        return entries.sortedForBrowsing()
    }

    private func browsePage(service: Service, objectID: String, start: Int) async throws -> (objects: [DIDL.Object], returned: Int, total: Int) {
        var req = URLRequest(url: service.controlURL)
        req.httpMethod = "POST"
        req.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        req.setValue("\"urn:schemas-upnp-org:service:ContentDirectory:1#Browse\"", forHTTPHeaderField: "SOAPACTION")
        req.httpBody = Data(Self.browseEnvelope(objectID: objectID, start: start, count: Self.pageSize).utf8)
        let (data, response) = try await session.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let soap = XMLTree.parse(data)
        guard status == 200, let body = soap?.first("BrowseResponse") else {
            let fault = soap?.first("errorDescription")?.text ?? soap?.first("faultstring")?.text
            if status == 401 || status == 403 { throw MediaSourceError.authenticationFailed }
            throw MediaSourceError.unsupported("UPnP Browse \(status)\(fault.map { ": \($0)" } ?? "")")
        }
        let result = body.first("Result")?.text ?? ""
        let objects = DIDL.parse(Data(result.utf8))
        let returned = Int(body.first("NumberReturned")?.text ?? "") ?? objects.count
        let total = Int(body.first("TotalMatches")?.text ?? "") ?? 0
        return (objects, returned, total)
    }

    static func browseEnvelope(objectID: String, start: Int, count: Int) -> String {
        """
        <?xml version="1.0" encoding="utf-8"?>
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">\
        <s:Body><u:Browse xmlns:u="urn:schemas-upnp-org:service:ContentDirectory:1">\
        <ObjectID>\(xmlEscape(objectID))</ObjectID><BrowseFlag>BrowseDirectChildren</BrowseFlag>\
        <Filter>*</Filter><StartingIndex>\(start)</StartingIndex><RequestedCount>\(count)</RequestedCount>\
        <SortCriteria></SortCriteria></u:Browse></s:Body></s:Envelope>
        """
    }

    private func resolveService() async throws -> Service {
        let cached = lock.withLock { service }
        if let cached { return cached }
        let (data, response) = try await session.data(from: descriptionURL)
        guard (response as? HTTPURLResponse)?.statusCode == 200, let s = Self.parseDescription(data, url: descriptionURL) else {
            throw MediaSourceError.unsupported("not a UPnP media server")
        }
        lock.withLock { service = s }
        return s
    }

    static func parseDescription(_ data: Data, url: URL) -> Service? {
        guard let root = XMLTree.parse(data) else { return nil }
        let base = root.first("URLBase")?.text.flatMap { URL(string: $0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? url
        // The ContentDirectory may sit on an embedded device; search the whole tree.
        guard let svc = root.all("service").first(where: { $0.first("serviceType")?.text?.contains(":service:ContentDirectory:") == true }),
              let control = svc.first("controlURL")?.text?.trimmingCharacters(in: .whitespacesAndNewlines),
              let controlURL = URL(string: control, relativeTo: base)?.absoluteURL else { return nil }
        return Service(controlURL: controlURL, friendlyName: root.first("friendlyName")?.text ?? url.host() ?? "UPnP",
                       manufacturer: root.first("manufacturer")?.text ?? "")
    }

    // MARK: Naming helpers

    static func sanitize(_ title: String) -> String {
        let t = title.replacingOccurrences(of: "/", with: "／").replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty || t == "." || t == ".." ? "Untitled" : t
    }

    static func unique(_ name: String, _ used: inout Set<String>) -> String {
        var candidate = name, n = 2
        let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        while used.contains(candidate) { candidate = ext.isEmpty ? "\(name) (\(n))" : "\(base) (\(n)).\(ext)"; n += 1 }
        used.insert(candidate)
        return candidate
    }

    static let mimeExtensions: [String: String] = [
        "video/x-matroska": "mkv", "video/x-mkv": "mkv", "video/mp4": "mp4", "video/x-m4v": "m4v", "video/quicktime": "mov",
        "video/x-msvideo": "avi", "video/avi": "avi", "video/mpeg": "mpg", "video/mp2t": "ts", "video/vnd.dlna.mpeg-tts": "ts",
        "video/x-ms-wmv": "wmv", "video/webm": "webm", "video/x-flv": "flv", "video/3gpp": "3gp", "video/ogg": "ogv",
    ]

    static func fileExtension(mime: String, url: URL) -> String? {
        let ext = url.pathExtension.lowercased()
        if !ext.isEmpty, MediaFileTypes.video.contains(ext) { return ext }
        return mimeExtensions[mime.lowercased()] ?? (mime.lowercased().hasPrefix("video/") ? "mkv" : nil)
    }

    /// Servers sometimes advertise loopback / container addresses in `res`; use the host we reached instead.
    static func reachable(_ url: URL, description: URL) -> URL {
        guard let host = url.host(), host == "127.0.0.1" || host == "localhost" || host == "0.0.0.0",
              let reached = description.host(), reached != host,
              var c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        c.host = reached
        return c.url ?? url
    }

    static func xmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }
}

// MARK: - DIDL-Lite

enum DIDL {
    struct Resource {
        var url: URL
        var mime: String
        var size: Int64?
        var duration: Double?
    }

    struct Object {
        var id: String
        var title: String
        var upnpClass: String
        var isContainer: Bool
        var date: Date?
        var resources: [Resource]
        var subtitles: [URL]

        /// The first video `res` that is fetched over HTTP (DLNA servers also list transcodes and thumbnails).
        var videoResource: Resource? {
            let http = resources.filter { $0.url.scheme?.hasPrefix("http") == true }
            if upnpClass.contains("videoItem") { return http.first { $0.mime.hasPrefix("video/") } ?? http.first }
            return http.first { $0.mime.hasPrefix("video/") }
        }
    }

    static func parse(_ data: Data) -> [Object] {
        guard let root = XMLTree.parse(data) else { return [] }
        return root.children.compactMap { node in
            guard node.name == "container" || node.name == "item", let id = node.attributes["id"] else { return nil }
            var resources: [Resource] = []
            var subtitles: [URL] = []
            for res in node.children where res.name == "res" {
                guard let text = res.text?.trimmingCharacters(in: .whitespacesAndNewlines), let url = URL(string: text) else { continue }
                let info = res.attributes["protocolInfo"] ?? ""
                let parts = info.split(separator: ":", maxSplits: 3, omittingEmptySubsequences: false)
                let mime = parts.count > 2 ? String(parts[2]) : ""
                if mime.hasPrefix("text/") || mime.contains("subtitle") || mime.contains("smi/caption") || res.attributes["type"]?.hasPrefix("text/") == true {
                    subtitles.append(url); continue
                }
                resources.append(Resource(url: url, mime: mime, size: res.attributes["size"].flatMap { Int64($0) },
                                          duration: res.attributes["duration"].flatMap(parseDuration)))
            }
            // Samsung-style caption links (sec:CaptionInfo / sec:CaptionInfoEx).
            for c in node.children where c.name.hasPrefix("CaptionInfo") {
                if let t = c.text?.trimmingCharacters(in: .whitespacesAndNewlines), let u = URL(string: t) { subtitles.append(u) }
            }
            return Object(id: id, title: node.first("title")?.text ?? id, upnpClass: node.first("class")?.text ?? "",
                          isContainer: node.name == "container", date: node.first("date")?.text.flatMap(parseDate),
                          resources: resources, subtitles: subtitles)
        }
    }

    /// "H+:MM:SS[.F+]" (DLNA duration).
    static func parseDuration(_ s: String) -> Double? {
        let p = s.split(separator: ":")
        guard p.count == 3, let h = Double(p[0]), let m = Double(p[1]), let sec = Double(p[2]) else { return nil }
        return h * 3600 + m * 60 + sec
    }

    static func parseDate(_ s: String) -> Date? {
        let iso = ISO8601DateFormatter()
        if let d = iso.date(from: s) { return d }
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd"
        return f.date(from: String(s.prefix(10)))
    }
}

// MARK: - Minimal XML tree (namespace prefixes dropped)

final class XMLTree: NSObject, XMLParserDelegate {
    final class Node {
        let name: String
        let attributes: [String: String]
        var children: [Node] = []
        var textBuffer = ""
        var text: String? { textBuffer.isEmpty ? nil : textBuffer }
        init(name: String, attributes: [String: String]) { self.name = name; self.attributes = attributes }

        /// First descendant (depth-first) with this local name.
        func first(_ name: String) -> Node? {
            for c in children {
                if c.name == name { return c }
                if let f = c.first(name) { return f }
            }
            return nil
        }
        func all(_ name: String) -> [Node] {
            children.flatMap { ($0.name == name ? [$0] : []) + $0.all(name) }
        }
    }

    private var stack: [Node] = []
    private var root: Node?

    static func parse(_ data: Data) -> Node? {
        let t = XMLTree()
        let p = XMLParser(data: data)
        p.shouldProcessNamespaces = false
        p.shouldResolveExternalEntities = false
        p.delegate = t
        guard p.parse() || t.root != nil else { return nil }
        return t.root
    }

    private static func local(_ name: String) -> String {
        name.split(separator: ":").last.map(String.init) ?? name
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?,
                attributes attributeDict: [String: String] = [:]) {
        var attrs: [String: String] = [:]
        for (k, v) in attributeDict { attrs[Self.local(k)] = v }
        let node = Node(name: Self.local(elementName), attributes: attrs)
        if let parent = stack.last { parent.children.append(node) } else { root = node }
        stack.append(node)
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        _ = stack.popLast()
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { stack.last?.textBuffer += string }
    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) { stack.last?.textBuffer += String(decoding: CDATABlock, as: UTF8.self) }
}
