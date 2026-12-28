import Foundation
import CryptoKit

/// Streaming 1 MB-chunk SHA-256 manifest generator and verifier (`manifest.sha256.json`).
/// Excludes `manifest.sha256.json` itself, `.DS_Store`, and any `*.part` temporary file.
enum ManifestEngine {
    static let filename = "manifest.sha256.json"
    static let chunkSize = 1_048_576 // 1 MB

    struct FileEntry: Codable, Equatable, Sendable {
        var path: String
        var bytes: Int64
        var sha256: String
    }

    struct Document: Codable, Equatable, Sendable {
        var schema: Int = 1
        var created_at: String
        var total_bytes: Int64
        var files: [FileEntry]
    }

    /// Computes lowercase hex SHA-256 and byte count of a file in 1 MB streaming chunks.
    static func hashFile(at url: URL) throws -> (sha256: String, bytes: Int64) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        var total: Int64 = 0
        while true {
            try Task.checkCancellation()
            let chunk = try autoreleasepool {
                try handle.read(upToCount: chunkSize)
            }
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
            total += Int64(chunk.count)
        }
        let digest = hasher.finalize()
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return (hex, total)
    }

    /// Lists all regular files inside `bundleURL` eligible for the manifest, sorted by relative POSIX path.
    /// Throws if `bundleURL` is missing, not a readable directory, or if enumeration/metadata lookup fails.
    static func eligibleFiles(in bundleURL: URL) throws -> [(relPath: String, url: URL, size: Int64?)] {
        let fm = FileManager.default
        let root = bundleURL.standardizedFileURL.resolvingSymlinksInPath()
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: root.path, isDirectory: &isDir) else {
            throw CocoaError(.fileReadNoSuchFile, userInfo: [NSURLErrorKey: root])
        }
        guard isDir.boolValue else {
            throw CocoaError(.fileReadUnknown, userInfo: [NSURLErrorKey: root])
        }
        guard fm.isReadableFile(atPath: root.path) else {
            throw CocoaError(.fileReadNoPermission, userInfo: [NSURLErrorKey: root])
        }

        let rootPrefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        let keySet = Set(keys)
        var enumerationError: Error?
        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: keys,
            options: [],
            errorHandler: { _, error in
                enumerationError = error
                return false
            }
        ) else {
            throw CocoaError(.fileReadUnknown, userInfo: [NSURLErrorKey: root])
        }
        var out: [(String, URL, Int64?)] = []
        for case let fileURL as URL in enumerator {
            let name = fileURL.lastPathComponent
            if name == ".DS_Store" { continue }
            if name.hasSuffix(".part") {
                enumerator.skipDescendants()
                continue
            }
            let vals = try fileURL.resourceValues(forKeys: keySet)
            guard vals.isSymbolicLink != true,
                  vals.isRegularFile == true else { continue }
            let std = fileURL.standardizedFileURL.path
            guard std.hasPrefix(rootPrefix) else { continue }
            let rel = String(std.dropFirst(rootPrefix.count))
            if rel == filename || rel.isEmpty { continue }
            out.append((rel, fileURL, vals.fileSize.map(Int64.init)))
        }
        if let enumerationError {
            throw enumerationError
        }
        return out.sorted { $0.0 < $1.0 }
    }

    /// Serializes manifest mutations per canonical bundle path so concurrent updates cannot clobber each other.
    private actor UpdateQueue {
        private var tails: [String: (id: UInt64, task: Task<Void, Never>)] = [:]
        private var nextID: UInt64 = 0

        func run<T: Sendable>(key: String, operation: @escaping @Sendable () async -> T) async -> T {
            let prev = tails[key]?.task
            nextID &+= 1
            let id = nextID
            let work = Task<T, Never> {
                await prev?.value
                return await operation()
            }
            let barrier = Task<Void, Never> {
                _ = await work.value
            }
            tails[key] = (id, barrier)
            let result = await withTaskCancellationHandler {
                await work.value
            } onCancel: {
                work.cancel()
            }
            if tails[key]?.id == id {
                tails.removeValue(forKey: key)
            }
            return result
        }
    }

    private static let updateQueue = UpdateQueue()

    /// Runs a manifest mutation serialized with other manifest mutations for the same `bundleURL`.
    /// Do not call `generate(for:)`, `verify(for:)`, or `remove(for:)` from inside `operation` (they serialize internally).
    static func withSerializedAccess<T: Sendable>(
        for bundleURL: URL,
        _ operation: @escaping @Sendable () async -> T
    ) async -> T {
        let key = bundleURL.standardizedFileURL.resolvingSymlinksInPath().path
        return await updateQueue.run(key: key, operation: operation)
    }

    /// Removes any existing `manifest.sha256.json` for `bundleURL`, serialized with other manifest updates.
    static func remove(for bundleURL: URL) async {
        await withSerializedAccess(for: bundleURL) {
            let target = bundleURL.appending(path: filename)
            if FileManager.default.fileExists(atPath: target.path) {
                try? FileManager.default.removeItem(at: target)
            }
        }
    }

    /// Generates and atomically writes `manifest.sha256.json` for `bundleURL`.
    static func generate(
        for bundleURL: URL,
        onProgress: (@Sendable (ManifestReport) -> Void)? = nil
    ) async -> ManifestReport {
        await withSerializedAccess(for: bundleURL) {
            let task = Task.detached(priority: .utility) { () -> ManifestReport in
                let created = SafeJSON.isoString()
                let files: [(relPath: String, url: URL, size: Int64?)]
                do {
                    files = try eligibleFiles(in: bundleURL)
                } catch {
                    AppLogger.error("manifest", "enumeration failed for \(bundleURL.lastPathComponent): \(error.localizedDescription)")
                    return ManifestReport(state: .error, createdAt: created, progress: 0)
                }
                let expectedBytes = files.reduce(Int64(0)) { $0 + ($1.size ?? 0) }
                var entries: [FileEntry] = []
                entries.reserveCapacity(files.count)
                var hashedBytes: Int64 = 0

                for (idx, item) in files.enumerated() {
                    if Task.isCancelled {
                        return ManifestReport(state: .error, fileCount: files.count, checkedCount: idx, totalBytes: hashedBytes, createdAt: created, progress: 0)
                    }
                    do {
                        let (hex, bytes) = try hashFile(at: item.url)
                        entries.append(FileEntry(path: item.relPath, bytes: bytes, sha256: hex))
                        hashedBytes += bytes
                        let frac = expectedBytes > 0 ? Double(hashedBytes) / Double(expectedBytes) : Double(idx + 1) / Double(max(1, files.count))
                        onProgress?(ManifestReport(
                            state: .verifying,
                            fileCount: files.count,
                            checkedCount: idx + 1,
                            totalBytes: expectedBytes,
                            createdAt: created,
                            progress: min(1.0, frac)
                        ))
                    } catch is CancellationError {
                        return ManifestReport(state: .error, fileCount: files.count, checkedCount: idx, totalBytes: hashedBytes, createdAt: created, progress: 0)
                    } catch {
                        AppLogger.error("manifest", "hash failed for \(item.relPath): \(error.localizedDescription)")
                        return ManifestReport(state: .error, fileCount: files.count, checkedCount: idx, totalBytes: hashedBytes, createdAt: created, progress: 0)
                    }
                }

                if Task.isCancelled {
                    return ManifestReport(state: .error, fileCount: entries.count, checkedCount: entries.count, totalBytes: hashedBytes, createdAt: created, progress: 0)
                }

                let doc = Document(schema: 1, created_at: created, total_bytes: hashedBytes, files: entries)
                let target = bundleURL.appending(path: filename)
                do {
                    try SafeJSON.writeEncodable(doc, to: target, pretty: true)
                } catch {
                    AppLogger.error("manifest", "write failed: \(error.localizedDescription)")
                    return ManifestReport(state: .error, fileCount: entries.count, checkedCount: entries.count, totalBytes: hashedBytes, createdAt: created, progress: 0)
                }
                let report = ManifestReport(
                    state: .valid,
                    fileCount: entries.count,
                    checkedCount: entries.count,
                    totalBytes: hashedBytes,
                    createdAt: created,
                    progress: 1.0
                )
                onProgress?(report)
                return report
            }
            return await withTaskCancellationHandler {
                await task.value
            } onCancel: {
                task.cancel()
            }
        }
    }

    /// Reads manifest header metadata without re-hashing every file.
    static func peek(for bundleURL: URL) -> ManifestReport {
        let target = bundleURL.appending(path: filename)
        guard FileManager.default.fileExists(atPath: target.path) else {
            return ManifestReport(state: .missing)
        }
        guard let doc = SafeJSON.readDecodable(Document.self, from: target) else {
            return ManifestReport(state: .error)
        }
        return ManifestReport(
            state: .valid,
            fileCount: doc.files.count,
            checkedCount: 0,
            totalBytes: doc.total_bytes,
            createdAt: doc.created_at,
            progress: 0
        )
    }

    /// Verifies every file listed in `manifest.sha256.json` and detects mismatched, missing, and extra files.
    static func verify(
        for bundleURL: URL,
        onProgress: (@Sendable (ManifestReport) -> Void)? = nil
    ) async -> ManifestReport {
        await withSerializedAccess(for: bundleURL) {
            let task = Task.detached(priority: .utility) { () -> ManifestReport in
                let target = bundleURL.appending(path: filename)
                guard FileManager.default.fileExists(atPath: target.path) else {
                    return ManifestReport(state: .missing)
                }
                guard let doc = SafeJSON.readDecodable(Document.self, from: target), doc.total_bytes >= 0 else {
                    return ManifestReport(state: .error)
                }

                let actual: [(relPath: String, url: URL, size: Int64?)]
                do {
                    actual = try eligibleFiles(in: bundleURL)
                } catch {
                    AppLogger.error("manifest", "verify enumeration failed for \(bundleURL.lastPathComponent): \(error.localizedDescription)")
                    return ManifestReport(state: .error, fileCount: doc.files.count, checkedCount: 0, totalBytes: doc.total_bytes, createdAt: doc.created_at)
                }
                let actualMap = Dictionary(uniqueKeysWithValues: actual.map { ($0.relPath, $0) })
                let expectedPaths = Set(doc.files.map(\.path))
                let extra = actual.map(\.relPath).filter { !expectedPaths.contains($0) }.sorted()

                var missing: [String] = []
                var mismatched: [String] = []
                var checkedBytes: Int64 = 0
                let totalExpected = max(Int64(1), doc.total_bytes)

                for (idx, entry) in doc.files.enumerated() {
                    if Task.isCancelled {
                        return ManifestReport(state: .error, fileCount: doc.files.count, checkedCount: idx, totalBytes: doc.total_bytes, createdAt: doc.created_at)
                    }
                    guard entry.bytes >= 0 else {
                        AppLogger.error("manifest", "invalid negative byte count for \(entry.path)")
                        return ManifestReport(state: .error, fileCount: doc.files.count, checkedCount: idx, totalBytes: doc.total_bytes, createdAt: doc.created_at)
                    }
                    let (nextChecked, overflow) = checkedBytes.addingReportingOverflow(entry.bytes)
                    guard !overflow else {
                        AppLogger.error("manifest", "total byte count overflow while verifying \(bundleURL.lastPathComponent)")
                        return ManifestReport(state: .error, fileCount: doc.files.count, checkedCount: idx, totalBytes: doc.total_bytes, createdAt: doc.created_at)
                    }

                    if let found = actualMap[entry.path] {
                        if let knownSize = found.size, knownSize != entry.bytes {
                            mismatched.append(entry.path)
                        } else {
                            do {
                                let (hex, bytes) = try hashFile(at: found.url)
                                if bytes != entry.bytes || hex.lowercased() != entry.sha256.lowercased() {
                                    mismatched.append(entry.path)
                                }
                            } catch is CancellationError {
                                return ManifestReport(state: .error, fileCount: doc.files.count, checkedCount: idx, totalBytes: doc.total_bytes, createdAt: doc.created_at)
                            } catch {
                                if SafeJSON.isNoSuchFile(error) {
                                    missing.append(entry.path)
                                } else {
                                    AppLogger.error("manifest", "verify hash failed for \(entry.path): \(error.localizedDescription)")
                                    return ManifestReport(
                                        state: .error,
                                        fileCount: doc.files.count,
                                        checkedCount: idx,
                                        totalBytes: doc.total_bytes,
                                        createdAt: doc.created_at,
                                        mismatchedFiles: mismatched.sorted(),
                                        missingFiles: missing.sorted(),
                                        extraFiles: extra,
                                        progress: 0
                                    )
                                }
                            }
                        }
                    } else {
                        missing.append(entry.path)
                    }

                    checkedBytes = nextChecked
                    let frac = doc.total_bytes > 0 ? Double(checkedBytes) / Double(totalExpected) : Double(idx + 1) / Double(max(1, doc.files.count))
                    onProgress?(ManifestReport(
                        state: .verifying,
                        fileCount: doc.files.count,
                        checkedCount: idx + 1,
                        totalBytes: doc.total_bytes,
                        createdAt: doc.created_at,
                        mismatchedFiles: mismatched,
                        missingFiles: missing,
                        extraFiles: extra,
                        progress: min(1.0, frac)
                    ))
                }

                let totalMatches = (checkedBytes == doc.total_bytes)
                if !totalMatches {
                    AppLogger.warn("manifest", "total_bytes mismatch in \(bundleURL.lastPathComponent): header=\(doc.total_bytes) sum=\(checkedBytes)")
                }
                let ok = missing.isEmpty && mismatched.isEmpty && extra.isEmpty && totalMatches
                let report = ManifestReport(
                    state: ok ? .valid : .mismatch,
                    fileCount: doc.files.count,
                    checkedCount: doc.files.count,
                    totalBytes: doc.total_bytes,
                    createdAt: doc.created_at,
                    mismatchedFiles: mismatched.sorted(),
                    missingFiles: missing.sorted(),
                    extraFiles: extra,
                    progress: 1.0
                )
                onProgress?(report)
                return report
            }
            return await withTaskCancellationHandler {
                await task.value
            } onCancel: {
                task.cancel()
            }
        }
    }
}
