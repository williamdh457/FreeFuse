import Foundation

/// Technical information about a media file.
public struct ProbeResult: Sendable, Equatable, Codable {
    public var duration: Double?
    public var width: Int?
    public var height: Int?
    public var videoCodec: String?
    public var audioCodec: String?
    public var audioChannels: Int?
    public var container: String?
    public var bitRate: Int64?
    public var colorTransfer: String?
    public var hdrType: HDRType

    public init(duration: Double? = nil, width: Int? = nil, height: Int? = nil, videoCodec: String? = nil,
                audioCodec: String? = nil, audioChannels: Int? = nil, container: String? = nil,
                bitRate: Int64? = nil, colorTransfer: String? = nil, hdrType: HDRType = .sdr) {
        self.duration = duration; self.width = width; self.height = height; self.videoCodec = videoCodec
        self.audioCodec = audioCodec; self.audioChannels = audioChannels; self.container = container
        self.bitRate = bitRate; self.colorTransfer = colorTransfer; self.hdrType = hdrType
    }
}

/// Extracts technical information from a file.
public protocol MediaProber: Sendable {
    func probe(url: URL) async throws -> ProbeResult
}

public enum MediaProberError: Error, Sendable, CustomStringConvertible {
    case executableNotFound(String)
    case failed(status: Int32, message: String)
    case invalidOutput

    public var description: String {
        switch self {
        case .executableNotFound(let path): "ffprobe not found at \(path)"
        case .failed(let status, let message): "ffprobe exited with \(status): \(message)"
        case .invalidOutput: "ffprobe returned unreadable JSON"
        }
    }
}

/// Runs `ffprobe -of json -show_format -show_streams`.
public struct FFProbeMediaProber: MediaProber {
    public static let defaultExecutablePaths = ["/opt/homebrew/bin/ffprobe", "/usr/local/bin/ffprobe", "/usr/bin/ffprobe"]

    public let executableURL: URL

    /// Uses the first ffprobe found in `defaultExecutablePaths` unless a path is given.
    public init(executablePath: String? = nil) {
        let path = executablePath
            ?? Self.defaultExecutablePaths.first { FileManager.default.isExecutableFile(atPath: $0) }
            ?? Self.defaultExecutablePaths[0]
        executableURL = URL(fileURLWithPath: path)
    }

    public func probe(url: URL) async throws -> ProbeResult {
        guard FileManager.default.isExecutableFile(atPath: executableURL.path) else {
            throw MediaProberError.executableNotFound(executableURL.path)
        }
        let input = url.isFileURL ? url.path : url.absoluteString
        let data = try await run(arguments: ["-v", "error", "-of", "json", "-show_format", "-show_streams", input])
        return try Self.parse(json: data)
    }

    private func run(arguments: [String]) async throws -> Data {
        let executableURL = executableURL
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                process.executableURL = executableURL
                process.arguments = arguments
                let out = Pipe(), err = Pipe()
                process.standardOutput = out
                process.standardError = err
                process.standardInput = FileHandle.nullDevice
                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: error)
                    return
                }
                // Drain stderr concurrently so a chatty ffprobe cannot block on a full pipe.
                let errBox = DataBox()
                let group = DispatchGroup()
                group.enter()
                DispatchQueue.global(qos: .utility).async {
                    errBox.data = err.fileHandleForReading.readDataToEndOfFile()
                    group.leave()
                }
                let data = out.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                group.wait()
                if process.terminationStatus == 0 {
                    continuation.resume(returning: data)
                } else {
                    let message = String(decoding: errBox.data, as: UTF8.self).trimmed
                    continuation.resume(throwing: MediaProberError.failed(status: process.terminationStatus,
                                                                         message: message))
                }
            }
        }
    }

    private final class DataBox: @unchecked Sendable { var data = Data() }

    // MARK: JSON parsing

    struct Output: Decodable {
        struct Stream: Decodable {
            var codec_type: String?
            var codec_name: String?
            var codec_tag_string: String?
            var profile: String?
            var width: Int?
            var height: Int?
            var channels: Int?
            var color_transfer: String?
            var color_primaries: String?
            var duration: String?
            var disposition: [String: Int]?
            var side_data_list: [SideData]?
        }
        struct SideData: Decodable {
            var side_data_type: String?
        }
        struct Format: Decodable {
            var format_name: String?
            var duration: String?
            var bit_rate: String?
        }
        var streams: [Stream]?
        var format: Format?
    }

    /// Parses ffprobe JSON output. Exposed for tests.
    public static func parse(json data: Data) throws -> ProbeResult {
        guard let output = try? JSONDecoder().decode(Output.self, from: data) else {
            throw MediaProberError.invalidOutput
        }
        let streams = output.streams ?? []
        let video = streams.first { $0.codec_type == "video" && $0.disposition?["attached_pic"] != 1 }
        let audio = streams.first { $0.codec_type == "audio" }
        let duration = output.format?.duration.flatMap(Double.init) ?? video?.duration.flatMap(Double.init)
        return ProbeResult(
            duration: duration,
            width: video?.width,
            height: video?.height,
            videoCodec: video?.codec_name,
            audioCodec: audio?.codec_name,
            audioChannels: audio?.channels,
            container: output.format?.format_name,
            bitRate: output.format?.bit_rate.flatMap { Int64($0) },
            colorTransfer: video?.color_transfer,
            hdrType: video.map(hdrType(for:)) ?? .sdr)
    }

    static func hdrType(for stream: Output.Stream) -> HDRType {
        let sideData = (stream.side_data_list ?? []).compactMap { $0.side_data_type?.lowercased() }
        let tag = stream.codec_tag_string?.lowercased() ?? ""
        let profile = stream.profile?.lowercased() ?? ""
        if sideData.contains(where: { $0.contains("dovi") || $0.contains("dolby vision") })
            || ["dvh1", "dvhe", "dva1", "dvav"].contains(tag) || profile.contains("dolby vision") {
            return .dolbyVision
        }
        switch stream.color_transfer?.lowercased() {
        case "smpte2084":
            return sideData.contains(where: { $0.contains("2094-40") || $0.contains("hdr10+") }) ? .hdr10Plus : .hdr10
        case "arib-std-b67":
            return .hlg
        default:
            return .sdr
        }
    }
}
