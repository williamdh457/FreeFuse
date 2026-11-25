import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import MetalPerformanceShaders

public struct SDRDisplayProfileSelection: Sendable, Codable, Equatable {
    public let id: String
    public let name: String
}

/// Imports vetted RGB monitor profiles. The managed copy stays independent of the selected file.
public struct SDRDisplayProfileStore: Sendable {
    public enum ProfileError: LocalizedError {
        case invalidFile, unsupportedProfile, conversionUnavailable
        public var errorDescription: String? {
            switch self {
            case .invalidFile: "无法读取 ICC 文件，或文件大小超过 4 MB"
            case .unsupportedProfile: "需要可用的 RGB 显示设备 ICC/ICM 配置"
            case .conversionUnavailable: "ColorSync 无法创建用于此显示配置的转换"
            }
        }
    }

    public static let applicationStore = SDRDisplayProfileStore(directory: FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/FreeFuse/DisplayProfiles", isDirectory: true))
    public let directory: URL
    static let maxBytes = 4 << 20

    public init(directory: URL) { self.directory = directory }

    public func importFile(at url: URL) throws -> SDRDisplayProfileSelection {
        guard ["icc", "icm"].contains(url.pathExtension.lowercased()) else { throw ProfileError.invalidFile }
        let data = try Self.read(url)
        _ = try Self.colorSpace(from: data)
        let digest = Self.digest(data)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try data.write(to: managedURL(digest), options: .atomic)
        return SDRDisplayProfileSelection(id: digest, name: String(url.deletingPathExtension().lastPathComponent.prefix(160)))
    }

    public func load(_ selection: SDRDisplayProfileSelection) throws -> CGColorSpace {
        let data = try Self.read(managedURL(selection.id))
        guard Self.digest(data) == selection.id else { throw ProfileError.invalidFile }
        return try Self.colorSpace(from: data)
    }

    static func colorSpace(from data: Data) throws -> CGColorSpace {
        guard (132...Self.maxBytes).contains(data.count) else { throw ProfileError.invalidFile }
        let size = data.withUnsafeBytes { Int(UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self))) }
        let header = Array(data.prefix(40))
        guard size == data.count, header[12..<16].elementsEqual("mntr".utf8),
              header[16..<20].elementsEqual("RGB ".utf8), header[36..<40].elementsEqual("acsp".utf8),
              let space = CGColorSpace(iccData: data as CFData),
              space.model == .rgb, space.numberOfComponents == 3, space.supportsOutput else { throw ProfileError.unsupportedProfile }
        return space
    }

    private func managedURL(_ id: String) throws -> URL {
        guard id.utf8.count == 64, id.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw ProfileError.invalidFile
        }
        return directory.appendingPathComponent(id).appendingPathExtension("icc")
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func read(_ url: URL) throws -> Data {
        guard url.isFileURL else { throw ProfileError.invalidFile }
        let fd = url.withUnsafeFileSystemRepresentation { pointer in
            pointer.map { Darwin.open($0, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK) } ?? -1
        }
        guard fd >= 0 else { throw ProfileError.invalidFile }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              (132...Int64(maxBytes)).contains(info.st_size),
              let data = try handle.read(upToCount: maxBytes + 1), data.count == info.st_size else {
            throw ProfileError.invalidFile
        }
        return data
    }
}

/// ColorSync emits device-space RGB values. The CAMetalLayer must be tagged with the exact
/// selected profile so the compositor can correctly present them on the current display.
final class SDRDisplayProfilePass: @unchecked Sendable {
    let colorSpace: CGColorSpace
    private let conversions: [String: MPSImageConversion]
    private var source: MTLTexture?
    private var output: MTLTexture?
    private var cachedPixelFormat: MTLPixelFormat = .invalid

    enum PrepareOutcome {
        case applied(MPSImageConversion, MTLTexture, MTLTexture)
        case skippedEDR
        case failed(String)
    }

    init(space: CGColorSpace, context: MetalContext) throws {
        guard MPSSupportsMTLDevice(context.device) else { throw SDRDisplayProfileStore.ProfileError.conversionUnavailable }
        let requiredNames = [
            CGColorSpace.sRGB,
            CGColorSpace.displayP3,
            CGColorSpace.itur_2020_sRGBGamma,
        ]
        let optionalNames = [
            CGColorSpace.extendedSRGB,
            CGColorSpace.extendedDisplayP3,
            CGColorSpace.extendedLinearSRGB,
            CGColorSpace.extendedLinearDisplayP3,
            CGColorSpace.extendedLinearITUR_2020,
        ]
        var available: [String: MPSImageConversion] = [:]
        var nonNilConversions = 0
        for name in requiredNames {
            guard let source = CGColorSpace(name: name) else { throw SDRDisplayProfileStore.ProfileError.conversionUnavailable }
            let info = CGColorConversionInfo(src: source, dst: space)
            if info != nil { nonNilConversions += 1 }
            // CGColorConversionInfo(src:dst:) returns nil for identity spaces (e.g. DisplayP3 -> DisplayP3);
            // MPSImageConversion(conversionInfo: nil) performs an exact identity copy for that matched space.
            available[name as String] = MPSImageConversion(device: context.device, srcAlpha: .alphaIsOne, destAlpha: .alphaIsOne,
                                                          backgroundColor: nil, conversionInfo: info)
        }
        guard nonNilConversions > 0 else { throw SDRDisplayProfileStore.ProfileError.conversionUnavailable }
        for name in optionalNames {
            if let source = CGColorSpace(name: name),
               let info = CGColorConversionInfo(src: source, dst: space) {
                available[name as String] = MPSImageConversion(device: context.device, srcAlpha: .alphaIsOne, destAlpha: .alphaIsOne,
                                                              backgroundColor: nil, conversionInfo: info)
            }
        }
        _ = try context.postPipeline(fragment: "postBlitFragment", format: .bgra8Unorm)
        _ = try context.postPipeline(fragment: "postBlitFragment", format: .bgra8Unorm_srgb)
        colorSpace = space
        conversions = available
    }

    func prepare(config: OutputConfig, width: Int, height: Int, device: MTLDevice) -> (MPSImageConversion, MTLTexture, MTLTexture)? {
        if case .applied(let conv, let src, let dst) = prepareResult(config: config, width: width, height: height, device: device) {
            return (conv, src, dst)
        }
        return nil
    }

    func prepareResult(config: OutputConfig, width: Int, height: Int, device: MTLDevice) -> PrepareOutcome {
        guard !config.wantsEDR else { return .skippedEDR }
        guard width > 0, height > 0, width <= 8192, height <= 8192 else {
            return .failed("ICC 显示配置不支持 \(width)×\(height) 分辨率（上限 8192）")
        }
        guard config.pixelFormat == .bgra8Unorm || config.pixelFormat == .bgra8Unorm_srgb || config.pixelFormat == .rgba16Float else {
            return .failed("ICC 显示配置不支持当前渲染像素格式（\(config.pixelFormat.rawValue)）")
        }
        guard let conversion = conversions[config.colorSpaceName] else {
            return .failed("ICC 显示配置不支持源色彩空间（\(config.colorSpaceName)）")
        }
        if source?.width != width || source?.height != height || cachedPixelFormat != config.pixelFormat || output == nil {
            let srcDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: config.pixelFormat, width: width, height: height, mipmapped: false)
            srcDesc.storageMode = .private
            srcDesc.usage = config.pixelFormat == .rgba16Float ? [.renderTarget, .shaderRead] : [.renderTarget, .shaderRead, .pixelFormatView]
            source = device.makeTexture(descriptor: srcDesc)
            let dstDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
            dstDesc.storageMode = .private
            dstDesc.usage = [.shaderWrite, .shaderRead]
            output = device.makeTexture(descriptor: dstDesc)
            cachedPixelFormat = config.pixelFormat
        }
        guard let source, let output else {
            return .failed("无法分配 ICC 色彩转换中间纹理（\(width)×\(height)）")
        }
        return .applied(conversion, source, output)
    }

    func encode(conversion: MPSImageConversion, source: MTLTexture, destination: MTLTexture, commandBuffer: MTLCommandBuffer) {
        let mpsSource: MTLTexture
        if source.pixelFormat == .bgra8Unorm_srgb, let view = source.makeTextureView(pixelFormat: .bgra8Unorm) {
            mpsSource = view
        } else {
            mpsSource = source
        }
        conversion.encode(commandBuffer: commandBuffer, sourceTexture: mpsSource, destinationTexture: destination)
    }
}
