import AVFoundation
import CoreMedia
import Metal
import MetalKit
import QuartzCore
import SwiftUI
import UIKit
import os
import simd

// MARK: - Public 3D Space Viewer

struct SpaceView: View {
    let mesh: MeshData
    var time: Double? = nil
    var glimpse: SpaceVideoGlimpse? = nil
    var shading: SpaceShadingMode = .clay
    var cutCeiling: Bool = true
    var showSurvey: Bool = true
    var showSun: Bool = true
    var isPlaying: Bool = false
    var resetTrigger: Int = 0
    var videoRotationOverride: Int? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var meshErrorMessage: String?

    init(
        mesh: MeshData,
        time: Double? = nil,
        glimpse: SpaceVideoGlimpse? = nil,
        shading: SpaceShadingMode = .clay,
        cutCeiling: Bool = true,
        showSurvey: Bool = true,
        showSun: Bool = true,
        isPlaying: Bool = false,
        resetTrigger: Int = 0,
        videoRotationOverride: Int? = nil
    ) {
        self.mesh = mesh
        self.time = time
        self.glimpse = glimpse
        self.shading = shading
        self.cutCeiling = cutCeiling
        self.showSurvey = showSurvey
        self.showSun = showSun
        self.isPlaying = isPlaying
        self.resetTrigger = resetTrigger
        self.videoRotationOverride = videoRotationOverride
    }

    var body: some View {
        ZStack {
            WT.base
            if mesh.isEmpty {
                emptyState
            } else {
                SpaceMetalRepresentable(
                    mesh: mesh,
                    time: time,
                    glimpse: glimpse,
                    shading: shading,
                    cutCeiling: cutCeiling,
                    showSurvey: showSurvey,
                    showSun: showSun,
                    isPlaying: isPlaying,
                    resetTrigger: resetTrigger,
                    videoRotationOverride: videoRotationOverride,
                    reduceMotion: reduceMotion,
                    onMeshStatusChange: { message in
                        if meshErrorMessage != message {
                            meshErrorMessage = message
                        }
                    }
                )
                if let meshErrorMessage {
                    VStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 20, weight: .regular))
                            .foregroundStyle(WT.inkSecondary)
                        Text(meshErrorMessage)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(WT.inkSecondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .background(WT.base.opacity(0.82), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .padding(16)
                    .allowsHitTesting(false)
                }
            }
        }
        .clipped()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityDescription)
        .accessibilityHint(
            mesh.isEmpty
                ? ""
                : "Drag to orbit, drag with two fingers to pan, pinch to zoom, or double-tap to reset."
        )
        .accessibilityIdentifier("space.viewer")
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "cube")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(WT.inkTertiary)
            Text("No 3D mesh or camera path")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(WT.inkSecondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(WT.base)
    }

    private var accessibilityDescription: String {
        guard !mesh.isEmpty else {
            return "No 3D mesh or camera path"
        }
        let hasMesh = !mesh.vertices.isEmpty && mesh.triangleCount > 0
        let hasPath = !mesh.poses.isEmpty
        let effective = SpaceRendererCoordinator.resolveShading(shading, for: mesh)

        var parts: [String] = []
        switch (hasMesh, hasPath) {
        case (true, true):
            parts.append("3D room mesh and camera path")
        case (true, false):
            parts.append("3D room mesh")
        case (false, true):
            parts.append("3D camera path")
        case (false, false):
            parts.append("3D scene")
        }
        if hasMesh {
            parts.append("\(effective.label) shading")
        }
        if showSurvey, !mesh.surveyPoints.isEmpty {
            let count = mesh.surveyPoints.count
            parts.append(count == 1 ? "1 survey point" : "\(count) survey points")
        }
        return parts.joined(separator: ", ")
    }
}

// MARK: - UIViewRepresentable Bridge

private struct SpaceMetalRepresentable: UIViewRepresentable {
    let mesh: MeshData
    let time: Double?
    let glimpse: SpaceVideoGlimpse?
    let shading: SpaceShadingMode
    let cutCeiling: Bool
    let showSurvey: Bool
    let showSun: Bool
    let isPlaying: Bool
    let resetTrigger: Int
    let videoRotationOverride: Int?
    let reduceMotion: Bool
    let onMeshStatusChange: @MainActor (String?) -> Void

    func makeCoordinator() -> SpaceRendererCoordinator {
        SpaceRendererCoordinator()
    }

    func makeUIView(context: Context) -> MTKView {
        let device = MTLCreateSystemDefaultDevice()
        let view = MTKView(frame: .zero, device: device)
        view.colorPixelFormat = .bgra8Unorm
        view.depthStencilPixelFormat = .depth32Float
        view.sampleCount = (device?.supportsTextureSampleCount(4) == true) ? 4 : 1
        view.clearColor = MTLClearColor(
            red: Double(SpacePalette.bg.x),
            green: Double(SpacePalette.bg.y),
            blue: Double(SpacePalette.bg.z),
            alpha: 1.0
        )
        view.clearDepth = 1.0
        view.preferredFramesPerSecond = 60
        view.framebufferOnly = true
        view.isOpaque = true
        view.clipsToBounds = true
        view.backgroundColor = UIColor(
            red: CGFloat(SpacePalette.bg.x),
            green: CGFloat(SpacePalette.bg.y),
            blue: CGFloat(SpacePalette.bg.z),
            alpha: 1.0
        )
        view.isUserInteractionEnabled = true
        view.isMultipleTouchEnabled = true
        view.enableSetNeedsDisplay = true
        view.isPaused = true

        context.coordinator.attach(to: view)
        return view
    }

    func updateUIView(_ uiView: MTKView, context: Context) {
        context.coordinator.apply(
            mesh: mesh,
            time: time,
            glimpse: glimpse,
            shading: shading,
            cutCeiling: cutCeiling,
            showSurvey: showSurvey,
            showSun: showSun,
            isPlaying: isPlaying,
            resetTrigger: resetTrigger,
            videoRotationOverride: videoRotationOverride,
            reduceMotion: reduceMotion,
            onMeshStatusChange: onMeshStatusChange,
            to: uiView
        )
    }

    static func dismantleUIView(_ uiView: MTKView, coordinator: SpaceRendererCoordinator) {
        coordinator.detach(from: uiView)
    }
}

// MARK: - Metal ABI Types (matches Space.metal exactly)

/// 14 packed `Float`s = 56 bytes, 4-byte aligned, matching `space_Vertex`.
private struct SpaceVertex {
    var px: Float
    var py: Float
    var pz: Float
    var nx: Float
    var ny: Float
    var nz: Float
    var cr: Float
    var cg: Float
    var cb: Float
    var ca: Float
    var bx: Float
    var by: Float
    var bz: Float
    var pad: Float

    @inline(__always)
    init(
        pos: SIMD3<Float>,
        normal: SIMD3<Float>,
        color: SIMD4<Float> = SIMD4<Float>(1, 1, 1, 1),
        bary: SIMD3<Float> = .zero
    ) {
        px = pos.x; py = pos.y; pz = pos.z
        nx = normal.x; ny = normal.y; nz = normal.z
        cr = color.x; cg = color.y; cb = color.z; ca = color.w
        bx = bary.x; by = bary.y; bz = bary.z
        pad = 0
    }
}

/// 192 bytes, 16-byte aligned, matching `space_Uniforms`.
private struct SpaceUniforms {
    var viewProj: simd_float4x4
    var model: simd_float4x4
    var tint: SIMD4<Float>
    var params: SIMD4<Float>      // x: shadeMode, y: cutY, z: fadeStart, w: fadeEnd
    var centerAndBg: SIMD4<Float> // xyz: scene center, w: useVertexColor
    var bgColor: SIMD4<Float>     // #101214
}

/// 8 `float4`s = 128 bytes for `space_film_vertex` (positions 0..3, UVs 4..7).
private struct FilmQuadPayload {
    var p0: SIMD4<Float>
    var p1: SIMD4<Float>
    var p2: SIMD4<Float>
    var p3: SIMD4<Float>
    var uv0: SIMD4<Float>
    var uv1: SIMD4<Float>
    var uv2: SIMD4<Float>
    var uv3: SIMD4<Float>
}

private enum SpaceShadeCode {
    static let unlit: Float = 0
    static let clay: Float = 1
    static let vertexColor: Float = 2
    static let classes: Float = 3
    static let wire: Float = 4
    static let tube: Float = 5
}

private struct SpaceGPUBuffer: @unchecked Sendable {
    let buffer: MTLBuffer
    let vertexCount: Int
}

// MARK: - Palette

private enum SpacePalette {
    @inline(__always)
    static func hex(_ rgb: UInt32, alpha: Float = 1.0) -> SIMD4<Float> {
        SIMD4<Float>(
            Float((rgb >> 16) & 0xFF) / 255.0,
            Float((rgb >> 8) & 0xFF) / 255.0,
            Float(rgb & 0xFF) / 255.0,
            alpha
        )
    }

    static let bg = hex(0x101214)
    static let clay = SIMD4<Float>(0.86, 0.86, 0.87, 1.0)
    static let ink = hex(0xF2F2EF)
    static let tally = hex(0xFF453A)
    static let warn = hex(0xFFD60A)
    static let ok = hex(0x30D158)
    static let frustumPlane = hex(0x17181A, alpha: 0.68)
    static let axisX = hex(0xB07D6B, alpha: 0.68)
    static let axisZ = hex(0x7AA2C4, alpha: 0.68)

    static let classNone = hex(0x7C8088)
    static let classWall = hex(0xC8C6C0)
    static let classFloor = hex(0x4A4E54)
    static let classCeiling = hex(0x9DA2AA)
    static let classTable = hex(0xB89B72)
    static let classSeat = hex(0x7D9B8A)
    static let classWindow = hex(0x7AA2C4)
    static let classDoor = hex(0xB07D6B)

    @inline(__always)
    static func meshClass(_ rawValue: UInt8) -> SIMD4<Float> {
        switch rawValue {
        case 1: classWall
        case 2: classFloor
        case 3: classCeiling
        case 4: classTable
        case 5: classSeat
        case 6: classWindow
        case 7: classDoor
        default: classNone
        }
    }

    @inline(__always)
    static func surveyPin(_ kind: SurveyPoint.Kind) -> SIMD4<Float> {
        switch kind {
        case .origin: warn
        case .floor: ok
        case .aCam, .point, .actor, .prop: ink
        }
    }
}

// MARK: - Math Helpers

private enum SpaceMath {
    static let disabledLimit: Float = 1_000_000
    static let disabledFadeEnd: Float = 2_000_000

    @inline(__always)
    static func isFinite(_ v: SIMD3<Float>) -> Bool {
        v.x.isFinite && v.y.isFinite && v.z.isFinite
    }

    @inline(__always)
    static func isFinite(_ v: SIMD4<Float>) -> Bool {
        v.x.isFinite && v.y.isFinite && v.z.isFinite && v.w.isFinite
    }

    @inline(__always)
    static func isFinite(_ m: simd_float4x4) -> Bool {
        isFinite(m.columns.0) && isFinite(m.columns.1) && isFinite(m.columns.2) && isFinite(m.columns.3)
    }

    @inline(__always)
    static func position(of m: simd_float4x4) -> SIMD3<Float> {
        SIMD3<Float>(m.columns.3.x, m.columns.3.y, m.columns.3.z)
    }

    @inline(__always)
    static func safeNormalize(_ v: SIMD3<Float>, fallback: SIMD3<Float>) -> SIMD3<Float> {
        let lenSq = simd_length_squared(v)
        guard lenSq.isFinite, lenSq > 1e-12, lenSq < 1e30 else { return fallback }
        return v / sqrt(lenSq)
    }

    @inline(__always)
    static func translation(_ p: SIMD3<Float>) -> simd_float4x4 {
        var m = matrix_identity_float4x4
        m.columns.3 = SIMD4<Float>(p, 1)
        return m
    }

    static func orthonormalRotation(_ m: simd_float4x4) -> simd_float3x3 {
        let c0 = SIMD3<Float>(m.columns.0.x, m.columns.0.y, m.columns.0.z)
        let c1 = SIMD3<Float>(m.columns.1.x, m.columns.1.y, m.columns.1.z)
        let x = safeNormalize(c0, fallback: SIMD3<Float>(1, 0, 0))
        let yOrtho = c1 - simd_dot(c1, x) * x
        let ref = abs(x.y) < 0.9 ? SIMD3<Float>(0, 1, 0) : SIMD3<Float>(0, 0, 1)
        let yFallback = safeNormalize(simd_cross(ref, x), fallback: SIMD3<Float>(0, 1, 0))
        let y = safeNormalize(yOrtho, fallback: yFallback)
        let z = safeNormalize(simd_cross(x, y), fallback: SIMD3<Float>(0, 0, 1))
        return simd_float3x3(x, y, z)
    }

    static func orthonormalTransform(_ m: simd_float4x4) -> simd_float4x4 {
        let r = orthonormalRotation(m)
        return simd_float4x4(
            SIMD4<Float>(r.columns.0, 0),
            SIMD4<Float>(r.columns.1, 0),
            SIMD4<Float>(r.columns.2, 0),
            SIMD4<Float>(position(of: m), 1)
        )
    }

    static func unitQuaternion(from m: simd_float4x4) -> simd_quatf {
        let q = simd_quatf(orthonormalRotation(m))
        let len = simd_length(q.vector)
        guard len.isFinite, len > 1e-6 else {
            return simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
        }
        return simd_quatf(vector: q.vector / len)
    }

    static func slerpShortest(_ q0: simd_quatf, _ rawQ1: simd_quatf, t: Float) -> simd_quatf {
        var q1 = rawQ1
        var d = simd_dot(q0.vector, q1.vector)
        if d < 0 {
            q1 = simd_quatf(vector: -q1.vector)
            d = -d
        }
        if d > 0.9995 {
            let v = simd_mix(q0.vector, q1.vector, SIMD4<Float>(repeating: t))
            let len = simd_length(v)
            return (len.isFinite && len > 1e-6) ? simd_quatf(vector: v / len) : q0
        }
        let s = simd_slerp(q0, q1, t)
        let len = simd_length(s.vector)
        return (len.isFinite && len > 1e-6) ? simd_quatf(vector: s.vector / len) : q0
    }
}

// MARK: - Lightweight Change Fingerprint

private enum MeshColorVariant: Equatable, Sendable {
    case vertex
    case classes
}

private struct BitVec3: Equatable {
    let x: UInt32
    let y: UInt32
    let z: UInt32

    init(_ v: SIMD3<Float>) {
        x = v.x.bitPattern
        y = v.y.bitPattern
        z = v.z.bitPattern
    }
}

private struct BitVec4: Equatable {
    let x: UInt32
    let y: UInt32
    let z: UInt32
    let w: UInt32

    init(_ v: SIMD4<Float>) {
        x = v.x.bitPattern
        y = v.y.bitPattern
        z = v.z.bitPattern
        w = v.w.bitPattern
    }
}

private struct BitPose: Equatable {
    let frame: Int
    let tHost: UInt64
    let c0: BitVec4
    let c1: BitVec4
    let c2: BitVec4
    let c3: BitVec4
    let intrinsics: BitVec4

    init(_ p: CameraPoseSample) {
        frame = p.frame
        tHost = p.tHost.bitPattern
        c0 = BitVec4(p.transform.columns.0)
        c1 = BitVec4(p.transform.columns.1)
        c2 = BitVec4(p.transform.columns.2)
        c3 = BitVec4(p.transform.columns.3)
        intrinsics = BitVec4(SIMD4<Float>(p.fx, p.fy, p.cx, p.cy))
    }
}

private struct MeshFingerprint: Equatable {
    let vertexCount: Int
    let normalCount: Int
    let indexCount: Int
    let colorCount: Int
    let faceClassCount: Int
    let poseCount: Int
    let firstVertex: BitVec3?
    let midVertex: BitVec3?
    let lastVertex: BitVec3?
    let firstIndex: UInt32?
    let midIndex: UInt32?
    let lastIndex: UInt32?
    let firstColor: SIMD3<UInt8>?
    let lastColor: SIMD3<UInt8>?
    let firstClass: UInt8?
    let lastClass: UInt8?
    let firstPose: BitPose?
    let lastPose: BitPose?
    let hasColors: Bool
    let hasClasses: Bool
    let sunDirection: BitVec3?
    let videoRotationInFile: Int
    let imageWidthBits: UInt64
    let imageHeightBits: UInt64
    let surveyCount: Int
    let surveyIDs: [UUID]
    let surveyDigest: Int
    let colorVariant: MeshColorVariant

    init(mesh: MeshData, colorVariant: MeshColorVariant) {
        let vc = mesh.vertices.count
        let ic = mesh.indices.count
        vertexCount = vc
        normalCount = mesh.normals.count
        indexCount = ic
        colorCount = mesh.colors.count
        faceClassCount = mesh.faceClasses.count
        poseCount = mesh.poses.count
        firstVertex = mesh.vertices.first.map(BitVec3.init)
        midVertex = vc > 0 ? BitVec3(mesh.vertices[vc / 2]) : nil
        lastVertex = mesh.vertices.last.map(BitVec3.init)
        firstIndex = mesh.indices.first
        midIndex = ic > 0 ? mesh.indices[ic / 2] : nil
        lastIndex = mesh.indices.last
        firstColor = mesh.colors.first
        lastColor = mesh.colors.last
        firstClass = mesh.faceClasses.first
        lastClass = mesh.faceClasses.last
        firstPose = mesh.poses.first.map(BitPose.init)
        lastPose = mesh.poses.last.map(BitPose.init)
        hasColors = mesh.hasColors
        hasClasses = mesh.hasClasses
        sunDirection = mesh.sunDirection.map(BitVec3.init)
        videoRotationInFile = mesh.videoRotationInFile
        imageWidthBits = Double(mesh.imageSize.width).bitPattern
        imageHeightBits = Double(mesh.imageSize.height).bitPattern
        surveyCount = mesh.surveyPoints.count
        var ids: [UUID] = []
        ids.reserveCapacity(mesh.surveyPoints.count)
        var hasher = Hasher()
        for pt in mesh.surveyPoints {
            ids.append(pt.id)
            hasher.combine(pt.id)
            hasher.combine(pt.kind.rawValue)
            hasher.combine(pt.position.x.bitPattern)
            hasher.combine(pt.position.y.bitPattern)
            hasher.combine(pt.position.z.bitPattern)
        }
        surveyIDs = ids
        surveyDigest = hasher.finalize()
        self.colorVariant = colorVariant
    }

    func matchesGeometry(_ other: MeshFingerprint) -> Bool {
        vertexCount == other.vertexCount &&
        normalCount == other.normalCount &&
        indexCount == other.indexCount &&
        colorCount == other.colorCount &&
        faceClassCount == other.faceClassCount &&
        poseCount == other.poseCount &&
        firstVertex == other.firstVertex &&
        midVertex == other.midVertex &&
        lastVertex == other.lastVertex &&
        firstIndex == other.firstIndex &&
        midIndex == other.midIndex &&
        lastIndex == other.lastIndex &&
        firstColor == other.firstColor &&
        lastColor == other.lastColor &&
        firstClass == other.firstClass &&
        lastClass == other.lastClass &&
        firstPose == other.firstPose &&
        lastPose == other.lastPose &&
        hasColors == other.hasColors &&
        hasClasses == other.hasClasses &&
        sunDirection == other.sunDirection &&
        videoRotationInFile == other.videoRotationInFile &&
        imageWidthBits == other.imageWidthBits &&
        imageHeightBits == other.imageHeightBits &&
        surveyCount == other.surveyCount &&
        surveyIDs == other.surveyIDs &&
        surveyDigest == other.surveyDigest
    }
}

// MARK: - Scene Metrics & Pose Sampling

private struct SpaceSceneMetrics: Sendable {
    var center: SIMD3<Float> = .zero
    var radius: Float = 1.5
    var ground: Float = 0
    var meshMaxY: Float = 0
    var poseMaxY: Float = -.infinity
    var cutY: Float = SpaceMath.disabledLimit
    var tubeRadius: Float = 0.016
    var frustumSize: Float = 0.18
    var gridStep: Float = 0.5
    var hasMesh: Bool = false
    var sunToDir: SIMD3<Float>?

    static func compute(
        mesh: MeshData,
        validPoses: [CameraPoseSample],
        validSurvey: [SurveyPoint]
    ) -> SpaceSceneMetrics {
        var result = SpaceSceneMetrics()

        var finiteVertCount = 0
        var meshMin = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var meshMax = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)

        let totalVerts = mesh.vertices.count
        let sampleStride = max(1, totalVerts / 32_768)
        var sampledVerts: [SIMD3<Float>] = []
        sampledVerts.reserveCapacity(min(totalVerts, 32_770))
        var sampledY: [Float] = []
        sampledY.reserveCapacity(min(totalVerts, 32_770))

        for i in 0..<totalVerts {
            let v = mesh.vertices[i]
            guard SpaceMath.isFinite(v) else { continue }
            finiteVertCount += 1
            meshMin = simd_min(meshMin, v)
            meshMax = simd_max(meshMax, v)
            if i % sampleStride == 0 {
                sampledVerts.append(v)
                sampledY.append(v.y)
            }
        }
        if finiteVertCount > 0, sampledVerts.isEmpty {
            for v in mesh.vertices where SpaceMath.isFinite(v) {
                sampledVerts.append(v)
                sampledY.append(v.y)
                if sampledVerts.count >= 1024 { break }
            }
        }

        let hasVerts = finiteVertCount > 0 && !sampledY.isEmpty
        result.hasMesh = hasVerts && mesh.triangleCount > 0

        var poseMin = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var poseMax = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        for p in validPoses {
            let at = SpaceMath.position(of: p.transform)
            poseMin = simd_min(poseMin, at)
            poseMax = simd_max(poseMax, at)
        }
        let hasPoses = !validPoses.isEmpty
        result.poseMaxY = hasPoses ? poseMax.y : -.infinity

        // Floor height: 2nd percentile of mesh Y, or floor survey pin, or ~1.4 m below first pose.
        if hasVerts {
            sampledY.sort()
            result.ground = sampledY[sampledY.count / 50]
            result.meshMaxY = meshMax.y
        } else if let floorPin = validSurvey.first(where: { $0.kind == .floor }) {
            result.ground = floorPin.position.y
        } else if let firstPose = validPoses.first {
            let firstY = SpaceMath.position(of: firstPose.transform).y
            result.ground = min(firstY - 1.4, poseMin.y - 0.15)
        } else if let firstSurvey = validSurvey.first {
            result.ground = firstSurvey.position.y
        } else {
            result.ground = 0
        }

        // Anchor bounds and framing radius.
        if hasVerts {
            let anchorLo: SIMD3<Float>
            let anchorHi: SIMD3<Float>
            if hasPoses {
                anchorLo = poseMin
                anchorHi = poseMax
            } else if sampledVerts.count >= 20 {
                let xs = sampledVerts.map(\.x).sorted()
                let zs = sampledVerts.map(\.z).sorted()
                let loIdx = xs.count / 50
                let hiIdx = max(loIdx, xs.count - 1 - loIdx)
                anchorLo = SIMD3<Float>(xs[loIdx], result.ground, zs[loIdx])
                anchorHi = SIMD3<Float>(xs[hiIdx], sampledY[hiIdx], zs[hiIdx])
            } else {
                anchorLo = meshMin
                anchorHi = meshMax
            }

            let middle = (anchorLo + anchorHi) * 0.5
            let halfSpan = simd_length(anchorHi - anchorLo) * 0.5
            let meshSpan = simd_length(meshMax - meshMin) * 0.5

            if !hasPoses, meshSpan < 1.6 {
                result.radius = max(meshSpan * 1.2, 0.5)
                result.center = SIMD3<Float>(middle.x, (result.ground + result.meshMaxY) * 0.5, middle.z)
            } else {
                let cutoff = halfSpan + 5.5
                var nearX: [Float] = []
                var nearZ: [Float] = []
                nearX.reserveCapacity(sampledVerts.count)
                nearZ.reserveCapacity(sampledVerts.count)
                for v in sampledVerts {
                    let d = simd_length(SIMD2<Float>(v.x - middle.x, v.z - middle.z))
                    if d.isFinite, d < cutoff {
                        nearX.append(v.x)
                        nearZ.append(v.z)
                    }
                }
                // Center on the nearby room's robust (2nd–98th percentile) XZ footprint rather than
                // an off-center camera path, while keeping distant LiDAR outliers excluded.
                var centerXZ = SIMD2<Float>(middle.x, middle.z)
                var nearHalfDiag: Float = 0
                if nearX.count >= 20 {
                    let sortedX = nearX.sorted()
                    let sortedZ = nearZ.sorted()
                    let loIdx = sortedX.count / 50
                    let hiIdx = max(loIdx, sortedX.count - 1 - loIdx)
                    let boxLo = SIMD2<Float>(sortedX[loIdx], sortedZ[loIdx])
                    let boxHi = SIMD2<Float>(sortedX[hiIdx], sortedZ[hiIdx])
                    centerXZ = (boxLo + boxHi) * 0.5
                    nearHalfDiag = simd_length(boxHi - boxLo) * 0.5
                }
                var nearDists: [Float] = []
                nearDists.reserveCapacity(nearX.count)
                for i in nearX.indices {
                    let d = simd_length(SIMD2<Float>(nearX[i] - centerXZ.x, nearZ[i] - centerXZ.y))
                    if d.isFinite {
                        nearDists.append(d)
                    }
                }
                nearDists.sort()
                let p88: Float = nearDists.isEmpty ? 0 : nearDists[(nearDists.count * 88) / 100]
                var poseExtent = halfSpan
                if hasPoses {
                    let d0 = simd_length(SIMD2<Float>(poseMin.x, poseMin.z) - centerXZ)
                    let d1 = simd_length(SIMD2<Float>(poseMax.x, poseMax.z) - centerXZ)
                    let d2 = simd_length(SIMD2<Float>(poseMin.x, poseMax.z) - centerXZ)
                    let d3 = simd_length(SIMD2<Float>(poseMax.x, poseMin.z) - centerXZ)
                    poseExtent = max(halfSpan, d0, d1, d2, d3)
                }
                let meshRadius = max(p88, nearHalfDiag * 1.1)
                result.radius = max(poseExtent * 1.1, min(6.0, max(2.2, meshRadius)))
                let roomHeight = max(0, result.meshMaxY - result.ground)
                let centerLift = min(0.85, max(0.25, roomHeight * 0.35))
                result.center = SIMD3<Float>(centerXZ.x, result.ground + centerLift, centerXZ.y)
            }
        } else if hasPoses {
            var lo = poseMin
            var hi = poseMax
            for pt in validSurvey {
                lo = simd_min(lo, pt.position)
                hi = simd_max(hi, pt.position)
            }
            let middle = (lo + hi) * 0.5
            let halfSpan = simd_length(hi - lo) * 0.5
            let verticalSpan = max(0, hi.y - result.ground)
            result.radius = max(halfSpan * 1.2, verticalSpan * 0.75, 0.85)
            result.center = SIMD3<Float>(middle.x, (middle.y + result.ground) * 0.5, middle.z)
        } else {
            result.radius = 1.5
            result.center = SIMD3<Float>(0, result.ground + 0.5, 0)
        }

        // Gently widen framing if nearby survey points sit just outside the room radius.
        if !validSurvey.isEmpty {
            var maxSurveyDist: Float = 0
            for pt in validSurvey {
                let d = simd_distance(pt.position, result.center)
                if d.isFinite, d > maxSurveyDist {
                    maxSurveyDist = d
                }
            }
            if maxSurveyDist > result.radius {
                result.radius = max(result.radius, min(maxSurveyDist * 1.12, result.radius * 2.0))
            }
        }

        if !result.radius.isFinite {
            result.radius = 1.5
        } else {
            result.radius = min(5000.0, max(0.35, result.radius))
        }
        if !SpaceMath.isFinite(result.center) {
            result.center = .zero
        }

        // Ceiling cutaway height: preserve the camera path, skip flat/low scans.
        if result.hasMesh, (result.meshMaxY - result.ground) > 1.2 {
            let ceilingCap = min(result.ground + 2.05, result.meshMaxY - 0.35)
            let candidate = hasPoses ? max(result.poseMaxY + 0.25, ceilingCap) : ceilingCap
            result.cutY = candidate < (result.meshMaxY - 0.01) ? candidate : SpaceMath.disabledLimit
        } else {
            result.cutY = SpaceMath.disabledLimit
        }

        result.tubeRadius = max(0.006, result.radius * 0.011)
        result.frustumSize = max(0.12, result.radius * 0.125)

        let reach = result.radius * 1.65
        let steps: [Float] = [0.5, 1, 2, 5, 10, 20, 50, 100, 200]
        result.gridStep = steps.first { reach / $0 <= 16.0 } ?? 500.0

        if let rawSun = mesh.sunDirection, SpaceMath.isFinite(rawSun) {
            let len = simd_length(rawSun)
            if len.isFinite, len > 0.01 {
                result.sunToDir = rawSun / len
            }
        }

        return result
    }
}

private struct InterpolatedPose {
    let transform: simd_float4x4
    let fx: Float
    let fy: Float
    let cx: Float
    let cy: Float
}

private struct FrustumCorners: Equatable {
    let c0: SIMD3<Float> // raw image top-left
    let c1: SIMD3<Float> // raw image top-right
    let c2: SIMD3<Float> // raw image bottom-right
    let c3: SIMD3<Float> // raw image bottom-left

    func isClose(to other: FrustumCorners, tolerance: Float = 1e-4) -> Bool {
        let tolSq = tolerance * tolerance
        return simd_distance_squared(c0, other.c0) <= tolSq &&
               simd_distance_squared(c1, other.c1) <= tolSq &&
               simd_distance_squared(c2, other.c2) <= tolSq &&
               simd_distance_squared(c3, other.c3) <= tolSq
    }

    static func make(
        fx: Float,
        fy: Float,
        cx: Float,
        cy: Float,
        imageSize: CGSize,
        baseHalfSize: Float
    ) -> FrustumCorners {
        let tanHalfX: Float
        let tanHalfY: Float

        if fx.isFinite, fy.isFinite, fx > 1e-3, fy > 1e-3 {
            if cx.isFinite, cy.isFinite, cx > 1e-3, cy > 1e-3 {
                tanHalfX = min(1.8, max(0.18, cx / fx))
                tanHalfY = min(1.8, max(0.12, cy / fy))
            } else if fx > 10,
                      imageSize.width.isFinite, imageSize.height.isFinite,
                      imageSize.width > 1, imageSize.height > 1 {
                tanHalfX = min(1.8, max(0.18, Float(imageSize.width * 0.5) / fx))
                tanHalfY = min(1.8, max(0.12, Float(imageSize.height * 0.5) / fy))
            } else {
                tanHalfX = 0.72
                tanHalfY = 0.405
            }
        } else {
            let rawAspect: Float
            if imageSize.width.isFinite, imageSize.height.isFinite,
               imageSize.width > 1, imageSize.height > 1 {
                rawAspect = min(2.5, max(0.4, Float(imageSize.width / imageSize.height)))
            } else {
                rawAspect = 16.0 / 9.0
            }
            if rawAspect >= 1.0 {
                tanHalfX = 0.72
                tanHalfY = 0.72 / rawAspect
            } else {
                tanHalfY = 0.72
                tanHalfX = 0.72 * rawAspect
            }
        }

        let aspect = tanHalfX / max(tanHalfY, 1e-4)
        var halfW: Float
        var halfH: Float
        var depth: Float
        if tanHalfX >= tanHalfY {
            halfW = baseHalfSize
            halfH = baseHalfSize / aspect
            depth = halfW / tanHalfX
        } else {
            halfH = baseHalfSize
            halfW = baseHalfSize * aspect
            depth = halfH / tanHalfY
        }

        // Keep telephoto frustums compact while preserving true FOV proportions.
        let maxDepth = baseHalfSize * 2.4
        if depth > maxDepth {
            let scale = max(0.55, maxDepth / depth)
            halfW *= scale
            halfH *= scale
            depth *= scale
        }
        let z = -max(depth, baseHalfSize * 0.45)

        return FrustumCorners(
            c0: SIMD3<Float>(-halfW, halfH, z),
            c1: SIMD3<Float>(halfW, halfH, z),
            c2: SIMD3<Float>(halfW, -halfH, z),
            c3: SIMD3<Float>(-halfW, -halfH, z)
        )
    }
}

private struct FrustumBuffers {
    let corners: FrustumCorners
    let rays: SpaceGPUBuffer?
    let rim: SpaceGPUBuffer?
    let plane: SpaceGPUBuffer?
    let apex: SpaceGPUBuffer?
}

// MARK: - Geometry Builder

private enum SpaceGeometryBuilder {
    static func upload(
        device: MTLDevice,
        vertices: [SpaceVertex],
        reusing existing: SpaceGPUBuffer? = nil
    ) -> SpaceGPUBuffer? {
        guard !vertices.isEmpty else { return nil }
        let strideBytes = MemoryLayout<SpaceVertex>.stride
        let (byteCount, overflow) = vertices.count.multipliedReportingOverflow(by: strideBytes)
        guard !overflow, byteCount > 0, byteCount <= device.maxBufferLength else { return nil }
        if let existing, existing.buffer.length >= byteCount {
            vertices.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                memcpy(existing.buffer.contents(), base, byteCount)
            }
            return SpaceGPUBuffer(buffer: existing.buffer, vertexCount: vertices.count)
        }
        let buffer = vertices.withUnsafeBytes { raw -> MTLBuffer? in
            guard let base = raw.baseAddress else { return nil }
            return device.makeBuffer(bytes: base, length: byteCount, options: .storageModeShared)
        }
        guard let buffer else { return nil }
        return SpaceGPUBuffer(buffer: buffer, vertexCount: vertices.count)
    }

    /// Hard preview cap (1.5M tris * 168 B = ~252 MB) to prevent jetsam on huge imported meshes.
    static let maxPreviewTriangles = 1_500_000
    /// Hard cap on smoothed trajectory points (4,000 * 60 * 56 B ≈ 13.4 MB max tube buffer).
    static let maxTrajectoryPoints = 4_000

    static func buildMesh(
        device: MTLDevice,
        mesh: MeshData,
        variant: MeshColorVariant
    ) -> SpaceGPUBuffer? {
        let triCount = mesh.indices.count / 3
        let vertCount = mesh.vertices.count
        guard triCount > 0, vertCount >= 3 else { return nil }

        let strideBytes = MemoryLayout<SpaceVertex>.stride
        let bytesPerTri = 3 * strideBytes
        var allowedBytes = min(device.maxBufferLength, maxPreviewTriangles * bytesPerTri)
        let availableMemory = os_proc_available_memory()
        if availableMemory > 0 {
            let reserve = 128 * 1024 * 1024
            let usable = max(0, availableMemory - reserve)
            let budget = min(usable, Int(Double(availableMemory) * 0.35))
            allowedBytes = min(allowedBytes, budget)
        }
        let maxAllowedTris = allowedBytes / bytesPerTri
        guard maxAllowedTris > 0 else { return nil }

        let targetTris = min(triCount, maxAllowedTris)
        let isDecimated = targetTris < triCount
        let (maxVerts, ov1) = targetTris.multipliedReportingOverflow(by: 3)
        let (byteCount, ov2) = maxVerts.multipliedReportingOverflow(by: strideBytes)
        guard !ov1, !ov2, byteCount > 0, byteCount <= device.maxBufferLength else { return nil }
        guard let buffer = device.makeBuffer(length: byteCount, options: .storageModeShared) else {
            return nil
        }

        let dst = buffer.contents().bindMemory(to: SpaceVertex.self, capacity: maxVerts)
        let hasNormals = mesh.normals.count == vertCount
        let useClasses = (variant == .classes) && mesh.hasClasses
        let useColors = !useClasses && mesh.hasColors

        let b0 = SIMD3<Float>(1, 0, 0)
        let b1 = SIMD3<Float>(0, 1, 0)
        let b2 = SIMD3<Float>(0, 0, 1)
        let white = SIMD4<Float>(1, 1, 1, 1)
        let inv255: Float = 1.0 / 255.0

        @inline(__always)
        func cornerNormal(_ idx: Int, faceNormal: SIMD3<Float>) -> SIMD3<Float> {
            guard hasNormals else { return faceNormal }
            let vn = mesh.normals[idx]
            guard SpaceMath.isFinite(vn) else { return faceNormal }
            let lenSq = simd_length_squared(vn)
            guard lenSq.isFinite, lenSq > 1e-8 else { return faceNormal }
            let unit = vn / sqrt(lenSq)
            // Preserve crisp architectural corners (> ~35 deg crease) while smoothing gentle curves.
            return simd_dot(unit, faceNormal) > 0.82 ? unit : faceNormal
        }

        @inline(__always)
        func vertexColor(_ idx: Int) -> SIMD4<Float> {
            let c = mesh.colors[idx]
            return SIMD4<Float>(Float(c.x) * inv255, Float(c.y) * inv255, Float(c.z) * inv255, 1.0)
        }

        var written = 0
        mesh.vertices.withUnsafeBufferPointer { vBuf in
            mesh.indices.withUnsafeBufferPointer { iBuf in
                guard let vPtr = vBuf.baseAddress, let iPtr = iBuf.baseAddress else { return }
                for s in 0..<targetTris {
                    if (s & 4095) == 0, Task.isCancelled { return }
                    let t = isDecimated
                        ? Int((UInt64(s) * UInt64(triCount)) / UInt64(targetTris))
                        : s
                    let base = t * 3
                    let i0 = Int(iPtr[base])
                    let i1 = Int(iPtr[base + 1])
                    let i2 = Int(iPtr[base + 2])
                    guard i0 < vertCount, i1 < vertCount, i2 < vertCount,
                          i0 != i1, i1 != i2, i0 != i2 else {
                        continue
                    }

                    let p0 = vPtr[i0]
                    let p1 = vPtr[i1]
                    let p2 = vPtr[i2]
                    guard SpaceMath.isFinite(p0), SpaceMath.isFinite(p1), SpaceMath.isFinite(p2) else {
                        continue
                    }

                    let cross = simd_cross(p1 - p0, p2 - p0)
                    let lenSq = simd_length_squared(cross)
                    guard lenSq.isFinite, lenSq > 1e-18 else { continue }
                    let faceN = cross / sqrt(lenSq)

                    let n0 = cornerNormal(i0, faceNormal: faceN)
                    let n1 = cornerNormal(i1, faceNormal: faceN)
                    let n2 = cornerNormal(i2, faceNormal: faceN)

                    let c0: SIMD4<Float>
                    let c1: SIMD4<Float>
                    let c2: SIMD4<Float>
                    if useClasses {
                        let cc = SpacePalette.meshClass(mesh.faceClasses[t])
                        c0 = cc; c1 = cc; c2 = cc
                    } else if useColors {
                        c0 = vertexColor(i0)
                        c1 = vertexColor(i1)
                        c2 = vertexColor(i2)
                    } else {
                        c0 = white; c1 = white; c2 = white
                    }

                    dst.advanced(by: written).initialize(to: SpaceVertex(pos: p0, normal: n0, color: c0, bary: b0))
                    dst.advanced(by: written + 1).initialize(to: SpaceVertex(pos: p1, normal: n1, color: c1, bary: b1))
                    dst.advanced(by: written + 2).initialize(to: SpaceVertex(pos: p2, normal: n2, color: c2, bary: b2))
                    written += 3
                }
            }
        }

        guard !Task.isCancelled, written > 0 else { return nil }
        return SpaceGPUBuffer(buffer: buffer, vertexCount: written)
    }

    static func buildGrid(
        device: MTLDevice,
        metrics: SpaceSceneMetrics
    ) -> (grid: SpaceGPUBuffer?, originTick: SpaceGPUBuffer?) {
        let s = metrics.gridStep
        let reach = metrics.radius * 1.65
        let n = min(16, max(2, Int((reach / s).rounded(.up))))
        let majorEvery = (s == 0.5 || s == 5.0 || s == 50.0 || s == 500.0) ? 2 : 5

        let rawIX = (metrics.center.x / s).rounded()
        let rawIZ = (metrics.center.z / s).rounded()
        let alignedX = rawIX.isFinite && abs(rawIX) < 1e7
        let alignedZ = rawIZ.isFinite && abs(rawIZ) < 1e7
        let ix0 = alignedX ? Int(rawIX) : 0
        let iz0 = alignedZ ? Int(rawIZ) : 0
        let baseX = alignedX ? Float(ix0) * s : metrics.center.x
        let baseZ = alignedZ ? Float(iz0) * s : metrics.center.z

        let y = metrics.ground - 0.002
        let span = Float(n) * s
        let wMinor = max(s * 0.006, metrics.radius * 0.0014)
        let wMajor = max(s * 0.0095, metrics.radius * 0.0022)
        let minorColor = SIMD4<Float>(SpacePalette.ink.x, SpacePalette.ink.y, SpacePalette.ink.z, 0.075)
        let majorColor = SIMD4<Float>(SpacePalette.ink.x, SpacePalette.ink.y, SpacePalette.ink.z, 0.165)

        var gridVerts: [SpaceVertex] = []
        gridVerts.reserveCapacity((2 * n + 1) * 2 * 6)

        for d in -n...n {
            let offset = Float(d) * s
            let isMajorX = ((ix0 + d) % majorEvery) == 0
            let isMajorZ = ((iz0 + d) % majorEvery) == 0

            let wx = isMajorX ? wMajor : wMinor
            let cx = isMajorX ? majorColor : minorColor
            let x = baseX + offset
            appendFlatBar(
                from: SIMD3<Float>(x, y, baseZ - span),
                to: SIMD3<Float>(x, y, baseZ + span),
                halfOffset: SIMD3<Float>(wx, 0, 0),
                color: cx,
                into: &gridVerts
            )

            let wz = isMajorZ ? wMajor : wMinor
            let cz = isMajorZ ? majorColor : minorColor
            let z = baseZ + offset
            appendFlatBar(
                from: SIMD3<Float>(baseX - span, y, z),
                to: SIMD3<Float>(baseX + span, y, z),
                halfOffset: SIMD3<Float>(0, 0, wz),
                color: cz,
                into: &gridVerts
            )
        }

        var originBuffer: SpaceGPUBuffer?
        let originDist = hypot(metrics.center.x, metrics.center.z)
        if originDist.isFinite, originDist < reach * 1.05 {
            let oy = metrics.ground + 0.008
            let tickLen = min(s * 0.85, max(0.22, metrics.radius * 0.14))
            let stubLen = tickLen * 0.24
            let wTick = wMajor * 1.5
            let stubColor = SIMD4<Float>(SpacePalette.ink.x, SpacePalette.ink.y, SpacePalette.ink.z, 0.26)
            let centerColor = SIMD4<Float>(SpacePalette.ink.x, SpacePalette.ink.y, SpacePalette.ink.z, 0.62)

            var tickVerts: [SpaceVertex] = []
            tickVerts.reserveCapacity(30)
            appendFlatBar(
                from: SIMD3<Float>(0, oy, 0),
                to: SIMD3<Float>(tickLen, oy, 0),
                halfOffset: SIMD3<Float>(0, 0, wTick),
                color: SpacePalette.axisX,
                into: &tickVerts
            )
            appendFlatBar(
                from: SIMD3<Float>(-stubLen, oy, 0),
                to: SIMD3<Float>(0, oy, 0),
                halfOffset: SIMD3<Float>(0, 0, wTick * 0.8),
                color: stubColor,
                into: &tickVerts
            )
            appendFlatBar(
                from: SIMD3<Float>(0, oy, 0),
                to: SIMD3<Float>(0, oy, tickLen),
                halfOffset: SIMD3<Float>(wTick, 0, 0),
                color: SpacePalette.axisZ,
                into: &tickVerts
            )
            appendFlatBar(
                from: SIMD3<Float>(0, oy, -stubLen),
                to: SIMD3<Float>(0, oy, 0),
                halfOffset: SIMD3<Float>(wTick * 0.8, 0, 0),
                color: stubColor,
                into: &tickVerts
            )
            let cap = wTick * 2.1
            appendFlatBar(
                from: SIMD3<Float>(-cap, oy + 0.0005, 0),
                to: SIMD3<Float>(cap, oy + 0.0005, 0),
                halfOffset: SIMD3<Float>(0, 0, cap),
                color: centerColor,
                into: &tickVerts
            )
            originBuffer = upload(device: device, vertices: tickVerts)
        }

        return (upload(device: device, vertices: gridVerts), originBuffer)
    }

    static func buildTrajectory(
        device: MTLDevice,
        poses: [CameraPoseSample],
        metrics: SpaceSceneMetrics
    ) -> (tube: SpaceGPUBuffer?, shadow: SpaceGPUBuffer?, startMarker: SpaceGPUBuffer?) {
        guard let firstPose = poses.first else { return (nil, nil, nil) }
        let r = metrics.tubeRadius
        let startPos = SpaceMath.position(of: firstPose.transform)

        var startVerts: [SpaceVertex] = []
        appendOctahedron(
            center: startPos,
            radiusXZ: r * 2.15,
            radiusY: r * 2.15,
            color: SpacePalette.ink,
            into: &startVerts
        )
        let startBuffer = upload(device: device, vertices: startVerts)

        let rawPositions = poses.map { SpaceMath.position(of: $0.transform) }
        let smoothPath = decimateAndSmooth(rawPositions, minStep: r * 0.6)

        var tubeBuffer: SpaceGPUBuffer?
        if smoothPath.count >= 2 {
            var tubeVerts: [SpaceVertex] = []
            appendTube(
                points: smoothPath,
                radius: r,
                sides: 10,
                color: SpacePalette.tally,
                capEnds: true,
                into: &tubeVerts
            )
            tubeBuffer = upload(device: device, vertices: tubeVerts)
        }

        let shadowY = metrics.ground + 0.012
        let flatPositions = rawPositions.map { SIMD3<Float>($0.x, shadowY, $0.z) }
        let smoothShadow = decimateAndSmooth(flatPositions, minStep: r * 0.6)
        let shadowBuffer = buildShadowRibbon(device: device, points: smoothShadow, tubeRadius: r)

        return (tubeBuffer, shadowBuffer, startBuffer)
    }

    static func buildSurvey(
        device: MTLDevice,
        points: [SurveyPoint],
        metrics: SpaceSceneMetrics
    ) -> (pins: SpaceGPUBuffer?, lines: SpaceGPUBuffer?) {
        guard !points.isEmpty else { return (nil, nil) }

        let stemHeight = max(0.06, min(0.28, metrics.radius * 0.055))
        let stemRadius = max(0.003, metrics.radius * 0.0042)
        let headRadius = max(0.012, metrics.radius * 0.0165)
        let footRadius = stemRadius * 2.2
        let lineRadius = max(0.0028, metrics.radius * 0.0038)

        var pinVerts: [SpaceVertex] = []
        pinVerts.reserveCapacity(points.count * 120)

        for pt in points {
            let p = pt.position
            let color = SpacePalette.surveyPin(pt.kind)
            let stemTop = p + SIMD3<Float>(0, stemHeight, 0)
            let headCenter = stemTop + SIMD3<Float>(0, headRadius * 0.95, 0)

            appendOctahedron(
                center: p,
                radiusXZ: footRadius,
                radiusY: footRadius * 0.45,
                color: color,
                into: &pinVerts
            )
            appendTube(
                points: [p, stemTop],
                radius: stemRadius,
                sides: 6,
                color: color,
                capEnds: true,
                into: &pinVerts
            )
            appendOctahedron(
                center: headCenter,
                radiusXZ: headRadius,
                radiusY: headRadius * 1.25,
                color: color,
                into: &pinVerts
            )
        }

        var lineVerts: [SpaceVertex] = []
        if points.count >= 2 {
            let lineColor = SIMD4<Float>(SpacePalette.ink.x, SpacePalette.ink.y, SpacePalette.ink.z, 0.70)
            let lift = SIMD3<Float>(0, lineRadius * 0.6, 0)
            for i in 1..<points.count {
                let a = points[i - 1].position + lift
                let b = points[i].position + lift
                guard simd_distance_squared(a, b) > 1e-8 else { continue }
                appendTube(
                    points: [a, b],
                    radius: lineRadius,
                    sides: 6,
                    color: lineColor,
                    capEnds: true,
                    into: &lineVerts
                )
            }
        }

        return (
            upload(device: device, vertices: pinVerts),
            upload(device: device, vertices: lineVerts)
        )
    }

    /// Builds a local-space sun vector centered at the origin, pointing along `-toSun` with the sun node at `+toSun`.
    static func buildSunArrow(
        device: MTLDevice,
        toSun: SIMD3<Float>,
        metrics: SpaceSceneMetrics
    ) -> SpaceGPUBuffer? {
        let arrowLen = max(0.28, metrics.radius * 0.26)
        let sunRadius = max(0.018, metrics.radius * 0.024)
        let shaftRadius = max(0.0045, metrics.radius * 0.0062)
        let coneLen = arrowLen * 0.22
        let coneRadius = shaftRadius * 3.1

        let sunPos = toSun * (arrowLen * 0.58)
        let tipPos = -toSun * (arrowLen * 0.42)
        let coneBase = tipPos + toSun * coneLen
        let shaftStart = sunPos - toSun * (sunRadius * 1.45)
        let shaftEnd = coneBase - toSun * (coneLen * 0.05)

        var verts: [SpaceVertex] = []
        verts.reserveCapacity(220)

        appendOctahedron(
            center: sunPos,
            radiusXZ: sunRadius,
            radiusY: sunRadius,
            color: SpacePalette.warn,
            into: &verts
        )
        if simd_dot(shaftStart - shaftEnd, toSun) > 1e-4 {
            appendTube(
                points: [shaftStart, shaftEnd],
                radius: shaftRadius,
                sides: 8,
                color: SpacePalette.warn,
                capEnds: true,
                into: &verts
            )
        }
        appendCone(
            baseCenter: coneBase,
            tip: tipPos,
            radius: coneRadius,
            sides: 14,
            color: SpacePalette.warn,
            into: &verts
        )

        return upload(device: device, vertices: verts)
    }

    static func buildFrustum(
        device: MTLDevice,
        corners: FrustumCorners,
        frustumSize: Float,
        tubeRadius: Float,
        reusing existing: FrustumBuffers? = nil
    ) -> FrustumBuffers {
        let wireRadius = max(0.0025, frustumSize * 0.024)
        let c = [corners.c0, corners.c1, corners.c2, corners.c3]

        var rayVerts: [SpaceVertex] = []
        rayVerts.reserveCapacity(4 * 72)
        for corner in c {
            appendTube(
                points: [.zero, corner],
                radius: wireRadius * 0.88,
                sides: 6,
                color: SpacePalette.ink,
                capEnds: true,
                into: &rayVerts
            )
        }

        var rimVerts: [SpaceVertex] = []
        rimVerts.reserveCapacity(4 * 72)
        for i in 0..<4 {
            appendTube(
                points: [c[i], c[(i + 1) % 4]],
                radius: wireRadius,
                sides: 6,
                color: SpacePalette.ink,
                capEnds: true,
                into: &rimVerts
            )
        }

        let planeNormal = SIMD3<Float>(0, 0, 1)
        let planeVerts: [SpaceVertex] = [
            SpaceVertex(pos: corners.c0, normal: planeNormal),
            SpaceVertex(pos: corners.c3, normal: planeNormal),
            SpaceVertex(pos: corners.c1, normal: planeNormal),
            SpaceVertex(pos: corners.c1, normal: planeNormal),
            SpaceVertex(pos: corners.c3, normal: planeNormal),
            SpaceVertex(pos: corners.c2, normal: planeNormal),
        ]

        let apexRadius = max(tubeRadius * 1.35, frustumSize * 0.085)
        var apexVerts: [SpaceVertex] = []
        appendOctahedron(
            center: .zero,
            radiusXZ: apexRadius,
            radiusY: apexRadius,
            color: SpacePalette.tally,
            into: &apexVerts
        )

        return FrustumBuffers(
            corners: corners,
            rays: upload(device: device, vertices: rayVerts, reusing: existing?.rays),
            rim: upload(device: device, vertices: rimVerts, reusing: existing?.rim),
            plane: upload(device: device, vertices: planeVerts, reusing: existing?.plane),
            apex: upload(device: device, vertices: apexVerts, reusing: existing?.apex)
        )
    }

    // MARK: - Primitive Helpers

    private static func decimateAndSmooth(
        _ input: [SIMD3<Float>],
        minStep: Float,
        maxPoints: Int = maxTrajectoryPoints
    ) -> [SIMD3<Float>] {
        guard !input.isEmpty else { return [] }
        let cap = max(2, maxPoints)
        let preStride = max(1, input.count / (cap * 4))
        var line: [SIMD3<Float>] = []
        line.reserveCapacity(min(input.count, cap * 4 + 2))
        let minStepSq = minStep * minStep
        var idx = 0
        while idx < input.count {
            let p = input[idx]
            if let last = line.last {
                if simd_distance_squared(last, p) > minStepSq {
                    line.append(p)
                }
            } else {
                line.append(p)
            }
            idx += preStride
        }
        if let end = input.last, let last = line.last,
           simd_distance_squared(last, end) > (minStep * 0.15) * (minStep * 0.15) {
            line.append(end)
        }
        if line.count > cap {
            var capped: [SIMD3<Float>] = []
            capped.reserveCapacity(cap)
            let lastSrc = line.count - 1
            let lastDst = cap - 1
            for i in 0..<cap {
                let srcIdx = Int((UInt64(i) * UInt64(lastSrc)) / UInt64(lastDst))
                capped.append(line[srcIdx])
            }
            line = capped
        }
        guard line.count > 2 else { return line }

        // 5-tap symmetric box smoothing keeping exact endpoints anchored.
        var smoothed: [SIMD3<Float>] = []
        smoothed.reserveCapacity(line.count)
        let lastIdx = line.count - 1
        for i in 0...lastIdx {
            let half = min(2, i, lastIdx - i)
            var sum = SIMD3<Float>.zero
            for j in (i - half)...(i + half) {
                sum += line[j]
            }
            let avg = sum / Float(2 * half + 1)
            if let prev = smoothed.last, simd_distance_squared(prev, avg) < 1e-10 {
                continue
            }
            smoothed.append(avg)
        }
        return smoothed
    }

    /// Sweeps a closed circular tube along `points` using a parallel-transport (Bishop) frame
    /// so vertical segments never twist or flip. Emits outward-facing CCW triangles.
    private static func appendTube(
        points: [SIMD3<Float>],
        radius: Float,
        sides: Int,
        color: SIMD4<Float>,
        capEnds: Bool,
        into out: inout [SpaceVertex]
    ) {
        let count = points.count
        guard count >= 2, sides >= 3, radius > 0 else { return }

        var initialDir = SIMD3<Float>(1, 0, 0)
        for i in 1..<count {
            let d = points[i] - points[0]
            if simd_length_squared(d) > 1e-12 {
                initialDir = simd_normalize(d)
                break
            }
        }

        var tangents: [SIMD3<Float>] = []
        tangents.reserveCapacity(count)
        for i in 0..<count {
            let d = points[min(i + 1, count - 1)] - points[max(i - 1, 0)]
            let fallback = i > 0 ? tangents[i - 1] : initialDir
            tangents.append(SpaceMath.safeNormalize(d, fallback: fallback))
        }

        var cosTable = [Float](repeating: 0, count: sides)
        var sinTable = [Float](repeating: 0, count: sides)
        let twoPi = Float.pi * 2.0
        for j in 0..<sides {
            let angle = (Float(j) / Float(sides)) * twoPi
            cosTable[j] = cos(angle)
            sinTable[j] = sin(angle)
        }

        let t0 = tangents[0]
        let ref = abs(t0.y) < 0.9 ? SIMD3<Float>(0, 1, 0) : SIMD3<Float>(1, 0, 0)
        var u = SpaceMath.safeNormalize(simd_cross(t0, ref), fallback: SIMD3<Float>(0, 0, 1))
        var v = SpaceMath.safeNormalize(simd_cross(t0, u), fallback: SIMD3<Float>(0, 1, 0))

        var prevRingPos = [SIMD3<Float>](repeating: .zero, count: sides)
        var prevRingNrm = [SIMD3<Float>](repeating: .zero, count: sides)
        var currRingPos = [SIMD3<Float>](repeating: .zero, count: sides)
        var currRingNrm = [SIMD3<Float>](repeating: .zero, count: sides)

        for j in 0..<sides {
            let n = cosTable[j] * u + sinTable[j] * v
            prevRingNrm[j] = n
            prevRingPos[j] = points[0] + radius * n
        }

        out.reserveCapacity(out.count + (count - 1) * sides * 6 + (capEnds ? sides * 6 : 0))

        if capEnds {
            let capN = -t0
            let center = points[0]
            for j in 0..<sides {
                let jNext = (j + 1) % sides
                out.append(SpaceVertex(pos: center, normal: capN, color: color))
                out.append(SpaceVertex(pos: prevRingPos[jNext], normal: capN, color: color))
                out.append(SpaceVertex(pos: prevRingPos[j], normal: capN, color: color))
            }
        }

        for i in 1..<count {
            let prevT = tangents[i - 1]
            let currT = tangents[i]
            let rotAxis = simd_cross(prevT, currT)
            let sinLen = simd_length(rotAxis)
            let cosAng = max(-1.0, min(1.0, simd_dot(prevT, currT)))
            if sinLen > 1e-5 {
                let q = simd_quatf(angle: atan2(sinLen, cosAng), axis: rotAxis / sinLen)
                u = q.act(u)
            }
            let uOrtho = u - simd_dot(u, currT) * currT
            let fallbackRef = abs(currT.y) < 0.9 ? SIMD3<Float>(0, 1, 0) : SIMD3<Float>(1, 0, 0)
            let uFallback = SpaceMath.safeNormalize(simd_cross(currT, fallbackRef), fallback: u)
            u = SpaceMath.safeNormalize(uOrtho, fallback: uFallback)
            v = SpaceMath.safeNormalize(simd_cross(currT, u), fallback: v)

            let center = points[i]
            for j in 0..<sides {
                let n = cosTable[j] * u + sinTable[j] * v
                currRingNrm[j] = n
                currRingPos[j] = center + radius * n
            }

            for j in 0..<sides {
                let jNext = (j + 1) % sides
                let a = SpaceVertex(pos: prevRingPos[j], normal: prevRingNrm[j], color: color)
                let b = SpaceVertex(pos: prevRingPos[jNext], normal: prevRingNrm[jNext], color: color)
                let c = SpaceVertex(pos: currRingPos[j], normal: currRingNrm[j], color: color)
                let d = SpaceVertex(pos: currRingPos[jNext], normal: currRingNrm[jNext], color: color)
                out.append(a); out.append(b); out.append(c)
                out.append(b); out.append(d); out.append(c)
            }

            swap(&prevRingPos, &currRingPos)
            swap(&prevRingNrm, &currRingNrm)
        }

        if capEnds {
            let capN = tangents[count - 1]
            let center = points[count - 1]
            for j in 0..<sides {
                let jNext = (j + 1) % sides
                out.append(SpaceVertex(pos: center, normal: capN, color: color))
                out.append(SpaceVertex(pos: prevRingPos[j], normal: capN, color: color))
                out.append(SpaceVertex(pos: prevRingPos[jNext], normal: capN, color: color))
            }
        }
    }

    private static func buildShadowRibbon(
        device: MTLDevice,
        points: [SIMD3<Float>],
        tubeRadius: Float
    ) -> SpaceGPUBuffer? {
        guard !points.isEmpty else { return nil }
        let innerR = tubeRadius * 0.72
        let outerR = tubeRadius * 1.95
        let coreColor = SIMD4<Float>(0, 0, 0, 0.42)
        let edgeColor = SIMD4<Float>(0, 0, 0, 0.0)
        let up = SIMD3<Float>(0, 1, 0)

        var verts: [SpaceVertex] = []

        func appendSoftDisc(at center: SIMD3<Float>, segments: Int = 12) {
            let twoPi = Float.pi * 2.0
            for j in 0..<segments {
                let a0 = (Float(j) / Float(segments)) * twoPi
                let a1 = (Float(j + 1) / Float(segments)) * twoPi
                let d0 = SIMD3<Float>(cos(a0), 0, sin(a0))
                let d1 = SIMD3<Float>(cos(a1), 0, sin(a1))
                let i0 = center + d0 * innerR
                let i1 = center + d1 * innerR
                let o0 = center + d0 * outerR
                let o1 = center + d1 * outerR
                verts.append(SpaceVertex(pos: center, normal: up, color: coreColor))
                verts.append(SpaceVertex(pos: i1, normal: up, color: coreColor))
                verts.append(SpaceVertex(pos: i0, normal: up, color: coreColor))
                appendQuad(
                    SpaceVertex(pos: i0, normal: up, color: coreColor),
                    SpaceVertex(pos: i1, normal: up, color: coreColor),
                    SpaceVertex(pos: o0, normal: up, color: edgeColor),
                    SpaceVertex(pos: o1, normal: up, color: edgeColor),
                    into: &verts
                )
            }
        }

        func appendHalfCap(at center: SIMD3<Float>, forward: SIMD3<Float>, perp: SIMD3<Float>) {
            let segments = 6
            for j in 0..<segments {
                let a0 = (Float(j) / Float(segments)) * Float.pi
                let a1 = (Float(j + 1) / Float(segments)) * Float.pi
                let d0 = cos(a0) * perp + sin(a0) * forward
                let d1 = cos(a1) * perp + sin(a1) * forward
                let i0 = center + d0 * innerR
                let i1 = center + d1 * innerR
                let o0 = center + d0 * outerR
                let o1 = center + d1 * outerR
                verts.append(SpaceVertex(pos: center, normal: up, color: coreColor))
                verts.append(SpaceVertex(pos: i0, normal: up, color: coreColor))
                verts.append(SpaceVertex(pos: i1, normal: up, color: coreColor))
                appendQuad(
                    SpaceVertex(pos: i0, normal: up, color: coreColor),
                    SpaceVertex(pos: i1, normal: up, color: coreColor),
                    SpaceVertex(pos: o0, normal: up, color: edgeColor),
                    SpaceVertex(pos: o1, normal: up, color: edgeColor),
                    into: &verts
                )
            }
        }

        if points.count == 1 {
            appendSoftDisc(at: points[0])
            return upload(device: device, vertices: verts)
        }

        var tangents: [SIMD2<Float>] = []
        tangents.reserveCapacity(points.count)
        var lastT = SIMD2<Float>(1, 0)
        for i in 1..<points.count {
            let d = SIMD2<Float>(points[i].x - points[0].x, points[i].z - points[0].z)
            let len = simd_length(d)
            if len > 1e-6 {
                lastT = d / len
                break
            }
        }
        for i in 0..<points.count {
            let a = points[max(i - 1, 0)]
            let b = points[min(i + 1, points.count - 1)]
            let d = SIMD2<Float>(b.x - a.x, b.z - a.z)
            let len = simd_length(d)
            if len > 1e-6 {
                lastT = d / len
            }
            tangents.append(lastT)
        }

        verts.reserveCapacity(points.count * 18 + 120)

        let firstT = tangents[0]
        appendHalfCap(
            at: points[0],
            forward: SIMD3<Float>(-firstT.x, 0, -firstT.y),
            perp: SIMD3<Float>(-firstT.y, 0, firstT.x)
        )

        for i in 1..<points.count {
            let tPrev = tangents[i - 1]
            let tCurr = tangents[i]
            if simd_dot(tPrev, tCurr) < -0.2 {
                appendHalfCap(
                    at: points[i - 1],
                    forward: SIMD3<Float>(tPrev.x, 0, tPrev.y),
                    perp: SIMD3<Float>(-tPrev.y, 0, tPrev.x)
                )
                appendHalfCap(
                    at: points[i],
                    forward: SIMD3<Float>(-tCurr.x, 0, -tCurr.y),
                    perp: SIMD3<Float>(-tCurr.y, 0, tCurr.x)
                )
                continue
            }
            let p0 = points[i - 1]
            let p1 = points[i]
            let n0 = SIMD3<Float>(-tPrev.y, 0, tPrev.x)
            let n1 = SIMD3<Float>(-tCurr.y, 0, tCurr.x)

            let lo0 = SpaceVertex(pos: p0 - n0 * outerR, normal: up, color: edgeColor)
            let li0 = SpaceVertex(pos: p0 - n0 * innerR, normal: up, color: coreColor)
            let ri0 = SpaceVertex(pos: p0 + n0 * innerR, normal: up, color: coreColor)
            let ro0 = SpaceVertex(pos: p0 + n0 * outerR, normal: up, color: edgeColor)

            let lo1 = SpaceVertex(pos: p1 - n1 * outerR, normal: up, color: edgeColor)
            let li1 = SpaceVertex(pos: p1 - n1 * innerR, normal: up, color: coreColor)
            let ri1 = SpaceVertex(pos: p1 + n1 * innerR, normal: up, color: coreColor)
            let ro1 = SpaceVertex(pos: p1 + n1 * outerR, normal: up, color: edgeColor)

            appendQuad(lo0, li0, lo1, li1, into: &verts)
            appendQuad(li0, ri0, li1, ri1, into: &verts)
            appendQuad(ri0, ro0, ri1, ro1, into: &verts)
        }

        let endT = tangents[points.count - 1]
        appendHalfCap(
            at: points[points.count - 1],
            forward: SIMD3<Float>(endT.x, 0, endT.y),
            perp: SIMD3<Float>(-endT.y, 0, endT.x)
        )

        return upload(device: device, vertices: verts)
    }

    private static func appendOctahedron(
        center: SIMD3<Float>,
        radiusXZ: Float,
        radiusY: Float,
        color: SIMD4<Float>,
        into out: inout [SpaceVertex]
    ) {
        let top = center + SIMD3<Float>(0, radiusY, 0)
        let bot = center - SIMD3<Float>(0, radiusY, 0)
        let ring = [
            center + SIMD3<Float>(radiusXZ, 0, 0),
            center + SIMD3<Float>(0, 0, -radiusXZ),
            center + SIMD3<Float>(-radiusXZ, 0, 0),
            center + SIMD3<Float>(0, 0, radiusXZ),
        ]
        out.reserveCapacity(out.count + 24)
        for i in 0..<4 {
            let a = ring[i]
            let b = ring[(i + 1) % 4]
            let upN = SpaceMath.safeNormalize(simd_cross(a - top, b - top), fallback: SIMD3<Float>(0, 1, 0))
            out.append(SpaceVertex(pos: top, normal: upN, color: color))
            out.append(SpaceVertex(pos: a, normal: upN, color: color))
            out.append(SpaceVertex(pos: b, normal: upN, color: color))

            let dnN = SpaceMath.safeNormalize(simd_cross(b - bot, a - bot), fallback: SIMD3<Float>(0, -1, 0))
            out.append(SpaceVertex(pos: bot, normal: dnN, color: color))
            out.append(SpaceVertex(pos: b, normal: dnN, color: color))
            out.append(SpaceVertex(pos: a, normal: dnN, color: color))
        }
    }

    private static func appendCone(
        baseCenter: SIMD3<Float>,
        tip: SIMD3<Float>,
        radius: Float,
        sides: Int,
        color: SIMD4<Float>,
        into out: inout [SpaceVertex]
    ) {
        let axis = tip - baseCenter
        let len = simd_length(axis)
        guard len > 1e-5, radius > 0, sides >= 3 else { return }
        let t = axis / len
        let ref = abs(t.y) < 0.9 ? SIMD3<Float>(0, 1, 0) : SIMD3<Float>(1, 0, 0)
        let u = SpaceMath.safeNormalize(simd_cross(t, ref), fallback: SIMD3<Float>(0, 0, 1))
        let v = SpaceMath.safeNormalize(simd_cross(t, u), fallback: SIMD3<Float>(0, 1, 0))

        let twoPi = Float.pi * 2.0
        let baseN = -t
        out.reserveCapacity(out.count + sides * 6)

        for j in 0..<sides {
            let a0 = (Float(j) / Float(sides)) * twoPi
            let a1 = (Float(j + 1) / Float(sides)) * twoPi
            let aMid = (a0 + a1) * 0.5
            let r0 = cos(a0) * u + sin(a0) * v
            let r1 = cos(a1) * u + sin(a1) * v
            let rMid = cos(aMid) * u + sin(aMid) * v

            let p0 = baseCenter + radius * r0
            let p1 = baseCenter + radius * r1
            let n0 = SpaceMath.safeNormalize(len * r0 + radius * t, fallback: r0)
            let n1 = SpaceMath.safeNormalize(len * r1 + radius * t, fallback: r1)
            let nTip = SpaceMath.safeNormalize(len * rMid + radius * t, fallback: t)

            out.append(SpaceVertex(pos: p0, normal: n0, color: color))
            out.append(SpaceVertex(pos: p1, normal: n1, color: color))
            out.append(SpaceVertex(pos: tip, normal: nTip, color: color))

            out.append(SpaceVertex(pos: baseCenter, normal: baseN, color: color))
            out.append(SpaceVertex(pos: p1, normal: baseN, color: color))
            out.append(SpaceVertex(pos: p0, normal: baseN, color: color))
        }
    }

    private static func appendFlatBar(
        from a: SIMD3<Float>,
        to b: SIMD3<Float>,
        halfOffset s: SIMD3<Float>,
        color: SIMD4<Float>,
        into out: inout [SpaceVertex]
    ) {
        let up = SIMD3<Float>(0, 1, 0)
        let v0 = SpaceVertex(pos: a - s, normal: up, color: color)
        let v1 = SpaceVertex(pos: b - s, normal: up, color: color)
        let v2 = SpaceVertex(pos: a + s, normal: up, color: color)
        let v3 = SpaceVertex(pos: b + s, normal: up, color: color)
        out.append(v0); out.append(v1); out.append(v2)
        out.append(v2); out.append(v1); out.append(v3)
    }

    @inline(__always)
    private static func appendQuad(
        _ a: SpaceVertex,
        _ b: SpaceVertex,
        _ c: SpaceVertex,
        _ d: SpaceVertex,
        into out: inout [SpaceVertex]
    ) {
        out.append(a); out.append(b); out.append(c)
        out.append(b); out.append(d); out.append(c)
    }
}

// MARK: - Metal Renderer & Gesture Coordinator

@MainActor
private final class SpaceRendererCoordinator: NSObject, MTKViewDelegate, UIGestureRecognizerDelegate {
    private static let heroYaw: Float = 0.60
    private static let heroPitch: Float = 0.68
    private static let heroZoom: Float = 1.0 / 1.15
    private static let minPitch: Float = -0.25
    private static let maxPitch: Float = 1.52
    private static let minZoom: Float = 0.4
    private static let maxZoom: Float = 6.0
    private static let halfFovY: Float = .pi / 9.0
    private static let autoOrbitSpeed: Float = 0.14
    private static let resetDuration: CFTimeInterval = 0.38
    private static let dualCacheTriangleCap = 200_000

    private weak var view: MTKView?
    private weak var orbitGesture: UIPanGestureRecognizer?
    private weak var panGesture: UIPanGestureRecognizer?
    private weak var pinchGesture: UIPinchGestureRecognizer?
    private weak var doubleTapGesture: UITapGestureRecognizer?

    // Metal pipeline state
    private var commandQueue: MTLCommandQueue?
    private var mainPipeline: MTLRenderPipelineState?
    private var filmPipeline: MTLRenderPipelineState?
    private var depthWrite: MTLDepthStencilState?
    private var depthReadOnly: MTLDepthStencilState?
    private var depthAlways: MTLDepthStencilState?
    private var pipelineSampleCount: Int = 0
    private var pipelineFailed: Bool = false

    // Scene state & GPU buffers
    private var mesh = MeshData()
    private var fingerprint: MeshFingerprint?
    private var hasBuiltScene: Bool = false
    private var scene = SpaceSceneMetrics()
    private var validPoses: [CameraPoseSample] = []

    private var vertexMeshBuffer: SpaceGPUBuffer?
    private var classMeshBuffer: SpaceGPUBuffer?
    private var gridBuffer: SpaceGPUBuffer?
    private var originTickBuffer: SpaceGPUBuffer?
    private var tubeBuffer: SpaceGPUBuffer?
    private var shadowBuffer: SpaceGPUBuffer?
    private var startMarkerBuffer: SpaceGPUBuffer?
    private var surveyPinsBuffer: SpaceGPUBuffer?
    private var surveyLinesBuffer: SpaceGPUBuffer?
    private var sunBuffer: SpaceGPUBuffer?
    private var frustumBuffers: FrustumBuffers?
    /// 3-slot ring matching `MTKView`'s drawable count so in-flight frames aren't overwritten.
    private var frustumBufferPool: [FrustumBuffers?] = [nil, nil, nil]
    private var frustumPoolIndex: Int = 0
    private var meshBuildGeneration: UInt64 = 0
    private var inFlightMeshVariant: MeshColorVariant?
    nonisolated(unsafe) private var meshBuildTask: Task<Void, Never>?
    private var sceneBuildGeneration: UInt64 = 0
    nonisolated(unsafe) private var sceneBuildTask: Task<Void, Never>?
    private var pendingSceneRebuild: Bool = false
    private var pendingMeshVariant: MeshColorVariant?
    private var onMeshStatusChange: (@MainActor (String?) -> Void)?
    private var lastReportedMeshError: String?

    // Inputs
    private var time: Double?
    private var lastTimeBits: UInt64?
    private var glimpse: SpaceVideoGlimpse?
    private var lastComposedUpright: Bool = false
    private var lastGlimpseGeneration: UInt64 = 0
    private var videoRotationOverride: Int?
    private var effectiveShading: SpaceShadingMode = .clay
    private var cutCeiling: Bool = true
    private var showSurvey: Bool = true
    private var showSun: Bool = true
    private var isPlaying: Bool = false
    private var reduceMotion: Bool = false
    private var lastResetTrigger: Int?
    private var isEmpty: Bool = true
    private var isBackgrounded: Bool = false
    private var pendingForegroundRedraw: Bool = false
    nonisolated(unsafe) private var lifecycleObservers: [NSObjectProtocol] = []

    // Orbit camera state
    private var yaw: Float = heroYaw
    private var pitch: Float = heroPitch
    private var zoom: Float = heroZoom
    private var panOffset: SIMD3<Float> = .zero
    private var hasUserInteracted: Bool = false
    private var lastFrameTime: CFTimeInterval = 0

    // Smooth reset animation state
    private var isResetting: Bool = false
    private var resetStartTime: CFTimeInterval = 0
    private var resetStartYaw: Float = heroYaw
    private var resetStartPitch: Float = heroPitch
    private var resetStartZoom: Float = heroZoom
    private var resetStartPan: SIMD3<Float> = .zero

    // Bounded async probe when paused & scrubbing so freshly decoded AVPlayer frames appear.
    nonisolated(unsafe) private var glimpseRetryTask: Task<Void, Never>?

    deinit {
        glimpseRetryTask?.cancel()
        meshBuildTask?.cancel()
        sceneBuildTask?.cancel()
        let nc = NotificationCenter.default
        for token in lifecycleObservers {
            nc.removeObserver(token)
        }
    }

    nonisolated static func resolveShading(_ requested: SpaceShadingMode, for mesh: MeshData) -> SpaceShadingMode {
        switch requested {
        case .clay: .clay
        case .color: mesh.hasColors ? .color : .clay
        case .classes: mesh.hasClasses ? .classes : .clay
        case .wire: .wire
        }
    }

    private var spins: Bool {
        !isEmpty && !hasUserInteracted && !reduceMotion && !isResetting
    }

    private var effectivelyBackgrounded: Bool {
        isBackgrounded || UIApplication.shared.applicationState == .background
    }

    private var shouldRunContinuously: Bool {
        !isEmpty && !effectivelyBackgrounded && (spins || isPlaying || isResetting)
    }

    private var isTwoFingerActive: Bool {
        if let pinch = pinchGesture, pinch.state == .began || pinch.state == .changed {
            return true
        }
        if let pan = panGesture, pan.state == .began || pan.state == .changed {
            return true
        }
        return false
    }

    // MARK: - Lifecycle

    func attach(to view: MTKView) {
        self.view = view
        view.delegate = self

        let orbit = UIPanGestureRecognizer(target: self, action: #selector(handleOrbit(_:)))
        orbit.minimumNumberOfTouches = 1
        orbit.maximumNumberOfTouches = 1
        orbit.cancelsTouchesInView = true
        orbit.delegate = self
        view.addGestureRecognizer(orbit)
        orbitGesture = orbit

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.minimumNumberOfTouches = 2
        pan.maximumNumberOfTouches = 2
        pan.cancelsTouchesInView = true
        pan.delegate = self
        view.addGestureRecognizer(pan)
        panGesture = pan

        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        pinch.cancelsTouchesInView = true
        pinch.delegate = self
        view.addGestureRecognizer(pinch)
        pinchGesture = pinch

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        doubleTap.numberOfTouchesRequired = 1
        doubleTap.delegate = self
        view.addGestureRecognizer(doubleTap)
        doubleTapGesture = doubleTap

        isBackgrounded = (UIApplication.shared.applicationState == .background)
        installLifecycleObservers()
        if !effectivelyBackgrounded {
            ensurePipeline(for: view)
        }
    }

    func detach(from view: MTKView) {
        removeLifecycleObservers()
        glimpseRetryTask?.cancel()
        glimpseRetryTask = nil
        meshBuildGeneration &+= 1
        meshBuildTask?.cancel()
        meshBuildTask = nil
        inFlightMeshVariant = nil
        sceneBuildGeneration &+= 1
        sceneBuildTask?.cancel()
        sceneBuildTask = nil
        pendingSceneRebuild = false
        pendingMeshVariant = nil
        onMeshStatusChange = nil
        lastReportedMeshError = nil

        view.isPaused = true
        view.enableSetNeedsDisplay = false
        view.delegate = nil
        view.releaseDrawables()

        vertexMeshBuffer = nil
        classMeshBuffer = nil
        gridBuffer = nil
        originTickBuffer = nil
        tubeBuffer = nil
        shadowBuffer = nil
        startMarkerBuffer = nil
        surveyPinsBuffer = nil
        surveyLinesBuffer = nil
        sunBuffer = nil
        frustumBuffers = nil
        frustumBufferPool = [nil, nil, nil]
        frustumPoolIndex = 0
        mesh = MeshData()
        validPoses = []
        fingerprint = nil
        hasBuiltScene = false
        glimpse = nil

        if self.view === view {
            self.view = nil
        }
    }

    private func installLifecycleObservers() {
        removeLifecycleObservers()
        let nc = NotificationCenter.default
        let bg = nc.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleDidEnterBackground()
            }
        }
        let fg = nc.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleWillEnterForeground()
            }
        }
        let active = nc.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let wasSuspended = self.view.map { $0.isPaused && !$0.enableSetNeedsDisplay } ?? false
                if self.isBackgrounded || self.pendingForegroundRedraw || wasSuspended {
                    self.handleWillEnterForeground()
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

    private func handleDidEnterBackground() {
        isBackgrounded = true
        pendingForegroundRedraw = true
        glimpseRetryTask?.cancel()
        glimpseRetryTask = nil
        if let variant = inFlightMeshVariant {
            pendingMeshVariant = variant
        }
        meshBuildGeneration &+= 1
        meshBuildTask?.cancel()
        meshBuildTask = nil
        inFlightMeshVariant = nil
        if sceneBuildTask != nil {
            pendingSceneRebuild = true
        }
        sceneBuildGeneration &+= 1
        sceneBuildTask?.cancel()
        sceneBuildTask = nil
        lastFrameTime = 0
        view?.isPaused = true
        view?.enableSetNeedsDisplay = false
        view?.releaseDrawables()
    }

    private func handleWillEnterForeground() {
        isBackgrounded = false
        lastFrameTime = 0
        guard UIApplication.shared.applicationState != .background else {
            pendingForegroundRedraw = true
            return
        }
        pendingForegroundRedraw = false
        if let view {
            ensurePipeline(for: view)
            if let device = view.device, !isEmpty {
                let variant: MeshColorVariant = (effectiveShading == .classes) ? .classes : .vertex
                if pendingSceneRebuild {
                    pendingSceneRebuild = false
                    pendingMeshVariant = nil
                    rebuildScene(device: device, mesh: mesh, initialVariant: variant)
                    fingerprint = MeshFingerprint(mesh: mesh, colorVariant: variant)
                } else if pendingMeshVariant != nil {
                    pendingMeshVariant = nil
                    ensureMeshBuffer(device: device, mesh: mesh, variant: variant)
                    fingerprint = MeshFingerprint(mesh: mesh, colorVariant: variant)
                }
            }
        }
        syncLoopState(forceRedraw: true)
        scheduleGlimpseProbeIfNeeded()
    }

    private func reportMeshError(_ message: String?) {
        guard lastReportedMeshError != message else { return }
        lastReportedMeshError = message
        let callback = onMeshStatusChange
        Task { @MainActor in
            callback?(message)
        }
    }

    func apply(
        mesh: MeshData,
        time: Double?,
        glimpse: SpaceVideoGlimpse?,
        shading: SpaceShadingMode,
        cutCeiling: Bool,
        showSurvey: Bool,
        showSun: Bool,
        isPlaying: Bool,
        resetTrigger: Int,
        videoRotationOverride: Int?,
        reduceMotion: Bool,
        onMeshStatusChange: @escaping @MainActor (String?) -> Void,
        to view: MTKView
    ) {
        self.view = view
        self.onMeshStatusChange = onMeshStatusChange
        let inBackground = effectivelyBackgrounded
        if !inBackground {
            ensurePipeline(for: view)
        }

        var needsRedraw = false
        var shouldProbeGlimpse = false

        let resolved = Self.resolveShading(shading, for: mesh)
        let colorVariant: MeshColorVariant = (resolved == .classes) ? .classes : .vertex
        let nextFingerprint = MeshFingerprint(mesh: mesh, colorVariant: colorVariant)

        self.mesh = mesh
        self.isEmpty = mesh.isEmpty

        if let device = view.device, nextFingerprint != fingerprint {
            let geometryChanged = fingerprint.map { !nextFingerprint.matchesGeometry($0) } ?? true
            if inBackground {
                if geometryChanged {
                    pendingSceneRebuild = true
                } else {
                    pendingMeshVariant = colorVariant
                }
                pendingForegroundRedraw = true
            } else {
                pendingSceneRebuild = false
                pendingMeshVariant = nil
                if geometryChanged {
                    rebuildScene(device: device, mesh: mesh, initialVariant: colorVariant)
                } else {
                    ensureMeshBuffer(device: device, mesh: mesh, variant: colorVariant)
                }
                fingerprint = nextFingerprint
                needsRedraw = true
            }
        }

        if effectiveShading != resolved {
            effectiveShading = resolved
            needsRedraw = true
        }
        if self.cutCeiling != cutCeiling {
            self.cutCeiling = cutCeiling
            needsRedraw = true
        }
        if self.showSurvey != showSurvey {
            self.showSurvey = showSurvey
            needsRedraw = true
        }
        if self.showSun != showSun {
            self.showSun = showSun
            needsRedraw = true
        }

        let nextTimeBits = time?.bitPattern
        if lastTimeBits != nextTimeBits {
            lastTimeBits = nextTimeBits
            self.time = time
            needsRedraw = true
            shouldProbeGlimpse = true
        }

        let nextComposed = glimpse?.isComposedUpright ?? false
        let nextGeneration = glimpse?.generation ?? 0
        if self.glimpse !== glimpse
            || lastComposedUpright != nextComposed
            || lastGlimpseGeneration != nextGeneration {
            self.glimpse = glimpse
            lastComposedUpright = nextComposed
            lastGlimpseGeneration = nextGeneration
            needsRedraw = true
            shouldProbeGlimpse = true
        }

        if self.videoRotationOverride != videoRotationOverride {
            self.videoRotationOverride = videoRotationOverride
            needsRedraw = true
        }

        if self.isPlaying != isPlaying {
            self.isPlaying = isPlaying
            needsRedraw = true
            if !isPlaying {
                shouldProbeGlimpse = true
            }
        }

        if self.reduceMotion != reduceMotion {
            self.reduceMotion = reduceMotion
            if reduceMotion, isResetting {
                snapToHero()
            }
            needsRedraw = true
        }

        if let previousTrigger = lastResetTrigger {
            if previousTrigger != resetTrigger {
                lastResetTrigger = resetTrigger
                triggerReset()
                needsRedraw = true
            }
        } else {
            lastResetTrigger = resetTrigger
            needsRedraw = true
            shouldProbeGlimpse = true
        }

        syncLoopState(forceRedraw: needsRedraw)
        if shouldProbeGlimpse {
            scheduleGlimpseProbeIfNeeded()
        }
    }

    // MARK: - Pipeline & Buffer Management

    private func ensurePipeline(for view: MTKView) {
        guard let device = view.device else { return }
        if mainPipeline != nil, pipelineSampleCount == view.sampleCount { return }
        if pipelineFailed, pipelineSampleCount == view.sampleCount { return }

        assert(MemoryLayout<SpaceVertex>.stride == 56)
        assert(MemoryLayout<SpaceVertex>.alignment == 4)
        assert(MemoryLayout<SpaceUniforms>.stride == 192)
        assert(MemoryLayout<FilmQuadPayload>.stride == 128)

        pipelineSampleCount = view.sampleCount
        pipelineFailed = false

        guard let queue = commandQueue ?? device.makeCommandQueue(),
              let library = device.makeDefaultLibrary(),
              let vertFn = library.makeFunction(name: "space_vertex"),
              let fragFn = library.makeFunction(name: "space_fragment") else {
            pipelineFailed = true
            return
        }
        commandQueue = queue

        let desc = MTLRenderPipelineDescriptor()
        desc.label = "Witness.Space.Main"
        desc.vertexFunction = vertFn
        desc.fragmentFunction = fragFn
        desc.rasterSampleCount = view.sampleCount
        desc.depthAttachmentPixelFormat = view.depthStencilPixelFormat
        if let color = desc.colorAttachments[0] {
            color.pixelFormat = view.colorPixelFormat
            color.isBlendingEnabled = true
            color.rgbBlendOperation = .add
            color.alphaBlendOperation = .add
            color.sourceRGBBlendFactor = .sourceAlpha
            color.destinationRGBBlendFactor = .oneMinusSourceAlpha
            color.sourceAlphaBlendFactor = .one
            color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        }

        guard let builtMain = try? device.makeRenderPipelineState(descriptor: desc) else {
            pipelineFailed = true
            return
        }
        mainPipeline = builtMain

        if let filmVert = library.makeFunction(name: "space_film_vertex"),
           let filmFrag = library.makeFunction(name: "space_film_fragment") {
            desc.label = "Witness.Space.Film"
            desc.vertexFunction = filmVert
            desc.fragmentFunction = filmFrag
            filmPipeline = try? device.makeRenderPipelineState(descriptor: desc)
        }

        let depthDesc = MTLDepthStencilDescriptor()
        depthDesc.depthCompareFunction = .less
        depthDesc.isDepthWriteEnabled = true
        depthWrite = device.makeDepthStencilState(descriptor: depthDesc)

        depthDesc.depthCompareFunction = .lessEqual
        depthDesc.isDepthWriteEnabled = false
        depthReadOnly = device.makeDepthStencilState(descriptor: depthDesc)

        depthDesc.depthCompareFunction = .always
        depthDesc.isDepthWriteEnabled = false
        depthAlways = device.makeDepthStencilState(descriptor: depthDesc)
    }

    private func rebuildScene(device: MTLDevice, mesh: MeshData, initialVariant: MeshColorVariant) {
        let previousCenter = scene.center
        let previousRadius = scene.radius
        let hadPrevious = hasBuiltScene

        reportMeshError(nil)

        meshBuildGeneration &+= 1
        meshBuildTask?.cancel()
        meshBuildTask = nil
        inFlightMeshVariant = nil
        vertexMeshBuffer = nil
        classMeshBuffer = nil

        sceneBuildGeneration &+= 1
        sceneBuildTask?.cancel()
        sceneBuildTask = nil
        validPoses = []
        gridBuffer = nil
        originTickBuffer = nil
        tubeBuffer = nil
        shadowBuffer = nil
        startMarkerBuffer = nil
        surveyPinsBuffer = nil
        surveyLinesBuffer = nil
        sunBuffer = nil
        frustumBuffers = nil
        frustumBufferPool = [nil, nil, nil]
        frustumPoolIndex = 0

        ensureMeshBuffer(device: device, mesh: mesh, variant: initialVariant)

        let generation = sceneBuildGeneration
        sceneBuildTask = Task.detached(priority: .userInitiated) { [weak self] in
            var poses = mesh.poses.filter { $0.tHost.isFinite && SpaceMath.isFinite($0.transform) }
            if poses.count > 1 {
                var isSorted = true
                for i in 1..<poses.count where poses[i].tHost < poses[i - 1].tHost {
                    isSorted = false
                    break
                }
                if !isSorted {
                    poses.sort { $0.tHost < $1.tHost }
                }
            }
            guard !Task.isCancelled else { return }

            let validSurvey = mesh.surveyPoints.filter { SpaceMath.isFinite($0.position) }
            let computedMetrics = SpaceSceneMetrics.compute(mesh: mesh, validPoses: poses, validSurvey: validSurvey)
            guard !Task.isCancelled else { return }

            let grid = SpaceGeometryBuilder.buildGrid(device: device, metrics: computedMetrics)
            guard !Task.isCancelled else { return }

            let traj = SpaceGeometryBuilder.buildTrajectory(device: device, poses: poses, metrics: computedMetrics)
            guard !Task.isCancelled else { return }

            let survey = SpaceGeometryBuilder.buildSurvey(device: device, points: validSurvey, metrics: computedMetrics)
            guard !Task.isCancelled else { return }

            let sun: SpaceGPUBuffer?
            if let toSun = computedMetrics.sunToDir {
                sun = SpaceGeometryBuilder.buildSunArrow(device: device, toSun: toSun, metrics: computedMetrics)
            } else {
                sun = nil
            }
            guard !Task.isCancelled else { return }

            let finalPoses = poses
            let isNonEmpty = !mesh.isEmpty
            await MainActor.run { [weak self] in
                guard let self, self.sceneBuildGeneration == generation else { return }
                self.sceneBuildTask = nil
                self.validPoses = finalPoses
                self.scene = computedMetrics
                self.hasBuiltScene = isNonEmpty
                if !hadPrevious || simd_distance(previousCenter, computedMetrics.center) > max(previousRadius, computedMetrics.radius) * 2.0 {
                    self.panOffset = .zero
                }
                self.gridBuffer = grid.grid
                self.originTickBuffer = grid.originTick
                self.tubeBuffer = traj.tube
                self.shadowBuffer = traj.shadow
                self.startMarkerBuffer = traj.startMarker
                self.surveyPinsBuffer = survey.pins
                self.surveyLinesBuffer = survey.lines
                self.sunBuffer = sun
                self.frustumBuffers = nil
                self.frustumBufferPool = [nil, nil, nil]
                self.frustumPoolIndex = 0
                self.requestRedraw()
            }
        }
    }

    private func ensureMeshBuffer(device: MTLDevice, mesh: MeshData, variant: MeshColorVariant) {
        let evictOther = mesh.triangleCount > Self.dualCacheTriangleCap
        switch variant {
        case .vertex:
            if evictOther { classMeshBuffer = nil }
            if vertexMeshBuffer != nil {
                if inFlightMeshVariant == .classes {
                    meshBuildTask?.cancel()
                    meshBuildTask = nil
                    inFlightMeshVariant = nil
                }
                reportMeshError(nil)
                return
            }
        case .classes:
            if evictOther { vertexMeshBuffer = nil }
            if classMeshBuffer != nil {
                if inFlightMeshVariant == .vertex {
                    meshBuildTask?.cancel()
                    meshBuildTask = nil
                    inFlightMeshVariant = nil
                }
                reportMeshError(nil)
                return
            }
        }

        guard mesh.triangleCount > 0, mesh.vertices.count >= 3 else {
            reportMeshError(nil)
            return
        }
        if inFlightMeshVariant == variant, meshBuildTask != nil { return }

        meshBuildTask?.cancel()
        meshBuildGeneration &+= 1
        let generation = meshBuildGeneration
        inFlightMeshVariant = variant
        meshBuildTask = Task.detached(priority: .userInitiated) { [weak self] in
            let built = SpaceGeometryBuilder.buildMesh(device: device, mesh: mesh, variant: variant)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, self.meshBuildGeneration == generation else { return }
                self.meshBuildTask = nil
                self.inFlightMeshVariant = nil
                switch variant {
                case .vertex:
                    self.vertexMeshBuffer = built
                case .classes:
                    self.classMeshBuffer = built
                }
                if built == nil {
                    self.reportMeshError("Mesh preview unavailable (too large for available memory or contains no valid triangles).")
                } else {
                    self.reportMeshError(nil)
                }
                self.requestRedraw()
            }
        }
    }

    private func ensureFrustumBuffers(device: MTLDevice, pose: InterpolatedPose) -> FrustumBuffers {
        let corners = FrustumCorners.make(
            fx: pose.fx,
            fy: pose.fy,
            cx: pose.cx,
            cy: pose.cy,
            imageSize: mesh.imageSize,
            baseHalfSize: scene.frustumSize
        )
        let tolerance = max(1e-4, scene.frustumSize * 0.01)
        if let existing = frustumBuffers, existing.corners.isClose(to: corners, tolerance: tolerance) {
            return existing
        }
        let slot = frustumPoolIndex
        frustumPoolIndex = (frustumPoolIndex + 1) % frustumBufferPool.count
        let built = SpaceGeometryBuilder.buildFrustum(
            device: device,
            corners: corners,
            frustumSize: scene.frustumSize,
            tubeRadius: scene.tubeRadius,
            reusing: frustumBufferPool[slot]
        )
        frustumBufferPool[slot] = built
        frustumBuffers = built
        return built
    }

    // MARK: - Loop & Glimpse Scheduling

    private func syncLoopState(forceRedraw: Bool = false) {
        guard let view else { return }
        if effectivelyBackgrounded {
            if !view.isPaused {
                view.isPaused = true
            }
            if view.enableSetNeedsDisplay {
                view.enableSetNeedsDisplay = false
            }
            lastFrameTime = 0
            if forceRedraw {
                pendingForegroundRedraw = true
            }
            return
        }
        if shouldRunContinuously {
            if view.enableSetNeedsDisplay {
                view.enableSetNeedsDisplay = false
            }
            if view.isPaused {
                lastFrameTime = 0
                view.isPaused = false
            }
        } else {
            if !view.enableSetNeedsDisplay {
                view.enableSetNeedsDisplay = true
            }
            if !view.isPaused {
                view.isPaused = true
            }
            lastFrameTime = 0
            if forceRedraw {
                view.setNeedsDisplay()
            }
        }
    }

    private func requestRedraw() {
        guard let view else { return }
        if effectivelyBackgrounded {
            pendingForegroundRedraw = true
            return
        }
        if view.isPaused {
            view.setNeedsDisplay()
        }
    }

    private func scheduleGlimpseProbeIfNeeded() {
        glimpseRetryTask?.cancel()
        glimpseRetryTask = nil
        guard !isEmpty, !effectivelyBackgrounded, !shouldRunContinuously, let glimpse else { return }
        let expectedBits = lastTimeBits
        let expectedGeneration = lastGlimpseGeneration
        let targetTime = time
        glimpseRetryTask = Task { @MainActor [weak self, weak glimpse] in
            for delayMs in [60, 160, 320, 600] {
                try? await Task.sleep(for: .milliseconds(delayMs))
                guard !Task.isCancelled, let self, let view = self.view, let glimpse else { return }
                guard !self.effectivelyBackgrounded,
                      !self.shouldRunContinuously,
                      self.lastTimeBits == expectedBits,
                      self.lastGlimpseGeneration == expectedGeneration else { return }
                let queryTime: CMTime
                if let targetTime, targetTime.isFinite {
                    queryTime = CMTime(seconds: max(0, targetTime), preferredTimescale: 600)
                } else {
                    queryTime = glimpse.output.itemTime(forHostTime: CACurrentMediaTime())
                }
                if queryTime.isValid, queryTime.isNumeric,
                   glimpse.output.hasNewPixelBuffer(forItemTime: queryTime) {
                    view.setNeedsDisplay()
                    return
                }
            }
        }
    }

    // MARK: - Camera & Gestures

    private func currentOrbitRotation() -> simd_quatf {
        simd_quatf(angle: pitch, axis: SIMD3<Float>(1, 0, 0)) *
        simd_quatf(angle: yaw, axis: SIMD3<Float>(0, 1, 0))
    }

    private func beginUserInteraction() {
        hasUserInteracted = true
        isResetting = false
        syncLoopState()
        scheduleGlimpseProbeIfNeeded()
    }

    private func snapToHero() {
        yaw = Self.heroYaw
        pitch = Self.heroPitch
        zoom = Self.heroZoom
        panOffset = .zero
        isResetting = false
    }

    private func triggerReset() {
        hasUserInteracted = true
        if reduceMotion {
            snapToHero()
            syncLoopState(forceRedraw: true)
            return
        }
        let deltaYaw = (Self.heroYaw - yaw).remainder(dividingBy: Float.pi * 2.0)
        resetStartYaw = Self.heroYaw - deltaYaw
        yaw = resetStartYaw
        resetStartPitch = pitch
        resetStartZoom = zoom
        resetStartPan = panOffset

        let alreadyAtHero =
            abs(deltaYaw) < 1e-3 &&
            abs(pitch - Self.heroPitch) < 1e-3 &&
            abs(zoom - Self.heroZoom) < 1e-3 &&
            simd_length_squared(panOffset) < 1e-6
        if alreadyAtHero {
            snapToHero()
            syncLoopState(forceRedraw: true)
            return
        }

        resetStartTime = CACurrentMediaTime()
        isResetting = true
        syncLoopState()
    }

    private func cancelOrbitIfActive() {
        guard let orbit = orbitGesture,
              orbit.state == .began || orbit.state == .changed else { return }
        orbit.isEnabled = false
        orbit.isEnabled = true
    }

    @objc func handleOrbit(_ gesture: UIPanGestureRecognizer) {
        guard let view = gesture.view else { return }
        switch gesture.state {
        case .began:
            guard gesture.numberOfTouches == 1, !isTwoFingerActive else {
                gesture.setTranslation(.zero, in: view)
                return
            }
            beginUserInteraction()
            gesture.setTranslation(.zero, in: view)
        case .changed:
            guard gesture.numberOfTouches == 1, !isTwoFingerActive else {
                gesture.setTranslation(.zero, in: view)
                return
            }
            if !hasUserInteracted || isResetting {
                beginUserInteraction()
            }
            let delta = gesture.translation(in: view)
            gesture.setTranslation(.zero, in: view)
            guard delta.x.isFinite, delta.y.isFinite else { return }
            let minDim = min(view.bounds.width, view.bounds.height)
            let denom = min(180.0, max(120.0, minDim * 0.45))
            let sensitivity = Float(1.0 / denom)
            yaw += Float(delta.x) * sensitivity
            pitch = min(Self.maxPitch, max(Self.minPitch, pitch + Float(delta.y) * sensitivity))
            requestRedraw()
        default:
            gesture.setTranslation(.zero, in: view)
        }
    }

    @objc func handlePan(_ gesture: UIPanGestureRecognizer) {
        guard let view = gesture.view else { return }
        switch gesture.state {
        case .began:
            cancelOrbitIfActive()
            beginUserInteraction()
            gesture.setTranslation(.zero, in: view)
        case .changed:
            guard gesture.numberOfTouches == 2 else {
                gesture.setTranslation(.zero, in: view)
                return
            }
            if !hasUserInteracted || isResetting {
                beginUserInteraction()
            }
            let delta = gesture.translation(in: view)
            gesture.setTranslation(.zero, in: view)
            let bounds = view.bounds.size
            guard bounds.width > 1, bounds.height > 1,
                  delta.x.isFinite, delta.y.isFinite else { return }
            let aspect = Float(bounds.width / bounds.height)
            let fit = min(1.0, aspect)
            let yScale = 1.0 / tan(Self.halfFovY)
            let distance = (scene.radius / sin(Self.halfFovY)) / zoom
            let worldPerPoint = (2.0 * distance) / (Float(bounds.height) * yScale * fit)

            let invRot = currentOrbitRotation().inverse
            let camRight = invRot.act(SIMD3<Float>(1, 0, 0))
            let camUp = invRot.act(SIMD3<Float>(0, 1, 0))
            panOffset += (-camRight * Float(delta.x) + camUp * Float(delta.y)) * worldPerPoint

            let maxPan = scene.radius * 3.0
            let panLen = simd_length(panOffset)
            if panLen.isFinite, panLen > maxPan, panLen > 1e-6 {
                panOffset *= maxPan / panLen
            }
            requestRedraw()
        default:
            gesture.setTranslation(.zero, in: view)
        }
    }

    @objc func handlePinch(_ gesture: UIPinchGestureRecognizer) {
        switch gesture.state {
        case .began:
            cancelOrbitIfActive()
            beginUserInteraction()
            gesture.scale = 1.0
        case .changed:
            if !hasUserInteracted || isResetting {
                beginUserInteraction()
            }
            let factor = Float(gesture.scale)
            gesture.scale = 1.0
            guard factor.isFinite, factor > 0.01, factor < 100.0 else { return }
            zoom = min(Self.maxZoom, max(Self.minZoom, zoom * factor))
            requestRedraw()
        default:
            gesture.scale = 1.0
        }
    }

    @objc func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .ended else { return }
        triggerReset()
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if let orbit = orbitGesture, gestureRecognizer === orbit {
            return !isTwoFingerActive
        }
        return true
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        let isPinchA = pinchGesture != nil && gestureRecognizer === pinchGesture
        let isPinchB = pinchGesture != nil && otherGestureRecognizer === pinchGesture
        let isPanA = panGesture != nil && gestureRecognizer === panGesture
        let isPanB = panGesture != nil && otherGestureRecognizer === panGesture
        let isOrbitA = orbitGesture != nil && gestureRecognizer === orbitGesture
        let isOrbitB = orbitGesture != nil && otherGestureRecognizer === orbitGesture

        if (isPinchA && isPanB) || (isPanA && isPinchB) {
            return true
        }
        // Allow a 2-finger pinch/pan to take over cleanly if one finger landed slightly first.
        if (isOrbitA && (isPinchB || isPanB)) || (isOrbitB && (isPinchA || isPanA)) {
            return true
        }
        return false
    }

    // MARK: - MTKViewDelegate

    nonisolated func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        guard Thread.isMainThread else {
            Task { @MainActor [weak view] in view?.setNeedsDisplay() }
            return
        }
        MainActor.assumeIsolated {
            guard size.width >= 1, size.height >= 1 else { return }
            if self.effectivelyBackgrounded {
                self.pendingForegroundRedraw = true
            } else if view.isPaused {
                view.setNeedsDisplay()
            }
        }
    }

    nonisolated func draw(in view: MTKView) {
        guard Thread.isMainThread else {
            Task { @MainActor [weak view] in view?.setNeedsDisplay() }
            return
        }
        MainActor.assumeIsolated {
            self.render(in: view)
        }
    }

    // MARK: - Pose Sampling & Sun Placement

    private func samplePose(at secondsSinceStart: Double?) -> InterpolatedPose? {
        guard let first = validPoses.first else { return nil }
        guard validPoses.count > 1, let sec = secondsSinceStart, sec.isFinite else {
            return InterpolatedPose(
                transform: SpaceMath.orthonormalTransform(first.transform),
                fx: first.fx, fy: first.fy, cx: first.cx, cy: first.cy
            )
        }

        let target = first.tHost + sec
        if target <= first.tHost {
            return InterpolatedPose(
                transform: SpaceMath.orthonormalTransform(first.transform),
                fx: first.fx, fy: first.fy, cx: first.cx, cy: first.cy
            )
        }
        let last = validPoses[validPoses.count - 1]
        if target >= last.tHost {
            return InterpolatedPose(
                transform: SpaceMath.orthonormalTransform(last.transform),
                fx: last.fx, fy: last.fy, cx: last.cx, cy: last.cy
            )
        }

        var lo = 0
        var hi = validPoses.count - 1
        while lo + 1 < hi {
            let mid = (lo + hi) / 2
            if validPoses[mid].tHost <= target {
                lo = mid
            } else {
                hi = mid
            }
        }

        let a = validPoses[lo]
        let b = validPoses[hi]
        let dt = b.tHost - a.tHost
        guard dt > 1e-6 else {
            return InterpolatedPose(
                transform: SpaceMath.orthonormalTransform(a.transform),
                fx: a.fx, fy: a.fy, cx: a.cx, cy: a.cy
            )
        }

        let alpha = Float(min(max((target - a.tHost) / dt, 0.0), 1.0))
        let posA = SpaceMath.position(of: a.transform)
        let posB = SpaceMath.position(of: b.transform)
        let pos = simd_mix(posA, posB, SIMD3<Float>(repeating: alpha))
        let q0 = SpaceMath.unitQuaternion(from: a.transform)
        let q1 = SpaceMath.unitQuaternion(from: b.transform)
        let q = SpaceMath.slerpShortest(q0, q1, t: alpha)

        var mat = simd_float4x4(q)
        mat.columns.3 = SIMD4<Float>(pos, 1)

        let aValid = a.fx.isFinite && a.fy.isFinite && a.fx > 0 && a.fy > 0
        let bValid = b.fx.isFinite && b.fy.isFinite && b.fx > 0 && b.fy > 0
        let fx: Float
        let fy: Float
        let cx: Float
        let cy: Float
        if aValid, bValid {
            fx = a.fx + (b.fx - a.fx) * alpha
            fy = a.fy + (b.fy - a.fy) * alpha
            cx = a.cx + (b.cx - a.cx) * alpha
            cy = a.cy + (b.cy - a.cy) * alpha
        } else if aValid {
            fx = a.fx; fy = a.fy; cx = a.cx; cy = a.cy
        } else if bValid {
            fx = b.fx; fy = b.fy; cx = b.cx; cy = b.cy
        } else {
            fx = 0; fy = 0; cx = 0; cy = 0
        }

        return InterpolatedPose(transform: mat, fx: fx, fy: fy, cx: cx, cy: cy)
    }

    private func sunHoverPosition() -> SIMD3<Float> {
        guard let toSun = scene.sunToDir else { return scene.center }
        let visibleTopY: Float
        if scene.hasMesh {
            let activeCut = cutCeiling ? scene.cutY : SpaceMath.disabledLimit
            visibleTopY = min(scene.meshMaxY, activeCut)
        } else {
            visibleTopY = max(scene.poseMaxY, scene.ground + 1.2)
        }
        let desiredY = max(visibleTopY + scene.radius * 0.11, scene.center.y + scene.radius * 0.42)
        let clampedY = min(desiredY, scene.center.y + scene.radius * 0.72)
        let horizOffset = SIMD3<Float>(toSun.x, 0, toSun.z) * (scene.radius * 0.28)
        return SIMD3<Float>(scene.center.x, clampedY, scene.center.z) + horizOffset
    }

    private func filmUVs(for effectiveTurn: Int) -> (SIMD2<Float>, SIMD2<Float>, SIMD2<Float>, SIMD2<Float>) {
        let snapped = ((effectiveTurn + 45) / 90 * 90) % 360
        switch snapped {
        case 90:
            return (SIMD2(1, 0), SIMD2(1, 1), SIMD2(0, 1), SIMD2(0, 0))
        case 180:
            return (SIMD2(1, 1), SIMD2(0, 1), SIMD2(0, 0), SIMD2(1, 0))
        case 270:
            return (SIMD2(0, 1), SIMD2(0, 0), SIMD2(1, 0), SIMD2(1, 1))
        default:
            return (SIMD2(0, 0), SIMD2(1, 0), SIMD2(1, 1), SIMD2(0, 1))
        }
    }

    // MARK: - Frame Render

    private func render(in view: MTKView) {
        guard !effectivelyBackgrounded else {
            pendingForegroundRedraw = true
            view.isPaused = true
            view.enableSetNeedsDisplay = false
            return
        }
        let drawableSize = view.drawableSize
        guard drawableSize.width >= 1, drawableSize.height >= 1, let device = view.device else {
            return
        }

        ensurePipeline(for: view)
        if fingerprint == nil, !mesh.isEmpty {
            let variant: MeshColorVariant = (effectiveShading == .classes) ? .classes : .vertex
            rebuildScene(device: device, mesh: mesh, initialVariant: variant)
            fingerprint = MeshFingerprint(mesh: mesh, colorVariant: variant)
        }

        guard let mainPipeline,
              let depthWrite,
              let depthReadOnly,
              let depthAlways,
              let commandQueue else {
            return
        }

        let now = CACurrentMediaTime()
        var finishedReset = false
        if isResetting {
            let elapsed = max(0, now - resetStartTime)
            let u = min(1.0, Float(elapsed / Self.resetDuration))
            let inv = 1.0 - u
            let ease = 1.0 - inv * inv * inv * inv
            yaw = resetStartYaw + (Self.heroYaw - resetStartYaw) * ease
            pitch = resetStartPitch + (Self.heroPitch - resetStartPitch) * ease
            zoom = resetStartZoom + (Self.heroZoom - resetStartZoom) * ease
            panOffset = simd_mix(resetStartPan, .zero, SIMD3<Float>(repeating: ease))
            if u >= 1.0 {
                snapToHero()
                finishedReset = true
            }
        } else if spins, lastFrameTime > 0 {
            let dt = Float(min(0.1, max(0, now - lastFrameTime)))
            yaw += dt * Self.autoOrbitSpeed
        }
        lastFrameTime = now

        // Pull latest synced video frame for the 3D camera frustum.
        let filmTexture: MTLTexture?
        if let glimpse {
            let explicitTime: CMTime?
            if isPlaying {
                explicitTime = nil
            } else if let time, time.isFinite {
                explicitTime = CMTime(seconds: max(0, time), preferredTimescale: 600)
            } else {
                explicitTime = nil
            }
            let previous = glimpse.texture
            filmTexture = glimpse.refresh(device: device, explicitTime: explicitTime)
            if filmTexture !== previous {
                glimpseRetryTask?.cancel()
                glimpseRetryTask = nil
            }
        } else {
            filmTexture = nil
        }

        // Lock frustum pose to live AVPlayer host-time during playback when aligned with `time`.
        let poseTime: Double?
        if isPlaying, let glimpse {
            let itemTime = glimpse.output.itemTime(forHostTime: now)
            if itemTime.isValid, itemTime.isNumeric, itemTime.seconds.isFinite, itemTime.seconds >= 0 {
                if let time, time.isFinite {
                    poseTime = abs(itemTime.seconds - time) < 0.5 ? itemTime.seconds : time
                } else {
                    poseTime = itemTime.seconds
                }
            } else {
                poseTime = time
            }
        } else {
            poseTime = time
        }

        guard !effectivelyBackgrounded,
              let pass = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else {
            if effectivelyBackgrounded {
                pendingForegroundRedraw = true
            } else if finishedReset {
                syncLoopState(forceRedraw: true)
                scheduleGlimpseProbeIfNeeded()
            }
            return
        }

        // View-projection matrix (right-handed Y-up, Metal NDC Z in [0, 1]).
        let distance = (scene.radius / sin(Self.halfFovY)) / zoom
        let yScale = 1.0 / tan(Self.halfFovY)
        let aspect = Float(drawableSize.width / max(1.0, drawableSize.height))
        let fit = min(1.0, aspect)
        let nearPlane = max(0.02, min(0.1, distance * 0.015))
        let farPlane = max(nearPlane + 10.0, distance + scene.radius * 6.0 + 20.0)
        let proj = simd_float4x4(
            SIMD4<Float>(yScale * fit / aspect, 0, 0, 0),
            SIMD4<Float>(0, yScale * fit, 0, 0),
            SIMD4<Float>(0, 0, farPlane / (nearPlane - farPlane), -1),
            SIMD4<Float>(0, 0, (nearPlane * farPlane) / (nearPlane - farPlane), 0)
        )
        let target = scene.center + panOffset
        let orbitRot = currentOrbitRotation()
        let viewMat =
            SpaceMath.translation(SIMD3<Float>(0, 0, -distance)) *
            simd_float4x4(orbitRot) *
            SpaceMath.translation(-target)
        let viewProj = proj * viewMat
        let eyeWorld = target + orbitRot.inverse.act(SIMD3<Float>(0, 0, distance))

        let fadeStart = scene.radius * 1.08
        let fadeEnd = scene.radius * 1.65
        let activeCutY = cutCeiling ? scene.cutY : SpaceMath.disabledLimit
        let uniformStride = MemoryLayout<SpaceUniforms>.stride

        func makeUniforms(
            tint: SIMD4<Float>,
            shadeMode: Float,
            useVertexColor: Float = 0,
            cutY: Float = SpaceMath.disabledLimit,
            fades: Bool = false,
            model: simd_float4x4 = matrix_identity_float4x4
        ) -> SpaceUniforms {
            SpaceUniforms(
                viewProj: viewProj,
                model: model,
                tint: tint,
                params: SIMD4<Float>(
                    shadeMode,
                    cutY,
                    fades ? fadeStart : SpaceMath.disabledLimit,
                    fades ? fadeEnd : SpaceMath.disabledFadeEnd
                ),
                centerAndBg: SIMD4<Float>(scene.center.x, scene.center.y, scene.center.z, useVertexColor),
                bgColor: SpacePalette.bg
            )
        }

        func draw(_ gpu: SpaceGPUBuffer?, _ uniforms: SpaceUniforms) {
            guard let gpu, gpu.vertexCount > 0 else { return }
            var u = uniforms
            encoder.setVertexBuffer(gpu.buffer, offset: 0, index: 0)
            encoder.setVertexBytes(&u, length: uniformStride, index: 1)
            encoder.setFragmentBytes(&u, length: uniformStride, index: 1)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: gpu.vertexCount)
        }

        encoder.setRenderPipelineState(mainPipeline)
        encoder.setFrontFacing(.counterClockwise)

        // 1. Adaptive metric floor grid (drawn before opaque mesh without depth writes).
        encoder.setDepthStencilState(depthReadOnly)
        encoder.setCullMode(.none)
        draw(
            gridBuffer,
            makeUniforms(tint: .one, shadeMode: SpaceShadeCode.unlit, useVertexColor: 1, fades: true)
        )

        // 2. Room mesh (CCW front-facing, back-face culled for dollhouse visibility).
        let activeMeshBuffer = (effectiveShading == .classes) ? classMeshBuffer : vertexMeshBuffer
        if let activeMeshBuffer {
            encoder.setDepthStencilState(depthWrite)
            encoder.setCullMode(.back)
            let meshUniforms: SpaceUniforms
            switch effectiveShading {
            case .clay:
                meshUniforms = makeUniforms(
                    tint: SpacePalette.clay,
                    shadeMode: SpaceShadeCode.clay,
                    useVertexColor: 0,
                    cutY: activeCutY,
                    fades: true
                )
            case .color:
                meshUniforms = makeUniforms(
                    tint: .one,
                    shadeMode: SpaceShadeCode.vertexColor,
                    useVertexColor: 1,
                    cutY: activeCutY,
                    fades: true
                )
            case .classes:
                meshUniforms = makeUniforms(
                    tint: .one,
                    shadeMode: SpaceShadeCode.classes,
                    useVertexColor: 1,
                    cutY: activeCutY,
                    fades: true
                )
            case .wire:
                meshUniforms = makeUniforms(
                    tint: .one,
                    shadeMode: SpaceShadeCode.wire,
                    useVertexColor: 0,
                    cutY: activeCutY,
                    fades: true
                )
            }
            draw(activeMeshBuffer, meshUniforms)
        }

        // 3. Subtle origin X/Z axis tick & trajectory floor drop-shadow.
        encoder.setDepthStencilState(depthReadOnly)
        encoder.setCullMode(.none)
        draw(
            originTickBuffer,
            makeUniforms(tint: .one, shadeMode: SpaceShadeCode.unlit, useVertexColor: 1, fades: true)
        )
        draw(
            shadowBuffer,
            makeUniforms(tint: .one, shadeMode: SpaceShadeCode.unlit, useVertexColor: 1, fades: false)
        )

        // 4. 3D survey point pins & connecting measurement lines.
        if showSurvey, surveyPinsBuffer != nil || surveyLinesBuffer != nil {
            encoder.setCullMode(.back)
            encoder.setDepthStencilState(depthAlways)
            draw(
                surveyLinesBuffer,
                makeUniforms(tint: SIMD4<Float>(1, 1, 1, 0.22), shadeMode: SpaceShadeCode.unlit, useVertexColor: 1)
            )
            draw(
                surveyPinsBuffer,
                makeUniforms(tint: SIMD4<Float>(1, 1, 1, 0.28), shadeMode: SpaceShadeCode.unlit, useVertexColor: 1)
            )

            encoder.setDepthStencilState(depthReadOnly)
            draw(
                surveyLinesBuffer,
                makeUniforms(tint: .one, shadeMode: SpaceShadeCode.tube, useVertexColor: 1)
            )
            encoder.setDepthStencilState(depthWrite)
            draw(
                surveyPinsBuffer,
                makeUniforms(tint: .one, shadeMode: SpaceShadeCode.tube, useVertexColor: 1)
            )
        }

        // 5. Camera trajectory tube + start-point octahedron (0.30 x-ray + solid lit pass).
        if tubeBuffer != nil || startMarkerBuffer != nil {
            encoder.setCullMode(.back)
            encoder.setDepthStencilState(depthAlways)
            draw(
                tubeBuffer,
                makeUniforms(
                    tint: SIMD4<Float>(SpacePalette.tally.x, SpacePalette.tally.y, SpacePalette.tally.z, 0.30),
                    shadeMode: SpaceShadeCode.unlit
                )
            )
            draw(
                startMarkerBuffer,
                makeUniforms(
                    tint: SIMD4<Float>(SpacePalette.ink.x, SpacePalette.ink.y, SpacePalette.ink.z, 0.30),
                    shadeMode: SpaceShadeCode.unlit
                )
            )

            encoder.setDepthStencilState(depthWrite)
            draw(
                tubeBuffer,
                makeUniforms(tint: SpacePalette.tally, shadeMode: SpaceShadeCode.tube)
            )
            draw(
                startMarkerBuffer,
                makeUniforms(tint: SpacePalette.ink, shadeMode: SpaceShadeCode.tube)
            )
        }

        // 6. Sun direction vector arrow.
        if showSun, let sunBuffer {
            let sunModel = SpaceMath.translation(sunHoverPosition())
            encoder.setCullMode(.back)
            encoder.setDepthStencilState(depthAlways)
            draw(
                sunBuffer,
                makeUniforms(
                    tint: SIMD4<Float>(SpacePalette.warn.x, SpacePalette.warn.y, SpacePalette.warn.z, 0.26),
                    shadeMode: SpaceShadeCode.unlit,
                    model: sunModel
                )
            )
            encoder.setDepthStencilState(depthWrite)
            draw(
                sunBuffer,
                makeUniforms(tint: SpacePalette.warn, shadeMode: SpaceShadeCode.tube, model: sunModel)
            )
        }

        // 7. Moving camera frustum (synced video frame or translucent dark plane + pyramid + apex dot).
        if let sampled = samplePose(at: poseTime) {
            let frustum = ensureFrustumBuffers(device: device, pose: sampled)
            let pose = sampled.transform
            let corners = frustum.corners

            let camForward = SpaceMath.safeNormalize(
                -SIMD3<Float>(pose.columns.2.x, pose.columns.2.y, pose.columns.2.z),
                fallback: SIMD3<Float>(0, 0, -1)
            )
            let planeCenterLocal = (corners.c0 + corners.c1 + corners.c2 + corners.c3) * 0.25
            let planeCenterWorld4 = pose * SIMD4<Float>(planeCenterLocal, 1)
            let planeCenterWorld = SIMD3<Float>(planeCenterWorld4.x, planeCenterWorld4.y, planeCenterWorld4.z)
            let viewerInFront = simd_dot(eyeWorld - planeCenterWorld, camForward) > 0

            encoder.setDepthStencilState(depthAlways)

            let drawImagePlane = { [self] in
                encoder.setCullMode(.none)
                if let filmPipeline, let filmTexture, let glimpse {
                    let rawRotation = videoRotationOverride ?? mesh.videoRotationInFile
                    let effectiveTurn = glimpse.isComposedUpright
                        ? (((rawRotation % 360) + 360) % 360)
                        : 0
                    let uvs = filmUVs(for: effectiveTurn)
                    var payload = FilmQuadPayload(
                        p0: SIMD4<Float>(corners.c0, 0),
                        p1: SIMD4<Float>(corners.c1, 0),
                        p2: SIMD4<Float>(corners.c3, 0),
                        p3: SIMD4<Float>(corners.c2, 0),
                        uv0: SIMD4<Float>(uvs.0.x, uvs.0.y, 0, 0),
                        uv1: SIMD4<Float>(uvs.1.x, uvs.1.y, 0, 0),
                        uv2: SIMD4<Float>(uvs.3.x, uvs.3.y, 0, 0),
                        uv3: SIMD4<Float>(uvs.2.x, uvs.2.y, 0, 0)
                    )
                    var u = makeUniforms(tint: .one, shadeMode: SpaceShadeCode.unlit, model: pose)
                    encoder.setRenderPipelineState(filmPipeline)
                    encoder.setVertexBytes(&payload, length: MemoryLayout<FilmQuadPayload>.stride, index: 0)
                    encoder.setVertexBytes(&u, length: uniformStride, index: 1)
                    encoder.setFragmentTexture(filmTexture, index: 0)
                    encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                    encoder.setRenderPipelineState(mainPipeline)
                } else {
                    draw(
                        frustum.plane,
                        makeUniforms(tint: SpacePalette.frustumPlane, shadeMode: SpaceShadeCode.unlit, model: pose)
                    )
                }
            }

            let drawRays = {
                encoder.setCullMode(.back)
                draw(
                    frustum.rays,
                    makeUniforms(
                        tint: SIMD4<Float>(SpacePalette.ink.x, SpacePalette.ink.y, SpacePalette.ink.z, 0.90),
                        shadeMode: SpaceShadeCode.unlit,
                        model: pose
                    )
                )
            }

            let drawRim = {
                encoder.setCullMode(.back)
                draw(
                    frustum.rim,
                    makeUniforms(tint: SpacePalette.ink, shadeMode: SpaceShadeCode.unlit, model: pose)
                )
            }

            let drawApex = {
                encoder.setCullMode(.back)
                draw(
                    frustum.apex,
                    makeUniforms(tint: SpacePalette.tally, shadeMode: SpaceShadeCode.tube, model: pose)
                )
            }

            if viewerInFront {
                drawApex()
                drawRays()
                drawImagePlane()
                drawRim()
            } else {
                drawImagePlane()
                drawRim()
                drawRays()
                drawApex()
            }
        }

        encoder.endEncoding()
        guard !effectivelyBackgrounded else {
            pendingForegroundRedraw = true
            return
        }
        let committed = AppForegroundGate.withForegroundCommit {
            commandBuffer.present(drawable)
            commandBuffer.commit()
            return true
        } ?? false
        guard committed else {
            pendingForegroundRedraw = true
            return
        }

        if finishedReset {
            syncLoopState()
            scheduleGlimpseProbeIfNeeded()
        }
    }
}
