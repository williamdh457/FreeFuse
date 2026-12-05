import AppKit
import QuartzCore
import SceneKit
import SwiftUI

// MARK: - Browse Style & Shape

/// Browse layout on TV Movies / Shows screens.
enum TVBrowseStyle: String, CaseIterable, Identifiable {
    case coverFlow
    case grid

    var id: String { rawValue }

    var title: String {
        switch self {
        case .coverFlow: "3D 封面流"
        case .grid: "海报墙"
        }
    }

    var symbol: String {
        switch self {
        case .coverFlow: "rectangle.stack"
        case .grid: "square.grid.3x2"
        }
    }
}

/// Cover aspect ratio in 3D Cover Flow.
enum TVCoverShape: String, CaseIterable, Identifiable {
    case poster
    case square

    var id: String { rawValue }

    var title: String {
        switch self {
        case .poster: "海报（2:3）"
        case .square: "方形（1:1）"
        }
    }
}

// MARK: - Physics & State Controller

/// Drives continuous position/velocity for the 3D SceneKit Cover Flow at 60/120fps without
/// flooding SwiftUI with per-frame updates. SwiftUI only observes the discrete `centeredIndex`.
@MainActor
final class TVCoverFlowController: ObservableObject {
    /// Unified decode bucket shared with `TVContent` prefetch so Cover Flow hits memory cache directly.
    static let artworkMaxPixel = 768

    @Published private(set) var centeredIndex = 0
    /// True while rapid scrolling / gliding is active, driving the iPod-style quick-scroll HUD.
    @Published private(set) var isQuickScrolling = false

    private(set) var count = 0
    var onCenter: ((Int) -> Void)?
    var onSettled: ((Int) -> Void)?
    private var hudDismissWork: DispatchWorkItem?

    // Continuous render-loop state (read directly by CADisplayLink on main thread)
    private(set) var position: Double = 0
    private var velocity: Double = 0
    private var targetIndex: Int = 0
    private var mode: MotionMode = .idle
    var isIdle: Bool { mode == .idle }
    var isScrubbing: Bool { mode == .scrub }
    var needsDisplayLink: Bool { mode == .spring || mode == .glide }
    private weak var stepHandlerOwner: AnyObject?
    private var onNeedsStep: ((StepSignal) -> Void)?

    enum StepSignal {
        case animate
        case layoutNow
        case stopDisplayLink
    }

    func setStepHandler(owner: AnyObject, _ handler: @escaping (StepSignal) -> Void) {
        stepHandlerOwner = owner
        onNeedsStep = handler
    }

    func clearStepHandler(owner: AnyObject) {
        if stepHandlerOwner === owner {
            stepHandlerOwner = nil
            onNeedsStep = nil
        }
    }

    private var lastPressTime: CFTimeInterval = 0
    private var lastDirection = 0
    private var rapidCount = 0

    private enum MotionMode {
        case idle
        case spring
        case glide
        case scrub
    }

    // Critically-damped spring for crisp single-step snapping (zero overshoot)
    private let springStiffness = 140.0
    private let springDamping = 23.6
    // Controlled glide limits for rapid/held presses (never runs away)
    private let maxGlideSpeed = 11.5
    private let glideFriction = 7.5
    private let idleSnapDelay = 0.12

    // MARK: Configuration

    func configure(count: Int, start: Int, reset: Bool = false, notifyStep: Bool = true) {
        let oldCount = self.count
        self.count = count
        if reset || count <= 0 {
            hudDismissWork?.cancel()
            hudDismissWork = nil
            if isQuickScrolling { isQuickScrolling = false }
            rapidCount = 0
            lastDirection = 0
        }
        guard count > 0 else {
            position = 0
            velocity = 0
            targetIndex = 0
            mode = .idle
            if centeredIndex != 0 {
                centeredIndex = 0
            }
            if notifyStep {
                onNeedsStep?(.layoutNow)
            } else {
                onNeedsStep?(.stopDisplayLink)
            }
            return
        }
        let clamped = min(max(0, start), count - 1)
        if reset || oldCount != count || position < -0.5 || position > Double(count - 1) + 0.5
            || abs(position - Double(clamped)) > 0.75 {
            position = Double(clamped)
            targetIndex = clamped
            velocity = 0
            mode = .idle
        }
        setCentered(Int(position.rounded()), force: true)
        if notifyStep {
            onNeedsStep?(.layoutNow)
        } else if !needsDisplayLink {
            onNeedsStep?(.stopDisplayLink)
        }
    }

    func jump(to index: Int) {
        guard count > 0 else { return }
        let clamped = min(max(0, index), count - 1)
        position = Double(clamped)
        targetIndex = clamped
        velocity = 0
        mode = .idle
        setCentered(clamped, force: true)
        onSettled?(clamped)
        onNeedsStep?(.layoutNow)
    }

    func jumpAnimated(to index: Int) {
        guard count > 0 else { return }
        targetIndex = min(max(0, index), count - 1)
        mode = .spring
        onNeedsStep?(.animate)
    }

    func stop(layout: Bool = true) {
        hudDismissWork?.cancel()
        hudDismissWork = nil
        if isQuickScrolling { isQuickScrolling = false }
        rapidCount = 0
        lastDirection = 0
        velocity = 0
        mode = .idle
        if count > 0 {
            targetIndex = min(max(0, Int(position.rounded())), count - 1)
            position = Double(targetIndex)
            setCentered(targetIndex)
        }
        onNeedsStep?(layout ? .layoutNow : .stopDisplayLink)
    }

    // MARK: Remote / Keyboard Input

    func press(_ direction: Int) {
        guard count > 1, direction != 0 else { return }
        let now = CACurrentMediaTime()
        let gap = now - lastPressTime

        if direction == lastDirection && gap < 0.16 {
            rapidCount += 1
        } else {
            rapidCount = 0
        }
        if direction != lastDirection {
            velocity *= 0.2
        }
        lastDirection = direction
        lastPressTime = now

        if rapidCount >= 2 {
            // Held or rapid repeat: controlled glide (2.8 -> 5.5 -> 10.5 covers/sec)
            let tierSpeed = min(maxGlideSpeed, 2.8 * pow(1.9, Double(min(rapidCount - 2, 2))))
            velocity = Double(direction) * tierSpeed
            mode = .glide
            pulseQuickScrollHUD()
        } else {
            // Single press: exact 1-item spring step
            let base = mode == .spring ? targetIndex : Int(position.rounded())
            targetIndex = min(max(0, base + direction), count - 1)
            mode = .spring
        }
        onNeedsStep?(.animate)
    }

    // MARK: Trackpad / Mouse Wheel

    func scroll(delta: Double) {
        guard count > 1 else { return }
        mode = .scrub
        velocity = 0
        var next = position + delta
        let upper = Double(count - 1)
        if next < 0 {
            next = -rubber(-next)
        } else if next > upper {
            next = upper + rubber(next - upper)
        }
        position = next
        setCentered(Int(position.rounded()))
        if abs(delta) > 0.08 { pulseQuickScrollHUD() }
        onNeedsStep?(.layoutNow)
    }

    private func pulseQuickScrollHUD() {
        guard count > 5 else { return }
        if !isQuickScrolling { isQuickScrolling = true }
        hudDismissWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.isQuickScrolling = false
        }
        hudDismissWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.85, execute: work)
    }

    func endScroll() {
        guard count > 0 else { return }
        targetIndex = min(max(0, Int(position.rounded())), count - 1)
        mode = .spring
        onNeedsStep?(.animate)
    }

    // MARK: Frame Step (called from CADisplayLink on main thread)

    func step(dt rawDt: Double, now: CFTimeInterval) {
        guard count > 0 else { return }
        let dt = min(max(rawDt, 1.0 / 240.0), 1.0 / 20.0)
        let upper = Double(count - 1)

        switch mode {
        case .idle, .scrub:
            return
        case .glide:
            position += velocity * dt
            velocity *= exp(-glideFriction * dt)
            if position < 0 {
                position = -rubber(-position)
                velocity *= exp(-18.0 * dt)
            } else if position > upper {
                position = upper + rubber(position - upper)
                velocity *= exp(-18.0 * dt)
            }
            setCentered(Int(position.rounded()))

            if now - lastPressTime > idleSnapDelay && abs(velocity) < 3.0 {
                targetIndex = min(max(0, Int((position + velocity * 0.08).rounded())), count - 1)
                mode = .spring
            }
        case .spring:
            let target = Double(targetIndex)
            let displacement = position - target
            let accel = -springStiffness * displacement - springDamping * velocity
            velocity += accel * dt
            position += velocity * dt
            setCentered(Int(position.rounded()))

            if abs(position - target) < 0.0012 && abs(velocity) < 0.015 {
                position = target
                velocity = 0
                mode = .idle
                setCentered(targetIndex, force: true)
                onSettled?(targetIndex)
            }
        }
    }

    private func setCentered(_ index: Int, force: Bool = false) {
        guard count > 0 else { return }
        let c = min(max(0, index), count - 1)
        guard force || c != centeredIndex else { return }
        if c != centeredIndex {
            centeredIndex = c
            onCenter?(c)
        } else if force {
            onCenter?(c)
        }
    }

    private func rubber(_ x: Double) -> Double {
        let limit = 0.22
        return limit * x / (limit + x)
    }
}

// MARK: - SceneKit 3D Cover Flow View

struct TVCoverFlow3DView: NSViewRepresentable {
    let flow: TVCoverFlowController
    let items: [TVItem]
    let itemsRevision: Int
    let shape: TVCoverShape
    var topSafeFraction: CGFloat = 0.10
    var bottomSafeFraction: CGFloat = 0.13
    var isFlipped: Bool = false
    var isInteractive: Bool = true
    let onOpen: (Int) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(flow: flow, onOpen: onOpen)
    }

    func makeNSView(context: Context) -> CoverFlowSCNView {
        let view = CoverFlowSCNView(frame: .zero, options: [
            SCNView.Option.preferredRenderingAPI.rawValue: SCNRenderingAPI.metal.rawValue
        ])
        view.coordinator = context.coordinator
        context.coordinator.attach(to: view)
        context.coordinator.update(items: items,
                                   revision: itemsRevision,
                                   shape: shape,
                                   topSafeFraction: topSafeFraction,
                                   bottomSafeFraction: bottomSafeFraction,
                                   isFlipped: isFlipped,
                                   isInteractive: isInteractive)
        return view
    }

    func updateNSView(_ nsView: CoverFlowSCNView, context: Context) {
        context.coordinator.onOpen = onOpen
        context.coordinator.update(items: items,
                                   revision: itemsRevision,
                                   shape: shape,
                                   topSafeFraction: topSafeFraction,
                                   bottomSafeFraction: bottomSafeFraction,
                                   isFlipped: isFlipped,
                                   isInteractive: isInteractive)
    }

    static func dismantleNSView(_ nsView: CoverFlowSCNView, coordinator: Coordinator) {
        coordinator.teardown()
    }

    // MARK: Custom SCNView for Trackpad/Mouse

    final class CoverFlowSCNView: SCNView {
        weak var coordinator: Coordinator?
        nonisolated(unsafe) private var screenObserver: NSObjectProtocol?
        private weak var observedWindow: NSWindow?

        override var acceptsFirstResponder: Bool { false }

        deinit {
            if let screenObserver {
                NotificationCenter.default.removeObserver(screenObserver)
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if observedWindow !== window {
                if let screenObserver {
                    NotificationCenter.default.removeObserver(screenObserver)
                    self.screenObserver = nil
                }
                observedWindow = window
                if let window {
                    screenObserver = NotificationCenter.default.addObserver(
                        forName: NSWindow.didChangeScreenNotification,
                        object: window,
                        queue: .main
                    ) { [weak self] _ in
                        MainActor.assumeIsolated {
                            guard let self else { return }
                            self.updateAntialiasingForCurrentScreen()
                            self.coordinator?.screenDidChange()
                        }
                    }
                }
            }
            updateAntialiasingForCurrentScreen()
            coordinator?.screenDidChange()
        }

        override func viewDidChangeBackingProperties() {
            super.viewDidChangeBackingProperties()
            updateAntialiasingForCurrentScreen()
            coordinator?.screenDidChange()
        }

        func updateAntialiasingForCurrentScreen() {
            let backing = window?.screen?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
            let desired: SCNAntialiasingMode = backing >= 2 ? .multisampling2X : .multisampling4X
            if antialiasingMode != desired {
                antialiasingMode = desired
            }
        }

        override func scrollWheel(with event: NSEvent) {
            guard let coordinator else { super.scrollWheel(with: event); return }
            if !coordinator.isInteractive || coordinator.isFlipped { return }
            let dx = abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY)
                ? event.scrollingDeltaX
                : -event.scrollingDeltaY
            let scale = event.hasPreciseScrollingDeltas ? 0.0065 : 0.14
            if event.phase == .ended || event.phase == .cancelled || event.momentumPhase == .ended {
                coordinator.flow.endScroll()
                return
            }
            if abs(dx) > 0.01 {
                coordinator.flow.scroll(delta: Double(-dx) * scale)
                if !event.hasPreciseScrollingDeltas {
                    coordinator.scheduleDiscreteScrollSnap()
                }
            }
        }

        override func mouseDown(with event: NSEvent) {
            guard let coordinator else { super.mouseDown(with: event); return }
            if !coordinator.isInteractive || coordinator.isFlipped { return }
            let pt = convert(event.locationInWindow, from: nil)
            // Default multi-hit search (front-to-back) skips reflectionNode hits so wing card lower edges stay clickable.
            let hits = hitTest(pt, options: [
                .ignoreHiddenNodes: true
            ])
            for hit in hits {
                if let idx = coordinator.itemIndex(for: hit.node) {
                    if idx == coordinator.flow.centeredIndex {
                        coordinator.onOpen(idx)
                    } else {
                        coordinator.flow.jumpAnimated(to: idx)
                    }
                    return
                }
            }
            super.mouseDown(with: event)
        }
    }

    // MARK: SceneKit Coordinator & 19-Slot GPU Pool

    @MainActor
    final class Coordinator: NSObject {
        let flow: TVCoverFlowController
        var onOpen: (Int) -> Void

        private let scene = SCNScene()
        private let cameraNode = SCNNode()
        private let stageNode = SCNNode()
        private weak var scnView: SCNView?

        private var items: [TVItem] = []
        private var lastRevision: Int = -1
        private var lastItemsSignature: Int = 0
        private var lastLayoutPosition: Double?
        private var shape: TVCoverShape = .poster
        private var topSafeFraction: CGFloat = 0.10
        private var bottomSafeFraction: CGFloat = 0.13
        private(set) var isFlipped: Bool = false
        private(set) var isInteractive: Bool = true
        private var flipAnimatingUntil: CFTimeInterval = 0

        /// 19 reusable 3D card slots mapped as a ring buffer (`idx % slots.count`) over [center - 9, center + 9].
        private var slots: [CardSlot] = []
        private let halfSlots = 9

        private var textureCache: [String: Any] = [:]
        private var textureCacheOrder: [String] = []
        private var inFlightLoads: [String: (index: Int, token: UUID, task: Task<Void, Never>)] = [:]
        private var prefetchLoads: [String: (index: Int, token: UUID, task: Task<Void, Never>)] = [:]
        private var lastPrefetchCenter: Int?
        private let maxCachedImages = 80

        private let reflectionMask: Any
        private let placeholderTexture: Any
        private var displayLink: CADisplayLink?
        private var lastTick: CFTimeInterval = 0
        private var discreteScrollSnap: DispatchWorkItem?

        private final class CardSlot {
            let root = SCNNode()
            let cardNode = SCNNode()
            let cardGeo: SCNPlane
            let borderNode = SCNNode()
            let borderGeo: SCNPlane
            let reflectionNode = SCNNode()
            let reflectionGeo: SCNPlane
            var assignedIndex: Int?
            var assignedKey: String?
            var lastShade: CGFloat = -1
            var lastBorderOpacity: CGFloat = -1
            var lastRootOpacity: CGFloat = -1

            init(reflectionMask: Any, placeholder: Any) {
                cardGeo = SCNPlane(width: 1.15, height: 1.725)
                cardGeo.cornerRadius = 0.055
                cardGeo.cornerSegmentCount = 8
                let cardMat = SCNMaterial()
                cardMat.lightingModel = .blinn
                cardMat.shininess = 0.22
                cardMat.specular.contents = NSColor(white: 0.22, alpha: 1)
                cardMat.diffuse.contents = placeholder
                cardMat.diffuse.maxAnisotropy = 8
                cardMat.diffuse.mipFilter = .linear
                cardMat.diffuse.minificationFilter = .linear
                cardMat.diffuse.magnificationFilter = .linear
                cardMat.multiply.contents = NSColor.white
                cardMat.isDoubleSided = true
                cardGeo.materials = [cardMat]
                cardNode.geometry = cardGeo
                cardNode.name = "coverCard"

                borderGeo = SCNPlane(width: 1.174, height: 1.749)
                borderGeo.cornerRadius = 0.064
                borderGeo.cornerSegmentCount = 8
                let borderMat = SCNMaterial()
                borderMat.lightingModel = .constant
                borderMat.diffuse.contents = NSColor(white: 1.0, alpha: 0.85)
                // Read depth (occluded by own cardNode in front) without writing depth (avoid punching holes
                // in semi-transparent border edges); rendered after cards/reflections via renderingOrder = 1000.
                borderMat.readsFromDepthBuffer = true
                borderMat.writesToDepthBuffer = false
                borderGeo.materials = [borderMat]
                borderNode.geometry = borderGeo
                borderNode.position = SCNVector3(0, 0, -0.004)
                borderNode.opacity = 0

                reflectionGeo = SCNPlane(width: 1.15, height: 1.725 * 0.44)
                reflectionGeo.cornerRadius = 0.055
                reflectionGeo.cornerSegmentCount = 8
                let refMat = SCNMaterial()
                refMat.lightingModel = .constant
                refMat.diffuse.contents = placeholder
                refMat.diffuse.maxAnisotropy = 4
                refMat.diffuse.mipFilter = .linear
                refMat.transparent.contents = reflectionMask
                refMat.transparencyMode = .aOne
                // Write depth and draw reflections front-to-back so nearer wing reflections cleanly occlude
                // farther ones instead of bright rear reflections bleeding through dark front reflections.
                refMat.writesToDepthBuffer = true
                refMat.isDoubleSided = true
                refMat.multiply.contents = NSColor(white: 0.88, alpha: 1)
                reflectionGeo.materials = [refMat]
                reflectionNode.geometry = reflectionGeo
                reflectionNode.scale = SCNVector3(1, -1, 1)

                root.addChildNode(borderNode)
                root.addChildNode(cardNode)
                root.addChildNode(reflectionNode)
                root.isHidden = true
            }
        }

        init(flow: TVCoverFlowController, onOpen: @escaping (Int) -> Void) {
            self.flow = flow
            self.onOpen = onOpen
            self.reflectionMask = Self.makeReflectionMask()
            let placeholder = Self.makePlaceholder()
            self.placeholderTexture = Self.textureContent(from: placeholder)
            super.init()
            buildScene()
        }

        private func buildScene() {
            scene.background.contents = NSColor.clear

            let cam = SCNCamera()
            cam.fieldOfView = 36
            cam.zNear = 0.1
            cam.zFar = 40
            cameraNode.camera = cam
            scene.rootNode.addChildNode(cameraNode)

            let keyLight = SCNNode()
            keyLight.light = SCNLight()
            keyLight.light?.type = .omni
            keyLight.light?.intensity = 720
            keyLight.light?.color = NSColor(white: 1.0, alpha: 1)
            keyLight.position = SCNVector3(0, 3.6, 4.8)
            scene.rootNode.addChildNode(keyLight)

            let ambient = SCNNode()
            ambient.light = SCNLight()
            ambient.light?.type = .ambient
            ambient.light?.color = NSColor(white: 0.78, alpha: 1)
            scene.rootNode.addChildNode(ambient)

            scene.rootNode.addChildNode(stageNode)

            for _ in (-halfSlots)...halfSlots {
                let slot = CardSlot(reflectionMask: reflectionMask, placeholder: placeholderTexture)
                slots.append(slot)
                stageNode.addChildNode(slot.root)
            }
            applySlotGeometry()
            updateCameraFraming()
        }

        /// Solves camera distance and stage Y in closed form so the centered cover always clears
        /// the floating top navigation bar with generous breathing room and leaves unobstructed
        /// space below for reflections and the bottom bilingual title across any screen aspect ratio.
        private func updateCameraFraming() {
            let cardH: Double = shape == .poster ? 1.725 : 1.38
            let borderH = (cardH + 0.024) * 1.08
            let centerZ = 0.72
            let centerLocalY = 0.04

            let topClearance: Double = shape == .poster ? 0.065 : 0.095
            let desiredTop = min(0.26, Double(topSafeFraction) + topClearance)

            let maxBottom = max(desiredTop + 0.36, 1.0 - Double(bottomSafeFraction) - 0.145)
            let preferredHeightFraction: Double = shape == .poster ? 0.545 : 0.465
            let heightFraction = min(preferredHeightFraction, maxBottom - desiredTop)
            let targetCenterV = desiredTop + heightFraction * 0.5

            let fovRad = 36.0 * Double.pi / 180.0
            let halfTan = tan(fovRad * 0.5)
            let frustumHeightAtCenter = borderH / max(0.25, heightFraction)
            let distToCenter = (frustumHeightAtCenter * 0.5) / halfTan
            let camZ = centerZ + distToCenter

            let camY = 0.04
            let lookAtY = -0.14

            SCNTransaction.begin()
            SCNTransaction.disableActions = true
            cameraNode.position = SCNVector3(0, Float(camY), Float(camZ))
            cameraNode.look(at: SCNVector3(0, Float(lookAtY), 0))

            let t = distToCenter / max(0.001, camZ)
            let axisYAtCenter = camY + (lookAtY - camY) * t
            let desiredWorldCenterY = axisYAtCenter + (0.5 - targetCenterV) * frustumHeightAtCenter
            stageNode.position = SCNVector3(0, Float(desiredWorldCenterY - centerLocalY), 0)
            SCNTransaction.commit()
        }

        func attach(to view: CoverFlowSCNView) {
            self.scnView = view
            view.scene = scene
            view.pointOfView = cameraNode
            view.backgroundColor = .clear
            view.updateAntialiasingForCurrentScreen()
            view.isPlaying = false
            view.loops = false
            view.rendersContinuously = false
            view.allowsCameraControl = false
            flow.setStepHandler(owner: self) { [weak self] signal in
                guard let self else { return }
                switch signal {
                case .animate:
                    if self.flow.needsDisplayLink {
                        self.ensureDisplayLink()
                    }
                    if self.displayLink == nil {
                        self.layoutSlots(at: self.flow.position)
                    }
                case .layoutNow:
                    if self.flow.needsDisplayLink {
                        self.ensureDisplayLink()
                    } else if self.displayLink != nil {
                        self.displayLink?.invalidate()
                        self.displayLink = nil
                    }
                    self.layoutSlots(at: self.flow.position)
                case .stopDisplayLink:
                    if self.displayLink != nil {
                        self.displayLink?.invalidate()
                        self.displayLink = nil
                    }
                }
            }
        }

        func screenDidChange() {
            if let link = displayLink {
                link.invalidate()
                displayLink = nil
            }
            if flow.needsDisplayLink {
                ensureDisplayLink()
            }
        }

        func teardown() {
            displayLink?.invalidate()
            displayLink = nil
            discreteScrollSnap?.cancel()
            discreteScrollSnap = nil
            for entry in prefetchLoads.values { entry.task.cancel() }
            prefetchLoads.removeAll()
            for entry in inFlightLoads.values { entry.task.cancel() }
            inFlightLoads.removeAll()
            flow.clearStepHandler(owner: self)
        }

        private func ensureDisplayLink() {
            guard displayLink == nil, let screen = scnView?.window?.screen else { return }
            let link = screen.displayLink(target: self, selector: #selector(stepDisplayLink(_:)))
            let maxFps = Float(max(60, screen.maximumFramesPerSecond))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: maxFps, preferred: maxFps)
            link.add(to: .main, forMode: .common)
            lastTick = 0
            displayLink = link
        }

        @objc private func stepDisplayLink(_ link: CADisplayLink) {
            let now = link.timestamp
            let nominalDt = max(1.0 / 120.0, link.targetTimestamp - link.timestamp)
            let dt = lastTick > 0 ? max(1.0 / 240.0, now - lastTick) : nominalDt
            lastTick = now
            flow.step(dt: dt, now: CACurrentMediaTime())
            layoutSlots(at: flow.position)
            if !flow.needsDisplayLink {
                displayLink?.invalidate()
                displayLink = nil
            }
        }

        func scheduleDiscreteScrollSnap() {
            discreteScrollSnap?.cancel()
            let work = DispatchWorkItem { [weak self] in
                self?.flow.endScroll()
            }
            discreteScrollSnap = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.14, execute: work)
        }

        private static func signature(for items: [TVItem]) -> Int {
            var hasher = Hasher()
            hasher.combine(items.count)
            for item in items {
                hasher.combine(item.id)
                hasher.combine(item.image?.key)
                hasher.combine(item.dimmed)
            }
            return hasher.finalize()
        }

        func update(items: [TVItem],
                    revision: Int,
                    shape: TVCoverShape,
                    topSafeFraction: CGFloat,
                    bottomSafeFraction: CGFloat,
                    isFlipped: Bool,
                    isInteractive: Bool) {
            let wasInteractive = self.isInteractive
            self.isInteractive = isInteractive
            if wasInteractive && !isInteractive {
                discreteScrollSnap?.cancel()
                discreteScrollSnap = nil
                if flow.isScrubbing {
                    flow.endScroll()
                }
            }
            let shapeChanged = self.shape != shape
            let framingChanged = abs(self.topSafeFraction - topSafeFraction) > 0.002
                || abs(self.bottomSafeFraction - bottomSafeFraction) > 0.002
            let flipChanged = self.isFlipped != isFlipped
            let contentChanged: Bool
            let newSignature: Int
            if self.lastRevision != revision || self.items.count != items.count {
                newSignature = Self.signature(for: items)
                contentChanged = self.items.count != items.count || newSignature != self.lastItemsSignature
            } else {
                newSignature = self.lastItemsSignature
                contentChanged = false
            }
            self.lastRevision = revision
            let positionChanged = self.lastLayoutPosition != flow.position
            guard shapeChanged || framingChanged || flipChanged || contentChanged || positionChanged else { return }

            self.shape = shape
            self.topSafeFraction = topSafeFraction
            self.bottomSafeFraction = bottomSafeFraction
            self.isFlipped = isFlipped

            if shapeChanged {
                applySlotGeometry()
            }
            if shapeChanged || framingChanged {
                updateCameraFraming()
            }
            if contentChanged {
                self.items = items
                self.lastItemsSignature = newSignature
                for entry in prefetchLoads.values { entry.task.cancel() }
                prefetchLoads.removeAll()
                lastPrefetchCenter = nil
                var nearbyIndexByKey: [String: Int] = [:]
                if !items.isEmpty {
                    let center = min(max(0, Int(flow.position.rounded())), items.count - 1)
                    let keepRadius = halfSlots + 6
                    let lo = max(0, center - keepRadius)
                    let hi = min(items.count - 1, center + keepRadius)
                    nearbyIndexByKey.reserveCapacity(hi - lo + 1)
                    for idx in lo...hi {
                        guard let img = items[idx].image, img.hasContent else { continue }
                        let key = img.key
                        if let prev = nearbyIndexByKey[key] {
                            if abs(idx - center) < abs(prev - center) {
                                nearbyIndexByKey[key] = idx
                            }
                        } else {
                            nearbyIndexByKey[key] = idx
                        }
                    }
                }
                for (key, entry) in inFlightLoads {
                    if let newIdx = nearbyIndexByKey[key] {
                        inFlightLoads[key] = (newIdx, entry.token, entry.task)
                    } else {
                        entry.task.cancel()
                        inFlightLoads[key] = nil
                    }
                }
            } else if self.items.count == items.count {
                self.items = items
            }
            layoutSlots(at: flow.position, animateFlip: flipChanged)
        }

        private static let reflectionRatio: CGFloat = 0.56

        private func applySlotGeometry() {
            SCNTransaction.begin()
            SCNTransaction.disableActions = true
            let (w, h): (CGFloat, CGFloat) = shape == .poster ? (1.15, 1.725) : (1.38, 1.38)
            let refH = h * Self.reflectionRatio
            for slot in slots {
                slot.cardGeo.width = w
                slot.cardGeo.height = h
                slot.borderGeo.width = w + 0.024
                slot.borderGeo.height = h + 0.024
                slot.reflectionGeo.width = w
                slot.reflectionGeo.height = refH
                slot.reflectionNode.position = SCNVector3(0, Float(-(h * 0.5 + refH * 0.5 + 0.025)), 0)
                applyTextureTransform(to: slot, texture: slot.cardGeo.firstMaterial?.diffuse.contents)
            }
            SCNTransaction.commit()
        }

        private static func textureAspectRatio(of texture: Any?) -> CGFloat? {
            guard let texture else { return nil }
            let cf = texture as AnyObject
            if CFGetTypeID(cf) == CGImage.typeID {
                let cg = texture as! CGImage
                guard cg.height > 0 else { return nil }
                return CGFloat(cg.width) / CGFloat(cg.height)
            }
            if let img = texture as? NSImage, img.size.height > 0 {
                return img.size.width / img.size.height
            }
            return nil
        }

        private func applyTextureTransform(to slot: CardSlot, texture: Any?) {
            let planeAspect: CGFloat = shape == .poster ? (1.15 / 1.725) : 1.0
            let texAspect = Self.textureAspectRatio(of: texture) ?? (2.0 / 3.0)
            var sx: CGFloat = 1
            var sy: CGFloat = 1
            var tx: CGFloat = 0
            var ty: CGFloat = 0
            if abs(texAspect - planeAspect) >= 0.02 {
                if texAspect < planeAspect {
                    // Center-crop vertically (e.g. 2:3 poster inside 1:1 square frame) without distortion.
                    sy = texAspect / planeAspect
                    ty = (1 - sy) * 0.5
                } else {
                    // Center-crop horizontally (e.g. 16:9 still inside 2:3 or 1:1 frame) without distortion.
                    sx = planeAspect / texAspect
                    tx = (1 - sx) * 0.5
                }
            }
            var cardTransform = SCNMatrix4MakeScale(sx, sy, 1)
            cardTransform.m41 = tx
            cardTransform.m42 = ty

            // Reflection plane height is `reflectionRatio * h` and flipped vertically (scale.y = -1),
            // so sample only the bottom `reflectionRatio` band of the card's cropped UV range.
            let refSy = sy * Self.reflectionRatio
            let refTy = ty + sy * (1 - Self.reflectionRatio)
            var refTransform = SCNMatrix4MakeScale(sx, refSy, 1)
            refTransform.m41 = tx
            refTransform.m42 = refTy

            if let diffuse = slot.cardGeo.firstMaterial?.diffuse {
                diffuse.wrapS = .clamp
                diffuse.wrapT = .clamp
                diffuse.contentsTransform = cardTransform
            }
            if let refDiffuse = slot.reflectionGeo.firstMaterial?.diffuse {
                refDiffuse.wrapS = .clamp
                refDiffuse.wrapT = .clamp
                refDiffuse.contentsTransform = refTransform
            }
        }

        func itemIndex(for hitNode: SCNNode) -> Int? {
            for slot in slots {
                if hitNode === slot.cardNode || hitNode === slot.borderNode || hitNode === slot.root {
                    return slot.assignedIndex
                }
            }
            return nil
        }

        // MARK: C1 Continuous 3D Cover Flow Curve (Ring-Buffer Slot Pool)

        private func layoutSlots(at pos: Double, animateFlip: Bool = false) {
            guard !items.isEmpty else {
                for slot in slots {
                    if !slot.root.isHidden { slot.root.isHidden = true }
                    slot.assignedIndex = nil
                    slot.assignedKey = nil
                }
                lastLayoutPosition = pos
                scnView?.needsDisplay = true
                return
            }
            let slotCount = slots.count
            let center = min(max(0, Int(pos.rounded())), items.count - 1)
            let minIdx = max(0, center - halfSlots)
            let maxIdx = min(items.count - 1, center + halfSlots)

            let cardW: Double = shape == .poster ? 1.15 : 1.38
            let wingGap = cardW * 0.94
            let wingStep = cardW * 0.31
            let m0 = wingGap * 1.25
            let maxAngle = 62.0 * Double.pi / 180.0

            var usedMask: UInt32 = 0

            SCNTransaction.begin()
            let now = CACurrentMediaTime()
            if animateFlip {
                flipAnimatingUntil = now + 0.30
                SCNTransaction.disableActions = false
                SCNTransaction.animationDuration = 0.28
                SCNTransaction.animationTimingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            } else {
                SCNTransaction.disableActions = true
                if now < flipAnimatingUntil {
                    for slot in slots {
                        slot.root.removeAllAnimations()
                        slot.borderNode.removeAllAnimations()
                    }
                    flipAnimatingUntil = 0
                }
            }

            for idx in minIdx...maxIdx {
                let slotIdx = idx % slotCount
                usedMask |= (1 << slotIdx)
                let slot = slots[slotIdx]
                let item = items[idx]

                // Always bind/warm artwork for any index in the ring window (even at opacity 0 on the edge)
                // so textures finish uploading before the cover slides into view.
                let validSource = item.image?.hasContent == true ? item.image : nil
                let key = validSource?.key ?? "none-\(item.id)"
                if slot.assignedIndex != idx || slot.assignedKey != key {
                    slot.assignedIndex = idx
                    slot.assignedKey = key
                    assignArtwork(validSource, to: slot, key: key, index: idx)
                }

                let d = Double(idx) - pos
                let a = abs(d)
                let baseOpacity: CGFloat
                if a <= 5.5 {
                    baseOpacity = 1
                } else if a >= 8.2 {
                    baseOpacity = 0
                } else {
                    baseOpacity = CGFloat(1 - (a - 5.5) / 2.7)
                }

                let isCenteredSlot = (idx == center && a < 0.35)
                let flipOpacity: CGFloat = if isFlipped {
                    isCenteredSlot ? 0.0 : 0.34
                } else {
                    1.0
                }
                let opacity = baseOpacity * flipOpacity

                let shouldHide = !isCenteredSlot && opacity <= 0.01
                if shouldHide {
                    if !slot.root.isHidden { slot.root.isHidden = true }
                    continue
                }

                let sign: Double = d >= 0 ? 1.0 : -1.0
                // Smootherstep u in [0, 1] over a in [0, 1]
                let t = min(max(a, 0), 1)
                let u = t * t * t * (t * (6 * t - 15) + 10)

                // C1 Hermite spline for X over [0, 1], linear wing stack for a > 1
                let xMag: Double
                if a <= 1 {
                    let a2 = a * a
                    let a3 = a2 * a
                    xMag = m0 * (a3 - 2 * a2 + a) + wingGap * (-2 * a3 + 3 * a2) + wingStep * (a3 - a2)
                } else {
                    xMag = wingGap + (a - 1) * wingStep
                }

                // When the centered cover expands into the full-bleed Apple TV+ detail stage,
                // smoothly zoom the centered cover forward from screen center as it fades out,
                // while flanking covers gently part and dim around it.
                let spread = (isFlipped && !isCenteredSlot) ? 0.84 : 0.0
                let x = Float(sign * (xMag + spread))
                let yRot = isFlipped && isCenteredSlot
                    ? Float(0)
                    : Float(-sign * u * maxAngle)
                let zBoost: Double = (isFlipped && isCenteredSlot) ? 0.36 : 0.0
                let z = Float(0.72 * (1 - u) - 0.42 * u - 0.055 * max(0, a - 1) - (isFlipped && !isCenteredSlot ? 0.45 : 0) + zBoost)
                let s = Float((1.0 + 0.08 * (1 - u)) * (isFlipped && isCenteredSlot ? 1.12 : 1.0))

                if slot.root.isHidden != shouldHide { slot.root.isHidden = shouldHide }
                slot.root.position = SCNVector3(x, 0.04 * Float(1 - u), z)
                slot.root.eulerAngles = SCNVector3(0, yRot, 0)
                slot.root.scale = SCNVector3(s, s, s)

                // Draw main cards first (0, writing depth), then reflections front-to-back (100+ with depth writes)
                // so nearer wing reflections occlude farther ones, and finally borderNode (1000, depth-tested
                // without depth writes) so the centered rim renders over flanking cards instead of being overwritten.
                let distBucket = Int((a * 100).rounded())
                slot.cardNode.renderingOrder = 0
                slot.reflectionNode.renderingOrder = 100 + distBucket
                slot.borderNode.renderingOrder = 1000

                let rootOpacity = opacity * (item.dimmed ? 0.52 : 1.0)
                if animateFlip || abs(slot.lastRootOpacity - rootOpacity) > 0.004 {
                    slot.lastRootOpacity = rootOpacity
                    slot.root.opacity = rootOpacity
                }

                // Subtle spotlight falloff on wing covers + crisp highlight rim on centered cover
                let shade = CGFloat(1.0 - 0.36 * u - 0.04 * min(max(0, a - 1), 3))
                if abs(slot.lastShade - shade) > 0.004 {
                    slot.lastShade = shade
                    slot.cardGeo.firstMaterial?.multiply.contents = NSColor(white: shade, alpha: 1)
                }
                let borderOpacity = isFlipped ? 0 : CGFloat(max(0, 1 - a * 2.2)) * 0.85
                if animateFlip || abs(slot.lastBorderOpacity - borderOpacity) > 0.004 {
                    slot.lastBorderOpacity = borderOpacity
                    slot.borderNode.opacity = borderOpacity
                }
            }

            for i in 0..<slotCount where (usedMask & (1 << i)) == 0 {
                let slot = slots[i]
                if !slot.root.isHidden { slot.root.isHidden = true }
                slot.assignedIndex = nil
                slot.assignedKey = nil
            }

            SCNTransaction.commit()
            lastLayoutPosition = pos
            scnView?.needsDisplay = true
            updatePrefetchWindow(around: center)
        }

        // MARK: Async Artwork Loading & Sliding-Window Prefetch

        private func assignArtwork(_ source: ArtworkSource?, to slot: CardSlot, key: String, index: Int) {
            if let cached = textureCache[key] {
                touchTextureCache(key)
                applyTexture(cached, to: slot)
                return
            }
            guard let source, source.hasContent else {
                applyTexture(placeholderTexture, to: slot)
                return
            }
            // Synchronous fast path: hit ArtworkLoader memory cache directly with zero placeholder flash.
            if let memImg = ArtworkLoader.shared.cached(source, maxPixel: TVCoverFlowController.artworkMaxPixel) {
                let tex = Self.textureContent(from: memImg)
                cacheTexture(tex, for: key)
                applyTexture(tex, to: slot)
                return
            }
            if let fallbackImg = ArtworkLoader.shared.anyCached(source) {
                applyTexture(Self.textureContent(from: fallbackImg), to: slot)
            } else {
                applyTexture(placeholderTexture, to: slot)
            }
            if var existing = inFlightLoads[key] {
                existing.index = index
                inFlightLoads[key] = existing
                return
            }

            let token = UUID()
            let task = Task { [weak self] in
                let img = await ArtworkLoader.shared.image(for: source, maxPixel: TVCoverFlowController.artworkMaxPixel)
                guard let self else { return }
                if self.inFlightLoads[key]?.token == token {
                    self.inFlightLoads[key] = nil
                }
                guard !Task.isCancelled, let img else { return }
                let tex = Self.textureContent(from: img)
                self.cacheTexture(tex, for: key)
                var updated = false
                for s in self.slots where s.assignedKey == key {
                    self.applyTexture(tex, to: s)
                    updated = true
                }
                if updated { self.scnView?.needsDisplay = true }
            }
            inFlightLoads[key] = (index, token, task)
        }

        private func updatePrefetchWindow(around center: Int) {
            guard lastPrefetchCenter != center else { return }
            lastPrefetchCenter = center

            // Cancel stale out-of-window loads that are no longer assigned to any slot.
            let cancelDistance = halfSlots + 6
            let activeKeys = Set(slots.compactMap(\.assignedKey))
            for (key, entry) in inFlightLoads where abs(entry.index - center) > cancelDistance && !activeKeys.contains(key) {
                entry.task.cancel()
                inFlightLoads[key] = nil
            }
            for (key, entry) in prefetchLoads where abs(entry.index - center) > cancelDistance {
                entry.task.cancel()
                prefetchLoads[key] = nil
            }

            // Incrementally warm covers just outside the ring window (offsets 10..14) without cancelling
            // nearby prefetches already in progress; cap concurrent prefetches at 3.
            let maxConcurrentPrefetch = 3
            for dist in (halfSlots + 1)...(halfSlots + 5) {
                guard prefetchLoads.count < maxConcurrentPrefetch else { break }
                for candidateIdx in [center + dist, center - dist] {
                    guard prefetchLoads.count < maxConcurrentPrefetch else { break }
                    guard items.indices.contains(candidateIdx),
                          let source = items[candidateIdx].image,
                          source.hasContent else { continue }
                    let key = source.key
                    if textureCache[key] != nil || inFlightLoads[key] != nil || prefetchLoads[key] != nil { continue }
                    if let cached = ArtworkLoader.shared.cached(source, maxPixel: TVCoverFlowController.artworkMaxPixel) {
                        cacheTexture(Self.textureContent(from: cached), for: key)
                        continue
                    }
                    let token = UUID()
                    let task = Task { [weak self] in
                        let img = await ArtworkLoader.shared.image(for: source,
                                                                   maxPixel: TVCoverFlowController.artworkMaxPixel,
                                                                   allowBackendFallback: false)
                        guard let self else { return }
                        if self.prefetchLoads[key]?.token == token {
                            self.prefetchLoads[key] = nil
                        }
                        guard !Task.isCancelled, let img else { return }
                        self.cacheTexture(Self.textureContent(from: img), for: key)
                    }
                    prefetchLoads[key] = (candidateIdx, token, task)
                }
            }
        }

        private func applyTexture(_ texture: Any, to slot: CardSlot) {
            SCNTransaction.begin()
            SCNTransaction.disableActions = true
            slot.cardGeo.firstMaterial?.diffuse.contents = texture
            slot.reflectionGeo.firstMaterial?.diffuse.contents = texture
            applyTextureTransform(to: slot, texture: texture)
            SCNTransaction.commit()
        }

        private func touchTextureCache(_ key: String) {
            if let idx = textureCacheOrder.firstIndex(of: key), idx != textureCacheOrder.count - 1 {
                textureCacheOrder.remove(at: idx)
                textureCacheOrder.append(key)
            }
        }

        private func cacheTexture(_ texture: Any, for key: String) {
            if textureCache[key] != nil {
                touchTextureCache(key)
            } else {
                textureCacheOrder.append(key)
                if textureCacheOrder.count > maxCachedImages {
                    let activeKeys = Set(slots.compactMap(\.assignedKey))
                    if let evictIdx = textureCacheOrder.firstIndex(where: { !activeKeys.contains($0) }) {
                        let evict = textureCacheOrder.remove(at: evictIdx)
                        textureCache.removeValue(forKey: evict)
                    }
                }
            }
            textureCache[key] = texture
        }

        private static func textureContent(from image: NSImage) -> Any {
            var rect = NSRect(origin: .zero, size: image.size)
            if let cg = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) {
                return cg
            }
            return image
        }

        // MARK: Procedural Mask & Placeholder

        private static func makeReflectionMask() -> Any {
            let width = 4
            let height = 256
            let bytesPerRow = width * 4
            var pixels = [UInt8](repeating: 0, count: height * bytesPerRow)
            // reflectionNode is flipped (scale.y = -1) and sized to `reflectionRatio * h`,
            // so bottom rows (bottomUpRow = 0) sit right below the poster bottom edge.
            // Fade out smoothly to 0 by 86% of the reflection height so the bottom 14% is fully
            // transparent, guaranteeing zero visible edge or clipping line at any angle.
            let fadeSpan = Double(height - 1) * 0.86
            for y in 0..<height {
                let bottomUpRow = Double((height - 1) - y)
                let t = max(0.0, 1.0 - (bottomUpRow / fadeSpan))
                let alpha = UInt8(min(255, max(0, Int((0.38 * pow(t, 2.6) * 255.0).rounded()))))
                for x in 0..<width {
                    let off = y * bytesPerRow + x * 4
                    pixels[off] = alpha
                    pixels[off + 1] = alpha
                    pixels[off + 2] = alpha
                    pixels[off + 3] = alpha
                }
            }
            let space = CGColorSpaceCreateDeviceRGB()
            let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            let cgImage: CGImage? = pixels.withUnsafeMutableBytes { buf in
                guard let base = buf.baseAddress,
                      let ctx = CGContext(data: base,
                                          width: width,
                                          height: height,
                                          bitsPerComponent: 8,
                                          bytesPerRow: bytesPerRow,
                                          space: space,
                                          bitmapInfo: bitmapInfo) else { return nil }
                return ctx.makeImage()
            }
            if let cgImage {
                return cgImage
            }
            return NSImage(size: NSSize(width: width, height: height))
        }

        private static func makePlaceholder() -> NSImage {
            let size = NSSize(width: 240, height: 360)
            let img = NSImage(size: size)
            img.lockFocus()
            let rect = NSRect(origin: .zero, size: size)
            let grad = NSGradient(starting: NSColor(white: 0.18, alpha: 1), ending: NSColor(white: 0.09, alpha: 1))
            grad?.draw(in: rect, angle: -90)
            if let sym = NSImage(systemSymbolName: "film", accessibilityDescription: nil) {
                let cfg = NSImage.SymbolConfiguration(pointSize: 48, weight: .light)
                if let tinted = sym.withSymbolConfiguration(cfg) {
                    NSColor(white: 1, alpha: 0.22).set()
                    let s = tinted.size
                    tinted.draw(in: NSRect(x: (size.width - s.width) / 2, y: (size.height - s.height) / 2, width: s.width, height: s.height))
                }
            }
            img.unlockFocus()
            return img
        }
    }
}
