import Foundation

/// One `<D:response>` from a PROPFIND multistatus.
public struct DAVResource: Sendable, Hashable {
    /// Percent-decoded absolute path of the resource (scheme/host stripped if the server sent a full URL).
    public var path: String
    /// The raw href as sent by the server.
    public var href: String
    public var displayName: String?
    public var isCollection: Bool
    public var contentLength: Int64?
    public var contentType: String?
    public var lastModified: Date?
    public var etag: String?

    /// Name to show: last path component, falling back to displayname.
    public var name: String {
        let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
        let last = (trimmed as NSString).lastPathComponent
        if !last.isEmpty, last != "/" { return last }
        return displayName ?? ""
    }
}

/// SAX parser for RFC 4918 multistatus bodies. Tolerates arbitrary namespace prefixes
/// (D:, d:, lp1:, a:, none), properties split over several `<propstat>` blocks, and
/// non-200 propstats (ignored), as produced by Apache mod_dav, nginx, IIS, wsgidav, Synology, etc.
public final class WebDAVXMLParser: NSObject, XMLParserDelegate {
    private var resources: [DAVResource] = []
    private var stack: [String] = []
    private var text = ""

    // per-response state
    private var href: String?
    private var pending = PendingProps()
    private var accepted = PendingProps()
    private var propstatStatusOK = true
    private var responseStatusOK = true
    private var parseError: Error?

    private struct PendingProps {
        var displayName: String?
        var isCollection = false
        var contentLength: Int64?
        var contentType: String?
        var lastModified: Date?
        var etag: String?

        mutating func merge(_ o: PendingProps) {
            displayName = o.displayName ?? displayName
            isCollection = isCollection || o.isCollection
            contentLength = o.contentLength ?? contentLength
            contentType = o.contentType ?? contentType
            lastModified = o.lastModified ?? lastModified
            etag = o.etag ?? etag
        }
    }

    public static func parse(_ data: Data) throws -> [DAVResource] {
        let p = WebDAVXMLParser()
        let xml = XMLParser(data: data)
        xml.shouldProcessNamespaces = true
        xml.shouldReportNamespacePrefixes = false
        xml.delegate = p
        if !xml.parse() {
            throw MediaSourceError.decoding(xml.parserError.map { "\($0)" } ?? "invalid XML")
        }
        if let e = p.parseError { throw e }
        return p.resources
    }

    private static func local(_ name: String) -> String {
        let n = name.split(separator: ":").last.map(String.init) ?? name
        return n.lowercased()
    }

    public func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                       qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let name = Self.local(elementName)
        stack.append(name)
        text = ""
        switch name {
        case "response":
            href = nil
            accepted = PendingProps()
            responseStatusOK = true
        case "propstat":
            pending = PendingProps()
            propstatStatusOK = true
        case "collection" where stack.dropLast().last == "resourcetype":
            pending.isCollection = true
        default:
            break
        }
    }

    public func parser(_ parser: XMLParser, foundCharacters string: String) {
        text += string
    }

    public func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        text += String(decoding: CDATABlock, as: UTF8.self)
    }

    public func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                       qualifiedName qName: String?) {
        let name = Self.local(elementName)
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let parent = stack.count >= 2 ? stack[stack.count - 2] : nil
        let inProp = stack.contains("prop")
        switch name {
        case "href" where parent == "response":
            href = value
        case "status" where parent == "propstat":
            propstatStatusOK = Self.isOK(value)
        case "status" where parent == "response":
            responseStatusOK = Self.isOK(value)
        case "displayname" where inProp:
            if !value.isEmpty { pending.displayName = value }
        case "getcontentlength" where inProp:
            pending.contentLength = Int64(value)
        case "getcontenttype" where inProp:
            if !value.isEmpty { pending.contentType = value }
        case "getlastmodified" where inProp:
            pending.lastModified = Self.parseDate(value)
        case "getetag" where inProp:
            if !value.isEmpty { pending.etag = value }
        case "iscollection" where inProp: // IIS / old Exchange extension
            if value == "1" || value.lowercased() == "true" { pending.isCollection = true }
        case "propstat":
            if propstatStatusOK { accepted.merge(pending) }
        case "response":
            if let href, responseStatusOK {
                let path = Self.decodedPath(fromHref: href)
                var isCollection = accepted.isCollection
                if !isCollection, accepted.contentLength == nil, href.hasSuffix("/") { isCollection = true }
                resources.append(DAVResource(path: path, href: href, displayName: accepted.displayName,
                                             isCollection: isCollection, contentLength: accepted.contentLength,
                                             contentType: accepted.contentType, lastModified: accepted.lastModified,
                                             etag: accepted.etag))
            }
        default:
            break
        }
        stack.removeLast()
        text = ""
    }

    public func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
        self.parseError = MediaSourceError.decoding("\(parseError)")
    }

    private static func isOK(_ status: String) -> Bool {
        // "HTTP/1.1 200 OK"
        let parts = status.split(separator: " ")
        guard parts.count >= 2, let code = Int(parts[1]) else { return true }
        return (200..<300).contains(code)
    }

    static func decodedPath(fromHref href: String) -> String {
        var raw = href
        if let url = URL(string: href), url.scheme != nil {
            // Keep the encoded path; URL.path would decode but loses trailing slashes on some OSes.
            raw = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? url.path
        } else if let r = raw.range(of: "://"), let slash = raw[r.upperBound...].firstIndex(of: "/") {
            raw = String(raw[slash...])
        }
        return raw.removingPercentEncoding ?? raw
    }

    static func parseDate(_ s: String) -> Date? {
        let fmts = ["EEE, dd MMM yyyy HH:mm:ss zzz", "EEE, d MMM yyyy HH:mm:ss zzz", "EEEE, dd-MMM-yy HH:mm:ss zzz",
                    "EEE MMM d HH:mm:ss yyyy"]
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = TimeZone(identifier: "GMT")
        for f in fmts {
            df.dateFormat = f
            if let d = df.date(from: s) { return d }
        }
        let iso = ISO8601DateFormatter()
        if let d = iso.date(from: s) { return d }
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return iso.date(from: s)
    }
}
