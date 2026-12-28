import Testing
import Foundation
@testable import Witness

@Suite("TakeJournal, TakeRecovery, ManifestEngine & StorageManager")
struct RecoveryAndStorageTests {
    private func makeTempDir() throws -> URL {
        let u = FileManager.default.temporaryDirectory.appending(path: "witness-rec-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    @Test("TakeRecovery repairs truncated CSV, orphan depth row, truncated WAV, .part, and missing info.json")
    func recoveryRepairsOrphanBundle() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let bundle = root.appending(path: "2026-12-23 15.00.00.witness", directoryHint: .isDirectory)
        let takeDir = bundle.appending(path: "take")
        let audioDir = bundle.appending(path: "audio")
        try FileManager.default.createDirectory(at: takeDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)

        // Uncommitted WAL with a truncated trailing line.
        let j = try TakeJournal(bundleURL: bundle, append: false)
        await j.recordAndSync(.begin, tHost: 100.0, fields: ["bundle_id": "REC-1", "mode": "Take", "main": "phone front"])
        await j.recordAndSync(.partStart, tHost: 100.1, fields: ["part": "take"])
        await j.closeWithoutCommit()
        let jh = try FileHandle(forWritingTo: bundle.appending(path: "journal.jsonl"))
        try jh.seekToEnd()
        try jh.write(contentsOf: Data("{\"seq\":99,\"event\":\"check".utf8))
        try jh.close()
        #expect(!TakeJournal.isCommitted(bundleURL: bundle))

        // Truncated CSV (missing trailing newline on partial row).
        let framesURL = takeDir.appending(path: "frames.csv")
        let csvContent = WitnessCSV.frames + "\nface,0,100.0,0.016,200,0.5,1000,1000,500,500,200,1.9,1.0,1.6\nface,1,100.03,0.01"
        try Data(csvContent.utf8).write(to: framesURL)

        // Depth .bin (20 bytes) + CSV with 1 valid row and 2 orphan rows.
        try Data(repeating: 0x42, count: 20).write(to: takeDir.appending(path: "face_depth.bin"))
        let depthCSV = WitnessCSV.depth + "\n0,100.0,0,16,4,2,f16\n1,100.03,16,12,4,2,f16\n2,100.06,9223372036854775800,100,4,2,f16\n"
        try Data(depthCSV.utf8).write(to: takeDir.appending(path: "face_depth.csv"))

        // Valid 24-bit WAV whose RIFF and data sizes are then zeroed (simulating crash mid-write) + 1 trailing partial byte.
        let wavURL = audioDir.appending(path: "front.wav")
        let samples = (0..<4800).map { Float(sin(2 * .pi * 440.0 * Double($0) / 48_000.0) * 0.25) }
        try StreamingWAVWriter.writeWAV(url: wavURL, planar: [samples], sampleRate: 48_000, bitDepth: 24)
        var wavData = try Data(contentsOf: wavURL)
        let zero4 = Data([0, 0, 0, 0])
        wavData.replaceSubrange(4..<8, with: zero4)
        wavData.replaceSubrange(40..<44, with: zero4)
        wavData.append(0xAA) // incomplete 24-bit frame byte
        try wavData.write(to: wavURL)

        // Stale .part file.
        let partURL = takeDir.appending(path: "room.part")
        try Data("stale".utf8).write(to: partURL)

        // Intentionally NO info.json!
        let reports = await TakeRecovery.recoverAll(in: [root])
        #expect(reports.count == 1)
        let rep = reports[0]
        #expect(rep.bundleName == "2026-12-23 15.00.00")
        #expect(!FileManager.default.fileExists(atPath: partURL.path))

        // CSV trimmed cleanly.
        let fixedFrames = try String(contentsOf: framesURL, encoding: .utf8)
        #expect(fixedFrames.hasSuffix("\n"))
        #expect(fixedFrames.split(separator: "\n").count == 2)

        // Orphan depth rows pruned (including overflow row).
        let fixedDepth = try String(contentsOf: takeDir.appending(path: "face_depth.csv"), encoding: .utf8)
        #expect(fixedDepth.split(separator: "\n").count == 2)

        // WAV header repaired & partial byte truncated.
        let fixedWAV = try Data(contentsOf: wavURL)
        let expectedDataBytes = 4800 * 3
        #expect(fixedWAV.count == 44 + expectedDataBytes)
        let riffSize = fixedWAV[4..<8].enumerated().reduce(UInt32(0)) { $0 | (UInt32($1.element) << ($1.offset * 8)) }
        let dataSize = fixedWAV[40..<44].enumerated().reduce(UInt32(0)) { $0 | (UInt32($1.element) << ($1.offset * 8)) }
        #expect(riffSize == UInt32(fixedWAV.count - 8))
        #expect(dataSize == UInt32(expectedDataBytes))

        // info.json created with version == 2, recovered == true, health == "WARN".
        let info = try #require(SafeJSON.readDictionary(from: bundle.appending(path: "info.json")))
        #expect(info["format"] as? String == "witness")
        #expect(info["version"] as? Int == 2)
        #expect(info["recovered"] as? Bool == true)
        #expect(info["health"] as? String == "WARN")
        #expect(info["unfinished"] as? Bool == !rep.playable)
        #expect(TakeJournal.isCommitted(bundleURL: bundle))

        // Second pass is idempotent (no duplicate recovery).
        let again = await TakeRecovery.recoverAll(in: [root])
        #expect(again.isEmpty)
    }

    @Test("ManifestEngine generates and detects valid, tampered, missing, and extra files (excluding .part)")
    func manifestVerification() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sub = dir.appending(path: "take")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try Data("{\"version\":2}\n".utf8).write(to: dir.appending(path: "info.json"))
        // > 1 MB file to exercise multi-chunk streaming SHA-256.
        let big = Data((0..<1_500_000).map { UInt8($0 & 0xFF) })
        let bigURL = sub.appending(path: "blob.bin")
        try big.write(to: bigURL)
        try Data("ignore".utf8).write(to: sub.appending(path: "temp.part"))

        let gen = await ManifestEngine.generate(for: dir)
        #expect(gen.state == .valid)
        #expect(gen.fileCount == 2) // excludes manifest itself and .part

        let ok = await ManifestEngine.verify(for: dir)
        #expect(ok.state == .valid)

        // Tamper 1 byte.
        var tampered = big
        tampered[1_234_567] ^= 0x01
        try tampered.write(to: bigURL)
        let r1 = await ManifestEngine.verify(for: dir)
        #expect(r1.state == .mismatch)
        #expect(r1.mismatchedFiles == ["take/blob.bin"])

        // Add extra file and delete info.json.
        try Data("extra".utf8).write(to: dir.appending(path: "extra.txt"))
        try FileManager.default.removeItem(at: dir.appending(path: "info.json"))
        let r2 = await ManifestEngine.verify(for: dir)
        #expect(r2.state == .mismatch)
        #expect(r2.missingFiles == ["info.json"])
        #expect(r2.extraFiles == ["extra.txt"])
        #expect(r2.mismatchedFiles == ["take/blob.bin"])
    }

    @Test("StorageManager benchmark cleans up temp file and copyBundle verifies SHA-256")
    func storageBenchmarkAndCopy() async throws {
        let dir = try makeTempDir()
        let srcRoot = dir.appending(path: "internal")
        let extRoot = dir.appending(path: "ext")
        try FileManager.default.createDirectory(at: srcRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: extRoot, withIntermediateDirectories: true)
        let suite = "witness.test.storage.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }

        let sm = StorageManager(internalRoot: srcRoot, defaults: defaults)
        let mbps = try await sm.benchmark(targetID: StorageManager.internalID)
        #expect(mbps > 0)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: srcRoot.path)
        #expect(leftovers.isEmpty, "Benchmark left temp file: \(leftovers)")

        let bundle = srcRoot.appending(path: "2026-12-23 16.00.00.witness")
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        try Data("{\"format\":\"witness\",\"version\":2}\n".utf8).write(to: bundle.appending(path: "info.json"))
        try Data(repeating: 7, count: 4096).write(to: bundle.appending(path: "data.bin"))

        let extTarget = try sm.addExternalFolder(extRoot)
        let copied = try await sm.copyBundle(bundle, to: extTarget.id) { _, _ in }
        let vr = await ManifestEngine.verify(for: copied)
        #expect(vr.state == .valid)
    }

    @Test("AppLogger preserves prior log on start and rotates to log.prev.txt when over maxBytes")
    func appLoggerRotation() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("PRIOR_CRASH_LINE\n".utf8).write(to: dir.appending(path: "log.txt"))
        let logger = AppLogger(directory: dir, maxBytes: 4096)
        logger.start()
        await logger.flush()
        let first = try String(contentsOf: logger.logURL, encoding: .utf8)
        #expect(first.contains("PRIOR_CRASH_LINE"))

        let big = String(repeating: "X", count: 500)
        for i in 0..<12 { logger.log(.info, "test", "\(i) \(big)") }
        await logger.flush()
        #expect(FileManager.default.fileExists(atPath: logger.previousLogURL.path))
        let prev = try String(contentsOf: logger.previousLogURL, encoding: .utf8)
        #expect(prev.contains("PRIOR_CRASH_LINE"))
    }
}
