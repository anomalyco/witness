import Foundation
import Darwin
import AVFoundation

/// Scans internal and connected external storage roots for orphaned `.witness` bundles
/// (missing `info.json`, `unfinished: true`, or uncommitted `journal.jsonl`) and repairs them safely.
enum TakeRecovery {
    /// Scans all `roots` for orphan `.witness` bundles and repairs them off the main thread.
    static func recoverAll(
        in roots: [URL],
        excluding activeBundleURL: URL? = nil,
        excludingPartPaths: Set<String> = []
    ) async -> [RecoveryReport] {
        let excludedPath = activeBundleURL?.standardizedFileURL.resolvingSymlinksInPath().path
        let excludedPartPath = activeBundleURL.map(StorageManager.canonicalPartPath)
        let excludedParts = Set(excludingPartPaths.map { StorageManager.canonicalPartPath(URL(fileURLWithPath: $0)) })
        var candidates: [URL] = []
        let fm = FileManager.default
        var seen = Set<String>()

        for root in roots {
            guard let items = try? fm.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: []
            ) else { continue }
            for url in items {
                let name = url.lastPathComponent
                if name.hasPrefix(".") {
                    if name.hasSuffix(".part") {
                        let std = StorageManager.canonicalPartPath(url)
                        guard std != excludedPath,
                              std != excludedPartPath,
                              !excludedParts.contains(std),
                              !StorageManager.currentActivePartPaths().contains(std) else { continue }
                        guard let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                              vals.isSymbolicLink != true else { continue }
                        let isDir = vals.isDirectory == true
                        let isOrphanBench = !isDir && name.hasPrefix(".witness-bench-")
                        let isOrphanStagingDir = isDir && isWitnessStagingPartName(name)
                        if isOrphanBench || isOrphanStagingDir {
                            guard !StorageManager.currentActivePartPaths().contains(std) else { continue }
                            do {
                                try fm.removeItem(at: url)
                                AppLogger.info("recovery", "removed orphaned staging item \(name)")
                            } catch {
                                AppLogger.warn("recovery", "failed to remove orphaned staging item \(name): \(error.localizedDescription)")
                            }
                        }
                    }
                    continue
                }
                guard url.pathExtension.lowercased() == "witness", BundleFile.isDirectory(url) else { continue }
                let std = url.standardizedFileURL.resolvingSymlinksInPath().path
                guard std != excludedPath, seen.insert(std).inserted else { continue }
                if needsRecovery(bundleURL: url) {
                    candidates.append(url)
                }
            }
        }

        candidates.sort { $0.lastPathComponent < $1.lastPathComponent }
        var reports: [RecoveryReport] = []
        for url in candidates {
            if let report = await recoverBundle(at: url) {
                reports.append(report)
            }
        }
        return reports
    }

    /// Returns `true` if `bundleURL` is missing `info.json`, has `unfinished: true` (not yet recovered),
    /// or has an uncommitted `journal.jsonl`.
    static func needsRecovery(bundleURL: URL) -> Bool {
        guard BundleFile.isDirectory(bundleURL) else { return false }
        let infoURL = bundleURL.appending(path: "info.json")
        let journalURL = bundleURL.appending(path: "journal.jsonl")
        let hasJournal = BundleFile.isRegular(journalURL, maxBytes: TakeJournal.maxReadBytes)
        let journalCommitted = !hasJournal || TakeJournal.isCommitted(bundleURL: bundleURL)

        let info: [String: Any]
        switch SafeJSON.readDictionaryResult(from: infoURL) {
        case .missing, .parseError:
            return true
        case .readError(let error):
            // Transient read/permission error (e.g. iOS Data Protection while locked or SSD glitch): skip.
            AppLogger.warn("recovery", "skipping \(bundleURL.lastPathComponent): info.json unreadable (\(error.localizedDescription))")
            return false
        case .value(let dict):
            info = dict
        }
        if !journalCommitted {
            return true
        }
        let unfinished = info["unfinished"] as? Bool ?? false
        let alreadyRecovered = info["recovered"] as? Bool ?? false
        if unfinished && !alreadyRecovered {
            return true
        }
        return false
    }

    /// Repairs a single orphaned `.witness` bundle and returns its `RecoveryReport`.
    static func recoverBundle(at bundleURL: URL) async -> RecoveryReport? {
        let fm = FileManager.default
        guard BundleFile.isDirectory(bundleURL) else { return nil }
        let name = bundleURL.deletingPathExtension().lastPathComponent
        var actions: [String] = []

        // Check `info.json` readability up front so transient I/O or Data Protection errors never overwrite or mutate the bundle.
        let infoURL = bundleURL.appending(path: "info.json")
        let hadInfo: Bool
        var info: [String: Any]
        var infoWasCorrupt = false
        switch SafeJSON.readDictionaryResult(from: infoURL) {
        case .value(let dict):
            hadInfo = true
            info = dict
        case .missing:
            hadInfo = false
            info = [:]
        case .readError(let error):
            AppLogger.warn("recovery", "aborting recovery of \(name): info.json unreadable (\(error.localizedDescription))")
            return nil
        case .parseError(let error):
            AppLogger.warn("recovery", "info.json in \(name) is malformed (\(error?.localizedDescription ?? "invalid JSON")); will back up before rebuilding")
            hadInfo = true
            info = [:]
            infoWasCorrupt = true
        }

        // 1. Collect all files recursively (excluding symlinks).
        let root = bundleURL.standardizedFileURL.resolvingSymlinksInPath()
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        var allFiles: [URL] = []
        allFiles = collectRegularFiles(in: root, keys: keys)
        allFiles.sort { $0.path < $1.path }

        // 2. Delete stale `.part` files.
        var removedParts = 0
        var remaining: [URL] = []
        for u in allFiles {
            if u.lastPathComponent.hasSuffix(".part") {
                if (try? fm.removeItem(at: u)) != nil {
                    removedParts += 1
                }
            } else {
                remaining.append(u)
            }
        }
        if removedParts > 0 {
            actions.append("Removed \(removedParts) stale .part file\(removedParts == 1 ? "" : "s")")
        }

        // 3. Trim partial trailing non-`\n` line on `journal.jsonl` and every `.csv`.
        let journalURL = bundleURL.appending(path: "journal.jsonl")
        if BundleFile.isRegular(journalURL, maxBytes: TakeJournal.maxReadBytes), trimTrailingPartialLine(at: journalURL) {
            actions.append("Trimmed truncated line in journal.jsonl")
        }

        for u in remaining where u.pathExtension.lowercased() == "csv" {
            if trimTrailingPartialLine(at: u) {
                actions.append("Trimmed partial trailing row in \(relativePath(u, from: root))")
            }
        }

        // 4. Prune `*_depth.csv` and `*_depth_confidence.csv` rows where `offset + bytes > binSize`.
        for u in remaining {
            let fn = u.lastPathComponent
            guard fn.hasSuffix("_depth.csv") || fn.hasSuffix("_depth_confidence.csv") else { continue }
            let binURL = u.deletingPathExtension().appendingPathExtension("bin")
            let pruned = pruneOrphanDepthRows(csvURL: u, binURL: binURL)
            if pruned > 0 {
                actions.append("Pruned \(pruned) orphan row\(pruned == 1 ? "" : "s") from \(relativePath(u, from: root))")
            }
        }

        // 5. Repair truncated WAV headers (only valid or repaired RIFF/WAVE files with audio data count).
        var validAudioCount = 0
        for u in remaining where u.pathExtension.lowercased() == "wav" {
            let repaired: Bool
            do {
                repaired = try StreamingWAVWriter.repairWAVHeader(at: u)
                if repaired {
                    actions.append("Repaired WAV header in \(relativePath(u, from: root))")
                }
            } catch {
                AppLogger.warn("recovery", "WAV repair failed for \(u.lastPathComponent): \(error.localizedDescription)")
                continue
            }
            if hasValidWAVAudio(at: u) {
                validAudioCount += 1
            } else {
                AppLogger.warn("recovery", "ignoring invalid or empty WAV \(u.lastPathComponent)")
            }
        }

        // 6. Check fragmented `.mov` readability and duration.
        let movFiles = remaining.filter { $0.pathExtension.lowercased() == "mov" }
        var playableMovs: [(url: URL, duration: Double)] = []
        var unplayableMovs: [String] = []
        for u in movFiles {
            let sz = (try? fm.attributesOfItem(atPath: u.path)[.size] as? NSNumber)?.int64Value ?? 0
            guard sz > 128 else {
                unplayableMovs.append(relativePath(u, from: root))
                continue
            }
            let asset = AVURLAsset(url: u, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            do {
                let (isPlayable, dur) = try await asset.load(.isPlayable, .duration)
                let secs = dur.isNumeric ? (SafeNumber.double(dur.seconds, in: SafeNumber.secondsRange) ?? 0) : 0
                if isPlayable && secs > 0 {
                    playableMovs.append((u, secs))
                } else {
                    unplayableMovs.append(relativePath(u, from: root))
                }
            } catch {
                unplayableMovs.append(relativePath(u, from: root))
            }
        }
        if !playableMovs.isEmpty {
            let best = playableMovs.map(\.duration).max() ?? 0
            actions.append(String(format: "Verified %d playable .mov (%.1f s)", playableMovs.count, best))
        }
        if !unplayableMovs.isEmpty {
            actions.append("Unreadable video: \(unplayableMovs.joined(separator: ", "))")
        }

        let hasOtherMedia = remaining.contains { u in
            let ext = u.pathExtension.lowercased()
            guard ["obj", "ply", "exr", "hdr", "usdz", "glb", "caf"].contains(ext) else { return false }
            let sz = (try? fm.attributesOfItem(atPath: u.path)[.size] as? NSNumber)?.int64Value ?? 0
            return sz > 0
        }
        let playable: Bool
        if !movFiles.isEmpty {
            playable = !playableMovs.isEmpty
        } else {
            playable = validAudioCount > 0 || hasOtherMedia
        }

        // 7. Reconstruct / update `info.json` (strictly keeping `format: "witness"`, `version: 2`).
        if infoWasCorrupt {
            var backupURL = bundleURL.appending(path: "info.json.corrupt.bak")
            var suffix = 2
            while fm.fileExists(atPath: backupURL.path) {
                backupURL = bundleURL.appending(path: "info.json.corrupt-\(suffix).bak")
                suffix += 1
            }
            do {
                try fm.copyItem(at: infoURL, to: backupURL)
                actions.append("Backed up corrupt info.json to \(backupURL.lastPathComponent)")
            } catch {
                AppLogger.error("recovery", "failed to back up corrupt info.json for \(name): \(error.localizedDescription)")
                return nil
            }
        }
        let journalEntries = TakeJournal.readEntries(at: journalURL)
        let beginFields = journalEntries.first(where: { $0.event == .begin })?.fields ?? [:]

        info["format"] = "witness"
        info["version"] = 2
        info["schema_minor"] = 1
        info["app_version"] = "2.0"
        if info["bundle_id"] == nil {
            info["bundle_id"] = beginFields["bundle_id"] ?? UUID().uuidString
        }
        if info["date"] == nil {
            let parsed = SafeJSON.parseBundleDate(from: bundleURL.lastPathComponent) ?? .now
            info["date"] = SafeJSON.isoString(parsed)
        }
        if info["phone"] == nil {
            info["phone"] = LensCalibrationEngine.deviceModel
        }
        if info["mode"] == nil {
            info["mode"] = beginFields["mode"] ?? "Recovered"
        }

        // Infer `parts` from existing subdirectories if absent or empty.
        var parts = info["parts"] as? [String] ?? []
        for sub in ["scan", "take", "hdri", "audio", "plates", "survey"] {
            let subURL = bundleURL.appending(path: sub)
            if fm.fileExists(atPath: subURL.path), !parts.contains(sub) {
                if sub == "scan" || sub == "take" || sub == "hdri" || sub == "audio" {
                    parts.append(sub)
                }
            }
        }
        info["parts"] = parts

        // Infer `main` and `main_video` from playable `.mov` files using exact allowed strings.
        let playableRels = Set(playableMovs.map { relativePath($0.url, from: root) })
        let hasFace = playableRels.contains("take/face.mov")
        let hasBack = playableRels.contains("take/back.mov")
        let hasRoom = playableRels.contains("take/room.mov")
        if let existingMain = info["main"] as? String,
           ["phone front", "phone back", "other camera"].contains(existingMain) {
            // keep valid non-empty value
        } else if let jMain = beginFields["main"],
                  ["phone front", "phone back", "other camera"].contains(jMain) {
            info["main"] = jMain
        } else if hasBack {
            info["main"] = "phone back"
        } else if hasFace {
            info["main"] = "phone front"
        } else if hasRoom {
            info["main"] = "other camera"
        } else {
            info["main"] = ""
        }

        if info["main_video"] == nil {
            let mainStr = info["main"] as? String ?? ""
            if mainStr == "phone front", hasFace { info["main_video"] = "take/face.mov" }
            else if mainStr == "phone back", hasBack { info["main_video"] = "take/back.mov" }
        }

        let maxDur = playableMovs.map(\.duration).max() ?? 0
        if maxDur > 0 {
            let existingSec = (info["seconds"] as? NSNumber)?.doubleValue ?? 0
            if existingSec <= 0 { info["seconds"] = maxDur }
            if parts.contains("take"), ((info["take_seconds"] as? NSNumber)?.doubleValue ?? 0) <= 0 {
                let takeDur = playableMovs.filter { relativePath($0.url, from: root).hasPrefix("take/") }.map(\.duration).max() ?? maxDur
                info["take_seconds"] = takeDur
            }
        } else if info["seconds"] == nil {
            info["seconds"] = 0.0
        }

        if info["dropped"] == nil { info["dropped"] = 0 }
        if info["scan"] == nil { info["scan"] = parts.contains("scan") ? "before" : "none" }
        if parts.contains("scan"), parts.contains("take"), info["scan_shares_space"] == nil {
            info["scan_shares_space"] = false
        }

        info["recovered"] = true
        info["unfinished"] = !playable
        let priorHealth = (info["health"] as? String).flatMap(HealthGrade.init(rawValue:))
        info["health"] = (priorHealth == .drops ? HealthGrade.drops : HealthGrade.warn).rawValue
        info["ended_by"] = info["ended_by"] ?? "Recovered after unexpected exit"

        let issue = HealthIssue(
            code: "recovered_orphan",
            severity: playable ? .warn : .error,
            title: playable ? "Recovered after an interruption" : "Unfinished recording",
            detail: actions.isEmpty ? "Bundle was closed cleanly after an unexpected exit." : actions.joined(separator: "; "),
            stream: nil,
            atSeconds: nil
        )
        var existingIssues = info["health_issues"] as? [[String: Any]] ?? []
        existingIssues.removeAll { ($0["code"] as? String) == "recovered_orphan" }
        if let issueDict = SafeJSON.dictionary(from: issue) {
            existingIssues.append(issueDict)
        }
        info["health_issues"] = existingIssues

        guard SafeJSON.write(info, to: infoURL) else {
            AppLogger.error("recovery", "failed to write info.json for \(name); leaving journal uncommitted for retry")
            return nil
        }
        actions.append(infoWasCorrupt ? "Rebuilt corrupt info.json (version 2)" : (hadInfo ? "Updated info.json (recovered=true)" : "Rebuilt missing info.json (version 2)"))

        // 8. Close out `journal.jsonl` with a `committed` marker so we don't re-recover on every launch.
        if BundleFile.isRegular(journalURL, maxBytes: TakeJournal.maxReadBytes), !TakeJournal.isCommitted(bundleURL: bundleURL) {
            if let j = try? TakeJournal(bundleURL: bundleURL, append: true) {
                await j.commitAndClose(fields: ["recovered": true, "playable": playable])
                actions.append("Committed recovery entry to journal.jsonl")
            }
        }

        // 9. Remove any stale manifest invalidated by recovery edits.
        let manifestURL = bundleURL.appending(path: ManifestEngine.filename)
        if BundleFile.isRegular(manifestURL, maxBytes: SafeJSON.maxReadBytes) {
            if (try? fm.removeItem(at: manifestURL)) != nil {
                actions.append("Removed stale \(ManifestEngine.filename)")
            }
        }

        AppLogger.info("recovery", "recovered \(name): playable=\(playable), actions=\(actions.joined(separator: " | "))")
        return RecoveryReport(bundleName: name, actions: actions, playable: playable)
    }

    /// Truncates any trailing bytes after the last `\n` (0x0A). Returns `true` if the file was modified.
    @discardableResult
    static func trimTrailingPartialLine(at url: URL) -> Bool {
        let limit = url.pathExtension.lowercased() == "jsonl" ? TakeJournal.maxReadBytes : nil
        guard let h = try? BundleFile.openRegular(url, flags: O_RDWR, maxBytes: limit) else { return false }
        defer { try? h.close() }
        guard let size = try? h.seekToEnd(), size > 0 else { return false }

        // Fast check: last byte is already `\n`.
        guard (try? h.seek(toOffset: size - 1)) != nil,
              let tail = try? h.read(upToCount: 1),
              let lastByte = tail.first else { return false }
        if lastByte == 0x0A { return false }

        // Scan backward in 64 KB blocks to find the last `\n`.
        let blockSize: UInt64 = 65_536
        var cursor = size
        while cursor > 0 {
            let readLen = min(blockSize, cursor)
            let start = cursor - readLen
            guard (try? h.seek(toOffset: start)) != nil,
                  let chunk = try? h.read(upToCount: Int(readLen)) else { return false }
            if let idx = chunk.lastIndex(of: 0x0A) {
                let newSize = start + UInt64(idx - chunk.startIndex) + 1
                do {
                    try h.truncate(atOffset: newSize)
                    try h.synchronize()
                    return true
                } catch {
                    return false
                }
            }
            cursor = start
        }

        // No newline anywhere in the file: truncate to 0.
        do {
            try h.truncate(atOffset: 0)
            try h.synchronize()
            return true
        } catch {
            return false
        }
    }

    /// Removes rows in a 7-column `*_depth.csv` whose `offset + bytes` exceeds `binURL`'s size (or are malformed).
    /// Returns the number of pruned rows.
    @discardableResult
    static func pruneOrphanDepthRows(csvURL: URL, binURL: URL) -> Int {
        guard BundleFile.isRegular(csvURL) else { return 0 }
        let fm = FileManager.default
        let binSize: Int64
        do {
            let attrs = try fm.attributesOfItem(atPath: binURL.path)
            guard attrs[.type] as? FileAttributeType == .typeRegular else { return 0 }
            guard let sz = (attrs[.size] as? NSNumber)?.int64Value else {
                AppLogger.warn("recovery", "missing size attribute for \(binURL.lastPathComponent); skipping depth CSV prune")
                return 0
            }
            binSize = sz
        } catch {
            if SafeJSON.isNoSuchFile(error) {
                binSize = 0
            } else {
                AppLogger.warn("recovery", "stat failed for \(binURL.lastPathComponent): \(error.localizedDescription); skipping depth CSV prune")
                return 0
            }
        }
        guard let text = BundleFile.readUTF8(csvURL), !text.isEmpty else { return 0 }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        guard let header = lines.first else { return 0 }

        var kept: [Substring] = [header]
        var pruned = 0
        for line in lines.dropFirst() {
            let cols = line.split(separator: ",", omittingEmptySubsequences: false)
            guard cols.count == 7,
                  let offset = Int64(cols[2]), offset >= 0,
                  let bytes = Int64(cols[3]), bytes >= 4 else {
                pruned += 1
                continue
            }
            let (end, overflow) = offset.addingReportingOverflow(bytes)
            if overflow || end > binSize {
                pruned += 1
            } else {
                kept.append(line)
            }
        }
        guard pruned > 0 else { return 0 }
        let rebuilt = kept.joined(separator: "\n") + "\n"
        do {
            try Data(rebuilt.utf8).write(to: csvURL, options: .atomic)
        } catch {
            AppLogger.warn("recovery", "failed to rewrite pruned \(csvURL.lastPathComponent): \(error.localizedDescription)")
            return 0
        }
        return pruned
    }

    private static func collectRegularFiles(in root: URL, keys: [URLResourceKey]) -> [URL] {
        guard let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys, options: []) else { return [] }
        let keySet = Set(keys)
        var out: [URL] = []
        for case let u as URL in e {
            let name = u.lastPathComponent
            // Skip macOS metadata / exFAT AppleDouble sidecars while retaining hidden `.part` files for cleanup.
            if name == ".DS_Store" || name.hasPrefix("._") { continue }
            guard let vals = try? u.resourceValues(forKeys: keySet), vals.isSymbolicLink != true else {
                e.skipDescendants()
                continue
            }
            guard vals.isRegularFile == true else { continue }
            out.append(u)
        }
        return out
    }

    /// Matches Witness's hidden root-level staging directory names (`.witness-import-*.part` and `.<stem>-<6hex>.part`).
    private static func isWitnessStagingPartName(_ name: String) -> Bool {
        guard name.hasPrefix("."), name.hasSuffix(".part") else { return false }
        if name.hasPrefix(".witness-import-") { return true }
        let stem = name.dropFirst().dropLast(5) // strip leading "." and trailing ".part"
        guard let dash = stem.lastIndex(of: "-") else { return false }
        let prefix = stem[..<dash]
        let tag = stem[stem.index(after: dash)...]
        guard !prefix.isEmpty, tag.count == 6 else { return false }
        return tag.allSatisfy { ($0 >= "0" && $0 <= "9") || ($0 >= "A" && $0 <= "F") }
    }

    /// Validates that `url` is a readable RIFF/WAVE PCM or IEEE-float file containing at least one audio frame.
    private static func hasValidWAVAudio(at url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let fileSize = try? handle.seekToEnd(), fileSize > 44 else { return false }
        guard (try? handle.seek(toOffset: 0)) != nil,
              let top = try? handle.read(upToCount: 12), top.count == 12 else { return false }

        func readU16(_ d: Data, _ i: Int) -> UInt16 {
            let b0 = UInt16(d[d.startIndex + i])
            let b1 = UInt16(d[d.startIndex + i + 1])
            return b0 | (b1 << 8)
        }
        func readU32(_ d: Data, _ i: Int) -> UInt32 {
            let b0 = UInt32(d[d.startIndex + i])
            let b1 = UInt32(d[d.startIndex + i + 1])
            let b2 = UInt32(d[d.startIndex + i + 2])
            let b3 = UInt32(d[d.startIndex + i + 3])
            return b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)
        }
        func fourCC(_ d: Data, _ i: Int) -> String? {
            let slice = d[(d.startIndex + i)..<(d.startIndex + i + 4)]
            guard slice.allSatisfy({ $0 >= 0x20 && $0 <= 0x7E }) else { return nil }
            return String(bytes: slice, encoding: .ascii)
        }

        guard fourCC(top, 0) == "RIFF", fourCC(top, 8) == "WAVE" else { return false }

        var offset: UInt64 = 12
        var foundFmt = false
        var blockAlign: UInt16 = 0
        while offset + 8 <= fileSize {
            guard (try? handle.seek(toOffset: offset)) != nil,
                  let hdr = try? handle.read(upToCount: 8), hdr.count == 8,
                  let id = fourCC(hdr, 0) else { return false }
            let chunkSize = readU32(hdr, 4)
            let payloadOffset = offset + 8

            if id == "fmt " {
                guard chunkSize >= 16, payloadOffset + UInt64(chunkSize) <= fileSize else { return false }
                let readLen = min(Int(chunkSize), 40)
                guard let fmt = try? handle.read(upToCount: readLen), fmt.count >= 16 else { return false }
                let audioFormat = readU16(fmt, 0)
                let numChannels = readU16(fmt, 2)
                let sampleRate = readU32(fmt, 4)
                let align = readU16(fmt, 12)
                let bitsPerSample = readU16(fmt, 14)
                let supported: Bool
                if audioFormat == 1 || audioFormat == 3 {
                    supported = true
                } else if audioFormat == 0xFFFE, fmt.count >= 40 {
                    let subTag = readU16(fmt, 24)
                    supported = (subTag == 1 || subTag == 3)
                } else {
                    supported = false
                }
                guard supported, numChannels > 0, sampleRate > 0, bitsPerSample > 0, align > 0 else { return false }
                let minAlign = UInt32(numChannels) * UInt32((Int(bitsPerSample) + 7) / 8)
                guard UInt32(align) >= minAlign else { return false }
                blockAlign = align
                foundFmt = true
            } else if id == "data" {
                guard foundFmt, blockAlign > 0 else { return false }
                let (end, ov) = payloadOffset.addingReportingOverflow(UInt64(chunkSize))
                return !ov && end <= fileSize && chunkSize >= UInt32(blockAlign)
            }

            let padded = UInt64(chunkSize) + (UInt64(chunkSize) & 1)
            let (next, ov) = payloadOffset.addingReportingOverflow(padded)
            guard !ov, next <= fileSize else { return false }
            offset = next
        }
        return false
    }

    private static func relativePath(_ url: URL, from root: URL) -> String {
        let rootPath = root.standardizedFileURL.resolvingSymlinksInPath().path
        let rp = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        let up = url.standardizedFileURL.resolvingSymlinksInPath().path
        return up.hasPrefix(rp) ? String(up.dropFirst(rp.count)) : url.lastPathComponent
    }
}
