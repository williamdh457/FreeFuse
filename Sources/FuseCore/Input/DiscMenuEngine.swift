import CoreGraphics
import Foundation
import Metal
import simd

/// Interactive navigation keys sent to Blu-ray (HDMV / BD-J) or DVD menu engines.
public enum DiscMenuKey: Sendable, Equatable {
    case up
    case down
    case left
    case right
    case activate
    case menu
    case popupMenu
    case back
    case digit(Int)
}

/// High-level navigation or stream selection event emitted by an interactive disc menu engine.
public enum DiscNavigationAction: Sendable, Equatable {
    case programChanged
    case selectAudio(Int)
    case selectSubtitle(Int?)
    case jumpTitle(Int)
}

/// Protocol implemented by interactive disc sources (Blu-ray and DVD) to expose menu state,
/// overlay rendering, and user input routing.
public protocol DiscMenuController: AnyObject, Sendable {
    var isInMenu: Bool { get }
    var hasInteractiveMenus: Bool { get }
    var menuStatusText: String { get }
    var overlay: DiscMenuOverlay { get }
    var onProgramChange: ((DiscNavigationAction) -> Void)? { get set }

    func sendKey(_ key: DiscMenuKey)
    func mouseMoved(normalizedX: Double, normalizedY: Double)
    func mouseClicked(normalizedX: Double, normalizedY: Double)
    func openTopMenu()
    func openPopupMenu()
    func updatePresentationPTS(_ seconds: Double)
}

public extension DiscMenuController {
    func updatePresentationPTS(_ seconds: Double) {}
}

public extension ByteSource {
    /// Interactive disc menu streams (Blu-ray HDMV/BD-J and DVD-Video) are sequential/stateful
    /// and must bypass pre-caching / permanent EOF latching.
    var isInteractiveStream: Bool {
        (self as? any DiscMenuController) != nil
    }
}

/// Thread-safe RGBA8888 canvas overlay that composites interactive disc menus onto the video frame via Metal.
public final class DiscMenuOverlay: VideoOverlayRenderer, @unchecked Sendable {
    private let lock = NSLock()
    private var width: Int = 0
    private var height: Int = 0
    private var rgba: Data = Data()
    private var version: UInt64 = 0

    private struct TextureSlot {
        var texture: MTLTexture?
        var width: Int = 0
        var height: Int = 0
    }

    // Render-thread 3-texture ring buffer so CPU never mutates a .shared texture still in flight on GPU.
    private var textureRing: [TextureSlot] = Array(repeating: TextureSlot(), count: 3)
    private(set) var ringIndex: Int = 0
    private var uploadedVersion: UInt64 = 0

    public init() {}

    /// Current canvas dimensions and version snapshot.
    public var currentVersion: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return version
    }

    public var canvasSize: (width: Int, height: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (width, height)
    }

    public var isEmpty: Bool {
        lock.lock()
        defer { lock.unlock() }
        return width <= 0 || height <= 0 || rgba.isEmpty
    }

    /// Replaces the overlay canvas with premultiplied RGBA8888 pixel data.
    public func updateCanvas(width: Int, height: Int, rgba: Data) {
        guard width > 0, height > 0, rgba.count == width * height * 4 else {
            clear()
            return
        }
        lock.lock()
        self.width = width
        self.height = height
        self.rgba = rgba
        self.version &+= 1
        lock.unlock()
    }

    /// Clears the overlay canvas so subsequent render passes become no-ops.
    public func clear() {
        lock.lock()
        if width != 0 || height != 0 || !rgba.isEmpty {
            width = 0
            height = 0
            rgba = Data()
            version &+= 1
        }
        lock.unlock()
    }

    /// Returns a thread-safe snapshot of the current canvas if non-empty.
    public func snapshot() -> (width: Int, height: Int, rgba: Data, version: UInt64)? {
        lock.lock()
        defer { lock.unlock() }
        guard width > 0, height > 0, rgba.count == width * height * 4 else { return nil }
        return (width, height, rgba, version)
    }

    public func encodeOverlay(
        encoder: MTLRenderCommandEncoder,
        target: OutputConfig,
        viewport: CGSize,
        videoRect: CGRect,
        time: Double
    ) {
        _ = time
        guard viewport.width > 0, viewport.height > 0, videoRect.width > 0, videoRect.height > 0 else { return }

        lock.lock()
        let w = width
        let h = height
        let ver = version
        let pixels = rgba
        lock.unlock()

        guard w > 0, h > 0, pixels.count == w * h * 4 else {
            textureRing = Array(repeating: TextureSlot(), count: 3)
            ringIndex = 0
            uploadedVersion = 0
            return
        }

        let ctx = MetalContext.shared
        if uploadedVersion != ver {
            ringIndex = (ringIndex + 1) % textureRing.count
            if textureRing[ringIndex].texture == nil ||
                textureRing[ringIndex].width != w ||
                textureRing[ringIndex].height != h {
                let desc = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: .rgba8Unorm,
                    width: w,
                    height: h,
                    mipmapped: false
                )
                desc.storageMode = .shared
                desc.usage = [.shaderRead]
                textureRing[ringIndex].texture = ctx.device.makeTexture(descriptor: desc)
                textureRing[ringIndex].width = w
                textureRing[ringIndex].height = h
            }
            if let slotTex = textureRing[ringIndex].texture {
                pixels.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    slotTex.replace(
                        region: MTLRegionMake2D(0, 0, w, h),
                        mipmapLevel: 0,
                        withBytes: base,
                        bytesPerRow: w * 4
                    )
                }
                uploadedVersion = ver
            }
        }

        guard let tex = textureRing[ringIndex].texture else { return }

        guard let pipe = try? ctx.overlayPipeline(format: target.pixelFormat) else { return }
        let vpW = Double(viewport.width)
        let vpH = Double(viewport.height)
        var ndcRect = SIMD4<Float>(
            Float(Double(videoRect.minX) / vpW * 2.0 - 1.0),
            Float(Double(videoRect.minY) / vpH * 2.0 - 1.0),
            Float(Double(videoRect.maxX) / vpW * 2.0 - 1.0),
            Float(Double(videoRect.maxY) / vpH * 2.0 - 1.0)
        )
        var gain: Float = 1.0
        encoder.setRenderPipelineState(pipe)
        encoder.setVertexBytes(&ndcRect, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
        encoder.setFragmentTexture(tex, index: 0)
        encoder.setFragmentBytes(&gain, length: MemoryLayout<Float>.stride, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    }
}
