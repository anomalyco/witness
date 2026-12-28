import Foundation
import os

/// Upgraded take-quality judge fixing v1's NaN/huge-jump bucket allocation trap,
/// empty-bucket `atSeconds` index shift, missing `blind` in `lost_share`, and hardcoded 2000 ISO.
final class JudgeEngine: @unchecked Sendable {
    enum Fault: String, Sendable {
        case fast = "Moved too fast"
        case dark = "Too dark"
        case close = "Too close"
        case blind = "Too little to see"
    }

    private struct Bucket {
        var n: Double = 0
        var smear: Double = 0
        var dark: Double = 0
        var black: Double = 0
        var close: Double = 0
        var lost: Double = 0
        var blind: Double = 0
    }

    private struct State {
        var buckets: [Int: Bucket] = [:] // sparse map keyed by 0.5 s bucket index (immune to huge jumps!)
        var lastBucketIndex: Int = -1
        var began: Double?
        var smears: [Float] = []
        var nearShares: [Double] = []
        var faceWidth: Double = 0
        var currentFault: Fault?
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())
    private static let maxBucketIndex = 172_800 // 24 hours of 0.5 s buckets

    /// Records one main-camera frame. `turningRadS` should come from `SensorEngine.turning(at: tHost)`.
    func recordFrame(
        tHost: Double,
        turningRadS: Double,
        exposureS: Double,
        focalPx: Double,
        widthPx: Double,
        iso: Double,
        maxISO: Double,
        underexposedStops: Double,
        lost: Bool = false,
        blind: Bool = false
    ) {
        guard tHost.isFinite else { return }
        let safeTurn = turningRadS.isFinite && turningRadS >= 0 ? min(turningRadS, 100.0) : 0
        let safeExp = exposureS.isFinite && exposureS >= 0 ? min(exposureS, 2.0) : 0
        let safeFocal = focalPx.isFinite && focalPx > 0 ? focalPx : max(widthPx, 1.0) * 0.8
        let safeWidth = widthPx.isFinite && widthPx >= 1 ? widthPx : 1.0
        let smear = min(10.0, safeTurn * safeExp * safeFocal / safeWidth)
        let denomISO = maxISO.isFinite && maxISO > 0 ? maxISO : 3200.0
        let gainShare = iso.isFinite && iso >= 0 ? iso / denomISO : 0
        let short = underexposedStops.isFinite ? underexposedStops : 0

        lock.withLock { s in
            let t0 = s.began ?? tHost
            s.began = t0
            let rel = tHost - t0
            guard rel >= -1.0, rel.isFinite else { return }
            let rawIdx = max(0.0, rel * 2.0)
            guard rawIdx <= Double(Self.maxBucketIndex) else { return }
            let idx = Int(rawIdx)

            if idx > s.lastBucketIndex, s.lastBucketIndex >= 0, let prev = s.buckets[s.lastBucketIndex] {
                s.currentFault = Self.fault(prev)
            }
            if idx > s.lastBucketIndex { s.lastBucketIndex = idx }

            var b = s.buckets[idx] ?? Bucket()
            b.n += 1
            b.smear += smear
            if gainShare > 0.8 { b.dark += 1 }
            if short > 1.0 { b.black += 1 }
            if s.faceWidth > 0.6 { b.close += 1 }
            if lost { b.lost += 1 }
            if blind { b.blind += 1 }
            s.buckets[idx] = b

            if s.smears.count < 200_000 {
                s.smears.append(Float(smear))
            }
        }
    }

    func setFaceWidth(_ widthFraction: Double) {
        guard widthFraction.isFinite else { return }
        lock.withLock { $0.faceWidth = max(0, min(1.5, widthFraction)) }
    }

    func recordLaserReach(_ share: Double) {
        guard share.isFinite else { return }
        lock.withLock {
            if $0.nearShares.count < 10_000 {
                $0.nearShares.append(max(0, min(1, share)))
            }
        }
    }

    var currentFault: Fault? { lock.withLock { $0.currentFault } }
    var isFaceTooClose: Bool { lock.withLock { $0.faceWidth > 0.6 } }

    var isInside: Bool {
        lock.withLock { s in
            guard !s.nearShares.isEmpty else { return false }
            let sorted = s.nearShares.sorted()
            return sorted[sorted.count / 2] > 0.4
        }
    }

    func verdict() -> Verdict {
        lock.withLock { s in
            // Preserve original bucket index so empty buckets never shift `atSeconds`!
            var ordered = s.buckets.filter { $0.value.n > 0 }.sorted { $0.key < $1.key }
            // Drop last 0.5 s bucket (hand reaching for stop button) when take > 2 s.
            if ordered.count > 4 { ordered.removeLast() }

            let sortedReach = s.nearShares.sorted()
            let reach: Double? = sortedReach.isEmpty ? nil : sortedReach[sortedReach.count / 2]
            let inside = (reach ?? 0) > 0.4

            guard !ordered.isEmpty else {
                return Verdict(grade: .hard, why: "No frames", atSeconds: nil, laserReach: reach, inside: inside)
            }

            let faults = ordered.map { Self.fault($0.value) }
            let all = Double(ordered.count)
            func share(_ pred: (Bucket, Fault?) -> Bool) -> Double {
                Double(zip(ordered.map(\.value), faults).filter(pred).count) / all
            }

            let lostBuckets = share { b, _ in b.smear / b.n > 0.05 || b.lost > b.n / 2 || b.blind > b.n / 2 || b.black > b.n / 2 }
            let weakBuckets = share { _, f in f != nil && f != .dark }
            let darkBuckets = share { _, f in f == .dark }

            let sortedSmears = s.smears.sorted()
            let usual = sortedSmears.isEmpty ? 0.0 : Double(sortedSmears[sortedSmears.count / 2])
            let worst = ordered.map { $0.value.smear / $0.value.n }.max() ?? 0.0
            let totalFrames = max(1.0, ordered.reduce(0.0) { $0 + $1.value.n })
            let darkShare = ordered.reduce(0.0) { $0 + $1.value.dark } / totalFrames
            // Includes both `lost` and `blind` (clamped to 1.0 if a frame was somehow flagged both).
            let lostShare = min(1.0, ordered.reduce(0.0) { $0 + min($1.value.n, $1.value.lost + $1.value.blind) } / totalFrames)

            let grade: Verdict.Grade
            if lostBuckets > 0.15 || usual > 0.02 {
                grade = .hard
            } else if lostBuckets > 0 || weakBuckets > 0.1 || darkBuckets > 0.5 || usual > 0.01 {
                grade = .ok
            } else {
                grade = .good
            }

            guard grade != .good else {
                return Verdict(grade: .good, why: nil, atSeconds: nil, smearUsual: usual, smearWorst: worst, darkShare: darkShare, lostShare: lostShare, laserReach: reach, inside: inside)
            }

            if usual > 0.02 || (grade == .ok && usual > 0.01) {
                return Verdict(grade: grade, why: Fault.fast.rawValue, atSeconds: nil, smearUsual: usual, smearWorst: worst, darkShare: darkShare, lostShare: lostShare, laserReach: reach, inside: inside)
            }

            var counts: [Fault: Int] = [:]
            for f in faults.compactMap({ $0 }) { counts[f, default: 0] += 1 }
            let top = counts.max { $0.value < $1.value }?.key
            let atSec: Double? = top.flatMap { w in
                guard Double(counts[w] ?? 0) / all <= 0.5 else { return nil }
                let worstEntry = ordered.indices
                    .filter { faults[$0] == w }
                    .max { ordered[$0].value.smear / ordered[$0].value.n < ordered[$1].value.smear / ordered[$1].value.n }
                return worstEntry.map { Double(ordered[$0].key) * 0.5 }
            }
            let whyLine: String? = top.map { w in
                if let at = atSec {
                    return "\(w.rawValue) at \(Int(at) / 60):\(String(format: "%02d", Int(at) % 60))"
                }
                return w.rawValue
            } ?? (usual > 0.01 ? Fault.fast.rawValue : nil)
            return Verdict(grade: grade, why: whyLine, atSeconds: atSec, smearUsual: usual, smearWorst: worst, darkShare: darkShare, lostShare: lostShare, laserReach: reach, inside: inside)
        }
    }

    static func dictionary(from v: Verdict) -> [String: Any] {
        var d: [String: Any] = [
            "word": v.grade.rawValue,
            "smear_usual": SafeJSON.finite(v.smearUsual),
            "smear_worst": SafeJSON.finite(v.smearWorst),
            "dark_share": SafeJSON.finite(v.darkShare),
            "lost_share": SafeJSON.finite(v.lostShare),
        ]
        if let why = v.why { d["why"] = why }
        if let at = v.atSeconds, at.isFinite { d["at_seconds"] = at }
        if let reach = v.laserReach, reach.isFinite { d["laser_reach"] = reach }
        return d
    }

    static func verdict(from dict: [String: Any]) -> Verdict? {
        guard let word = dict["word"] as? String else { return nil }
        let grade = Verdict.Grade(rawValue: word) ?? .ok
        let reach = (dict["laser_reach"] as? NSNumber)?.doubleValue
        return Verdict(
            grade: grade,
            why: dict["why"] as? String,
            atSeconds: (dict["at_seconds"] as? NSNumber)?.doubleValue,
            smearUsual: (dict["smear_usual"] as? NSNumber)?.doubleValue ?? 0,
            smearWorst: (dict["smear_worst"] as? NSNumber)?.doubleValue ?? 0,
            darkShare: (dict["dark_share"] as? NSNumber)?.doubleValue ?? 0,
            lostShare: (dict["lost_share"] as? NSNumber)?.doubleValue ?? 0,
            laserReach: reach,
            inside: (reach ?? 0) > 0.4
        )
    }

    private static func fault(_ b: Bucket) -> Fault? {
        guard b.n > 0 else { return nil }
        if b.smear / b.n > 0.03 { return .fast }
        if b.blind > b.n / 2 { return .blind }
        if b.lost > b.n / 2 { return .fast }
        if b.black > b.n / 2 || b.dark > b.n / 2 { return .dark }
        if b.close > b.n / 2 { return .close }
        return nil
    }
}

/// Evaluates overall `TakeHealth` (`CLEAN` / `WARN` / `DROPS`) with structured `HealthIssue`s.
enum HealthEvaluator {
    struct Input: Sendable {
        var streamStats: [StreamDropStats] = []
        var mainStream: String?
        var audioExpected: Bool = true
        var audioPeakLinear: Float?
        var audioClippedSamples: Int = 0
        var audioDistinctness: AudioDistinctness = .unverified
        var exposureShiftCount: Int = 0
        var firstExposureShiftS: Double?
        var verdict: Verdict?
        var thermalShedStreams: [String] = []
        var roomToneSpikes: Int = 0
        var recovered: Bool = false
        var unfinished: Bool = false
        var manifestState: ManifestReport.State?
        var finalizeFailed: Bool = false
        var mainWrittenFrames: Int? = nil
        var writeErrors: [String] = []
    }

    static func evaluate(_ input: Input) -> TakeHealth {
        var issues: [HealthIssue] = []
        var totalDrops = 0
        var totalThermalShed = 0

        for st in input.streamStats {
            let nonThermal = max(0, st.droppedFrames - st.thermalShed)
            totalDrops += nonThermal
            totalThermalShed += st.thermalShed
            if nonThermal > 0 {
                let isMain = st.stream == input.mainStream
                issues.append(HealthIssue(
                    code: "dropped_frames",
                    severity: isMain ? .error : .warn,
                    title: "\(st.stream): \(nonThermal) dropped",
                    detail: "\(st.writtenFrames)/\(st.expectedSlots) slots written (max Δt \(String(format: "%.1f", st.maxDtMs)) ms).",
                    stream: st.stream,
                    atSeconds: nil
                ))
            }
            if st.thermalShed > 0 {
                issues.append(HealthIssue(
                    code: "thermal_shed",
                    severity: .warn,
                    title: "\(st.stream): thermal shedding",
                    detail: "\(st.thermalShed) frames shed to protect the main camera from overheating.",
                    stream: st.stream,
                    atSeconds: nil
                ))
            }
        }

        if totalThermalShed == 0, !input.thermalShedStreams.isEmpty {
            issues.append(HealthIssue(
                code: "thermal_shed",
                severity: .warn,
                title: "Thermal shedding active",
                detail: "Reduced \(input.thermalShedStreams.joined(separator: ", ")) due to device heat.",
                stream: nil,
                atSeconds: nil
            ))
        }

        if input.audioExpected, let peak = input.audioPeakLinear, peak.isFinite, peak < 0.002 {
            issues.append(HealthIssue(
                code: "silent_audio",
                severity: .warn,
                title: "Silent audio",
                detail: String(format: "Peak level was %.5f (< -54 dBFS). Check mic permission or input route.", peak),
                stream: "audio",
                atSeconds: nil
            ))
        }

        if input.audioClippedSamples > 0 {
            issues.append(HealthIssue(
                code: "clipped_audio",
                severity: .warn,
                title: "Audio clipped",
                detail: "\(input.audioClippedSamples) samples reached ≥ -0.1 dBFS.",
                stream: "audio",
                atSeconds: nil
            ))
        }

        if input.audioDistinctness == .identicalHWMux {
            issues.append(HealthIssue(
                code: "identical_hw_mux",
                severity: .warn,
                title: "Identical dual-mic tracks",
                detail: "iOS routed the same hardware signal to both Front and Back ports. Switch strategy to FOA.",
                stream: "audio",
                atSeconds: nil
            ))
        }

        if input.exposureShiftCount > 0 {
            issues.append(HealthIssue(
                code: "exposure_shift",
                severity: .warn,
                title: "Exposure shifted while locked",
                detail: "Detected \(input.exposureShiftCount) ISO, shutter, or white-balance drift event(s) during lock.",
                stream: input.mainStream,
                atSeconds: input.firstExposureShiftS
            ))
        }

        if let v = input.verdict {
            if v.lostShare > 0.05 {
                issues.append(HealthIssue(
                    code: "tracking_loss",
                    severity: v.lostShare > 0.2 ? .error : .warn,
                    title: "Tracking degraded",
                    detail: String(format: "%.0f%% of frames had limited or lost tracking.", v.lostShare * 100),
                    stream: input.mainStream,
                    atSeconds: v.atSeconds
                ))
            }
            if v.smearUsual > 0.01 || v.smearWorst > 0.05 {
                issues.append(HealthIssue(
                    code: "motion_smear",
                    severity: v.smearUsual > 0.02 ? .error : .warn,
                    title: "Motion blur",
                    detail: String(format: "Median smear %.2f%%, worst %.2f%% of frame width.", v.smearUsual * 100, v.smearWorst * 100),
                    stream: input.mainStream,
                    atSeconds: v.atSeconds
                ))
            }
        }

        if input.roomToneSpikes > 0 {
            issues.append(HealthIssue(
                code: "room_tone_spike",
                severity: .warn,
                title: "Room tone spike",
                detail: "\(input.roomToneSpikes) transient(s) exceeded +8 dB above the noise floor.",
                stream: "room_tone",
                atSeconds: nil
            ))
        }

        if input.recovered || input.unfinished {
            issues.append(HealthIssue(
                code: "recovered_orphan",
                severity: input.unfinished ? .error : .warn,
                title: input.unfinished ? "Unfinished recording" : "Recovered after crash",
                detail: input.unfinished ? "Recording ended unexpectedly and may be incomplete." : "Bundle was repaired from its write-ahead journal.",
                stream: nil,
                atSeconds: nil
            ))
        }

        var manifestVerified: Bool?
        if let ms = input.manifestState {
            switch ms {
            case .valid: manifestVerified = true
            case .mismatch:
                manifestVerified = false
                issues.append(HealthIssue(
                    code: "manifest_mismatch",
                    severity: .error,
                    title: "Manifest checksum mismatch",
                    detail: "One or more files differ from manifest.sha256.json.",
                    stream: nil,
                    atSeconds: nil
                ))
            case .error:
                manifestVerified = false
            default:
                break
            }
        }

        if input.finalizeFailed {
            issues.append(HealthIssue(
                code: "finalize_failed",
                severity: .error,
                title: "Video failed to finalize",
                detail: "The writer failed while finishing the recording; the file may be incomplete or unplayable.",
                stream: input.mainStream,
                atSeconds: nil
            ))
        }

        if input.mainWrittenFrames == 0 {
            issues.append(HealthIssue(
                code: "zero_frames",
                severity: .error,
                title: "No video frames written",
                detail: "The main stream (\(input.mainStream ?? "video")) recorded 0 frames.",
                stream: input.mainStream,
                atSeconds: nil
            ))
        }

        if !input.writeErrors.isEmpty {
            let preview = input.writeErrors.prefix(3).joined(separator: "; ")
            let extra = input.writeErrors.count > 3 ? " (+\(input.writeErrors.count - 3) more)" : ""
            issues.append(HealthIssue(
                code: "write_error",
                severity: .error,
                title: input.writeErrors.count == 1 ? "Write error" : "\(input.writeErrors.count) write errors",
                detail: preview + extra,
                stream: input.mainStream,
                atSeconds: nil
            ))
        }

        let grade: HealthGrade
        let summary: String
        if input.finalizeFailed {
            grade = .drops
            summary = "Video failed to finalize"
        } else if input.mainWrittenFrames == 0 {
            grade = .drops
            summary = "No video frames written"
        } else if totalDrops > 0 {
            grade = .drops
            summary = totalDrops == 1 ? "1 dropped frame" : "\(totalDrops) dropped frames"
        } else if !input.writeErrors.isEmpty {
            let isVideoError = input.writeErrors.contains { err in
                let lower = err.lowercased()
                return lower.contains(".mov") || lower.contains("video") || lower.contains("movie")
            }
            grade = isVideoError ? .drops : .warn
            summary = input.writeErrors.count == 1 ? "Write error" : "\(input.writeErrors.count) write errors"
        } else if !issues.isEmpty {
            grade = .warn
            summary = issues.count == 1 ? issues[0].title : "\(issues.count) warnings"
        } else {
            grade = .clean
            summary = "All streams intact"
        }

        return TakeHealth(grade: grade, summary: summary, issues: issues, manifestVerified: manifestVerified)
    }
}

/// Debounced live framing & capture coach.
/// Separates one-time onboarding hints (dismissed permanently after learned) from persistent
/// safety/quality warnings (`Slower`, `More light`, `Too close`, `Low texture`, `Smudge`, `Exposure shifted`)
/// which are NEVER permanently silenced.
final class CoachEngine: @unchecked Sendable {
    enum Signal: Equatable, Sendable {
        // One-time onboarding hints
        case pressToFilm
        case walkALittle
        // Persistent quality warnings (never permanently silenced!)
        case slower
        case moreLight
        case stepBack
        case moreTexture
        case lensSmudged
        case exposureShifted
        case thermalWarm

        var isOnboarding: Bool {
            switch self {
            case .pressToFilm, .walkALittle: true
            default: false
            }
        }

        var id: String {
            switch self {
            case .pressToFilm: "press"
            case .walkALittle: "walk"
            case .slower: "slower"
            case .moreLight: "light"
            case .stepBack: "back"
            case .moreTexture: "texture"
            case .lensSmudged: "smudge"
            case .exposureShifted: "exp_shift"
            case .thermalWarm: "thermal"
            }
        }

        var hint: CoachHint {
            switch self {
            case .pressToFilm: CoachHint(id: id, text: "Press to film", tone: .neutral)
            case .walkALittle: CoachHint(id: id, text: "Move slightly for parallax", tone: .neutral)
            case .slower: CoachHint(id: id, text: "Slower", tone: .warn)
            case .moreLight: CoachHint(id: id, text: "More light", tone: .warn)
            case .stepBack: CoachHint(id: id, text: "Step back slightly", tone: .warn)
            case .moreTexture: CoachHint(id: id, text: "Show more room detail", tone: .warn)
            case .lensSmudged: CoachHint(id: id, text: "Clean camera lens", tone: .warn)
            case .exposureShifted: CoachHint(id: id, text: "Exposure shifted while locked", tone: .alert)
            case .thermalWarm: CoachHint(id: id, text: "iPhone warm · shedding aux", tone: .warn)
            }
        }
    }

    private let defaults: UserDefaults
    private var active: Signal?
    private var candidate: (signal: Signal, since: Double)?
    private var shownAt: Double = 0
    private var clearedAt: Double = 0

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    private func key(for signal: Signal) -> String { "witness.coach.learned.\(signal.id)" }

    func isLearned(_ signal: Signal) -> Bool {
        guard signal.isOnboarding else { return false }
        return defaults.integer(forKey: key(for: signal)) >= 2
    }

    private func markLearned(_ signal: Signal, count: Int = 1) {
        guard signal.isOnboarding else { return }
        let k = key(for: signal)
        defaults.set(defaults.integer(forKey: k) + count, forKey: k)
    }

    /// Evaluates the current highest-priority signal at monotonic time `t` (seconds).
    @discardableResult
    func update(signal raw: Signal?, at t: Double) -> CoachHint? {
        let incoming = raw.flatMap { isLearned($0) ? nil : $0 }

        if let cur = active {
            if incoming == cur {
                clearedAt = 0
                return cur.hint
            }
            // Persistent alert can immediately replace an onboarding hint.
            if cur.isOnboarding, let incoming, !incoming.isOnboarding {
                active = incoming
                shownAt = t
                clearedAt = 0
                candidate = nil
                return incoming.hint
            }
            if clearedAt == 0 { clearedAt = t }
            if t - shownAt >= 1.2, t - clearedAt >= 0.6 {
                markLearned(cur)
                active = nil
                candidate = nil
                clearedAt = 0
            }
            return active?.hint
        }

        guard let incoming else {
            candidate = nil
            return nil
        }
        let debounce = incoming == .exposureShifted ? 0.2 : 0.65
        if candidate?.signal != incoming {
            candidate = (incoming, t)
        } else if let c = candidate, t - c.since >= debounce {
            active = incoming
            shownAt = t
            clearedAt = 0
            candidate = nil
        }
        return active?.hint
    }

    func showWelcomeIfNeeded(at t: Double) -> CoachHint? {
        guard !isLearned(.pressToFilm) else { return nil }
        active = .pressToFilm
        shownAt = t
        clearedAt = 0
        return active?.hint
    }

    func userPressedRecord() {
        if active == .pressToFilm {
            markLearned(.pressToFilm, count: 2)
        }
        reset()
    }

    func reset() {
        active = nil
        candidate = nil
        clearedAt = 0
    }
}
