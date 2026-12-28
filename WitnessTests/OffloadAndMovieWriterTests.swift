import Testing
import Foundation
import AVFoundation
import CoreVideo
import Network
import os
@testable import Witness

@Suite("OffloadServer & MovieWriter")
struct OffloadAndMovieWriterTests {
    private func makeTempDir() throws -> URL {
        let u = FileManager.default.temporaryDirectory.appending(path: "witness-net-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    /// Sends a raw HTTP/1.1 request over TCP (no URLSession path normalization!) and reads until EOF.
    private func rawHTTP(port: UInt16, request: String) async throws -> (status: Int, headers: [String: String], body: Data) {
        let conn = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        let q = DispatchQueue(label: "test.http.\(UUID().uuidString)")
        let raw: Data = try await withCheckedThrowingContinuation { cont in
            let done = OSAllocatedUnfairLock(initialState: false)
            let finish: (Result<Data, Error>) -> Void = { r in
                let first = done.withLock { d -> Bool in if d { return false }; d = true; return true }
                guard first else { return }
                conn.cancel()
                cont.resume(with: r)
            }
            var accum = Data()
            func recv() {
                conn.receive(minimumIncompleteLength: 1, maximumLength: 262_144) { data, _, isComplete, err in
                    if let data, !data.isEmpty { accum.append(data) }
                    if isComplete { finish(.success(accum)); return }
                    if let err {
                        if !accum.isEmpty { finish(.success(accum)) } else { finish(.failure(err)) }
                        return
                    }
                    recv()
                }
            }
            q.asyncAfter(deadline: .now() + 8.0) {
                finish(.failure(NSError(domain: "TestHTTP", code: -1, userInfo: [NSLocalizedDescriptionKey: "timeout"])))
            }
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    conn.send(content: Data(request.utf8), completion: .contentProcessed { err in
                        if let err { finish(.failure(err)) } else { recv() }
                    })
                case .failed(let e):
                    finish(.failure(e))
                default:
                    break
                }
            }
            conn.start(queue: q)
        }
        let sep = Data("\r\n\r\n".utf8)
        let r = try #require(raw.range(of: sep), "Missing HTTP header terminator")
        let headStr = String(decoding: raw[..<r.lowerBound], as: UTF8.self)
        let body = Data(raw[r.upperBound...])
        let lines = headStr.components(separatedBy: "\r\n")
        let status = Int(lines.first?.split(separator: " ").dropFirst().first ?? "") ?? 0
        var headers: [String: String] = [:]
        for l in lines.dropFirst() {
            if let idx = l.firstIndex(of: ":") {
                let k = l[..<idx].trimmingCharacters(in: .whitespaces).lowercased()
                let v = l[l.index(after: idx)...].trimmingCharacters(in: .whitespaces)
                headers[k] = v
            }
        }
        return (status, headers, body)
    }

    @Test("OffloadServer serves /api/takes, Range 206, valid ustar bundle.tar, blocks traversal/symlink, enforces PIN 401")
    func offloadServerEndToEnd() async throws {
        let root = try makeTempDir()
        let outside = root.appending(path: "secret.txt")
        let libRoot = root.appending(path: "lib")
        let bundleName = "2026-12-23 17.00.00.witness"
        let bundle = libRoot.appending(path: bundleName)
        try FileManager.default.createDirectory(at: bundle.appending(path: "take"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try Data("TOP_SECRET".utf8).write(to: outside)
        try SafeJSON.writeThrowing(["format": "witness", "version": 2, "health": "CLEAN"], to: bundle.appending(path: "info.json"))
        // 600 KB payload exercises multi-chunk 256 KB streaming on both /files and /bundle.tar.
        let payload = Data((0..<600_000).map { UInt8($0 % 251) })
        try payload.write(to: bundle.appending(path: "take/sample.bin"))
        try FileManager.default.createSymbolicLink(at: bundle.appending(path: "evil_link"), withDestinationURL: outside)
        _ = await ManifestEngine.generate(for: bundle)

        let server = OffloadServer(rootsProvider: { [libRoot] })
        let st = try await server.start(port: 0, requirePIN: true, pin: "424242", advertiseBonjour: false)
        defer { server.stop() }
        #expect(st.isRunning && st.port > 0)
        let encodedID = bundleName.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)!

        // 1. Missing PIN -> 401
        let unauth = try await rawHTTP(port: st.port, request: "GET /api/takes HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n")
        #expect(unauth.status == 401)

        // 2. Valid PIN -> /api/takes 200
        let list = try await rawHTTP(port: st.port, request: "GET /api/takes HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Witness-PIN: 424242\r\nConnection: close\r\n\r\n")
        #expect(list.status == 200)
        let arr = try #require(try JSONSerialization.jsonObject(with: list.body) as? [[String: Any]])
        #expect(arr.count == 1)

        // 3. Range -> 206 Partial Content
        let range = try await rawHTTP(port: st.port, request: "GET /api/takes/\(encodedID)/files/take/sample.bin HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Witness-PIN: 424242\r\nRange: bytes=100-199\r\nConnection: close\r\n\r\n")
        #expect(range.status == 206)
        #expect(range.body == payload.subdata(in: 100..<200))

        // 3b. Full multi-chunk 600 KB download (3 x 256 KB chunks)
        let full = try await rawHTTP(port: st.port, request: "GET /api/takes/\(encodedID)/files/take/sample.bin HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Witness-PIN: 424242\r\nConnection: close\r\n\r\n")
        #expect(full.status == 200)
        #expect(full.body == payload)

        // 4. Path traversal & symlink blocked
        let trav1 = try await rawHTTP(port: st.port, request: "GET /api/takes/\(encodedID)/files/../../secret.txt HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Witness-PIN: 424242\r\nConnection: close\r\n\r\n")
        #expect(trav1.status == 400 || trav1.status == 403 || trav1.status == 404)
        #expect(!String(decoding: trav1.body, as: UTF8.self).contains("TOP_SECRET"))

        let trav2 = try await rawHTTP(port: st.port, request: "GET /api/takes/\(encodedID)/files/%2e%2e/%2e%2e/secret.txt HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Witness-PIN: 424242\r\nConnection: close\r\n\r\n")
        #expect(trav2.status == 400 || trav2.status == 403 || trav2.status == 404)

        let sym = try await rawHTTP(port: st.port, request: "GET /api/takes/\(encodedID)/files/evil_link HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Witness-PIN: 424242\r\nConnection: close\r\n\r\n")
        #expect(sym.status == 400 || sym.status == 403 || sym.status == 404)
        #expect(!String(decoding: sym.body, as: UTF8.self).contains("TOP_SECRET"))

        // 5. Streaming POSIX ustar bundle.tar with valid checksums & 1024-byte EOF trailer
        let tar = try await rawHTTP(port: st.port, request: "GET /api/takes/\(encodedID)/bundle.tar HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Witness-PIN: 424242\r\nConnection: close\r\n\r\n")
        #expect(tar.status == 200)
        #expect(tar.body.count >= 1536 && tar.body.count % 512 == 0)
        #expect(tar.body.suffix(1024).allSatisfy { $0 == 0 })

        var off = 0
        var seenNames: [String] = []
        while off + 512 <= tar.body.count {
            let hdr = Array(tar.body[off..<(off + 512)])
            if hdr.allSatisfy({ $0 == 0 }) { break }
            // Check ustar magic at 257..262
            #expect(Array(hdr[257..<263]) == Array("ustar\0".utf8))
            // Verify unsigned-byte checksum with 148..<156 as ASCII spaces (0x20)
            let chkStr = String(bytes: hdr[148..<156].prefix { $0 != 0 && $0 != 0x20 }, encoding: .ascii)?.trimmingCharacters(in: .whitespaces) ?? ""
            let storedChk = Int(chkStr, radix: 8) ?? -1
            var calcChk = 0
            for (i, b) in hdr.enumerated() { calcChk += (148..<156).contains(i) ? 0x20 : Int(b) }
            #expect(storedChk == calcChk, "Bad tar checksum: stored=\(storedChk) calc=\(calcChk)")

            let name = String(bytes: hdr[0..<100].prefix { $0 != 0 }, encoding: .utf8) ?? ""
            seenNames.append(name)
            let sizeStr = String(bytes: hdr[124..<136].prefix { $0 != 0 && $0 != 0x20 }, encoding: .ascii)?.trimmingCharacters(in: .whitespaces) ?? "0"
            let fsize = Int(sizeStr, radix: 8) ?? 0
            let padded = ((fsize + 511) / 512) * 512
            off += 512 + padded
        }
        #expect(seenNames.contains { $0.hasSuffix("info.json") })
        #expect(seenNames.contains { $0.hasSuffix("sample.bin") })
        #expect(!seenNames.contains { $0.contains("evil_link") })

        server.stop()
        #expect(!server.status.isRunning)
    }

    @Test("MovieWriter writes fragmented .mov with sample cursors, 1 formatDescription, timescale 1_000_000, and patches tkhd")
    func movieWriterContract() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "back.mov")
        let cfg = MovieWriterConfig(
            url: url, width: 320, height: 180, fps: 30,
            codec: .hevc, megabits: 4, colorSpace: .rec709,
            bitDepth: 8, chromaSubsampling: "4:2:0", rotationDeg: 90,
            audioTrackChannels: [1], audioSampleRate: 48_000,
            fragmentSeconds: 2.0, isInternalStorage: true,
            usePixelBufferAdaptor: true, sourcePixelFormat: kCVPixelFormatType_32BGRA,
            metadata: []
        )
        let writer = try #require(MovieWriter.make(config: cfg))
        #expect(writer.rotationInFile == 90)
        #if targetEnvironment(simulator)
        #expect(writer.actualCodecName == "H.264")
        #endif

        var pbOpt: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
        CVPixelBufferCreate(nil, 320, 180, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pbOpt)
        let pb = try #require(pbOpt)

        // Write 75 frames (2.5 s) so at least one 2 s movie fragment boundary is crossed!
        for i in 0..<75 {
            var spins = 0
            while !writer.isReadyForVideo && spins < 500 {
                try? await Task.sleep(for: .milliseconds(2))
                spins += 1
            }
            let pts = CMTime(value: Int64(i) * 33_333 + 1_000_000, timescale: 1_000_000)
            let res = writer.appendPixelBuffer(pb, pts: pts)
            if case .appended = res {} else { Issue.record("Frame \(i) failed: \(res)") }
        }
        let ok = await writer.finish()
        #expect(ok)
        #expect(writer.writtenFrames == 75)

        let asset = AVURLAsset(url: url)
        let vt = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let (cursors, fds, ts, xf) = try await vt.load(.canProvideSampleCursors, .formatDescriptions, .naturalTimeScale, .preferredTransform)
        #expect(cursors == true)
        #expect(fds.count == 1)
        #expect(ts == 1_000_000)
        let deg = (Int((atan2(xf.b, xf.a) * 180.0 / .pi).rounded()) + 360) % 360
        #expect(deg == 90)

        // Verify overflow-safe tkhd patch to 180°.
        #expect(MovieWriter.patchTKHDTransform(url: url, clockwiseDegrees: 180))
        let vt2 = try #require(try await AVURLAsset(url: url).loadTracks(withMediaType: .video).first)
        let xf2 = try await vt2.load(.preferredTransform)
        let deg2 = (Int((atan2(xf2.b, xf2.a) * 180.0 / .pi).rounded()) + 360) % 360
        #expect(deg2 == 180)
    }

    @Test("BundleLibrary repairs legacy v1 phone back tkhd rotation using back rotation (not front)")
    func legacyPhoneBackRotationRepair() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let bundle = dir.appending(path: "2026-12-20 10.00.00.witness")
        let take = bundle.appending(path: "take")
        try FileManager.default.createDirectory(at: take, withIntermediateDirectories: true)
        let movURL = take.appending(path: "back.mov")
        let cfg = MovieWriterConfig(
            url: movURL, width: 160, height: 90, fps: 30,
            codec: .hevc, megabits: 2, colorSpace: .rec709,
            bitDepth: 8, chromaSubsampling: "4:2:0", rotationDeg: 180, // intentionally wrong (front rot!)
            usePixelBufferAdaptor: true, sourcePixelFormat: kCVPixelFormatType_32BGRA
        )
        let w = try #require(MovieWriter.make(config: cfg))
        var pbOpt: CVPixelBuffer?
        CVPixelBufferCreate(nil, 160, 90, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &pbOpt)
        let pb = try #require(pbOpt)
        for i in 0..<5 {
            _ = w.appendPixelBuffer(pb, pts: CMTime(value: Int64(i) * 33_333 + 1_000_000, timescale: 1_000_000))
        }
        #expect(await w.finish())

        // Gravity gx = -1 (landscapeRight) -> backRotation = 0, frontRotation = 180!
        try Data((WitnessCSV.attitude + "\n9.8,1,0,0,0,-1.0,0.0,0.0,0,0,0,0,0,0\n9.9,1,0,0,0,-1.0,0.0,0.0,0,0,0,0,0,0\n").utf8).write(to: bundle.appending(path: "attitude.csv"))
        try Data((WitnessCSV.frames + "\nback,0,10.0,0.016,200,0.5,100,100,80,45,200,1,1,1\n").utf8).write(to: take.appending(path: "frames.csv"))
        try SafeJSON.writeThrowing(["format": "witness", "version": 2, "main": "phone back"], to: bundle.appending(path: "info.json"))
        // Missing `rotation_from` marks legacy v1 bundle.
        try SafeJSON.writeThrowing([
            "main": "phone back",
            "camera_clock_shift": [0.0, 0.0],
            "cameras": ["back": ["rotation": 180, "rotation_in_file": 180]],
        ], to: take.appending(path: "info.json"))

        let changed = await BundleLibrary.repairLegacyRotationIfNeeded(bundleURL: bundle)
        #expect(changed)
        let vt = try #require(try await AVURLAsset(url: movURL).loadTracks(withMediaType: .video).first)
        let xf = try await vt.load(.preferredTransform)
        let deg = (Int((atan2(xf.b, xf.a) * 180.0 / .pi).rounded()) + 360) % 360
        #expect(deg == 0)
        let updated = try #require(SafeJSON.readDictionary(from: take.appending(path: "info.json")))
        #expect(updated["rotation_from"] as? String == "gravity, corrected later")
        let backCam = (updated["cameras"] as? [String: [String: Any]])?["back"]
        #expect(backCam?["rotation_in_file"] as? Int == 0)
    }
}
