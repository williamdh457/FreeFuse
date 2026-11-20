import CryptoKit
import CoreGraphics
import Foundation
import FuseCore
import GRDB
import ImageIO
import MediaLibrary
import MediaSources

public struct PreparedArtwork: Sendable, Codable {
    public let url: URL
    public let width: Int
    public let height: Int
    public let origin: String
}

extension FreeFuseBackend {
    /// Idempotent lazy preparation also used by pre-cache jobs. A failed poster never removes a library item.
    public func prepareArtwork(for item: MediaItemRef, preferEmbedded: Bool = false) async throws -> PreparedArtwork {
        let key = "\(item)-\(preferEmbedded)"
        if let task = artworkTasks[key] { return try await task.value }
        let task = Task { try await buildArtwork(for: item, preferEmbedded: preferEmbedded) }
        artworkTasks[key] = task; defer { artworkTasks[key] = nil }
        return try await task.value
    }

    private func buildArtwork(for item: MediaItemRef, preferEmbedded: Bool) async throws -> PreparedArtwork {
        let database = database
        let selection = try await database.reader.read { db -> (String?, String?, Int64?) in
            let fileID: Int64?
            let poster: String?, path: String?
            switch item {
            case .movie(let id):
                let movie = try Movie.fetchOne(db, key: id)
                poster = movie?.posterURL; path = movie?.posterPath
                fileID = try Int64.fetchOne(db, sql: "SELECT l.mediaFileID FROM file_link l JOIN media_file f ON f.id = l.mediaFileID WHERE l.movieID = ? AND f.isMissing = 0 ORDER BY l.isPrimary DESC, f.size DESC LIMIT 1", arguments: [id])
            case .series(let id):
                let series = try Series.fetchOne(db, key: id)
                poster = series?.posterURL; path = series?.posterPath
                fileID = try Int64.fetchOne(db, sql: "SELECT l.mediaFileID FROM file_link l JOIN episode e ON e.id = l.episodeID JOIN media_file f ON f.id = l.mediaFileID WHERE e.seriesID = ? AND f.isMissing = 0 ORDER BY e.seasonNumber, e.episodeNumber LIMIT 1", arguments: [id])
            case .episode(let id):
                poster = try Episode.fetchOne(db, key: id)?.stillURL; path = nil
                fileID = try Int64.fetchOne(db, sql: "SELECT l.mediaFileID FROM file_link l JOIN media_file f ON f.id = l.mediaFileID WHERE l.episodeID = ? AND f.isMissing = 0 ORDER BY l.isPrimary DESC LIMIT 1", arguments: [id])
            }
            return (poster, path, fileID)
        }
        guard let fileID = selection.2 else { throw BackendError.notFound }
        let playable = try await resolve(fileID: fileID)
        let file = try await database.reader.read { try MediaFile.fetchOne($0, key: fileID)! }
        let key = SHA256.hash(data: Data("v1|\(fileID)|\(file.size)|\(file.modifiedAt.timeIntervalSince1970)".utf8)).map { String(format: "%02x", $0) }.joined()
        let generated = configuration.cacheDirectory.appendingPathComponent("generated", isDirectory: true)
        let destination = generated.appendingPathComponent(key + ".png")
        if let path = selection.1, !path.contains("/generated/"), let result = Self.artwork(URL(fileURLWithPath: path), origin: "cached") { return result }
        if selection.0 == nil, let result = Self.artwork(destination, origin: "generated") { return result }

        func embedded() async throws -> PreparedArtwork? {
            let request = playable.openRequest()
            let data: Data? = try await Task.detached(priority: .utility) {
                let d = try Demuxer(url: request.url, options: request.options); defer { d.stop() }
                guard let stream = d.info.videoStreams.first(where: \.isAttachedPic) else { return nil }
                let packet = d.stream(stream.index).pointee.attached_pic
                guard packet.size > 0, packet.size <= 16 << 20, let bytes = packet.data else { return nil }
                return Data(bytes: bytes, count: Int(packet.size))
            }.value
            guard let data else { return nil }
            let path = generated.appendingPathComponent(key + "-embedded.png")
            guard Self.image(data) != nil else { return nil }
            try FileManager.default.createDirectory(at: generated, withIntermediateDirectories: true)
            try data.write(to: path, options: .atomic)
            return Self.artwork(path, origin: "embedded")
        }
        var prepared: PreparedArtwork?
        if preferEmbedded { prepared = try? await embedded() }
        if prepared == nil, let poster = selection.0, let url = URL(string: poster) {
            if url.isFileURL { prepared = Self.artwork(url, origin: "local") }
            else if url.scheme == "http" || url.scheme == "https" {
                var imageItem = PlayableItem(url: url)
                if let binding = try await serverBinding(fileID: fileID) {
                    let server = try await server(connectionID: binding.connectionID)
                    let current = try await server.item(id: binding.itemID)
                    imageItem.url = current.posterURL ?? url
                    // Servers may need the same request authorization as their playable streams.
                    if imageItem.url.host == playable.url.host && imageItem.url.scheme == playable.url.scheme && imageItem.url.port == playable.url.port {
                        imageItem.headers = playable.headers; imageItem.authentication = playable.authentication
                    }
                }
                if let data = try? await ResourceReader.read(imageItem, limit: 16 << 20), Self.image(data) != nil {
                    let target = generated.appendingPathComponent(key + "-poster.png")
                    try FileManager.default.createDirectory(at: generated, withIntermediateDirectories: true)
                    try data.write(to: target, options: .atomic)
                    prepared = Self.artwork(target, origin: "metadata")
                }
            }
        }
        if prepared == nil && !preferEmbedded { prepared = try? await embedded() }
        if prepared == nil {
            let request = playable.openRequest()
            let generator = PreviewGenerator(url: request.url, options: request.options)
            generator.width = 640
            var chosen: CGImage?
            let duration = file.duration ?? 0
            for fraction in [0.1, 0.3, 0.5] {
                try Task.checkCancellation()
                if let image = try? await generator.image(at: max(0, duration * fraction)) {
                    chosen = image
                    if Self.meanLuminance(image) > 0.01 { break }
                }
            }
            if let image = chosen {
                try FileManager.default.createDirectory(at: generated, withIntermediateDirectories: true)
                let temporary = generated.appendingPathComponent(UUID().uuidString + ".png")
                defer { try? FileManager.default.removeItem(at: temporary) }
                try OffscreenRenderer.writePNG(image, to: temporary)
                if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
                try FileManager.default.moveItem(at: temporary, to: destination)
                prepared = Self.artwork(destination, origin: "frame")
            }
        }
        guard let result = prepared else { throw BackendError.imageUnavailable }
        try await database.writer.write { db in
            switch item {
            case .movie(let id): try db.execute(sql: "UPDATE movie SET posterPath = ? WHERE id = ?", arguments: [result.url.path, id])
            case .series(let id): try db.execute(sql: "UPDATE series SET posterPath = ? WHERE id = ?", arguments: [result.url.path, id])
            case .episode(let id): try db.execute(sql: "UPDATE episode SET stillURL = ? WHERE id = ?", arguments: [result.url.absoluteString, id])
            }
        }
        return result
    }

    public func prepareSeasonArtwork(seriesID: Int64, season: Int) async throws -> PreparedArtwork {
        guard let episode = try await store.episodes(seriesID: seriesID, season: season).first else { throw BackendError.notFound }
        let art = try await prepareArtwork(for: .episode(episode.id))
        try await database.writer.write { db in
            try db.execute(sql: "UPDATE season SET posterURL = ? WHERE seriesID = ? AND seasonNumber = ?", arguments: [art.url.absoluteString, seriesID, season])
        }
        return art
    }

    private static func image(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }
    private static func artwork(_ url: URL, origin: String) -> PreparedArtwork? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return PreparedArtwork(url: url, width: width, height: height, origin: origin)
    }
    private static func meanLuminance(_ image: CGImage) -> Double {
        var pixels = [UInt8](repeating: 0, count: 16 * 16 * 4)
        return pixels.withUnsafeMutableBytes { raw in
            guard let context = CGContext(data: raw.baseAddress, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 64,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return 0 }
            context.draw(image, in: CGRect(x: 0, y: 0, width: 16, height: 16))
            let bytes = raw.bindMemory(to: UInt8.self)
            return (0..<256).reduce(0.0) { $0 + (Double(bytes[$1 * 4]) * 0.2126 + Double(bytes[$1 * 4 + 1]) * 0.7152 + Double(bytes[$1 * 4 + 2]) * 0.0722) } / (256 * 255)
        }
    }
}
