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
    case programChanged(generation: UInt64)
    case selectAudio(Int, generation: UInt64 = 0)
    case selectSubtitle(Int?, generation: UInt64 = 0)
    case jumpTitle(Int, generation: UInt64)

    public var programGeneration: UInt64? {
        switch self {
        case .programChanged(let generation),
             .jumpTitle(_, let generation),
             .selectAudio(_, let generation),
             .selectSubtitle(_, let generation):
            return generation
        }
    }
}

/// Protocol implemented by interactive disc sources (Blu-ray and DVD) to expose menu state,
/// overlay rendering, and user input routing.
public protocol DiscMenuController: AnyObject, Sendable {
    var isInMenu: Bool { get }
    var hasInteractiveMenus: Bool { get }
    var hasPendingProgramSwitch: Bool { get }
    var menuStatusText: String { get }
    var overlay: DiscMenuOverlay { get }
    var programGeneration: UInt64 { get }
    var onProgramChange: ((DiscNavigationAction) -> Void)? { get set }

    func sendKey(_ key: DiscMenuKey)
    func mouseMoved(normalizedX: Double, normalizedY: Double)
    func mouseClicked(normalizedX: Double, normalizedY: Double)
    func openTopMenu()
    func openPopupMenu()
    func updatePresentationPTS(_ seconds: Double)
    func prepareForProgramSwitch()
    func resumeAfterProbeTimeout()
    func onPlaybackEnded()
}

public extension DiscMenuController {
    var hasPendingProgramSwitch: Bool { false }
    var programGeneration: UInt64 { 0 }
    func updatePresentationPTS(_ seconds: Double) {}
    func prepareForProgramSwitch() {}
    func resumeAfterProbeTimeout() {}
    func onPlaybackEnded() {}
}

/// Rotation and flip transform applied identically to overlay rendering and pointer hit-testing.
public struct DiscOverlayTransform: Sendable, Equatable {
    public var rotation: Int
    public var flipH: Bool
    public var flipV: Bool

    public static let identity = DiscOverlayTransform(rotation: 0, flipH: false, flipV: false)

    public init(rotation: Int = 0, flipH: Bool = false, flipV: Bool = false) {
        self.rotation = rotation
        self.flipH = flipH
        self.flipV = flipV
    }

    public var normalizedRotation: Int {
        let r = ((rotation % 360) + 360) % 360
        switch r {
        case 90, 180, 270: return r
        default: return 0
        }
    }

    public var isIdentity: Bool {
        normalizedRotation == 0 && !flipH && !flipV
    }

    /// Maps normalized screen coordinates inside `videoRect` (`(0,0)` top-left, `(1,1)` bottom-right)
    /// to normalized overlay canvas coordinates, matching `videoVertex` UV mapping in `video.metal`.
    public func mapNormalizedPoint(x: Double, y: Double) -> (x: Double, y: Double) {
        var sx = min(max(x, 0.0), 1.0)
        var sy = min(max(y, 0.0), 1.0)
        if flipH { sx = 1.0 - sx }
        if flipV { sy = 1.0 - sy }
        switch normalizedRotation {
        case 90: return (sy, 1.0 - sx)
        case 180: return (1.0 - sx, 1.0 - sy)
        case 270: return (1.0 - sy, sx)
        default: return (sx, sy)
        }
    }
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
    private struct OverlayVideoVertexParams {
        var rect: SIMD4<Float>
        var rotation: Int32
        var flipH: Int32
        var flipV: Int32
        var pad2: Int32 = 0
    }

    private let lock = NSLock()
    private var width: Int = 0
    private var height: Int = 0
    private var rgba: Data = Data()
    private var version: UInt64 = 0
    private var _transform: DiscOverlayTransform = .identity

    private struct TextureSlot {
        var texture: MTLTexture?
        var width: Int = 0
        var height: Int = 0
    }

    // Render-thread 3-texture ring buffer synchronized via commandBuffer completion + semaphore
    // so CPU never mutates a .shared texture still in flight on GPU.
    private var textureRing: [TextureSlot] = Array(repeating: TextureSlot(), count: 3)
    private(set) var ringIndex: Int = 0
    private(set) var uploadedVersion: UInt64 = 0
    public private(set) var lastPresentedVersion: UInt64 = 0
    private let slotSemaphore = DispatchSemaphore(value: 3)
    private let slotLock = NSLock()
    private var inFlightCounts: [Int] = [0, 0, 0]
    var slotWaitTimeout: DispatchTimeInterval = .milliseconds(250)
    private(set) var skippedUploadCount: Int = 0

    public init() {}

    /// Display transform (rotation/flip) applied when rendering and when mapping pointer coordinates.
    public var transform: DiscOverlayTransform {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _transform
        }
        set {
            lock.lock()
            _transform = newValue
            lock.unlock()
        }
    }

    /// Maps normalized screen coordinates inside `videoRect` into overlay canvas coordinates.
    public func mapScreenPointToCanvas(normalizedX: Double, normalizedY: Double) -> (x: Double, y: Double) {
        transform.mapNormalizedPoint(x: normalizedX, y: normalizedY)
    }

    /// Number of texture ring slots currently referenced by in-flight GPU command buffers.
    public var gpuInFlightCount: Int {
        slotLock.lock()
        defer { slotLock.unlock() }
        return inFlightCounts.reduce(0, +)
    }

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
        encodeOverlay(
            encoder: encoder,
            commandBuffer: nil,
            target: target,
            viewport: viewport,
            videoRect: videoRect,
            time: time,
            transform: nil
        )
    }

    /// Encodes the menu overlay with optional GPU completion tracking and rotation/flip transform.
    public func encodeOverlay(
        encoder: MTLRenderCommandEncoder,
        commandBuffer: MTLCommandBuffer?,
        target: OutputConfig,
        viewport: CGSize,
        videoRect: CGRect,
        time: Double,
        transform overrideTransform: DiscOverlayTransform? = nil
    ) {
        _ = time
        guard viewport.width > 0, viewport.height > 0, videoRect.width > 0, videoRect.height > 0 else { return }

        lock.lock()
        let w = width
        let h = height
        let ver = version
        let pixels = rgba
        let activeTransform = overrideTransform ?? _transform
        lock.unlock()

        guard w > 0, h > 0, pixels.count == w * h * 4 else {
            slotLock.lock()
            let anyInFlight = inFlightCounts.contains { $0 > 0 }
            slotLock.unlock()
            if !anyInFlight {
                textureRing = Array(repeating: TextureSlot(), count: 3)
                ringIndex = 0
                uploadedVersion = 0
            }
            lastPresentedVersion = ver
            return
        }

        let ctx = MetalContext.shared
        var acquiredSemaphore = false
        if uploadedVersion != ver {
            if commandBuffer != nil {
                acquiredSemaphore = (slotSemaphore.wait(timeout: .now() + slotWaitTimeout) == .success)
            }
            if let freeSlot = nextAvailableSlotIndex() {
                ringIndex = freeSlot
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
                    lastPresentedVersion = ver
                }
            } else {
                // All 3 ring slots are still in flight on GPU: skip this upload without mutating
                // any GPU-sampled texture, keep the last committed slot, and retry next frame.
                if acquiredSemaphore {
                    slotSemaphore.signal()
                    acquiredSemaphore = false
                }
                skippedUploadCount += 1
            }
        } else {
            lastPresentedVersion = ver
        }

        let slotIdx = ringIndex
        guard let tex = textureRing[slotIdx].texture else {
            if acquiredSemaphore { slotSemaphore.signal() }
            return
        }

        if let commandBuffer {
            slotLock.lock()
            inFlightCounts[slotIdx] += 1
            slotLock.unlock()
            let signalSem = acquiredSemaphore
            commandBuffer.addCompletedHandler { [weak self] _ in
                guard let self else { return }
                self.slotLock.lock()
                if self.inFlightCounts[slotIdx] > 0 {
                    self.inFlightCounts[slotIdx] -= 1
                }
                self.slotLock.unlock()
                if signalSem {
                    self.slotSemaphore.signal()
                }
            }
        } else if acquiredSemaphore {
            slotSemaphore.signal()
        }

        let vpW = Double(viewport.width)
        let vpH = Double(viewport.height)
        var ndcRect = SIMD4<Float>(
            Float(Double(videoRect.minX) / vpW * 2.0 - 1.0),
            Float(Double(videoRect.minY) / vpH * 2.0 - 1.0),
            Float(Double(videoRect.maxX) / vpW * 2.0 - 1.0),
            Float(Double(videoRect.maxY) / vpH * 2.0 - 1.0)
        )
        var gain: Float = 1.0
        if activeTransform.isIdentity {
            guard let pipe = try? ctx.overlayPipeline(format: target.pixelFormat) else { return }
            encoder.setRenderPipelineState(pipe)
            encoder.setVertexBytes(&ndcRect, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
        } else {
            guard let pipe = try? ctx.overlayPipeline(
                format: target.pixelFormat,
                vertex: "videoVertex",
                fragment: "overlayFragment"
            ) else { return }
            var params = OverlayVideoVertexParams(
                rect: ndcRect,
                rotation: Int32(activeTransform.normalizedRotation),
                flipH: activeTransform.flipH ? 1 : 0,
                flipV: activeTransform.flipV ? 1 : 0
            )
            encoder.setRenderPipelineState(pipe)
            encoder.setVertexBytes(&params, length: MemoryLayout<OverlayVideoVertexParams>.stride, index: 0)
        }
        encoder.setFragmentTexture(tex, index: 0)
        encoder.setFragmentBytes(&gain, length: MemoryLayout<Float>.stride, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    }

    private func nextAvailableSlotIndex() -> Int? {
        slotLock.lock()
        defer { slotLock.unlock() }
        for step in 1...textureRing.count {
            let candidate = (ringIndex + step) % textureRing.count
            if inFlightCounts[candidate] == 0 {
                return candidate
            }
        }
        return nil
    }
}
