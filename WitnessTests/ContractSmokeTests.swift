import Testing
import Foundation
import Observation
import simd
@testable import Witness

@Suite("Shared Contract Smoke")
struct ContractSmokeTests {
    @Test("Apple Log 18% grey and round-trip")
    func appleLogRoundTrip() {
        let encoded = ColorScience.linearToAppleLog(0.18)
        #expect(abs(encoded - 0.4883) < 0.001)
        let decoded = ColorScience.appleLogToLinear(encoded)
        #expect(abs(decoded - 0.18) < 1e-5)
    }

    @Test("Apple Wide Gamut preserves D65 white")
    func awgWhite() {
        let w = ColorScience.appleWideGamutToBT709 * SIMD3<Float>(1, 1, 1)
        #expect(abs(w.x - 1) < 1e-5 && abs(w.y - 1) < 1e-5 && abs(w.z - 1) < 1e-5)
    }

    @Test("The VFX switch observes both app locks and reports exactly what the camera holds")
    @MainActor
    func vfxLockReadings() async throws {
        let suite = "vfx-readings-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = WitnessStore()
        store.ways = Ways(defaults: defaults)
        store.isSimulated = false

        await confirmation("White balance alone updates the switch") { changed in
            withObservationTracking {
                _ = store.vfxLock.isOn
            } onChange: { changed() }
            store.whiteBalanceLocked = true
        }
        for (ae, af, wb, detail) in [
            (true, true, true, "Holds exposure, focus, and white balance"),
            (true, false, true, "Holds exposure and white balance. Focus is not locked."),
            (true, true, false, "Holds exposure and focus. White balance is not locked."),
            (false, true, true, "Holds focus and white balance. Exposure is not locked."),
            (true, false, false, "Holds exposure. Focus and white balance are not locked."),
            (false, true, false, "Holds focus. Exposure and white balance are not locked."),
            (false, false, true, "Holds white balance. Exposure and focus are not locked."),
            (false, false, false, "Exposure, focus, and white balance are not locked.")
        ] {
            store.reading = CameraReading(aeLocked: ae, awbLocked: wb, afLocked: af)
            let badge = store.reading.focusLockBadge
            #expect(badge.text == (ae && !af ? "AE locked" : "AE/AF locked"))
            #expect(badge.accessibilityLabel == (ae && !af ? "AE locked" : "AE and AF locked"))
            for (exposureFocus, whiteBalance) in [(true, true), (true, false), (false, true), (false, false)] {
                store.focusLocked = exposureFocus
                store.whiteBalanceLocked = whiteBalance
                let lock = store.vfxLock
                let lost = wb ? (exposureFocus && (!ae || !af)) : whiteBalance
                #expect(lock.isOn == (lost || (ae && af && wb)))
                #expect(lock.detail == (lost ? detail : "Holds exposure, focus, and white balance"))
                let release = lock.toggles(for: false)
                #expect(release.exposureFocus == exposureFocus)
                #expect(release.whiteBalance == whiteBalance)

                // Manual settings count as held even when the corresponding readings are false.
                let manual = VFXLockState(
                    reading: .init(),
                    light: .init(way: ae ? .hand : .follow, whiteByHand: wb, focus: af ? .fixed : .auto),
                    exposureFocusOn: exposureFocus, whiteBalanceOn: whiteBalance
                )
                #expect(manual.isOn == lock.isOn)
                #expect(manual.detail == (ae && af && wb ? "Held by your manual settings." : lock.detail))
            }
        }
    }

    @Test("After a press and hold, tapping adds white balance even while focus is settling")
    func vfxLockAfterPressAndHold() {
        for reading in [
            CameraReading(), // Still hunting
            CameraReading(aeLocked: true, afLocked: true), // Settled
            CameraReading(aeLocked: true) // Focus taken back
        ] {
            let pair = VFXLockState(
                reading: reading, light: .init(), exposureFocusOn: true, whiteBalanceOn: false
            )
            #expect(!pair.isOn)
            #expect(pair.detail == "Holds exposure, focus, and white balance")
            let add = pair.toggles(for: !pair.isOn)
            #expect(!add.exposureFocus && add.whiteBalance)
        }

        let withBalance = VFXLockState(
            reading: .init(aeLocked: true, awbLocked: true), light: .init(),
            exposureFocusOn: true, whiteBalanceOn: true
        )
        #expect(withBalance.isOn)
        #expect(withBalance.detail == "Holds exposure and white balance. Focus is not locked.")
        let release = withBalance.toggles(for: !withBalance.isOn)
        #expect(release.exposureFocus && release.whiteBalance)
    }

    @Test("Lock for VFX leaves manual settings in place and preserves locking on record")
    func vfxLockManualSettings() {
        for (light, togglePair, toggleBalance) in [
            (Setup.Light(), true, true),
            (Setup.Light(way: .hand), true, true),
            (Setup.Light(focus: .fixed), true, true),
            (Setup.Light(whiteByHand: true), true, false),
            (Setup.Light(way: .hand, focus: .fixed), false, true),
            (Setup.Light(way: .hand, whiteByHand: true), true, false),
            (Setup.Light(whiteByHand: true, focus: .fixed), true, false),
            (Setup.Light(way: .hand, whiteByHand: true, focus: .fixed), false, false)
        ] {
            let lock = VFXLockState(reading: .init(), light: light, exposureFocusOn: false, whiteBalanceOn: false)
            let allManual = !togglePair && !toggleBalance
            #expect(lock.isOn == allManual)
            #expect(lock.isHeldByHand == allManual)
            #expect(lock.detail == (allManual ? "Held by your manual settings." : "Holds exposure, focus, and white balance"))
            let engage = lock.toggles(for: true)
            #expect(engage.exposureFocus == togglePair)
            #expect(engage.whiteBalance == toggleBalance)
        }
        let waiting = VFXLockState(reading: .init(), light: .init(way: .held), exposureFocusOn: false, whiteBalanceOn: false)
        #expect(!waiting.isOn)
        #expect(waiting.detail == "Locks when you record.")
    }

    #if targetEnvironment(simulator)
    @Test("Tapping Lock for VFX again after losing focus releases both locks")
    @MainActor
    func vfxLockTapSequence() throws {
        let suite = "vfx-taps-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = WitnessStore()
        store.ways = Ways(defaults: defaults)
        let backend = LiveWitnessBackend(store: store)
        #expect(!store.vfxLock.isOn)
        backend.setVFXLock(!store.vfxLock.isOn)
        #expect(store.reading.aeLocked && store.reading.afLocked && store.reading.awbLocked)
        #expect(store.vfxLock.isOn)
        store.reading.afLocked = false
        #expect(store.vfxLock.isOn)
        #expect(store.vfxLock.detail == "Holds exposure and white balance. Focus is not locked.")
        backend.setVFXLock(!store.vfxLock.isOn)
        #expect(!store.reading.aeLocked && !store.reading.afLocked && !store.reading.awbLocked)
        #expect(!store.vfxLock.isOn)
    }
    #endif

    @Test("Markdown trimming and bracket scanning match the original rules on mixed text")
    func scriptParserEquivalence() {
        // Exercise the old, deliberately quadratic rules only on small inputs.
        func originalMarkdown(_ text: String, title: String?) -> (title: String, body: String) {
            var lines = ScriptDocumentParser.normalizeText(text)
                .split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            while lines.first?.trimmingCharacters(in: .whitespaces).isEmpty == true { lines.removeFirst() }
            while lines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { lines.removeLast() }
            var resolved = title
            if title == nil, let first = lines.first,
               let heading = ScriptDocumentParser.parseHeading(first.trimmingCharacters(in: .whitespaces)),
               heading.level == 1 {
                resolved = heading.title
                lines.removeFirst()
                while lines.first?.trimmingCharacters(in: .whitespaces).isEmpty == true { lines.removeFirst() }
            }
            let name = (resolved ?? "Fallback").trimmingCharacters(in: .whitespacesAndNewlines)
            return (String(name.prefix(ScriptProject.maxTitleLength)), lines.joined(separator: "\n"))
        }

        func originalTokens(_ body: String) -> (words: [String], cues: [ScriptCue], preview: String, segments: [[ScriptSegment]]) {
            var words: [String] = []
            var cues: [ScriptCue] = []
            var preview = ""
            var paragraphs: [[ScriptSegment]] = []
            var beat = 0
            for raw in body.split(separator: "\n") {
                let line = raw.trimmingCharacters(in: .whitespaces)
                if let heading = ScriptDocumentParser.parseHeading(line) {
                    paragraphs.append([.heading(index: beat, title: heading.title, wordIndex: words.count)])
                    beat += 1
                    continue
                }
                var segments: [ScriptSegment] = []
                func speak(_ chunk: Substring) {
                    let spoken = chunk.split(whereSeparator: \.isWhitespace).map(String.init)
                    guard !spoken.isEmpty else { return }
                    segments.append(.spoken(words: spoken, startWordIndex: words.count))
                    words += spoken
                }
                let start = words.count
                var rest = line[...]
                while let open = rest.firstIndex(of: "[") {
                    speak(rest[..<open])
                    let tail = rest[open...].dropFirst()
                    if let close = tail.firstIndex(of: "]"), !tail[..<close].contains("[") {
                        let text = tail[..<close].trimmingCharacters(in: .whitespacesAndNewlines)
                        if !text.isEmpty {
                            cues.append(ScriptCue(wordIndex: words.count, text: text, normalized: text.lowercased()))
                            segments.append(.cue(text: text, normalized: text.lowercased(), wordIndex: words.count))
                        }
                        rest = tail[close...].dropFirst()
                    } else {
                        let end = rest[open...].firstIndex(where: \.isWhitespace) ?? rest.endIndex
                        speak(rest[open..<end])
                        rest = rest[end...]
                    }
                }
                speak(rest)
                if !segments.isEmpty { paragraphs.append(segments) }
                if preview.isEmpty { preview = words[start...].joined(separator: " ") }
            }
            return (words, cues, preview, paragraphs)
        }

        var seed: UInt64 = 0xBADC0DE
        func pick(_ count: Int) -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1
            return Int((seed >> 32) % UInt64(count))
        }
        let pieces = [" ", "\t", "\r", "\n", "\r\n", "\u{2003}", "[", "]", "[ ", "[]", "[ Cut ]",
                      "[a [b]", "[[x]]", "a[b", "é", "中", "🟠", "word", "# ", "## Beat", "!", ","]
        for i in 0..<400 {
            var text = i.isMultiple(of: 3) ? "\n\t\n# Scene\n \n" : ""
            for _ in 0..<pick(80) { text += pieces[pick(pieces.count)] }
            let title = i.isMultiple(of: 4) ? "Saved" : nil
            let header = title.map { "---\r\ntitle: \($0)\r\n---\r\n" } ?? ""
            let source = (i.isMultiple(of: 2) ? "\u{FEFF}" : "") + header + text
            let draft = ScriptDocumentParser.parseMarkdown(source, fallbackTitle: "Fallback")
            let old = originalMarkdown(text, title: title)
            #expect(draft.title == old.title)
            #expect(draft.body == old.body)
            let doc = ScriptDocumentParser.parse(draft.body)
            let tokens = originalTokens(old.body)
            #expect(doc.displayWords == tokens.words)
            #expect(doc.cues == tokens.cues)
            #expect(doc.openingPreview == tokens.preview)
            #expect(doc.paragraphs.map(\.segments) == tokens.segments)
        }
    }

    @Test("Large blank and unclosed or nested script lines finish in bounded time")
    func scriptParserLargeInputs() {
        let blanks = String(repeating: "\n", count: 1_000_000)
        let opens = String(repeating: "[ ", count: 150_000)
        let start = ContinuousClock.now
        let blank = ScriptDocumentParser.parseMarkdown(blanks)
        #expect(blank.body.isEmpty)
        #expect(blank.title == "Untitled Script")
        let promoted = ScriptDocumentParser.parseMarkdown("# Title\n" + blanks + "end\n \n")
        #expect(promoted.title == "Title" && promoted.body == "end")
        for suffix in ["", "Cut]"] {
            let doc = ScriptDocumentParser.parse(opens + suffix)
            let count = suffix.isEmpty ? 150_000 : 149_999
            #expect(doc.displayWords.count == count)
            #expect(doc.displayWords.allSatisfy { $0 == "[" })
            let cues = suffix.isEmpty ? [] : [ScriptCue(wordIndex: count, text: "Cut", normalized: "cut")]
            #expect(doc.cues == cues)
            #expect(doc.paragraphs.first?.segments.count == 150_000)
        }
        #expect(start.duration(to: .now) < .seconds(60))
    }

    @Test("Take numbers ignore invalid values, count unnumbered recordings and saturate")
    func nextTakeBounds() {
        var take = RecordingBundle(
            url: URL(filePath: "/take.witness"), name: "take", date: .distantPast, modeName: "", mainKind: "",
            parts: [], durationSeconds: 0, sizeBytes: 0, formatSummary: "", health: .clean, healthSummary: "",
            verdictWord: nil, droppedTotal: 0, mainDropped: 0, unfinished: false, recovered: false,
            flagged: false, isSimulated: false, isExternal: false, hasVideo: false, hasMesh: false,
            hasDepth: false, hasHDRI: false, hasRoomTone: false, hasIR: false, hasCleanPlate: false,
            hasSurvey: false, hasObjectScan: false, hasRoomPlan: false, hasFaceScan: false, hasManifest: false,
            slateCode: nil, notes: "", primaryVideoURL: nil, primaryColorSpace: .rec709, scriptID: "intro"
        )
        for number in [Int.max, Int.min, 0, 1_000_000] {
            take.scriptTakeNumber = number
            #expect(ScriptTakeHelper.nextTakeNumber(for: "intro", in: [take]) == 2)
        }
        let invalid = take
        take.scriptTakeNumber = 12
        #expect(ScriptTakeHelper.nextTakeNumber(for: "intro", in: [invalid, take]) == 13)
        take.scriptTakeNumber = 999_999
        #expect(ScriptTakeHelper.nextTakeNumber(for: "intro", in: [take]) == 999_999)
        #expect(ScriptTakeHelper.nextTakeNumber(for: "other", in: [take]) == 1)
    }

    @Test("Prompter restores normal scripts and skips oversized UTF-8 text")
    func prompterScriptLimit() throws {
        let suite = "prompter-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = PrompterEngine.scriptDefaultsKey
        let oversized = String(repeating: "é", count: ScriptDocumentParser.maxFileBytes / 2 + 1)
        defaults.set(oversized, forKey: key)
        let prompter = PrompterEngine(defaults: defaults)
        #expect(prompter.script.isEmpty)
        #expect(defaults.string(forKey: key) == nil)
        prompter.updateScript("Read [pause] this")
        prompter.updateScript(oversized)
        #expect(defaults.string(forKey: key) == "Read [pause] this")
        let restored = PrompterEngine(defaults: defaults)
        #expect(restored.state.words == ["Read", "this"])
    }
}