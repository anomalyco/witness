import Foundation
import CoreMedia
import os

/// Append-only, flushed `journal.jsonl` write-ahead log (WAL) for every `.witness` bundle capture.
/// Events: `begin`, `part_start`, `checkpoint`, `marker`, `drop`, `part_end`, `finalize_start`, `committed`.
final class TakeJournal: @unchecked Sendable {
    enum EventKind: String, Codable, Sendable {
        case begin
        case partStart = "part_start"
        case checkpoint
        case marker
        case drop
        case partEnd = "part_end"
        case finalizeStart = "finalize_start"
        case committed
    }

    struct Entry: Sendable {
        let seq: Int
        let event: EventKind
        let tHost: Double
        let wallISO: String
        let fields: [String: String]
    }

    let url: URL
    private let queue = DispatchQueue(label: "anomaly.witness.journal", qos: .utility)
    private let lock = OSAllocatedUnfairLock(initialState: (seq: 0, closed: false, committed: false))
    private var handle: FileHandle?

    init(bundleURL: URL, append: Bool = true) throws {
        self.url = bundleURL.appending(path: "journal.jsonl")
        let fm = FileManager.default
        try fm.createDirectory(at: bundleURL, withIntermediateDirectories: true)
        var initialSeq = 0
        if append, fm.fileExists(atPath: url.path) {
            let existing = Self.readEntries(at: url)
            initialSeq = (existing.last?.seq ?? -1) + 1
            // Ensure existing file ends with newline before appending.
            if let data = try? Data(contentsOf: url), let last = data.last, last != 0x0A {
                if let h = try? FileHandle(forWritingTo: url) {
                    _ = try? h.seekToEnd()
                    try? h.write(contentsOf: Data([0x0A]))
                    try? h.close()
                }
            }
        } else {
            try? fm.removeItem(at: url)
            fm.createFile(atPath: url.path, contents: nil)
        }
        let h = try FileHandle(forWritingTo: url)
        _ = try h.seekToEnd()
        self.handle = h
        let startSeq = initialSeq
        lock.withLock { $0.seq = startSeq }
    }

    deinit {
        try? handle?.close()
    }

    /// Appends a JSONL record asynchronously and flushes (`fsync` for lifecycle events).
    func record(_ event: EventKind, tHost: Double = CMClockGetTime(CMClockGetHostTimeClock()).seconds, fields: [String: Any] = [:]) {
        let durable = event != .drop && event != .checkpoint
        enqueueEvent(event, tHost: tHost, fields: fields, sync: durable, closeAfter: false, completion: nil)
    }

    /// Appends a JSONL record and awaits durable `fsync`.
    func recordAndSync(_ event: EventKind, tHost: Double = CMClockGetTime(CMClockGetHostTimeClock()).seconds, fields: [String: Any] = [:]) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            enqueueEvent(event, tHost: tHost, fields: fields, sync: true, closeAfter: false) {
                cont.resume()
            }
        }
    }

    /// Marks the bundle committed and closes the file handle durably.
    func commitAndClose(fields: [String: Any] = [:]) async {
        let now = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            enqueueEvent(.committed, tHost: now, fields: fields, sync: true, closeAfter: true) {
                cont.resume()
            }
        }
    }

    /// Closes without writing `committed` (used on abort/test crash simulation).
    func closeWithoutCommit() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            lock.withLockUnchecked { s in
                s.closed = true
                queue.async { [self] in
                    try? self.handle?.synchronize()
                    try? self.handle?.close()
                    self.handle = nil
                    cont.resume()
                }
            }
        }
    }

    /// Atomically allocates `seq`, closes on `.committed`, and enqueues onto `queue` under `lock`
    /// so concurrent callers cannot emit duplicate `committed` lines or write `seq` out of order.
    private func enqueueEvent(
        _ event: EventKind,
        tHost: Double,
        fields: [String: Any],
        sync: Bool,
        closeAfter: Bool,
        completion: (@Sendable () -> Void)?
    ) {
        let wall = SafeJSON.isoString()
        let scheduled = lock.withLockUnchecked { s -> Bool in
            let line: Data?
            if !s.closed {
                let seq = s.seq
                s.seq += 1
                if event == .committed {
                    s.committed = true
                    s.closed = true
                }
                line = Self.encodeLine(seq: seq, event: event, tHost: tHost, wall: wall, fields: fields)
            } else {
                line = nil
            }
            if closeAfter {
                s.closed = true
            }
            guard line != nil || closeAfter || completion != nil else { return false }
            queue.async { [self] in
                if let line { self.writeLineOnQueue(line, sync: sync) }
                if closeAfter {
                    try? self.handle?.synchronize()
                    try? self.handle?.close()
                    self.handle = nil
                }
                completion?()
            }
            return true
        }
        if !scheduled {
            completion?()
        }
    }

    private static func encodeLine(seq: Int, event: EventKind, tHost: Double, wall: String, fields: [String: Any]) -> Data? {
        var obj = fields
        obj["seq"] = seq
        obj["event"] = event.rawValue
        obj["t_host"] = SafeJSON.finite(tHost)
        obj["wall"] = wall
        guard var data = try? SafeJSON.data(from: obj, pretty: false) else { return nil }
        data.append(0x0A)
        return data
    }

    private func writeLineOnQueue(_ line: Data, sync: Bool) {
        guard let h = handle else { return }
        do {
            try h.write(contentsOf: line)
            if sync { try h.synchronize() }
        } catch {
            AppLogger.error("journal", "write failed: \(error.localizedDescription)")
        }
    }

    /// Reads all valid complete lines from a `journal.jsonl` file (ignoring a truncated trailing line).
    static func readEntries(at url: URL) -> [Entry] {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return [] }
        let text = String(decoding: data, as: UTF8.self)
        var out: [Entry] = []
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let lineData = rawLine.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any],
                  let evStr = obj["event"] as? String,
                  let ev = EventKind(rawValue: evStr) else { continue }
            let seq = obj["seq"] as? Int ?? out.count
            let tHost = (obj["t_host"] as? NSNumber)?.doubleValue ?? 0
            let wall = obj["wall"] as? String ?? ""
            var fields: [String: String] = [:]
            for (k, v) in obj where k != "seq" && k != "event" && k != "t_host" && k != "wall" {
                fields[k] = String(describing: v)
            }
            out.append(Entry(seq: seq, event: ev, tHost: tHost, wallISO: wall, fields: fields))
        }
        return out
    }

    /// Returns `true` iff `journal.jsonl` is absent, or ends with a newline (`0x0A`) whose final
    /// non-empty raw line cleanly decodes to a `committed` event (so a truncated trailing append is detected).
    static func isCommitted(bundleURL: URL) -> Bool {
        let url = bundleURL.appending(path: "journal.jsonl")
        guard FileManager.default.fileExists(atPath: url.path) else { return true }
        guard let data = try? Data(contentsOf: url), !data.isEmpty, data.last == 0x0A else {
            return false
        }
        guard let lastSlice = data.split(separator: 0x0A, omittingEmptySubsequences: true).last,
              let obj = (try? JSONSerialization.jsonObject(with: Data(lastSlice))) as? [String: Any],
              let evStr = obj["event"] as? String,
              EventKind(rawValue: evStr) == .committed else {
            return false
        }
        return true
    }
}
