import Testing
import Foundation
import ModelIO
import simd
@testable import Witness

@Suite("Exporters: OBJ, PLY, GLB, USDZ, COLMAP, EXR, HDR & HDRIStitcher")
struct ExporterTests {
    private func makeTempDir() throws -> URL {
        let u = FileManager.default.temporaryDirectory.appending(path: "witness-exp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    private func sampleMesh() -> MeshData {
        var m = MeshData()
        m.vertices = [
            SIMD3(-1.0, 0.0, -0.5),
            SIMD3( 1.5, 0.0, -0.5),
            SIMD3( 1.5, 2.0,  0.5),
            SIMD3(-1.0, 2.0,  0.5),
        ]
        m.normals = [
            SIMD3(0, -0.4472136, 0.8944272),
            SIMD3(0, -0.4472136, 0.8944272),
            SIMD3(0, -0.4472136, 0.8944272),
            SIMD3(0, -0.4472136, 0.8944272),
        ]
        m.colors = [SIMD3(255, 40, 20), SIMD3(20, 220, 80), SIMD3(30, 90, 240), SIMD3(200, 200, 200)]
        m.confidence = [2, 2, 1, 0]
        m.indices = [0, 1, 2, 0, 2, 3]
        m.faceClasses = [1, 4]
        m.poses = Array(StudioSceneRenderer.makeCurvedPoses(count: 4).prefix(4))
        return m
    }

    @Test("OBJ writes trailing newline and OBJReader ignores vn/vt when counting vertices")
    func objRoundTrip() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "room.obj")
        let mesh = sampleMesh()
        try OBJExporter.write(mesh, to: url, includeNormals: true, includeColors: true, includeGroups: true)
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(text.hasSuffix("\n"))

        let back = try OBJExporter.read(from: url)
        #expect(back.vertices.count == 4)
        #expect(back.triangleCount == 2)

        // Explicit OBJ with vt, vn, vp and f v/vt/vn!
        let tricky = dir.appending(path: "tricky.obj")
        let raw = """
        # test
        v 0 0 0
        vt 0.0 0.0
        vn 0 1 0
        vp 0.5 0.5
        v 1 0 0
        vt 1.0 0.0
        vn 0 1 0
        v 0 0 1
        vt 0.0 1.0
        vn 0 1 0
        f 1/1/1 2/2/2 3/3/3

        """
        try Data(raw.utf8).write(to: tricky)
        let parsed = try OBJExporter.read(from: tricky)
        #expect(parsed.vertices.count == 3)
        #expect(parsed.triangleCount == 1)
    }

    @Test("PLY binary LE and ASCII round-trip vertices, normals, colors, confidence, and classes")
    func plyRoundTrip() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let mesh = sampleMesh()

        for ascii in [false, true] {
            let url = dir.appending(path: ascii ? "a.ply" : "b.ply")
            try PLYExporter.write(mesh, to: url, ascii: ascii)
            let back = try PLYExporter.read(from: url)
            #expect(back.vertices.count == 4)
            #expect(back.indices == mesh.indices)
            #expect(back.colors == mesh.colors)
            #expect(back.confidence == mesh.confidence)
            #expect(simd_distance(back.vertices[2], mesh.vertices[2]) < 1e-5)
            #expect(back.faceClasses == mesh.faceClasses)
        }
    }

    @Test("GLB header, version 2, 4-byte alignment, JSON/BIN chunks, and exact POSITION min/max")
    func glbValidation() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "room.glb")
        try GLBExporter.write(sampleMesh(), to: url, includeCameras: true)
        let d = try Data(contentsOf: url)
        #expect(d.count >= 28 && d.count % 4 == 0)

        func u32(_ off: Int) -> UInt32 {
            d[off..<(off + 4)].enumerated().reduce(UInt32(0)) { $0 | (UInt32($1.element) << ($1.offset * 8)) }
        }
        #expect(u32(0) == 0x46546C67) // "glTF"
        #expect(u32(4) == 2)
        #expect(u32(8) == UInt32(d.count))

        let jsonLen = Int(u32(12))
        #expect(jsonLen % 4 == 0)
        #expect(u32(16) == 0x4E4F534A) // "JSON"
        let jsonData = d.subdata(in: 20..<(20 + jsonLen))
        let json = try #require(try JSONSerialization.jsonObject(with: jsonData) as? [String: Any])

        let binOff = 20 + jsonLen
        let binLen = Int(u32(binOff))
        #expect(binLen % 4 == 0)
        #expect(u32(binOff + 4) == 0x004E4942) // "BIN\0"
        #expect(binOff + 8 + binLen == d.count)

        let meshes = try #require(json["meshes"] as? [[String: Any]])
        let prims = try #require(meshes.first?["primitives"] as? [[String: Any]])
        let attrs = try #require(prims.first?["attributes"] as? [String: Int])
        let posIdx = try #require(attrs["POSITION"])
        let accessors = try #require(json["accessors"] as? [[String: Any]])
        let posAcc = accessors[posIdx]
        let mn = try #require(posAcc["min"] as? [Double])
        let mx = try #require(posAcc["max"] as? [Double])
        #expect(abs(mn[0] - (-1.0)) < 1e-5 && abs(mn[1] - 0.0) < 1e-5 && abs(mn[2] - (-0.5)) < 1e-5)
        #expect(abs(mx[0] - 1.5) < 1e-5 && abs(mx[1] - 2.0) < 1e-5 && abs(mx[2] - 0.5) < 1e-5)
    }

    @Test("USDZ exports and loads back cleanly via MDLAsset")
    func usdzRoundTrip() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "room.usdz")
        try USDZExporter.write(sampleMesh(), to: url)
        let sz = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue ?? 0
        #expect(sz > 0)
        let asset = MDLAsset(url: url)
        asset.loadTextures()
        let raw = try Data(contentsOf: url)
        #expect(Array(raw.prefix(4)) == [0x50, 0x4B, 0x03, 0x04])
        let nameLen = Int(raw[26]) | (Int(raw[27]) << 8)
        let extraLen = Int(raw[28]) | (Int(raw[29]) << 8)
        #expect((30 + nameLen + extraLen) % 64 == 0, "USDZ payload must be 64-byte aligned")
        let meshes = asset.childObjects(of: MDLMesh.self)
        #expect(!meshes.isEmpty)
        #expect((meshes.first as? MDLMesh)?.vertexCount ?? 0 >= 4)
    }

    @Test("COLMAP converts ARKit Y-up pose to exact world-to-camera OpenCV projection and writes transforms.json")
    func colmapProjectionRoundTrip() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let pose = StudioSceneRenderer.makeCurvedPoses(count: 10)[3]
        let c2w = pose.transform
        // Pick a 3D point in ARKit camera frame: +0.3 right, +0.2 up, -2.5 forward (in front of camera).
        let pCamAR = SIMD3<Double>(0.3, 0.2, -2.5)
        let pWorld4 = c2w * SIMD4<Float>(Float(pCamAR.x), Float(pCamAR.y), Float(pCamAR.z), 1)
        let pWorld = SIMD3<Double>(Double(pWorld4.x), Double(pWorld4.y), Double(pWorld4.z))

        // Expected pixel: +X right -> u > cx, +Y up in ARKit -> -Y down in image -> v < cy!
        let fx = Double(pose.fx), fy = Double(pose.fy), cx = Double(pose.cx), cy = Double(pose.cy)
        let expU = fx * (pCamAR.x / -pCamAR.z) + cx
        let expV = fy * (-pCamAR.y / -pCamAR.z) + cy

        let (qvec, tvec, rCV) = COLMAPExporter.arkitToColmapPose(c2w)
        #expect(abs(simd_length(qvec) - 1.0) < 1e-6)
        // Reconstruct rotation from quaternion (qw, qx, qy, qz) to verify qvec matches rCV!
        let q = simd_quatd(ix: qvec.y, iy: qvec.z, iz: qvec.w, r: qvec.x)
        let pCV = q.act(pWorld) + tvec
        let pCVMat = rCV * pWorld + tvec
        #expect(simd_distance(pCV, pCVMat) < 1e-5)
        #expect(pCV.z > 0)
        let u = fx * (pCV.x / pCV.z) + cx
        let v = fy * (pCV.y / pCV.z) + cy
        #expect(abs(u - expU) < 0.05, "u=\(u) exp=\(expU)")
        #expect(abs(v - expV) < 0.05, "v=\(v) exp=\(expV)")

        try COLMAPExporter.writeSparseModel(
            to: dir, width: 1920, height: 1440,
            poses: [("frame_0000.jpg", pose, 120.0)],
            distortionK1K2: (-0.02, 0.005),
            mesh: sampleMesh()
        )
        #expect(FileManager.default.fileExists(atPath: dir.appending(path: "sparse/0/cameras.txt").path))
        #expect(FileManager.default.fileExists(atPath: dir.appending(path: "sparse/0/images.txt").path))
        #expect(FileManager.default.fileExists(atPath: dir.appending(path: "sparse/0/points3D.txt").path))
        let tf = try #require(SafeJSON.readDictionary(from: dir.appending(path: "transforms.json")))
        #expect((tf["frames"] as? [Any])?.count == 1)
    }

    @Test("OpenEXR v2 writes magic, version 2, alphabetical B,G,R HALF, chromaticities, and HDR > 1.0 round-trip")
    func exrRoundTrip() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let w = 16, h = 8
        var rgb = [Float](repeating: 0, count: w * h * 3)
        for i in 0..<(w * h) {
            rgb[i * 3 + 0] = Float(i) * 0.25 // up to ~31.75 (> 1.0 HDR!)
            rgb[i * 3 + 1] = 0.18
            rgb[i * 3 + 2] = 4.5
        }
        let img = LinearHDRImage(width: w, height: h, rgb: rgb, chromaticities: ColorScience.p3D65Primaries)
        let data = try EXRExporter.encode(img)
        #expect(Array(data.prefix(4)) == [0x76, 0x2f, 0x31, 0x01])
        #expect(Array(data[4..<8]) == [0x02, 0x00, 0x00, 0x00])
        // Verify channels attribute lists B, G, R in strictly alphabetical order.
        let bRange = try #require(data.range(of: Data("B\0".utf8) + Data([1, 0, 0, 0])))
        let gRange = try #require(data.range(of: Data("G\0".utf8) + Data([1, 0, 0, 0])))
        let rRange = try #require(data.range(of: Data("R\0".utf8) + Data([1, 0, 0, 0])))
        #expect(bRange.lowerBound < gRange.lowerBound && gRange.lowerBound < rRange.lowerBound)

        let url = dir.appending(path: "env.exr")
        try data.write(to: url)
        let back = try EXRReader.read(from: url)
        #expect(back.width == w && back.height == h)
        #expect(abs(back.chromaticities.rx - ColorScience.p3D65Primaries.rx) < 1e-5)
        #expect(abs(back.rgb[100 * 3 + 0] - 25.0) < 0.05)
        #expect(abs(back.rgb[100 * 3 + 1] - 0.18) < 0.002)
        #expect(abs(back.rgb[100 * 3 + 2] - 4.5) < 0.01)
    }

    @Test("Radiance HDR RGBE adaptive RLE round-trips HDR > 1.0")
    func hdrRoundTrip() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let w = 32, h = 16
        var rgb = [Float](repeating: 0, count: w * h * 3)
        for y in 0..<h {
            for x in 0..<w {
                let i = (y * w + x) * 3
                // Include constant runs (triggers RLE) and HDR peaks > 1.0.
                rgb[i + 0] = x < 16 ? 12.0 : Float(x) * 0.1
                rgb[i + 1] = 0.5
                rgb[i + 2] = y < 8 ? 0.0 : 3.2
            }
        }
        let url = dir.appending(path: "env.hdr")
        try HDRExporter.write(width: w, height: h, rgb: rgb, to: url)
        let raw = try Data(contentsOf: url)
        #expect(String(decoding: raw.prefix(10), as: UTF8.self) == "#?RADIANCE")
        let back = try HDRReader.read(from: url)
        #expect(back.width == w && back.height == h)
        #expect(abs(back.rgb[0] - 12.0) / 12.0 < 0.02)
        #expect(abs(back.rgb[(10 * w + 2) * 3 + 2] - 3.2) / 3.2 < 0.03)
    }

    @Test("HDRIStitcher merges exposure brackets into HDR > 1.0 and stitches 2:1 equirectangular")
    func hdriStitcherMergeAndStitch() throws {
        let w = 16, h = 12
        // True scene radiance = 4.0 (clips at 0 EV, well-exposed at -4 EV: 4 / 16 = 0.25) on left,
        // and 0.2 on right (well-exposed at 0 EV).
        func makeBracket(ev: Double) -> HDRBracketFrame {
            let exp = (1.0 / 60.0) * pow(2.0, ev)
            var rgb = [Float](repeating: 0, count: w * h * 3)
            let scale = Float(pow(2.0, ev))
            for y in 0..<h {
                for x in 0..<w {
                    let scene: Float = x < 8 ? 4.0 : 0.2
                    let v = min(1.0, scene * scale)
                    let i = (y * w + x) * 3
                    rgb[i] = v; rgb[i + 1] = v; rgb[i + 2] = v
                }
            }
            return HDRBracketFrame(width: w, height: h, linearRGB: rgb, exposureSeconds: exp, iso: 100, ev: ev)
        }
        let merged = try #require(HDRIStitcher.mergeBrackets([makeBracket(ev: -4), makeBracket(ev: 0), makeBracket(ev: 2)]))
        let bright = merged.rgb[0]
        let mid = merged.rgb[(0 * w + 12) * 3]
        #expect(bright > 1.5)
        #expect(bright / max(mid, 1e-4) > 12.0 && bright / max(mid, 1e-4) < 28.0) // true ratio 20:1

        let sectors = [
            HDRSectorCapture(sectorID: 0, azimuthDeg: 0, elevationDeg: 0, hFovDeg: 90, vFovDeg: 70, rotationMatrix: nil, image: merged),
            HDRSectorCapture(sectorID: 1, azimuthDeg: 90, elevationDeg: 0, hFovDeg: 90, vFovDeg: 70, rotationMatrix: nil, image: merged),
        ]
        let stitched = try #require(HDRIStitcher.stitchEquirectangular(sectors: sectors, width: 128))
        #expect(stitched.image.width == 128 && stitched.image.height == 64)
        #expect(stitched.coverageFraction > 0.1 && stitched.coverageFraction < 1.0)
        #expect(stitched.shCoefficientsRGB.count == 9)
        #expect(stitched.dynamicRangeEV > 2.0)
    }

    @Test("ParcelExporter preserves non-30 fps and swaps fx/fy on 90-degree rotation")
    func parcelExporterFPSAndFy() {
        let p0 = CameraPoseSample(frame: 0, tHost: 10.0, transform: matrix_identity_float4x4, fx: 1600, fy: 1500, cx: 960, cy: 540, tracking: 2)
        let p1 = CameraPoseSample(frame: 1, tHost: 10.0 + 1.0 / 60.0, transform: matrix_identity_float4x4, fx: 1600, fy: 1500, cx: 960, cy: 540, tracking: 2)
        let eyes = ParcelExporter.makeUprightEyes(poses: [p0, p1], rawWidth: 1920, rawHeight: 1080, turn: 90, fps: 60)
        #expect(eyes.count == 2)
        #expect(abs(eyes[0].fx - 1500) < 1e-4 && abs(eyes[0].fy - 1600) < 1e-4)
        let usda = String(decoding: ParcelExporter.makeUSDA(mesh: sampleMesh(), eyes: eyes, name: "Test", rawWidth: 1920, rawHeight: 1080, turn: 90, fps: 60), as: UTF8.self)
        #expect(usda.contains("framesPerSecond = 60"))
        #expect(usda.contains("timeCodesPerSecond = 60"))
    }
}
