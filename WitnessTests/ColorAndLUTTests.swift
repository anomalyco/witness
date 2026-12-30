import Testing
import Foundation
import CoreVideo
import simd
@testable import Witness

@Suite("ColorScience, CubeLUT & VideoDeveloper")
struct ColorAndLUTTests {
    @Test("Apple Log 18% grey, 90% white, and full-range round-trip")
    func appleLogCurve() {
        let g18 = ColorScience.linearToAppleLog(0.18)
        #expect(abs(g18 - 0.4883) < 0.001)
        let w90 = ColorScience.linearToAppleLog(0.90)
        #expect(w90 > 0.65 && w90 < 0.72)
        for r: Float in [-0.04, 0.0, 0.005, 0.01, 0.05, 0.18, 0.90, 2.5, 10.0] {
            let enc = ColorScience.linearToAppleLog(r)
            let dec = ColorScience.appleLogToLinear(enc)
            #expect(abs(dec - r) < 1e-4, "Round-trip failed for \(r): got \(dec)")
        }
    }

    @Test("AWG, BT.2020 and P3 matrices preserve D65 white")
    func gamutMatricesD65() {
        let one = SIMD3<Float>(1, 1, 1)
        let mats = [
            ColorScience.appleWideGamutToBT709,
            ColorScience.appleWideGamutToP3,
            ColorScience.appleWideGamutToBT2020,
            ColorScience.bt2020ToBT709,
            ColorScience.bt2020ToP3,
            ColorScience.p3ToBT709,
        ]
        for m in mats {
            let w = m * one
            #expect(abs(w.x - 1) < 1e-4 && abs(w.y - 1) < 1e-4 && abs(w.z - 1) < 1e-4)
        }
    }

    @Test("HLG inverse OETF clamps footroom and super-whites")
    func hlgClamp() {
        #expect(ColorScience.hlgToSceneLinear(-0.2) == 0.0)
        #expect(abs(ColorScience.hlgToSceneLinear(0.5) - (1.0 / 12.0)) < 1e-5)
        #expect(abs(ColorScience.hlgToSceneLinear(1.0) - 1.0) < 1e-4)
        #expect(ColorScience.hlgToSceneLinear(1.5) == ColorScience.hlgToSceneLinear(1.0))
    }

    @Test("AgX is monotonically non-decreasing across neutral ramp")
    func agxMonotonic() {
        var prev: Float = -1
        for i in 0...60 {
            let ev = -10.0 + Float(i) * 0.25
            let x = powf(2.0, ev)
            let y = ColorScience.applyAgX(SIMD3<Float>(repeating: x), punchy: false).x
            #expect(y >= prev - 1e-6 && y >= 0 && y <= 1.0, "Non-monotonic at EV \(ev): \(y) < \(prev)")
            prev = y
        }
    }

    @Test("CubeLUT parses 1D and 3D with BOM, CRLF, comments, custom domain, trilinear sampling, and rejects errors")
    func cubeLUTParsing() throws {
        // 3D 2x2x2 with BOM, CRLF, comments, and custom domain [0, 2]
        let cube3D = "\u{FEFF}# Comment header\r\nTITLE \"Test 3D\"\r\nDOMAIN_MIN 0.0 0.0 0.0\r\nDOMAIN_MAX 2.0 2.0 2.0\r\nLUT_3D_SIZE 2\r\n" +
            "0 0 0 # black\r\n1 0 0\r\n0 1 0\r\n1 1 0\r\n0 0 1\r\n1 0 1\r\n0 1 1\r\n1 1 1\r\n"
        let lut3 = try CubeLUT.parse(data: Data(cube3D.utf8))
        #expect(lut3.title == "Test 3D")
        #expect(lut3.kind == .threeD && lut3.size == 2)
        let mid = lut3.sample(SIMD3<Float>(1.0, 0.5, 1.5)) // normalized (0.5, 0.25, 0.75)
        #expect(abs(mid.x - 0.5) < 1e-5 && abs(mid.y - 0.25) < 1e-5 && abs(mid.z - 0.75) < 1e-5)

        // 1D LUT
        let cube1D = "TITLE \"Invert\"\nLUT_1D_SIZE 3\n1 1 1\n0.5 0.5 0.5\n0 0 0\n"
        let lut1 = try CubeLUT.parse(string: cube1D)
        #expect(lut1.kind == .oneD && lut1.size == 3)
        let s1 = lut1.sample(SIMD3<Float>(0.25, 0.5, 1.0))
        #expect(abs(s1.x - 0.75) < 1e-5 && abs(s1.y - 0.5) < 1e-5 && abs(s1.z - 0.0) < 1e-5)

        // Error cases
        #expect(throws: CubeLUT.ParseError.missingSize) { try CubeLUT.parse(string: "0 0 0\n") }
        #expect(throws: CubeLUT.ParseError.invalidSize(1)) { try CubeLUT.parse(string: "LUT_3D_SIZE 1\n0 0 0\n") }
        #expect(throws: CubeLUT.ParseError.invalidDomain) {
            try CubeLUT.parse(string: "LUT_1D_SIZE 2\nDOMAIN_MIN 1 0 0\nDOMAIN_MAX 0 1 1\n0 0 0\n1 1 1\n")
        }
        #expect(throws: CubeLUT.ParseError.wrongEntryCount(expected: 8, actual: 1)) {
            try CubeLUT.parse(string: "LUT_3D_SIZE 2\n0 0 0\n")
        }
        #expect(throws: CubeLUT.ParseError.self) {
            try CubeLUT.parse(string: "LUT_1D_SIZE 2\nnan 0 0\n1 1 1\n")
        }
    }

    @Test("Cube rows round-trip bit for bit with long titles and comments")
    func cubeRoundTrip() throws {
        let comment = String(repeating: "comment ", count: 1_024)
        let title = String(repeating: "Film #2 ", count: 256)
        let original = CubeLUT.identity3D(size: 4, title: String(title.prefix(120)))
        var lines = ["\u{FEFF}  # \(comment)", "LUT_3D_SIZE 4 # \(comment)"]
        for offset in stride(from: 0, to: original.rgb.count, by: 3) {
            let row = original.rgb[offset..<(offset + 3)].map { String($0) }.joined(separator: "\t")
            lines.append(row + (offset == 0 ? " # \(comment)" : ""))
        }
        lines.append("TITLE \"\(title)\" # ignored")
        let data = Data(lines.joined(separator: "\r\n").utf8)
        let parsed = try CubeLUT.parse(data: data)
        #expect(parsed == original)
        #expect(parsed.rgb.map(\.bitPattern) == original.rgb.map(\.bitPattern))
    }

    @Test("Cube parsing rejects oversized input with short diagnostics and stops at the first extra row")
    func cubeInputBounds() throws {
        for data in [Data(repeating: 0x0A, count: 5 * 1_024 * 1_024),
                     Data(repeating: 0x78, count: 2 * 1_024 * 1_024),
                     Data(repeating: 0x78, count: 900)] {
            let start = ContinuousClock.now
            do {
                _ = try CubeLUT.parse(data: data)
                Issue.record("Invalid LUT was accepted")
            } catch let error as CubeLUT.ParseError {
                #expect(error.localizedDescription.count < 160)
                if case .malformedLine(_, let text) = error { #expect(text.count <= 120) }
            }
            #expect(start.duration(to: .now) < .seconds(60))
        }
        #expect(throws: CubeLUT.ParseError.wrongEntryCount(expected: 2, actual: 3)) {
            try CubeLUT.parse(string: "LUT_1D_SIZE 2\n0 0 0\n1 1 1\n2 2 2\nbad row")
        }
    }

    @Test("LUTLibrary imports, lists, loads, and deletes .cube files")
    func lutLibraryRoundTrip() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "witness-lut-\(UUID().uuidString)")
        let srcDir = dir.appending(path: "src")
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let src = srcDir.appending(path: "Film.cube")
        try "TITLE \"Film\"\nLUT_1D_SIZE 2\n0 0 0\n1 1 1\n".write(to: src, atomically: true, encoding: .utf8)
        let lib = LUTLibrary(directory: dir.appending(path: "LUTs"))
        let item = try lib.importLUT(from: src)
        #expect(lib.list().count == 1)
        #expect(lib.load(filename: item.filename)?.title == "Film")
        lib.delete(item)
        #expect(lib.list().isEmpty)
    }

    @Test("A LUT with a Latin-1 header stays listed after reopening the library")
    func lutLibraryHeaderEncoding() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "witness-lut-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let src = dir.appending(path: "Film.cube")
        var bytes = Data("# caf".utf8)
        bytes.append(0xE9)
        bytes.append(contentsOf: "\nLUT_1D_SIZE 2\n0 0 0\n1 1 1\n".utf8)
        try bytes.write(to: src)

        let folder = dir.appending(path: "LUTs")
        let library = LUTLibrary(directory: folder)
        let item = try library.importLUT(from: src)
        #expect(library.list().map(\.filename) == [item.filename])
        let reopened = LUTLibrary(directory: folder)
        #expect(reopened.list().map(\.filename) == [item.filename])
    }

    @Test("VideoDeveloper develops BGRA frame via precompiled Metal shader and tags Rec.709")
    func videoDeveloperSmoke() async throws {
        guard VideoDeveloper.shared.isAvailable else { return }
        var src: CVPixelBuffer?, dst: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary, kCVPixelBufferMetalCompatibilityKey: true]
        CVPixelBufferCreate(nil, 32, 32, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &src)
        CVPixelBufferCreate(nil, 32, 32, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &dst)
        let s = try #require(src), d = try #require(dst)
        let ok = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            VideoDeveloper.shared.develop(source: s, into: d, rotationDeg: 90, colorHint: .appleLog2, look: .rec709, lut: nil) { cont.resume(returning: $0) }
        }
        #expect(ok)
        let trc = CVBufferCopyAttachment(d, kCVImageBufferTransferFunctionKey, nil) as? String
        #expect(trc == (kCVImageBufferTransferFunction_ITU_R_709_2 as String))
    }
}
