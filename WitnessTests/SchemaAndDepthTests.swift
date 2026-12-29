import Testing
import Foundation
import CoreVideo
import Compression
import os
@testable import Witness

@Suite("Schema v2.1, SafeJSON & Depth LZFSE")
struct SchemaAndDepthTests {
    private func makeTempDir() throws -> URL {
        let u = FileManager.default.temporaryDirectory.appending(path: "witness-schema-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    @Test("Frozen v1 and v2.1 CSV headers match exact column counts")
    func csvHeadersExact() {
        func cols(_ h: String) -> Int { h.split(separator: ",", omittingEmptySubsequences: false).count }
        #expect(WitnessCSV.attitude == "t,qw,qx,qy,qz,gravity_x,gravity_y,gravity_z,user_x,user_y,user_z,rate_x,rate_y,rate_z")
        #expect(cols(WitnessCSV.attitude) == 14)
        #expect(WitnessCSV.imu == "t,sensor,x,y,z")
        #expect(cols(WitnessCSV.imu) == 5)
        #expect(WitnessCSV.height == "t,relative_m,pressure_kpa")
        #expect(cols(WitnessCSV.height) == 3)
        #expect(WitnessCSV.frames == "camera,frame,t,exposure,iso,lens,fx,fy,cx,cy,iso_exact,wb_red,wb_green,wb_blue")
        #expect(cols(WitnessCSV.frames) == 14)
        #expect(cols(WitnessCSV.framesV2) == 36)
        #expect(WitnessCSV.depth == "frame,t,offset,bytes,width,height,type")
        #expect(cols(WitnessCSV.depth) == 7)
        #expect(WitnessCSV.ride == "t,travel_m,speed_mps,doors,level,headroom")
        #expect(cols(WitnessCSV.ride) == 6)
        #expect(cols(WitnessCSV.path) == 28)
        #expect(cols(WitnessCSV.drops) == 8)
        #expect(cols(WitnessCSV.events) == 4)
        #expect(cols(WitnessCSV.slateEvents) == 9)
        #expect(cols(WitnessCSV.surveyPoints) == 8)
        #expect(cols(WitnessCSV.lighting) == 8)
        #expect(ARScanEngine.blendShapeLocations.count == 52)
    }

    @Test("Setup v1 JSON merges forward-compatibly over v2 defaults")
    func setupV1Merge() throws {
        let v1JSON = """
        {
          "main": "other",
          "what": "both",
          "shutter": 240,
          "face": { "lens": "truedepth", "width": 1920, "height": 1080, "fps": 60, "colour": "log" },
          "light": { "way": "held", "iso": 800 },
          "sound": { "both": true, "beep": true }
        }
        """
        let merged = try #require(Setup(json: Data(v1JSON.utf8), over: Setup()))
        #expect(merged.main == .other)
        #expect(merged.what == .both)
        #expect(merged.shutter == 240)
        #expect(merged.face.width == 1920)
        #expect(merged.face.fps == 60)
        #expect(merged.light.way == .held)
        #expect(merged.light.iso == 800)
        // New v2 fields preserve defaults from base.
        #expect(merged.sound.saveWAVStems == true)
        #expect(merged.files.computeManifest == true)
        #expect(merged.hdri.resolutionWidth == 2048)
    }

    @Test("SafeJSON sanitizes NaN/Inf, omits nil/NSNull, and preserves Int 0/1 vs Bool")
    func safeJSONSanitization() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "info.json")
        let optNil: String? = nil
        let optVal: String? = "ok"
        let payload: [String: Any] = [
            "format": "witness",
            "version": 2,
            "schema_minor": 1,
            "zero": 0,
            "flag_true": true,
            "flag_false": false,
            "nan_d": Double.nan,
            "inf_d": Double.infinity,
            "ninf_f": -Float.infinity,
            "nested": ["arr": [1.5, Double.nan, -Double.infinity], "drop": NSNull()] as [String: Any],
            "opt_nil": optNil as Any,
            "opt_val": optVal as Any,
        ]
        try SafeJSON.writeThrowing(payload, to: url)
        let rawText = try String(contentsOf: url, encoding: .utf8)
        #expect(rawText.contains("\"schema_minor\" : 1"))
        #expect(rawText.contains("\"zero\" : 0"))
        #expect(rawText.contains("\"flag_true\" : true"))
        #expect(rawText.contains("\"flag_false\" : false"))
        #expect(!rawText.contains("opt_nil"))
        #expect(!rawText.contains("\"drop\""))

        let read = try #require(SafeJSON.readDictionary(from: url))
        #expect((read["version"] as? Int) == 2)
        #expect((read["nan_d"] as? Double) == 0.0)
        #expect((read["inf_d"] as? Double) == 0.0)
        #expect((read["ninf_f"] as? Double) == 0.0)
        #expect((read["opt_val"] as? String) == "ok")

        // Round-trip through JSONSerialization preserves integer 1 (not flipped to true).
        let url2 = dir.appending(path: "info2.json")
        try SafeJSON.writeThrowing(read, to: url2)
        let raw2 = try String(contentsOf: url2, encoding: .utf8)
        #expect(raw2.contains("\"schema_minor\" : 1"))
        #expect(raw2.contains("\"flag_true\" : true"))
    }

    @Test("SafeJSON creates collision-free bundle folders on same second")
    func bundleFolderCollisionFree() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let d = Date(timeIntervalSince1970: 1_798_000_000)
        let u1 = try SafeJSON.createBundleFolder(in: dir, date: d)
        let u2 = try SafeJSON.createBundleFolder(in: dir, date: d)
        let u3 = try SafeJSON.createBundleFolder(in: dir, date: d)
        #expect(u1.pathExtension == "witness")
        #expect(u2.lastPathComponent.hasSuffix("-2.witness"))
        #expect(u3.lastPathComponent.hasSuffix("-3.witness"))
        #expect(Set([u1, u2, u3]).count == 3)
    }

    @Test("DepthBufferFile writes standalone LZFSE bvx$ frames and supports 64-frame trailer-strip concat")
    func depthLZFSE64FrameConcat() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let w = 64, h = 36, frames = 64
        let writer = try DepthBufferFile(directory: dir, name: "face_depth", forceF16Metres: true)
        var expectedAll = Data(capacity: w * h * 2 * frames)

        for f in 0..<frames {
            var vals = [UInt16](repeating: 0, count: w * h)
            for i in 0..<(w * h) {
                let m = Float(0.5) + Float((i + f * 7) % 100) * 0.02
                vals[i] = Float16(m).bitPattern
            }
            let raw = vals.withUnsafeBytes { Data($0) }
            expectedAll.append(raw)
            let ok = writer.appendRaw(raw, width: w, height: h, type: .f16, tHost: 100.0 + Double(f) / 30.0)
            #expect(ok)
        }
        await writer.close()

        let csvText = try String(contentsOf: writer.csvURL, encoding: .utf8)
        #expect(csvText.hasSuffix("\n"))
        let entries = DepthBufferReader.readIndex(csvURL: writer.csvURL)
        #expect(entries.count == frames)

        let bin = try Data(contentsOf: writer.binURL)
        let trailer = Data("bvx$".utf8)
        var concatenated = Data()
        for (idx, e) in entries.enumerated() {
            let slice = bin.subdata(in: Int(e.offset)..<(Int(e.offset) + e.bytes))
            #expect(slice.suffix(4) == trailer, "Frame \(idx) must end with bvx$")
            if idx < entries.count - 1 {
                concatenated.append(slice.dropLast(4))
            } else {
                concatenated.append(slice)
            }
        }

        // Single-pass decode of concatenated LZFSE stream.
        let decodedAll = try #require(DepthBufferReader.decompressLZFSE(concatenated, expectedBytes: expectedAll.count))
        #expect(decodedAll == expectedAll)
    }

    @Test("DepthBufferFile completes only accepted frames in order before close returns")
    func depthWriteCompletions() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        var buffer: CVPixelBuffer?
        #expect(CVPixelBufferCreate(nil, 8, 8, kCVPixelFormatType_DepthFloat16, nil, &buffer) == kCVReturnSuccess)
        let depth = try #require(buffer)
        let writer = try DepthBufferFile(directory: dir, name: "room_depth")
        let results = OSAllocatedUnfairLock(initialState: [(frame: Int, succeeded: Bool)]())
        let times: [Double] = [1, 2, .nan, 3]
        for (frame, time) in times.enumerated() {
            let accepted = writer.append(pixelBuffer: depth, tHost: time) { succeeded in
                results.withLock { $0.append((frame, succeeded)) }
            }
            #expect(accepted == time.isFinite)
        }
        await writer.close()
        let completed = results.withLock { $0 }
        #expect(completed.map(\.frame) == [0, 1, 3])
        #expect(completed.map(\.succeeded) == [true, true, true])
    }

    @Test("DepthBufferFile f16, f32, u8 and padded-stride CVPixelBuffer + disparity round-trip")
    func depthFormatsRoundTrip() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        // f32 + u8 confidence
        let w = 17, h = 11 // odd width forces padded bytesPerRow in CVPixelBuffer
        var pbF32: CVPixelBuffer?
        #expect(CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_DepthFloat32, nil, &pbF32) == kCVReturnSuccess)
        let f32 = try #require(pbF32)
        CVPixelBufferLockBaseAddress(f32, [])
        let bpr = CVPixelBufferGetBytesPerRow(f32)
        let base = try #require(CVPixelBufferGetBaseAddress(f32))
        for y in 0..<h {
            let row = base.advanced(by: y * bpr).assumingMemoryBound(to: Float.self)
            for x in 0..<w { row[x] = 1.0 + Float(y) * 0.1 + Float(x) * 0.01 }
        }
        CVPixelBufferUnlockBaseAddress(f32, [])

        let df32 = try DepthBufferFile(directory: dir, name: "room_depth", forceF16Metres: false)
        let dConf = try DepthBufferFile(directory: dir, name: "room_depth_confidence", forceF16Metres: false)
        #expect(df32.append(pixelBuffer: f32, tHost: 12.5))
        let confBytes = (0..<(w * h)).map { UInt8($0 % 3) }
        #expect(dConf.appendRaw(Data(confBytes), width: w, height: h, type: .u8, tHost: 12.5))
        await df32.close()
        await dConf.close()

        let ref = DepthStreamRef(
            id: "scan/room_depth", label: "Room",
            binURL: df32.binURL, csvURL: df32.csvURL,
            confidenceBinURL: dConf.binURL, confidenceCSVURL: dConf.csvURL,
            frameCount: 1, width: w, height: h, type: "f32"
        )
        let loaded = try #require(DepthBufferReader.loadFrame(stream: ref, index: 0))
        #expect(loaded.width == w && loaded.height == h)
        #expect(abs(loaded.metres[3 * w + 5] - 1.35) < 1e-5)
        #expect(loaded.confidence == confBytes)

        // DisparityFloat32 -> f16 metres in take/
        var pbDisp: CVPixelBuffer?
        #expect(CVPixelBufferCreate(nil, 8, 8, kCVPixelFormatType_DisparityFloat32, nil, &pbDisp) == kCVReturnSuccess)
        let disp = try #require(pbDisp)
        CVPixelBufferLockBaseAddress(disp, [])
        let dbpr = CVPixelBufferGetBytesPerRow(disp)
        let dbase = try #require(CVPixelBufferGetBaseAddress(disp))
        for y in 0..<8 {
            let row = dbase.advanced(by: y * dbpr).assumingMemoryBound(to: Float.self)
            for x in 0..<8 { row[x] = 0.5 } // 1 / 0.5 = 2.0 m
        }
        CVPixelBufferUnlockBaseAddress(disp, [])

        let df16 = try DepthBufferFile(directory: dir, name: "face_depth", forceF16Metres: true)
        #expect(df16.append(pixelBuffer: disp, tHost: 20.0))
        await df16.close()
        let entries = DepthBufferReader.readIndex(csvURL: df16.csvURL)
        #expect(entries.first?.type == .f16)
        let ref16 = DepthStreamRef(id: "take/face_depth", label: "Face", binURL: df16.binURL, csvURL: df16.csvURL, frameCount: 1, width: 8, height: 8, type: "f16")
        let loaded16 = try #require(DepthBufferReader.loadFrame(stream: ref16, index: 0))
        #expect(abs(loaded16.metres[0] - 2.0) < 0.01)
    }

    @Test("DemoBundleSeeder generates 3 valid v2.1 bundles with passing manifests")
    func demoSeederValid() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let seeder = DemoBundleSeeder()
        await seeder.seedIfNeeded(in: dir, force: true)
        let bundles = await BundleLibrary.scan(roots: [(dir, false)])
        #expect(bundles.count == 3)
        #expect(bundles[0].slateCode == "SC04-A T2")
        #expect(bundles[0].health == .clean)
        #expect(bundles[0].flagged == true)
        #expect(bundles[0].hasHDRI && bundles[0].hasMesh && bundles[0].hasDepth && bundles[0].hasRoomTone && bundles[0].hasIR && bundles[0].hasCleanPlate && bundles[0].hasSurvey)
        #expect(bundles[1].slateCode == "SC04-B T1")
        #expect(bundles[1].health == .warn)
        #expect(bundles[2].slateCode == "SC03-C T4")
        #expect(bundles[2].health == .drops)
        #expect(bundles[2].droppedTotal == 5 && bundles[2].mainDropped == 0)

        let thumb = await VideoDeveloper.shared.loadThumbnail(for: bundles[0], maxSize: 160)
        #expect(thumb != nil)
        let detail = try #require(await BundleLibrary.loadDetail(for: bundles[0]))
        #expect(detail.videos.count == 2)
        #expect(detail.depthStreams.count == 2)
        #expect(detail.markers.count == 2)
        #expect(detail.acam?.body == "Sony a6700")
        let mesh = await BundleLibrary.loadMesh(for: detail)
        #expect(mesh.hasColors && mesh.hasClasses && mesh.poses.count == 90)

        for b in bundles {
            let info = try #require(SafeJSON.readDictionary(from: b.url.appending(path: "info.json")))
            #expect(info["format"] as? String == "witness")
            #expect(info["version"] as? Int == 2)
            let mr = await ManifestEngine.verify(for: b.url)
            #expect(mr.state == .valid, "Manifest mismatch in \(b.name): \(mr.mismatchedFiles) \(mr.missingFiles) \(mr.extraFiles)")
        }
    }
}
