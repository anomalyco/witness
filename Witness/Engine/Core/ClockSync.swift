import Foundation
import AVFoundation
import CoreMedia
import Network
import Darwin
import os

/// Unified monotonic clock anchored on `CMClockGetHostTimeClock()` (`mach_absolute_time`,
/// matching `CMLogItem.timestamp` and `AVAudioTime.hostTime`).
/// Handles `AVCaptureSession.synchronizationClock` conversion, 1 Hz drift anchors,
/// `mach_continuous_time - mach_absolute_time`, bracketed wall-clock anchor, non-blocking SNTP UDP,
/// `ARFrame.timestamp` delta verification, iOS 26 `AVCaptureTimecodeGenerator`, and `AVExternalSyncDevice`.
final class ClockSync: NSObject, @unchecked Sendable, AVCaptureTimecodeGeneratorDelegate {
    struct TimecodeStatus: Equatable, Sendable {
        var formatted: String = "00:00:00:00"
        var locked: Bool = false
        var sourceName: String = "RTC"
        var externalSyncActive: Bool = false
        var externalSyncDeviceCount: Int = 0
    }

    private enum ARClockDomain {
        case machAbsolute
        case machContinuous
    }

    private struct State {
        var syncClock: CMClock?
        var machContinuousMinusAbsoluteS: Double = 0
        var wallUnixStartS: Double = 0
        var wallHostStartS: Double = 0
        var wallBracketS: Double = 0
        var arClockDomain: ARClockDomain?
        var arMinusHostS: Double?
        var ntp: ClockSyncReport.NTPInfo?
        var frozenNTPOffsetS: Double?
        var isSessionActive: Bool = false
        var sessionGeneration: UInt64 = 0
        var syncClockEpoch: UInt64 = 0
        var hasSyncClockAnchor: Bool = false
        var anchors: [ClockSyncReport.Anchor] = []
        var lastAnchorHost: Double = -1e9
        var timecodeStart: String?
        var timecodeSourceMode: Setup.Files.TimecodeSource = .rtc
        var timecodeFPS: Double = 30.0
        var tcConfigGeneration: UInt64 = 0
        var tcActiveSourceIsExternal: Bool = false
        var latestTC: AVCaptureTimecode?
        var latestTCHost: Double = 0
        var tcStatus: AVCaptureTimecodeGenerator.SynchronizationStatus = .unknown
        var tcSourceName: String = "RTC"
        var frameCountStartHost: Double = 0
        var recordingStartShift: Double?
        var recordingEndShift: Double?
    }

    private let hostClock: CMClock = CMClockGetHostTimeClock()
    private let lock = OSAllocatedUnfairLock(initialState: State())
    private let tcQueue = DispatchQueue(label: "anomaly.witness.timecode", qos: .userInitiated)
    private let ntpQueue = DispatchQueue(label: "anomaly.witness.sntp", qos: .utility)
    private var generator: AVCaptureTimecodeGenerator?
    private var ntpInFlight = false
    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    override init() {
        super.init()
        let wall = Self.sampleWallClockAnchor()
        let delta = Self.machContinuousMinusAbsoluteSeconds()
        lock.withLockUnchecked { s in
            s.machContinuousMinusAbsoluteS = delta
            s.wallUnixStartS = wall.unixS
            s.wallHostStartS = wall.hostS
            s.wallBracketS = wall.bracketS
            s.frameCountStartHost = wall.hostS
        }
    }

    // MARK: - Host Clock Primitives

    static func hostTimeNow() -> Double {
        CMClockGetTime(CMClockGetHostTimeClock()).seconds
    }

    static func hostCMTimeNow() -> CMTime {
        CMClockGetTime(CMClockGetHostTimeClock())
    }

    static func machTicksToSeconds(_ ticks: UInt64) -> Double {
        let tb = timebase
        guard tb.denom > 0 else { return 0 }
        return (Double(ticks) * Double(tb.numer)) / (Double(tb.denom) * 1_000_000_000.0)
    }

    /// Computes `mach_continuous_time - mach_absolute_time` in seconds using `mach_timebase_info`.
    static func machContinuousMinusAbsoluteSeconds() -> Double {
        let a0 = mach_absolute_time()
        let c = mach_continuous_time()
        let a1 = mach_absolute_time()
        let aMid = a0 &+ ((a1 &- a0) >> 1)
        if c >= aMid {
            return machTicksToSeconds(c - aMid)
        } else {
            return -machTicksToSeconds(aMid - c)
        }
    }

    /// Bracketed wall-clock Unix anchor (`t0`, `Date()`, `t1`), picking the tightest of 3 rapid samples.
    static func sampleWallClockAnchor() -> (unixS: Double, hostS: Double, bracketS: Double) {
        let hc = CMClockGetHostTimeClock()
        var best = (unixS: Date().timeIntervalSince1970, hostS: CMClockGetTime(hc).seconds, bracketS: Double.infinity)
        for _ in 0..<3 {
            let t0 = CMClockGetTime(hc).seconds
            let unix = Date().timeIntervalSince1970
            let t1 = CMClockGetTime(hc).seconds
            let bracket = max(0, t1 - t0)
            if bracket < best.bracketS {
                best = (unix, 0.5 * (t0 + t1), bracket)
            }
        }
        return best
    }

    // MARK: - Session & Recording Lifecycle

    func setSynchronizationClock(_ clock: CMClock?) {
        let shouldAnchor = lock.withLockUnchecked { s -> Bool in
            let normalized: CMClock? = (clock === hostClock) ? nil : clock
            guard normalized !== s.syncClock else { return false }
            s.syncClock = normalized
            s.syncClockEpoch &+= 1
            return normalized != nil
        }
        if shouldAnchor {
            _ = recordAnchorIfDue(force: true)
        }
    }

    /// Re-samples the wall-clock and `mach_continuous_time - mach_absolute_time` anchor when no
    /// recording session is active (e.g. on foreground/wake after device sleep).
    func refreshWallClockAnchorIfIdle() {
        let wall = Self.sampleWallClockAnchor()
        let delta = Self.machContinuousMinusAbsoluteSeconds()
        lock.withLockUnchecked { s in
            guard !s.isSessionActive else { return }
            s.machContinuousMinusAbsoluteS = delta
            s.wallUnixStartS = wall.unixS
            s.wallHostStartS = wall.hostS
            s.wallBracketS = wall.bracketS
        }
    }

    /// Resets per-bundle anchors and captures fresh wall-clock + continuous-time + start shift.
    func beginSession(fps: Double, queryNTP: Bool = true) {
        let wall = Self.sampleWallClockAnchor()
        let delta = Self.machContinuousMinusAbsoluteSeconds()
        let shift = currentRawShiftSeconds()
        let safeFPS = (fps.isFinite && fps > 0) ? max(1, fps) : 30.0
        lock.withLockUnchecked { s in
            s.sessionGeneration &+= 1
            s.hasSyncClockAnchor = false
            s.machContinuousMinusAbsoluteS = delta
            s.wallUnixStartS = wall.unixS
            s.wallHostStartS = wall.hostS
            s.wallBracketS = wall.bracketS
            s.anchors.removeAll(keepingCapacity: true)
            s.lastAnchorHost = -1e9
            s.arClockDomain = nil
            s.arMinusHostS = nil
            s.timecodeFPS = safeFPS
            s.frameCountStartHost = wall.hostS
            // Freeze the NTP offset used for formatted timecode for the duration of the take
            // so an async SNTP response cannot jump `frames_v2.csv` timecode mid-take.
            s.isSessionActive = true
            let currentNTP = s.ntp?.offsetS ?? 0
            s.frozenNTPOffsetS = currentNTP.isFinite ? currentNTP : 0
            s.recordingStartShift = shift
            s.recordingEndShift = shift
        }
        let startTC = formattedTimecode(atHost: wall.hostS, fps: safeFPS)
        lock.withLockUnchecked { s in
            s.timecodeStart = startTC
        }
        _ = recordAnchorIfDue(force: true)
        if queryNTP {
            querySNTPAsync()
        }
    }

    func endSession() -> (startShift: Double, endShift: Double) {
        _ = recordAnchorIfDue(force: true)
        let end = currentRawShiftSeconds()
        return lock.withLockUnchecked { s in
            s.recordingEndShift = end
            s.isSessionActive = false
            s.frozenNTPOffsetS = nil
            return (s.recordingStartShift ?? end, end)
        }
    }

    /// Converts a `CMTime` from the active `AVCaptureSession.synchronizationClock` (or explicit `sourceClock`)
    /// into the canonical `CMClockGetHostTimeClock()` domain.
    func convertToHost(_ pts: CMTime, from sourceClock: CMClock? = nil) -> CMTime {
        guard pts.isNumeric else { return pts }
        let src = sourceClock ?? lock.withLockUnchecked { $0.syncClock }
        guard let src, src !== hostClock else { return pts }
        let converted = CMSyncConvertTime(pts, from: src, to: hostClock)
        return converted.isNumeric ? converted : .invalid
    }

    func convertToHostSeconds(_ pts: CMTime, from sourceClock: CMClock? = nil) -> Double {
        let c = convertToHost(pts, from: sourceClock)
        return c.isNumeric ? c.seconds : Self.hostTimeNow()
    }

    /// Returns `t_host - t_sync` for the active synchronization clock (0 when already on host clock).
    func currentRawShiftSeconds(from sourceClock: CMClock? = nil) -> Double {
        let src = sourceClock ?? lock.withLockUnchecked { $0.syncClock }
        guard let src, src !== hostClock else { return 0 }
        let tSync = CMClockGetTime(src)
        let tHost = CMSyncConvertTime(tSync, from: src, to: hostClock)
        let diff = (tHost - tSync).seconds
        return diff.isFinite ? diff : 0
    }

    /// Records a 1 Hz `ClockSyncReport.Anchor` using `CMSyncConvertTime` + `CMSyncGetRelativeRate`.
    /// Tags each anchor with its `CMClock` epoch so `driftPpm` never diffs across different clocks,
    /// and discards stale samples if `beginSession` or `setSynchronizationClock` raced the query.
    @discardableResult
    func recordAnchorIfDue(force: Bool = false) -> ClockSyncReport.Anchor? {
        let nowHost = Self.hostTimeNow()
        let sample: (src: CMClock, isSync: Bool, sessionGen: UInt64, clockEpoch: UInt64)? = lock.withLockUnchecked { s in
            guard force || (nowHost - s.lastAnchorHost) >= 1.0 else { return nil }
            let activeSync = s.syncClock
            let isSync = activeSync != nil
            // Skip nil/hostClock substitutions once tracking a real synchronization clock.
            if !isSync, s.hasSyncClockAnchor { return nil }
            s.lastAnchorHost = nowHost
            return (activeSync ?? hostClock, isSync, s.sessionGeneration, s.syncClockEpoch)
        }
        guard let sample else { return nil }
        let tSyncCM = CMClockGetTime(sample.src)
        let tHostCM = sample.isSync ? CMSyncConvertTime(tSyncCM, from: sample.src, to: hostClock) : tSyncCM
        guard tSyncCM.isNumeric, tHostCM.isNumeric else { return nil }
        let tSync = tSyncCM.seconds
        let tHost = tHostCM.seconds
        guard tSync.isFinite, tHost.isFinite else { return nil }
        let rate = sample.isSync ? CMSyncGetRelativeRate(sample.src, relativeTo: hostClock) : 1.0
        let anchor = ClockSyncReport.Anchor(
            tHost: SafeJSON.finite(tHost),
            tSync: SafeJSON.finite(tSync),
            offsetS: SafeJSON.finite(tHost - tSync),
            relativeRate: rate.isFinite && rate > 0 ? rate : 1.0,
            clockID: sample.isSync ? "sync-\(sample.clockEpoch)" : "host"
        )
        let appended = lock.withLockUnchecked { s -> Bool in
            guard s.sessionGeneration == sample.sessionGen,
                  s.syncClockEpoch == sample.clockEpoch else {
                return false
            }
            if sample.isSync, !s.hasSyncClockAnchor {
                s.anchors.removeAll { $0.clockID == "host" }
                s.hasSyncClockAnchor = true
            } else if !sample.isSync, s.hasSyncClockAnchor {
                return false
            }
            s.anchors.append(anchor)
            // Keep bounded on multi-hour takes (~4 hours at 1 Hz = 14400).
            if s.anchors.count > 14_400 {
                s.anchors.removeFirst(s.anchors.count - 14_400)
            }
            return true
        }
        return appended ? anchor : nil
    }

    /// Checks `ARFrame.timestamp` against `CMClockGetHostTimeClock()` and caches `ar - host`.
    /// Note: ARKit timestamps are normally `mach_absolute_time` (slightly in the past by capture latency ~10-40 ms).
    /// If `arTimestamp` matches `mach_continuous_time` (large sleep delta), records the true offset.
    func observeARFrameTimestamp(_ arTimestamp: Double) -> Double {
        guard arTimestamp.isFinite else { return Self.hostTimeNow() }
        let nowHost = Self.hostTimeNow()
        let contDelta = Self.machContinuousMinusAbsoluteSeconds()
        let rawDelta = arTimestamp - nowHost
        // Latch the inferred AR clock domain once per session (reset in `beginSession`)
        // so a >0.5 s delivery stall never flips `inferredOffset` back to 0 mid-take.
        let inferredOffset = lock.withLockUnchecked { s -> Double in
            let domain: ARClockDomain
            if let latched = s.arClockDomain {
                domain = latched
            } else {
                // Only treat as continuous-clock offset if sleep delta is substantial (> 1s) and AR timestamp sits right on it.
                if contDelta > 1.0, abs(rawDelta - contDelta) < 0.5, abs(rawDelta) > 0.5 {
                    domain = .machContinuous
                } else {
                    domain = .machAbsolute
                }
                s.arClockDomain = domain
            }
            let offset = domain == .machContinuous ? contDelta : 0.0
            if s.arMinusHostS == nil {
                s.arMinusHostS = domain == .machContinuous ? contDelta : rawDelta
            } else if domain == .machContinuous {
                s.arMinusHostS = contDelta
            }
            return offset
        }
        return arTimestamp - inferredOffset
    }

    func report() -> ClockSyncReport {
        lock.withLockUnchecked { s in
            ClockSyncReport(
                canonicalClock: "mach_absolute_time_cmclock_host",
                machContinuousMinusAbsoluteS: s.machContinuousMinusAbsoluteS,
                wallClockUnixStartS: s.wallUnixStartS,
                wallClockHostStartS: s.wallHostStartS,
                wallClockBracketS: s.wallBracketS,
                arMinusHostS: s.arMinusHostS,
                ntp: s.ntp,
                timecodeStart: s.timecodeStart,
                timecodeSource: s.tcSourceName,
                anchors: s.anchors
            )
        }
    }

    /// Writes `clock_sync.json` matching the v2.1 snake_case schema (also readable by `BundleLibrary`).
    func writeReport(to bundleURL: URL) {
        Self.writeReport(report(), to: bundleURL.appending(path: "clock_sync.json"))
    }

    static func writeReport(_ r: ClockSyncReport, to url: URL) {
        var dict: [String: Any] = [
            "canonical_clock": r.canonicalClock,
            "mach_continuous_minus_absolute_s": r.machContinuousMinusAbsoluteS,
            "wall_clock_unix_start_s": r.wallClockUnixStartS,
            "wall_clock_host_start_s": r.wallClockHostStartS,
            "wall_clock_bracket_s": r.wallClockBracketS,
            "anchors": r.anchors.map { a in
                var item: [String: Any] = [
                    "t_host": a.tHost,
                    "t_sync": a.tSync,
                    "offset_s": a.offsetS,
                    "relative_rate": a.relativeRate,
                ]
                if let clockID = a.clockID { item["clock_id"] = clockID }
                return item
            },
        ]
        if let ar = r.arMinusHostS { dict["ar_minus_host_s"] = ar }
        if let drift = r.driftPpm { dict["drift_ppm"] = drift }
        if let ntp = r.ntp {
            dict["ntp"] = [
                "server": ntp.server,
                "offset_s": ntp.offsetS,
                "rtt_s": ntp.rttS,
                "stratum": ntp.stratum,
                "queried_at_unix_s": ntp.queriedAtUnixS,
            ] as [String: Any]
        }
        if let tc = r.timecodeStart {
            dict["timecode"] = [
                "start": tc,
                "source": r.timecodeSource ?? "RTC",
            ]
        }
        SafeJSON.write(dict, to: url)
    }

    static func readReport(from url: URL) -> ClockSyncReport? {
        if let d = SafeJSON.readDictionary(from: url), d["canonical_clock"] != nil {
            let anchors = (d["anchors"] as? [[String: Any]] ?? []).map { a in
                ClockSyncReport.Anchor(
                    tHost: (a["t_host"] as? NSNumber)?.doubleValue ?? 0,
                    tSync: (a["t_sync"] as? NSNumber)?.doubleValue ?? 0,
                    offsetS: (a["offset_s"] as? NSNumber)?.doubleValue ?? 0,
                    relativeRate: (a["relative_rate"] as? NSNumber)?.doubleValue ?? 1,
                    clockID: a["clock_id"] as? String
                )
            }
            let ntp: ClockSyncReport.NTPInfo? = (d["ntp"] as? [String: Any]).map { n in
                ClockSyncReport.NTPInfo(
                    server: n["server"] as? String ?? "time.apple.com",
                    offsetS: (n["offset_s"] as? NSNumber)?.doubleValue ?? 0,
                    rttS: (n["rtt_s"] as? NSNumber)?.doubleValue ?? 0,
                    stratum: (n["stratum"] as? NSNumber)?.intValue ?? 0,
                    queriedAtUnixS: (n["queried_at_unix_s"] as? NSNumber)?.doubleValue ?? 0
                )
            }
            let tc = d["timecode"] as? [String: Any]
            return ClockSyncReport(
                canonicalClock: d["canonical_clock"] as? String ?? "mach_absolute_time_cmclock_host",
                machContinuousMinusAbsoluteS: (d["mach_continuous_minus_absolute_s"] as? NSNumber)?.doubleValue ?? 0,
                wallClockUnixStartS: (d["wall_clock_unix_start_s"] as? NSNumber)?.doubleValue ?? 0,
                wallClockHostStartS: (d["wall_clock_host_start_s"] as? NSNumber)?.doubleValue ?? 0,
                wallClockBracketS: (d["wall_clock_bracket_s"] as? NSNumber)?.doubleValue ?? 0,
                arMinusHostS: (d["ar_minus_host_s"] as? NSNumber)?.doubleValue,
                ntp: ntp,
                timecodeStart: tc?["start"] as? String,
                timecodeSource: tc?["source"] as? String,
                anchors: anchors
            )
        }
        return SafeJSON.readDecodable(ClockSyncReport.self, from: url)
    }

    // MARK: - iOS 26 AVCaptureTimecodeGenerator & External Sync

    private static func labelForTimecodeSource(
        _ source: AVCaptureTimecode.Source,
        mode: Setup.Files.TimecodeSource,
        fallback: String
    ) -> String {
        if mode == .external, source.type != .external {
            return "RTC (no ext)"
        }
        return source.displayName.isEmpty ? fallback : source.displayName
    }

    func configureTimecode(source: Setup.Files.TimecodeSource, fps: Double) {
        let safeFPS = (fps.isFinite && fps > 0) ? max(1.0, fps) : 30.0
        let (configGen, modeChanged) = lock.withLockUnchecked { s -> (UInt64, Bool) in
            let changed = s.timecodeSourceMode != source
            s.timecodeSourceMode = source
            s.timecodeFPS = safeFPS
            s.tcConfigGeneration &+= 1
            if changed {
                s.tcStatus = .unknown
                s.latestTC = nil
                s.latestTCHost = 0
                s.tcActiveSourceIsExternal = false
                s.tcSourceName = switch source {
                case .rtc: "RTC"
                case .frameCount: "Frame Count"
                case .external: "RTC (no ext)"
                }
            }
            return (s.tcConfigGeneration, changed)
        }
        #if targetEnvironment(simulator)
        _ = (configGen, modeChanged)
        lock.withLockUnchecked { s in
            s.tcSourceName = switch source {
            case .rtc: "RTC"
            case .frameCount: "Frame Count"
            case .external: "External (Sim RTC)"
            }
            s.tcActiveSourceIsExternal = false
            s.tcStatus = source == .external ? .sourceUnavailable : .synchronized
        }
        #else
        tcQueue.async { [weak self] in
            guard let self else { return }
            guard self.lock.withLockUnchecked({ $0.tcConfigGeneration == configGen }) else { return }
            let hadExisting = self.generator != nil
            let gen: AVCaptureTimecodeGenerator
            if let existing = self.generator {
                gen = existing
            } else {
                gen = AVCaptureTimecodeGenerator()
                gen.setDelegate(self, queue: self.tcQueue)
                gen.synchronizationTimeout = 5.0
                self.generator = gen
            }
            let frameDur = Self.frameDuration(forFPS: safeFPS)
            softLeaf("timecode.frameDuration", onError: { AppLogger.warn("clock", $0) }) {
                gen.timecodeFrameDuration = frameDur
            }
            let chosen: AVCaptureTimecode.Source
            let label: String
            let isExt: Bool
            switch source {
            case .rtc:
                chosen = AVCaptureTimecodeGenerator.realTimeClockSource
                label = "RTC"
                isExt = false
            case .frameCount:
                chosen = AVCaptureTimecodeGenerator.frameCountSource
                label = "Frame Count"
                isExt = false
            case .external:
                if let ext = gen.availableSources.first(where: { $0.type == .external }) {
                    chosen = ext
                    label = ext.displayName.isEmpty ? "External" : ext.displayName
                    isExt = true
                } else {
                    chosen = AVCaptureTimecodeGenerator.realTimeClockSource
                    label = "RTC (no ext)"
                    isExt = false
                }
            }
            // Avoid restarting sync on an already-active external source when only re-configuring.
            if hadExisting, !modeChanged, isExt, gen.currentSource.uuid == chosen.uuid {
                self.lock.withLockUnchecked { s in
                    guard s.tcConfigGeneration == configGen else { return }
                    s.tcSourceName = label
                    s.tcActiveSourceIsExternal = true
                }
                return
            }
            self.lock.withLockUnchecked { s in
                guard s.tcConfigGeneration == configGen else { return }
                s.tcSourceName = label
                s.tcActiveSourceIsExternal = isExt
            }
            softLeaf("timecode.startSync", onError: { AppLogger.warn("clock", $0) }) {
                gen.startSynchronization(source: chosen)
            }
            let initial = gen.generateInitialTimecode()
            let now = Self.hostTimeNow()
            self.lock.withLockUnchecked { s in
                guard s.tcConfigGeneration == configGen else { return }
                s.latestTC = initial
                s.latestTCHost = now
            }
        }
        #endif
    }

    func timecodeGenerator(_ generator: AVCaptureTimecodeGenerator, didReceiveUpdate timecode: AVCaptureTimecode, from source: AVCaptureTimecode.Source) {
        let now = Self.hostTimeNow()
        lock.withLockUnchecked { s in
            s.tcActiveSourceIsExternal = (source.type == .external)
            s.latestTC = timecode
            s.latestTCHost = now
            s.tcSourceName = Self.labelForTimecodeSource(source, mode: s.timecodeSourceMode, fallback: s.tcSourceName)
        }
    }

    func timecodeGenerator(_ generator: AVCaptureTimecodeGenerator, transitionedTo synchronizationStatus: AVCaptureTimecodeGenerator.SynchronizationStatus, for source: AVCaptureTimecode.Source) {
        lock.withLockUnchecked { s in
            s.tcActiveSourceIsExternal = (source.type == .external)
            s.tcStatus = synchronizationStatus
            s.tcSourceName = Self.labelForTimecodeSource(source, mode: s.timecodeSourceMode, fallback: s.tcSourceName)
        }
        AppLogger.debug("clock", "timecode status -> \(synchronizationStatus.rawValue) (\(source.displayName))")
    }

    func timecodeGenerator(_ generator: AVCaptureTimecodeGenerator, didUpdateAvailableSources availableSources: [AVCaptureTimecode.Source]) {
        let wantsExt = lock.withLockUnchecked { $0.timecodeSourceMode == .external }
        guard wantsExt else { return }
        let current = generator.currentSource
        // Keep the already-active external source if it is still present so lock is not dropped mid-take.
        if current.type == .external, availableSources.contains(where: { $0.uuid == current.uuid }) {
            return
        }
        if let ext = availableSources.first(where: { $0.type == .external }) {
            guard current.uuid != ext.uuid else { return }
            lock.withLockUnchecked { s in
                s.tcActiveSourceIsExternal = true
                s.tcStatus = .unknown
                s.latestTC = nil
                s.tcSourceName = ext.displayName.isEmpty ? "External" : ext.displayName
            }
            softLeaf("timecode.switchExt") {
                generator.startSynchronization(source: ext)
            }
        } else if current.type == .external {
            lock.withLockUnchecked { s in
                s.tcActiveSourceIsExternal = false
                s.tcStatus = .sourceUnavailable
                s.latestTC = nil
                s.tcSourceName = "RTC (no ext)"
            }
            softLeaf("timecode.fallbackRTC") {
                generator.startSynchronization(source: AVCaptureTimecodeGenerator.realTimeClockSource)
            }
        }
    }

    func timecodeStatus(fps: Double? = nil) -> TimecodeStatus {
        let now = Self.hostTimeNow()
        let ext = Self.externalSyncStatus()
        let (locked, name) = lock.withLockUnchecked { s -> (Bool, String) in
            let isLocked: Bool = switch s.timecodeSourceMode {
            case .external:
                s.tcActiveSourceIsExternal && s.tcStatus == .synchronized
            case .rtc:
                true
            case .frameCount:
                s.tcStatus == .synchronized || s.tcStatus == .notRequired
            }
            return (isLocked, s.tcSourceName)
        }
        return TimecodeStatus(
            formatted: formattedTimecode(atHost: now, fps: fps),
            locked: locked,
            sourceName: name,
            externalSyncActive: ext.active,
            externalSyncDeviceCount: ext.count
        )
    }

    static func externalSyncStatus() -> (supported: Bool, active: Bool, count: Int) {
        #if targetEnvironment(simulator)
        return (false, false, 0)
        #else
        guard AVExternalSyncDevice.DiscoverySession.isSupported,
              let session = AVExternalSyncDevice.DiscoverySession.shared else {
            return (false, false, 0)
        }
        let devices = session.devices
        let active = devices.contains { $0.status == .activeSync || $0.status == .freeRunSync }
        return (true, active, devices.count)
        #endif
    }

    func formattedTimecode(atHost tHost: Double, fps: Double? = nil) -> String {
        guard tHost.isFinite else { return "00:00:00:00" }
        let snap = lock.withLockUnchecked { $0 }
        let rawFPS = fps ?? snap.timecodeFPS
        let rate = (rawFPS.isFinite && rawFPS >= 1 && rawFPS < Double(Int.max / 2))
            ? max(1, Int(rawFPS.rounded()))
            : 30
        if let tc = snap.latestTC,
           snap.timecodeSourceMode == .external,
           snap.tcActiveSourceIsExternal,
           snap.tcStatus == .synchronized {
            let frameDurS = tc.frameDuration.isNumeric ? tc.frameDuration.seconds : 0
            if frameDurS.isFinite, frameDurS > 0 {
                let dt = tHost - snap.latestTCHost
                let rawAdd = (dt / frameDurS).rounded()
                if rawAdd.isFinite, rawAdd >= Double(Int64.min / 2), rawAdd <= Double(Int64.max / 2) {
                    let addFrames = Int64(rawAdd)
                    let adv = AVCaptureTimecode.advanced(tc, by: addFrames)
                    return String(format: "%02d:%02d:%02d:%02d", adv.hours, adv.minutes, adv.seconds, adv.frames)
                }
            }
            return String(format: "%02d:%02d:%02d:%02d", tc.hours, tc.minutes, tc.seconds, tc.frames)
        }
        if snap.timecodeSourceMode == .frameCount {
            let elapsed = max(0, tHost - snap.frameCountStartHost)
            return Self.formatSeconds(elapsed, fps: rate)
        }
        // RTC (time-of-day) anchored to monotonic host clock + optional NTP offset (frozen during an active take).
        // `mach_absolute_time` pauses during device sleep, so re-anchor automatically while idle when
        // `mach_continuous_time - mach_absolute_time` has shifted.
        var wallUnix = snap.wallUnixStartS
        var wallHost = snap.wallHostStartS
        if !snap.isSessionActive {
            let contDelta = Self.machContinuousMinusAbsoluteSeconds()
            let sleepDelta = contDelta - snap.machContinuousMinusAbsoluteS
            if sleepDelta.isFinite, abs(sleepDelta) > 0.01 {
                let wall = Self.sampleWallClockAnchor()
                let updated = lock.withLockUnchecked { s -> (Double, Double) in
                    guard !s.isSessionActive else { return (s.wallUnixStartS, s.wallHostStartS) }
                    s.machContinuousMinusAbsoluteS = contDelta
                    s.wallUnixStartS = wall.unixS
                    s.wallHostStartS = wall.hostS
                    s.wallBracketS = wall.bracketS
                    return (wall.unixS, wall.hostS)
                }
                wallUnix = updated.0
                wallHost = updated.1
            }
        }
        let rawNTP = snap.isSessionActive ? (snap.frozenNTPOffsetS ?? 0) : (snap.ntp?.offsetS ?? 0)
        let ntpOffset = rawNTP.isFinite ? rawNTP : 0
        let unix = wallUnix + (tHost - wallHost) + ntpOffset
        guard unix.isFinite else { return "00:00:00:00" }
        let tzOffset = Double(TimeZone.current.secondsFromGMT(for: Date(timeIntervalSince1970: unix)))
        var daySec = (unix + tzOffset).truncatingRemainder(dividingBy: 86_400)
        if daySec < 0 { daySec += 86_400 }
        return Self.formatSeconds(daySec, fps: rate)
    }

    static func formatSeconds(_ seconds: Double, fps: Int) -> String {
        let rate = max(1, fps)
        let safe = seconds.isFinite && seconds >= 0 ? seconds : 0
        let rawFrames = (safe * Double(rate)).rounded(.down)
        guard rawFrames.isFinite, rawFrames >= 0, rawFrames < Double(Int64.max / 2) else {
            return "00:00:00:00"
        }
        let totalFrames = Int64(rawFrames)
        let ff = Int(totalFrames % Int64(rate))
        let totalSec = totalFrames / Int64(rate)
        let ss = Int(totalSec % 60)
        let mm = Int((totalSec / 60) % 60)
        let hh = Int((totalSec / 3600) % 24)
        return String(format: "%02d:%02d:%02d:%02d", hh, mm, ss, ff)
    }

    /// Fractional-fps-safe `CMTime` frame duration (e.g. 23.976 -> 1001/24000, 29.97 -> 1001/30000, 59.94 -> 1001/60000).
    static func frameDuration(forFPS fps: Double) -> CMTime {
        guard fps.isFinite, fps > 0 else { return CMTime(value: 1, timescale: 30) }
        if abs(fps - 23.976) < 0.01 { return CMTime(value: 1001, timescale: 24_000) }
        if abs(fps - 29.97) < 0.01 { return CMTime(value: 1001, timescale: 30_000) }
        if abs(fps - 59.94) < 0.02 { return CMTime(value: 1001, timescale: 60_000) }
        if abs(fps - 119.88) < 0.05 { return CMTime(value: 1001, timescale: 120_000) }
        if fps < Double(Int32.max / 2), abs(fps - fps.rounded()) < 0.001 {
            return CMTime(value: 1, timescale: CMTimeScale(max(1, Int(fps.rounded()))))
        }
        return CMTime(seconds: 1.0 / fps, preferredTimescale: 1_000_000)
    }

    // MARK: - Non-Blocking SNTP UDP (time.apple.com:123, 1.5 s timeout)

    func querySNTPAsync(server: String = "time.apple.com", timeout: TimeInterval = 1.5) {
        ntpQueue.async { [weak self] in
            guard let self, !self.ntpInFlight else { return }
            self.ntpInFlight = true
            let conn = NWConnection(host: NWEndpoint.Host(server), port: 123, using: .udp)
            let finished = OSAllocatedUnfairLock(initialState: false)
            let finish: (ClockSyncReport.NTPInfo?) -> Void = { [weak self] info in
                let first = finished.withLock { f -> Bool in
                    if f { return false }
                    f = true
                    return true
                }
                guard first else { return }
                conn.stateUpdateHandler = nil
                conn.cancel()
                if let info, let self {
                    self.lock.withLockUnchecked { $0.ntp = info }
                    AppLogger.debug("clock", String(format: "SNTP %@ offset=%.4fs rtt=%.4fs stratum=%d", info.server, info.offsetS, info.rttS, info.stratum))
                }
                self?.ntpQueue.async { self?.ntpInFlight = false }
            }

            self.ntpQueue.asyncAfter(deadline: .now() + timeout) {
                finish(nil)
            }

            let ntpEpochOffset: Double = 2_208_988_800.0 // 1900 -> 1970
            var didSend = false
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    guard !didSend else { return }
                    didSend = true
                    var packet = Data(count: 48)
                    packet[0] = 0x23 // LI=0, VN=4, Mode=3 (client)
                    let sentT1Unix = Date().timeIntervalSince1970
                    let ntpT1 = sentT1Unix + ntpEpochOffset
                    guard ntpT1.isFinite, ntpT1 >= 0, ntpT1 <= Double(UInt32.max) else {
                        finish(nil)
                        return
                    }
                    let sec = UInt32(ntpT1).bigEndian
                    let fracVal = max(0.0, min(Double(UInt32.max), ((ntpT1 - floor(ntpT1)) * 4_294_967_296.0).rounded(.down)))
                    let frac = UInt32(fracVal).bigEndian
                    withUnsafeBytes(of: sec) { packet.replaceSubrange(40..<44, with: $0) }
                    withUnsafeBytes(of: frac) { packet.replaceSubrange(44..<48, with: $0) }
                    let sentOrigin = Data(packet[40..<48])
                    conn.send(content: packet, completion: .contentProcessed { err in
                        if err != nil { finish(nil); return }
                        conn.receiveMessage { data, _, _, rErr in
                            let t4Unix = Date().timeIntervalSince1970
                            guard rErr == nil, let data, data.count >= 48 else { finish(nil); return }
                            let base = data.startIndex
                            let header = data[base]
                            let leapIndicator = (header >> 6) & 0x03
                            let mode = header & 0x07
                            // Reject unsynchronized (LI=3) and non-server (mode != 4) responses.
                            guard leapIndicator != 3, mode == 4 else { finish(nil); return }
                            let stratum = Int(data[base + 1])
                            guard stratum > 0, stratum < 16 else { finish(nil); return }
                            // Verify originate timestamp matches our transmitted t1.
                            guard data[(base + 24)..<(base + 32)].elementsEqual(sentOrigin) else { finish(nil); return }
                            func readNTP(_ offset: Int) -> Double? {
                                let o = base + offset
                                let s = data[o..<(o + 4)].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
                                let f = data[(o + 4)..<(o + 8)].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
                                guard s != 0 || f != 0 else { return nil }
                                return Double(s) + Double(f) / 4_294_967_296.0 - ntpEpochOffset
                            }
                            guard let t2 = readNTP(32), let t3 = readNTP(40) else { finish(nil); return }
                            let offset = ((t2 - sentT1Unix) + (t3 - t4Unix)) * 0.5
                            let rtt = max(0, (t4Unix - sentT1Unix) - (t3 - t2))
                            guard offset.isFinite, rtt.isFinite, rtt < timeout + 0.5 else { finish(nil); return }
                            finish(ClockSyncReport.NTPInfo(server: server, offsetS: offset, rttS: rtt, stratum: stratum, queriedAtUnixS: t4Unix))
                        }
                    })
                case .failed, .cancelled:
                    finish(nil)
                default:
                    break
                }
            }
            conn.start(queue: self.ntpQueue)
        }
    }
}
