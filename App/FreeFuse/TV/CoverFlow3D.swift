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
/// flooding SwiftUI with per-frame view updates. SwiftUI only observes discrete `centeredIndex`
/// and throttled `normalizedProgress`.
@MainActor
final class TVCoverFlowController: ObservableObject {
    @Published private(set) var centeredIndex = 0
    @Published private(set) var normalizedProgress: Double = 0

    private(set) var count = 0
    var onCenter: ((Int) -> Void)?

    // Continuous render-loop state (read directly by SCNSceneRendererDelegate on main thread)
    private(set) var position: Double = 0
    private var velocity: Double = 0
    private var targetIndex: Int = 0
    private var mode: MotionMode = .idle
    var isIdle: Bool { mode == .idle }
    var onNeedsStep: (() -> Void)?

    private var lastPressTime: CFTimeInterval = 0
    private var lastDirection = 0
    private var rapidCount = 0
    private var lastProgressPublish: CFTimeInterval = 0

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

    func configure(count: Int, start: Int, reset: Bool = false) {
        let oldCount = self.count
        self.count = count
        guard count > 0 else {
            position = 0
            velocity = 0
            targetIndex = 0
            mode = .idle
            setCentered(0, force: true)
            normalizedProgress = 0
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
        publishProgress(force: true)
    }

    func jump(to index: Int) {
        guard count > 0 else { return }
        let clamped = min(max(0, index), count - 1)
        position = Double(clamped)
        targetIndex = clamped
        velocity = 0
        mode = .idle
        setCentered(clamped, force: true)
        publishProgress(force: true)
    }

    func jumpAnimated(to index: Int) {
        guard count > 0 else { return }
        targetIndex = min(max(0, index), count - 1)
        mode = .spring
        onNeedsStep?()
    }

    func stop() {
        velocity = 0
        if count > 0 {
            targetIndex = min(max(0, Int(position.rounded())), count - 1)
            position = Double(targetIndex)
        }
        mode = .idle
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
        } else {
            // Single press: exact 1-item spring step
            let base = mode == .spring ? targetIndex : Int(position.rounded())
            targetIndex = min(max(0, base + direction), count - 1)
            mode = .spring
        }
        onNeedsStep?()
    }

    // MARK: Trackpad / Mouse Wheel & Scrubber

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
        publishProgress(force: false)
        onNeedsStep?()
    }

    func endScroll() {
        guard count > 0 else { return }
        targetIndex = min(max(0, Int(position.rounded())), count - 1)
        mode = .spring
        onNeedsStep?()
    }

    func scrub(to fraction: Double) {
        guard count > 1 else { return }
        mode = .scrub
        velocity = 0
        let f = min(max(0, fraction), 1)
        position = f * Double(count - 1)
        setCentered(Int(position.rounded()))
        publishProgress(force: true)
        onNeedsStep?()
    }

    // MARK: Frame Step (called from SceneKit render thread on main)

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
            publishProgress(force: false)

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
            publishProgress(force: false)

            if abs(position - target) < 0.0012 && abs(velocity) < 0.015 {
                position = target
                velocity = 0
                mode = .idle
                setCentered(targetIndex, force: true)
                publishProgress(force: true)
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

    private func publishProgress(force: Bool) {
        guard count > 1 else {
            if normalizedProgress != 0 { normalizedProgress = 0 }
            return
        }
        let now = CACurrentMediaTime()
        guard force || now - lastProgressPublish > (1.0 / 30.0) else { return }
        lastProgressPublish = now
        let p = min(max(position / Double(count - 1), 0), 1)
        if abs(p - normalizedProgress) > 0.0005 || force {
            normalizedProgress = p
        }
    }

    private func rubber(_ x: Double) -> Double {
        let limit = 0.22
        return limit * x / (limit + x)
    }
}

// MARK: - SceneKit 3D Cover Flow View

struct TVCoverFlow3DView: NSViewRepresentable {
    @ObservedObject var flow: TVCoverFlowController
    let items: [TVItem]
    let shape: TVCoverShape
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
        context.coordinator.update(items: items, shape: shape)
        return view
    }

    func updateNSView(_ nsView: CoverFlowSCNView, context: Context) {
        context.coordinator.onOpen = onOpen
        context.coordinator.update(items: items, shape: shape)
    }

    // MARK: Custom SCNView for Trackpad/Mouse

    final class CoverFlowSCNView: SCNView {
        weak var coordinator: Coordinator?

        override var acceptsFirstResponder: Bool { false }

        override func scrollWheel(with event: NSEvent) {
            guard let coordinator else { super.scrollWheel(with: event); return }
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
            let pt = convert(event.locationInWindow, from: nil)
            let hits = hitTest(pt, options: [
                .searchMode: SCNHitTestSearchMode.closest.rawValue,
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
        private var shape: TVCoverShape = .poster

        /// 19 reusable 3D card slots covering [centered - 9, centered + 9].
        private var slots: [CardSlot] = []
        private let halfSlots = 9

        private var imageCache: [String: NSImage] = [:]
        private var imageCacheOrder: [String] = []
        private var inFlightLoads: [String: Task<Void, Never>] = [:]
        private let maxCachedImages = 64

        private let reflectionMask: NSImage
        private let placeholderImage: NSImage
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

            init(reflectionMask: NSImage, placeholder: NSImage) {
                cardGeo = SCNPlane(width: 1.15, height: 1.725)
                cardGeo.cornerRadius = 0.055
                cardGeo.cornerSegmentCount = 8
                let cardMat = SCNMaterial()
                cardMat.lightingModel = .blinn
                cardMat.shininess = 0.22
                cardMat.specular.contents = NSColor(white: 0.22, alpha: 1)
                cardMat.diffuse.contents = placeholder
                cardMat.diffuse.maxAnisotropy = 16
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
                borderMat.writesToDepthBuffer = false
                borderGeo.materials = [borderMat]
                borderNode.geometry = borderGeo
                borderNode.position = SCNVector3(0, 0, -0.004)
                borderNode.opacity = 0

                reflectionGeo = SCNPlane(width: 1.15, height: 1.725)
                reflectionGeo.cornerRadius = 0.055
                reflectionGeo.cornerSegmentCount = 8
                let refMat = SCNMaterial()
                refMat.lightingModel = .constant
                refMat.diffuse.contents = placeholder
                refMat.diffuse.maxAnisotropy = 8
                refMat.diffuse.mipFilter = .linear
                refMat.transparent.contents = reflectionMask
                refMat.transparencyMode = .aOne
                refMat.writesToDepthBuffer = false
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
            self.placeholderImage = Self.makePlaceholder()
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
            cameraNode.position = SCNVector3(0, 0.10, 4.75)
            cameraNode.look(at: SCNVector3(0, -0.10, 0))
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
                let slot = CardSlot(reflectionMask: reflectionMask, placeholder: placeholderImage)
                slots.append(slot)
                stageNode.addChildNode(slot.root)
            }
        }

        func attach(to view: SCNView) {
            self.scnView = view
            view.scene = scene
            view.pointOfView = cameraNode
            view.backgroundColor = .clear
            view.antialiasingMode = .multisampling4X
            view.isPlaying = false
            view.loops = false
            view.rendersContinuously = false
            view.allowsCameraControl = false
            flow.onNeedsStep = { [weak self] in
                self?.ensureDisplayLink()
                self?.layoutSlots(at: self?.flow.position ?? 0)
            }
        }

        private func ensureDisplayLink() {
            guard displayLink == nil, let screen = scnView?.window?.screen ?? NSScreen.main else { return }
            let link = screen.displayLink(target: self, selector: #selector(stepDisplayLink(_:)))
            link.add(to: .main, forMode: .common)
            lastTick = CACurrentMediaTime()
            displayLink = link
        }

        @objc private func stepDisplayLink(_ link: CADisplayLink) {
            let now = link.timestamp
            let dt = lastTick > 0 ? now - lastTick : (1.0 / 60.0)
            lastTick = now
            flow.step(dt: dt, now: CACurrentMediaTime())
            layoutSlots(at: flow.position)
            if flow.isIdle {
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

        func update(items: [TVItem], shape: TVCoverShape) {
            let oldIDs = self.items.map(\.id)
            let newIDs = items.map(\.id)
            let shapeChanged = self.shape != shape
            self.items = items
            self.shape = shape

            if shapeChanged || oldIDs != newIDs {
                for slot in slots {
                    slot.assignedIndex = nil
                    slot.assignedKey = nil
                }
                applySlotGeometry()
            }
            layoutSlots(at: flow.position)
        }

        private func applySlotGeometry() {
            let (w, h): (CGFloat, CGFloat) = shape == .poster ? (1.15, 1.725) : (1.38, 1.38)
            for slot in slots {
                slot.cardGeo.width = w
                slot.cardGeo.height = h
                slot.borderGeo.width = w + 0.024
                slot.borderGeo.height = h + 0.024
                slot.reflectionGeo.width = w
                slot.reflectionGeo.height = h
                slot.reflectionNode.position = SCNVector3(0, Float(-(h + 0.025)), 0)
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

        // MARK: C1 Continuous 3D Cover Flow Curve

        private func layoutSlots(at pos: Double) {
            guard !items.isEmpty else {
                for slot in slots { slot.root.isHidden = true }
                return
            }
            let center = min(max(0, Int(pos.rounded())), items.count - 1)
            let cardW: Double = shape == .poster ? 1.15 : 1.38
            let wingGap = cardW * 0.94
            let wingStep = cardW * 0.31
            let m0 = wingGap * 1.25
            let maxAngle = 62.0 * Double.pi / 180.0

            SCNTransaction.begin()
            SCNTransaction.disableActions = true

            for (offset, slot) in zip((-halfSlots)...halfSlots, slots) {
                let idx = center + offset
                guard idx >= 0, idx < items.count else {
                    slot.root.isHidden = true
                    slot.assignedIndex = nil
                    continue
                }
                let item = items[idx]
                let d = Double(idx) - pos
                let a = abs(d)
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

                let x = Float(sign * xMag)
                let yRot = Float(-sign * u * maxAngle)
                let z = Float(0.72 * (1 - u) - 0.42 * u - 0.055 * max(0, a - 1))
                let s = Float(1.0 + 0.08 * (1 - u))

                let opacity: CGFloat
                if a <= 5.5 {
                    opacity = 1
                } else if a >= 8.2 {
                    opacity = 0
                } else {
                    opacity = CGFloat(1 - (a - 5.5) / 2.7)
                }

                slot.root.isHidden = opacity <= 0.01
                slot.root.position = SCNVector3(x, 0.04 * Float(1 - u), z)
                slot.root.eulerAngles = SCNVector3(0, yRot, 0)
                slot.root.scale = SCNVector3(s, s, s)
                slot.root.opacity = opacity * (item.dimmed ? 0.52 : 1.0)

                // Subtle spotlight falloff on wing covers + crisp highlight rim on centered cover
                let shade = CGFloat(1.0 - 0.36 * u - 0.04 * min(max(0, a - 1), 3))
                slot.cardGeo.firstMaterial?.multiply.contents = NSColor(white: shade, alpha: 1)
                slot.borderNode.opacity = CGFloat(max(0, 1 - a * 2.2)) * 0.85

                let key = item.image?.key ?? "none-\(item.id)"
                if slot.assignedIndex != idx || slot.assignedKey != key {
                    slot.assignedIndex = idx
                    slot.assignedKey = key
                    assignArtwork(item.image, to: slot, key: key)
                }
            }

            SCNTransaction.commit()
            scnView?.needsDisplay = true
        }

        // MARK: Async Artwork Loading

        private func assignArtwork(_ source: ArtworkSource?, to slot: CardSlot, key: String) {
            if let cached = imageCache[key] {
                applyImage(cached, to: slot)
                return
            }
            applyImage(placeholderImage, to: slot)
            guard let source else { return }
            guard inFlightLoads[key] == nil else { return }

            inFlightLoads[key] = Task { [weak self] in
                let img = await ArtworkLoader.shared.image(for: source)
                guard let self, !Task.isCancelled else { return }
                self.inFlightLoads[key] = nil
                guard let img else { return }
                self.cacheImage(img, for: key)
                for s in self.slots where s.assignedKey == key {
                    self.applyImage(img, to: s)
                }
            }
        }

        private func applyImage(_ image: NSImage, to slot: CardSlot) {
            slot.cardGeo.firstMaterial?.diffuse.contents = image
            slot.reflectionGeo.firstMaterial?.diffuse.contents = image
            scnView?.needsDisplay = true
        }

        private func cacheImage(_ image: NSImage, for key: String) {
            if imageCache[key] == nil {
                imageCacheOrder.append(key)
                if imageCacheOrder.count > maxCachedImages {
                    let evict = imageCacheOrder.removeFirst()
                    imageCache.removeValue(forKey: evict)
                }
            }
            imageCache[key] = image
        }

        // MARK: Procedural Mask & Placeholder

        private static func makeReflectionMask() -> NSImage {
            let size = NSSize(width: 4, height: 256)
            let img = NSImage(size: size)
            img.lockFocus()
            if let ctx = NSGraphicsContext.current?.cgContext {
                let colorspace = CGColorSpaceCreateDeviceRGB()
                // reflectionNode is flipped (scale.y = -1), so row=0 (bottom of image) sits right below
                // the poster bottom edge; fade from 0.42 at row=0 to 0.0 over the bottom 44% of height.
                let cutoff = 256.0 * 0.44
                for row in 0..<256 {
                    let alpha: CGFloat
                    if Double(row) <= cutoff {
                        let t = 1.0 - (Double(row) / cutoff)
                        alpha = 0.42 * t * t
                    } else {
                        alpha = 0
                    }
                    ctx.setFillColor(CGColor(colorSpace: colorspace, components: [1, 1, 1, alpha])!)
                    ctx.fill(CGRect(x: 0, y: CGFloat(row), width: 4, height: 1))
                }
            }
            img.unlockFocus()
            return img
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
