import MetalKit
import QuartzCore
import SwiftUI
import UIKit
import simd

struct OnboardingSceneView: View {
    var step: Int = 0

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    init(step: Int = 0) {
        self.step = step
    }

    var body: some View {
        OnboardingMetalRepresentable(
            step: step,
            reduceMotion: reduceMotion,
            isBackgrounded: scenePhase == .background
        )
        .background(Color.black)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - UIViewRepresentable Bridge

private struct OnboardingMetalRepresentable: UIViewRepresentable {
    let step: Int
    let reduceMotion: Bool
    let isBackgrounded: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(
            step: step,
            reduceMotion: reduceMotion,
            isBackgrounded: isBackgrounded
        )
    }

    func makeUIView(context: Context) -> OnboardingMTKView {
        let device = MTLCreateSystemDefaultDevice()
        let view = OnboardingMTKView(frame: .zero, device: device)
        view.isOpaque = true
        view.backgroundColor = .black
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        view.accessibilityElementsHidden = true
        view.colorPixelFormat = .bgra8Unorm
        view.depthStencilPixelFormat = .depth32Float
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        view.clearDepth = 1.0
        view.framebufferOnly = true
        view.autoResizeDrawable = true
        view.preferredFramesPerSecond = 60

        if let device {
            let sampleCount = device.supportsTextureSampleCount(4) ? 4 : 1
            view.sampleCount = sampleCount
            context.coordinator.configureRenderer(
                device: device,
                colorFormat: view.colorPixelFormat,
                depthFormat: view.depthStencilPixelFormat,
                sampleCount: sampleCount
            )
        }

        let coordinator = context.coordinator
        coordinator.attach(view: view)
        view.delegate = coordinator
        view.onWindowChange = { [weak view, weak coordinator] in
            guard let view, let coordinator else { return }
            coordinator.syncPlaybackState(for: view, forceRedraw: true)
        }

        coordinator.syncPlaybackState(for: view, forceRedraw: true)
        return view
    }

    func updateUIView(_ uiView: OnboardingMTKView, context: Context) {
        context.coordinator.update(
            step: step,
            reduceMotion: reduceMotion,
            isBackgrounded: isBackgrounded,
            in: uiView
        )
    }

    static func dismantleUIView(_ uiView: OnboardingMTKView, coordinator: Coordinator) {
        uiView.isPaused = true
        uiView.enableSetNeedsDisplay = false
        uiView.onWindowChange = nil
        uiView.delegate = nil
        coordinator.teardown()
    }

    @MainActor
    final class Coordinator: NSObject, MTKViewDelegate {
        private static let heroTime: Double = 3.2

        private weak var hostView: OnboardingMTKView?
        private var renderer: OnboardingRenderer?
        private var targetStep: Float
        private var currentStep: Float
        private var stepVelocity: Float = 0
        private var reduceMotion: Bool
        private var isBackgrounded: Bool
        private var isAppBackgrounded: Bool
        private var elapsedTime: Double
        private var lastTimestamp: CFTimeInterval?
        nonisolated(unsafe) private var lifecycleObservers: [NSObjectProtocol] = []

        private var effectivelyBackgrounded: Bool {
            isBackgrounded || isAppBackgrounded || UIApplication.shared.applicationState == .background
        }

        init(step: Int, reduceMotion: Bool, isBackgrounded: Bool) {
            let clamped = Self.clampStep(step)
            self.targetStep = clamped
            self.currentStep = clamped
            self.reduceMotion = reduceMotion
            self.isBackgrounded = isBackgrounded
            self.isAppBackgrounded = (UIApplication.shared.applicationState == .background)
            self.elapsedTime = reduceMotion ? Self.heroTime : 0
            super.init()
        }

        deinit {
            let nc = NotificationCenter.default
            for token in lifecycleObservers {
                nc.removeObserver(token)
            }
        }

        func attach(view: OnboardingMTKView) {
            hostView = view
            isAppBackgrounded = (UIApplication.shared.applicationState == .background)
            removeLifecycleObservers()
            let nc = NotificationCenter.default
            let bg = nc.addObserver(
                forName: UIApplication.didEnterBackgroundNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isAppBackgrounded = true
                    if let view = self.hostView {
                        self.syncPlaybackState(for: view, forceRedraw: false)
                    }
                }
            }
            let fg = nc.addObserver(
                forName: UIApplication.willEnterForegroundNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isAppBackgrounded = false
                    if let view = self.hostView {
                        self.syncPlaybackState(for: view, forceRedraw: true)
                    }
                }
            }
            let active = nc.addObserver(
                forName: UIApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let wasBg = self.isAppBackgrounded
                    self.isAppBackgrounded = false
                    if let view = self.hostView {
                        let wasSuspended = view.isPaused && !view.enableSetNeedsDisplay
                        if wasBg || wasSuspended {
                            self.syncPlaybackState(for: view, forceRedraw: true)
                        }
                    }
                }
            }
            lifecycleObservers = [bg, fg, active]
        }

        private func removeLifecycleObservers() {
            guard !lifecycleObservers.isEmpty else { return }
            let nc = NotificationCenter.default
            for token in lifecycleObservers {
                nc.removeObserver(token)
            }
            lifecycleObservers.removeAll()
        }

        func configureRenderer(
            device: MTLDevice,
            colorFormat: MTLPixelFormat,
            depthFormat: MTLPixelFormat,
            sampleCount: Int
        ) {
            renderer = OnboardingRenderer(
                device: device,
                colorFormat: colorFormat,
                depthFormat: depthFormat,
                sampleCount: sampleCount
            )
        }

        func update(
            step: Int,
            reduceMotion: Bool,
            isBackgrounded: Bool,
            in view: OnboardingMTKView
        ) {
            let newTarget = Self.clampStep(step)
            let stepChanged = abs(newTarget - targetStep) > 1e-5
            let motionChanged = reduceMotion != self.reduceMotion
            let backgroundChanged = isBackgrounded != self.isBackgrounded

            targetStep = newTarget
            self.reduceMotion = reduceMotion
            self.isBackgrounded = isBackgrounded

            if reduceMotion {
                currentStep = targetStep
                stepVelocity = 0
                elapsedTime = Self.heroTime
                lastTimestamp = nil
            } else if motionChanged || backgroundChanged {
                lastTimestamp = nil
            }

            if stepChanged || motionChanged || backgroundChanged {
                syncPlaybackState(for: view, forceRedraw: stepChanged || motionChanged || !isBackgrounded)
            }
        }

        func syncPlaybackState(for view: OnboardingMTKView, forceRedraw: Bool) {
            guard renderer != nil else {
                view.isPaused = true
                view.enableSetNeedsDisplay = false
                return
            }

            hostView = view
            if effectivelyBackgrounded || view.window == nil {
                view.isPaused = true
                view.enableSetNeedsDisplay = false
                lastTimestamp = nil
                return
            }

            if reduceMotion {
                view.isPaused = true
                view.enableSetNeedsDisplay = true
                lastTimestamp = nil
                if forceRedraw {
                    view.setNeedsDisplay()
                }
            } else {
                let wasPaused = view.isPaused
                view.enableSetNeedsDisplay = false
                view.isPaused = false
                if wasPaused {
                    lastTimestamp = nil
                }
            }
        }

        func teardown() {
            removeLifecycleObservers()
            hostView = nil
            renderer = nil
            lastTimestamp = nil
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
            guard size.width >= 1, size.height >= 1 else { return }
            if reduceMotion && !effectivelyBackgrounded && view.window != nil {
                view.setNeedsDisplay()
            }
        }

        func draw(in view: MTKView) {
            guard !effectivelyBackgrounded, let renderer else { return }
            let drawableSize = view.drawableSize
            guard drawableSize.width >= 1, drawableSize.height >= 1 else { return }

            let time: Double
            if reduceMotion {
                time = Self.heroTime
                currentStep = targetStep
                stepVelocity = 0
            } else {
                let now = CACurrentMediaTime()
                let dt: Double
                if let last = lastTimestamp {
                    dt = min(max(now - last, 0), 0.1)
                } else {
                    dt = 0
                }
                lastTimestamp = now
                elapsedTime += dt
                advanceStepSpring(dt: Float(dt))
                time = elapsedTime
            }

            let displayScale = Float(
                view.window?.windowScene?.screen.scale ?? max(1, view.traitCollection.displayScale)
            )
            renderer.render(
                in: view,
                time: time,
                stepProgress: currentStep,
                reduceMotion: reduceMotion,
                displayScale: displayScale
            )
        }

        private func advanceStepSpring(dt: Float) {
            guard dt > 0 else { return }
            let omega: Float = 6.2
            let displacement = currentStep - targetStep
            if abs(displacement) < 1e-4 && abs(stepVelocity) < 1e-4 {
                currentStep = targetStep
                stepVelocity = 0
                return
            }
            let decay = exp(-omega * dt)
            let temp = (stepVelocity + omega * displacement) * dt
            currentStep = targetStep + (displacement + temp) * decay
            stepVelocity = (stepVelocity - omega * temp) * decay
        }

        private static func clampStep(_ step: Int) -> Float {
            Float(min(max(step, 0), 1))
        }
    }
}

private final class OnboardingMTKView: MTKView {
    var onWindowChange: (() -> Void)?
    private var lastBoundsSize: CGSize = .zero

    override func didMoveToWindow() {
        super.didMoveToWindow()
        onWindowChange?()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.size != lastBoundsSize {
            lastBoundsSize = bounds.size
            if isPaused && enableSetNeedsDisplay && window != nil && bounds.width > 0 && bounds.height > 0 {
                setNeedsDisplay()
            }
        }
    }
}

// MARK: - GPU Shared Layouts (byte-exact match with Onboarding.metal)

private struct OnbVertex {
    var px: Float
    var py: Float
    var pz: Float
    var nx: Float
    var ny: Float
    var nz: Float
    var r: Float
    var g: Float
    var b: Float
    var a: Float

    init(pos: SIMD3<Float>, normal: SIMD3<Float> = .zero, color: SIMD4<Float>) {
        px = pos.x
        py = pos.y
        pz = pos.z
        nx = normal.x
        ny = normal.y
        nz = normal.z
        r = color.x
        g = color.y
        b = color.z
        a = color.w
    }
}

private struct OnbUniforms {
    var viewProj: simd_float4x4
    var model: simd_float4x4
    var params: SIMD4<Float>
    var tint: SIMD4<Float>
}

private struct OnbPoint {
    var px: Float
    var py: Float
    var pz: Float
    var phase: Float
    var baseAlpha: Float
    var sizePt: Float

    init(pos: SIMD3<Float>, phase: Float, baseAlpha: Float, sizePt: Float) {
        px = pos.x
        py = pos.y
        pz = pos.z
        self.phase = phase
        self.baseAlpha = baseAlpha
        self.sizePt = sizePt
    }
}

private struct OnbPointUniforms {
    var viewProj: simd_float4x4
    var sweep: SIMD4<Float>
    var scaleAndFade: SIMD4<Float>
}

private struct OnbMeshBuffer {
    let buffer: MTLBuffer
    let vertexCount: Int
}

// MARK: - Metal Renderer

@MainActor
private final class OnboardingRenderer {
    private let commandQueue: MTLCommandQueue
    private let geometryPipeline: MTLRenderPipelineState
    private let pointPipeline: MTLRenderPipelineState
    private let gridPipeline: MTLRenderPipelineState
    private let depthReadWrite: MTLDepthStencilState
    private let depthReadOnly: MTLDepthStencilState

    private let trajectory: OnbTrajectorySpline
    private let opaqueLitTris: OnbMeshBuffer?
    private let translucentFills: OnbMeshBuffer?
    private let translucentLitTris: OnbMeshBuffer?
    private let sceneLines: OnbMeshBuffer?
    private let structuralTubes: OnbMeshBuffer?
    private let lidarPoints: OnbMeshBuffer?
    private let frustumOpaqueTris: OnbMeshBuffer?
    private let frustumFillTris: OnbMeshBuffer?
    private let frustumAccentTris: OnbMeshBuffer?
    private let frustumLines: OnbMeshBuffer?

    init?(
        device: MTLDevice,
        colorFormat: MTLPixelFormat,
        depthFormat: MTLPixelFormat,
        sampleCount: Int
    ) {
        assert(MemoryLayout<OnbVertex>.size == 40 && MemoryLayout<OnbVertex>.stride == 40)
        assert(MemoryLayout<OnbPoint>.size == 24 && MemoryLayout<OnbPoint>.stride == 24)
        assert(MemoryLayout<OnbUniforms>.size == 160 && MemoryLayout<OnbUniforms>.stride == 160)
        assert(MemoryLayout<OnbPointUniforms>.size == 96 && MemoryLayout<OnbPointUniforms>.stride == 96)

        guard
            let queue = device.makeCommandQueue(),
            let library = device.makeDefaultLibrary(),
            let geomVert = library.makeFunction(name: "onb_vertex"),
            let geomFrag = library.makeFunction(name: "onb_fragment"),
            let pointVert = library.makeFunction(name: "onb_point_vertex"),
            let pointFrag = library.makeFunction(name: "onb_point_fragment"),
            let gridVert = library.makeFunction(name: "onb_grid_vertex"),
            let gridFrag = library.makeFunction(name: "onb_grid_fragment")
        else {
            return nil
        }
        queue.label = "witness.onboarding.queue"

        guard
            let geomPSO = Self.makePipeline(
                device: device,
                label: "witness.onboarding.geometry",
                vertex: geomVert,
                fragment: geomFrag,
                colorFormat: colorFormat,
                depthFormat: depthFormat,
                sampleCount: sampleCount
            ),
            let pointPSO = Self.makePipeline(
                device: device,
                label: "witness.onboarding.points",
                vertex: pointVert,
                fragment: pointFrag,
                colorFormat: colorFormat,
                depthFormat: depthFormat,
                sampleCount: sampleCount
            ),
            let gridPSO = Self.makePipeline(
                device: device,
                label: "witness.onboarding.grid",
                vertex: gridVert,
                fragment: gridFrag,
                colorFormat: colorFormat,
                depthFormat: depthFormat,
                sampleCount: sampleCount
            )
        else {
            return nil
        }

        let rwDesc = MTLDepthStencilDescriptor()
        rwDesc.label = "witness.onboarding.depthRW"
        rwDesc.depthCompareFunction = .lessEqual
        rwDesc.isDepthWriteEnabled = true

        let roDesc = MTLDepthStencilDescriptor()
        roDesc.label = "witness.onboarding.depthRO"
        roDesc.depthCompareFunction = .lessEqual
        roDesc.isDepthWriteEnabled = false

        guard
            let depthRW = device.makeDepthStencilState(descriptor: rwDesc),
            let depthRO = device.makeDepthStencilState(descriptor: roDesc)
        else {
            return nil
        }

        let built = OnbSceneBuilder.build()

        self.commandQueue = queue
        self.geometryPipeline = geomPSO
        self.pointPipeline = pointPSO
        self.gridPipeline = gridPSO
        self.depthReadWrite = depthRW
        self.depthReadOnly = depthRO
        self.trajectory = built.trajectory

        self.opaqueLitTris = Self.makeBuffer(device: device, built.opaqueLitTris, label: "onb.opaqueLitTris")
        self.translucentFills = Self.makeBuffer(device: device, built.translucentFills, label: "onb.translucentFills")
        self.translucentLitTris = Self.makeBuffer(device: device, built.translucentLitTris, label: "onb.translucentLitTris")
        self.sceneLines = Self.makeBuffer(device: device, built.sceneLines, label: "onb.sceneLines")
        self.structuralTubes = Self.makeBuffer(device: device, built.structuralTubes, label: "onb.structuralTubes")
        self.lidarPoints = Self.makeBuffer(device: device, built.lidarPoints, label: "onb.lidarPoints")
        self.frustumOpaqueTris = Self.makeBuffer(device: device, built.frustumOpaqueTris, label: "onb.frustumOpaqueTris")
        self.frustumFillTris = Self.makeBuffer(device: device, built.frustumFillTris, label: "onb.frustumFillTris")
        self.frustumAccentTris = Self.makeBuffer(device: device, built.frustumAccentTris, label: "onb.frustumAccentTris")
        self.frustumLines = Self.makeBuffer(device: device, built.frustumLines, label: "onb.frustumLines")
    }

    func render(
        in view: MTKView,
        time: Double,
        stepProgress: Float,
        reduceMotion: Bool,
        displayScale: Float
    ) {
        guard UIApplication.shared.applicationState != .background else { return }
        let size = view.drawableSize
        guard size.width >= 1, size.height >= 1 else { return }
        guard
            let passDescriptor = view.currentRenderPassDescriptor,
            let drawable = view.currentDrawable,
            let commandBuffer = commandQueue.makeCommandBuffer(),
            let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDescriptor)
        else {
            return
        }

        commandBuffer.label = "witness.onboarding.frame"
        encoder.label = "witness.onboarding.pass"
        encoder.setFrontFacing(.counterClockwise)

        let aspect = Float(size.width / size.height)
        let viewProj = makeCameraViewProjection(time: time, stepProgress: stepProgress, aspect: aspect)

        // Smooth camera-frustum glide along the arc-length parameterized trajectory.
        // At t = 3.2 (static Reduce Motion hero pose), s = 0.78 sits in a crisp 3/4 view.
        let glidePhase = (2.0 * Double.pi * time / 18.0) - 0.4272
        let frustumS = Float(0.50 + 0.44 * sin(glidePhase))
        let frustumPos = trajectory.sample(at: frustumS)
        let frustumAim = SIMD3<Float>(0.0, 0.86, 0.03)
        let frustumModel = OnbMath.aimMatrix(from: frustumPos, toward: frustumAim)

        let identity = matrix_identity_float4x4
        let white = SIMD4<Float>(1, 1, 1, 1)

        // Pass A: Opaque depth-writing hero geometry (trajectory tube, keyframe beads, frustum frame, tally dot).
        encoder.setRenderPipelineState(geometryPipeline)
        encoder.setDepthStencilState(depthReadWrite)
        encoder.setCullMode(.back)

        var worldLitUniforms = OnbUniforms(
            viewProj: viewProj,
            model: identity,
            params: SIMD4<Float>(0, 3.4, 6.2, 1.0),
            tint: white
        )
        draw(opaqueLitTris, type: .triangle, uniforms: &worldLitUniforms, encoder: encoder)

        var frustumUniforms = OnbUniforms(
            viewProj: viewProj,
            model: frustumModel,
            params: SIMD4<Float>(0, 0, 0, 2.0),
            tint: white
        )
        draw(frustumOpaqueTris, type: .triangle, uniforms: &frustumUniforms, encoder: encoder)

        // Pass B: Depth-tested, non-depth-writing metric grid, CAD wireframe, LiDAR lattice, and translucent planes.
        encoder.setDepthStencilState(depthReadOnly)

        // Metric floor grid: 0.5 m minor (~0.08 alpha), 1.0 m major (~0.16 alpha), radial fade to #000000.
        encoder.setRenderPipelineState(gridPipeline)
        encoder.setCullMode(.none)
        var gridUniforms = OnbUniforms(
            viewProj: viewProj,
            model: identity,
            params: SIMD4<Float>(0.5, 2.55, 5.60, 2.0),
            tint: SIMD4<Float>(0.949, 0.949, 0.937, 0.195)
        )
        encoder.setVertexBytes(&gridUniforms, length: MemoryLayout<OnbUniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)

        // Subtle architectural fills, reference chart patches, and projected trajectory floor shadow.
        encoder.setRenderPipelineState(geometryPipeline)
        var worldUnlitUniforms = OnbUniforms(
            viewProj: viewProj,
            model: identity,
            params: SIMD4<Float>(0, 3.4, 6.2, 0.0),
            tint: white
        )
        encoder.setCullMode(.none)
        draw(translucentFills, type: .triangle, uniforms: &worldUnlitUniforms, encoder: encoder)

        // Subtle lit matte/chrome sphere body shading (front faces only).
        encoder.setCullMode(.back)
        draw(translucentLitTris, type: .triangle, uniforms: &worldLitUniforms, encoder: encoder)

        // Crisp 3D architectural hairlines, spheres, chart grid, and keyframe drop-ticks.
        encoder.setCullMode(.none)
        draw(sceneLines, type: .line, uniforms: &worldUnlitUniforms, encoder: encoder)

        // Primary structural ultra-thin tubes (back-face culled to prevent double-blending).
        encoder.setCullMode(.back)
        draw(structuralTubes, type: .triangle, uniforms: &worldUnlitUniforms, encoder: encoder)

        // Deterministic LiDAR point lattice with calm outward scan pulse originating at the witness camera.
        if let lidarPoints {
            encoder.setRenderPipelineState(pointPipeline)
            encoder.setCullMode(.none)
            let sweepRadius: Float
            if reduceMotion {
                sweepRadius = 0
            } else {
                let sweepPeriod = 5.4
                let cycle = (time + 1.4).truncatingRemainder(dividingBy: sweepPeriod) / sweepPeriod
                sweepRadius = Float(cycle * 8.2)
            }
            var pointUniforms = OnbPointUniforms(
                viewProj: viewProj,
                sweep: SIMD4<Float>(frustumPos.x, frustumPos.y, frustumPos.z, sweepRadius),
                scaleAndFade: SIMD4<Float>(
                    min(max(displayScale, 1), 4),
                    3.2,
                    5.8,
                    reduceMotion ? 1.0 : 0.0
                )
            )
            encoder.setVertexBuffer(lidarPoints.buffer, offset: 0, index: 0)
            encoder.setVertexBytes(&pointUniforms, length: MemoryLayout<OnbPointUniforms>.stride, index: 1)
            encoder.drawPrimitives(type: .point, vertexStart: 0, vertexCount: lidarPoints.vertexCount)
        }

        // Moving frustum translucent image plane (0.04 alpha), center crosshair ticks, and edge ticks.
        encoder.setRenderPipelineState(geometryPipeline)
        encoder.setCullMode(.none)
        draw(frustumFillTris, type: .triangle, uniforms: &frustumUniforms, encoder: encoder)
        draw(frustumLines, type: .line, uniforms: &frustumUniforms, encoder: encoder)

        encoder.setCullMode(.back)
        draw(frustumAccentTris, type: .triangle, uniforms: &frustumUniforms, encoder: encoder)

        encoder.endEncoding()
        guard UIApplication.shared.applicationState != .background else { return }
        AppForegroundGate.withForegroundCommit {
            commandBuffer.present(drawable)
            commandBuffer.commit()
        }
    }

    private func makeCameraViewProjection(
        time: Double,
        stepProgress: Float,
        aspect: Float
    ) -> simd_float4x4 {
        let s = min(max(stepProgress, 0), 1)
        let degToRad = Float.pi / 180.0

        let baseAz = OnbMath.lerp(39.0, 45.5, s) * degToRad
        let baseEl = OnbMath.lerp(23.5, 30.0, s) * degToRad
        let distance = OnbMath.lerp(7.55, 6.75, s)
        let target = OnbMath.lerp(
            SIMD3<Float>(0.0, 0.90, 0.0),
            SIMD3<Float>(0.02, 0.88, 0.02),
            s
        )

        // Centered cleanly at t = 3.2 so the Reduce Motion pose is the exact balanced hero angle.
        let dtHero = time - 3.2
        let az = baseAz + Float(0.175 * sin(2.0 * Double.pi * dtHero / 30.0))
        let el = baseEl + Float(0.018 * sin(2.0 * Double.pi * dtHero / 22.0))

        let cosEl = cos(el)
        let eye = target + SIMD3<Float>(
            distance * cosEl * sin(az),
            distance * sin(el),
            distance * cosEl * cos(az)
        )

        let safeAspect = max(aspect, 0.25)
        let baseTanHalfY: Float = 0.355
        let baseTanHalfX: Float = 0.415
        let tanHalfY = min(max(baseTanHalfY, baseTanHalfX / safeAspect), 1.35)

        let view = OnbMath.lookAt(eye: eye, target: target, up: SIMD3<Float>(0, 1, 0))
        let proj = OnbMath.perspective(tanHalfY: tanHalfY, aspect: safeAspect, nearZ: 0.15, farZ: 40.0)
        return proj * view
    }

    private func draw(
        _ mesh: OnbMeshBuffer?,
        type: MTLPrimitiveType,
        uniforms: inout OnbUniforms,
        encoder: MTLRenderCommandEncoder
    ) {
        guard let mesh, mesh.vertexCount > 0 else { return }
        encoder.setVertexBuffer(mesh.buffer, offset: 0, index: 0)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<OnbUniforms>.stride, index: 1)
        encoder.drawPrimitives(type: type, vertexStart: 0, vertexCount: mesh.vertexCount)
    }

    private static func makePipeline(
        device: MTLDevice,
        label: String,
        vertex: MTLFunction,
        fragment: MTLFunction,
        colorFormat: MTLPixelFormat,
        depthFormat: MTLPixelFormat,
        sampleCount: Int
    ) -> MTLRenderPipelineState? {
        let desc = MTLRenderPipelineDescriptor()
        desc.label = label
        desc.vertexFunction = vertex
        desc.fragmentFunction = fragment
        desc.rasterSampleCount = sampleCount
        desc.depthAttachmentPixelFormat = depthFormat

        let attachment = desc.colorAttachments[0]
        attachment?.pixelFormat = colorFormat
        attachment?.isBlendingEnabled = true
        attachment?.rgbBlendOperation = .add
        attachment?.alphaBlendOperation = .add
        attachment?.sourceRGBBlendFactor = .sourceAlpha
        attachment?.destinationRGBBlendFactor = .oneMinusSourceAlpha
        attachment?.sourceAlphaBlendFactor = .one
        attachment?.destinationAlphaBlendFactor = .oneMinusSourceAlpha

        return try? device.makeRenderPipelineState(descriptor: desc)
    }

    private static func makeBuffer<T>(
        device: MTLDevice,
        _ elements: [T],
        label: String
    ) -> OnbMeshBuffer? {
        guard !elements.isEmpty else { return nil }
        let buffer = elements.withUnsafeBytes { raw -> MTLBuffer? in
            guard let base = raw.baseAddress, raw.count > 0 else { return nil }
            return device.makeBuffer(bytes: base, length: raw.count, options: .storageModeShared)
        }
        guard let buffer else { return nil }
        buffer.label = label
        return OnbMeshBuffer(buffer: buffer, vertexCount: elements.count)
    }
}

// MARK: - Scene Geometry Builder

private struct OnbBuiltScene {
    let trajectory: OnbTrajectorySpline
    var opaqueLitTris: [OnbVertex] = []
    var translucentFills: [OnbVertex] = []
    var translucentLitTris: [OnbVertex] = []
    var sceneLines: [OnbVertex] = []
    var structuralTubes: [OnbVertex] = []
    var lidarPoints: [OnbPoint] = []
    var frustumOpaqueTris: [OnbVertex] = []
    var frustumFillTris: [OnbVertex] = []
    var frustumAccentTris: [OnbVertex] = []
    var frustumLines: [OnbVertex] = []
}

private enum OnbSceneBuilder {
    // Palette (sRGB values matching Onboarding.metal over #000000).
    private static let inkRGB = SIMD3<Float>(0.949, 0.949, 0.937)    // #F2F2EF
    private static let tallyRGB = SIMD3<Float>(1.0, 0.2706, 0.2275)  // #FF453A

    // Architectural room dimensions (metres, Y-up, centered around (0, 0.9, 0)).
    private static let wallOuter: Float = -2.00
    private static let wallInner: Float = -1.85
    private static let wallEnd: Float = 1.80
    private static let wallH: Float = 2.40
    private static let baseH: Float = 0.11
    private static let baseGapY: Float = 0.092
    private static let baseRecess: Float = 0.022
    private static let colMax: Float = -1.63
    private static let colRecess: Float = 0.016

    // Back-wall doorway.
    private static let doorX0: Float = 0.14
    private static let doorX1: Float = 1.02
    private static let doorH: Float = 2.02
    private static let doorTrim: Float = 0.055

    // Left-wall tall 3×4 industrial mullioned window.
    private static let winZ0: Float = -0.42
    private static let winZ1: Float = 0.72
    private static let winY0: Float = 0.40
    private static let winY1: Float = 2.12

    // Foreground-center gallery plinth and VFX lookdev reference props.
    private static let plinthX0: Float = -0.49
    private static let plinthX1: Float = 0.49
    private static let plinthZ0: Float = -0.27
    private static let plinthZ1: Float = 0.37
    private static let plinthH: Float = 0.72

    private static let sphereR: Float = 0.13
    private static let chromeCenter = SIMD3<Float>(-0.28, 0.90, 0.02)
    private static let greyCenter = SIMD3<Float>(0.02, 0.90, -0.10)

    private static let chartBase = SIMD3<Float>(0.30, 0.721, 0.12)
    private static let chartYaw: Float = 36.0 * .pi / 180.0
    private static let chartTilt: Float = 22.0 * .pi / 180.0
    private static let chartW: Float = 0.24
    private static let chartH: Float = 0.165

    static func build() -> OnbBuiltScene {
        let controlPoints: [SIMD3<Float>] = [
            SIMD3<Float>(-1.18, 1.22, -0.96),
            SIMD3<Float>(-1.28, 1.44,  0.18),
            SIMD3<Float>(-0.66, 1.06,  1.22),
            SIMD3<Float>( 0.42, 0.88,  1.28),
            SIMD3<Float>( 1.20, 1.18,  0.62),
            SIMD3<Float>( 1.26, 1.50, -0.34),
            SIMD3<Float>( 0.76, 1.32, -1.20)
        ]
        let trajectory = OnbTrajectorySpline(controlPoints: controlPoints)
        var scene = OnbBuiltScene(trajectory: trajectory)

        buildRoomShell(into: &scene)
        buildDoorway(into: &scene)
        buildWindow(into: &scene)
        buildPlinthAndProps(into: &scene)
        buildTrajectory(trajectory, into: &scene)
        buildCameraFrustum(into: &scene)
        buildLidarLattice(into: &scene)

        return scene
    }

    private static func ink(_ alpha: Float) -> SIMD4<Float> {
        SIMD4<Float>(inkRGB.x, inkRGB.y, inkRGB.z, alpha)
    }

    private static func tally(_ alpha: Float) -> SIMD4<Float> {
        SIMD4<Float>(tallyRGB.x, tallyRGB.y, tallyRGB.z, alpha)
    }

    // MARK: Room Shell

    private static func buildRoomShell(into scene: inout OnbBuiltScene) {
        let wo = wallOuter
        let wi = wallInner
        let we = wallEnd
        let h = wallH
        let wr = wi - baseRecess
        let cm = colMax
        let cr = cm - colRecess
        let yFloor: Float = 0.001

        // Bright top section-cut perimeter (continuous L-wall with integrated corner column).
        let cutColor = ink(0.68)
        let cutR: Float = 0.0072
        let topLoop: [SIMD3<Float>] = [
            SIMD3<Float>(wo, h, wo),
            SIMD3<Float>(we, h, wo),
            SIMD3<Float>(we, h, wi),
            SIMD3<Float>(cm, h, wi),
            SIMD3<Float>(cm, h, cm),
            SIMD3<Float>(wi, h, cm),
            SIMD3<Float>(wi, h, we),
            SIMD3<Float>(wo, h, we)
        ]
        for i in 0..<topLoop.count {
            let a = topLoop[i]
            let b = topLoop[(i + 1) % topLoop.count]
            let radius: Float = (i == 3 || i == 4) ? 0.0066 : cutR
            addTubeSegment(from: a, to: b, radius: radius, sides: 6, color: cutColor, capped: true, into: &scene.structuralTubes)
        }

        // Non-overlapping whisper-subtle section-cut cap fills.
        let pocheTop = ink(0.050)
        addQuad(
            SIMD3<Float>(wo, h, wo),
            SIMD3<Float>(wo, h, wi),
            SIMD3<Float>(we, h, wi),
            SIMD3<Float>(we, h, wo),
            color: pocheTop,
            into: &scene.translucentFills
        )
        addQuad(
            SIMD3<Float>(wo, h, wi),
            SIMD3<Float>(wo, h, we),
            SIMD3<Float>(wi, h, we),
            SIMD3<Float>(wi, h, wi),
            color: pocheTop,
            into: &scene.translucentFills
        )
        addQuad(
            SIMD3<Float>(wi, h, wi),
            SIMD3<Float>(wi, h, cm),
            SIMD3<Float>(cm, h, cm),
            SIMD3<Float>(cm, h, wi),
            color: pocheTop,
            into: &scene.translucentFills
        )

        // Subtle vertical cutaway end-cap fills.
        let pocheEnd = ink(0.030)
        addQuad(
            SIMD3<Float>(we, yFloor, wo),
            SIMD3<Float>(we, h, wo),
            SIMD3<Float>(we, h, wi),
            SIMD3<Float>(we, yFloor, wi),
            color: pocheEnd,
            into: &scene.translucentFills
        )
        addQuad(
            SIMD3<Float>(wo, yFloor, we),
            SIMD3<Float>(wi, yFloor, we),
            SIMD3<Float>(wi, h, we),
            SIMD3<Float>(wo, h, we),
            color: pocheEnd,
            into: &scene.translucentFills
        )

        // Primary vertical structural edges.
        addTubeSegment(
            from: SIMD3<Float>(wo, yFloor, wo),
            to: SIMD3<Float>(wo, h, wo),
            radius: 0.0054,
            sides: 6,
            color: ink(0.40),
            capped: true,
            into: &scene.structuralTubes
        )
        addTubeSegment(
            from: SIMD3<Float>(we, yFloor, wo),
            to: SIMD3<Float>(we, h, wo),
            radius: 0.0056,
            sides: 6,
            color: ink(0.48),
            capped: true,
            into: &scene.structuralTubes
        )
        addTubeSegment(
            from: SIMD3<Float>(we, baseH, wi),
            to: SIMD3<Float>(we, h, wi),
            radius: 0.0056,
            sides: 6,
            color: ink(0.52),
            capped: true,
            into: &scene.structuralTubes
        )
        addTubeSegment(
            from: SIMD3<Float>(wo, yFloor, we),
            to: SIMD3<Float>(wo, h, we),
            radius: 0.0056,
            sides: 6,
            color: ink(0.48),
            capped: true,
            into: &scene.structuralTubes
        )
        addTubeSegment(
            from: SIMD3<Float>(wi, baseH, we),
            to: SIMD3<Float>(wi, h, we),
            radius: 0.0056,
            sides: 6,
            color: ink(0.52),
            capped: true,
            into: &scene.structuralTubes
        )

        // Corner column with matching recessed shadow-gap base.
        addTubeSegment(
            from: SIMD3<Float>(cm, baseH, cm),
            to: SIMD3<Float>(cm, h, cm),
            radius: 0.0046,
            sides: 6,
            color: ink(0.40),
            capped: true,
            into: &scene.structuralTubes
        )
        addLine(SIMD3<Float>(cm, baseH, wi), SIMD3<Float>(cm, h, wi), color: ink(0.30), into: &scene.sceneLines)
        addLine(SIMD3<Float>(wi, baseH, cm), SIMD3<Float>(wi, h, cm), color: ink(0.30), into: &scene.sceneLines)

        addLine(SIMD3<Float>(cm, baseH, wi), SIMD3<Float>(cm, baseH, cm), color: ink(0.34), into: &scene.sceneLines)
        addLine(SIMD3<Float>(cm, baseH, cm), SIMD3<Float>(wi, baseH, cm), color: ink(0.34), into: &scene.sceneLines)
        addLine(SIMD3<Float>(cr, baseH, wr), SIMD3<Float>(cr, baseH, cr), color: ink(0.20), into: &scene.sceneLines)
        addLine(SIMD3<Float>(cr, baseH, cr), SIMD3<Float>(wr, baseH, cr), color: ink(0.20), into: &scene.sceneLines)
        addLine(SIMD3<Float>(cr, yFloor, wr), SIMD3<Float>(cr, yFloor, cr), color: ink(0.28), into: &scene.sceneLines)
        addLine(SIMD3<Float>(cr, yFloor, cr), SIMD3<Float>(wr, yFloor, cr), color: ink(0.28), into: &scene.sceneLines)
        addLine(SIMD3<Float>(cr, yFloor, cr), SIMD3<Float>(cr, baseH, cr), color: ink(0.28), into: &scene.sceneLines)
        addLine(SIMD3<Float>(cm, baseH, cm), SIMD3<Float>(cr, baseH, cr), color: ink(0.24), into: &scene.sceneLines)

        // Recessed baseboards (back wall split cleanly around doorway casing; left wall continuous).
        addBackBaseboard(x0: cm, x1: doorX0 - doorTrim, into: &scene.sceneLines)
        addBackBaseboard(x0: doorX1 + doorTrim, x1: we, into: &scene.sceneLines)
        addLeftBaseboard(z0: cm, z1: we, into: &scene.sceneLines)

        // Outer wall floor lines and cutaway-end floor caps.
        addLine(SIMD3<Float>(wo, yFloor, wo), SIMD3<Float>(doorX0, yFloor, wo), color: ink(0.28), into: &scene.sceneLines)
        addLine(SIMD3<Float>(doorX1, yFloor, wo), SIMD3<Float>(we, yFloor, wo), color: ink(0.28), into: &scene.sceneLines)
        addLine(SIMD3<Float>(wo, yFloor, wo), SIMD3<Float>(wo, yFloor, we), color: ink(0.28), into: &scene.sceneLines)
        addLine(SIMD3<Float>(we, yFloor, wo), SIMD3<Float>(we, yFloor, wr), color: ink(0.38), into: &scene.sceneLines)
        addLine(SIMD3<Float>(wo, yFloor, we), SIMD3<Float>(wr, yFloor, we), color: ink(0.38), into: &scene.sceneLines)

        // Open-side cutaway room footprint hairline + subtle corner registration L-tick.
        addLine(SIMD3<Float>(we, yFloor, wi), SIMD3<Float>(we, yFloor, we), color: ink(0.20), into: &scene.sceneLines)
        addLine(SIMD3<Float>(wi, yFloor, we), SIMD3<Float>(we, yFloor, we), color: ink(0.20), into: &scene.sceneLines)
        addLine(SIMD3<Float>(we, 0.002, we - 0.11), SIMD3<Float>(we, 0.002, we), color: ink(0.42), into: &scene.sceneLines)
        addLine(SIMD3<Float>(we - 0.11, 0.002, we), SIMD3<Float>(we, 0.002, we), color: ink(0.42), into: &scene.sceneLines)
    }

    private static func addBackBaseboard(x0: Float, x1: Float, into lines: inout [OnbVertex]) {
        let wi = wallInner
        let wr = wi - baseRecess
        let y0: Float = 0.001
        addLine(SIMD3<Float>(x0, baseH, wi), SIMD3<Float>(x1, baseH, wi), color: ink(0.36), into: &lines)
        addLine(SIMD3<Float>(x0, baseH, wr), SIMD3<Float>(x1, baseH, wr), color: ink(0.20), into: &lines)
        addLine(SIMD3<Float>(x0, baseGapY, wr), SIMD3<Float>(x1, baseGapY, wr), color: ink(0.16), into: &lines)
        addLine(SIMD3<Float>(x0, y0, wr), SIMD3<Float>(x1, y0, wr), color: ink(0.30), into: &lines)
        for x in [x0, x1] {
            addLine(SIMD3<Float>(x, baseH, wi), SIMD3<Float>(x, baseH, wr), color: ink(0.30), into: &lines)
            addLine(SIMD3<Float>(x, y0, wr), SIMD3<Float>(x, baseH, wr), color: ink(0.32), into: &lines)
        }
    }

    private static func addLeftBaseboard(z0: Float, z1: Float, into lines: inout [OnbVertex]) {
        let wi = wallInner
        let wr = wi - baseRecess
        let y0: Float = 0.001
        addLine(SIMD3<Float>(wi, baseH, z0), SIMD3<Float>(wi, baseH, z1), color: ink(0.36), into: &lines)
        addLine(SIMD3<Float>(wr, baseH, z0), SIMD3<Float>(wr, baseH, z1), color: ink(0.20), into: &lines)
        addLine(SIMD3<Float>(wr, baseGapY, z0), SIMD3<Float>(wr, baseGapY, z1), color: ink(0.16), into: &lines)
        addLine(SIMD3<Float>(wr, y0, z0), SIMD3<Float>(wr, y0, z1), color: ink(0.30), into: &lines)
        for z in [z0, z1] {
            addLine(SIMD3<Float>(wi, baseH, z), SIMD3<Float>(wr, baseH, z), color: ink(0.30), into: &lines)
            addLine(SIMD3<Float>(wr, y0, z), SIMD3<Float>(wr, baseH, z), color: ink(0.32), into: &lines)
        }
    }

    // MARK: Back-Wall Doorway

    private static func buildDoorway(into scene: inout OnbBuiltScene) {
        let x0 = doorX0
        let x1 = doorX1
        let h = doorH
        let zi = wallInner
        let zo = wallOuter
        let y0: Float = 0.001

        // Primary inner portal opening.
        let frameColor = ink(0.45)
        addTubeSegment(from: SIMD3<Float>(x0, y0, zi), to: SIMD3<Float>(x0, h, zi), radius: 0.0050, sides: 6, color: frameColor, capped: true, into: &scene.structuralTubes)
        addTubeSegment(from: SIMD3<Float>(x0, h, zi), to: SIMD3<Float>(x1, h, zi), radius: 0.0050, sides: 6, color: frameColor, capped: true, into: &scene.structuralTubes)
        addTubeSegment(from: SIMD3<Float>(x1, h, zi), to: SIMD3<Float>(x1, y0, zi), radius: 0.0050, sides: 6, color: frameColor, capped: true, into: &scene.structuralTubes)

        // Outer opening & deep jamb reveals.
        addLine(SIMD3<Float>(x0, y0, zo), SIMD3<Float>(x0, h, zo), color: ink(0.30), into: &scene.sceneLines)
        addLine(SIMD3<Float>(x0, h, zo), SIMD3<Float>(x1, h, zo), color: ink(0.30), into: &scene.sceneLines)
        addLine(SIMD3<Float>(x1, h, zo), SIMD3<Float>(x1, y0, zo), color: ink(0.30), into: &scene.sceneLines)

        addLine(SIMD3<Float>(x0, y0, zi), SIMD3<Float>(x0, y0, zo), color: ink(0.34), into: &scene.sceneLines)
        addLine(SIMD3<Float>(x0, h, zi), SIMD3<Float>(x0, h, zo), color: ink(0.34), into: &scene.sceneLines)
        addLine(SIMD3<Float>(x1, h, zi), SIMD3<Float>(x1, h, zo), color: ink(0.34), into: &scene.sceneLines)
        addLine(SIMD3<Float>(x1, y0, zi), SIMD3<Float>(x1, y0, zo), color: ink(0.34), into: &scene.sceneLines)

        // Clean minimal architrave casing with 45-degree corner miters.
        let zc = zi + 0.008
        let cx0 = x0 - doorTrim
        let cx1 = x1 + doorTrim
        let ch = h + doorTrim
        addLine(SIMD3<Float>(cx0, y0, zc), SIMD3<Float>(cx0, ch, zc), color: ink(0.30), into: &scene.sceneLines)
        addLine(SIMD3<Float>(cx0, ch, zc), SIMD3<Float>(cx1, ch, zc), color: ink(0.30), into: &scene.sceneLines)
        addLine(SIMD3<Float>(cx1, ch, zc), SIMD3<Float>(cx1, y0, zc), color: ink(0.30), into: &scene.sceneLines)
        addLine(SIMD3<Float>(cx0, y0, zc), SIMD3<Float>(x0, y0, zc), color: ink(0.28), into: &scene.sceneLines)
        addLine(SIMD3<Float>(x1, y0, zc), SIMD3<Float>(cx1, y0, zc), color: ink(0.28), into: &scene.sceneLines)
        addLine(SIMD3<Float>(x0, h, zi), SIMD3<Float>(cx0, ch, zc), color: ink(0.24), into: &scene.sceneLines)
        addLine(SIMD3<Float>(x1, h, zi), SIMD3<Float>(cx1, ch, zc), color: ink(0.24), into: &scene.sceneLines)

        // Recessed door-stop rebate and crisp threshold.
        let zs = (zi + zo) * 0.5
        let inset: Float = 0.015
        addLine(SIMD3<Float>(x0 + inset, y0, zs), SIMD3<Float>(x0 + inset, h - inset, zs), color: ink(0.24), into: &scene.sceneLines)
        addLine(SIMD3<Float>(x0 + inset, h - inset, zs), SIMD3<Float>(x1 - inset, h - inset, zs), color: ink(0.24), into: &scene.sceneLines)
        addLine(SIMD3<Float>(x1 - inset, h - inset, zs), SIMD3<Float>(x1 - inset, y0, zs), color: ink(0.24), into: &scene.sceneLines)

        addLine(SIMD3<Float>(x0, 0.0015, zi), SIMD3<Float>(x1, 0.0015, zi), color: ink(0.22), into: &scene.sceneLines)
        addLine(SIMD3<Float>(x0, 0.0015, zo), SIMD3<Float>(x1, 0.0015, zo), color: ink(0.18), into: &scene.sceneLines)
    }

    // MARK: Left-Wall 3×4 Industrial Mullioned Window

    private static func buildWindow(into scene: inout OnbBuiltScene) {
        let xi = wallInner
        let xo = wallOuter
        let z0 = winZ0
        let z1 = winZ1
        let y0 = winY0
        let y1 = winY1

        // Primary inner opening rectangle.
        let innerCorners = [
            SIMD3<Float>(xi, y0, z0),
            SIMD3<Float>(xi, y0, z1),
            SIMD3<Float>(xi, y1, z1),
            SIMD3<Float>(xi, y1, z0)
        ]
        for i in 0..<4 {
            addTubeSegment(
                from: innerCorners[i],
                to: innerCorners[(i + 1) % 4],
                radius: 0.0050,
                sides: 6,
                color: ink(0.45),
                capped: true,
                into: &scene.structuralTubes
            )
        }

        // Outer opening & deep reveal edges.
        let outerCorners = [
            SIMD3<Float>(xo, y0, z0),
            SIMD3<Float>(xo, y0, z1),
            SIMD3<Float>(xo, y1, z1),
            SIMD3<Float>(xo, y1, z0)
        ]
        for i in 0..<4 {
            addLine(outerCorners[i], outerCorners[(i + 1) % 4], color: ink(0.30), into: &scene.sceneLines)
            addLine(innerCorners[i], outerCorners[i], color: ink(0.34), into: &scene.sceneLines)
        }

        // Subtle projecting architectural sill.
        addBoxLines(
            min: SIMD3<Float>(xo - 0.032, y0 - 0.032, z0 - 0.04),
            max: SIMD3<Float>(xi + 0.024, y0, z1 + 0.04),
            color: ink(0.34),
            into: &scene.sceneLines
        )

        // Recessed steel perimeter frame + glazing bead.
        let xf: Float = -1.914
        let xb: Float = -1.938
        let xm: Float = -1.926
        let bead: Float = 0.026
        let gz0 = z0 + bead
        let gz1 = z1 - bead
        let gy0 = y0 + bead
        let gy1 = y1 - bead

        addRectYZ(x: xf, y0: y0, y1: y1, z0: z0, z1: z1, color: ink(0.34), into: &scene.sceneLines)
        addRectYZ(x: xb, y0: y0, y1: y1, z0: z0, z1: z1, color: ink(0.22), into: &scene.sceneLines)
        addRectYZ(x: xf, y0: gy0, y1: gy1, z0: gz0, z1: gz1, color: ink(0.32), into: &scene.sceneLines)

        // 2 vertical mullions (3 columns) with subtle steel-section depth line.
        let cols = 3
        let innerW = gz1 - gz0
        for c in 1..<cols {
            let z = gz0 + innerW * (Float(c) / Float(cols))
            addLine(SIMD3<Float>(xf, gy0, z), SIMD3<Float>(xf, gy1, z), color: ink(0.46), into: &scene.sceneLines)
            addLine(SIMD3<Float>(xb, gy0, z), SIMD3<Float>(xb, gy1, z), color: ink(0.24), into: &scene.sceneLines)
        }

        // 3 horizontal transoms (4 rows) with subtle steel-section depth line.
        let rows = 4
        let innerH = gy1 - gy0
        for r in 1..<rows {
            let y = gy0 + innerH * (Float(r) / Float(rows))
            addLine(SIMD3<Float>(xf, y, gz0), SIMD3<Float>(xf, y, gz1), color: ink(0.44), into: &scene.sceneLines)
            addLine(SIMD3<Float>(xb, y, gz0), SIMD3<Float>(xb, y, gz1), color: ink(0.22), into: &scene.sceneLines)
        }

        // Whisper-subtle glazing sheen.
        addQuad(
            SIMD3<Float>(xm, gy0, gz0),
            SIMD3<Float>(xm, gy0, gz1),
            SIMD3<Float>(xm, gy1, gz1),
            SIMD3<Float>(xm, gy1, gz0),
            color: ink(0.016),
            into: &scene.translucentFills
        )
    }

    // MARK: Plinth, Chrome & Grey Reference Spheres, and Tilted Chart

    private static func buildPlinthAndProps(into scene: inout OnbBuiltScene) {
        let x0 = plinthX0
        let x1 = plinthX1
        let z0 = plinthZ0
        let z1 = plinthZ1
        let h = plinthH

        // Recessed toe-kick matching the room's shadow-gap baseboard.
        addBoxLines(
            min: SIMD3<Float>(x0 + 0.06, 0.001, z0 + 0.06),
            max: SIMD3<Float>(x1 - 0.06, 0.055, z1 - 0.06),
            color: ink(0.24),
            into: &scene.sceneLines
        )

        // Main gallery plinth body.
        let bx0 = x0 + 0.015
        let bx1 = x1 - 0.015
        let bz0 = z0 + 0.015
        let bz1 = z1 - 0.015
        let bodyTop: Float = 0.688
        addBoxLines(
            min: SIMD3<Float>(bx0, 0.055, bz0),
            max: SIMD3<Float>(bx1, bodyTop, bz1),
            color: ink(0.38),
            into: &scene.sceneLines
        )

        // Thin floating top-plate reveal pins.
        let plateBot: Float = 0.696
        for px in [x0 + 0.032, x1 - 0.032] {
            for pz in [z0 + 0.032, z1 - 0.032] {
                addLine(
                    SIMD3<Float>(px, bodyTop, pz),
                    SIMD3<Float>(px, plateBot, pz),
                    color: ink(0.24),
                    into: &scene.sceneLines
                )
            }
        }

        // Top plate underside + corner verticals.
        let botCorners = [
            SIMD3<Float>(x0, plateBot, z0),
            SIMD3<Float>(x1, plateBot, z0),
            SIMD3<Float>(x1, plateBot, z1),
            SIMD3<Float>(x0, plateBot, z1)
        ]
        let topCorners = [
            SIMD3<Float>(x0, h, z0),
            SIMD3<Float>(x1, h, z0),
            SIMD3<Float>(x1, h, z1),
            SIMD3<Float>(x0, h, z1)
        ]
        for i in 0..<4 {
            let j = (i + 1) % 4
            addLine(botCorners[i], botCorners[j], color: ink(0.32), into: &scene.sceneLines)
            addLine(botCorners[i], topCorners[i], color: ink(0.36), into: &scene.sceneLines)
            addTubeSegment(
                from: topCorners[i],
                to: topCorners[j],
                radius: 0.0052,
                sides: 6,
                color: ink(0.56),
                capped: true,
                into: &scene.structuralTubes
            )
        }

        // Subtle plinth top surface tone.
        addQuad(
            topCorners[0],
            topCorners[3],
            topCorners[2],
            topCorners[1],
            color: ink(0.030),
            into: &scene.translucentFills
        )

        // Chrome (mirror) reference sphere — crisp, brighter wireframe + delicate key-light reflection ring.
        addLatLongSphere(
            center: chromeCenter,
            radius: sphereR,
            meridians: 6,
            primeMeridianAlpha: 0.64,
            meridianAlpha: 0.44,
            equatorAlpha: 0.68,
            latitudeAlpha: 0.42,
            into: &scene.sceneLines
        )
        let specDir = simd_normalize(SIMD3<Float>(0.42, 0.72, 0.55))
        let specU = simd_normalize(simd_cross(SIMD3<Float>(0, 1, 0), specDir))
        let specV = simd_cross(specDir, specU)
        let specAngle: Float = 14.0 * .pi / 180.0
        addCircle(
            center: chromeCenter + specDir * (sphereR * cos(specAngle)),
            axisU: specU,
            axisV: specV,
            radius: sphereR * sin(specAngle),
            segments: 20,
            color: ink(0.72),
            into: &scene.sceneLines
        )
        addUVSphere(
            center: chromeCenter,
            radius: sphereR * 0.996,
            stacks: 16,
            slices: 24,
            color: ink(0.025),
            into: &scene.translucentLitTris
        )
        addSphereStand(center: chromeCenter, radius: sphereR, baseY: h + 0.001, alpha: 0.46, into: &scene.sceneLines)

        // 18% neutral grey (matte) reference sphere — calmer wireframe + soft lit matte surface.
        addLatLongSphere(
            center: greyCenter,
            radius: sphereR,
            meridians: 5,
            primeMeridianAlpha: 0.28,
            meridianAlpha: 0.26,
            equatorAlpha: 0.36,
            latitudeAlpha: 0.25,
            into: &scene.sceneLines
        )
        addUVSphere(
            center: greyCenter,
            radius: sphereR * 0.996,
            stacks: 18,
            slices: 28,
            color: ink(0.095),
            into: &scene.translucentLitTris
        )
        addSphereStand(center: greyCenter, radius: sphereR, baseY: h + 0.001, alpha: 0.35, into: &scene.sceneLines)

        // Tiny tilted 6×4 monochrome reference chart with delicate easel strut.
        buildReferenceChart(into: &scene)
    }

    private static func addSphereStand(
        center: SIMD3<Float>,
        radius: Float,
        baseY: Float,
        alpha: Float,
        into lines: inout [OnbVertex]
    ) {
        let topY = center.y - radius
        let axisX = SIMD3<Float>(1, 0, 0)
        let axisZ = SIMD3<Float>(0, 0, 1)
        addLine(
            SIMD3<Float>(center.x, baseY, center.z),
            SIMD3<Float>(center.x, topY, center.z),
            color: ink(alpha),
            into: &lines
        )
        addCircle(
            center: SIMD3<Float>(center.x, baseY, center.z),
            axisU: axisX,
            axisV: axisZ,
            radius: 0.044,
            segments: 24,
            color: ink(alpha * 0.92),
            into: &lines
        )
        addCircle(
            center: SIMD3<Float>(center.x, topY + 0.001, center.z),
            axisU: axisX,
            axisV: axisZ,
            radius: 0.017,
            segments: 16,
            color: ink(alpha * 0.85),
            into: &lines
        )
    }

    private static func buildReferenceChart(into scene: inout OnbBuiltScene) {
        let right = SIMD3<Float>(cos(chartYaw), 0, -sin(chartYaw))
        let fwdHoriz = SIMD3<Float>(sin(chartYaw), 0, cos(chartYaw))
        let up = SIMD3<Float>(0, cos(chartTilt), 0) - fwdHoriz * sin(chartTilt)
        let normal = fwdHoriz * cos(chartTilt) + SIMD3<Float>(0, sin(chartTilt), 0)

        let hw = chartW * 0.5
        let thickness: Float = 0.006

        func pt(_ u: Float, _ v: Float, _ n: Float = 0) -> SIMD3<Float> {
            chartBase + right * u + up * v + normal * n
        }

        let front = [pt(-hw, 0), pt(hw, 0), pt(hw, chartH), pt(-hw, chartH)]
        let back = [pt(-hw, 0, -thickness), pt(hw, 0, -thickness), pt(hw, chartH, -thickness), pt(-hw, chartH, -thickness)]

        for i in 0..<4 {
            let j = (i + 1) % 4
            addLine(front[i], front[j], color: ink(0.60), into: &scene.sceneLines)
            addLine(back[i], back[j], color: ink(0.24), into: &scene.sceneLines)
            addLine(front[i], back[i], color: ink(0.32), into: &scene.sceneLines)
        }

        addQuad(front[0], front[1], front[2], front[3], color: ink(0.032), into: &scene.translucentFills)

        // 6×4 reference patch grid (bottom row = neutral grayscale ramp, upper rows = calm tonal patches).
        let margin: Float = 0.014
        let gx0 = -hw + margin
        let gx1 = hw - margin
        let gy0 = margin
        let gy1 = chartH - margin
        let cols = 6
        let rows = 4
        let cellW = (gx1 - gx0) / Float(cols)
        let cellH = (gy1 - gy0) / Float(rows)

        for c in 0...cols {
            let u = gx0 + cellW * Float(c)
            addLine(pt(u, gy0, 0.0005), pt(u, gy1, 0.0005), color: ink(0.28), into: &scene.sceneLines)
        }
        for r in 0...rows {
            let v = gy0 + cellH * Float(r)
            addLine(pt(gx0, v, 0.0005), pt(gx1, v, 0.0005), color: ink(0.28), into: &scene.sceneLines)
        }

        let patchAlphas: [[Float]] = [
            [0.145, 0.112, 0.082, 0.055, 0.032, 0.012],
            [0.030, 0.068, 0.044, 0.120, 0.052, 0.062],
            [0.072, 0.038, 0.058, 0.026, 0.095, 0.088],
            [0.036, 0.092, 0.054, 0.042, 0.066, 0.104]
        ]
        let pad: Float = 0.003
        for r in 0..<rows {
            for c in 0..<cols {
                let u0 = gx0 + cellW * Float(c) + pad
                let u1 = gx0 + cellW * Float(c + 1) - pad
                let v0 = gy0 + cellH * Float(r) + pad
                let v1 = gy0 + cellH * Float(r + 1) - pad
                addQuad(
                    pt(u0, v0, 0.001),
                    pt(u1, v0, 0.001),
                    pt(u1, v1, 0.001),
                    pt(u0, v1, 0.001),
                    color: ink(patchAlphas[r][c]),
                    into: &scene.translucentFills
                )
            }
        }

        // Minimal rear easel strut resting on the plinth top.
        let strutTop = pt(0, chartH * 0.68, -thickness)
        let strutFoot = chartBase - fwdHoriz * 0.095
        addLine(strutTop, strutFoot, color: ink(0.32), into: &scene.sceneLines)
        addLine(strutFoot - right * 0.03, strutFoot + right * 0.03, color: ink(0.28), into: &scene.sceneLines)
    }

    // MARK: Iconic #FF453A 3D Camera Trajectory

    private static func buildTrajectory(_ spline: OnbTrajectorySpline, into scene: inout OnbBuiltScene) {
        let sampleCount = 161
        var points: [SIMD3<Float>] = []
        points.reserveCapacity(sampleCount)
        for i in 0..<sampleCount {
            let s = Float(i) / Float(sampleCount - 1)
            points.append(spline.sample(at: s))
        }

        // Crisp 8-sided 3D tube using a parallel-transport (rotation-minimizing) frame.
        let tubeRadius: Float = 0.016
        addPolylineTube(
            points: points,
            radius: tubeRadius,
            sides: 8,
            color: tally(1.0),
            capped: true,
            into: &scene.opaqueLitTris
        )

        // Faint projected floor shadow ribbon (#FF453A at 0.16 alpha).
        let shadowY: Float = 0.003
        let shadowHalfW: Float = 0.011
        let shadowColor = tally(0.16)
        var perps: [SIMD3<Float>] = []
        perps.reserveCapacity(sampleCount)
        var lastPerp = SIMD3<Float>(shadowHalfW, 0, 0)
        for i in 0..<sampleCount {
            let prev = points[max(i - 1, 0)]
            let next = points[min(i + 1, sampleCount - 1)]
            let d = SIMD2<Float>(next.x - prev.x, next.z - prev.z)
            let len = simd_length(d)
            if len > 1e-4 {
                let t = d / len
                lastPerp = SIMD3<Float>(-t.y, 0, t.x) * shadowHalfW
            }
            perps.append(lastPerp)
        }
        for i in 0..<(sampleCount - 1) {
            let p0 = SIMD3<Float>(points[i].x, shadowY, points[i].z)
            let p1 = SIMD3<Float>(points[i + 1].x, shadowY, points[i + 1].z)
            addQuad(
                p0 - perps[i],
                p0 + perps[i],
                p1 + perps[i + 1],
                p1 - perps[i + 1],
                color: shadowColor,
                into: &scene.translucentFills
            )
        }

        // 9 evenly spaced keyframes with delicate vertical drop-ticks, floor crosshairs, and precision nodes.
        let keyframeCount = 9
        let tickArm: Float = 0.038
        for k in 0..<keyframeCount {
            let s = Float(k) / Float(keyframeCount - 1)
            let p = spline.sample(at: s)
            let foot = SIMD3<Float>(p.x, 0.0035, p.z)
            let top = SIMD3<Float>(p.x, max(p.y - tubeRadius, 0.01), p.z)

            addLine(foot, top, colorA: tally(0.14), colorB: tally(0.40), into: &scene.sceneLines)
            addLine(
                foot - SIMD3<Float>(tickArm, 0, 0),
                foot + SIMD3<Float>(tickArm, 0, 0),
                color: tally(0.32),
                into: &scene.sceneLines
            )
            addLine(
                foot - SIMD3<Float>(0, 0, tickArm),
                foot + SIMD3<Float>(0, 0, tickArm),
                color: tally(0.32),
                into: &scene.sceneLines
            )

            addUVSphere(
                center: p,
                radius: 0.0225,
                stacks: 8,
                slices: 12,
                color: tally(1.0),
                into: &scene.opaqueLitTris
            )
        }
    }

    // MARK: Moving Wireframe Camera Frustum (local space, apex at origin, looking down -Z)

    private static func buildCameraFrustum(into scene: inout OnbBuiltScene) {
        let depth: Float = 0.44
        let hw: Float = 0.215
        let hh: Float = 0.121 // 16:9 cinema aspect ratio
        let z = -depth

        let corners = [
            SIMD3<Float>(-hw, -hh, z),
            SIMD3<Float>( hw, -hh, z),
            SIMD3<Float>( hw,  hh, z),
            SIMD3<Float>(-hw,  hh, z)
        ]

        let frameColor = ink(1.0)
        let borderR: Float = 0.0080
        let rayR: Float = 0.0064

        for i in 0..<4 {
            let a = corners[i]
            let b = corners[(i + 1) % 4]
            addTubeSegment(from: a, to: b, radius: borderR, sides: 6, color: frameColor, capped: false, into: &scene.frustumOpaqueTris)
            addUVSphere(center: a, radius: borderR, stacks: 6, slices: 8, color: frameColor, into: &scene.frustumOpaqueTris)
            addTubeSegment(from: a * 0.055, to: a, radius: rayR, sides: 6, color: frameColor, capped: true, into: &scene.frustumOpaqueTris)
        }

        // Tiny #FF453A tally dot seated crisply at the optical apex.
        addUVSphere(
            center: .zero,
            radius: 0.032,
            stacks: 10,
            slices: 14,
            color: tally(1.0),
            into: &scene.frustumOpaqueTris
        )

        // Very subtle translucent image-plane fill (#F2F2EF at 0.04 alpha).
        addQuad(
            corners[0],
            corners[1],
            corners[2],
            corners[3],
            color: ink(0.04),
            into: &scene.frustumFillTris
        )

        // Open-center crosshair ticks on the image plane.
        let gap: Float = 0.011
        let arm: Float = 0.040
        let crossR: Float = 0.0044
        let crossColor = ink(0.78)
        addTubeSegment(from: SIMD3<Float>(-arm, 0, z), to: SIMD3<Float>(-gap, 0, z), radius: crossR, sides: 4, color: crossColor, capped: true, into: &scene.frustumAccentTris)
        addTubeSegment(from: SIMD3<Float>( gap, 0, z), to: SIMD3<Float>( arm, 0, z), radius: crossR, sides: 4, color: crossColor, capped: true, into: &scene.frustumAccentTris)
        addTubeSegment(from: SIMD3<Float>(0, -arm, z), to: SIMD3<Float>(0, -gap, z), radius: crossR, sides: 4, color: crossColor, capped: true, into: &scene.frustumAccentTris)
        addTubeSegment(from: SIMD3<Float>(0,  gap, z), to: SIMD3<Float>(0,  arm, z), radius: crossR, sides: 4, color: crossColor, capped: true, into: &scene.frustumAccentTris)

        // Delicate edge-midpoint registration ticks on the image plane.
        let edgeTick: Float = 0.018
        let edgeColor = ink(0.42)
        addLine(SIMD3<Float>(0,  hh, z), SIMD3<Float>(0,  hh - edgeTick, z), color: edgeColor, into: &scene.frustumLines)
        addLine(SIMD3<Float>(0, -hh, z), SIMD3<Float>(0, -hh + edgeTick, z), color: edgeColor, into: &scene.frustumLines)
        addLine(SIMD3<Float>(-hw, 0, z), SIMD3<Float>(-hw + edgeTick, 0, z), color: edgeColor, into: &scene.frustumLines)
        addLine(SIMD3<Float>( hw, 0, z), SIMD3<Float>( hw - edgeTick, 0, z), color: edgeColor, into: &scene.frustumLines)
    }

    // MARK: Deterministic LiDAR Point Lattice (~1,070 points)

    private static func buildLidarLattice(into scene: inout OnbBuiltScene) {
        var rng = OnbSplitMix64(seed: 0x5749_544E_4553_5332)
        var pts: [OnbPoint] = []
        pts.reserveCapacity(1120)

        // 1. Floor scan grid (excluding corner column and plinth footprint).
        for ix in 0...20 {
            let bx = -1.70 + Float(ix) * 0.17
            for iz in 0...20 {
                let bz = -1.70 + Float(iz) * 0.17
                if bx < -1.58 && bz < -1.58 { continue }
                if bx > plinthX0 - 0.01 && bx < plinthX1 + 0.01 && bz > plinthZ0 - 0.01 && bz < plinthZ1 + 0.01 {
                    continue
                }
                if rng.nextFloat() < 0.03 { continue }
                let px = bx + rng.nextSigned() * 0.013
                let pz = bz + rng.nextSigned() * 0.013
                let py: Float = 0.004 + rng.nextFloat() * 0.0025
                let radial = min(hypot(px, pz) / 2.45, 1.0)
                let alpha = OnbMath.lerp(0.28, 0.18, radial) + rng.nextSigned() * 0.025
                let sizePt: Float = 2.00 + rng.nextFloat() * 0.25
                pts.append(OnbPoint(pos: SIMD3<Float>(px, py, pz), phase: rng.nextFloat(), baseAlpha: alpha, sizePt: sizePt))
            }
        }

        // 2. Back wall scan grid (excluding doorway opening).
        let backZ = wallInner + 0.008
        for ix in 0...20 {
            let bx = -1.52 + Float(ix) * 0.16
            for iy in 0...13 {
                let by = 0.18 + Float(iy) * 0.16
                if bx > doorX0 - 0.06 && bx < doorX1 + 0.06 && by < doorH + 0.06 {
                    continue
                }
                if rng.nextFloat() < 0.03 { continue }
                let px = bx + rng.nextSigned() * 0.012
                let py = by + rng.nextSigned() * 0.012
                let pz = backZ + rng.nextSigned() * 0.003
                let alpha: Float = 0.25 + rng.nextFloat() * 0.08
                let sizePt: Float = 2.05 + rng.nextFloat() * 0.24
                pts.append(OnbPoint(pos: SIMD3<Float>(px, py, pz), phase: rng.nextFloat(), baseAlpha: alpha, sizePt: sizePt))
            }
        }

        // 3. Left wall scan grid (excluding tall 3×4 window opening).
        let leftX = wallInner + 0.008
        for iz in 0...20 {
            let bz = -1.52 + Float(iz) * 0.16
            for iy in 0...13 {
                let by = 0.18 + Float(iy) * 0.16
                if bz > winZ0 - 0.04 && bz < winZ1 + 0.04 && by > winY0 - 0.04 && by < winY1 + 0.04 {
                    continue
                }
                if rng.nextFloat() < 0.03 { continue }
                let px = leftX + rng.nextSigned() * 0.003
                let py = by + rng.nextSigned() * 0.012
                let pz = bz + rng.nextSigned() * 0.012
                let alpha: Float = 0.25 + rng.nextFloat() * 0.08
                let sizePt: Float = 2.05 + rng.nextFloat() * 0.24
                pts.append(OnbPoint(pos: SIMD3<Float>(px, py, pz), phase: rng.nextFloat(), baseAlpha: alpha, sizePt: sizePt))
            }
        }

        // 4. Corner column interior faces.
        let colMid = (wallInner + colMax) * 0.5
        for iy in 0...12 {
            let by = 0.20 + Float(iy) * 0.17
            pts.append(OnbPoint(
                pos: SIMD3<Float>(colMax + 0.007, by + rng.nextSigned() * 0.01, colMid + rng.nextSigned() * 0.01),
                phase: rng.nextFloat(),
                baseAlpha: 0.26 + rng.nextFloat() * 0.06,
                sizePt: 2.00
            ))
            pts.append(OnbPoint(
                pos: SIMD3<Float>(colMid + rng.nextSigned() * 0.01, by + rng.nextSigned() * 0.01, colMax + 0.007),
                phase: rng.nextFloat(),
                baseAlpha: 0.26 + rng.nextFloat() * 0.06,
                sizePt: 2.00
            ))
        }

        // 5. Plinth top denser precision scan grid.
        let chartRight = SIMD3<Float>(cos(chartYaw), 0, -sin(chartYaw))
        let chartFwd = SIMD3<Float>(sin(chartYaw), 0, cos(chartYaw))
        for ix in 0...12 {
            let bx = -0.44 + Float(ix) * (0.88 / 12.0)
            for iz in 0...7 {
                let bz = -0.22 + Float(iz) * (0.54 / 7.0)
                if hypot(bx - chromeCenter.x, bz - chromeCenter.z) < 0.055 { continue }
                if hypot(bx - greyCenter.x, bz - greyCenter.z) < 0.055 { continue }
                let rel = SIMD3<Float>(bx - chartBase.x, 0, bz - chartBase.z)
                let lu = simd_dot(rel, chartRight)
                let lf = simd_dot(rel, chartFwd)
                if abs(lu) < chartW * 0.52 && lf > -0.075 && lf < 0.024 { continue }
                let px = bx + rng.nextSigned() * 0.005
                let pz = bz + rng.nextSigned() * 0.005
                let py = plinthH + 0.004 + rng.nextFloat() * 0.0015
                pts.append(OnbPoint(
                    pos: SIMD3<Float>(px, py, pz),
                    phase: rng.nextFloat(),
                    baseAlpha: 0.32 + rng.nextFloat() * 0.09,
                    sizePt: 1.88 + rng.nextFloat() * 0.16
                ))
            }
        }

        // 6. Structured Fibonacci scan lattices on the grey (matte, denser) and chrome spheres.
        appendSpherePoints(
            center: greyCenter,
            radius: sphereR,
            count: 76,
            minAlpha: 0.28,
            maxAlpha: 0.42,
            sizePt: 1.76,
            rng: &rng,
            into: &pts
        )
        appendSpherePoints(
            center: chromeCenter,
            radius: sphereR,
            count: 58,
            minAlpha: 0.24,
            maxAlpha: 0.40,
            sizePt: 1.70,
            rng: &rng,
            into: &pts
        )

        scene.lidarPoints = pts
    }

    private static func appendSpherePoints(
        center: SIMD3<Float>,
        radius: Float,
        count: Int,
        minAlpha: Float,
        maxAlpha: Float,
        sizePt: Float,
        rng: inout OnbSplitMix64,
        into pts: inout [OnbPoint]
    ) {
        let goldenAngle = Float.pi * (3.0 - sqrt(5.0))
        let scanBiasDir = simd_normalize(SIMD3<Float>(0.45, 0.65, 0.61))
        for i in 0..<count {
            let y = 1.0 - (Float(i) + 0.5) * (2.0 / Float(count))
            let ring = sqrt(max(0, 1.0 - y * y))
            let theta = goldenAngle * Float(i) + rng.nextSigned() * 0.055
            let raw = SIMD3<Float>(
                cos(theta) * ring,
                y + rng.nextSigned() * 0.024,
                sin(theta) * ring
            )
            let dir = simd_normalize(raw)
            let pos = center + dir * (radius + 0.002 + rng.nextSigned() * 0.0014)
            let facing = max(0, simd_dot(dir, scanBiasDir))
            let alpha = OnbMath.lerp(minAlpha, maxAlpha, facing)
            pts.append(OnbPoint(
                pos: pos,
                phase: rng.nextFloat(),
                baseAlpha: alpha,
                sizePt: sizePt + rng.nextSigned() * 0.08
            ))
        }
    }

    // MARK: Primitive Helpers

    private static func addLine(
        _ a: SIMD3<Float>,
        _ b: SIMD3<Float>,
        color: SIMD4<Float>,
        into out: inout [OnbVertex]
    ) {
        out.append(OnbVertex(pos: a, color: color))
        out.append(OnbVertex(pos: b, color: color))
    }

    private static func addLine(
        _ a: SIMD3<Float>,
        _ b: SIMD3<Float>,
        colorA: SIMD4<Float>,
        colorB: SIMD4<Float>,
        into out: inout [OnbVertex]
    ) {
        out.append(OnbVertex(pos: a, color: colorA))
        out.append(OnbVertex(pos: b, color: colorB))
    }

    private static func addRectYZ(
        x: Float,
        y0: Float,
        y1: Float,
        z0: Float,
        z1: Float,
        color: SIMD4<Float>,
        into out: inout [OnbVertex]
    ) {
        let p0 = SIMD3<Float>(x, y0, z0)
        let p1 = SIMD3<Float>(x, y0, z1)
        let p2 = SIMD3<Float>(x, y1, z1)
        let p3 = SIMD3<Float>(x, y1, z0)
        addLine(p0, p1, color: color, into: &out)
        addLine(p1, p2, color: color, into: &out)
        addLine(p2, p3, color: color, into: &out)
        addLine(p3, p0, color: color, into: &out)
    }

    private static func addBoxLines(
        min lo: SIMD3<Float>,
        max hi: SIMD3<Float>,
        color: SIMD4<Float>,
        into out: inout [OnbVertex]
    ) {
        let b = [
            SIMD3<Float>(lo.x, lo.y, lo.z),
            SIMD3<Float>(hi.x, lo.y, lo.z),
            SIMD3<Float>(hi.x, lo.y, hi.z),
            SIMD3<Float>(lo.x, lo.y, hi.z)
        ]
        let t = [
            SIMD3<Float>(lo.x, hi.y, lo.z),
            SIMD3<Float>(hi.x, hi.y, lo.z),
            SIMD3<Float>(hi.x, hi.y, hi.z),
            SIMD3<Float>(lo.x, hi.y, hi.z)
        ]
        for i in 0..<4 {
            let j = (i + 1) % 4
            addLine(b[i], b[j], color: color, into: &out)
            addLine(t[i], t[j], color: color, into: &out)
            addLine(b[i], t[i], color: color, into: &out)
        }
    }

    private static func addQuad(
        _ a: SIMD3<Float>,
        _ b: SIMD3<Float>,
        _ c: SIMD3<Float>,
        _ d: SIMD3<Float>,
        color: SIMD4<Float>,
        into out: inout [OnbVertex]
    ) {
        let rawN = simd_cross(b - a, c - a)
        let lenSq = simd_length_squared(rawN)
        let n = lenSq > 1e-10 ? rawN / sqrt(lenSq) : SIMD3<Float>(0, 1, 0)
        out.append(OnbVertex(pos: a, normal: n, color: color))
        out.append(OnbVertex(pos: b, normal: n, color: color))
        out.append(OnbVertex(pos: c, normal: n, color: color))
        out.append(OnbVertex(pos: a, normal: n, color: color))
        out.append(OnbVertex(pos: c, normal: n, color: color))
        out.append(OnbVertex(pos: d, normal: n, color: color))
    }

    private static func addCircle(
        center: SIMD3<Float>,
        axisU: SIMD3<Float>,
        axisV: SIMD3<Float>,
        radius: Float,
        segments: Int,
        color: SIMD4<Float>,
        into out: inout [OnbVertex]
    ) {
        guard segments >= 3, radius > 1e-5 else { return }
        let step = (2.0 * Float.pi) / Float(segments)
        var prev = center + axisU * radius
        for i in 1...segments {
            let angle = (i == segments) ? 0 : Float(i) * step
            let curr = center + (axisU * cos(angle) + axisV * sin(angle)) * radius
            addLine(prev, curr, color: color, into: &out)
            prev = curr
        }
    }

    private static func addLatLongSphere(
        center: SIMD3<Float>,
        radius: Float,
        meridians: Int,
        primeMeridianAlpha: Float,
        meridianAlpha: Float,
        equatorAlpha: Float,
        latitudeAlpha: Float,
        into out: inout [OnbVertex]
    ) {
        let axisX = SIMD3<Float>(1, 0, 0)
        let axisY = SIMD3<Float>(0, 1, 0)
        let axisZ = SIMD3<Float>(0, 0, 1)
        let segments = 40

        let latitudesDeg: [Float] = [-60, -30, 0, 30, 60]
        for deg in latitudesDeg {
            let rad = deg * .pi / 180.0
            let y = center.y + radius * sin(rad)
            let ringR = radius * cos(rad)
            let alpha: Float = (deg == 0) ? equatorAlpha : (abs(deg) > 45 ? latitudeAlpha * 0.88 : latitudeAlpha)
            addCircle(
                center: SIMD3<Float>(center.x, y, center.z),
                axisU: axisX,
                axisV: axisZ,
                radius: ringR,
                segments: segments,
                color: ink(alpha),
                into: &out
            )
        }

        for m in 0..<meridians {
            let az = Float.pi * Float(m) / Float(meridians)
            let axisU = SIMD3<Float>(cos(az), 0, sin(az))
            let isPrime = (m == 0) || (meridians % 2 == 0 && m == meridians / 2)
            let alpha = isPrime ? primeMeridianAlpha : meridianAlpha
            addCircle(
                center: center,
                axisU: axisU,
                axisV: axisY,
                radius: radius,
                segments: segments,
                color: ink(alpha),
                into: &out
            )
        }
    }

    private static func addTubeSegment(
        from a: SIMD3<Float>,
        to b: SIMD3<Float>,
        radius: Float,
        sides: Int,
        color: SIMD4<Float>,
        capped: Bool,
        into out: inout [OnbVertex]
    ) {
        let delta = b - a
        let len = simd_length(delta)
        guard len > 1e-5, sides >= 3 else { return }
        let t = delta / len
        let ref = abs(t.y) < 0.9 ? SIMD3<Float>(0, 1, 0) : SIMD3<Float>(1, 0, 0)
        let n = simd_normalize(simd_cross(ref, t))
        let bn = simd_cross(t, n)

        let step = (2.0 * Float.pi) / Float(sides)
        for j in 0..<sides {
            let th0 = Float(j) * step
            let th1 = Float((j + 1) % sides) * step
            let d0 = n * cos(th0) + bn * sin(th0)
            let d1 = n * cos(th1) + bn * sin(th1)

            let v00 = a + d0 * radius
            let v01 = a + d1 * radius
            let v11 = b + d1 * radius
            let v10 = b + d0 * radius

            out.append(OnbVertex(pos: v00, normal: d0, color: color))
            out.append(OnbVertex(pos: v01, normal: d1, color: color))
            out.append(OnbVertex(pos: v11, normal: d1, color: color))

            out.append(OnbVertex(pos: v00, normal: d0, color: color))
            out.append(OnbVertex(pos: v11, normal: d1, color: color))
            out.append(OnbVertex(pos: v10, normal: d0, color: color))

            if capped {
                out.append(OnbVertex(pos: a, normal: -t, color: color))
                out.append(OnbVertex(pos: v01, normal: -t, color: color))
                out.append(OnbVertex(pos: v00, normal: -t, color: color))

                out.append(OnbVertex(pos: b, normal: t, color: color))
                out.append(OnbVertex(pos: v10, normal: t, color: color))
                out.append(OnbVertex(pos: v11, normal: t, color: color))
            }
        }
    }

    private static func addPolylineTube(
        points: [SIMD3<Float>],
        radius: Float,
        sides: Int,
        color: SIMD4<Float>,
        capped: Bool,
        into out: inout [OnbVertex]
    ) {
        let count = points.count
        guard count >= 2, sides >= 3 else { return }

        var tangents = [SIMD3<Float>](repeating: SIMD3<Float>(0, 0, 1), count: count)
        for i in 0..<count {
            let prev = points[max(i - 1, 0)]
            let next = points[min(i + 1, count - 1)]
            let d = next - prev
            let len = simd_length(d)
            tangents[i] = len > 1e-6 ? (d / len) : (i > 0 ? tangents[i - 1] : SIMD3<Float>(0, 0, 1))
        }

        // Parallel-transport (Bishop) frame for twist-free shading across S-curve inflections.
        var normals = [SIMD3<Float>](repeating: .zero, count: count)
        var binormals = [SIMD3<Float>](repeating: .zero, count: count)
        let ref = abs(tangents[0].y) < 0.9 ? SIMD3<Float>(0, 1, 0) : SIMD3<Float>(1, 0, 0)
        normals[0] = simd_normalize(simd_cross(ref, tangents[0]))
        binormals[0] = simd_normalize(simd_cross(tangents[0], normals[0]))

        for i in 1..<count {
            let tPrev = tangents[i - 1]
            let tCurr = tangents[i]
            let axis = simd_cross(tPrev, tCurr)
            let sinA = simd_length(axis)
            let cosA = min(max(simd_dot(tPrev, tCurr), -1), 1)
            let transported: SIMD3<Float>
            if sinA > 1e-5 {
                let k = axis / sinA
                let v = normals[i - 1]
                transported = v * cosA + simd_cross(k, v) * sinA + k * (simd_dot(k, v) * (1.0 - cosA))
            } else {
                transported = normals[i - 1]
            }
            let ortho = transported - tCurr * simd_dot(transported, tCurr)
            let orthoLen = simd_length(ortho)
            let n = orthoLen > 1e-6 ? (ortho / orthoLen) : normals[i - 1]
            normals[i] = n
            binormals[i] = simd_normalize(simd_cross(tCurr, n))
        }

        let step = (2.0 * Float.pi) / Float(sides)
        var cosTable = [Float](repeating: 0, count: sides)
        var sinTable = [Float](repeating: 0, count: sides)
        for j in 0..<sides {
            let angle = Float(j) * step
            cosTable[j] = cos(angle)
            sinTable[j] = sin(angle)
        }

        var ringDirs = [SIMD3<Float>](repeating: .zero, count: count * sides)
        var ringPos = [SIMD3<Float>](repeating: .zero, count: count * sides)
        for i in 0..<count {
            let base = i * sides
            let p = points[i]
            let n = normals[i]
            let bn = binormals[i]
            for j in 0..<sides {
                let d = n * cosTable[j] + bn * sinTable[j]
                ringDirs[base + j] = d
                ringPos[base + j] = p + d * radius
            }
        }

        out.reserveCapacity(out.count + (count - 1) * sides * 6 + (capped ? sides * 6 : 0))
        for i in 0..<(count - 1) {
            let r0 = i * sides
            let r1 = (i + 1) * sides
            for j in 0..<sides {
                let jn = (j + 1) % sides
                let i00 = r0 + j
                let i01 = r0 + jn
                let i11 = r1 + jn
                let i10 = r1 + j

                out.append(OnbVertex(pos: ringPos[i00], normal: ringDirs[i00], color: color))
                out.append(OnbVertex(pos: ringPos[i01], normal: ringDirs[i01], color: color))
                out.append(OnbVertex(pos: ringPos[i11], normal: ringDirs[i11], color: color))

                out.append(OnbVertex(pos: ringPos[i00], normal: ringDirs[i00], color: color))
                out.append(OnbVertex(pos: ringPos[i11], normal: ringDirs[i11], color: color))
                out.append(OnbVertex(pos: ringPos[i10], normal: ringDirs[i10], color: color))
            }
        }

        if capped {
            let startCenter = points[0]
            let startN = -tangents[0]
            let endCenter = points[count - 1]
            let endN = tangents[count - 1]
            let endBase = (count - 1) * sides
            for j in 0..<sides {
                let jn = (j + 1) % sides
                out.append(OnbVertex(pos: startCenter, normal: startN, color: color))
                out.append(OnbVertex(pos: ringPos[jn], normal: startN, color: color))
                out.append(OnbVertex(pos: ringPos[j], normal: startN, color: color))

                out.append(OnbVertex(pos: endCenter, normal: endN, color: color))
                out.append(OnbVertex(pos: ringPos[endBase + j], normal: endN, color: color))
                out.append(OnbVertex(pos: ringPos[endBase + jn], normal: endN, color: color))
            }
        }
    }

    private static func addUVSphere(
        center: SIMD3<Float>,
        radius: Float,
        stacks: Int,
        slices: Int,
        color: SIMD4<Float>,
        into out: inout [OnbVertex]
    ) {
        guard stacks >= 3, slices >= 3 else { return }
        func unit(_ phi: Float, _ theta: Float) -> SIMD3<Float> {
            let sp = sin(phi)
            return SIMD3<Float>(sp * cos(theta), -cos(phi), sp * sin(theta))
        }

        let dPhi = Float.pi / Float(stacks)
        let dTheta = (2.0 * Float.pi) / Float(slices)

        for i in 0..<stacks {
            let phi0 = Float(i) * dPhi
            let phi1 = Float(i + 1) * dPhi
            for j in 0..<slices {
                let th0 = Float(j) * dTheta
                let th1 = Float((j + 1) % slices) * dTheta

                let n00 = unit(phi0, th0)
                let n10 = unit(phi1, th0)
                let n11 = unit(phi1, th1)
                let n01 = unit(phi0, th1)

                if i < stacks - 1 {
                    out.append(OnbVertex(pos: center + n00 * radius, normal: n00, color: color))
                    out.append(OnbVertex(pos: center + n10 * radius, normal: n10, color: color))
                    out.append(OnbVertex(pos: center + n11 * radius, normal: n11, color: color))
                }
                if i > 0 {
                    out.append(OnbVertex(pos: center + n00 * radius, normal: n00, color: color))
                    out.append(OnbVertex(pos: center + n11 * radius, normal: n11, color: color))
                    out.append(OnbVertex(pos: center + n01 * radius, normal: n01, color: color))
                }
            }
        }
    }
}

// MARK: - Arc-Length Parameterized Centripetal Catmull-Rom Spline

private struct OnbTrajectorySpline {
    private let padded: [SIMD3<Float>]
    private let segmentCount: Int
    private let cumulativeLengths: [Float]
    private let totalLength: Float

    init(controlPoints: [SIMD3<Float>]) {
        precondition(controlPoints.count >= 2)
        let first = controlPoints[0] * 2.0 - controlPoints[1]
        let last = controlPoints[controlPoints.count - 1] * 2.0 - controlPoints[controlPoints.count - 2]
        var pts: [SIMD3<Float>] = [first]
        pts.append(contentsOf: controlPoints)
        pts.append(last)

        self.padded = pts
        self.segmentCount = controlPoints.count - 1

        let tableSteps = 480
        var lengths = [Float](repeating: 0, count: tableSteps + 1)
        var prev = Self.evaluate(padded: pts, segmentCount: segmentCount, u: 0)
        var accum: Float = 0
        for i in 1...tableSteps {
            let u = Float(i) / Float(tableSteps)
            let curr = Self.evaluate(padded: pts, segmentCount: segmentCount, u: u)
            accum += simd_distance(prev, curr)
            lengths[i] = accum
            prev = curr
        }
        self.cumulativeLengths = lengths
        self.totalLength = max(accum, 1e-5)
    }

    func sample(at normalizedArcLength: Float) -> SIMD3<Float> {
        let s = min(max(normalizedArcLength, 0), 1)
        let targetLen = s * totalLength

        var lo = 0
        var hi = cumulativeLengths.count - 1
        while lo + 1 < hi {
            let mid = (lo + hi) / 2
            if cumulativeLengths[mid] <= targetLen {
                lo = mid
            } else {
                hi = mid
            }
        }

        let l0 = cumulativeLengths[lo]
        let l1 = cumulativeLengths[hi]
        let frac = (l1 - l0) > 1e-6 ? (targetLen - l0) / (l1 - l0) : 0
        let u = (Float(lo) + frac) / Float(cumulativeLengths.count - 1)
        return Self.evaluate(padded: padded, segmentCount: segmentCount, u: u)
    }

    private static func evaluate(
        padded: [SIMD3<Float>],
        segmentCount: Int,
        u: Float
    ) -> SIMD3<Float> {
        let clamped = min(max(u, 0), 1)
        let scaled = clamped * Float(segmentCount)
        let seg = min(Int(scaled), segmentCount - 1)
        let localT = scaled - Float(seg)

        let p0 = padded[seg]
        let p1 = padded[seg + 1]
        let p2 = padded[seg + 2]
        let p3 = padded[seg + 3]

        let t0: Float = 0
        let t1 = t0 + sqrt(max(simd_distance(p0, p1), 1e-4))
        let t2 = t1 + sqrt(max(simd_distance(p1, p2), 1e-4))
        let t3 = t2 + sqrt(max(simd_distance(p2, p3), 1e-4))
        let t = OnbMath.lerp(t1, t2, localT)

        let a1 = p0 * ((t1 - t) / (t1 - t0)) + p1 * ((t - t0) / (t1 - t0))
        let a2 = p1 * ((t2 - t) / (t2 - t1)) + p2 * ((t - t1) / (t2 - t1))
        let a3 = p2 * ((t3 - t) / (t3 - t2)) + p3 * ((t - t2) / (t3 - t2))

        let b1 = a1 * ((t2 - t) / (t2 - t0)) + a2 * ((t - t0) / (t2 - t0))
        let b2 = a2 * ((t3 - t) / (t3 - t1)) + a3 * ((t - t1) / (t3 - t1))

        return b1 * ((t2 - t) / (t2 - t1)) + b2 * ((t - t1) / (t2 - t1))
    }
}

// MARK: - Deterministic PRNG & Matrix Math

private struct OnbSplitMix64 {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func nextFloat() -> Float {
        Float(next() >> 40) * (1.0 / 16_777_216.0)
    }

    mutating func nextSigned() -> Float {
        nextFloat() * 2.0 - 1.0
    }
}

private enum OnbMath {
    static func lerp(_ a: Float, _ b: Float, _ t: Float) -> Float {
        a + (b - a) * t
    }

    static func lerp(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ t: Float) -> SIMD3<Float> {
        a + (b - a) * t
    }

    static func lookAt(eye: SIMD3<Float>, target: SIMD3<Float>, up: SIMD3<Float>) -> simd_float4x4 {
        let f = simd_normalize(target - eye)
        let s = simd_normalize(simd_cross(f, up))
        let u = simd_cross(s, f)
        return simd_float4x4(columns: (
            SIMD4<Float>(s.x, u.x, -f.x, 0),
            SIMD4<Float>(s.y, u.y, -f.y, 0),
            SIMD4<Float>(s.z, u.z, -f.z, 0),
            SIMD4<Float>(-simd_dot(s, eye), -simd_dot(u, eye), simd_dot(f, eye), 1)
        ))
    }

    static func perspective(tanHalfY: Float, aspect: Float, nearZ: Float, farZ: Float) -> simd_float4x4 {
        let sy = 1.0 / tanHalfY
        let sx = sy / aspect
        let zRange = farZ - nearZ
        return simd_float4x4(columns: (
            SIMD4<Float>(sx, 0, 0, 0),
            SIMD4<Float>(0, sy, 0, 0),
            SIMD4<Float>(0, 0, -farZ / zRange, -1),
            SIMD4<Float>(0, 0, -(farZ * nearZ) / zRange, 0)
        ))
    }

    static func aimMatrix(from position: SIMD3<Float>, toward target: SIMD3<Float>) -> simd_float4x4 {
        let delta = target - position
        let len = simd_length(delta)
        let f = len > 1e-5 ? (delta / len) : SIMD3<Float>(0, 0, -1)
        let worldUp = abs(f.y) < 0.99 ? SIMD3<Float>(0, 1, 0) : SIMD3<Float>(0, 0, 1)
        let r = simd_normalize(simd_cross(f, worldUp))
        let u = simd_cross(r, f)
        return simd_float4x4(columns: (
            SIMD4<Float>(r.x, r.y, r.z, 0),
            SIMD4<Float>(u.x, u.y, u.z, 0),
            SIMD4<Float>(-f.x, -f.y, -f.z, 0),
            SIMD4<Float>(position.x, position.y, position.z, 1)
        ))
    }
}
