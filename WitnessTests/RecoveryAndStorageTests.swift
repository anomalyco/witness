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

    @Test("Recovery falls back to line order for impossible journal sequences and commits once")
    func recoveryJournalSequence() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        for seq in [Int.max, Int.max - 1] {
            let bundle = try SafeJSON.createBundleFolder(in: root)
            let journal = bundle.appending(path: "journal.jsonl")
            let begin = Data("{\"seq\":\(seq),\"event\":\"begin\"}\n".utf8)
            try begin.write(to: journal)
            try Data("{}".utf8).write(to: bundle.appending(path: "info.json"))
            #expect(TakeRecovery.needsRecovery(bundleURL: bundle))
            let report = await TakeRecovery.recoverBundle(at: bundle)
            #expect(report != nil)
            #expect(try Data(contentsOf: journal).starts(with: begin))
            #expect(TakeJournal.readEntries(at: journal).map(\.seq) == [0, 1])
            #expect(TakeJournal.isCommitted(bundleURL: bundle))
            #expect(!TakeRecovery.needsRecovery(bundleURL: bundle))
        }
    }

    @Test("Recovery reopens a valid journal larger than the JSON sidecar limit and continues its sequence")
    func recoveryLargeJournal() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let bundle = try SafeJSON.createBundleFolder(in: root)
        let journal = bundle.appending(path: "journal.jsonl")
        let info = bundle.appending(path: "info.json")
        try Data("{}".utf8).write(to: info)
        // Pad valid drop records with JSON whitespace to exercise the byte limit with few parses.
        let padding = Data(repeating: 0x20, count: 64 * 1024)
        var data = Data("{\"seq\":0,\"event\":\"begin\",\"bundle_id\":\"long\"}\n".utf8)
        for seq in 1...256 {
            data.append(contentsOf: "{\"seq\":\(seq),\"event\":\"drop\"".utf8)
            data.append(padding)
            data.append(contentsOf: "}\n".utf8)
        }
        try data.write(to: journal)
        #expect(data.count > 16 * 1024 * 1024)
        #expect(TakeRecovery.needsRecovery(bundleURL: bundle))
        let report = await TakeRecovery.recoverBundle(at: bundle)
        #expect(report != nil)
        #expect(SafeJSON.readDictionary(from: info)?["bundle_id"] as? String == "long")
        #expect(TakeJournal.isCommitted(bundleURL: bundle))
        #expect(TakeJournal.readEntries(at: journal).last?.seq == 257)
        #expect(!TakeRecovery.needsRecovery(bundleURL: bundle))
    }

    @Test("Recovery drops a CSV row torn in its last cell even when all separators are present")
    func recoveryTrimsFinalCSVRow() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let csv = dir.appending(path: "events.csv")
        let complete = WitnessCSV.events + "\n1,marker,a,0\n"
        try Data((complete + "2,marker,b,1").utf8).write(to: csv)
        #expect(TakeRecovery.trimTrailingPartialLine(at: csv))
        #expect(try Data(contentsOf: csv) == Data(complete.utf8))
        #expect(!TakeRecovery.trimTrailingPartialLine(at: csv))
    }

    @Test("Recovery skips links, including a journal pointing at a neighboring file")
    func recoverySkipsLinks() async throws {
        let dir = try makeTempDir()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: dir) }
        let bundle = try SafeJSON.createBundleFolder(in: dir)
        try Data("{}".utf8).write(to: bundle.appending(path: "info.json"))
        let target = dir.appending(path: "lenses.json")
        let original = Data("first\nunfinished".utf8)
        try original.write(to: target)
        for name in ["journal.jsonl", "events.csv", ManifestEngine.filename] {
            try fm.createSymbolicLink(at: bundle.appending(path: name), withDestinationURL: target)
        }
        #expect(!TakeRecovery.needsRecovery(bundleURL: bundle))
        #expect(!TakeRecovery.trimTrailingPartialLine(at: bundle.appending(path: "journal.jsonl")))
        #expect((try? TakeJournal(bundleURL: bundle, append: true)) == nil)
        #expect((try? TakeJournal(bundleURL: bundle, append: false)) == nil)
        _ = await TakeRecovery.recoverBundle(at: bundle)
        #expect(try Data(contentsOf: target) == original)
        for name in ["journal.jsonl", "events.csv", ManifestEngine.filename] {
            #expect(try fm.destinationOfSymbolicLink(atPath: bundle.appending(path: name).path) == target.path)
        }
    }

    @Test("External imports reject nested links before copying or moving from Inbox")
    func importRejectsLinkedFiles() async throws {
        let root = try makeTempDir()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let library = root.appending(path: "Library", directoryHint: .isDirectory)
        for parent in [root, library.appending(path: "Inbox", directoryHint: .isDirectory)] {
            let source = parent.appending(path: "probe.witness", directoryHint: .isDirectory)
            let folder = source.appending(path: ".hidden")
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let info = source.appending(path: "info.json")
            try Data("{}".utf8).write(to: info)
            try fm.createSymbolicLink(at: folder.appending(path: "link"), withDestinationURL: info)
            let result = await BundleLibrary.importExternalBundle(from: source, into: library)
            #expect(result == nil)
            #expect(fm.fileExists(atPath: info.path))
            #expect(!fm.fileExists(atPath: library.appending(path: "probe.witness").path))
        }
    }

    @Test("Imported out-of-range drops are ignored on import and on the next library scan")
    func importIgnoresOverflowingDropCounts() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = root.appending(path: "Library", directoryHint: .isDirectory)
        let source = try SafeJSON.createBundleFolder(in: root)
        let info = Data(#"{"drops_by_stream":{"a":4611686018427387904,"b":4611686018427387904}}"#.utf8)
        try info.write(to: source.appending(path: "info.json"))
        let imported = try #require(await BundleLibrary.importExternalBundle(from: source, into: library))
        #expect(imported.droppedTotal == 0)
        let scanned = await BundleLibrary.scan(roots: [(library, false)])
        #expect(scanned.map(\.droppedTotal) == [0])
        #expect(try Data(contentsOf: imported.url.appending(path: "info.json")) == info)
    }

    @Test("Media paths cannot select another bundle, including through a known movie path")
    func libraryRejectsOutsideMedia() async throws {
        let root = try makeTempDir()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let other = root.appending(path: "other.witness")
        let probe = root.appending(path: "probe.witness")
        for bundle in [other, probe] {
            try fm.createDirectory(at: bundle.appending(path: "take"), withIntermediateDirectories: true)
        }
        let movie = other.appending(path: "take/back.mov")
        try Data(repeating: 0, count: 300).write(to: movie)
        let samples = [Float](repeating: 0, count: 4800)
        try StreamingWAVWriter.writeWAV(url: other.appending(path: "audio/front.wav"), planar: [samples])
        try StreamingWAVWriter.writeWAV(url: probe.appending(path: "audio/room_tone.wav"), planar: [samples])
        try SafeJSON.writeThrowing(["main_video": "../other.witness/take/back.mov"], to: probe.appending(path: "info.json"))
        try SafeJSON.writeThrowing(["sound_in": "../other.witness/audio/front.wav"], to: probe.appending(path: "take/info.json"))
        let bundle = try #require(BundleLibrary.readBundleSync(at: probe))
        #expect(bundle.primaryVideoURL == nil)
        let detail = try #require(await BundleLibrary.loadDetail(for: bundle))
        #expect(detail.audioTracks.map(\.id) == ["audio/room_tone.wav"])

        try fm.createSymbolicLink(at: probe.appending(path: "take/back.mov"), withDestinationURL: movie)
        try fm.createSymbolicLink(at: probe.appending(path: "scan"), withDestinationURL: other.appending(path: "take"))
        try Data(repeating: 0, count: 300).write(to: other.appending(path: "take/room.mov"))
        try SafeJSON.writeThrowing(["main_video": "scan/room.mov"], to: probe.appending(path: "info.json"))
        let linked = try #require(BundleLibrary.readBundleSync(at: probe))
        #expect(!linked.hasVideo && linked.primaryVideoURL == nil)
        let linkedDetail = try #require(await BundleLibrary.loadDetail(for: linked))
        #expect(linkedDetail.videos.isEmpty)

        let slate = other.appending(path: "slate")
        try fm.createDirectory(at: slate, withIntermediateDirectories: true)
        let snapshot = slate.appending(path: "script.json")
        let original = Data(#"{"script_id":"unrelated"}"#.utf8)
        try original.write(to: snapshot)
        try fm.createSymbolicLink(at: probe.appending(path: "slate"), withDestinationURL: slate)
        let removed = await BundleLibrary.assignScript(linked, script: nil, takeNumber: nil)
        #expect(!removed)
        #expect(try Data(contentsOf: snapshot) == original)
    }

    @Test("Flagging keeps a manifest with negative or overflowing file sizes intact")
    func invalidManifestIsPreserved() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        for size in [Int64.max, -1] {
            let dir = try SafeJSON.createBundleFolder(in: root)
            let url = dir.appending(path: ManifestEngine.filename)
            let manifest = Data(#"{"schema":1,"created_at":"x","total_bytes":0,"files":[{"path":"a","bytes":\#(size),"sha256":"x"}]}"#.utf8)
            try manifest.write(to: url)
            try Data("{}".utf8).write(to: dir.appending(path: "info.json"))
            let bundle = try #require(BundleLibrary.readBundleSync(at: dir))
            let flagged = await BundleLibrary.toggleFlag(bundle)
            #expect(flagged)
            #expect(try Data(contentsOf: url) == manifest)
        }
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

    @Test("Markdown frontmatter, beats and cues share spoken word positions with the prompter")
    func scriptMarkdownAlignment() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let body = """
        ## Hook
        Watch the light.
        [Hold up chrome ball]
        ## Reveal
        Now [Cut to raw plate] look here [unfinished
        """
        let markdown = """
        ---
        id: light-test
        title: "Light: before and after"
        notes: |
          Raise the ball.
          Hold for two seconds.
        camera: both
        wpm: 155
        beats:
          - Hook
          - 'Reveal'
        ---
        \(body)
        """
        let source = "\u{FEFF}" + markdown.replacingOccurrences(of: "\n", with: "\r\n")
        let draft = ScriptDocumentParser.parseMarkdown(source)
        #expect(draft.scriptID == "light-test")
        #expect(draft.title == "Light: before and after")
        #expect(draft.notes == "Raise the ball.\nHold for two seconds.")
        #expect(draft.camera == .both)
        #expect(draft.wpm == 155)
        #expect(draft.beats == ["Hook", "Reveal"])
        #expect(draft.body == body)

        let promoted = ScriptDocumentParser.parseMarkdown("""
        ---
        notes: 'Lighting: warm'
        beats: [Hook, Reveal]
        ---
        # Light test

        \(body)
        """)
        #expect(promoted.title == "Light test")
        #expect(promoted.notes == "Lighting: warm")
        #expect(promoted.beats == ["Hook", "Reveal"])
        #expect(promoted.body == body)

        let doc = ScriptDocumentParser.parse(draft.body)
        let prompter = PrompterEngine.parseScript(draft.body)
        #expect(doc.displayWords == ["Watch", "the", "light.", "Now", "look", "here", "[unfinished"])
        #expect(doc.beats == [
            ScriptBeat(index: 0, title: "Hook", wordIndex: 0),
            ScriptBeat(index: 1, title: "Reveal", wordIndex: 3),
        ])
        #expect(doc.cues == [
            ScriptCue(wordIndex: 3, text: "Hold up chrome ball", normalized: "hold up chrome ball"),
            ScriptCue(wordIndex: 4, text: "Cut to raw plate", normalized: "cut to raw plate"),
        ])
        #expect(prompter.displayWords == doc.displayWords)
        #expect(prompter.plainWords == ["watch", "the", "light", "now", "look", "here", "unfinished"])
        #expect(prompter.beats == doc.beats)
        #expect(prompter.cues.map(\.name) == doc.cues.map(\.normalized))
        #expect(prompter.cues.map(\.wordIndex) == doc.cues.map(\.wordIndex))

        let words = prompter.plainWords + Array(repeating: "pause", count: 40) + ["roll", "the", "credits"]
        let near = try #require(PrompterEngine.matchPosition(heard: "Watch the light!", words: words, currentIndex: 0))
        #expect(near == 3)
        #expect(PrompterEngine.matchPosition(heard: "another coffee please", words: words, currentIndex: near) == nil)
        #expect(PrompterEngine.matchPosition(heard: "the credits", words: words, currentIndex: near) == nil)
        #expect(PrompterEngine.matchPosition(heard: "roll the credits", words: words, currentIndex: near) == 50)
    }

    @Test("Script JSON accepts objects, arrays and wrapped batches and clamps extreme finite speeds")
    func scriptJSONFormats() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let single = #"{"id":"first","title":"First","body":"Opening","wpm":1e300}"#
        let array = #"[\#(single),{"title":"Second","body":"Closing"}]"#
        let one = try ScriptDocumentParser.parseJSON(Data(single.utf8))
        #expect(one.count == 1)
        #expect(one.first?.scriptID == "first")
        #expect(one.first?.wpm == 220)
        for input in [array, #"{"scripts":\#(array)}"#] {
            let drafts = try ScriptDocumentParser.parseJSON(Data(input.utf8))
            #expect(drafts.map(\.title) == ["First", "Second"])
            #expect(drafts.map(\.body) == ["Opening", "Closing"])
            #expect(drafts.first?.wpm == 220)
        }
    }

    @Test("Refreshing Scripts consumes Markdown, text and JSON drops and preserves creation dates on replacement")
    func scriptFileImports() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ScriptStore(documentsRoot: dir)
        let scripts = dir.appending(path: "Scripts")
        try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
        let drops = [
            "draft.md": "---\nid: intro\ntitle: Opening\ncamera: both\n---\nFirst line",
            "room-tone.txt": "Listen closely",
            "Light Notes.json": #"{"title":"Lighting","body":"Raise the lamp"}"#,
            "batch.json": #"[{"title":"Wide Shot","body":"Step back"},{"title":"Close Up","body":"Step in"}]"#,
        ]
        for (name, text) in drops {
            try Data(text.utf8).write(to: scripts.appending(path: name))
        }
        let imported = store.refresh()
        let ids = ["close-up", "intro", "light-notes", "room-tone", "wide-shot"]
        #expect(imported.map(\.id).sorted() == ids)
        let files = try FileManager.default.contentsOfDirectory(atPath: scripts.path)
        #expect(files.sorted() == ids.map { "\($0).json" })
        for id in ids {
            let file = scripts.appending(path: "\(id).json")
            let json = try #require(SafeJSON.readDictionary(from: file))
            #expect(json["id"] as? String == id)
        }
        #expect(store.script(id: "room-tone")?.title == "Room tone")
        #expect(store.script(id: "light-notes")?.body == "Raise the lamp")
        #expect(store.script(id: "wide-shot")?.body == "Step back")
        #expect(store.script(id: "close-up")?.body == "Step in")
        var original = try #require(store.script(id: "intro"))
        #expect(original.title == "Opening")
        #expect(original.body == "First line")
        #expect(original.camera == .both)
        // Make a reset detectable even if both imports land in the same millisecond.
        original.createdAt = Date(timeIntervalSince1970: 1_600_000_000)
        try store.save(original)
        try Data("---\nid: intro\ntitle: Revised\n---\nNew line".utf8).write(to: scripts.appending(path: "draft.md"))
        let refreshed = store.refresh()
        #expect(refreshed.map(\.id).sorted() == ids)
        let revised = try #require(store.script(id: "intro"))
        #expect(revised.title == "Revised")
        #expect(revised.body == "New line")
        #expect(revised.createdAt == original.createdAt)
        #expect(!FileManager.default.fileExists(atPath: scripts.appending(path: "draft.md").path))
    }

    @Test("Duplicate script titles get distinct IDs; archiving and deletion preserve other scripts and recordings")
    func scriptStoreLifecycle() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ScriptStore(documentsRoot: dir)
        let first = try store.upsert(ScriptDraft(title: "Wide Shot", body: "First"))
        let second = try store.upsert(ScriptDraft(title: "Wide Shot", body: "Second"))
        #expect(first.id == "wide-shot")
        #expect(second.id == "wide-shot-2")
        #expect(store.script(id: first.id)?.body == "First")
        let bundle = dir.appending(path: "wide-shot.witness")
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        let info = bundle.appending(path: "info.json")
        let metadata = Data(#"{"format":"witness","version":2,"script_id":"wide-shot"}"#.utf8)
        try metadata.write(to: info)
        try store.setArchived(id: first.id, archived: true)
        #expect(store.script(id: first.id)?.isArchived == true)
        try store.setArchived(id: first.id, archived: false)
        #expect(store.script(id: first.id)?.isArchived == false)
        // A drop awaiting refresh can have the same filename stem but a different script ID.
        let pending = store.rootURL.appending(path: "wide-shot.md")
        let drop = Data("---\nid: pickup\n---\nNew reading".utf8)
        try drop.write(to: pending)
        try store.delete(id: first.id)
        #expect(!FileManager.default.fileExists(atPath: dir.appending(path: "Scripts/wide-shot.json").path))
        #expect(store.script(id: second.id)?.body == "Second")
        let retained = try Data(contentsOf: info)
        #expect(retained == metadata)
        let pendingData = try? Data(contentsOf: pending)
        #expect(pendingData == drop, "Deleting a script must preserve a pending import for another ID")
    }

    @Test("Unsafe script IDs fail before any batch write and invalid Markdown stays unimported")
    func scriptStoreInvalidIDs() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ScriptStore(documentsRoot: dir)
        for id in ["../evil", "a/b", "a\\b", ".hidden", "foo..bar", "trailing.", ""] {
            #expect(throws: ScriptError.invalidID(id)) {
                try store.save(ScriptProject(id: id, title: "Test", body: "Text"))
            }
            #expect(throws: ScriptError.invalidID(id)) {
                try store.upsert(ScriptDraft(scriptID: id, title: "Test", body: "Text"))
            }
            #expect(throws: ScriptError.invalidID(id)) { try store.delete(id: id) }
            #expect(store.script(id: id) == nil)
        }
        #expect(throws: ScriptError.invalidID("../evil")) {
            try store.upsertBatch([
                ScriptDraft(scriptID: "first", title: "First", body: "Valid"),
                ScriptDraft(scriptID: "../evil", title: "Second", body: "Invalid"),
            ])
        }
        #expect(!FileManager.default.fileExists(atPath: dir.appending(path: "evil.json").path))
        #expect(!FileManager.default.fileExists(atPath: store.rootURL.appending(path: "first.json").path))
        let drop = store.rootURL.appending(path: "invalid.md")
        try Data("---\nid: ../escaped\n---\nInvalid".utf8).write(to: drop)
        #expect(store.refresh().isEmpty)
        #expect(FileManager.default.fileExists(atPath: drop.path))
        #expect(!FileManager.default.fileExists(atPath: dir.appending(path: "escaped.json").path))
    }

    @Test("Script imports and mutations leave symbolic links and their external targets intact")
    func scriptStoreSymlinks() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ScriptStore(documentsRoot: dir)
        let fm = FileManager.default
        try fm.createDirectory(at: store.rootURL, withIntermediateDirectories: true)
        let sources = [
            "outside.md": "---\nid: external\n---\nOutside",
            "linked.json": #"{"id":"linked","title":"Linked","body":"Outside"}"#,
        ]
        for (name, text) in sources {
            let target = dir.appending(path: name)
            try Data(text.utf8).write(to: target)
            try fm.createSymbolicLink(at: store.rootURL.appending(path: name), withDestinationURL: target)
        }
        #expect(store.refresh().isEmpty)
        #expect(store.script(id: "linked") == nil)
        #expect(throws: ScriptError.invalidID("linked")) {
            try store.upsert(ScriptDraft(scriptID: "linked", title: "Replace", body: "Changed"))
        }
        #expect(throws: ScriptError.notFound("linked")) { try store.delete(id: "linked") }
        for (name, text) in sources {
            let link = store.rootURL.appending(path: name)
            let destination = try fm.destinationOfSymbolicLink(atPath: link.path)
            let contents = try Data(contentsOf: dir.appending(path: name))
            #expect(destination == dir.appending(path: name).path)
            #expect(contents == Data(text.utf8))
        }
    }

    @Test("Script links decode query fields and unpadded base64url and enforce the 64 KB decoded limit")
    func scriptDeepLinks() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        func parse(_ link: String) throws -> PendingScriptImport {
            let url = try #require(URL(string: link))
            return try ScriptDeepLink.parse(url)
        }
        func encoded(_ json: String) -> String {
            Data(json.utf8).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        let query = try parse("witness://script?title=Quick%20Shot&body=Look%20up&notes=Use%20daylight&camera=front&wpm=150&id=quick-shot")
        let draft = try #require(query.drafts.first)
        #expect(draft.scriptID == "quick-shot")
        #expect(draft.title == "Quick Shot")
        #expect(draft.body == "Look up")
        #expect(draft.notes == "Use daylight")
        #expect(draft.camera == .front)
        #expect(draft.wpm == 150)

        let single = #"{"title":"A","body":"~~~???"}"#
        let batch = #"{"scripts":[\#(single),{"title":"B","body":"Second"}]}"#
        for json in [single, batch] {
            let data = encoded(json)
            #expect(data.contains("-") && data.contains("_") && !data.contains("="))
            let pending = try parse("witness://script?data=\(data)")
            let expected = json == single ? ["~~~???"] : ["~~~???", "Second"]
            #expect(pending.drafts.map(\.body) == expected)
        }
        let limit = 64 * 1024
        let atLimit = String(repeating: "x", count: limit - #"{"body":""}"#.utf8.count)
        let accepted = encoded(#"{"body":"\#(atLimit)"}"#)
        let decoded = try parse("witness://script?data=\(accepted)")
        #expect(decoded.drafts.first?.body == atLimit)
        let oversized = String(repeating: "x", count: limit + 1)
        let payload = encoded(#"{"body":"\#(oversized)"}"#)
        for query in ["body=\(oversized)", "data=\(payload)"] {
            #expect(throws: ScriptError.payloadTooLarge(maxBytes: limit)) { try parse("witness://script?\(query)") }
        }
        #expect(throws: ScriptError.emptyScript) { try parse("witness://script?body=") }
        #expect(throws: ScriptError.invalidID("../evil")) { try parse("witness://script?id=../evil&body=Text") }
        for link in ["witness://other?body=Text", "witness://script/edit?body=Text", "https://script?body=Text"] {
            #expect(throws: ScriptError.self) { try parse(link) }
        }
    }

    @Test("Linked v2 takes keep independent snapshots, monotonic numbers and valid manifests through unassignment")
    func scriptTakeSnapshots() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ScriptStore(documentsRoot: dir)
        let body = "## Hook\nLook here.\n## Reveal\n[Cut to raw plate] Watch the shadow."
        let script = try store.upsert(ScriptDraft(scriptID: "shadow", title: "Shadow", body: body))
        let beats = [
            ScriptBeat(index: 0, title: "Hook", wordIndex: 0),
            ScriptBeat(index: 1, title: "Reveal", wordIndex: 2),
        ]
        var takes: [RecordingBundle] = []
        for number in 1...3 {
            let url = dir.appending(path: "2026-12-28 12.00.0\(number).witness")
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            let infoURL = url.appending(path: "info.json")
            try SafeJSON.writeThrowing(["format": "witness", "version": 2], to: infoURL)
            let generated = await ManifestEngine.generate(for: url)
            try #require(generated.state == .valid)
            let bundle = try #require(BundleLibrary.readBundleSync(at: url))
            let next = ScriptTakeHelper.nextTakeNumber(for: script.id, in: takes)
            #expect(next == number)
            let assigned = await BundleLibrary.assignScript(bundle, script: script, takeNumber: next)
            try #require(assigned)
            let linked = try #require(BundleLibrary.readBundleSync(at: url))
            takes.append(linked)
            #expect(linked.scriptID == script.id)
            #expect(linked.scriptTitle == script.title)
            #expect(linked.scriptTakeNumber == number)
            #expect(linked.title == "Shadow · Take \(number)")
            let info = try #require(SafeJSON.readDictionary(from: infoURL))
            #expect(info["version"] as? Int == 2)
            #expect(info["script_id"] as? String == script.id)
            #expect(info["script_title"] as? String == script.title)
            #expect(info["script_take_number"] as? Int == number)
            let snapshotURL = url.appending(path: "slate/script.json")
            let snapshot = try #require(SafeJSON.readDecodable(ScriptSnapshot.self, from: snapshotURL))
            #expect(snapshot.body == body)
            #expect(snapshot.beats == beats)
            #expect(snapshot.takeNumber == number)
            let detail = await BundleLibrary.loadDetail(for: linked)
            #expect(detail?.scriptSnapshot == snapshot)
            let manifestURL = url.appending(path: "manifest.sha256.json")
            let manifest = try #require(SafeJSON.readDecodable(ManifestEngine.Document.self, from: manifestURL))
            #expect(manifest.files.map(\.path).contains("slate/script.json"))
            let verified = await ManifestEngine.verify(for: url)
            #expect(verified.state == .valid)
        }

        await BundleLibrary.delete(takes[1])
        let remaining = await BundleLibrary.scan(roots: [(dir, false)])
        #expect(remaining.compactMap(\.scriptTakeNumber).sorted() == [1, 3])
        #expect(ScriptTakeHelper.nextTakeNumber(for: script.id, in: remaining) == 4)
        try store.upsert(ScriptDraft(scriptID: script.id, title: "Revision", body: "A new reading."))
        #expect(store.script(id: script.id)?.body == "A new reading.")
        let firstURL = takes[0].url.appending(path: "slate/script.json")
        let original = try #require(SafeJSON.readDictionary(from: firstURL))
        #expect(original["body"] as? String == body)
        #expect(original["take_number"] as? Int == 1)

        let renamed = await BundleLibrary.rename(takes[2], to: "Final cut")
        try #require(renamed)
        for take in [takes[0], takes[2]] {
            let removed = await BundleLibrary.assignScript(take, script: nil, takeNumber: nil)
            try #require(removed)
            let info = try #require(SafeJSON.readDictionary(from: take.url.appending(path: "info.json")))
            #expect(info["version"] as? Int == 2)
            for key in ["script_id", "script_title", "script_take_number"] {
                #expect(info[key] == nil)
            }
            if take.scriptTakeNumber == 1 {
                #expect(info["title"] == nil)
            } else {
                #expect(info["title"] as? String == "Final cut")
            }
            #expect(!FileManager.default.fileExists(atPath: take.url.appending(path: "slate/script.json").path))
            let verified = await ManifestEngine.verify(for: take.url)
            #expect(verified.state == .valid)
        }
    }

    #if DEBUG || targetEnvironment(simulator)
    @Test("Demo scripts seed in reading order with four verified v2 takes and one circled take")
    func demoScriptTakes() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        await DemoBundleSeeder().seedDemoScriptsIfNeeded(in: dir, includeScriptTakes: true, force: true)
        let scripts = ScriptStore(documentsRoot: dir).refresh()
        let backgrounds = "why-fake-backgrounds-look-fake"
        let hologram = "forty-cent-hologram-prop"
        #expect(scripts.map(\.id) == [backgrounds, hologram, "matching-handheld-lens-shake"])
        let bundles = await BundleLibrary.scan(roots: [(dir, false)])
        #expect(bundles.count == 4)
        let group = ScriptTakeHelper.takes(for: backgrounds, in: bundles)
        #expect(group.compactMap(\.scriptTakeNumber) == [1, 2, 3])
        #expect(group.map(\.flagged) == [false, true, false])
        let prop = ScriptTakeHelper.takes(for: hologram, in: bundles)
        #expect(prop.compactMap(\.scriptTakeNumber) == [1])
        #expect(prop.first?.flagged == false)
        for bundle in bundles {
            let info = try #require(SafeJSON.readDictionary(from: bundle.url.appending(path: "info.json")))
            #expect(info["format"] as? String == "witness")
            #expect(info["version"] as? Int == 2)
            let verified = await ManifestEngine.verify(for: bundle.url)
            #expect(verified.state == .valid)
        }
    }
    #endif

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

    @Test("Object Capture staging relocation preserves scans on failure and verifies real artifacts")
    func objectCaptureStagingRelocation() throws {
        let fm = FileManager.default
        let root = try makeTempDir()
        defer { try? fm.removeItem(at: root) }
        let tempRoot = root.appending(path: "tmp", directoryHint: .isDirectory)
        let docsRoot = root.appending(path: "docs", directoryHint: .isDirectory)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        try fm.createDirectory(at: docsRoot, withIntermediateDirectories: true)

        func makeStage(name: String, in parent: URL, withModel: Bool = true, withImage: Bool = true, withInfo: Bool = true) throws -> URL {
            let dir = parent.appending(path: name, directoryHint: .isDirectory)
            let imgs = dir.appending(path: "images", directoryHint: .isDirectory)
            try fm.createDirectory(at: imgs, withIntermediateDirectories: true)
            if withImage { try Data("heic".utf8).write(to: imgs.appending(path: "001.heic")) }
            if withModel { try Data("usdz".utf8).write(to: dir.appending(path: "object.usdz")) }
            if withInfo { try Data("{}".utf8).write(to: dir.appending(path: "info.json")) }
            return dir
        }

        // 1. Success (including safely replacing an existing artifact with no leftover backup).
        let s1 = try makeStage(name: "stage-ok", in: tempRoot)
        let d1 = root.appending(path: "b1.witness/scan/object", directoryHint: .isDirectory)
        try fm.createDirectory(at: d1, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: d1.appending(path: "object.usdz"))
        let r1 = LiveWitnessBackend.relocateStagedObjectCapture(
            from: s1, to: d1, hasContent: true,
            outputURL: s1.appending(path: "object.usdz"),
            recoveryRoot: docsRoot, temporaryRoot: tempRoot
        )
        #expect(r1.errors.isEmpty && r1.hasArtifacts && r1.preservedURL == nil)
        #expect(r1.relocatedOutputURL?.standardizedFileURL == d1.appending(path: "object.usdz").standardizedFileURL)
        #expect(!fm.fileExists(atPath: s1.path))
        #expect(try String(contentsOf: d1.appending(path: "object.usdz"), encoding: .utf8) == "usdz")
        let d1Items = try fm.contentsOfDirectory(atPath: d1.path)
        #expect(!d1Items.contains { $0.contains(".prev-") })

        // 2. Total move failure (destination blocked by a file): preserves tmp stage in recoveryRoot, no false artifacts.
        let s2 = try makeStage(name: "stage-fail", in: tempRoot)
        let blocker = root.appending(path: "blocked")
        try Data("x".utf8).write(to: blocker)
        let d2 = blocker.appending(path: "scan/object", directoryHint: .isDirectory)
        let r2 = LiveWitnessBackend.relocateStagedObjectCapture(
            from: s2, to: d2, hasContent: true,
            outputURL: s2.appending(path: "object.usdz"),
            recoveryRoot: docsRoot, temporaryRoot: tempRoot
        )
        #expect(!r2.errors.isEmpty && !r2.hasArtifacts && r2.relocatedOutputURL == nil)
        #expect(r2.preservedInRecoveryRoot)
        let rec2 = try #require(r2.preservedURL)
        #expect(fm.fileExists(atPath: rec2.appending(path: "object.usdz").path))
        #expect(fm.fileExists(atPath: rec2.appending(path: "images/001.heic").path))
        #expect(fm.fileExists(atPath: rec2.appending(path: "info.json").path))

        // 3. Failure when stage is outside temporaryRoot: keeps stageDir in place.
        let extRoot = root.appending(path: "ext", directoryHint: .isDirectory)
        try fm.createDirectory(at: extRoot, withIntermediateDirectories: true)
        let s3 = try makeStage(name: "stage-ext", in: extRoot)
        let r3 = LiveWitnessBackend.relocateStagedObjectCapture(
            from: s3, to: d2, hasContent: true,
            outputURL: s3.appending(path: "object.usdz"),
            recoveryRoot: docsRoot, temporaryRoot: tempRoot
        )
        #expect(!r3.errors.isEmpty && !r3.hasArtifacts && !r3.preservedInRecoveryRoot)
        #expect(r3.preservedURL?.standardizedFileURL == s3.standardizedFileURL)
        #expect(fm.fileExists(atPath: s3.appending(path: "object.usdz").path))

        // 4. Read-only destination with an existing object.usdz keeps both old destination and staged scan.
        let s4 = try makeStage(name: "stage-ro", in: tempRoot)
        let d4 = root.appending(path: "b4.witness/scan/object", directoryHint: .isDirectory)
        try fm.createDirectory(at: d4, withIntermediateDirectories: true)
        try Data("keep-old".utf8).write(to: d4.appending(path: "object.usdz"))
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: d4.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: d4.path) }
        let r4 = LiveWitnessBackend.relocateStagedObjectCapture(
            from: s4, to: d4, hasContent: true,
            outputURL: s4.appending(path: "object.usdz"),
            recoveryRoot: docsRoot, temporaryRoot: tempRoot
        )
        #expect(!r4.errors.isEmpty && r4.preservedInRecoveryRoot && r4.relocatedOutputURL == nil)
        #expect(try String(contentsOf: d4.appending(path: "object.usdz"), encoding: .utf8) == "keep-old")
        #expect(fm.fileExists(atPath: try #require(r4.preservedURL).appending(path: "object.usdz").path))

        // 5. info.json alone (empty images/, no object.usdz) does not count as a real scan artifact.
        let s5 = try makeStage(name: "stage-info-only", in: tempRoot, withModel: false, withImage: false, withInfo: true)
        let d5 = root.appending(path: "b5.witness/scan/object", directoryHint: .isDirectory)
        let r5 = LiveWitnessBackend.relocateStagedObjectCapture(
            from: s5, to: d5, hasContent: true, outputURL: nil,
            recoveryRoot: docsRoot, temporaryRoot: tempRoot
        )
        #expect(r5.errors.isEmpty && !r5.hasArtifacts && r5.relocatedOutputURL == nil)

        // 6. Empty stage with hasContent == false is cleaned up.
        let s6 = try makeStage(name: "stage-empty", in: tempRoot, withModel: false, withImage: false, withInfo: false)
        let d6 = root.appending(path: "b6.witness/scan/object", directoryHint: .isDirectory)
        let r6 = LiveWitnessBackend.relocateStagedObjectCapture(
            from: s6, to: d6, hasContent: false, outputURL: nil,
            recoveryRoot: docsRoot, temporaryRoot: tempRoot
        )
        #expect(r6.errors.isEmpty && !r6.hasArtifacts && !fm.fileExists(atPath: s6.path))
    }
}
