import AppKit
import AVFoundation
import Metal
import MetalPerformanceShaders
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
    public var windowIsVisible: Bool
    public var windowOcclusionStateRaw: UInt

    public init(
        nominalRefreshHz: Double,
        callbackCount: Int,
        currentHeadroom: Double,
        potentialHeadroom: Double,
        referenceHeadroom: Double,
        metalSurfaceColorSpace: String?,
        metalSurfaceRequestsEDR: Bool?,
        systemLayerHosted: Bool,
        lastRenderCPUMilliseconds: Double,
        lastDrawableWaitMilliseconds: Double,
        lastRenderGPUMilliseconds: Double,
        windowIsVisible: Bool = false,
        windowOcclusionStateRaw: UInt = 0
    ) {
        self.nominalRefreshHz = nominalRefreshHz
        self.callbackCount = callbackCount
        self.currentHeadroom = currentHeadroom
        self.potentialHeadroom = potentialHeadroom
        self.referenceHeadroom = referenceHeadroom
        self.metalSurfaceColorSpace = metalSurfaceColorSpace
        self.metalSurfaceRequestsEDR = metalSurfaceRequestsEDR
        self.systemLayerHosted = systemLayerHosted
        self.lastRenderCPUMilliseconds = lastRenderCPUMilliseconds
        self.lastDrawableWaitMilliseconds = lastDrawableWaitMilliseconds
        self.lastRenderGPUMilliseconds = lastRenderGPUMilliseconds
        self.windowIsVisible = windowIsVisible
        self.windowOcclusionStateRaw = windowOcclusionStateRaw
    }

    private enum CodingKeys: String, CodingKey {
        case nominalRefreshHz
        case callbackCount
        case currentHeadroom
        case potentialHeadroom
        case referenceHeadroom
        case metalSurfaceColorSpace
        case metalSurfaceRequestsEDR
        case systemLayerHosted
        case lastRenderCPUMilliseconds
        case lastDrawableWaitMilliseconds
        case lastRenderGPUMilliseconds
        case windowIsVisible
        case windowOcclusionStateRaw
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.nominalRefreshHz = try container.decode(Double.self, forKey: .nominalRefreshHz)
        self.callbackCount = try container.decode(Int.self, forKey: .callbackCount)
        self.currentHeadroom = try container.decode(Double.self, forKey: .currentHeadroom)
        self.potentialHeadroom = try container.decode(Double.self, forKey: .potentialHeadroom)
        self.referenceHeadroom = try container.decode(Double.self, forKey: .referenceHeadroom)
        self.metalSurfaceColorSpace = try container.decodeIfPresent(String.self, forKey: .metalSurfaceColorSpace)
        self.metalSurfaceRequestsEDR = try container.decodeIfPresent(Bool.self, forKey: .metalSurfaceRequestsEDR)
        self.systemLayerHosted = try container.decode(Bool.self, forKey: .systemLayerHosted)
        self.lastRenderCPUMilliseconds = try container.decode(Double.self, forKey: .lastRenderCPUMilliseconds)
        self.lastDrawableWaitMilliseconds = try container.decode(Double.self, forKey: .lastDrawableWaitMilliseconds)
        self.lastRenderGPUMilliseconds = try container.decode(Double.self, forKey: .lastRenderGPUMilliseconds)
        self.windowIsVisible = try container.decodeIfPresent(Bool.self, forKey: .windowIsVisible) ?? false
        self.windowOcclusionStateRaw = try container.decodeIfPresent(UInt.self, forKey: .windowOcclusionStateRaw) ?? 0
    }
}

/// CAMetalLayer-backed view that presents FuseCore frames on vsync, switching SDR / EDR per content.
public final class MetalVideoView: NSView, CALayerDelegate {
    public var engine: PlayerEngine? {
        didSet {
            if engine !== oldValue {
                resetAutoCrop()
                resetHostedLayersForEngineChange()
            }
            needsRedraw = true
            lastReportedOutput = nil
            reportVideoOutput()
        }
    }
    /// When true (default) the view hosts the engine's system sample-buffer layer and reports display capabilities,
    /// so HEVC HDR10/DV can be routed to AVSampleBufferDisplayLayer. Set false to force Metal-only hosting.
    public var allowsSystemVideoLayer = true { didSet { lastReportedOutput = nil; reportVideoOutput() } }
    private weak var hostedSystemLayer: AVSampleBufferDisplayLayer?
    private var overlayMetalLayer: CAMetalLayer?
    private var lastOverlayConfig: OutputConfig?
    private var overlayHasPresentedContent = false
    private weak var lastKnownScreen: NSScreen?
    private var lastReportedOutput: VideoOutputCapabilities?
    private var screenObservers: [NSObjectProtocol] = []
    public let renderer = VideoRenderer()
    public var gravity: VideoGravity = .fit { didSet { needsRedraw = true } }
    public var aspect: AspectOverride = .auto { didSet { needsRedraw = true } }
    public var zoom: Double = 1 { didSet { needsRedraw = true } }
    /// Infuse "Vertical Shift": -1…1 fraction of the free space above/below the picture.
    public var verticalShift: Double = 0 { didSet { needsRedraw = true } }
    public var horizontalShift: Double = 0 { didSet { needsRedraw = true } }
    public var preferredPlaybackCadence: Double? { didSet { updateDisplayLinkCadence() } }
    public var autoCrop = false { didSet { if autoCrop != oldValue { resetAutoCrop() } } }
    private var cropGeneration = UUID()
    private var cropSampling = false
    private var cropSampleTime: CFTimeInterval = -.infinity
    private var cropCandidate = AutoCropDetector.fullFrame
    private var cropCandidateCount = 0
    private var lastAutoCropEpoch: UInt64 = 0
    private var lastAutoCropFrameSerial: Int = -1
    private var lastAutoCropStereoMode: Stereo3DMode = .off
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
            if !postProcess.hasGeneralPasses && !hasActiveColorLUT {
                shaderPipeline.clearPostProcessErrorIfNeeded()
            }
            if oldValue.isActive != postProcess.isActive {
                onPostProcessActiveChange?(postProcess.isActive)
            }
            if oldValue.colorLUT != postProcess.colorLUT {
                loadColorLUT(postProcess.colorLUT)
            }
            if oldValue.colorLUTAmount != postProcess.colorLUTAmount {
                onColorLUTStateChange?(hasActiveColorLUT, colorLUTError)
            }
        }
    }
    public var onPostProcessActiveChange: ((Bool) -> Void)?
    public var onCustomShaderStateChange: ((String?) -> Void)?
    public var onPostProcessErrorChange: ((String?) -> Void)?
    public var onColorLUTStateChange: ((Bool, String?) -> Void)?
    public private(set) var colorLUTError: String?
    public var hasActiveColorLUT: Bool {
        loadedColorLUT != nil && postProcess.colorLUTAmount.isFinite && postProcess.colorLUTAmount > 0
    }
    private var loadedColorLUT: MetalCubeLUT?
    private var colorLUTTask: Task<Void, Never>?
    public var displayProfile: SDRDisplayProfileSelection? {
        didSet { if displayProfile != oldValue { reloadSelectedDisplayProfile() } }
    }
    public private(set) var displayProfileError: String?
    public var hasActiveDisplayProfile: Bool { displayProfilePass != nil && displayProfileError == nil }
    public var onDisplayProfileStateChange: ((String?) -> Void)?
    private var displayProfilePass: SDRDisplayProfilePass?
    private var displayProfileTask: Task<Void, Never>?
    private var taggedProfileID: String?
    public var lastCustomShaderError: String? { shaderPipeline.lastCustomShaderError }
    public var lastPostProcessError: String? { shaderPipeline.lastPostProcessError }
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
    private var lastPotentialHeadroom: Double = 1
    private var lastEDRAllowed: Bool = false
    private var lastGamut: DisplayGamut = .srgb
    private var lastReferenceHeadroom: Double = 0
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
        l.allowsNextDrawableTimeout = true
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
        shaderPipeline.onPostProcessErrorChange = { [weak self] err in
            DispatchQueue.main.async {
                guard let self else { return }
                self.onPostProcessErrorChange?(err)
            }
        }
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        link?.invalidate(); link = nil
        screenObservers.forEach(NotificationCenter.default.removeObserver); screenObservers = []
        guard let window else { return }
        if let s = window.screen { lastKnownScreen = s }
        let center = NotificationCenter.default
        for (name, object) in [(NSWindow.didChangeScreenNotification, window as AnyObject?),
                               (NSApplication.didChangeScreenParametersNotification, nil),
                               (AVPlayer.eligibleForHDRPlaybackDidChangeNotification, nil)] {
            screenObservers.append(center.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.needsRedraw = true
                    self?.reportVideoOutput()
                }
            })
        }
        reportVideoOutput()
        let l = displayLink(target: self, selector: #selector(step(_:)))
        link = l
        updateDisplayLinkCadence()
        l.add(to: .main, forMode: .common)
    }

    public func updateDisplayLinkCadence() {
        guard let link else { return }
        let maximum = Double(max(1, window?.screen?.maximumFramesPerSecond ?? 60))
        if let fps = preferredPlaybackCadence, fps.isFinite, fps > 0, maximum >= 100 {
            let multiple = (maximum / fps + 0.002).rounded(.down)
            let request = Float(min(maximum, max(min(60, maximum), fps * max(1, multiple))))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: request, maximum: request, preferred: request)
        } else {
            let refresh = Float(maximum)
            link.preferredFrameRateRange = CAFrameRateRange(minimum: min(60, refresh), maximum: refresh, preferred: refresh)
        }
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
        let drawableSize = CGSize(width: max(1, bounds.width * scale), height: max(1, bounds.height * scale))
        metalLayer.contentsScale = scale
        metalLayer.drawableSize = drawableSize
        if hostedSystemLayer != nil || overlayMetalLayer != nil {
            CATransaction.begin(); CATransaction.setDisableActions(true)
            if let systemLayer = hostedSystemLayer, let system = engine?.systemVideo {
                systemLayer.frame = fitRect(content: system.displaySize, in: bounds.size)
            }
            if let overlayMetalLayer {
                overlayMetalLayer.frame = bounds
                overlayMetalLayer.contentsScale = scale
                overlayMetalLayer.drawableSize = drawableSize
            }
            CATransaction.commit()
        }
    }

    public func setNeedsRedraw() { needsRedraw = true }

    public var displayCaps: DisplayCapabilities {
        if let s = window?.screen { lastKnownScreen = s }
        let screen = window?.screen ?? lastKnownScreen ?? NSScreen.main
        let potential = Double(screen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1)
        let current = Double(screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1)
        let reference = Double(screen?.maximumReferenceExtendedDynamicRangeColorComponentValue ?? 0)
        let gamut = Self.detectDisplayGamut(for: screen)
        // Potential decides whether to opt in; current decides how much light can be rendered now.
        // Using potential until opt-in overestimates the first frame, and disabling EDR at current=1
        // creates a feedback loop between P3/EDR and sRGB/SDR during the system's ramp.
        return DisplayCapabilities(headroom: current, edrAllowed: potential > 1.01, gamut: gamut,
                                   referenceHeadroom: reference, potentialHeadroom: potential)
    }

    static func detectDisplayGamut(for screen: NSScreen?) -> DisplayGamut {
        guard let screen else { return .srgb }
        if let cgCS = screen.colorSpace?.cgColorSpace {
            if let name = cgCS.name as String?, name.contains("2020") {
                return .bt2020
            }
            if screen.canRepresent(.p3) || cgCS.isWideGamutRGB {
                return .p3
            }
            return .srgb
        }
        return screen.canRepresent(.p3) ? .p3 : .srgb
    }

    /// Presentation facts, not a measurement of physical luminance or a Dolby certification.
    public var diagnostics: VideoDisplayDiagnostics {
        if let s = window?.screen { lastKnownScreen = s }
        let screen = window?.screen ?? lastKnownScreen ?? NSScreen.main
        return VideoDisplayDiagnostics(nominalRefreshHz: displayFPS, callbackCount: displayCallbacks,
            currentHeadroom: displayCaps.headroom,
            potentialHeadroom: Double(screen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1),
            referenceHeadroom: Double(screen?.maximumReferenceExtendedDynamicRangeColorComponentValue ?? 0),
            metalSurfaceColorSpace: lastConfig?.colorSpaceName, metalSurfaceRequestsEDR: lastConfig?.wantsEDR,
            systemLayerHosted: hostedSystemLayer != nil, lastRenderCPUMilliseconds: lastRenderCPUMilliseconds,
            lastDrawableWaitMilliseconds: lastDrawableWaitMilliseconds, lastRenderGPUMilliseconds: lastRenderGPUMilliseconds,
            windowIsVisible: window?.isVisible ?? false,
            windowOcclusionStateRaw: window?.occlusionState.rawValue ?? 0)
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
        engine.scheduleTick()
        hostSystemLayer(engine.systemVideo)
        if let system = engine.systemVideo {
            renderSystemLayerOverlays(engine: engine, system: system, time: t)
            return
        }
        guard let frame, engine.renderEpoch == epochBefore else { return }
        if autoCrop && engine.discMenu?.isInMenu != true {
            let resolvedStereo = renderer.resolvedStereo3DMode(for: frame)
            if epochBefore != lastAutoCropEpoch || frame.serial != lastAutoCropFrameSerial || resolvedStereo != lastAutoCropStereoMode {
                resetAutoCrop()
                lastAutoCropEpoch = epochBefore
                lastAutoCropFrameSerial = frame.serial
                lastAutoCropStereoMode = resolvedStereo
            }
            sampleCrop(frame, stereo3D: resolvedStereo)
        } else if renderer.sourceCrop != AutoCropDetector.fullFrame || cropSampling {
            resetAutoCrop()
        }
        let caps = displayCaps
        if abs(caps.headroom - lastHeadroom) > 0.01
            || abs(caps.potentialHeadroom - lastPotentialHeadroom) > 0.01
            || caps.edrAllowed != lastEDRAllowed
            || caps.gamut != lastGamut
            || abs(caps.referenceHeadroom - lastReferenceHeadroom) > 0.01 {
            lastHeadroom = caps.headroom
            lastPotentialHeadroom = caps.potentialHeadroom
            lastEDRAllowed = caps.edrAllowed
            lastGamut = caps.gamut
            lastReferenceHeadroom = caps.referenceHeadroom
            needsRedraw = true
        }
        var overlayNeedsDraw = false
        let currentOverlayIDs = overlays.map { ObjectIdentifier($0) }
        if currentOverlayIDs != lastOverlayIDs {
            overlayNeedsDraw = true
        }
        let ds = metalLayer.drawableSize
        let projectedRect = fitRect(content: renderer.effectiveDisplaySize(for: frame), in: ds)
        if overlays.contains(where: { $0 === engine.closedCaptions }) {
            engine.updateClosedCaptionOverlay(at: t, widescreen: projectedRect.width >= projectedRect.height * 1.5)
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
            } else if let sub = o as? SubtitleOverlay {
                if sub.prepareIfChanged(at: t, viewport: ds, videoRect: projectedRect) {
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
                    if let sub = o as? SubtitleOverlay {
                        sub.markPresented()
                        continue
                    }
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

    private func resetAutoCrop() {
        cropGeneration = UUID()
        cropSampling = false
        cropSampleTime = -.infinity
        cropCandidate = AutoCropDetector.fullFrame
        cropCandidateCount = 0
        renderer.sourceCrop = AutoCropDetector.fullFrame
        needsRedraw = true
    }

    private func sampleCrop(_ frame: VideoFrame, stereo3D: Stereo3DMode) {
        let now = CACurrentMediaTime()
        guard !cropSampling, now - cropSampleTime >= 0.5 else { return }
        cropSampling = true
        cropSampleTime = now
        let generation = cropGeneration
        let sampled = Task.detached(priority: .utility) { AutoCropDetector.detect(frame: frame, stereo3D: stereo3D) }
        Task { [weak self] in
            let candidate = await sampled.value
            guard let self, self.cropGeneration == generation, self.autoCrop else { return }
            self.cropSampling = false
            guard let candidate else { self.cropCandidateCount = 0; return }
            let prior = self.cropCandidate
            let stable = abs(candidate.minX - prior.minX) < 0.004 && abs(candidate.minY - prior.minY) < 0.004
                && abs(candidate.maxX - prior.maxX) < 0.004 && abs(candidate.maxY - prior.maxY) < 0.004
            if !stable { self.cropCandidate = candidate; self.cropCandidateCount = 0 }
            self.cropCandidateCount = min(3, self.cropCandidateCount + 1)
            if self.cropCandidateCount == 3, self.renderer.sourceCrop != self.cropCandidate {
                self.renderer.sourceCrop = self.cropCandidate
                self.needsRedraw = true
            }
        }
    }

    private func loadColorLUT(_ selection: CubeLUTSelection?) {
        colorLUTTask?.cancel()
        loadedColorLUT = nil
        colorLUTError = nil
        onColorLUTStateChange?(false, nil)
        guard let selection else { return }
        colorLUTTask = Task { [weak self] in
            let result = await Task.detached(priority: .utility) {
                Result {
                    let context = MetalContext.shared
                    let parsed = try CubeLUTStore.applicationStore.load(selection)
                    // Checks the drawable shader and reports a useful error before changing routes.
                    _ = try context.postPipeline(fragment: "colorCubeFragment", format: .bgra8Unorm)
                    return try MetalCubeLUT(parsed, device: context.device)
                }
            }.value
            guard let self, !Task.isCancelled, self.postProcess.colorLUT == selection else { return }
            switch result {
            case .success(let lut): self.loadedColorLUT = lut
            case .failure(let error): self.colorLUTError = error.localizedDescription
            }
            self.needsRedraw = true
            self.onColorLUTStateChange?(self.hasActiveColorLUT, self.colorLUTError)
        }
    }

    public func reloadSelectedColorLUT() {
        loadColorLUT(postProcess.colorLUT)
    }

    private func updateDisplayProfileRuntimeError(_ error: String?) {
        guard displayProfileError != error else { return }
        displayProfileError = error
        onDisplayProfileStateChange?(error)
    }

    public func reloadSelectedDisplayProfile() {
        displayProfileTask?.cancel()
        displayProfilePass = nil
        displayProfileError = nil
        onDisplayProfileStateChange?(nil)
        needsRedraw = true
        guard let selection = displayProfile else { return }
        displayProfileTask = Task { [weak self] in
            let result = await Task.detached(priority: .utility) {
                Result {
                    let space = try SDRDisplayProfileStore.applicationStore.load(selection)
                    return try SDRDisplayProfilePass(space: space, context: .shared)
                }
            }.value
            guard let self, !Task.isCancelled, displayProfile == selection else { return }
            switch result {
            case .success(let pass):
                displayProfilePass = pass
                updateDisplayProfileRuntimeError(nil)
            case .failure(let error):
                updateDisplayProfileRuntimeError(error.localizedDescription)
            }
            needsRedraw = true
        }
    }

    @discardableResult
    private func draw(_ frame: VideoFrame, caps: DisplayCapabilities, time: Double, expectedEpoch: UInt64) -> Bool {
        let started = CACurrentMediaTime()
        defer { lastRenderCPUMilliseconds = (CACurrentMediaTime() - started) * 1000 }
        guard let targetEngine = engine, targetEngine.renderEpoch == expectedEpoch else { return false }
        renderer.settings = targetEngine.renderSettings
        let cfg = renderer.outputConfig(for: frame, display: caps, supportsSystemEDRMetadata: CAEDRMetadata.isAvailable)
        let ctx = MetalContext.shared
        let ds = metalLayer.drawableSize
        let icc: (MPSImageConversion, MTLTexture, MTLTexture)?
        if let pass = displayProfilePass {
            switch pass.prepareResult(config: cfg, width: Int(ds.width), height: Int(ds.height), device: ctx.device) {
            case .applied(let conv, let src, let dst):
                icc = (conv, src, dst)
                updateDisplayProfileRuntimeError(nil)
            case .skippedEDR:
                icc = nil
                updateDisplayProfileRuntimeError(nil)
            case .failed(let message):
                icc = nil
                updateDisplayProfileRuntimeError(message)
            }
        } else {
            icc = nil
        }
        let profileID = (icc == nil) ? nil : displayProfile?.id
        let layerFormat: MTLPixelFormat = (icc != nil) ? .bgra8Unorm : cfg.pixelFormat
        let surfaceChanged = cfg.pixelFormat != lastConfig?.pixelFormat
            || cfg.colorSpaceName != lastConfig?.colorSpaceName
            || cfg.wantsEDR != lastConfig?.wantsEDR
            || profileID != taggedProfileID
            || metalLayer.pixelFormat != layerFormat
        if surfaceChanged {
            metalLayer.pixelFormat = layerFormat
            metalLayer.colorspace = profileID != nil ? displayProfilePass?.colorSpace ?? cfg.colorSpace : cfg.colorSpace
            metalLayer.wantsExtendedDynamicRangeContent = cfg.wantsEDR
        }
        if cfg.edrMetadata != lastConfig?.edrMetadata || profileID != taggedProfileID || surfaceChanged {
            if profileID == nil, let meta = cfg.edrMetadata {
                metalLayer.edrMetadata = Self.makeCAEDRMetadata(meta)
            } else {
                metalLayer.edrMetadata = nil
            }
        }
        lastConfig = cfg
        taggedProfileID = profileID
        metalLayer.allowsNextDrawableTimeout = true
        let drawableStarted = CACurrentMediaTime()
        guard let drawable = metalLayer.nextDrawable() else { return false }
        lastDrawableWaitMilliseconds = (CACurrentMediaTime() - drawableStarted) * 1000
        guard let cb = ctx.queue.makeCommandBuffer() else { return false }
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
        let activeLUT = (!frame.color.isHDR && hasActiveColorLUT) ? loadedColorLUT : nil
        if postProcess.hasGeneralPasses || activeLUT != nil {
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
                    colorLUT: activeLUT,
                    commandBuffer: cb
                )
            }
        } else {
            shaderPipeline.clearPostProcessErrorIfNeeded()
        }

        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = icc?.1 ?? drawable.texture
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
        let separateEDROverlays = (cfg.edrMetadata != nil && profileID == nil)
        if !separateEDROverlays {
            if let ol = overlayMetalLayer, hostedSystemLayer == nil {
                if overlayHasPresentedContent {
                    clearTransparentOverlayLayer(ol)
                    overlayHasPresentedContent = false
                }
                if !ol.isHidden {
                    CATransaction.begin(); CATransaction.setDisableActions(true)
                    ol.isHidden = true
                    CATransaction.commit()
                }
            }
            for o in overlays {
                if let disc = o as? DiscMenuOverlay {
                    disc.encodeOverlay(encoder: enc, commandBuffer: cb, target: cfg, viewport: ds, videoRect: rect, time: time)
                } else {
                    o.encodeOverlay(encoder: enc, target: cfg, viewport: ds, videoRect: rect, time: time)
                }
            }
        }
        enc.endEncoding()
        if separateEDROverlays {
            renderDisplayRelativeOverlays(caps: caps, viewport: ds, videoRect: rect, time: time)
        }
        if let (conversion, source, output) = icc {
            displayProfilePass?.encode(conversion: conversion, source: source, destination: output, commandBuffer: cb)
            let final = MTLRenderPassDescriptor()
            final.colorAttachments[0].texture = drawable.texture
            final.colorAttachments[0].loadAction = .dontCare
            final.colorAttachments[0].storeAction = .store
            guard let blit = cb.makeRenderCommandEncoder(descriptor: final) else {
                updateDisplayProfileRuntimeError("ICC 显示配置输出编码器创建失败")
                return false
            }
            let drewICC = shaderPipeline.renderToDrawable(texture: output, encoder: blit, format: .bgra8Unorm, rect: SIMD4(-1, -1, 1, 1))
            blit.endEncoding()
            guard drewICC else {
                updateDisplayProfileRuntimeError("ICC 显示配置着色器输出失败")
                return false
            }
        }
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
        if let s = window?.screen { lastKnownScreen = s }
        guard let engine else { return }
        let screen = window?.screen ?? lastKnownScreen ?? NSScreen.main
        let caps = VideoOutputCapabilities.probe(screen: screen, systemLayerAvailable: allowsSystemVideoLayer)
        guard caps != lastReportedOutput else { return }
        lastReportedOutput = caps
        engine.updateVideoOutput(caps)
    }

    private func resetHostedLayersForEngineChange() {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        hostedSystemLayer?.removeFromSuperlayer()
        hostedSystemLayer = nil
        if let ol = overlayMetalLayer {
            if overlayHasPresentedContent {
                clearTransparentOverlayLayer(ol)
                overlayHasPresentedContent = false
            }
            ol.isHidden = true
        }
        CATransaction.commit()
        lastOverlayIDs = []
        lastOverlayVersions = [:]
        lastOverlayConfig = nil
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
                target.zPosition = 0
                layer?.addSublayer(target)
                clearDrawable()   // letterbox areas must not keep the last Metal picture
            } else if let ol = overlayMetalLayer {
                if overlayHasPresentedContent {
                    clearTransparentOverlayLayer(ol)
                    overlayHasPresentedContent = false
                }
                ol.isHidden = true
            }
            hostedSystemLayer = target; needsRedraw = true
        }
        guard let target, let system else { return }
        let rect = fitRect(content: system.displaySize, in: bounds.size)
        if target.frame != rect { target.frame = rect; needsRedraw = true }
    }

    private static func makeCAEDRMetadata(_ meta: SystemEDRMetadata) -> CAEDRMetadata {
        switch meta {
        case .hlg:
            return CAEDRMetadata.hlg
        case let .hdr10(minLum, maxLum, maxCLL, maxFALL, scale):
            if maxCLL != nil || maxFALL != nil {
                // ISO/IEC 23008-2 D.2.28 (24-byte big-endian MDCV, P3-D65 primaries + actual mastering min/max)
                // and D.2.35 (4-byte big-endian CLLI) so macOS receives MDCV, MaxCLL, and MaxFALL separately.
                var mdcv = Data(capacity: 24)
                func appendBE16(_ v: UInt16, to d: inout Data) { var be = v.bigEndian; withUnsafeBytes(of: &be) { d.append(contentsOf: $0) } }
                func appendBE32(_ v: UInt32, to d: inout Data) { var be = v.bigEndian; withUnsafeBytes(of: &be) { d.append(contentsOf: $0) } }
                // G, B, R, D65 white in 0.00002 chromaticity units (SMPTE ST 2086 P3-D65 mastering standard)
                appendBE16(13250, to: &mdcv); appendBE16(34500, to: &mdcv)
                appendBE16(7500, to: &mdcv);  appendBE16(3000, to: &mdcv)
                appendBE16(34000, to: &mdcv); appendBE16(16000, to: &mdcv)
                appendBE16(15635, to: &mdcv); appendBE16(16450, to: &mdcv)
                let maxCode = UInt32(min(Double(UInt32.max), max(10000.0, Double(maxLum) * 10000.0)).rounded())
                let minCode = UInt32(min(Double(maxCode), max(0.0, Double(minLum) * 10000.0)).rounded())
                appendBE32(maxCode, to: &mdcv)
                appendBE32(minCode, to: &mdcv)
                var clli = Data(capacity: 4)
                appendBE16(maxCLL ?? 0, to: &clli)
                appendBE16(maxFALL ?? 0, to: &clli)
                return CAEDRMetadata.hdr10(displayInfo: mdcv, contentInfo: clli, opticalOutputScale: scale)
            }
            return CAEDRMetadata.hdr10(minLuminance: minLum, maxLuminance: maxLum, opticalOutputScale: scale)
        }
    }

    /// Composites subtitles/danmaku/disc overlays onto the transparent display-relative `overlayMetalLayer`
    /// above a `CAEDRMetadata`-tagged video layer so UI/subtitles are never altered by system HDR/HLG tone mapping.
    private func renderDisplayRelativeOverlays(caps: DisplayCapabilities, viewport ds: CGSize, videoRect rect: CGRect, time: Double) {
        if overlays.isEmpty {
            if let ol = overlayMetalLayer {
                if overlayHasPresentedContent {
                    clearTransparentOverlayLayer(ol)
                    overlayHasPresentedContent = false
                }
                if !ol.isHidden {
                    CATransaction.begin(); CATransaction.setDisableActions(true)
                    ol.isHidden = true
                    CATransaction.commit()
                }
            }
            return
        }
        let scale = window?.backingScaleFactor ?? 2
        let ol = ensureOverlayMetalLayer()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        if ol.frame != bounds { ol.frame = bounds }
        if ol.contentsScale != scale { ol.contentsScale = scale }
        if ol.drawableSize != ds { ol.drawableSize = ds }
        CATransaction.commit()
        let overlayCfg: OutputConfig
        if caps.edrAllowed {
            let csName: CFString
            switch caps.gamut {
            case .bt2020: csName = CGColorSpace.extendedLinearITUR_2020
            case .p3: csName = CGColorSpace.extendedLinearDisplayP3
            case .srgb: csName = CGColorSpace.extendedLinearSRGB
            }
            overlayCfg = OutputConfig(pixelFormat: .rgba16Float, colorSpaceName: csName as String, wantsEDR: true)
        } else {
            let csName: CFString
            switch caps.gamut {
            case .bt2020: csName = CGColorSpace.itur_2020_sRGBGamma
            case .p3: csName = CGColorSpace.displayP3
            case .srgb: csName = CGColorSpace.sRGB
            }
            overlayCfg = OutputConfig(pixelFormat: .bgra8Unorm, colorSpaceName: csName as String, wantsEDR: false)
        }
        if overlayCfg != lastOverlayConfig || ol.pixelFormat != overlayCfg.pixelFormat {
            ol.pixelFormat = overlayCfg.pixelFormat
            ol.colorspace = overlayCfg.colorSpace
            ol.wantsExtendedDynamicRangeContent = overlayCfg.wantsEDR
            ol.edrMetadata = nil
            lastOverlayConfig = overlayCfg
        }
        ol.allowsNextDrawableTimeout = true
        guard let drawable = ol.nextDrawable(), let cb = MetalContext.shared.queue.makeCommandBuffer() else { return }
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = drawable.texture
        rp.colorAttachments[0].loadAction = .clear
        rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
        rp.colorAttachments[0].storeAction = .store
        guard let enc = cb.makeRenderCommandEncoder(descriptor: rp) else { return }
        for o in overlays {
            if let disc = o as? DiscMenuOverlay {
                disc.encodeOverlay(encoder: enc, commandBuffer: cb, target: overlayCfg, viewport: ds, videoRect: rect, time: time)
            } else {
                o.encodeOverlay(encoder: enc, target: overlayCfg, viewport: ds, videoRect: rect, time: time)
            }
        }
        enc.endEncoding()
        if ol.isHidden {
            CATransaction.begin(); CATransaction.setDisableActions(true)
            ol.isHidden = false
            CATransaction.commit()
        }
        overlayHasPresentedContent = true
        cb.present(drawable); cb.commit()
    }

    private func ensureOverlayMetalLayer() -> CAMetalLayer {
        if let existing = overlayMetalLayer {
            if existing.superlayer !== layer {
                layer?.addSublayer(existing)
            }
            return existing
        }
        let scale = window?.backingScaleFactor ?? 2
        let l = CAMetalLayer()
        l.device = MetalContext.shared.device
        l.framebufferOnly = true
        l.pixelFormat = .bgra8Unorm
        l.isOpaque = false
        l.backgroundColor = NSColor.clear.cgColor
        l.maximumDrawableCount = 3
        l.displaySyncEnabled = true
        l.allowsNextDrawableTimeout = true
        l.zPosition = 10
        l.isHidden = true
        l.frame = bounds
        l.contentsScale = scale
        l.drawableSize = CGSize(width: max(1, bounds.width * scale), height: max(1, bounds.height * scale))
        layer?.addSublayer(l)
        overlayMetalLayer = l
        return l
    }

    private func clearTransparentOverlayLayer(_ targetLayer: CAMetalLayer) {
        targetLayer.allowsNextDrawableTimeout = true
        guard let drawable = targetLayer.nextDrawable(), let cb = MetalContext.shared.queue.makeCommandBuffer() else { return }
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = drawable.texture
        rp.colorAttachments[0].loadAction = .clear
        rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
        rp.colorAttachments[0].storeAction = .store
        cb.makeRenderCommandEncoder(descriptor: rp)?.endEncoding()
        cb.present(drawable); cb.commit()
    }

    /// Renders subtitles/danmaku on a transparent Metal layer above `AVSampleBufferDisplayLayer`,
    /// avoiding decoder teardown or video seek when toggling/switching subtitles.
    private func renderSystemLayerOverlays(engine: PlayerEngine, system: SystemVideoRenderer, time: Double) {
        let caps = displayCaps
        if abs(caps.headroom - lastHeadroom) > 0.01
            || abs(caps.potentialHeadroom - lastPotentialHeadroom) > 0.01
            || caps.edrAllowed != lastEDRAllowed
            || caps.gamut != lastGamut
            || abs(caps.referenceHeadroom - lastReferenceHeadroom) > 0.01 {
            lastHeadroom = caps.headroom
            lastPotentialHeadroom = caps.potentialHeadroom
            lastEDRAllowed = caps.edrAllowed
            lastGamut = caps.gamut
            lastReferenceHeadroom = caps.referenceHeadroom
            needsRedraw = true
        }
        let scale = window?.backingScaleFactor ?? 2
        let ds = CGSize(width: max(1, bounds.width * scale), height: max(1, bounds.height * scale))
        let rect = fitRect(content: system.displaySize, in: ds)
        videoRect = rect

        if overlays.isEmpty {
            if let ol = overlayMetalLayer {
                if overlayHasPresentedContent {
                    clearTransparentOverlayLayer(ol)
                    overlayHasPresentedContent = false
                }
                if !ol.isHidden {
                    CATransaction.begin(); CATransaction.setDisableActions(true)
                    ol.isHidden = true
                    CATransaction.commit()
                }
            }
            lastOverlayIDs = []
            needsRedraw = false
            return
        }

        let ol = ensureOverlayMetalLayer()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        if ol.frame != bounds { ol.frame = bounds; needsRedraw = true }
        if ol.contentsScale != scale { ol.contentsScale = scale; needsRedraw = true }
        if ol.drawableSize != ds { ol.drawableSize = ds; needsRedraw = true }
        let wasHidden = ol.isHidden
        CATransaction.commit()
        if wasHidden { needsRedraw = true }

        let currentOverlayIDs = overlays.map { ObjectIdentifier($0) }
        var overlayNeedsDraw = currentOverlayIDs != lastOverlayIDs
        for o in overlays {
            if let sub = o as? SubtitleOverlay {
                if sub.prepareIfChanged(at: time, viewport: ds, videoRect: rect) {
                    overlayNeedsDraw = true
                }
            } else if engine.clock.isRunning {
                overlayNeedsDraw = true
            }
        }
        guard needsRedraw || overlayNeedsDraw else { return }

        let wantsEDR = caps.edrAllowed
        let cfg: OutputConfig
        if wantsEDR {
            let csName: CFString
            switch caps.gamut {
            case .bt2020: csName = CGColorSpace.extendedLinearITUR_2020
            case .p3: csName = CGColorSpace.extendedLinearDisplayP3
            case .srgb: csName = CGColorSpace.extendedLinearSRGB
            }
            cfg = OutputConfig(pixelFormat: .rgba16Float, colorSpaceName: csName as String, wantsEDR: true)
        } else {
            let csName: CFString
            switch caps.gamut {
            case .bt2020: csName = CGColorSpace.itur_2020_sRGBGamma
            case .p3: csName = CGColorSpace.displayP3
            case .srgb: csName = CGColorSpace.sRGB
            }
            cfg = OutputConfig(pixelFormat: .bgra8Unorm, colorSpaceName: csName as String, wantsEDR: false)
        }
        if cfg != lastOverlayConfig || ol.pixelFormat != cfg.pixelFormat {
            ol.pixelFormat = cfg.pixelFormat
            ol.colorspace = cfg.colorSpace
            ol.wantsExtendedDynamicRangeContent = cfg.wantsEDR
            lastOverlayConfig = cfg
        }
        ol.allowsNextDrawableTimeout = true
        guard let drawable = ol.nextDrawable(), let cb = MetalContext.shared.queue.makeCommandBuffer() else { return }
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = drawable.texture
        rp.colorAttachments[0].loadAction = .clear
        rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
        rp.colorAttachments[0].storeAction = .store
        guard let enc = cb.makeRenderCommandEncoder(descriptor: rp) else { return }
        for o in overlays {
            if let disc = o as? DiscMenuOverlay {
                disc.encodeOverlay(encoder: enc, commandBuffer: cb, target: cfg, viewport: ds, videoRect: rect, time: time)
            } else {
                o.encodeOverlay(encoder: enc, target: cfg, viewport: ds, videoRect: rect, time: time)
            }
        }
        enc.endEncoding()
        cb.present(drawable)
        cb.commit()
        if wasHidden {
            CATransaction.begin(); CATransaction.setDisableActions(true)
            ol.isHidden = false
            CATransaction.commit()
        }
        lastOverlayIDs = currentOverlayIDs
        overlayHasPresentedContent = true
        needsRedraw = false
        for o in overlays {
            if let sub = o as? SubtitleOverlay { sub.markPresented() }
        }
    }

    private func clearDrawable() {
        metalLayer.allowsNextDrawableTimeout = true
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
        let pan = engine?.renderSettings.panOffset ?? renderer.settings.panOffset
        let panX = pan.x.isFinite ? Double(pan.x) : 0
        let panY = pan.y.isFinite ? Double(pan.y) : 0
        let totalH = min(1, max(-1, (horizontalShift.isFinite ? horizontalShift : 0) + panX))
        let totalV = min(1, max(-1, (verticalShift.isFinite ? verticalShift : 0) + panY))
        let spanX = max(abs(size.width - w) / 2, size.width * 0.25)
        let spanY = max(abs(size.height - h) / 2, size.height * 0.25)
        let xShift = totalH * spanX
        let shift = totalV * spanY
        return CGRect(x: (size.width - w) / 2 + xShift, y: (size.height - h) / 2 + shift, width: w, height: h)
    }

    deinit {
        colorLUTTask?.cancel(); displayProfileTask?.cancel()
        link?.invalidate(); screenObservers.forEach(NotificationCenter.default.removeObserver)
    }
}
