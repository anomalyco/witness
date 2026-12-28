import Foundation
import AVFoundation
import CoreGraphics
import CoreMedia
import ImageIO
import UniformTypeIdentifiers
import Compression
import simd

/// Errors thrown by `COLMAPExporter`.
enum COLMAPExportError: Error, LocalizedError, Equatable {
    case noPoses
    case noImageSource
    case noFramesExtracted
    case invalidDimensions(width: Int, height: Int)
    case imageEncodingFailed(String)

    var errorDescription: String? {
        switch self {
        case .noPoses: "No camera poses (path.csv) available for COLMAP export."
        case .noImageSource: "No scan keyframes or tracked video found for COLMAP export."
        case .noFramesExtracted: "Could not extract any usable frames for COLMAP export."
        case .invalidDimensions(let w, let h): "Invalid COLMAP image dimensions \(w)x\(h)."
        case .imageEncodingFailed(let name): "Failed to encode image \(name)."
        }
    }
}

/// Exports ARKit-tracked `.witness` scans/takes as a COLMAP + Nerfstudio/3DGS `.zip` package:
/// `images/frame_XXXX.jpg`, `sparse/0/{cameras,images,points3D}.txt`, `transforms.json`, and optional
/// `depths/frame_XXXX.png` (16-bit grayscale PNG in millimetres).
enum COLMAPExporter {
    private static let maxPoints3D = 100_000
    private static let maxVideoScoreCandidates = 4_000
    private static let scoreMaxDimension = 640
    private static let jpegQuality: Double = 0.92
    private static let maxDepthMatchDeltaS: Double = 0.25
    private static let maxPoseMatchDeltaS: Double = 0.15

    // MARK: - Pose Conversion & Metrics

    /// Converts an ARKit camera-to-world transform (Y-up, camera looks `-Z`, `+Y` up) into a
    /// COLMAP/OpenCV world-to-camera pose (`+X` right, `+Y` down, `+Z` forward):
    /// `R_cv = diag(1, -1, -1) * R_ar^T`, `t_cv = -R_cv * C_ar`.
    /// Returns unit quaternion `qvec = (qw, qx, qy, qz)` with `qw >= 0` (Shepperd's method).
    static func arkitToColmapPose(_ c2w: simd_float4x4) -> (qvec: SIMD4<Double>, tvec: SIMD3<Double>, rCV: simd_double3x3) {
        let col0 = SIMD3<Double>(Double(c2w.columns.0.x), Double(c2w.columns.0.y), Double(c2w.columns.0.z))
        let col1 = SIMD3<Double>(Double(c2w.columns.1.x), Double(c2w.columns.1.y), Double(c2w.columns.1.z))
        let col2 = SIMD3<Double>(Double(c2w.columns.2.x), Double(c2w.columns.2.y), Double(c2w.columns.2.z))
        let cAR = SIMD3<Double>(Double(c2w.columns.3.x), Double(c2w.columns.3.y), Double(c2w.columns.3.z))

        // Rows of R_ar^T are the columns of R_ar; left-multiplying by diag(1, -1, -1) negates rows 1 and 2.
        let rCV = simd_double3x3(rows: [col0, -col1, -col2])
        let tvec = -(rCV * cAR)
        let qvec = rotationMatrixToQuaternion(rCV)
        return (qvec: qvec, tvec: tvec, rCV: rCV)
    }

    /// Numerically stable Shepperd matrix-to-quaternion returning `(qw, qx, qy, qz)` with `qw >= 0` and unit norm.
    private static func rotationMatrixToQuaternion(_ r: simd_double3x3) -> SIMD4<Double> {
        // simd_double3x3 is column-major: mRC = r.columns.C[R].
        let m00 = r.columns.0.x, m01 = r.columns.1.x, m02 = r.columns.2.x
        let m10 = r.columns.0.y, m11 = r.columns.1.y, m12 = r.columns.2.y
        let m20 = r.columns.0.z, m21 = r.columns.1.z, m22 = r.columns.2.z

        let trace = m00 + m11 + m22
        var w: Double
        var x: Double
        var y: Double
        var z: Double

        if trace > 0.0 {
            let s = sqrt(trace + 1.0) * 2.0 // 4 * w
            guard s > 1e-12 else { return SIMD4<Double>(1, 0, 0, 0) }
            w = 0.25 * s
            x = (m21 - m12) / s
            y = (m02 - m20) / s
            z = (m10 - m01) / s
        } else if m00 > m11 && m00 > m22 {
            let s = sqrt(max(0.0, 1.0 + m00 - m11 - m22)) * 2.0 // 4 * x
            guard s > 1e-12 else { return SIMD4<Double>(1, 0, 0, 0) }
            w = (m21 - m12) / s
            x = 0.25 * s
            y = (m01 + m10) / s
            z = (m02 + m20) / s
        } else if m11 > m22 {
            let s = sqrt(max(0.0, 1.0 + m11 - m00 - m22)) * 2.0 // 4 * y
            guard s > 1e-12 else { return SIMD4<Double>(1, 0, 0, 0) }
            w = (m02 - m20) / s
            x = (m01 + m10) / s
            y = 0.25 * s
            z = (m12 + m21) / s
        } else {
            let s = sqrt(max(0.0, 1.0 + m22 - m00 - m11)) * 2.0 // 4 * z
            guard s > 1e-12 else { return SIMD4<Double>(1, 0, 0, 0) }
            w = (m10 - m01) / s
            x = (m02 + m20) / s
            y = (m12 + m21) / s
            z = 0.25 * s
        }

        var q = SIMD4<Double>(w, x, y, z)
        let len = simd_length(q)
        guard len.isFinite, len > 1e-12 else { return SIMD4<Double>(1, 0, 0, 0) }
        q /= len
        if q.x < 0.0 {
            q = -q
        }
        if q.x == 0.0 { q.x = 0.0 }
        return q
    }

    /// Computes variance of the 4-neighbor discrete Laplacian over interior pixels of an 8-bit luma image.
    static func laplacianVariance(luma: [UInt8], width: Int, height: Int) -> Double {
        guard width >= 3, height >= 3 else { return 0 }
        let (needed, ov) = width.multipliedReportingOverflow(by: height)
        guard !ov, luma.count >= needed else { return 0 }

        var sum: Int64 = 0
        var sumSq: Int64 = 0
        luma.withUnsafeBufferPointer { buf in
            for y in 1..<(height - 1) {
                let row = y * width
                for x in 1..<(width - 1) {
                    let i = row + x
                    let lap = Int64(buf[i - width])
                        + Int64(buf[i + width])
                        + Int64(buf[i - 1])
                        + Int64(buf[i + 1])
                        - 4 * Int64(buf[i])
                    sum += lap
                    sumSq += lap * lap
                }
            }
        }
        let n = Double((width - 2) * (height - 2))
        let mean = Double(sum) / n
        return max(0.0, Double(sumSq) / n - mean * mean)
    }

    /// Fits OpenCV radial distortion `(k1, k2)` (`p1 = p2 = 0`) by ordinary least squares from
    /// Apple's `AVCameraCalibrationData.lensDistortionLookupTable` (undistorted -> distorted relative
    /// radial magnification `m(r) ≈ k1 * r^2 + k2 * r^4`, where `r = r_px / f_ref`).
    static func fitRadialDistortion(
        table: [Double],
        fx: Double,
        fy: Double,
        refWidth: Double,
        refHeight: Double,
        centerX: Double,
        centerY: Double
    ) -> (k1: Double, k2: Double)? {
        guard table.count >= 4,
              fx.isFinite, fy.isFinite, fx > 0, fy > 0,
              refWidth.isFinite, refHeight.isFinite, refWidth > 0, refHeight > 0 else {
            return nil
        }
        let ocx = (centerX.isFinite && centerX > 0 && centerX < refWidth) ? centerX : refWidth * 0.5
        let ocy = (centerY.isFinite && centerY > 0 && centerY < refHeight) ? centerY : refHeight * 0.5
        let rMaxPx = hypot(max(ocx, refWidth - ocx), max(ocy, refHeight - ocy))
        let fRef = 0.5 * (fx + fy)
        guard rMaxPx > 0, fRef > 0 else { return nil }
        let rMaxNorm = rMaxPx / fRef

        var sAA = 0.0
        var sAB = 0.0
        var sBB = 0.0
        var sAY = 0.0
        var sBY = 0.0
        var used = 0
        let denom = Double(table.count - 1)

        for i in 1..<table.count {
            let y = table[i]
            guard y.isFinite else { continue }
            let r = (Double(i) / denom) * rMaxNorm
            let a = r * r
            let b = a * a
            sAA += a * a
            sAB += a * b
            sBB += b * b
            sAY += a * y
            sBY += b * y
            used += 1
        }
        guard used >= 3 else { return nil }
        let det = sAA * sBB - sAB * sAB
        guard det.isFinite, abs(det) > 1e-18 else { return nil }
        let k1 = (sBB * sAY - sAB * sBY) / det
        let k2 = (sAA * sBY - sAB * sAY) / det
        guard k1.isFinite, k2.isFinite, abs(k1) < 10.0, abs(k2) < 50.0 else { return nil }
        if abs(k1) < 1e-9 && abs(k2) < 1e-9 { return nil }
        return (k1, k2)
    }

    // MARK: - Sparse Model Writer

    /// Writes `sparse/0/cameras.txt`, `sparse/0/images.txt`, `sparse/0/points3D.txt`, and `transforms.json` into `dir`.
    static func writeSparseModel(
        to dir: URL,
        width: Int,
        height: Int,
        poses: [(filename: String, sample: CameraPoseSample, sharpness: Double)],
        distortionK1K2: (Double, Double)? = nil,
        mesh: MeshData? = nil
    ) throws {
        try writeSparseModelInternal(
            to: dir,
            width: width,
            height: height,
            poses: poses,
            distortionK1K2: distortionK1K2,
            mesh: mesh,
            depthFilenames: [:]
        )
    }

    private static func writeSparseModelInternal(
        to dir: URL,
        width: Int,
        height: Int,
        poses: [(filename: String, sample: CameraPoseSample, sharpness: Double)],
        distortionK1K2: (Double, Double)?,
        mesh: MeshData?,
        depthFilenames: [String: String]
    ) throws {
        guard width > 0, height > 0 else {
            throw COLMAPExportError.invalidDimensions(width: width, height: height)
        }
        guard !poses.isEmpty else {
            throw COLMAPExportError.noPoses
        }

        let sparseDir = dir.appending(path: "sparse/0", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: sparseDir, withIntermediateDirectories: true)

        let fallbackF = Double(max(width, height))
        func cleanIntrinsics(_ s: CameraPoseSample) -> (fx: Double, fy: Double, cx: Double, cy: Double) {
            let fx = (s.fx.isFinite && s.fx > 1) ? Double(s.fx) : fallbackF
            let fy = (s.fy.isFinite && s.fy > 1) ? Double(s.fy) : fx
            let cx = (s.cx.isFinite && s.cx > 0) ? Double(s.cx) : Double(width) * 0.5
            let cy = (s.cy.isFinite && s.cy > 0) ? Double(s.cy) : Double(height) * 0.5
            return (fx, fy, cx, cy)
        }

        let allK = poses.map { cleanIntrinsics($0.sample) }
        let n = Double(allK.count)
        let meanFx = allK.reduce(0.0) { $0 + $1.fx } / n
        let meanFy = allK.reduce(0.0) { $0 + $1.fy } / n
        let meanCx = allK.reduce(0.0) { $0 + $1.cx } / n
        let meanCy = allK.reduce(0.0) { $0 + $1.cy } / n

        let intrinsicsVary = allK.contains { k in
            abs(k.fx - meanFx) > 1.0 || abs(k.fy - meanFy) > 1.0
                || abs(k.cx - meanCx) > 1.0 || abs(k.cy - meanCy) > 1.0
        }

        let validDistortion: (Double, Double)? = {
            guard let d = distortionK1K2, d.0.isFinite, d.1.isFinite else { return nil }
            return d
        }()

        // 1. sparse/0/cameras.txt
        let cameraEntries: [(id: Int, fx: Double, fy: Double, cx: Double, cy: Double)]
        if intrinsicsVary {
            cameraEntries = allK.enumerated().map { (idx, k) in (idx + 1, k.fx, k.fy, k.cx, k.cy) }
        } else {
            cameraEntries = [(1, meanFx, meanFy, meanCx, meanCy)]
        }

        var camerasTxt = "# Camera list with one line of data per camera:\n"
        camerasTxt += "#   CAMERA_ID, MODEL, WIDTH, HEIGHT, PARAMS[]\n"
        camerasTxt += "# Number of cameras: \(cameraEntries.count)\n"
        for cam in cameraEntries {
            if let (k1, k2) = validDistortion {
                camerasTxt += String(
                    format: "%d OPENCV %d %d %.6f %.6f %.6f %.6f %.8f %.8f 0 0\n",
                    cam.id, width, height, cam.fx, cam.fy, cam.cx, cam.cy, k1, k2
                )
            } else {
                camerasTxt += String(
                    format: "%d PINHOLE %d %d %.6f %.6f %.6f %.6f\n",
                    cam.id, width, height, cam.fx, cam.fy, cam.cx, cam.cy
                )
            }
        }
        try Data(camerasTxt.utf8).write(to: sparseDir.appending(path: "cameras.txt"), options: .atomic)

        // 2. sparse/0/images.txt (strictly 2 lines per image: pose line + empty POINTS2D line)
        var imagesTxt = "# Image list with two lines of data per image:\n"
        imagesTxt += "#   IMAGE_ID, QW, QX, QY, QZ, TX, TY, TZ, CAMERA_ID, NAME\n"
        imagesTxt += "#   POINTS2D[] as (X, Y, POINT3D_ID)\n"
        imagesTxt += "# Number of images: \(poses.count), mean observations per image: 0\n"
        for (idx, item) in poses.enumerated() {
            let imageID = idx + 1
            let camID = intrinsicsVary ? (idx + 1) : 1
            let (q, t, _) = arkitToColmapPose(item.sample.transform)
            let name = item.filename.hasPrefix("images/") ? String(item.filename.dropFirst(7)) : item.filename
            imagesTxt += String(
                format: "%d %.9f %.9f %.9f %.9f %.6f %.6f %.6f %d ",
                imageID,
                SafeJSON.finite(q.x, fallback: 1),
                SafeJSON.finite(q.y),
                SafeJSON.finite(q.z),
                SafeJSON.finite(q.w),
                SafeJSON.finite(t.x),
                SafeJSON.finite(t.y),
                SafeJSON.finite(t.z),
                camID
            ) + "\(name)\n\n"
        }
        try Data(imagesTxt.utf8).write(to: sparseDir.appending(path: "images.txt"), options: .atomic)

        // 3. sparse/0/points3D.txt (sampled from mesh vertices with RGB colors)
        // The same points go into sparse_pc.ply (position and RGB only), so splat tools start from the scan.
        var pointLines = String()
        var pointCount = 0
        var plyBody = Data()
        if let mesh, !mesh.vertices.isEmpty {
            let totalV = mesh.vertices.count
            let hasColors = mesh.hasColors
            let target = min(totalV, maxPoints3D)
            pointLines.reserveCapacity(target * 48)
            plyBody.reserveCapacity(target * 15)
            for k in 0..<target {
                let vi = totalV <= maxPoints3D
                    ? k
                    : min(totalV - 1, Int((Double(k) * Double(totalV - 1) / Double(max(1, target - 1))).rounded()))
                let v = mesh.vertices[vi]
                guard v.x.isFinite, v.y.isFinite, v.z.isFinite else { continue }
                let c = hasColors ? mesh.colors[vi] : SIMD3<UInt8>(180, 180, 180)
                pointCount += 1
                pointLines += String(
                    format: "%d %.6f %.6f %.6f %u %u %u 0.0\n",
                    pointCount,
                    Double(v.x), Double(v.y), Double(v.z),
                    UInt32(c.x), UInt32(c.y), UInt32(c.z)
                )
                for value in [v.x, v.y, v.z] {
                    withUnsafeBytes(of: value.bitPattern.littleEndian) { plyBody.append(contentsOf: $0) }
                }
                plyBody.append(contentsOf: [c.x, c.y, c.z])
            }
        }
        var pointsTxt = "# 3D point list with one line of data per point:\n"
        pointsTxt += "#   POINT3D_ID, X, Y, Z, R, G, B, ERROR, TRACK[] as (IMAGE_ID, POINT2D_IDX)\n"
        pointsTxt += "# Number of points: \(pointCount), mean track length: 0\n"
        pointsTxt += pointLines
        try Data(pointsTxt.utf8).write(to: sparseDir.appending(path: "points3D.txt"), options: .atomic)
        if pointCount > 0 {
            let plyHeader = """
            ply
            format binary_little_endian 1.0
            element vertex \(pointCount)
            property float x
            property float y
            property float z
            property uchar red
            property uchar green
            property uchar blue
            end_header

            """
            try (Data(plyHeader.utf8) + plyBody).write(to: dir.appending(path: "sparse_pc.ply"), options: .atomic)
        }

        // 4. transforms.json (Nerfstudio / 3DGS format; 4x4 row-major ARKit/OpenGL camera-to-world)
        // Nerfstudio requires either every frame or no frame to carry depth_file_path.
        let hasAllDepths = !poses.isEmpty && poses.allSatisfy { item in
            let baseName = item.filename.hasPrefix("images/") ? String(item.filename.dropFirst(7)) : item.filename
            return depthFilenames[baseName] != nil
        }
        var framesJSON: [[String: Any]] = []
        framesJSON.reserveCapacity(poses.count)
        for (idx, item) in poses.enumerated() {
            let m = item.sample.transform
            let rowMajor: [[Double]] = [
                [Double(m.columns.0.x), Double(m.columns.1.x), Double(m.columns.2.x), Double(m.columns.3.x)],
                [Double(m.columns.0.y), Double(m.columns.1.y), Double(m.columns.2.y), Double(m.columns.3.y)],
                [Double(m.columns.0.z), Double(m.columns.1.z), Double(m.columns.2.z), Double(m.columns.3.z)],
                [0.0, 0.0, 0.0, 1.0],
            ]
            let filePath = item.filename.hasPrefix("images/") ? item.filename : "images/\(item.filename)"
            var entry: [String: Any] = [
                "file_path": filePath,
                "sharpness": SafeJSON.finite(item.sharpness),
                "transform_matrix": rowMajor,
            ]
            if intrinsicsVary {
                let k = allK[idx]
                entry["fl_x"] = k.fx
                entry["fl_y"] = k.fy
                entry["cx"] = k.cx
                entry["cy"] = k.cy
            }
            let baseName = item.filename.hasPrefix("images/") ? String(item.filename.dropFirst(7)) : item.filename
            if hasAllDepths, let depthName = depthFilenames[baseName] {
                entry["depth_file_path"] = "depths/\(depthName)"
            }
            framesJSON.append(entry)
        }

        var transforms: [String: Any] = [
            // Always OPENCV: some splat readers reject PINHOLE here. Zeros mean no known distortion.
            "camera_model": "OPENCV",
            "k1": validDistortion?.0 ?? 0.0,
            "k2": validDistortion?.1 ?? 0.0,
            "p1": 0.0,
            "p2": 0.0,
            "fl_x": meanFx,
            "fl_y": meanFy,
            "cx": meanCx,
            "cy": meanCy,
            "w": width,
            "h": height,
            "frames": framesJSON,
        ]
        if pointCount > 0 {
            transforms["ply_file_path"] = "sparse_pc.ply"
        }
        if hasAllDepths {
            transforms["depth_unit_scale_factor"] = 0.001
        }
        try SafeJSON.writeThrowing(transforms, to: dir.appending(path: "transforms.json"), pretty: true)
    }

    // MARK: - Full Bundle Export

    /// Builds a COLMAP / 3DGS dataset from `bundleURL` and returns the zipped `.zip` URL inside `outputDir`.
    static func export(
        bundleURL: URL,
        detail: RecordingDetail,
        mesh: MeshData,
        options: ExportOptions,
        outputDir: URL,
        progress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> URL {
        try Task.checkCancellation()
        let fm = FileManager.default
        try fm.createDirectory(at: outputDir, withIntermediateDirectories: true)

        let stem = bundleURL.deletingPathExtension().lastPathComponent
        let folderName = "Witness \(stem) COLMAP"
        let stageRoot = outputDir.appending(path: ".witness-stage-\(UUID().uuidString)", directoryHint: .isDirectory)
        let stageDir = stageRoot.appending(path: folderName, directoryHint: .isDirectory)
        let zipURL = outputDir.appending(path: "\(folderName).zip")
        try fm.createDirectory(at: stageDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stageRoot) }

        let imagesDir = stageDir.appending(path: "images", directoryHint: .isDirectory)
        try fm.createDirectory(at: imagesDir, withIntermediateDirectories: true)

        progress(0.05, "Reading camera poses")

        let scanPathURL = bundleURL.appending(path: "scan/path.csv")
        let takePathURL = bundleURL.appending(path: "take/path.csv")
        let scanPoses = fm.fileExists(atPath: scanPathURL.path) ? PathCSVReader.read(from: scanPathURL) : []
        let takePoses = fm.fileExists(atPath: takePathURL.path) ? PathCSVReader.read(from: takePathURL) : []

        let keyframesDir = bundleURL.appending(path: "scan/keyframes", directoryHint: .isDirectory)
        let keyframeCandidates = loadKeyframeCandidates(in: keyframesDir, poses: scanPoses)

        var exportedPoses: [(filename: String, sample: CameraPoseSample, sharpness: Double)] = []
        var imageWidth = 0
        var imageHeight = 0
        var usedScanSource = true

        if !keyframeCandidates.isEmpty {
            progress(0.15, "Scoring keyframes")
            let refSize = await referenceImageSize(
                bundleURL: bundleURL,
                detail: detail,
                mesh: mesh,
                preferScan: true
            )
            var scored: [ScoredCandidate<KeyframeCandidate>] = []
            scored.reserveCapacity(keyframeCandidates.count)

            for (idx, kf) in keyframeCandidates.enumerated() {
                try Task.checkCancellation()
                let sharpness: Double
                if let s = kf.precomputedSharpness, s.isFinite, s >= 0 {
                    sharpness = s
                } else if let cg = loadCGImage(from: kf.url, maxDimension: scoreMaxDimension),
                          let (luma, lw, lh) = extractLuma(from: cg, maxDim: scoreMaxDimension) {
                    sharpness = laplacianVariance(luma: luma, width: lw, height: lh)
                } else {
                    continue
                }
                scored.append(ScoredCandidate(sample: kf.sample, sharpness: sharpness, payload: kf))
                if idx % 10 == 0 {
                    let frac = 0.15 + 0.25 * Double(idx + 1) / Double(max(1, keyframeCandidates.count))
                    progress(frac, "Scoring keyframes (\(idx + 1)/\(keyframeCandidates.count))")
                }
            }

            let chosen = selectCandidates(
                scored,
                minSpacingM: options.colmapMinSpacingM,
                minAngleDeg: options.colmapMinAngleDeg,
                sharpnessPercentile: options.colmapSharpnessPercentile,
                maxFrames: options.colmapMaxFrames
            )

            progress(0.42, "Writing keyframe images")
            for (i, item) in chosen.enumerated() {
                try Task.checkCancellation()
                let filename = String(format: "frame_%04d.jpg", exportedPoses.count)
                let dstURL = imagesDir.appending(path: filename)
                guard let dims = writeKeyframeAsJPEG(from: item.payload.url, to: dstURL) else { continue }
                if imageWidth == 0 {
                    imageWidth = dims.width
                    imageHeight = dims.height
                } else if dims.width != imageWidth || dims.height != imageHeight {
                    // Keep uniform camera resolution inside a single COLMAP export.
                    try? fm.removeItem(at: dstURL)
                    continue
                }
                let hasExplicitRef = item.payload.hasInlineIntrinsics && item.payload.inlineRefSize != nil
                let scaledSample = scaleIntrinsicsIfNeeded(
                    item.sample,
                    fromRef: item.payload.hasInlineIntrinsics ? item.payload.inlineRefSize : refSize,
                    toWidth: dims.width,
                    toHeight: dims.height,
                    explicitRef: hasExplicitRef
                )
                exportedPoses.append((filename: filename, sample: scaledSample, sharpness: item.sharpness))
                let frac = 0.42 + 0.28 * Double(i + 1) / Double(max(1, chosen.count))
                progress(frac, "Writing images (\(i + 1)/\(chosen.count))")
            }
            usedScanSource = true
        } else {
            // Fall back to extracting unrotated raw frames from scan/room.mov or take/back.mov.
            let scanVideo = bundleURL.appending(path: "scan/room.mov")
            let takeVideo = bundleURL.appending(path: "take/back.mov")
            let videoURL: URL
            let sourcePoses: [CameraPoseSample]

            if fm.fileExists(atPath: scanVideo.path), !scanPoses.isEmpty {
                videoURL = scanVideo
                sourcePoses = scanPoses
                usedScanSource = true
            } else if fm.fileExists(atPath: takeVideo.path), !takePoses.isEmpty {
                videoURL = takeVideo
                sourcePoses = takePoses
                usedScanSource = false
            } else if let ref = detail.videos.first(where: {
                guard fm.fileExists(atPath: $0.url.path) else { return false }
                return ($0.id == "scan" && !scanPoses.isEmpty) || ($0.id == "back" && !takePoses.isEmpty)
            }) {
                videoURL = ref.url
                usedScanSource = (ref.id == "scan")
                sourcePoses = usedScanSource ? scanPoses : takePoses
            } else {
                let hasAnyVideo = fm.fileExists(atPath: scanVideo.path)
                    || fm.fileExists(atPath: takeVideo.path)
                    || detail.videos.contains(where: { ($0.id == "scan" || $0.id == "back") && fm.fileExists(atPath: $0.url.path) })
                if hasAnyVideo || (scanPoses.isEmpty && takePoses.isEmpty) {
                    throw COLMAPExportError.noPoses
                }
                throw COLMAPExportError.noImageSource
            }

            guard !sourcePoses.isEmpty else { throw COLMAPExportError.noPoses }

            let asset = AVURLAsset(url: videoURL)
            guard let track = try await asset.loadTracks(withMediaType: .video).first else {
                throw COLMAPExportError.noImageSource
            }
            let (naturalSize, timeRange, nominalFPS) = try await track.load(.naturalSize, .timeRange, .nominalFrameRate)
            let startS = timeRange.start.seconds.isFinite ? timeRange.start.seconds : 0.0
            let durS = timeRange.duration.seconds.isFinite ? max(0.0, timeRange.duration.seconds) : 0.0
            let t0 = sourcePoses[0].tHost

            let trackedPoses = filterByTracking(sourcePoses)
            let halfFrameTol = (nominalFPS.isFinite && nominalFPS > 0) ? min(0.05, 0.5 / Double(nominalFPS)) : 0.02
            let filteredPoses = durS > 0
                ? trackedPoses.filter { $0.tHost >= t0 - halfFrameTol && $0.tHost <= t0 + durS + halfFrameTol }
                : trackedPoses
            let maxFrames = max(1, options.colmapMaxFrames)
            let sharpPct = options.colmapSharpnessPercentile.isFinite
                ? min(max(options.colmapSharpnessPercentile, 0.0), 0.95)
                : 0.0
            let keepFrac = max(0.05, 1.0 - sharpPct)
            let desiredCandidates = Int((Double(maxFrames) * 1.5 / keepFrac).rounded(.up))
            let preCap = min(maxVideoScoreCandidates, max(desiredCandidates, maxFrames * 3, 60))
            let preselected = preselectSpacedPoses(
                filteredPoses,
                minSpacingM: max(0, options.colmapMinSpacingM) * 0.5,
                minAngleDeg: max(0, options.colmapMinAngleDeg) * 0.5,
                maxCount: preCap
            )

            func movieTime(for sample: CameraPoseSample) -> CMTime {
                let rel = max(0.0, sample.tHost - t0)
                let clamped = durS > 0.002 ? min(rel, durS - 0.001) : rel
                return CMTime(seconds: startS + clamped, preferredTimescale: 1_000_000)
            }

            // Pass 1: score sharpness on downscaled unrotated frames.
            let scoreGen = AVAssetImageGenerator(asset: asset)
            scoreGen.appliesPreferredTrackTransform = false
            scoreGen.maximumSize = CGSize(width: scoreMaxDimension, height: scoreMaxDimension)
            scoreGen.requestedTimeToleranceBefore = CMTime(seconds: 0.01, preferredTimescale: 1_000_000)
            scoreGen.requestedTimeToleranceAfter = CMTime(seconds: 0.01, preferredTimescale: 1_000_000)

            var scored: [ScoredCandidate<CMTime>] = []
            scored.reserveCapacity(preselected.count)
            for (idx, sample) in preselected.enumerated() {
                try Task.checkCancellation()
                let reqTime = movieTime(for: sample)
                guard let result = try? await scoreGen.image(at: reqTime),
                      let (luma, lw, lh) = extractLuma(from: result.image, maxDim: scoreMaxDimension) else {
                    continue
                }
                let sharpness = laplacianVariance(luma: luma, width: lw, height: lh)
                scored.append(ScoredCandidate(sample: sample, sharpness: sharpness, payload: reqTime))
                let frac = 0.12 + 0.30 * Double(idx + 1) / Double(max(1, preselected.count))
                progress(frac, "Scoring frames (\(idx + 1)/\(preselected.count))")
            }

            let chosen = selectCandidates(
                scored,
                minSpacingM: options.colmapMinSpacingM,
                minAngleDeg: options.colmapMinAngleDeg,
                sharpnessPercentile: options.colmapSharpnessPercentile,
                maxFrames: maxFrames
            )

            // Pass 2: extract full-resolution unrotated raw pixels matching path.csv intrinsics.
            let fullGen = AVAssetImageGenerator(asset: asset)
            fullGen.appliesPreferredTrackTransform = false
            fullGen.requestedTimeToleranceBefore = CMTime(seconds: 0.005, preferredTimescale: 1_000_000)
            fullGen.requestedTimeToleranceAfter = CMTime(seconds: 0.005, preferredTimescale: 1_000_000)

            let refSize = (naturalSize.width > 0 && naturalSize.height > 0) ? naturalSize : nil
            for (i, item) in chosen.enumerated() {
                try Task.checkCancellation()
                guard let result = try? await fullGen.image(at: item.payload) else { continue }
                let cg = result.image
                let w = cg.width
                let h = cg.height
                guard w > 0, h > 0 else { continue }
                if imageWidth == 0 {
                    imageWidth = w
                    imageHeight = h
                } else if w != imageWidth || h != imageHeight {
                    continue
                }
                let filename = String(format: "frame_%04d.jpg", exportedPoses.count)
                let dstURL = imagesDir.appending(path: filename)
                try writeJPEG(cg, to: dstURL, quality: jpegQuality)
                let scaledSample = scaleIntrinsicsIfNeeded(item.sample, fromRef: refSize, toWidth: w, toHeight: h)
                exportedPoses.append((filename: filename, sample: scaledSample, sharpness: item.sharpness))
                let frac = 0.42 + 0.28 * Double(i + 1) / Double(max(1, chosen.count))
                progress(frac, "Extracting frames (\(i + 1)/\(chosen.count))")
            }
        }

        guard !exportedPoses.isEmpty, imageWidth > 0, imageHeight > 0 else {
            throw COLMAPExportError.noFramesExtracted
        }

        // Optional 16-bit millimetre depth PNGs.
        var depthFilenames: [String: String] = [:]
        if options.includeDepthInColmap,
           let depthPair = findDepthStream(bundleURL: bundleURL, detail: detail, preferScan: usedScanSource) {
            let entries = DepthBufferReader.readIndex(csvURL: depthPair.csvURL)
            if !entries.isEmpty {
                progress(0.72, "Writing depth maps")
                let depthsDir = stageDir.appending(path: "depths", directoryHint: .isDirectory)
                var createdDepthsDir = false
                for (i, item) in exportedPoses.enumerated() {
                    try Task.checkCancellation()
                    guard let entry = nearestDepthEntry(in: entries, to: item.sample.tHost, maxDelta: maxDepthMatchDeltaS),
                          let raw = DepthBufferReader.decodeRaw(binURL: depthPair.binURL, entry: entry) else {
                        continue
                    }
                    let mm = decodeDepthMillimetres(raw: raw, entry: entry)
                    let png = encodeDepthPNG16(millimetres: mm, width: entry.width, height: entry.height)
                    if !createdDepthsDir {
                        try fm.createDirectory(at: depthsDir, withIntermediateDirectories: true)
                        createdDepthsDir = true
                    }
                    let depthName = (item.filename as NSString).deletingPathExtension + ".png"
                    try png.write(to: depthsDir.appending(path: depthName), options: .atomic)
                    depthFilenames[item.filename] = depthName
                    let frac = 0.72 + 0.13 * Double(i + 1) / Double(max(1, exportedPoses.count))
                    progress(frac, "Writing depth maps (\(i + 1)/\(exportedPoses.count))")
                }
            }
        }

        progress(0.86, "Writing COLMAP sparse model")
        let distortion = usedScanSource ? nil : loadDistortionK1K2(bundleURL: bundleURL, camera: "back")
        let exportMesh: MeshData? = {
            if !usedScanSource && !detail.scanSharesSpace {
                let hasScanMesh = fm.fileExists(atPath: bundleURL.appending(path: "scan/room_colored.ply").path)
                    || fm.fileExists(atPath: bundleURL.appending(path: "scan/room.obj").path)
                if hasScanMesh {
                    let takeOBJ = bundleURL.appending(path: "take/room.obj")
                    if fm.fileExists(atPath: takeOBJ.path),
                       let loaded = try? OBJExporter.read(from: takeOBJ),
                       !loaded.vertices.isEmpty {
                        return loaded
                    }
                    return nil
                }
            }
            return mesh.vertices.isEmpty ? nil : mesh
        }()
        try writeSparseModelInternal(
            to: stageDir,
            width: imageWidth,
            height: imageHeight,
            poses: exportedPoses,
            distortionK1K2: distortion,
            mesh: exportMesh,
            depthFilenames: depthFilenames
        )

        progress(0.92, "Compressing archive")
        let resultURL = try await ParcelExporter.zipDirectory(stageDir, to: zipURL)
        progress(1.0, "Done")
        return resultURL
    }

    // MARK: - Candidate Selection

    private struct ScoredCandidate<Payload> {
        let sample: CameraPoseSample
        let sharpness: Double
        let payload: Payload
    }

    private static func filterByTracking(_ poses: [CameraPoseSample]) -> [CameraPoseSample] {
        let normal = poses.filter { $0.tracking == 2 }
        if !normal.isEmpty { return normal }
        let limited = poses.filter { $0.tracking >= 1 }
        return limited.isEmpty ? poses : limited
    }

    private static func preselectSpacedPoses(
        _ poses: [CameraPoseSample],
        minSpacingM: Double,
        minAngleDeg: Double,
        maxCount: Int
    ) -> [CameraPoseSample] {
        guard !poses.isEmpty else { return [] }
        var kept: [CameraPoseSample] = [poses[0]]
        for p in poses.dropFirst() {
            if let last = kept.last, meetsSpacing(last.transform, p.transform, minSpacingM: minSpacingM, minAngleDeg: minAngleDeg) {
                kept.append(p)
            }
        }
        return evenSubsample(kept, maxCount: maxCount)
    }

    private static func selectCandidates<Payload>(
        _ candidates: [ScoredCandidate<Payload>],
        minSpacingM: Double,
        minAngleDeg: Double,
        sharpnessPercentile: Double,
        maxFrames: Int
    ) -> [ScoredCandidate<Payload>] {
        guard !candidates.isEmpty else { return [] }
        let cap = max(1, maxFrames)
        let pct = sharpnessPercentile.isFinite ? min(max(sharpnessPercentile, 0.0), 0.95) : 0.0

        // 1. Sharpness percentile filter (always retain at least min(3, count) sharpest frames).
        let sharpFiltered: [ScoredCandidate<Payload>]
        if pct > 0.0 && candidates.count > 3 {
            let sortedScores = candidates.map(\.sharpness).sorted()
            let idx = min(sortedScores.count - 1, max(0, Int((pct * Double(sortedScores.count)).rounded(.down))))
            let threshold = sortedScores[idx]
            let passing = candidates.filter { $0.sharpness >= threshold }
            let minKeep = min(3, candidates.count)
            if passing.count >= minKeep {
                sharpFiltered = passing
            } else {
                let topIndices = Set(
                    candidates.indices
                        .sorted { candidates[$0].sharpness > candidates[$1].sharpness }
                        .prefix(minKeep)
                )
                sharpFiltered = candidates.indices.filter { topIndices.contains($0) }.map { candidates[$0] }
            }
        } else {
            sharpFiltered = candidates
        }

        // 2. Baseline spacing & angular separation, replacing the last kept frame with a sharper neighbor in-cluster.
        let spacing = max(0.0, minSpacingM.isFinite ? minSpacingM : 0.0)
        let angle = max(0.0, minAngleDeg.isFinite ? minAngleDeg : 0.0)
        var spaced: [ScoredCandidate<Payload>] = []
        for c in sharpFiltered {
            guard let last = spaced.last else {
                spaced.append(c)
                continue
            }
            if meetsSpacing(last.sample.transform, c.sample.transform, minSpacingM: spacing, minAngleDeg: angle) {
                spaced.append(c)
            } else if c.sharpness > last.sharpness {
                // Only swap if the replacement still respects spacing from the preceding frame.
                if spaced.count < 2
                    || meetsSpacing(spaced[spaced.count - 2].sample.transform, c.sample.transform, minSpacingM: spacing, minAngleDeg: angle) {
                    spaced[spaced.count - 1] = c
                }
            }
        }

        // 3. Evenly subsample to maxFrames preserving trajectory coverage.
        return evenSubsample(spaced, maxCount: cap)
    }

    private static func meetsSpacing(
        _ a: simd_float4x4,
        _ b: simd_float4x4,
        minSpacingM: Double,
        minAngleDeg: Double
    ) -> Bool {
        if minSpacingM <= 0 && minAngleDeg <= 0 { return true }
        let pa = SIMD3<Double>(Double(a.columns.3.x), Double(a.columns.3.y), Double(a.columns.3.z))
        let pb = SIMD3<Double>(Double(b.columns.3.x), Double(b.columns.3.y), Double(b.columns.3.z))
        if minSpacingM > 0, simd_distance(pa, pb) >= minSpacingM { return true }
        if minAngleDeg > 0, rotationAngleDeg(a, b) >= minAngleDeg { return true }
        return false
    }

    private static func rotationAngleDeg(_ a: simd_float4x4, _ b: simd_float4x4) -> Double {
        let a0 = SIMD3<Double>(Double(a.columns.0.x), Double(a.columns.0.y), Double(a.columns.0.z))
        let a1 = SIMD3<Double>(Double(a.columns.1.x), Double(a.columns.1.y), Double(a.columns.1.z))
        let a2 = SIMD3<Double>(Double(a.columns.2.x), Double(a.columns.2.y), Double(a.columns.2.z))
        let b0 = SIMD3<Double>(Double(b.columns.0.x), Double(b.columns.0.y), Double(b.columns.0.z))
        let b1 = SIMD3<Double>(Double(b.columns.1.x), Double(b.columns.1.y), Double(b.columns.1.z))
        let b2 = SIMD3<Double>(Double(b.columns.2.x), Double(b.columns.2.y), Double(b.columns.2.z))
        let trace = simd_dot(a0, b0) + simd_dot(a1, b1) + simd_dot(a2, b2)
        let cosTheta = min(1.0, max(-1.0, (trace - 1.0) * 0.5))
        return acos(cosTheta) * 180.0 / .pi
    }

    private static func evenSubsample<T>(_ items: [T], maxCount: Int) -> [T] {
        guard items.count > maxCount, maxCount > 0 else { return items }
        if maxCount == 1 { return [items[0]] }
        var out: [T] = []
        out.reserveCapacity(maxCount)
        let last = Double(items.count - 1)
        let denom = Double(maxCount - 1)
        for i in 0..<maxCount {
            let idx = min(items.count - 1, max(0, Int((Double(i) * last / denom).rounded())))
            out.append(items[idx])
        }
        return out
    }

    // MARK: - Keyframe Discovery

    private struct KeyframeCandidate {
        let url: URL
        let sample: CameraPoseSample
        let precomputedSharpness: Double?
        let hasInlineIntrinsics: Bool
        let inlineRefSize: CGSize?
    }

    private static func loadKeyframeCandidates(in dir: URL, poses: [CameraPoseSample]) -> [KeyframeCandidate] {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else { return [] }

        let rootPath = dir.standardizedFileURL.resolvingSymlinksInPath().path
        let rootPrefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        let allowedExt: Set<String> = ["jpg", "jpeg", "png"]

        let metaURL = dir.appending(path: "keyframes.json")
        if let raw = try? Data(contentsOf: metaURL),
           let obj = try? JSONSerialization.jsonObject(with: raw) {
            let rows: [[String: Any]]
            if let arr = obj as? [[String: Any]] {
                rows = arr
            } else if let dict = obj as? [String: Any] {
                rows = (dict["keyframes"] as? [[String: Any]]) ?? (dict["frames"] as? [[String: Any]]) ?? []
            } else {
                rows = []
            }

            var out: [KeyframeCandidate] = []
            for (idx, row) in rows.enumerated() {
                guard let rawName = (row["file"] as? String)
                        ?? (row["filename"] as? String)
                        ?? (row["name"] as? String)
                        ?? (row["path"] as? String),
                      !rawName.isEmpty else { continue }
                let fileURL = dir.appending(path: (rawName as NSString).lastPathComponent)
                let resolved = fileURL.standardizedFileURL.resolvingSymlinksInPath().path
                guard resolved.hasPrefix(rootPrefix),
                      allowedExt.contains(fileURL.pathExtension.lowercased()),
                      fm.fileExists(atPath: fileURL.path) else { continue }

                let tHost = doubleValue(row["t_host"]) ?? doubleValue(row["tHost"]) ?? doubleValue(row["t"]) ?? doubleValue(row["timestamp"])
                let frameIdx = intValue(row["frame"]) ?? intValue(row["index"]) ?? idx
                let sharpness = doubleValue(row["sharpness"])

                let matchedPose: CameraPoseSample? = {
                    if let tHost, let p = nearestPose(in: poses, to: tHost) { return p }
                    if let p = poses.first(where: { $0.frame == frameIdx }) { return p }
                    return nil
                }()

                let inlineTransform = parseTransform(row["transform_c2w"] ?? row["transform"] ?? row["transform_matrix"] ?? row["pose"])
                let fx = doubleValue(row["fx"]).map(Float.init)
                let fy = doubleValue(row["fy"]).map(Float.init)
                let cx = doubleValue(row["cx"]).map(Float.init)
                let cy = doubleValue(row["cy"]).map(Float.init)
                let hasInlineK = (fx != nil && fy != nil && cx != nil && cy != nil)
                let inlineRefSize: CGSize? = {
                    guard let iw = doubleValue(row["width"]), let ih = doubleValue(row["height"]), iw > 0, ih > 0 else {
                        return nil
                    }
                    return CGSize(width: iw, height: ih)
                }()

                guard let transform = inlineTransform ?? matchedPose?.transform else { continue }
                let sample = CameraPoseSample(
                    frame: matchedPose?.frame ?? frameIdx,
                    tHost: tHost ?? matchedPose?.tHost ?? Double(idx),
                    transform: transform,
                    fx: fx ?? matchedPose?.fx ?? 0,
                    fy: fy ?? matchedPose?.fy ?? 0,
                    cx: cx ?? matchedPose?.cx ?? 0,
                    cy: cy ?? matchedPose?.cy ?? 0,
                    tracking: intValue(row["tracking"]) ?? matchedPose?.tracking ?? 2
                )
                out.append(KeyframeCandidate(
                    url: fileURL,
                    sample: sample,
                    precomputedSharpness: sharpness,
                    hasInlineIntrinsics: hasInlineK,
                    inlineRefSize: inlineRefSize
                ))
            }
            if !out.isEmpty {
                return out.sorted { $0.sample.tHost < $1.sample.tHost }
            }
        }

        // Fallback: match sorted image files in scan/keyframes/ against path.csv poses.
        guard !poses.isEmpty,
              let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) else {
            return []
        }
        let images = items
            .filter { allowedExt.contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !images.isEmpty else { return [] }

        let poseByFrame = Dictionary(poses.map { ($0.frame, $0) }, uniquingKeysWith: { first, _ in first })
        var out: [KeyframeCandidate] = []
        for (i, imgURL) in images.enumerated() {
            let digits = imgURL.deletingPathExtension().lastPathComponent.filter(\.isNumber)
            let matched: CameraPoseSample
            if let f = Int(digits), let p = poseByFrame[f] {
                matched = p
            } else if images.count == 1 {
                matched = poses[0]
            } else {
                let pi = min(poses.count - 1, Int((Double(i) * Double(poses.count - 1) / Double(images.count - 1)).rounded()))
                matched = poses[pi]
            }
            out.append(KeyframeCandidate(url: imgURL, sample: matched, precomputedSharpness: nil, hasInlineIntrinsics: false, inlineRefSize: nil))
        }
        return out
    }

    private static func parseTransform(_ any: Any?) -> simd_float4x4? {
        if let flat = any as? [Any], flat.count == 16 {
            let nums = flat.compactMap(doubleValue)
            guard nums.count == 16, nums.allSatisfy(\.isFinite) else { return nil }
            // Column-major (matching path.csv / simd_float4x4) unless bottom row is stored in 12..15 as [0,0,0,1]
            // while 3,7,11 hold non-zero translation.
            let isRowMajor = abs(nums[12]) < 1e-6 && abs(nums[13]) < 1e-6 && abs(nums[14]) < 1e-6
                && abs(nums[15] - 1.0) < 1e-4
                && (abs(nums[3]) > 1e-4 || abs(nums[7]) > 1e-4 || abs(nums[11]) > 1e-4)
            if isRowMajor {
                return simd_float4x4(rows: [
                    SIMD4<Float>(Float(nums[0]), Float(nums[1]), Float(nums[2]), Float(nums[3])),
                    SIMD4<Float>(Float(nums[4]), Float(nums[5]), Float(nums[6]), Float(nums[7])),
                    SIMD4<Float>(Float(nums[8]), Float(nums[9]), Float(nums[10]), Float(nums[11])),
                    SIMD4<Float>(Float(nums[12]), Float(nums[13]), Float(nums[14]), Float(nums[15])),
                ])
            }
            return simd_float4x4(columns: (
                SIMD4<Float>(Float(nums[0]), Float(nums[1]), Float(nums[2]), Float(nums[3])),
                SIMD4<Float>(Float(nums[4]), Float(nums[5]), Float(nums[6]), Float(nums[7])),
                SIMD4<Float>(Float(nums[8]), Float(nums[9]), Float(nums[10]), Float(nums[11])),
                SIMD4<Float>(Float(nums[12]), Float(nums[13]), Float(nums[14]), Float(nums[15]))
            ))
        }
        if let grid = any as? [[Any]], grid.count == 4 {
            var rows: [SIMD4<Float>] = []
            for r in grid {
                let nums = r.compactMap(doubleValue)
                guard nums.count == 4, nums.allSatisfy(\.isFinite) else { return nil }
                rows.append(SIMD4<Float>(Float(nums[0]), Float(nums[1]), Float(nums[2]), Float(nums[3])))
            }
            return simd_float4x4(rows: rows)
        }
        return nil
    }

    private static func nearestPose(
        in poses: [CameraPoseSample],
        to tHost: Double,
        maxDelta: Double = maxPoseMatchDeltaS
    ) -> CameraPoseSample? {
        guard !poses.isEmpty, tHost.isFinite else { return nil }
        var best = poses[0]
        var bestDt = abs(best.tHost - tHost)
        for p in poses.dropFirst() {
            let dt = abs(p.tHost - tHost)
            if dt < bestDt {
                bestDt = dt
                best = p
            }
        }
        return bestDt <= maxDelta ? best : nil
    }

    private static func referenceImageSize(
        bundleURL: URL,
        detail: RecordingDetail,
        mesh: MeshData,
        preferScan: Bool
    ) async -> CGSize? {
        let targetID = preferScan ? "scan" : "back"
        if let v = detail.videos.first(where: { $0.id == targetID }), v.width > 0, v.height > 0 {
            return CGSize(width: v.width, height: v.height)
        }
        let mov = bundleURL.appending(path: preferScan ? "scan/room.mov" : "take/back.mov")
        if FileManager.default.fileExists(atPath: mov.path),
           let track = try? await AVURLAsset(url: mov).loadTracks(withMediaType: .video).first,
           let size = try? await track.load(.naturalSize),
           size.width > 0, size.height > 0 {
            return size
        }
        if mesh.imageSize.width > 0, mesh.imageSize.height > 0 {
            return mesh.imageSize
        }
        return nil
    }

    private static func scaleIntrinsicsIfNeeded(
        _ sample: CameraPoseSample,
        fromRef ref: CGSize?,
        toWidth width: Int,
        toHeight height: Int,
        explicitRef: Bool = false
    ) -> CameraPoseSample {
        guard let ref, ref.width > 0, ref.height > 0 else { return sample }
        let rw = Double(ref.width)
        let rh = Double(ref.height)
        let tw = Double(width)
        let th = Double(height)
        guard abs(rw - tw) > 2.0 || abs(rh - th) > 2.0 else { return sample }
        if !explicitRef {
            // Only rescale if the principal point lies near the reference center and closer to it than to the target center.
            let cx = Double(sample.cx)
            let cy = Double(sample.cy)
            let refErrX = abs(cx - rw * 0.5) / rw
            let refErrY = abs(cy - rh * 0.5) / rh
            let tgtErrX = abs(cx - tw * 0.5) / tw
            let tgtErrY = abs(cy - th * 0.5) / th
            let nearRef = refErrX < 0.2 && refErrY < 0.2
            guard nearRef && max(refErrX, refErrY) < max(tgtErrX, tgtErrY) else { return sample }
        }

        var copy = sample
        let sx = Float(tw / rw)
        let sy = Float(th / rh)
        copy.fx *= sx
        copy.fy *= sy
        copy.cx *= sx
        copy.cy *= sy
        return copy
    }

    // MARK: - Lens Distortion Loading

    /// Distortion for the lens that filmed the source video. `nil` (written as zeros) for ARKit video,
    /// an unknown lens, or footage the phone already corrected, rather than applying the wrong lens.
    private static func loadDistortionK1K2(bundleURL: URL, camera: String) -> (Double, Double)? {
        guard let take = SafeJSON.readDictionary(from: bundleURL.appending(path: "take/info.json")),
              take["path"] as? String != "live",
              let source = (take["cameras"] as? [String: [String: Any]])?[camera],
              source["distortion_corrected"] as? Bool == false,
              (intValue(source["active_stabilization"]) ?? 0) == 0,
              let lens = source["type"] as? String,
              let root = SafeJSON.readDictionary(from: bundleURL.appending(path: "lenses.json")),
              let card = root[lens] as? [String: Any],
              let rawTable = card["distortion_table"] as? [Any] else { return nil }
        let table = rawTable.compactMap(doubleValue)
        guard table.count >= 4,
              let fx = doubleValue(card["fx"]),
              let fy = doubleValue(card["fy"]),
              let ref = card["reference"] as? [Any], ref.count >= 2,
              let refW = doubleValue(ref[0]),
              let refH = doubleValue(ref[1]) else { return nil }
        let center = card["distortion_center"] as? [Any]
        let ocx = center.flatMap { $0.count >= 2 ? doubleValue($0[0]) : nil } ?? (refW * 0.5)
        let ocy = center.flatMap { $0.count >= 2 ? doubleValue($0[1]) : nil } ?? (refH * 0.5)
        guard let fit = fitRadialDistortion(
            table: table,
            fx: fx,
            fy: fy,
            refWidth: refW,
            refHeight: refH,
            centerX: ocx,
            centerY: ocy
        ) else { return nil }
        return (fit.k1, fit.k2)
    }

    // MARK: - Image Helpers

    private static func loadCGImage(from url: URL, maxDimension: Int? = nil) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        if let maxDimension, maxDimension > 0 {
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: false,
                kCGImageSourceThumbnailMaxPixelSize: maxDimension,
                kCGImageSourceShouldCache: false,
            ]
            return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
        }
        return CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCache: false] as CFDictionary)
    }

    private static func writeKeyframeAsJPEG(from srcURL: URL, to dstURL: URL) -> (width: Int, height: Int)? {
        let ext = srcURL.pathExtension.lowercased()
        if ext == "jpg" || ext == "jpeg" {
            if let src = CGImageSourceCreateWithURL(srcURL as CFURL, nil),
               let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
               let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
               let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
               w > 0, h > 0 {
                let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
                if orientation == 1 {
                    try? FileManager.default.removeItem(at: dstURL)
                    if (try? FileManager.default.copyItem(at: srcURL, to: dstURL)) != nil {
                        return (w, h)
                    }
                }
            }
        }
        guard let cg = loadCGImage(from: srcURL), cg.width > 0, cg.height > 0 else { return nil }
        guard (try? writeJPEG(cg, to: dstURL, quality: jpegQuality)) != nil else { return nil }
        return (cg.width, cg.height)
    }

    private static func writeJPEG(_ image: CGImage, to url: URL, quality: Double) throws {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw COLMAPExportError.imageEncodingFailed(url.lastPathComponent)
        }
        let opts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(dest, image, opts as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw COLMAPExportError.imageEncodingFailed(url.lastPathComponent)
        }
    }

    private static func extractLuma(from image: CGImage, maxDim: Int) -> (bytes: [UInt8], width: Int, height: Int)? {
        let iw = image.width
        let ih = image.height
        guard iw >= 3, ih >= 3 else { return nil }
        let scale = min(1.0, Double(maxDim) / Double(max(iw, ih)))
        let w = max(3, Int((Double(iw) * scale).rounded()))
        let h = max(3, Int((Double(ih) * scale).rounded()))
        var buffer = [UInt8](repeating: 0, count: w * h)
        let ok = buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(
                    data: base,
                    width: w,
                    height: h,
                    bitsPerComponent: 8,
                    bytesPerRow: w,
                    space: CGColorSpaceCreateDeviceGray(),
                    bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        return ok ? (buffer, w, h) : nil
    }

    // MARK: - Depth Loading & Exact 16-bit Grayscale PNG

    private static func findDepthStream(
        bundleURL: URL,
        detail: RecordingDetail,
        preferScan: Bool
    ) -> (binURL: URL, csvURL: URL)? {
        let fm = FileManager.default
        let order = preferScan ? ["scan/room_depth", "take/room_depth"] : ["take/room_depth", "scan/room_depth"]
        for rel in order {
            let bin = bundleURL.appending(path: "\(rel).bin")
            let csv = bundleURL.appending(path: "\(rel).csv")
            if fm.fileExists(atPath: bin.path), fm.fileExists(atPath: csv.path) {
                return (bin, csv)
            }
        }
        for rel in order {
            if let s = detail.depthStreams.first(where: { $0.id == rel }),
               fm.fileExists(atPath: s.binURL.path), fm.fileExists(atPath: s.csvURL.path) {
                return (s.binURL, s.csvURL)
            }
        }
        return nil
    }

    private static func nearestDepthEntry(
        in entries: [DepthBufferReader.Entry],
        to tHost: Double,
        maxDelta: Double
    ) -> DepthBufferReader.Entry? {
        guard !entries.isEmpty else { return nil }
        var best: DepthBufferReader.Entry?
        var bestDt = maxDelta
        for e in entries {
            let dt = abs(e.tHost - tHost)
            if dt <= bestDt {
                bestDt = dt
                best = e
            }
        }
        return best
    }

    private static func decodeDepthMillimetres(raw: Data, entry: DepthBufferReader.Entry) -> [UInt16] {
        let count = entry.width * entry.height
        var out = [UInt16](repeating: 0, count: count)
        raw.withUnsafeBytes { ptr in
            guard let base = ptr.baseAddress else { return }
            switch entry.type {
            case .f16:
                guard ptr.count >= count * 2 else { return }
                for i in 0..<count {
                    let bits = UInt16(littleEndian: base.loadUnaligned(fromByteOffset: i * 2, as: UInt16.self))
                    let m = Float(Float16(bitPattern: bits))
                    if m.isFinite && m > 0.001 && m < 1000 {
                        out[i] = UInt16(min(65535.0, max(0.0, (m * 1000.0).rounded())))
                    }
                }
            case .f32:
                guard ptr.count >= count * 4 else { return }
                for i in 0..<count {
                    let bits = UInt32(littleEndian: base.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self))
                    let m = Float(bitPattern: bits)
                    if m.isFinite && m > 0.001 && m < 1000 {
                        out[i] = UInt16(min(65535.0, max(0.0, (m * 1000.0).rounded())))
                    }
                }
            case .u8:
                guard ptr.count >= count else { return }
                for i in 0..<count {
                    let v = base.loadUnaligned(fromByteOffset: i, as: UInt8.self)
                    out[i] = UInt16(v)
                }
            }
        }
        return out
    }

    /// Encodes a row-major `UInt16` buffer (e.g. depth in millimetres) as an exact, un-color-managed
    /// 16-bit big-endian grayscale PNG (color type 0, bit depth 16).
    static func encodeDepthPNG16(millimetres: [UInt16], width: Int, height: Int) -> Data {
        precondition(width > 0 && height > 0 && millimetres.count == width * height)

        // Build filtered scanlines (filter type 0 = None, big-endian UInt16 samples).
        let rowStride = 1 + width * 2
        var raw = [UInt8](repeating: 0, count: height * rowStride)
        for y in 0..<height {
            let dstRow = y * rowStride
            raw[dstRow] = 0
            let srcRow = y * width
            for x in 0..<width {
                let v = millimetres[srcRow + x]
                raw[dstRow + 1 + x * 2] = UInt8((v >> 8) & 0xFF)
                raw[dstRow + 2 + x * 2] = UInt8(v & 0xFF)
            }
        }

        let zlib = zlibCompress(raw)

        var png = Data()
        png.reserveCapacity(8 + 25 + 12 + zlib.count + 12)
        png.append(contentsOf: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

        var ihdr = Data(capacity: 13)
        appendUInt32BE(UInt32(width), to: &ihdr)
        appendUInt32BE(UInt32(height), to: &ihdr)
        ihdr.append(contentsOf: [16, 0, 0, 0, 0]) // bitDepth=16, grayscale, deflate, adaptive, non-interlaced
        appendPNGChunk(type: [0x49, 0x48, 0x44, 0x52], payload: ihdr, to: &png) // IHDR
        appendPNGChunk(type: [0x49, 0x44, 0x41, 0x54], payload: zlib, to: &png) // IDAT
        appendPNGChunk(type: [0x49, 0x45, 0x4E, 0x44], payload: Data(), to: &png) // IEND
        return png
    }

    private static func zlibCompress(_ input: [UInt8]) -> Data {
        var out = Data()
        // RFC 1950 zlib header: CMF=0x78 (deflate, 32K window), FLG=0x9C (default, check bits divisible by 31).
        out.append(contentsOf: [0x78, 0x9C])

        let dstCap = max(64, input.count + input.count / 16 + 64)
        var compressed = [UInt8](repeating: 0, count: dstCap)
        let scratchSize = max(1, compression_encode_scratch_buffer_size(COMPRESSION_ZLIB))
        let scratch = UnsafeMutablePointer<UInt8>.allocate(capacity: scratchSize)
        defer { scratch.deallocate() }

        let written: Int = input.withUnsafeBufferPointer { src in
            compressed.withUnsafeMutableBufferPointer { dst in
                guard let sp = src.baseAddress, let dp = dst.baseAddress, !input.isEmpty else { return 0 }
                return compression_encode_buffer(dp, dstCap, sp, input.count, scratch, COMPRESSION_ZLIB)
            }
        }

        if written > 0 {
            out.append(contentsOf: compressed[0..<written])
        } else {
            // Fallback: uncompressed RFC 1951 stored deflate blocks.
            var offset = 0
            while offset < input.count || input.isEmpty {
                let blockLen = min(65_535, input.count - offset)
                let isFinal = (offset + blockLen) >= input.count
                out.append(isFinal ? 0x01 : 0x00)
                let len16 = UInt16(blockLen)
                let nlen16 = ~len16
                out.append(UInt8(len16 & 0xFF))
                out.append(UInt8((len16 >> 8) & 0xFF))
                out.append(UInt8(nlen16 & 0xFF))
                out.append(UInt8((nlen16 >> 8) & 0xFF))
                if blockLen > 0 {
                    out.append(contentsOf: input[offset..<(offset + blockLen)])
                }
                offset += blockLen
                if isFinal { break }
            }
        }

        appendUInt32BE(adler32(input), to: &out)
        return out
    }

    private static func adler32(_ bytes: [UInt8]) -> UInt32 {
        let mod: UInt32 = 65_521
        var s1: UInt32 = 1
        var s2: UInt32 = 0
        var i = 0
        while i < bytes.count {
            let end = min(bytes.count, i + 5552)
            while i < end {
                s1 += UInt32(bytes[i])
                s2 += s1
                i += 1
            }
            s1 %= mod
            s2 %= mod
        }
        return (s2 << 16) | s1
    }

    private static let crcTable: [UInt32] = {
        (0..<256).map { n -> UInt32 in
            var c = UInt32(n)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1)
            }
            return c
        }
    }()

    private static func appendPNGChunk(type: [UInt8], payload: Data, to out: inout Data) {
        appendUInt32BE(UInt32(payload.count), to: &out)
        out.append(contentsOf: type)
        out.append(payload)
        var crc: UInt32 = 0xFFFFFFFF
        for b in type {
            crc = crcTable[Int((crc ^ UInt32(b)) & 0xFF)] ^ (crc >> 8)
        }
        payload.withUnsafeBytes { raw in
            for b in raw {
                crc = crcTable[Int((crc ^ UInt32(b)) & 0xFF)] ^ (crc >> 8)
            }
        }
        appendUInt32BE(crc ^ 0xFFFFFFFF, to: &out)
    }

    private static func appendUInt32BE(_ v: UInt32, to data: inout Data) {
        data.append(UInt8((v >> 24) & 0xFF))
        data.append(UInt8((v >> 16) & 0xFF))
        data.append(UInt8((v >> 8) & 0xFF))
        data.append(UInt8(v & 0xFF))
    }

    private static func doubleValue(_ any: Any?) -> Double? {
        guard let any else { return nil }
        if type(of: any) == Bool.self { return nil }
        if let n = any as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
        if let d = any as? Double { return d.isFinite ? d : nil }
        if let f = any as? Float { return f.isFinite ? Double(f) : nil }
        if let n = any as? NSNumber {
            let d = n.doubleValue
            return d.isFinite ? d : nil
        }
        if let s = any as? String, let d = Double(s), d.isFinite { return d }
        return nil
    }

    private static func intValue(_ any: Any?) -> Int? {
        guard let any else { return nil }
        if type(of: any) == Bool.self { return nil }
        if let n = any as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
        if let i = any as? Int { return i }
        if let n = any as? NSNumber {
            return n.intValue
        }
        if let s = any as? String { return Int(s) }
        return nil
    }
}
