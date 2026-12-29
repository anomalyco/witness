import Testing
import Foundation
@testable import Witness

@Suite("AsyncTableWriter, BoundedRingBuffer & SessionCoordinator")
struct WritersAndCoordinatorTests {
    @Test("BoundedRingBuffer FIFO, pressure, overflow policies, and concurrency")
    func ringBufferBehavior() async {
        let rb = BoundedRingBuffer<Int>(capacity: 4, policy: .dropNewest)
        #expect(rb.isEmpty && rb.pressure == 0)
        #expect(rb.push(1) && rb.push(2))
        #expect(abs(rb.pressure - 0.5) < 1e-9)
        #expect(rb.push(3) && rb.push(4))
        #expect(rb.isFull && rb.pressure == 1.0)
        #expect(!rb.push(5))
        #expect(rb.overflowCount == 1)
        #expect(rb.pop() == 1)
        #expect(rb.drain() == [2, 3, 4])
        #expect(rb.isEmpty)

        let overwrite = BoundedRingBuffer<Int>(capacity: 3, policy: .dropOldest)
        for i in 1...5 { overwrite.push(i) }
        #expect(overwrite.overflowCount == 2)
        #expect(overwrite.drain() == [3, 4, 5])

        // Concurrent push/pop stress.
        let conc = BoundedRingBuffer<Int>(capacity: 32, policy: .dropNewest)
        await withTaskGroup(of: Void.self) { g in
            for p in 0..<8 {
                g.addTask {
                    for i in 0..<200 { conc.push(p * 1000 + i) }
                }
            }
            for _ in 0..<4 {
                g.addTask {
                    for _ in 0..<100 { _ = conc.pop() }
                }
            }
        }
        #expect(conc.count <= conc.capacity)
        #expect(conc.pressure >= 0 && conc.pressure <= 1)
    }

    @Test("AsyncTableWriter sanitizes commas/newlines, checks columns, handles concurrency, rejects post-close")
    func asyncTableWriter() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "witness-csv-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appending(path: "events.csv")
        let w = try AsyncTableWriter(url: url, header: WitnessCSV.events, flushThreshold: 1024)
        #expect(w.appendRow(["1.0", "marker", "hello, world\nnext\rline", "a,b"]))
        #expect(!w.appendRow(["too", "few"]))
        #expect(!w.appendRawRow("1,2,3,4,5"))

        await withTaskGroup(of: Void.self) { g in
            for t in 0..<6 {
                g.addTask {
                    for i in 0..<50 {
                        _ = w.appendRow(["\(t).\(i)", "marker", "item_\(i)", "1"])
                    }
                }
            }
        }
        await w.close()
        #expect(w.isClosed)
        #expect(!w.appendRow(["99", "marker", "late", "0"]))
        #expect(w.bytesWritten > 0)

        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(text.hasSuffix("\n"))
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        #expect(lines.count == 1 + 1 + 300)
        for line in lines {
            #expect(line.split(separator: ",", omittingEmptySubsequences: false).count == 4)
        }
        #expect(lines[1].contains("hello; world next line"))
    }

    @Test("ARKit handoff waits for capture to stop and settle, including starts and restarts during teardown")
    func arKitHandoffStopAndRestart() async throws {
        for wasStarting in [false, true] {
            let tracker = ARKitHandoffGate.Tracker()
            let id = ObjectIdentifier(tracker)
            if !wasStarting { tracker.recordStarted(id) { true } }
            tracker.beginPause(wasStarting: wasStarting, settleSeconds: 0.04, maxStopWait: 0.5)
            let waiter = Task {
                try await tracker.waitIfNeeded()
                return ClockSync.hostTimeNow()
            }
            if wasStarting {
                // The first start arrives after the initial settle window.
                try await Task.sleep(for: .milliseconds(60))
                tracker.recordStarted(id) { true }
            }
            try await Task.sleep(for: .milliseconds(60))
            if wasStarting {
                tracker.recordStopped(id)
                tracker.recordStarted(id) { true }
                try await Task.sleep(for: .milliseconds(60))
            }
            let stopped = ClockSync.hostTimeNow()
            tracker.recordStopped(id)
            let settled = try await waiter.value
            #expect(settled - stopped >= 0.035 && settled - stopped < 0.4)
        }
    }

    @Test("ARKit handoff survives cancellation and only waits for a missing stop during startup")
    func arKitHandoffCancellationAndTimeout() async throws {
        let tracker = ARKitHandoffGate.Tracker()
        let id = ObjectIdentifier(tracker)
        tracker.recordStarted(id) { true }
        tracker.beginPause(wasStarting: false, settleSeconds: 0, maxStopWait: 0.5)
        let first = Task { try await tracker.waitIfNeeded() }
        try await Task.sleep(for: .milliseconds(20))
        first.cancel()
        await #expect(throws: CancellationError.self) { try await first.value }
        let next = Task {
            try await tracker.waitIfNeeded()
            return ClockSync.hostTimeNow()
        }
        try await Task.sleep(for: .milliseconds(40))
        let stopped = ClockSync.hostTimeNow()
        tracker.recordStopped(id)
        let resumed = try await next.value
        #expect(resumed >= stopped)

        let empty = ARKitHandoffGate.Tracker()
        let start = ClockSync.hostTimeNow()
        empty.beginPause(wasStarting: true, settleSeconds: 0.04, maxStopWait: 0.15)
        try await empty.waitIfNeeded()
        let elapsed = ClockSync.hostTimeNow() - start
        #expect(elapsed >= 0.14 && elapsed < 0.5)

        let idle = ClockSync.hostTimeNow()
        empty.beginPause(wasStarting: false, settleSeconds: 0.04, maxStopWait: 0.5)
        try await empty.waitIfNeeded()
        let settle = ClockSync.hostTimeNow() - idle
        #expect(settle >= 0.035 && settle < 0.4)
    }

    @Test("A custom watchdog cancels a stalled camera start and reports a timeout")
    func sessionCoordinatorWatchdog() async {
        let coord = SessionCoordinator(slowWarningSeconds: 0.1, watchdogTimeoutSeconds: 0.2)
        let result: Result<SessionOwner, Error> = await withCheckedContinuation { completion in
            Task {
                await coord.enqueue(to: .avCapture(multiCam: true), start: {
                    try await Task.sleep(for: .seconds(2))
                    return {}
                }, onComplete: { completion.resume(returning: $0) })
            }
        }
        guard case .failure(let error) = result else {
            Issue.record("The stalled start completed successfully")
            return
        }
        #expect(error.localizedDescription.contains("timed out"))
        #expect(await coord.currentOwner == .none)
    }

    @Test("SessionCoordinator never overlaps owners under rapid concurrent transitions and settles on final target")
    func sessionCoordinatorExclusivity() async {
        actor Tracker {
            var activeCount = 0
            var maxActive = 0
            var activeOwners: [String] = []
            var log: [String] = []

            func beginStart(_ name: String) {
                activeCount += 1
                if activeCount > maxActive { maxActive = activeCount }
                activeOwners.append(name)
                log.append("start:\(name)")
            }
            func endStop(_ name: String) {
                activeCount -= 1
                activeOwners.removeAll { $0 == name }
                log.append("stop:\(name)")
            }
            func snapshot() -> (maxActive: Int, activeCount: Int, owners: [String], log: [String]) {
                (maxActive, activeCount, activeOwners, log)
            }
        }

        let tracker = Tracker()
        let coord = SessionCoordinator()
        let sequence: [SessionOwner] = [
            .avCapture(multiCam: false),
            .arWorld(purpose: "scan"),
            .avPhoto(.probe),
            .arFace,
            .objectCapture,
            .roomPlan,
            .audioOnly,
            .avCapture(multiCam: true),
        ]

        actor Gate {
            private var opened = false
            private var waiters: [CheckedContinuation<Void, Never>] = []
            func wait() async {
                guard !opened else { return }
                await withCheckedContinuation { waiters.append($0) }
            }
            func open() {
                guard !opened else { return }
                opened = true
                let list = waiters
                waiters.removeAll()
                for w in list { w.resume() }
            }
        }

        let firstStarted = Gate()
        let releaseFirst = Gate()
        let firstOwner = sequence[0]
        let lastOwner = sequence[sequence.count - 1]

        // Hold the first owner mid-start so subsequent transitions enqueue in exact, deterministic order.
        let firstTask = Task {
            await coord.transition(to: firstOwner) {
                await tracker.beginStart(firstOwner.label)
                await firstStarted.open()
                await releaseFirst.wait()
                return {
                    await tracker.endStop(firstOwner.label)
                }
            }
        }
        await firstStarted.wait()

        for owner in sequence.dropFirst().dropLast() {
            await coord.enqueue(to: owner, start: {
                await tracker.beginStart(owner.label)
                return {
                    await tracker.endStop(owner.label)
                }
            })
        }

        let finalTask = Task {
            await coord.transition(to: lastOwner) {
                await tracker.beginStart(lastOwner.label)
                return {
                    await tracker.endStop(lastOwner.label)
                }
            }
        }
        let expectedGen = UInt64(sequence.count)
        while await coord.generation < expectedGen {
            await Task.yield()
        }
        await releaseFirst.open()
        #expect(await firstTask.value == lastOwner)
        #expect(await finalTask.value == lastOwner)

        let finalOwner = await coord.currentOwner
        let snap = await tracker.snapshot()
        #expect(snap.maxActive == 1, "Two camera owners overlapped! log=\(snap.log)")
        #expect(snap.activeCount == 1)
        #expect(finalOwner == .avCapture(multiCam: true))
        #expect(snap.owners == [SessionOwner.avCapture(multiCam: true).label])
        // Coalescing should have skipped at least several intermediate targets.
        let starts = snap.log.filter { $0.hasPrefix("start:") }.count
        #expect(starts < sequence.count)

        await coord.stopAll()
        let afterStop = await tracker.snapshot()
        #expect(afterStop.activeCount == 0)
        #expect(await coord.currentOwner == .none)
    }
}
