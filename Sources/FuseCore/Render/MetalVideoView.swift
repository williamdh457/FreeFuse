import AppKit
import AVFoundation
import Metal
import QuartzCore

public enum VideoGravity: String, Sendable, CaseIterable {
    case fit, fill, stretch
}

public enum AspectOverride: String, Sendable, CaseIterable {
    case auto, r4x3 = "4:3", r16x10 = "16:10", r16x9 = "16:9", r185 = "1.85:1", r200 = "2.00:1"
    case r21x9 = "2.35:1", r239 = "2.39:1", r240 = "2.40:1", r36x10 = "36:10"
    public var ratio: Double? {
        switch self {
        case .auto: return nil
        case .r16x9: return 16.0 / 9
        case .r4x3: return 4.0 / 3
        case .r16x10: return 16.0 / 10
        case .r185: return 1.85
        case .r200: return 2.0
        case .r21x9: return 2.35
        case .r239: return 2.39
        case .r240: return 2.40
        case .r36x10: return 3.6
        }
    }
}

/// Draws extra layers (subtitles, OSD) on top of the video inside the same render pass.
public protocol VideoOverlayRenderer: AnyObject {
    func encodeOverlay(encoder: MTLRenderCommandEncoder, target: OutputConfig, viewport: CGSize, videoRect: CGRect, time: Double)
}

public struct VideoDisplayDiagnostics: Codable, Sendable {
    public var nominalRefreshHz: Double
    public var callbackCount: Int
    public var currentHeadroom: Double
    public var potentialHeadroom: Double
    public var referenceHeadroom: Double
    public var metalSurfaceColorSpace: String?
    public var metalSurfaceRequestsEDR: Bool?
    public var systemLayerHosted: Bool
    public var lastRenderCPUMilliseconds: Double
    public var lastDrawableWaitMilliseconds: Double
    public var lastRenderGPUMilliseconds: Double
}

/// CAMetalLayer-backed view that presents FuseCore frames on vsync, switching SDR / EDR per content.
public final class MetalVideoView: NSView, CALayerDelegate {
    public var engine: PlayerEngine? { didSet { needsRedraw = true; lastReportedOutput = nil; reportVideoOutput() } }
    /// When true (default) the view hosts the engine's system sample-buffer layer and reports display capabilities,
    /// so HEVC HDR10/DV can be routed to AVSampleBufferDisplayLayer. Set false to force Metal-only hosting.
    public var allowsSystemVideoLayer = true { didSet { lastReportedOutput = nil; reportVideoOutput() } }
    private weak var hostedSystemLayer: AVSampleBufferDisplayLayer?
    private var lastReportedOutput: VideoOutputCapabilities?
    private var screenObservers: [NSObjectProtocol] = []
    public let renderer = VideoRenderer()
    public var gravity: VideoGravity = .fit { didSet { needsRedraw = true } }
    public var aspect: AspectOverride = .auto { didSet { needsRedraw = true } }
    public var zoom: Double = 1 { didSet { needsRedraw = true } }
    /// Infuse "Vertical Shift": -1…1 fraction of the free space above/below the picture.
    public var verticalShift: Double = 0 { didSet { needsRedraw = true } }
    public var overlays: [VideoOverlayRenderer] = [] { didSet { needsRedraw = true } }
    public var upscale: UpscaleMode = .auto { didSet { needsRedraw = true } }
    public var ambient: AmbientMode = .off { didSet { needsRedraw = true } }
    public var postProcess = PostProcessSettings() {
        didSet {
            needsRedraw = true
            let oldPath = oldValue.customShaderPath?.isEmpty == false ? oldValue.customShaderPath : nil
            let newPath = postProcess.customShaderPath?.isEmpty == false ? postProcess.customShaderPath : nil
            if !postProcess.isActive || (oldPath != nil && newPath == nil) {
                shaderPipeline.clearCustomShader()
            }
            if oldValue.isActive != postProcess.isActive {
                onPostProcessActiveChange?(postProcess.isActive)
            }
        }
    }
    public var onPostProcessActiveChange: ((Bool) -> Void)?
    public var onCustomShaderStateChange: ((String?) -> Void)?
    public var lastCustomShaderError: String? { shaderPipeline.lastCustomShaderError }
    public private(set) var isUpscaling = false
    private let enhancer = VideoEnhancer()
    private let shaderPipeline = ShaderPipeline()
    private var postSrcTex: MTLTexture?
    public var onFrame: ((VideoFrame) -> Void)?
    public private(set) var displayFPS: Double = 0
    public private(set) var displayCallbacks = 0
    public private(set) var lastRenderCPUMilliseconds: Double = 0
    public private(set) var lastRenderGPUMilliseconds: Double = 0
    public private(set) var lastDrawableWaitMilliseconds: Double = 0
    public private(set) var lastConfig: OutputConfig?
    public private(set) var videoRect: CGRect = .zero

    private var metalLayer: CAMetalLayer { layer as! CAMetalLayer }
    private var link: CADisplayLink?
    private var needsRedraw = true
    private var lastFrameID: ObjectIdentifier?
    private var lastHeadroom: Double = 1
    private var lastDrawTime: CFTimeInterval = 0
    private var lastOverlayIDs: [ObjectIdentifier] = []
    private var lastOverlayVersions: [ObjectIdentifier: UInt64] = [:]

    public override init(frame: NSRect) { super.init(frame: frame); setup() }
    public required init?(coder: NSCoder) { super.init(coder: coder); setup() }

    public override func makeBackingLayer() -> CALayer {
        let l = CAMetalLayer()
        l.device = MetalContext.shared.device
        l.framebufferOnly = true
        l.pixelFormat = .bgra8Unorm
        l.isOpaque = true
        l.backgroundColor = NSColor.black.cgColor
        l.maximumDrawableCount = 3
        l.displaySyncEnabled = true
        l.delegate = self
        return l
    }

    private func setup() {
        wantsLayer = true
        layerContentsRedrawPolicy = .duringViewResize
        shaderPipeline.onCustomShaderStateChange = { [weak self] err in
            DispatchQueue.main.async {
                guard let self else { return }
                self.needsRedraw = true
                self.onCustomShaderStateChange?(err)
            }
        }
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        link?.invalidate(); link = nil
        screenObservers.forEach(NotificationCenter.default.removeObserver); screenObservers = []
        guard let window else { return }
        let center = NotificationCenter.default
        for (name, object) in [(NSWindow.didChangeScreenNotification, window as AnyObject?),
                               (NSApplication.didChangeScreenParametersNotification, nil),
                               (AVPlayer.eligibleForHDRPlaybackDidChangeNotification, nil)] {
            screenObservers.append(center.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.reportVideoOutput() }
            })
        }
        reportVideoOutput()
        let l = displayLink(target: self, selector: #selector(step(_:)))
        let refresh = Float(max(1, window.screen?.maximumFramesPerSecond ?? 60))
        l.preferredFrameRateRange = CAFrameRateRange(minimum: min(60, refresh), maximum: refresh, preferred: refresh)
        l.add(to: .main, forMode: .common)
        link = l
    }

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateDrawableSize(); needsRedraw = true
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableSize(); needsRedraw = true
    }

    private func updateDrawableSize() {
        let scale = window?.backingScaleFactor ?? 2
        metalLayer.contentsScale = scale
        metalLayer.drawableSize = CGSize(width: max(1, bounds.width * scale), height: max(1, bounds.height * scale))
    }

    public func setNeedsRedraw() { needsRedraw = true }

    public var displayCaps: DisplayCapabilities {
        let screen = window?.screen
        let potential = Double(screen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1)
        let current = Double(screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1)
        // Potential decides whether to opt in; current decides how much light can be rendered now.
        // Using potential until opt-in overestimates the first frame, and disabling EDR at current=1
        // creates a feedback loop between P3/EDR and sRGB/SDR during the system's ramp.
        return DisplayCapabilities(headroom: current, edrAllowed: potential > 1.01)
    }

    /// Presentation facts, not a measurement of physical luminance or a Dolby certification.
    public var diagnostics: VideoDisplayDiagnostics {
        let screen = window?.screen
        return VideoDisplayDiagnostics(nominalRefreshHz: displayFPS, callbackCount: displayCallbacks,
            currentHeadroom: displayCaps.headroom,
            potentialHeadroom: Double(screen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1),
            referenceHeadroom: Double(screen?.maximumReferenceExtendedDynamicRangeColorComponentValue ?? 0),
            metalSurfaceColorSpace: lastConfig?.colorSpaceName, metalSurfaceRequestsEDR: lastConfig?.wantsEDR,
            systemLayerHosted: hostedSystemLayer != nil, lastRenderCPUMilliseconds: lastRenderCPUMilliseconds,
            lastDrawableWaitMilliseconds: lastDrawableWaitMilliseconds, lastRenderGPUMilliseconds: lastRenderGPUMilliseconds)
    }

    @objc private func step(_ l: CADisplayLink) {
        guard let engine else { return }
        displayCallbacks += 1
        if l.duration > 0 { displayFPS = 1 / l.duration }
        let lead = max(0, l.targetTimestamp - CACurrentMediaTime())
        let t = engine.clock.time + lead * Double(engine.clock.rate)
        let tol = l.duration > 0 ? min(0.008, l.duration * 0.45) : 0.002
        let epochBefore = engine.renderEpoch
        let (frame, changed) = engine.presenter.frame(for: t, force: !engine.clock.isRunning, tolerance: tol)
        engine.tick()
        hostSystemLayer(engine.systemVideo)
        guard let frame, engine.renderEpoch == epochBefore else { return }
        let caps = displayCaps
        if abs(caps.headroom - lastHeadroom) > 0.01 { lastHeadroom = caps.headroom; needsRedraw = true }
        var overlayNeedsDraw = false
        let currentOverlayIDs = overlays.map { ObjectIdentifier($0) }
        if currentOverlayIDs != lastOverlayIDs {
            overlayNeedsDraw = true
        }
        var preDrawDiscVersions: [ObjectIdentifier: UInt64] = [:]
        for o in overlays {
            if let disc = o as? DiscMenuOverlay {
                let id = ObjectIdentifier(disc)
                let version = disc.currentVersion
                preDrawDiscVersions[id] = version
                let lastPresentedVersion = disc.isEmpty ? lastOverlayVersions[id] : disc.uploadedVersion
                if lastOverlayVersions[id] != version || lastPresentedVersion != version {
                    overlayNeedsDraw = true
                }
            } else if engine.clock.isRunning {
                overlayNeedsDraw = true
            }
        }
        if changed || needsRedraw || overlayNeedsDraw {
            if draw(frame, caps: caps, time: t, expectedEpoch: epochBefore) {
                lastOverlayIDs = currentOverlayIDs
                var updatedVersions = lastOverlayVersions.filter { currentOverlayIDs.contains($0.key) }
                for o in overlays {
                    guard let disc = o as? DiscMenuOverlay else { continue }
                    let id = ObjectIdentifier(disc)
                    if disc.isEmpty {
                        updatedVersions[id] = preDrawDiscVersions[id] ?? disc.currentVersion
                    } else {
                        updatedVersions[id] = disc.uploadedVersion
                    }
                }
                lastOverlayVersions = updatedVersions
                if changed { onFrame?(frame) }
            }
        }
    }

    @discardableResult
    private func draw(_ frame: VideoFrame, caps: DisplayCapabilities, time: Double, expectedEpoch: UInt64) -> Bool {
        let started = CACurrentMediaTime()
        defer { lastRenderCPUMilliseconds = (CACurrentMediaTime() - started) * 1000 }
        guard let targetEngine = engine, targetEngine.renderEpoch == expectedEpoch else { return false }
        renderer.settings = targetEngine.renderSettings
        let cfg = renderer.outputConfig(for: frame.color, display: caps)
        if cfg != lastConfig {
            metalLayer.pixelFormat = cfg.pixelFormat
            metalLayer.colorspace = cfg.colorSpace
            metalLayer.wantsExtendedDynamicRangeContent = cfg.wantsEDR
            lastConfig = cfg
        }
        let drawableStarted = CACurrentMediaTime()
        guard let drawable = metalLayer.nextDrawable() else { return false }
        lastDrawableWaitMilliseconds = (CACurrentMediaTime() - drawableStarted) * 1000
        let ctx = MetalContext.shared
        guard let cb = ctx.queue.makeCommandBuffer() else { return false }
        let ds = metalLayer.drawableSize
        let displaySize = renderer.effectiveDisplaySize(for: frame)
        let rect = fitRect(content: displaySize, in: ds)
        videoRect = rect
        func ndc(_ r: CGRect) -> SIMD4<Float> {
            SIMD4(Float(r.minX / ds.width * 2 - 1), Float(r.minY / ds.height * 2 - 1), Float(r.maxX / ds.width * 2 - 1), Float(r.maxY / ds.height * 2 - 1))
        }
        var keep: [Any] = []
        // pre-passes (outside the drawable pass)
        let up = enhancer.shouldUpscale(upscale, source: displaySize, target: rect.size)
        let upTex = up ? enhancer.upscale(frame, renderer: renderer, cfg: cfg, caps: caps, target: rect.size, cb: cb, keep: &keep) : nil
        let upFELApplied = (upTex != nil) ? renderer.lastEncodeFELApplied : false
        isUpscaling = upTex != nil
        let letterboxed = rect.width < ds.width - 2 || rect.height < ds.height - 2
        let ambTex = (ambient != .off && letterboxed) ? enhancer.ambientSource(frame, renderer: renderer, cfg: cfg, caps: caps, cb: cb, keep: &keep) : nil

        var postTex: MTLTexture?
        var postPreFELApplied = false
        if postProcess.isActive {
            let postInput: MTLTexture?
            var prePassSucceeded = false
            if let upTex {
                postInput = upTex
                prePassSucceeded = true
                postPreFELApplied = upFELApplied
            } else {
                let pw = max(1, min(Int(rect.width.rounded()), 4096))
                let ph = max(1, min(Int(rect.height.rounded()), 4096))
                if postSrcTex == nil || postSrcTex!.width != pw || postSrcTex!.height != ph || postSrcTex!.pixelFormat != cfg.pixelFormat {
                    let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: cfg.pixelFormat, width: pw, height: ph, mipmapped: false)
                    td.usage = [.renderTarget, .shaderRead]; td.storageMode = .private
                    postSrcTex = ctx.device.makeTexture(descriptor: td)
                }
                if let srcTex = postSrcTex {
                    let prp = MTLRenderPassDescriptor()
                    prp.colorAttachments[0].texture = srcTex
                    prp.colorAttachments[0].loadAction = .dontCare
                    prp.colorAttachments[0].storeAction = .store
                    if let penc = cb.makeRenderCommandEncoder(descriptor: prp) {
                        do {
                            let result = try renderer.encodeStatus(frame, encoder: penc, target: cfg, display: caps, rect: SIMD4(-1, -1, 1, 1))
                            if result.didEncode {
                                keep += result.keep
                                prePassSucceeded = true
                                postPreFELApplied = renderer.lastEncodeFELApplied
                            }
                        } catch {
                            NSLog("post-src render error \(error)")
                        }
                        penc.endEncoding()
                    }
                }
                postInput = prePassSucceeded ? postSrcTex : nil
            }
            if prePassSucceeded, let postInput {
                let workingSpace = PostWorkingSpace.from(outputConfig: cfg, displayHeadroom: caps.headroom)
                postTex = shaderPipeline.process(
                    sourceTexture: postInput,
                    targetFormat: cfg.pixelFormat,
                    settings: postProcess,
                    workingSpace: workingSpace,
                    commandBuffer: cb
                )
            }
        }

        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = drawable.texture
        rp.colorAttachments[0].loadAction = .clear
        rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
        rp.colorAttachments[0].storeAction = .store
        guard let enc = cb.makeRenderCommandEncoder(descriptor: rp) else { return false }
        if let amb = ambTex { _ = enhancer.drawTexture(amb, encoder: enc, format: cfg.pixelFormat, rect: SIMD4(-1, -1, 1, 1), gain: ambient.intensity) }
        var drewMain = false
        var mainFELApplied = false
        if let postTex {
            if shaderPipeline.renderToDrawable(texture: postTex, encoder: enc, format: cfg.pixelFormat, rect: ndc(rect)) {
                drewMain = true
                mainFELApplied = postPreFELApplied
            }
        }
        if !drewMain, let upTex {
            if enhancer.drawTexture(upTex, encoder: enc, format: cfg.pixelFormat, rect: ndc(rect), gain: 1) {
                drewMain = true
                mainFELApplied = upFELApplied
            }
        }
        if !drewMain {
            do {
                let result = try renderer.encodeStatus(frame, encoder: enc, target: cfg, display: caps, rect: ndc(rect))
                if result.didEncode {
                    keep += result.keep
                    drewMain = true
                    mainFELApplied = renderer.lastEncodeFELApplied
                }
            } catch {
                NSLog("render error \(error)")
            }
        }
        for o in overlays {
            if let disc = o as? DiscMenuOverlay {
                disc.encodeOverlay(encoder: enc, commandBuffer: cb, target: cfg, viewport: ds, videoRect: rect, time: time)
            } else {
                o.encodeOverlay(encoder: enc, target: cfg, viewport: ds, videoRect: rect, time: time)
            }
        }
        enc.endEncoding()
        let canAttributeFEL = targetEngine.renderEpoch == expectedEpoch
        let appliedFEL = canAttributeFEL ? mainFELApplied : false
        cb.addCompletedHandler { [weak self, weak targetEngine] completed in
            _ = keep
            let milliseconds = max(0, completed.gpuEndTime - completed.gpuStartTime) * 1000
            if canAttributeFEL {
                targetEngine?.setLastFrameFELApplied(completed.status == .completed ? appliedFEL : false, forEpoch: expectedEpoch)
            }
            DispatchQueue.main.async { self?.lastRenderGPUMilliseconds = milliseconds }
        }
        needsRedraw = false
        cb.present(drawable)
        cb.commit()
        return true
    }

    /// Pushes public-API display capabilities to the engine; it re-routes only when they actually change.
    private func reportVideoOutput() {
        guard let engine else { return }
        let caps = VideoOutputCapabilities.probe(screen: window?.screen, systemLayerAvailable: allowsSystemVideoLayer)
        guard caps != lastReportedOutput else { return }
        lastReportedOutput = caps
        engine.updateVideoOutput(caps)
    }

    /// Keeps the system sample-buffer layer (when the engine chose it) above the Metal layer, placed with the same
    /// gravity/aspect/zoom/shift rules as the Metal picture.
    private func hostSystemLayer(_ system: SystemVideoRenderer?) {
        let target = system?.displayLayer
        CATransaction.begin(); CATransaction.setDisableActions(true); defer { CATransaction.commit() }
        if hostedSystemLayer !== target {
            hostedSystemLayer?.removeFromSuperlayer()
            if let target {
                target.backgroundColor = NSColor.black.cgColor
                target.videoGravity = .resize
                layer?.addSublayer(target)
                clearDrawable()   // letterbox areas must not keep the last Metal picture
            }
            hostedSystemLayer = target; needsRedraw = true
        }
        guard let target, let system else { return }
        let rect = fitRect(content: system.displaySize, in: bounds.size)
        if target.frame != rect { target.frame = rect }
    }

    private func clearDrawable() {
        guard let drawable = metalLayer.nextDrawable(), let cb = MetalContext.shared.queue.makeCommandBuffer() else { return }
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = drawable.texture
        rp.colorAttachments[0].loadAction = .clear
        rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
        rp.colorAttachments[0].storeAction = .store
        cb.makeRenderCommandEncoder(descriptor: rp)?.endEncoding()
        cb.present(drawable); cb.commit()
    }

    /// Video rectangle in drawable pixels (origin bottom-left, matching NDC).
    public func fitRect(content: CGSize, in size: CGSize) -> CGRect {
        guard content.width > 0, content.height > 0 else { return CGRect(origin: .zero, size: size) }
        let ar = aspect.ratio ?? Double(content.width / content.height)
        var w: Double, h: Double
        switch gravity {
        case .stretch: w = size.width; h = size.height
        case .fit:
            if size.width / size.height > ar { h = size.height; w = h * ar } else { w = size.width; h = w / ar }
        case .fill:
            if size.width / size.height > ar { w = size.width; h = w / ar } else { h = size.height; w = h * ar }
        }
        w *= zoom; h *= zoom
        let shift = (size.height - h) / 2 * min(1, max(-1, verticalShift)) + (abs(size.height - h) < 1 ? size.height * verticalShift * 0.25 : 0)
        return CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2 + shift, width: w, height: h)
    }

    deinit { link?.invalidate(); screenObservers.forEach(NotificationCenter.default.removeObserver) }
}
