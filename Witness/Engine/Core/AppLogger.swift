import Foundation
import os

/// Thread-safe foreground/background gate preventing Metal/GPU command submission while backgrounded.
/// Uses a recursive mutex so `withForegroundCommit` blocks `setBackgrounded(true)` until
/// `commandBuffer.commit()` returns without deadlocking if `body` reads `isBackgrounded` or nests.
enum AppForegroundGate {
    private final class Storage: @unchecked Sendable {
        let lock = NSRecursiveLock()
        var isBackgrounded = false
    }
    private static let storage = Storage()

    static var isBackgrounded: Bool {
        storage.lock.lock()
        defer { storage.lock.unlock() }
        return storage.isBackgrounded
    }

    static func setBackgrounded(_ bg: Bool) {
        storage.lock.lock()
        defer { storage.lock.unlock() }
        storage.isBackgrounded = bg
    }

    /// Executes `body` while holding the gate lock so `setBackgrounded(true)` cannot complete
    /// until `body` returns. Returns `nil` without invoking `body` if already backgrounded.
    /// Keep `body` minimal (e.g. `commandBuffer.commit()` only — never `waitUntilCompleted()` or `nextDrawable()`).
    @discardableResult
    static func withForegroundCommit<T>(_ body: () throws -> T) rethrows -> T? {
        storage.lock.lock()
        defer { storage.lock.unlock() }
        guard !storage.isBackgrounded else { return nil }
        return try body()
    }
}

/// Async buffered rotating logger writing to `Documents/log.txt` (rotating to `log.prev.txt` when > 512 KB).
/// Never wipes a prior crash log on launch and never installs an unsafe `NSSetUncaughtExceptionHandler`.
final class AppLogger: @unchecked Sendable {
    enum Level: String, Sendable {
        case debug = "DBG"
        case info = "INF"
        case warn = "WRN"
        case error = "ERR"
    }

    static let shared = AppLogger()
    static let maxFileBytes: Int = 512 * 1024

    private struct State {
        var buffer = Data()
        var flushScheduled = false
        var immediateScheduled = false
        var started = false
        var directory: URL
        var maxBytes: Int
    }

    private let lock: OSAllocatedUnfairLock<State>
    private let queue = DispatchQueue(label: "anomaly.witness.logger", qos: .utility)
    private let osLog = Logger(subsystem: "anomaly.witness", category: "engine")
    private let isoStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private var handle: FileHandle?
    private var currentSize: Int = 0

    init(
        directory: URL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0],
        maxBytes: Int = AppLogger.maxFileBytes
    ) {
        self.lock = OSAllocatedUnfairLock(initialState: State(directory: directory, maxBytes: max(4096, maxBytes)))
    }

    deinit {
        try? handle?.close()
    }

    var logURL: URL {
        lock.withLock { $0.directory.appending(path: "log.txt") }
    }

    var previousLogURL: URL {
        lock.withLock { $0.directory.appending(path: "log.prev.txt") }
    }

    /// Marks a new app launch in the log while preserving any prior `log.txt` (rotating only if > maxBytes).
    func start() {
        let already = lock.withLock { s -> Bool in
            if s.started { return true }
            s.started = true
            return false
        }
        guard !already else { return }
        log(.info, "app", "--- opened after \(Self.processAgeMs()) ms ---")
        flushAsync()
    }

    static func debug(_ category: String, _ message: String) { shared.log(.debug, category, message) }
    static func info(_ category: String, _ message: String) { shared.log(.info, category, message) }
    static func warn(_ category: String, _ message: String) { shared.log(.warn, category, message) }
    static func error(_ category: String, _ message: String) { shared.log(.error, category, message) }

    func log(_ level: Level, _ category: String, _ message: String) {
        let stamp = Date.now.formatted(isoStyle)
        let clean = message.replacingOccurrences(of: "\r", with: " ")
        let line = "\(stamp) [\(level.rawValue)] [\(category)] \(clean)\n"

        switch level {
        case .debug: osLog.debug("[\(category, privacy: .public)] \(clean, privacy: .public)")
        case .info: osLog.info("[\(category, privacy: .public)] \(clean, privacy: .public)")
        case .warn: osLog.warning("[\(category, privacy: .public)] \(clean, privacy: .public)")
        case .error: osLog.error("[\(category, privacy: .public)] \(clean, privacy: .public)")
        }

        let (scheduleDelayed, scheduleImmediate) = lock.withLock { s -> (Bool, Bool) in
            s.buffer.append(contentsOf: line.utf8)
            // Cap in-memory buffer at 1 MB if disk stalls, aligning the cut to a line or UTF-8 boundary.
            if s.buffer.count > 1_048_576 {
                let base = s.buffer.startIndex
                let end = s.buffer.endIndex
                let startCut = base + (s.buffer.count - 524_288)
                let nlLimit = min(end, startCut + 4096)
                let cut: Data.Index
                if let nl = s.buffer[startCut..<nlLimit].firstIndex(of: 0x0A) {
                    cut = nl + 1
                } else {
                    var idx = startCut
                    while idx < end, (s.buffer[idx] & 0xC0) == 0x80 {
                        idx += 1
                    }
                    cut = idx
                }
                s.buffer.removeFirst(cut - base)
            }
            let isLifecycle = category == "session" || category == "capture" || category == "arscan"
                || category == "hdri" || category == "facescan" || category == "object"
                || category == "roomplan" || category == "audio" || category == "app"
                || category == "calibration"
            let urgent = level == .error || level == .warn || isLifecycle || s.buffer.count >= 16_384
            if urgent {
                guard !s.immediateScheduled else { return (false, false) }
                s.immediateScheduled = true
                s.flushScheduled = true
                return (false, true)
            }
            guard !s.flushScheduled else { return (false, false) }
            s.flushScheduled = true
            return (true, false)
        }

        if scheduleImmediate {
            let syncNow = (level == .error)
            queue.async { [weak self] in self?.drainOnQueue(sync: syncNow) }
        } else if scheduleDelayed {
            queue.asyncAfter(deadline: .now() + 0.25) { [weak self] in self?.drainOnQueue() }
        }
    }

    func flushAsync() {
        queue.async { [weak self] in self?.drainOnQueue(sync: true) }
    }

    func flush() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            queue.async { [weak self] in
                self?.drainOnQueue(sync: true)
                cont.resume()
            }
        }
    }

    private func drainOnQueue(sync: Bool = false) {
        let (chunk, dir, maxBytes) = lock.withLock { s -> (Data, URL, Int) in
            let out = s.buffer
            s.buffer.removeAll(keepingCapacity: true)
            s.flushScheduled = false
            s.immediateScheduled = false
            return (out, s.directory, s.maxBytes)
        }
        guard !chunk.isEmpty || sync else { return }

        let fm = FileManager.default
        let url = dir.appending(path: "log.txt")
        let prev = dir.appending(path: "log.prev.txt")

        if handle == nil {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            if !fm.fileExists(atPath: url.path) {
                fm.createFile(atPath: url.path, contents: nil)
            }
            if let h = try? FileHandle(forWritingTo: url) {
                currentSize = Int((try? h.seekToEnd()) ?? 0)
                handle = h
            }
        }

        if !chunk.isEmpty, handle != nil, currentSize + chunk.count > maxBytes, currentSize > 0 {
            try? handle?.synchronize()
            try? handle?.close()
            handle = nil
            currentSize = 0
            try? fm.removeItem(at: prev)
            let rotated: Bool
            do {
                try fm.moveItem(at: url, to: prev)
                rotated = true
            } catch {
                rotated = !fm.fileExists(atPath: url.path)
            }
            if rotated {
                fm.createFile(atPath: url.path, contents: nil)
                handle = try? FileHandle(forWritingTo: url)
                currentSize = 0
            } else if let h = try? FileHandle(forWritingTo: url) {
                // Rotation failed while log.txt still exists; avoid truncating it.
                currentSize = Int((try? h.seekToEnd()) ?? 0)
                handle = h
            }
        }

        var failedChunk: Data?
        if !chunk.isEmpty {
            if let h = handle {
                do {
                    try h.write(contentsOf: chunk)
                    currentSize += chunk.count
                } catch {
                    try? h.close()
                    handle = nil
                    currentSize = 0
                    failedChunk = chunk
                }
            } else {
                failedChunk = chunk
            }
        }
        if let failedChunk {
            lock.withLock { s in
                var combined = failedChunk
                combined.append(s.buffer)
                if combined.count > 1_048_576 {
                    combined.removeFirst(combined.count - 524_288)
                }
                s.buffer = combined
            }
        }

        if sync {
            try? handle?.synchronize()
        }
    }

    static func processAgeMs() -> Int {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return 0 }
        let t = info.kp_proc.p_starttime
        let start = Double(t.tv_sec) + Double(t.tv_usec) / 1_000_000.0
        return max(0, Int((Date.now.timeIntervalSince1970 - start) * 1000.0))
    }
}
