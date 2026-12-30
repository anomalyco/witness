import Testing
import Foundation
import CoreMedia
@testable import Witness

@Suite("ClockSync, DropTracker & Health")
struct ClockAndDropTests {
    private func makeTempDir() throws -> URL {
        let u = FileManager.default.temporaryDirectory.appending(path: "witness-clock-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    @Test("DropTracker maintains written + dropped == expectedSlots with zero double-counting")
    func dropTrackerZeroDoubleCount() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let csv = dir.appending(path: "drops.csv")
        let dt = DropTracker(csvURL: csv)
        dt.register(stream: "face", nominalFPS: 30, isCFR: true)

        // Pre-first-frame drop must be ignored_boundary!
        let pre = dt.recordDrop(stream: "face", kind: .captureDrop, tHost: 9.9, reason: "FrameWasLate")
        #expect(pre.kind == .ignoredBoundary)

        let t0 = 10.0
        let step = 1.0 / 30.0
        // Slot 0 written
        #expect(dt.recordWritten(stream: "face", tHost: t0) == (0, 0))
        // Slot 1 explicit capture_drop -> slot 2 written (must NOT also emit pts_gap!)
        dt.recordDrop(stream: "face", kind: .captureDrop, tHost: t0 + step, reason: "FrameWasLate")
        #expect(dt.recordWritten(stream: "face", tHost: t0 + 2 * step) == (1, 2))
        // Slot 3 explicit writer_not_ready, slot 4 silent gap -> slot 5 written (only 1 pts_gap!)
        dt.recordDrop(stream: "face", kind: .writerNotReady, tHost: t0 + 3 * step, reason: "writer_not_ready")
        #expect(dt.recordWritten(stream: "face", tHost: t0 + 5 * step) == (2, 5))
        // Slot 6 & 7 silent gap -> slot 8 written (2 pts_gap)
        #expect(dt.recordWritten(stream: "face", tHost: t0 + 8 * step) == (3, 8))
        // Slot 9 thermal shed -> slot 10 written (0 pts_gap)
        dt.recordDrop(stream: "face", kind: .thermalShed, tHost: t0 + 9 * step, reason: "thermal_shed")
        #expect(dt.recordWritten(stream: "face", tHost: t0 + 10 * step) == (4, 10))

        dt.stop()
        // Post-stop drop must be ignored_boundary!
        let post = dt.recordDrop(stream: "face", kind: .captureDrop, tHost: t0 + 11 * step, reason: "Discontinuity")
        #expect(post.kind == .ignoredBoundary)
        await dt.close()

        let st = try #require(dt.stats(for: "face"))
        #expect(st.writtenFrames == 5)
        #expect(st.droppedFrames == 6) // slots 1, 3, 4, 6, 7, 9
        #expect(st.expectedSlots == 11)
        #expect(st.writtenFrames + st.droppedFrames == st.expectedSlots)
        #expect(st.boundaryIgnored == 2)
        #expect(st.thermalShed == 1)
        #expect(st.reasons["pts_gap"] == 3)
        #expect(st.reasons["FrameWasLate"] == 1)
        #expect(st.reasons["writer_not_ready"] == 1)

        let parsed = DropTracker.readCSV(at: csv)
        #expect(parsed.filter { $0.kind == .ignoredBoundary }.count == 2)
        let csvText = try String(contentsOf: csv, encoding: .utf8)
        #expect(csvText.hasSuffix("\n"))
    }

    @Test("DropTracker isolates streams: face=0, room=10, face_depth=3")
    func dropTrackerStreamIsolation() {
        let dt = DropTracker()
        dt.register(stream: "face", nominalFPS: 30, isCFR: true)
        dt.register(stream: "room", nominalFPS: 60, isCFR: true)
        dt.register(stream: "face_depth", nominalFPS: 30, isCFR: false)

        for i in 0..<30 {
            dt.recordWritten(stream: "face", tHost: 100.0 + Double(i) / 30.0)
        }
        let roomDropped = Set(stride(from: 5, to: 55, by: 5)) // 10 drops
        for i in 0..<60 {
            let t = 100.0 + Double(i) / 60.0
            if roomDropped.contains(i) {
                if i % 10 == 0 {
                    dt.recordDrop(stream: "room", kind: .captureDrop, tHost: t, reason: "OutOfBuffers")
                }
                // Odd multiples of 5 are silent PTS gaps!
            } else {
                dt.recordWritten(stream: "room", tHost: t)
            }
        }
        dt.recordWritten(stream: "face_depth", tHost: 100.0)
        for k in 1...3 {
            dt.recordDrop(stream: "face_depth", kind: .ringOverflow, tHost: 100.0 + Double(k) * 0.05, reason: "ring_overflow")
        }
        dt.recordWritten(stream: "face_depth", tHost: 100.5)

        let map = dt.dropsByStream()
        #expect(map["face"] == 0)
        #expect(map["room"] == 10)
        #expect(map["face_depth"] == 3)
        let rStats = dt.stats(for: "room")!
        #expect(rStats.writtenFrames == 50 && rStats.expectedSlots == 60)
        #expect(rStats.writtenFrames + rStats.droppedFrames == rStats.expectedSlots)
    }

    @Test("ClockSync anchors, driftPpm, frameDuration, and JSON round-trip")
    func clockSyncReportAndDrift() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let cs = ClockSync()
        cs.beginSession(fps: 29.97, queryNTP: false)
        let wall = ClockSync.sampleWallClockAnchor()
        #expect(wall.bracketS >= 0 && wall.bracketS < 0.5)
        #expect(ClockSync.machContinuousMinusAbsoluteSeconds().isFinite)
        #expect(ClockSync.frameDuration(forFPS: 23.976) == CMTime(value: 1001, timescale: 24_000))
        #expect(ClockSync.frameDuration(forFPS: 29.97) == CMTime(value: 1001, timescale: 30_000))
        #expect(ClockSync.frameDuration(forFPS: 240) == CMTime(value: 1, timescale: 240))
        #expect(ClockSync.formatSeconds(3661.5, fps: 30) == "01:01:01:15")

        var report = cs.report()
        report.anchors = [
            .init(tHost: 100.0, tSync: 99.9, offsetS: 0.100000, relativeRate: 1.0),
            .init(tHost: 110.0, tSync: 109.89975, offsetS: 0.100250, relativeRate: 1.000025),
        ]
        let ppm = try #require(report.driftPpm)
        #expect(abs(ppm - 25.0) < 0.01)

        let url = dir.appending(path: "clock_sync.json")
        ClockSync.writeReport(report, to: url)
        let back = try #require(ClockSync.readReport(from: url))
        #expect(back.canonicalClock == "mach_absolute_time_cmclock_host")
        #expect(back.anchors.count == 2)
        #expect(abs((back.driftPpm ?? 0) - 25.0) < 0.01)
    }

    @Test("JudgeEngine handles NaN/huge jumps, preserves atSeconds across empty buckets, counts blind in lostShare, uses maxISO")
    func judgeEngineFixes() {
        let j = JudgeEngine()
        // NaN and absurd jump must not crash or OOM.
        j.recordFrame(tHost: .nan, turningRadS: 1, exposureS: 0.01, focalPx: 1000, widthPx: 1920, iso: 200, maxISO: 6400, underexposedStops: 0)
        // Bucket 0 (0.0s): ISO 2500 with maxISO 6400 is NOT dark (2500/6400 = 0.39 < 0.8; v1 divided by 2000!).
        for i in 0..<4 {
            j.recordFrame(tHost: 10.0 + Double(i) * 0.1, turningRadS: 0.05, exposureS: 1.0 / 60.0, focalPx: 1500, widthPx: 1920, iso: 2500, maxISO: 6400, underexposedStops: 0)
        }
        // Leave buckets 1..9 empty (5 s gap), then inject a fast/blind bucket at t=15.0 (bucket 10 -> 5.0 s).
        for i in 0..<4 {
            j.recordFrame(tHost: 15.0 + Double(i) * 0.1, turningRadS: 0.05, exposureS: 1.0 / 60.0, focalPx: 1500, widthPx: 1920, iso: 400, maxISO: 6400, underexposedStops: 0, lost: false, blind: true)
        }
        // Add normal bucket at t=16.0 and huge jump ignored.
        for i in 0..<4 {
            j.recordFrame(tHost: 16.0 + Double(i) * 0.1, turningRadS: 0.05, exposureS: 1.0 / 60.0, focalPx: 1500, widthPx: 1920, iso: 400, maxISO: 6400, underexposedStops: 0)
        }
        j.recordFrame(tHost: 1e12, turningRadS: 0, exposureS: 0.01, focalPx: 1500, widthPx: 1920, iso: 400, maxISO: 6400, underexposedStops: 0)

        let v = j.verdict()
        #expect(v.darkShare == 0.0)
        #expect(v.lostShare > 0.30 && v.lostShare < 0.36) // 4/12 blind frames counted!
        #expect(v.atSeconds == 5.0) // NOT shifted to 0.5 s by empty buckets!
    }

    @Test("CoachEngine never permanently silences persistent warnings")
    func coachPersistentWarnings() {
        let suite = "witness.test.coach.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let coach = CoachEngine(defaults: defaults)

        // Trigger and clear `.slower` 5 times; it must still appear on the 5th!
        var t = 0.0
        for _ in 0..<5 {
            _ = coach.update(signal: .slower, at: t); t += 0.8
            let shown = coach.update(signal: .slower, at: t)
            #expect(shown?.text == "Slower")
            t += 1.5
            _ = coach.update(signal: nil, at: t); t += 0.8
            #expect(coach.update(signal: nil, at: t) == nil)
            t += 0.5
        }
        #expect(!coach.isLearned(.slower))
        #expect(!coach.isLearned(.moreLight))
    }

    @Test("HealthEvaluator flags silent depth gaps without false positives")
    func healthEvaluatorDepthGaps() {
        func stat(
            _ stream: String,
            fps: Double = 30,
            written: Int,
            first: Double,
            last: Double,
            maxDtMs: Double = 33.4,
            thermalShed: Int = 0
        ) -> StreamDropStats {
            StreamDropStats(
                stream: stream,
                nominalFPS: fps,
                writtenFrames: written,
                expectedSlots: written + thermalShed,
                droppedFrames: thermalShed,
                boundaryIgnored: 0,
                thermalShed: thermalShed,
                minDtMs: written > 1 ? 33.3 : 0,
                medianDtMs: written > 1 ? 33.3 : 0,
                maxDtMs: written > 1 ? maxDtMs : 0,
                firstTHost: first,
                lastTHost: last,
                reasons: [:]
            )
        }

        let face40 = stat("face", written: 1200, first: 100, last: 140)
        // Continuous depth stays CLEAN.
        let clean = HealthEvaluator.evaluate(.init(
            streamStats: [face40, stat("face_depth", written: 1200, first: 100.01, last: 139.99)],
            mainStream: "face", audioExpected: false
        ))
        #expect(clean.grade == .clean)

        // Leading, trailing, interior, and completely silent face_depth all warn with depth_gap.
        let leading = HealthEvaluator.evaluate(.init(
            streamStats: [face40, stat("face_depth", written: 600, first: 120.2, last: 140)],
            mainStream: "face", audioExpected: false
        ))
        #expect(leading.grade == .warn)
        #expect(leading.issues.first(where: { $0.code == "depth_gap" })?.atSeconds == 0)

        let trailing = HealthEvaluator.evaluate(.init(
            streamStats: [face40, stat("face_depth", written: 432, first: 100.0, last: 114.4)],
            mainStream: "face", audioExpected: false
        ))
        #expect(trailing.grade == .warn)
        let trailAt = trailing.issues.first(where: { $0.code == "depth_gap" })?.atSeconds ?? -1
        #expect(abs(trailAt - 14.4) < 0.01)

        let interior = HealthEvaluator.evaluate(.init(
            streamStats: [
                stat("face", written: 4440, first: 100, last: 248),
                stat("face_depth", written: 1724, first: 100, last: 248, maxDtMs: 43_856, thermalShed: 90),
            ],
            mainStream: "face", audioExpected: false
        ))
        #expect(interior.issues.contains { $0.code == "depth_gap" })

        let emptyFaceDepth = HealthEvaluator.evaluate(.init(
            streamStats: [face40, stat("face_depth", written: 0, first: 0, last: 0)],
            mainStream: "face", audioExpected: false
        ))
        #expect(emptyFaceDepth.grade == .warn)
        #expect(emptyFaceDepth.issues.contains { $0.code == "depth_gap" })

        // Thermal-shed-explained trailing pause is not double-warned as depth_gap.
        let shedOnly = HealthEvaluator.evaluate(.init(
            streamStats: [face40, stat("face_depth", written: 1110, first: 100, last: 137, thermalShed: 90)],
            mainStream: "face", audioExpected: false
        ))
        #expect(shedOnly.issues.contains { $0.code == "thermal_shed" })
        #expect(!shedOnly.issues.contains { $0.code == "depth_gap" })

        // Non-LiDAR 0-frame room_depth, short (< 3 s) takes, and separate scan_depth spans stay CLEAN.
        let nonLidar = HealthEvaluator.evaluate(.init(
            streamStats: [
                stat("back", written: 300, first: 200, last: 210),
                stat("room_depth", fps: 15, written: 0, first: 0, last: 0),
                stat("scan", written: 150, first: 50, last: 55),
                stat("scan_depth", fps: 15, written: 75, first: 50, last: 55, maxDtMs: 67),
            ],
            mainStream: "back", audioExpected: false
        ))
        #expect(nonLidar.grade == .clean)

        let shortTake = HealthEvaluator.evaluate(.init(
            streamStats: [
                stat("face", written: 90, first: 10, last: 12.96),
                stat("face_depth", fps: 15, written: 12, first: 10, last: 10.73),
            ],
            mainStream: "face", audioExpected: false
        ))
        #expect(shortTake.grade == .clean)
    }
}
