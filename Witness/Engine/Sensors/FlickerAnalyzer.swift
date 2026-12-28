import Foundation
import Accelerate
import CoreVideo
import os

/// Detects mains (50/60 Hz -> 100/120 Hz and harmonics) and high-frequency LED PWM flicker
/// using Accelerate/vDSP FFT on both temporal luma streams and rolling-shutter row-mean profiles.
/// For short readouts (few cycles across a frame), refines the FFT peak with a 4-parameter
/// linear-trend + sinusoid least-squares fit to remove window-leakage and detrending bias.
final class FlickerAnalyzer: @unchecked Sendable {
    static let spectrumMinHz: Double = 40.0
    static let spectrumMaxHz: Double = 400.0
    static let spectrumBinCount: Int = 72 // 5 Hz per bin across 40..400 Hz
    static let maxAnalyzedHz: Double = 4000.0

    private static let minDetectionModulationPercent: Double = 2.0
    private static let minSystemSignalModulationPercent: Double = 0.8
    private static let emitIntervalSeconds: Double = 0.10
    private static let maxTemporalSamples: Int = 512
    private static let maxTemporalWindowSeconds: Double = 2.5
    private static let maxDiffHistory: Int = 8

    private struct DiffFrame {
        let profile: [Float] // centered around 1.0: 1 + 0.5 * (curr - prev) / avg
        let dt: Double
        let readoutSeconds: Double
    }

    private struct State {
        var active: Bool = false
        var temporalTimes: [Double] = []
        var temporalLuma: [Float] = []
        var prevRowMeans: [Float]?
        var prevRowTime: Double?
        var avgRowMeans: [Float]?
        var avgRowCount: Int = 0
        var diffHistory: [DiffFrame] = []
        var lastEmitHost: Double?
        var lastSystemSignal: Bool = false
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    init() {}

    var isActive: Bool {
        lock.withLock { $0.active }
    }

    func setActive(_ active: Bool) {
        lock.withLock { s in
            guard s.active != active else { return }
            s.active = active
            if !active {
                Self.clearBuffers(&s)
            }
        }
    }

    func reset() {
        lock.withLock { s in
            Self.clearBuffers(&s)
        }
    }

    private static func clearBuffers(_ s: inout State) {
        s.temporalTimes.removeAll(keepingCapacity: true)
        s.temporalLuma.removeAll(keepingCapacity: true)
        s.prevRowMeans = nil
        s.prevRowTime = nil
        s.avgRowMeans = nil
        s.avgRowCount = 0
        s.diffHistory.removeAll(keepingCapacity: true)
        s.lastEmitHost = nil
        s.lastSystemSignal = false
    }

    // MARK: - Live Frame Ingestion

    /// Ingests one camera frame when active. Subsamples columns by 8 (and rows when height > 1080)
    /// for sub-millisecond extraction, then combines temporal FFT, frame-differenced rolling-shutter
    /// row-profile FFT (cancelling static scene texture), stationary-band fallback, and iOS 27's
    /// `systemFlickerSignal`. Returns `nil` when inactive or throttled between ~10 Hz updates.
    func ingest(
        pixelBuffer: CVPixelBuffer,
        tHost: Double,
        readoutSeconds: Double?,
        systemFlickerSignal: Bool = false
    ) -> FlickerReading? {
        guard isActive, tHost.isFinite else { return nil }

        guard let rowMeans = Self.extractRowMeans(from: pixelBuffer), !rowMeans.isEmpty else {
            let transition: Bool? = lock.withLock { s in
                guard s.active else { return nil }
                let prev = s.lastSystemSignal
                s.lastSystemSignal = systemFlickerSignal
                guard prev != systemFlickerSignal else { return nil }
                s.lastEmitHost = tHost
                return systemFlickerSignal
            }
            guard let newSignal = transition else { return nil }
            return Self.makeIdleReading(
                systemFlickerSignal: newSignal,
                note: newSignal
                    ? "System sensor detected flicker; pixel format cannot be sampled directly."
                    : "Pixel format cannot be sampled directly."
            )
        }

        var rawFrameMean: Float = 0
        vDSP_meanv(rowMeans, 1, &rawFrameMean, vDSP_Length(rowMeans.count))
        let frameMean = rawFrameMean
        guard frameMean.isFinite else { return nil }

        let validReadout: Double? = readoutSeconds.flatMap {
            ($0.isFinite && $0 >= 0.0005 && $0 <= 0.5) ? $0 : nil
        }

        struct Snapshot {
            let times: [Double]
            let luma: [Float]
            let diffs: [DiffFrame]
            let avgRows: [Float]?
            let readout: Double?
        }

        let snapshot: Snapshot? = lock.withLock { s in
            guard s.active else { return nil }

            // Reset history on backward timestamp jump or forward delivery gap (>= 0.25 s).
            if let lastT = s.temporalTimes.last {
                if tHost <= lastT {
                    if tHost < lastT - 0.001 {
                        Self.clearBuffers(&s)
                    } else {
                        return nil
                    }
                } else if (tHost - lastT) >= 0.25 {
                    let prevSignal = s.lastSystemSignal
                    Self.clearBuffers(&s)
                    s.lastSystemSignal = prevSignal
                }
            }

            s.temporalTimes.append(tHost)
            s.temporalLuma.append(frameMean)
            let cutoff = tHost - Self.maxTemporalWindowSeconds
            var dropCount = 0
            while dropCount < s.temporalTimes.count && s.temporalTimes[dropCount] < cutoff {
                dropCount += 1
            }
            if s.temporalTimes.count - dropCount > Self.maxTemporalSamples {
                dropCount = s.temporalTimes.count - Self.maxTemporalSamples
            }
            if dropCount > 0 {
                s.temporalTimes.removeFirst(dropCount)
                s.temporalLuma.removeFirst(dropCount)
            }

            if let rs = validReadout {
                if let prev = s.prevRowMeans, let prevT = s.prevRowTime, prev.count == rowMeans.count {
                    let dt = tHost - prevT
                    if dt > 0 && dt < 0.25 {
                        var diff = [Float](repeating: 1.0, count: rowMeans.count)
                        for i in 0..<rowMeans.count {
                            let c = rowMeans[i]
                            let p = prev[i]
                            let denom = max(0.5 * (c + p), 0.05)
                            // For I_k = S*(1 + m*sin(wt + phi_k)), 0.5*(c-p)/avg = m*sin(dphi/2)*cos(...).
                            let norm = max(-0.95, min(0.95, 0.5 * (c - p) / denom))
                            diff[i] = 1.0 + norm
                        }
                        s.diffHistory.append(DiffFrame(profile: diff, dt: dt, readoutSeconds: rs))
                        if s.diffHistory.count > Self.maxDiffHistory {
                            s.diffHistory.removeFirst(s.diffHistory.count - Self.maxDiffHistory)
                        }
                    } else {
                        s.diffHistory.removeAll(keepingCapacity: true)
                        s.avgRowMeans = nil
                        s.avgRowCount = 0
                    }
                } else {
                    s.diffHistory.removeAll(keepingCapacity: true)
                    s.avgRowMeans = nil
                    s.avgRowCount = 0
                }

                // Exponentially smoothed row profile catches stationary bands (e.g. 120 Hz @ 30/60 fps).
                if var avg = s.avgRowMeans, avg.count == rowMeans.count {
                    let alpha: Float = 0.25
                    let oneMinus: Float = 1.0 - alpha
                    for i in 0..<avg.count {
                        avg[i] = avg[i] * oneMinus + rowMeans[i] * alpha
                    }
                    s.avgRowMeans = avg
                    s.avgRowCount += 1
                } else {
                    s.avgRowMeans = rowMeans
                    s.avgRowCount = 1
                }
                s.prevRowMeans = rowMeans
                s.prevRowTime = tHost
            } else {
                s.prevRowMeans = nil
                s.prevRowTime = nil
                s.diffHistory.removeAll(keepingCapacity: true)
                s.avgRowMeans = nil
                s.avgRowCount = 0
            }

            let signalRose = systemFlickerSignal && !s.lastSystemSignal
            s.lastSystemSignal = systemFlickerSignal

            let hasEnoughData = !s.diffHistory.isEmpty || s.temporalLuma.count >= 16 || signalRose
            guard hasEnoughData else { return nil }

            if !signalRose, let lastEmit = s.lastEmitHost, (tHost - lastEmit) < Self.emitIntervalSeconds {
                return nil
            }
            s.lastEmitHost = tHost

            return Snapshot(
                times: s.temporalTimes,
                luma: s.temporalLuma,
                diffs: s.diffHistory,
                avgRows: s.avgRowCount >= 2 ? s.avgRowMeans : nil,
                readout: validReadout
            )
        }

        guard let snap = snapshot else { return nil }
        return Self.combineSnapshot(
            times: snap.times,
            luma: snap.luma,
            diffs: snap.diffs,
            avgRows: snap.avgRows,
            readoutSeconds: snap.readout,
            systemFlickerSignal: systemFlickerSignal
        )
    }

    private static func combineSnapshot(
        times: [Double],
        luma: [Float],
        diffs: [DiffFrame],
        avgRows: [Float]?,
        readoutSeconds: Double?,
        systemFlickerSignal: Bool
    ) -> FlickerReading {
        let estFPS = estimateSampleRate(times: times)
        var temporalReading: FlickerReading?
        if let fps = estFPS, luma.count >= 16 {
            temporalReading = analyzeTemporal(
                samples: luma,
                sampleRateHz: fps,
                systemFlickerSignal: systemFlickerSignal
            )
        }

        // Analyze rolling-shutter frame-differenced profiles (cancels static scene texture).
        var diffReading: FlickerReading?
        if !diffs.isEmpty {
            diffReading = analyzeDiffHistory(diffs, systemFlickerSignal: systemFlickerSignal)
        }

        // High-speed temporal stream (> 240 Hz) directly resolves 100/120 Hz without aliasing.
        if let fps = estFPS, fps > 240.0, luma.count >= 32, let tr = temporalReading {
            if let tHz = tr.detectedHz {
                // Prefer row-profile when it detects a frequency above temporal Nyquist whose alias
                // matches the temporal peak, or when it is substantially stronger.
                if let dr = diffReading, let dHz = dr.detectedHz, dHz > fps * 0.5 {
                    let alias = aliasedFrequency(dHz, sampleRateHz: fps)
                    let aliasMatches = abs(alias - tHz) <= max(2.0, dHz * 0.03)
                    if aliasMatches || dr.modulationPercent > tr.modulationPercent * 1.25 {
                        return dr
                    }
                }
                return tr
            }
            if let dr = diffReading, dr.detectedHz != nil {
                return dr
            }
            return tr
        }

        // At <= 240 fps, rolling-shutter frame-diff is the primary non-aliased detector.
        if let dr = diffReading, dr.detectedHz != nil {
            return dr
        }

        // Fallback for stationary bands (e.g. 120 Hz at exact 30/60 fps where frame-diff cancels out).
        if let avgRows, let rs = readoutSeconds {
            let staticReading = analyzeRowProfile(
                rowMeans: avgRows,
                readoutSeconds: rs,
                systemFlickerSignal: systemFlickerSignal
            )
            if let hz = staticReading.detectedHz, staticReading.modulationPercent >= 3.0 {
                // Check whether this frequency would indeed be nearly stationary at the current fps,
                // or is strong enough to report as rolling-shutter banding.
                let isStationary: Bool = {
                    guard let fps = estFPS, fps > 1 else { return true }
                    return abs(sin(.pi * hz / fps)) < 0.30
                }()
                if isStationary || staticReading.modulationPercent >= 8.0 {
                    var out = staticReading
                    out.note = "Stationary rolling-shutter banding at \(formatHz(hz)) (aim at a plain wall to avoid scene texture)."
                    return out
                }
            }
        }

        if let tr = temporalReading {
            if tr.detectedHz != nil { return tr }
            if let dr = diffReading {
                var merged = dr
                if let fps = estFPS, fps <= 240.0, merged.detectedHz == nil, !systemFlickerSignal,
                   (readoutSeconds ?? 1.0) >= 0.0085 {
                    merged.note = "No flicker detected via rolling-shutter scan (\(Int(fps.rounded())) fps)."
                }
                return merged
            }
            return tr
        }

        if let dr = diffReading {
            return dr
        }

        return makeIdleReading(
            systemFlickerSignal: systemFlickerSignal,
            note: systemFlickerSignal
                ? "System sensor detected flicker; gathering frames to measure frequency."
                : "Gathering frames…"
        )
    }

    /// Combines recent consecutive frame-differenced row profiles by averaging their 40..400 Hz
    /// spectra and picking the strongest phase-corrected rolling-shutter detection.
    private static func analyzeDiffHistory(
        _ diffs: [DiffFrame],
        systemFlickerSignal: Bool
    ) -> FlickerReading {
        var best: FlickerReading?
        var bestScore: Double = -1
        var avgSpectrum = [Float](repeating: 0, count: spectrumBinCount)
        var specCount: Float = 0

        // Evaluate the most recent up to 4 diffs (already fast; avoids stale transitions).
        let recent = diffs.suffix(4)
        for frame in recent {
            let r = analyzeRowProfile(
                rowMeans: frame.profile,
                readoutSeconds: frame.readoutSeconds,
                systemFlickerSignal: systemFlickerSignal,
                frameDiffDt: frame.dt
            )
            if r.spectrum.count == spectrumBinCount {
                vDSP_vadd(avgSpectrum, 1, r.spectrum, 1, &avgSpectrum, 1, vDSP_Length(spectrumBinCount))
                specCount += 1
            }
            // Prefer detected frames, ranked by their unboosted (highest-SNR) modulation.
            let score: Double
            if let hz = r.detectedHz {
                let divisor = frame.dt > 0 ? max(abs(sin(.pi * hz * frame.dt)), 0.25) : 1.0
                score = 1000.0 + r.modulationPercent * divisor
            } else {
                score = r.modulationPercent
            }
            if score > bestScore {
                bestScore = score
                best = r
            }
        }

        guard var result = best else {
            return makeIdleReading(systemFlickerSignal: systemFlickerSignal, note: "Point at a light or lit wall.")
        }
        if specCount > 0 {
            var inv = 1.0 / specCount
            vDSP_vsmul(avgSpectrum, 1, &inv, &avgSpectrum, 1, vDSP_Length(spectrumBinCount))
            if result.detectedHz != nil, let maxS = avgSpectrum.max(), maxS > 0.05,
               let hz = result.detectedHz, hz >= spectrumMinHz && hz <= spectrumMaxHz {
                var scale = 1.0 / maxS
                vDSP_vsmul(avgSpectrum, 1, &scale, &avgSpectrum, 1, vDSP_Length(spectrumBinCount))
            }
            result.spectrum = avgSpectrum.map { min(1.0, max(0.0, $0.isFinite ? $0 : 0)) }
        }
        if let hz = result.detectedHz {
            let mainsText = result.mainsHz.map { " (\($0) Hz mains)" } ?? " (PWM)"
            result.note = "Detected \(formatHz(hz))\(mainsText) from rolling-shutter banding, \(String(format: "%.1f", result.modulationPercent))% modulation."
        }
        return result
    }

    private static func estimateSampleRate(times: [Double]) -> Double? {
        guard times.count >= 2 else { return nil }
        var dts: [Double] = []
        dts.reserveCapacity(times.count - 1)
        for i in 1..<times.count {
            let dt = times[i] - times[i - 1]
            if dt.isFinite && dt > 1e-5 && dt < 1.0 {
                dts.append(dt)
            }
        }
        guard !dts.isEmpty else { return nil }
        dts.sort()
        let mid = dts.count / 2
        let median = dts.count.isMultiple(of: 2) ? 0.5 * (dts[mid - 1] + dts[mid]) : dts[mid]
        guard median > 0 else { return nil }
        return 1.0 / median
    }

    // MARK: - Static Spectral Analyzers

    /// Analyzes a uniformly sampled temporal luma series using a Hann-windowed, zero-padded vDSP FFT.
    /// Directly detects 100/120 Hz and PWM up to Nyquist when `sampleRateHz >= 200`; notes aliasing below 200 Hz.
    static func analyzeTemporal(
        samples: [Float],
        sampleRateHz: Double,
        systemFlickerSignal: Bool = false
    ) -> FlickerReading {
        guard sampleRateHz.isFinite, sampleRateHz > 0 else {
            return makeIdleReading(systemFlickerSignal: systemFlickerSignal, note: "Invalid sample rate.")
        }
        let clean = sanitizeSamples(samples, maxCount: 65_536)
        guard clean.count >= 16 else {
            return makeIdleReading(systemFlickerSignal: systemFlickerSignal, note: "Need more frames to measure flicker.")
        }

        var meanF: Float = 0
        vDSP_meanv(clean, 1, &meanF, vDSP_Length(clean.count))
        let mean = Double(meanF)
        guard mean.isFinite, mean > 1e-6 else {
            return makeIdleReading(systemFlickerSignal: systemFlickerSignal, note: "Scene is too dark to measure flicker.")
        }

        let n = clean.count
        let duration = Double(n) / sampleRateHz
        let nyquist = sampleRateHz * 0.5
        let isLowRate = sampleRateHz <= 240.0

        // Remove DC (and gentle linear trend only when window spans many cycles of 40 Hz).
        let centered: [Float]
        if !isLowRate && duration >= 0.1 {
            centered = detrendLinear(clean)
        } else {
            var negMean = -meanF
            var out = [Float](repeating: 0, count: n)
            vDSP_vsadd(clean, 1, &negMean, &out, 1, vDSP_Length(n))
            centered = out
        }

        let fftN = chooseFFTLength(sampleCount: n * 4, minLength: 4096, maxLength: 65_536)
        guard let amps = computeHannAmplitudeSpectrum(centered, fftLength: fftN) else {
            return makeIdleReading(systemFlickerSignal: systemFlickerSignal, note: "Could not compute FFT.")
        }

        let minHz = isLowRate ? max(1.0, 2.0 / duration) : spectrumMinHz
        let maxHz = min(maxAnalyzedHz, nyquist)
        guard maxHz > minHz else {
            return makeIdleReading(
                systemFlickerSignal: systemFlickerSignal,
                note: "Sample rate \(Int(sampleRateHz.rounded())) Hz is too low to resolve flicker (aliasing at or below 240 Hz)."
            )
        }

        let df = sampleRateHz / Double(fftN)
        let peak = findPeak(amplitudes: amps, df: df, minHz: minHz, maxHz: maxHz, duration: duration, includeNyquist: true)
        var peakHz = peak.hz
        var peakAmp = peak.amp
        var refDC = mean
        var fitR2: Double = 1.0

        // Refine with exact 4-parameter fit when fewer than 10 cycles fall inside the window.
        if peakAmp > mean * 0.002, peakHz * duration < 10.0, peakHz < nyquist * 0.98 {
            let minFitHz = max(minHz, 0.85 / duration)
            let maxFitHz = min(maxHz, nyquist * 0.98)
            if maxFitHz > minFitHz,
               let refined = refineSinusoid(
                   samples: clean,
                   sampleRateHz: sampleRateHz,
                   centerHz: peakHz,
                   minHz: minFitHz,
                   maxHz: maxFitHz
               ),
               refined.dc > 1e-6 {
                peakHz = refined.hz
                peakAmp = refined.amp
                refDC = refined.dc
                fitR2 = refined.r2
            }
        }

        let rawMod = min(100.0, max(0.0, (peakAmp / refDC) * 100.0))
        let snrOK = isSignificantPeak(
            peakAmp: peak.amp,
            amplitudes: amps,
            df: df,
            minHz: minHz,
            maxHz: maxHz,
            cycles: peakHz * duration,
            fitR2: fitR2
        )
        let threshold = systemFlickerSignal ? minSystemSignalModulationPercent : minDetectionModulationPercent
        let detected = snrOK && rawMod >= threshold && peakHz.isFinite
        let modulation = (snrOK || rawMod < threshold) ? rawMod : 0.0

        let spectrum = buildDisplaySpectrum(
            amplitudes: amps,
            df: df,
            nyquist: nyquist,
            globalPeakAmp: Double(amps[peak.bin]),
            mean: refDC
        )

        if isLowRate {
            let alias100 = aliasedFrequency(100.0, sampleRateHz: sampleRateHz)
            let alias120 = aliasedFrequency(120.0, sampleRateHz: sampleRateHz)
            let nyqText = nyquist.rounded() == nyquist ? String(format: "%.0f", nyquist) : String(format: "%.1f", nyquist)
            let aliasHint = String(
                format: "Sample rate %.0f Hz ≤ 240 Hz (Nyquist %@ Hz); 100/120 Hz flicker may alias (100→%.0f Hz, 120→%.0f Hz).",
                sampleRateHz, nyqText, alias100, alias120
            )
            if detected {
                var suspectedMains: Int?
                if abs(peakHz - alias100) <= 1.5 && abs(alias100 - alias120) > 2.5 && alias100 >= 1.0 {
                    suspectedMains = 50
                } else if abs(peakHz - alias120) <= 1.5 && abs(alias100 - alias120) > 2.5 && alias120 >= 1.0 {
                    suspectedMains = 60
                }
                let sev = severityLabel(modulationPercent: modulation, systemFlickerSignal: systemFlickerSignal)
                let note = "Possible aliased flicker at \(formatHz(peakHz)) (\(String(format: "%.1f", modulation))%). \(aliasHint)"
                return FlickerReading(
                    isAnalyzing: true,
                    detectedHz: peakHz,
                    mainsHz: suspectedMains,
                    modulationPercent: modulation,
                    severity: sev,
                    systemFlickerSignal: systemFlickerSignal,
                    recommendedShutters: recommendedShutters(forFlickerHz: suspectedMains.map { Double($0 * 2) }, mainsHz: suspectedMains),
                    spectrum: spectrum,
                    note: note
                )
            }
            let sev = severityLabel(modulationPercent: modulation, systemFlickerSignal: systemFlickerSignal)
            let prefix = systemFlickerSignal ? "System sensor flagged flicker. " : "No beat detected. "
            return FlickerReading(
                isAnalyzing: true,
                detectedHz: nil,
                mainsHz: nil,
                modulationPercent: modulation,
                severity: sev,
                systemFlickerSignal: systemFlickerSignal,
                recommendedShutters: recommendedShutters(forFlickerHz: nil, mainsHz: nil),
                spectrum: spectrum,
                note: prefix + aliasHint
            )
        }

        let detectedHz: Double? = detected ? peakHz : nil
        let mains = detectedHz.flatMap(classifyMainsHz)
        let sev = severityLabel(modulationPercent: modulation, systemFlickerSignal: systemFlickerSignal)
        let shutters = recommendedShutters(forFlickerHz: detectedHz, mainsHz: mains)
        let note: String
        if let hz = detectedHz {
            let tag = mains.map { " (\($0) Hz mains)" } ?? " (PWM)"
            let nyqNote = sampleRateHz < 240.0 ? " (Note: 120 Hz is above Nyquist at \(Int(sampleRateHz.rounded())) Hz.)" : ""
            note = "Detected \(formatHz(hz))\(tag), \(String(format: "%.1f", modulation))% modulation.\(nyqNote)"
        } else if systemFlickerSignal {
            note = "System sensor detected flicker; modulation below threshold at current shutter."
        } else {
            note = "No significant flicker detected (\(String(format: "%.1f", modulation))%)."
        }

        return FlickerReading(
            isAnalyzing: true,
            detectedHz: detectedHz,
            mainsHz: mains,
            modulationPercent: modulation,
            severity: sev,
            systemFlickerSignal: systemFlickerSignal,
            recommendedShutters: shutters,
            spectrum: spectrum,
            note: note
        )
    }

    /// Analyzes a spatial row-mean rolling-shutter banding profile spanning `readoutSeconds`.
    /// Effective sampling rate is `rowMeans.count / readoutSeconds`. Removes linear lighting gradient,
    /// anti-alias decimates when massively oversampled for crisp ~0.5 Hz zero-padded FFT bins,
    /// and refines low-cycle-count peaks (e.g. 1–10 cycles of 100/120 Hz) via exact least squares.
    static func analyzeRowProfile(
        rowMeans: [Float],
        readoutSeconds: Double,
        systemFlickerSignal: Bool = false,
        frameDiffDt: Double? = nil
    ) -> FlickerReading {
        guard readoutSeconds.isFinite, readoutSeconds > 0 else {
            return makeIdleReading(systemFlickerSignal: systemFlickerSignal, note: "Rolling-shutter readout duration is unmeasured.")
        }
        let clean = sanitizeSamples(rowMeans, maxCount: 16_384)
        guard clean.count >= 16 else {
            return makeIdleReading(systemFlickerSignal: systemFlickerSignal, note: "Row profile is too short to analyze.")
        }

        var meanF: Float = 0
        vDSP_meanv(clean, 1, &meanF, vDSP_Length(clean.count))
        let origMean = Double(meanF)
        guard origMean.isFinite, origMean > 1e-6 else {
            return makeIdleReading(systemFlickerSignal: systemFlickerSignal, note: "Scene is too dark to measure flicker.")
        }

        let origFS = Double(clean.count) / readoutSeconds
        // Boxcar-decimate to keep fs >= 10 kHz (Nyquist >= 5 kHz, safely above 4 kHz PWM)
        // and at least 128 samples, yielding sub-Hz FFT bin spacing after zero-padding.
        let maxFactorByFS = Int(floor(origFS / 10_000.0))
        let maxFactorByCount = clean.count / 128
        let decimateFactor = max(1, min(maxFactorByFS, maxFactorByCount))

        let working: [Float]
        let fs: Double
        if decimateFactor > 1 {
            let outCount = clean.count / decimateFactor
            var dec = [Float](repeating: 0, count: outCount)
            let inv = 1.0 / Float(decimateFactor)
            clean.withUnsafeBufferPointer { src in
                guard let base = src.baseAddress else { return }
                for i in 0..<outCount {
                    var sum: Float = 0
                    vDSP_sve(base.advanced(by: i * decimateFactor), 1, &sum, vDSP_Length(decimateFactor))
                    dec[i] = sum * inv
                }
            }
            working = dec
            fs = origFS / Double(decimateFactor)
        } else {
            working = clean
            fs = origFS
        }

        let n = working.count
        let duration = Double(n) / fs
        let nyquist = fs * 0.5
        let detrended = detrendLinear(working)

        // Choose zero-padded FFT length for <= ~1 Hz bin spacing where practical (up to 32768).
        let targetFFT = max(8192, Int(ceil(fs / 1.0)))
        let fftN = chooseFFTLength(sampleCount: max(n * 4, targetFFT), minLength: 8192, maxLength: 32_768)
        guard let amps = computeHannAmplitudeSpectrum(detrended, fftLength: fftN) else {
            return makeIdleReading(systemFlickerSignal: systemFlickerSignal, note: "Could not compute row-profile FFT.")
        }

        let minHz = max(spectrumMinHz, 0.85 / duration)
        let maxHz = min(maxAnalyzedHz, nyquist)
        guard maxHz > minHz else {
            return makeIdleReading(
                systemFlickerSignal: systemFlickerSignal,
                note: "Readout window (\(String(format: "%.1f", readoutSeconds * 1000)) ms) is too short to resolve flicker."
            )
        }

        let df = fs / Double(fftN)
        let peak = findPeak(amplitudes: amps, df: df, minHz: minHz, maxHz: maxHz, duration: duration, includeNyquist: false)
        var peakHz = peak.hz
        var peakAmp = peak.amp / boxcarGain(freqHz: peak.hz, origFS: origFS, factor: decimateFactor)
        var refDC = origMean
        var fitR2: Double = 1.0
        var pinnedAtLowEdge = false

        // When fewer than 10 cycles span the frame readout, linear detrending and the Hann
        // negative-frequency lobe shift the FFT peak; refine with exact 4-parameter LS fit.
        if peakAmp > origMean * 0.002, peakHz * duration < 10.0, peakHz < nyquist * 0.95 {
            let fitMinHz = max(spectrumMinHz, 0.80 / duration)
            let fitMaxHz = min(maxHz, nyquist * 0.95)
            if fitMaxHz > fitMinHz,
               let refined = refineSinusoid(
                   samples: working,
                   sampleRateHz: fs,
                   centerHz: peakHz,
                   minHz: fitMinHz,
                   maxHz: fitMaxHz
               ),
               refined.dc > 1e-6 {
                let gain = boxcarGain(freqHz: refined.hz, origFS: origFS, factor: decimateFactor)
                peakHz = refined.hz
                peakAmp = refined.amp / gain
                refDC = refined.dc
                fitR2 = refined.r2
                // Reject sub-cycle lens vignetting pinned against the lower cycle boundary.
                if fitMinHz > spectrumMinHz && refined.hz <= fitMinHz * 1.01 && refined.hz * duration < 0.88 {
                    pinnedAtLowEdge = true
                }
            }
        }

        let rawMod = min(100.0, max(0.0, (peakAmp / refDC) * 100.0))
        let snrOK = !pinnedAtLowEdge && isSignificantPeak(
            peakAmp: peak.amp,
            amplitudes: amps,
            df: df,
            minHz: minHz,
            maxHz: maxHz,
            cycles: peakHz * duration,
            fitR2: fitR2
        )
        let threshold = systemFlickerSignal ? minSystemSignalModulationPercent : minDetectionModulationPercent
        let effectiveMod: Double
        if let dt = frameDiffDt, dt.isFinite, dt > 0, peakHz.isFinite, peakHz > 0 {
            // Compensate for |sin(pi * f * dt)| from consecutive frame differencing,
            // clamping the divisor at 0.25 to avoid a discontinuity or excessive noise boost.
            let gain = abs(sin(.pi * peakHz * dt))
            effectiveMod = min(100.0, rawMod / max(gain, 0.25))
        } else {
            effectiveMod = rawMod
        }
        let detected = snrOK && effectiveMod >= threshold && peakHz.isFinite
        let modulation = snrOK ? effectiveMod : (rawMod < threshold ? rawMod : 0.0)

        let spectrum = buildDisplaySpectrum(
            amplitudes: amps,
            df: df,
            nyquist: nyquist,
            globalPeakAmp: Double(amps[peak.bin]),
            mean: refDC
        )

        let detectedHz: Double? = detected ? peakHz : nil
        let mains = detectedHz.flatMap(classifyMainsHz)
        let sev = severityLabel(modulationPercent: modulation, systemFlickerSignal: systemFlickerSignal)
        let shutters = recommendedShutters(forFlickerHz: detectedHz, mainsHz: mains)

        let note: String
        if let hz = detectedHz {
            let tag = mains.map { " (\($0) Hz mains)" } ?? " (PWM)"
            note = "Detected \(formatHz(hz))\(tag) banding, \(String(format: "%.1f", modulation))% modulation."
        } else if readoutSeconds < 0.0085 {
            let ms = String(format: "%.1f", readoutSeconds * 1000.0)
            note = systemFlickerSignal
                ? "System sensor flagged flicker. Readout (\(ms) ms) is shorter than one 100/120 Hz cycle."
                : "No high-frequency banding detected; \(ms) ms readout is shorter than one 100/120 Hz cycle."
        } else if systemFlickerSignal {
            note = "System sensor detected flicker; try a faster shutter or aim at a bright lit wall."
        } else {
            note = "No significant flicker banding detected (\(String(format: "%.1f", modulation))%)."
        }

        return FlickerReading(
            isAnalyzing: true,
            detectedHz: detectedHz,
            mainsHz: mains,
            modulationPercent: modulation,
            severity: sev,
            systemFlickerSignal: systemFlickerSignal,
            recommendedShutters: shutters,
            spectrum: spectrum,
            note: note
        )
    }

    /// Returns flicker-free shutter denominators `N` (for `1/N` s) that are true integer multiples
    /// of the flicker period `1/f` (i.e. `N = f / k` for integer `k >= 1`). Never returns half-period
    /// shutters such as `1/200` for 100 Hz or `1/240` for 120 Hz.
    static func recommendedShutters(forFlickerHz hz: Double?, mainsHz: Int?) -> [Int] {
        if let hz, hz.isFinite, hz >= 20.0 {
            // Snap close hits to exact nominal mains flicker frequencies.
            if let snapped = snapMainsFlickerHz(hz, preferredMains: mainsHz) {
                switch snapped {
                case 50: return [25, 50]
                case 60: return [30, 60]
                case 100: return [25, 50, 100]
                case 120: return [24, 30, 60, 120]
                case 200: return [25, 50, 100, 200]
                case 240: return [30, 60, 120, 240]
                case 300: return [25, 50, 100, 150, 300]
                case 360: return [30, 60, 120, 180, 360]
                default: break
                }
            }

            // General PWM frequency: prefer standard cinema/video denominators where f / D is an integer.
            let standard = [24, 25, 30, 48, 50, 60, 100, 120, 125, 150, 180, 200, 240, 250, 300, 360, 400, 480, 500, 600, 800, 1000, 1200, 2000, 4000]
            var exactStandard: [Int] = []
            for d in standard where Double(d) <= hz * 1.01 {
                let cycles = hz / Double(d)
                let nearest = cycles.rounded()
                // Require an integer number of flicker periods (within 0.02 cycle of exact phase).
                if nearest >= 1.0 && abs(cycles - nearest) <= 0.02 {
                    exactStandard.append(d)
                }
            }
            if exactStandard.count >= 3 {
                // Keep up to 5 well-spaced denominators including the fastest safe one.
                if exactStandard.count <= 5 { return exactStandard }
                var picked: [Int] = []
                let lastIdx = exactStandard.count - 1
                for i in 0..<5 {
                    let idx = Int((Double(i) * Double(lastIdx) / 4.0).rounded())
                    let val = exactStandard[idx]
                    if picked.last != val { picked.append(val) }
                }
                return picked
            }

            // Non-standard PWM: compute direct integer-period divisors D = round(f / k).
            var candidates = Set<Int>(exactStandard)
            let maxK = max(1, Int(floor(hz / 24.0)))
            let ks = [1, 2, 3, 4, 6, 8, 12, 16, 24, 32, 48, 64]
            for k in ks where k <= maxK {
                let d = Int((hz / Double(k)).rounded())
                if d >= 24 && d <= 4000 {
                    let cycles = hz / Double(d)
                    if abs(cycles - Double(k)) <= 0.05 {
                        candidates.insert(d)
                    }
                }
            }
            let sorted = candidates.sorted()
            if !sorted.isEmpty {
                return sorted.count <= 5 ? sorted : Array(sorted.suffix(5))
            }
            let single = Int(hz.rounded())
            if single >= 10 { return [single] }
        }

        switch mainsHz ?? Setup.Light.here {
        case 50: return [25, 50, 100]
        default: return [24, 30, 60, 120]
        }
    }

    // MARK: - DSP Primitives

    private static func sanitizeSamples(_ samples: [Float], maxCount: Int) -> [Float] {
        let slice = samples.count > maxCount ? samples.suffix(maxCount) : samples[...]
        var out: [Float] = []
        out.reserveCapacity(slice.count)
        var lastValid: Float = 0
        var finiteCount = 0
        for v in slice {
            if v.isFinite {
                out.append(v)
                lastValid = v
                finiteCount += 1
            } else {
                out.append(lastValid)
            }
        }
        return finiteCount >= 16 ? out : []
    }

    /// Removes the ordinary least-squares linear trend `a + b * i` from `samples`.
    private static func detrendLinear(_ samples: [Float]) -> [Float] {
        let n = samples.count
        guard n >= 2 else { return samples }
        let mid = 0.5 * Double(n - 1)
        var sumY = 0.0
        var sumXY = 0.0
        var sumXX = 0.0
        for i in 0..<n {
            let x = Double(i) - mid
            let y = Double(samples[i])
            sumY += y
            sumXY += x * y
            sumXX += x * x
        }
        let meanY = sumY / Double(n)
        let slope = sumXX > 0 ? sumXY / sumXX : 0.0
        var out = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let x = Double(i) - mid
            out[i] = Float(Double(samples[i]) - (meanY + slope * x))
        }
        return out
    }

    private static func chooseFFTLength(sampleCount: Int, minLength: Int, maxLength: Int) -> Int {
        let desired = min(maxLength, max(minLength, sampleCount))
        var len = 16
        while len < desired && len < maxLength {
            len <<= 1
        }
        return len
    }

    /// Returns single-sided peak-amplitude spectrum of length `fftLength / 2 + 1` (DC through Nyquist),
    /// scaled so a pure sine `B * sin(2*pi*f*t)` yields amplitude `B` at its bin (and `B` at Nyquist for `B * cos(pi*n)`).
    private static func computeHannAmplitudeSpectrum(_ input: [Float], fftLength: Int) -> [Float]? {
        let n = min(input.count, fftLength)
        guard n >= 4, fftLength >= 16, (fftLength & (fftLength - 1)) == 0 else { return nil }
        let log2n = vDSP_Length(Int(round(log2(Double(fftLength)))))
        guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { return nil }
        defer { vDSP_destroy_fftsetup(setup) }

        var window = [Float](repeating: 0, count: n)
        vDSP_hann_window(&window, vDSP_Length(n), Int32(vDSP_HANN_DENORM))
        var winSum: Float = 0
        vDSP_sve(window, 1, &winSum, vDSP_Length(n))
        guard winSum > 1e-9 else { return nil }

        var padded = [Float](repeating: 0, count: fftLength)
        input.withUnsafeBufferPointer { inPtr in
            window.withUnsafeBufferPointer { winPtr in
                padded.withUnsafeMutableBufferPointer { outPtr in
                    guard let iBase = inPtr.baseAddress,
                          let wBase = winPtr.baseAddress,
                          let oBase = outPtr.baseAddress else { return }
                    vDSP_vmul(iBase, 1, wBase, 1, oBase, 1, vDSP_Length(n))
                }
            }
        }

        let halfN = fftLength / 2
        var real = [Float](repeating: 0, count: halfN)
        var imag = [Float](repeating: 0, count: halfN)
        var amps = [Float](repeating: 0, count: halfN + 1)

        real.withUnsafeMutableBufferPointer { rBuf in
            imag.withUnsafeMutableBufferPointer { iBuf in
                guard let rBase = rBuf.baseAddress, let iBase = iBuf.baseAddress else { return }
                var split = DSPSplitComplex(realp: rBase, imagp: iBase)

                padded.withUnsafeBufferPointer { pBuf in
                    guard let pBase = pBuf.baseAddress else { return }
                    pBase.withMemoryRebound(to: DSPComplex.self, capacity: halfN) { cBase in
                        vDSP_ctoz(cBase, 2, &split, 1, vDSP_Length(halfN))
                    }
                }

                // vDSP_fft_zrip scales the forward real DFT by 2; imagp[0] packs the Nyquist bin.
                vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))

                let dcPacked = rBase[0]
                let nyqPacked = iBase[0]
                rBase[0] = 0
                iBase[0] = 0

                amps.withUnsafeMutableBufferPointer { aBuf in
                    guard let aBase = aBuf.baseAddress else { return }
                    vDSP_zvabs(&split, 1, aBase, 1, vDSP_Length(halfN))
                    // Interior bins: |2 * (0.5 * B * winSum)| / winSum = B.
                    var invWin = 1.0 / winSum
                    vDSP_vsmul(aBase, 1, &invWin, aBase, 1, vDSP_Length(halfN))
                    // DC and Nyquist carry no conjugate-pair halving: |2 * B * winSum| / (2 * winSum) = B.
                    aBase[0] = abs(dcPacked) / (2.0 * winSum)
                    aBase[halfN] = abs(nyqPacked) / (2.0 * winSum)
                }
            }
        }
        return amps
    }

    private static func findPeak(
        amplitudes: [Float],
        df: Double,
        minHz: Double,
        maxHz: Double,
        duration: Double,
        includeNyquist: Bool
    ) -> (hz: Double, amp: Double, bin: Int) {
        let nyquistBin = amplitudes.count - 1
        let lastAllowed = includeNyquist ? nyquistBin : max(1, nyquistBin - 1)
        let loBin = max(1, min(lastAllowed, Int(ceil(minHz / df))))
        let hiBin = max(loBin, min(lastAllowed, Int(floor(maxHz / df))))

        var bestBin = loBin
        var bestVal: Float = -1
        for k in loBin...hiBin {
            let v = amplitudes[k]
            if v.isFinite && v > bestVal {
                bestVal = v
                bestBin = k
            }
        }
        guard bestVal > 0 else { return (Double(bestBin) * df, 0.0, bestBin) }

        // With zero-padding, a tone right at Nyquist (e.g. 120 Hz at 240 fps) overlaps its own
        // conjugate image in bins just below Nyquist, doubling their single-sided amplitude relative
        // to `amplitudes[nyquistBin]`. Compare raw DFT magnitudes (|X[nyq]| vs |X[bestBin]|).
        if includeNyquist && hiBin == nyquistBin && duration > 0 {
            let nyqHz = Double(nyquistBin) * df
            let nyqAmp = Double(amplitudes[nyquistBin])
            if nyqAmp.isFinite,
               (nyqHz - Double(bestBin) * df) < (1.0 / duration),
               2.0 * nyqAmp >= Double(bestVal) {
                return (nyqHz, nyqAmp, nyquistBin)
            }
        }

        // Parabolic peak interpolation for interior bins (skip Nyquist because its scaling differs from neighbors).
        var interpBin = Double(bestBin)
        var interpAmp = Double(bestVal)
        if bestBin > 1 && bestBin < amplitudes.count - 2 {
            let alpha = Double(amplitudes[bestBin - 1])
            let beta = Double(amplitudes[bestBin])
            let gamma = Double(amplitudes[bestBin + 1])
            let denom = alpha - 2.0 * beta + gamma
            if denom < -1e-12 && beta >= alpha && beta >= gamma {
                let delta = max(-0.5, min(0.5, 0.5 * (alpha - gamma) / denom))
                interpBin += delta
                interpAmp = max(beta, beta - 0.25 * (alpha - gamma) * delta)
            }
        }
        return (interpBin * df, interpAmp, bestBin)
    }

    private static func boxcarGain(freqHz: Double, origFS: Double, factor: Int) -> Double {
        guard factor > 1, freqHz > 0, origFS > 0 else { return 1.0 }
        let x = Double.pi * freqHz / origFS
        let denom = Double(factor) * sin(x)
        guard abs(denom) > 1e-12 else { return 1.0 }
        let g = abs(sin(Double(factor) * x) / denom)
        return max(0.25, g)
    }

    /// Exact 4-parameter least-squares fit of `y(t) = c0 + c1*u + a*cos(2*pi*f*t) + b*sin(2*pi*f*t)`
    /// via coarse grid + golden-section refinement around `centerHz`.
    private static func refineSinusoid(
        samples: [Float],
        sampleRateHz: Double,
        centerHz: Double,
        minHz: Double,
        maxHz: Double
    ) -> (hz: Double, amp: Double, dc: Double, r2: Double)? {
        let n = samples.count
        guard n >= 12, sampleRateHz > 0, maxHz > minHz else { return nil }
        let duration = Double(n) / sampleRateHz
        let halfSpan = max(1.5 / duration, centerHz * 0.15)
        let lo = max(minHz, centerHz - halfSpan)
        let hi = min(maxHz, centerHz + halfSpan)
        guard hi > lo else { return nil }

        // Precompute centered/normalized time and linear-only baseline RSS.
        let mid = 0.5 * Double(n - 1)
        let invMid = 1.0 / max(1.0, mid)
        var y = [Double](repeating: 0, count: n)
        var u = [Double](repeating: 0, count: n)
        var sumY = 0.0
        var sumUY = 0.0
        var sumUU = 0.0
        for i in 0..<n {
            let yi = Double(samples[i])
            let ui = (Double(i) - mid) * invMid
            y[i] = yi
            u[i] = ui
            sumY += yi
            sumUY += ui * yi
            sumUU += ui * ui
        }
        let c0Lin = sumY / Double(n)
        let c1Lin = sumUU > 0 ? sumUY / sumUU : 0.0
        var rssLin = 0.0
        for i in 0..<n {
            let r = y[i] - (c0Lin + c1Lin * u[i])
            rssLin += r * r
        }
        guard rssLin > 1e-18 else { return nil }

        let dt = 1.0 / sampleRateHz
        let nd = Double(n)

        func evaluate(_ f: Double) -> (rss: Double, amp: Double, dc: Double)? {
            let w = 2.0 * Double.pi * f * dt
            var sC = 0.0, sS = 0.0
            var sUC = 0.0, sUS = 0.0
            var sCC = 0.0, sSS = 0.0, sCS = 0.0
            var sCY = 0.0, sSY = 0.0
            for i in 0..<n {
                let ang = w * Double(i)
                let c = cos(ang)
                let s = sin(ang)
                let ui = u[i]
                let yi = y[i]
                sC += c; sS += s
                sUC += ui * c; sUS += ui * s
                sCC += c * c; sSS += s * s; sCS += c * s
                sCY += c * yi; sSY += s * yi
            }
            let mat: [Double] = [
                nd,  0.0,   sC,  sS,
                0.0, sumUU, sUC, sUS,
                sC,  sUC,   sCC, sCS,
                sS,  sUS,   sCS, sSS,
            ]
            let rhs: [Double] = [sumY, sumUY, sCY, sSY]
            guard let sol = solve4x4(mat, rhs, minPivot: 1e-7 * nd) else { return nil }
            let dc = sol[0], slope = sol[1], a = sol[2], b = sol[3]
            var rss = 0.0
            for i in 0..<n {
                let ang = w * Double(i)
                let r = y[i] - (dc + slope * u[i] + a * cos(ang) + b * sin(ang))
                rss += r * r
            }
            guard rss.isFinite, dc.isFinite, a.isFinite, b.isFinite else { return nil }
            return (rss, hypot(a, b), dc)
        }

        let steps = 48
        let stepHz = (hi - lo) / Double(steps)
        var bestF = centerHz
        var bestEval: (rss: Double, amp: Double, dc: Double)?
        for k in 0...steps {
            let f = lo + Double(k) * stepHz
            if let ev = evaluate(f), bestEval == nil || ev.rss < bestEval!.rss {
                bestEval = ev
                bestF = f
            }
        }
        guard bestEval != nil else { return nil }

        // Golden-section refinement around the best grid point.
        var a = max(lo, bestF - stepHz)
        var b = min(hi, bestF + stepHz)
        let phi = 0.5 * (5.0.squareRoot() - 1.0) // 0.61803398875
        var c = b - phi * (b - a)
        var d = a + phi * (b - a)
        var fc = evaluate(c)?.rss ?? .infinity
        var fd = evaluate(d)?.rss ?? .infinity
        for _ in 0..<24 {
            if fc < fd {
                b = d
                d = c
                fd = fc
                c = b - phi * (b - a)
                fc = evaluate(c)?.rss ?? .infinity
            } else {
                a = c
                c = d
                fc = fd
                d = a + phi * (b - a)
                fd = evaluate(d)?.rss ?? .infinity
            }
        }
        let fOpt = 0.5 * (a + b)
        if let ev = evaluate(fOpt), ev.rss <= bestEval!.rss {
            bestF = fOpt
            bestEval = ev
        }
        guard let finalEval = bestEval else { return nil }
        let r2 = max(0.0, min(1.0, 1.0 - finalEval.rss / rssLin))
        return (bestF, finalEval.amp, finalEval.dc, r2)
    }

    /// Gaussian elimination with partial pivoting for a 4x4 system (row-major).
    private static func solve4x4(_ aIn: [Double], _ bIn: [Double], minPivot: Double) -> [Double]? {
        var a = aIn
        var b = bIn
        for col in 0..<4 {
            var pivotRow = col
            var maxVal = abs(a[col * 4 + col])
            for row in (col + 1)..<4 {
                let v = abs(a[row * 4 + col])
                if v > maxVal {
                    maxVal = v
                    pivotRow = row
                }
            }
            guard maxVal > minPivot else { return nil }
            if pivotRow != col {
                for k in col..<4 {
                    a.swapAt(col * 4 + k, pivotRow * 4 + k)
                }
                b.swapAt(col, pivotRow)
            }
            let pivot = a[col * 4 + col]
            for row in (col + 1)..<4 {
                let factor = a[row * 4 + col] / pivot
                a[row * 4 + col] = 0
                for k in (col + 1)..<4 {
                    a[row * 4 + k] -= factor * a[col * 4 + k]
                }
                b[row] -= factor * b[col]
            }
        }
        var x = [Double](repeating: 0, count: 4)
        for row in stride(from: 3, through: 0, by: -1) {
            var sum = b[row]
            for k in (row + 1)..<4 {
                sum -= a[row * 4 + k] * x[k]
            }
            let diag = a[row * 4 + row]
            guard abs(diag) > minPivot else { return nil }
            x[row] = sum / diag
        }
        return x
    }

    private static func isSignificantPeak(
        peakAmp: Double,
        amplitudes: [Float],
        df: Double,
        minHz: Double,
        maxHz: Double,
        cycles: Double,
        fitR2: Double
    ) -> Bool {
        guard peakAmp > 0 else { return false }
        if cycles < 4.0 {
            // For very few cycles, the Hann main lobe spans a wide band; check sinusoid fit quality.
            return fitR2 >= 0.30
        }
        let lo = max(1, min(amplitudes.count - 1, Int(ceil(minHz / df))))
        let hi = max(lo, min(amplitudes.count - 1, Int(floor(maxHz / df))))
        let count = hi - lo + 1
        guard count >= 16 else { return true }
        // Subsample evenly up to 256 bins to estimate the median noise floor quickly.
        let strideStep = max(1, count / 256)
        var sample: [Float] = []
        sample.reserveCapacity(256)
        var k = lo
        while k <= hi {
            let v = amplitudes[k]
            if v.isFinite { sample.append(v) }
            k += strideStep
        }
        guard !sample.isEmpty else { return false }
        sample.sort()
        let median = Double(sample[sample.count / 2])
        if median <= 1e-9 { return true }
        return peakAmp / median >= 4.0
    }

    /// Resamples the FFT amplitude spectrum into 72 normalized [0, 1] bins covering 40..400 Hz (5 Hz/bin).
    private static func buildDisplaySpectrum(
        amplitudes: [Float],
        df: Double,
        nyquist: Double,
        globalPeakAmp: Double,
        mean: Double
    ) -> [Float] {
        guard df > 0, amplitudes.count >= 2, nyquist >= spectrumMinHz else { return [] }
        var bins = [Float](repeating: 0, count: spectrumBinCount)
        let binWidth = (spectrumMaxHz - spectrumMinHz) / Double(spectrumBinCount)
        let lastIdx = amplitudes.count - 1

        var maxInBand: Double = 0
        for i in 0..<spectrumBinCount {
            let fLo = spectrumMinHz + Double(i) * binWidth
            let fHi = fLo + binWidth
            guard fLo <= nyquist else { continue }
            let kLo = max(0, min(lastIdx, Int(floor(fLo / df))))
            let kHi = max(kLo, min(lastIdx, Int(ceil(min(fHi, nyquist) / df))))
            var best: Float = 0
            if kHi == kLo {
                best = amplitudes[kLo]
            } else {
                for k in kLo...kHi {
                    let v = amplitudes[k]
                    if v.isFinite && v > best { best = v }
                }
            }
            bins[i] = best
            if Double(best) > maxInBand { maxInBand = Double(best) }
        }

        // Floor the denominator at 2% modulation so flat/quiet scenes don't amplify noise to 1.0,
        // and include globalPeakAmp so out-of-band PWM (e.g. 1 kHz) doesn't inflate 40..400 Hz sidelobes.
        let norm = max(maxInBand, globalPeakAmp, mean * 0.02)
        guard norm > 1e-12 else { return [Float](repeating: 0, count: spectrumBinCount) }
        let inv = Float(1.0 / norm)
        for i in 0..<spectrumBinCount {
            let v = bins[i] * inv
            bins[i] = v.isFinite ? min(1.0, max(0.0, v)) : 0
        }
        return bins
    }

    // MARK: - Classification & Formatting

    private static func classifyMainsHz(_ hz: Double) -> Int? {
        guard let snapped = snapMainsFlickerHz(hz, preferredMains: nil) else { return nil }
        switch snapped {
        case 50, 100, 200, 300: return 50
        case 60, 120, 240, 360: return 60
        default: return nil
        }
    }

    private static func snapMainsFlickerHz(_ hz: Double, preferredMains: Int?) -> Int? {
        let targets50: [(Int, Double)] = [(50, 2.5), (100, 4.0), (200, 7.0), (300, 10.0)]
        let targets60: [(Int, Double)] = [(60, 2.5), (120, 4.5), (240, 8.5), (360, 12.0)]
        let candidates: [(Int, Double)]
        if preferredMains == 50 {
            candidates = targets50 + targets60
        } else if preferredMains == 60 {
            candidates = targets60 + targets50
        } else {
            candidates = targets50 + targets60
        }
        var bestTarget: Int?
        var bestRelErr = Double.infinity
        for (target, tol) in candidates {
            let err = abs(hz - Double(target))
            if err <= tol {
                let rel = err / Double(target)
                if rel < bestRelErr {
                    bestRelErr = rel
                    bestTarget = target
                }
            }
        }
        return bestTarget
    }

    private static func aliasedFrequency(_ freqHz: Double, sampleRateHz: Double) -> Double {
        guard sampleRateHz > 0 else { return 0 }
        return abs(freqHz - sampleRateHz * (freqHz / sampleRateHz).rounded())
    }

    private static func severityLabel(modulationPercent: Double, systemFlickerSignal: Bool) -> String {
        // Tiny epsilon prevents Float32 rounding of an exact 20% sine (e.g. 0.1/0.5) from flipping to severe.
        if modulationPercent > 20.0001 { return "severe" }
        if modulationPercent >= 8.0 { return "moderate" }
        if modulationPercent >= 2.0 { return "low" }
        return systemFlickerSignal ? "low" : "none"
    }

    private static func formatHz(_ hz: Double) -> String {
        hz >= 1000 ? String(format: "%.0f Hz", hz) : String(format: "%.1f Hz", hz)
    }

    private static func makeIdleReading(systemFlickerSignal: Bool, note: String) -> FlickerReading {
        FlickerReading(
            isAnalyzing: true,
            detectedHz: nil,
            mainsHz: nil,
            modulationPercent: 0,
            severity: systemFlickerSignal ? "low" : "none",
            systemFlickerSignal: systemFlickerSignal,
            recommendedShutters: recommendedShutters(forFlickerHz: nil, mainsHz: nil),
            spectrum: [Float](repeating: 0, count: spectrumBinCount),
            note: note
        )
    }

    // MARK: - Fast Pixel-Buffer Row-Mean Extraction

    /// Extracts normalized [0, 1] luma row means, subsampling columns by 8 (and rows when height > 1080).
    /// Supports 8-bit & 10-bit bi-planar YCbCr (video & full range), 32BGRA, and OneComponent8.
    private static func extractRowMeans(from pixelBuffer: CVPixelBuffer) -> [Float]? {
        let fmt = CVPixelBufferGetPixelFormatType(pixelBuffer)
        guard CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else {
            return nil
        }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let colStep = 8

        switch fmt {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
             kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_422YpCbCr8BiPlanarFullRange:
            guard let base = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) else { return nil }
            let width = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
            let height = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
            let bpr = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
            let isVideo = (fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
                           fmt == kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange)
            return extractUInt8Rows(base: base, width: width, height: height, bytesPerRow: bpr, colStep: colStep, videoRange: isVideo)

        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
             kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_422YpCbCr10BiPlanarFullRange:
            guard let base = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) else { return nil }
            let width = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
            let height = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
            let bpr = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
            guard width > 0, height > 0 else { return nil }
            let isVideo = (fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
                           fmt == kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange)
            let rowStep = height > 1080 ? max(1, height / 1080) : 1
            let outRows = (height + rowStep - 1) / rowStep
            let sampleCols = (width + colStep - 1) / colStep
            guard sampleCols > 0 else { return nil }
            let invCount = 1.0 / Float(sampleCols)
            let offset: Float = isVideo ? 64.0 : 0.0
            let invRange: Float = isVideo ? (1.0 / 876.0) : (1.0 / 1023.0)
            var out = [Float](repeating: 0, count: outRows)
            var outIdx = 0
            var y = 0
            while y < height {
                let rowPtr = base.advanced(by: y * bpr).assumingMemoryBound(to: UInt16.self)
                var sum: UInt64 = 0
                var x = 0
                while x < width {
                    // 10-bit luma is stored in the 10 MSBs of each little-endian UInt16.
                    sum &+= UInt64(rowPtr[x] >> 6)
                    x &+= colStep
                }
                let mean10 = Float(sum) * invCount
                out[outIdx] = min(1.0, max(0.0, (mean10 - offset) * invRange))
                outIdx &+= 1
                y &+= rowStep
            }
            return out

        case kCVPixelFormatType_32BGRA:
            guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
            let width = CVPixelBufferGetWidth(pixelBuffer)
            let height = CVPixelBufferGetHeight(pixelBuffer)
            let bpr = CVPixelBufferGetBytesPerRow(pixelBuffer)
            guard width > 0, height > 0 else { return nil }
            let rowStep = height > 1080 ? max(1, height / 1080) : 1
            let outRows = (height + rowStep - 1) / rowStep
            let sampleCols = (width + colStep - 1) / colStep
            guard sampleCols > 0 else { return nil }
            let inv = 1.0 / (Float(sampleCols) * 255.0)
            var out = [Float](repeating: 0, count: outRows)
            var outIdx = 0
            var y = 0
            while y < height {
                let rowPtr = base.advanced(by: y * bpr).assumingMemoryBound(to: UInt8.self)
                var sumB: UInt64 = 0
                var sumG: UInt64 = 0
                var sumR: UInt64 = 0
                var x = 0
                while x < width {
                    let off = x &* 4
                    sumB &+= UInt64(rowPtr[off])
                    sumG &+= UInt64(rowPtr[off &+ 1])
                    sumR &+= UInt64(rowPtr[off &+ 2])
                    x &+= colStep
                }
                let luma = (0.2126 * Float(sumR) + 0.7152 * Float(sumG) + 0.0722 * Float(sumB)) * inv
                out[outIdx] = min(1.0, max(0.0, luma))
                outIdx &+= 1
                y &+= rowStep
            }
            return out

        case kCVPixelFormatType_OneComponent8:
            guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
            let width = CVPixelBufferGetWidth(pixelBuffer)
            let height = CVPixelBufferGetHeight(pixelBuffer)
            let bpr = CVPixelBufferGetBytesPerRow(pixelBuffer)
            return extractUInt8Rows(base: base, width: width, height: height, bytesPerRow: bpr, colStep: colStep, videoRange: false)

        default:
            return nil
        }
    }

    private static func extractUInt8Rows(
        base: UnsafeMutableRawPointer,
        width: Int,
        height: Int,
        bytesPerRow: Int,
        colStep: Int,
        videoRange: Bool
    ) -> [Float]? {
        guard width > 0, height > 0 else { return nil }
        let rowStep = height > 1080 ? max(1, height / 1080) : 1
        let outRows = (height + rowStep - 1) / rowStep
        let sampleCols = (width + colStep - 1) / colStep
        guard sampleCols > 0 else { return nil }
        let invCount = 1.0 / Float(sampleCols)
        let offset: Float = videoRange ? 16.0 : 0.0
        let invRange: Float = videoRange ? (1.0 / 219.0) : (1.0 / 255.0)
        var out = [Float](repeating: 0, count: outRows)
        var outIdx = 0
        var y = 0
        while y < height {
            let rowPtr = base.advanced(by: y * bytesPerRow).assumingMemoryBound(to: UInt8.self)
            var sum: UInt64 = 0
            var x = 0
            while x < width {
                sum &+= UInt64(rowPtr[x])
                x &+= colStep
            }
            let mean8 = Float(sum) * invCount
            out[outIdx] = min(1.0, max(0.0, (mean8 - offset) * invRange))
            outIdx &+= 1
            y &+= rowStep
        }
        return out
    }
}
