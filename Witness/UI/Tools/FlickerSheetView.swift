import SwiftUI

/// One sentence about the lights, then the shutter speeds that hide them.
struct FlickerSheetView: View {
    let store: WitnessStore
    let onClose: () -> Void

    @State private var isRunning = true
    @State private var showsDetails = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var flicker: FlickerReading { store.flicker }
    private var severity: FlickerSeverity { FlickerSeverity(raw: flicker.severity) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Label {
                        Text(sentence).fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: symbol.name)
                            .foregroundStyle(symbol.color)
                            .contentTransition(.symbolEffect(.replace))
                    }
                    .font(.headline)
                    .padding(.vertical, 6)
                    .accessibilityIdentifier("flicker.result")
                }

                Section("Safe shutter speeds") {
                    ForEach(safeShutters, id: \.self) { shutterRow($0) }
                }

                Section {
                    Picker("Local Power", selection: mainsBinding) {
                        Text("Off").tag(0)
                        Text("50 Hz").tag(50)
                        Text("60 Hz").tag(60)
                    }
                    .tint(.secondary)
                    .accessibilityIdentifier("flicker.mains")
                } footer: {
                    Text("Automatic exposure avoids flicker at this frequency.")
                }

                Section {
                    DisclosureGroup("Details", isExpanded: $showsDetails) {
                        FlickerSpectrumCanvas(
                            spectrum: flicker.spectrum,
                            detectedHz: flicker.detectedHz,
                            severity: severity,
                            prefer50Hz: prefersFiftyHz,
                            isPaused: !isRunning,
                            placeholder: placeholder,
                            height: 168
                        )
                        .padding(.vertical, 4)
                        LabeledContent("Light flickers at", value: detectedText ?? "—")
                            .accessibilityIdentifier("flicker.readout.detected")
                        LabeledContent("Strength", value: strengthText)
                            .accessibilityIdentifier("flicker.readout.modulation")
                        LabeledContent("Shutter now", value: store.reading.shutterLabel)
                            .accessibilityIdentifier("flicker.current_shutter")
                    }
                }
            }
            .monospacedDigit()
            .witnessSheetForm()
            .navigationTitle("Flicker Check")
            .navigationBarTitleDisplayMode(.inline)
            .containerBackground(.clear, for: .navigation)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(isRunning ? "Pause" : "Resume", systemImage: isRunning ? "pause" : "play", action: toggle)
                        .accessibilityIdentifier("flicker.toggle")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Close", systemImage: "xmark", action: onClose)
                        .accessibilityIdentifier("flicker.close")
                }
            }
        }
        .tint(WT.ink)
        .animation(WT.motion(WT.quick, reduce: reduceMotion), value: severity)
        .accessibilityIdentifier("flicker.sheet")
        .onAppear {
            isRunning = true
            store.backend?.setFlickerAnalysisActive(true)
        }
        .onDisappear {
            isRunning = false
            store.backend?.setFlickerAnalysisActive(false)
        }
        .onChange(of: flicker.isAnalyzing) { _, analyzing in isRunning = analyzing }
    }

    // MARK: - Result

    private var hasReading: Bool { !flicker.spectrum.isEmpty || flicker.detectedHz != nil }

    private var sentence: String {
        guard isRunning else { return "Paused" }
        guard hasReading || flicker.systemFlickerSignal else { return placeholder }
        let rate = detectedText.map { " at \($0)" } ?? ""
        switch severity {
        case .severe: return "Strong flicker\(rate). Use a safe shutter, or turn this light off."
        case .moderate: return "Flicker\(rate). Use a safe shutter below."
        case .low: return "Slight flicker\(rate). A safe shutter hides it."
        case .none:
            return flicker.systemFlickerSignal ? "This light flickers. Use a safe shutter below." : "No flicker from this light."
        }
    }

    private var symbol: (name: String, color: Color) {
        guard isRunning else { return ("pause.circle", .secondary) }
        guard hasReading || flicker.systemFlickerSignal else { return ("lightbulb", .secondary) }
        switch severity {
        case .severe: return ("exclamationmark.triangle.fill", WT.tally)
        case .moderate: return ("exclamationmark.triangle.fill", WT.warn)
        case .low: return ("exclamationmark.circle", WT.warn)
        case .none:
            return flicker.systemFlickerSignal
                ? ("exclamationmark.triangle.fill", WT.warn) : ("checkmark.circle.fill", WT.ok)
        }
    }

    private var placeholder: String {
        let note = flicker.note.trimmingCharacters(in: .whitespacesAndNewlines)
        return note.isEmpty ? "Point at a light or a lit wall." : note
    }

    private var detectedText: String? {
        guard let hz = flicker.detectedHz, hz.isFinite, hz > 0 else { return nil }
        return "\(Int(hz.rounded())) Hz"
    }

    private var strengthText: String {
        guard hasReading, flicker.modulationPercent.isFinite else { return "—" }
        return String(format: "%.1f%%", max(0, flicker.modulationPercent))
    }

    // MARK: - Shutters

    private func shutterRow(_ denominator: Int) -> some View {
        let isActive = isShutterActive(denominator)
        return Button {
            store.backend?.applyFlickerShutter(denominator: denominator, mainsHz: flicker.mainsHz)
            WT.hapticNotify(.success)
        } label: {
            HStack {
                Text("1/\(denominator)")
                Text(angleText(denominator)).foregroundStyle(.secondary)
                Spacer()
                if isActive { Image(systemName: "checkmark").fontWeight(.semibold) }
            }
            .contentShape(Rectangle())
        }
        .foregroundStyle(.primary)
        .accessibilityLabel("Use shutter 1 over \(denominator)")
        .accessibilityAddTraits(isActive ? .isSelected : [])
        .accessibilityIdentifier("flicker.apply.\(denominator)")
    }

    /// Speeds slower than the frame rate cannot be used, so they are left out.
    private var safeShutters: [Int] {
        var seen = Set<Int>()
        let measured = flicker.recommendedShutters.filter { $0 > 0 && seen.insert($0).inserted }
        let isUntouched = !hasReading && flicker.mainsHz == nil
        let options = measured.isEmpty || isUntouched ? (prefersFiftyHz ? [25, 50, 100] : [30, 60, 120]) : measured
        let usable = options.filter { Double($0) + 0.5 >= fps }
        return usable.isEmpty ? [prefersFiftyHz ? 100 : 120] : usable
    }

    private var prefersFiftyHz: Bool {
        if let mains = flicker.mainsHz { return mains == 50 }
        if let hz = flicker.detectedHz, hz.isFinite {
            if [50.0, 100, 200].contains(where: { abs(hz - $0) < 5 }) { return true }
            if [60.0, 120, 240].contains(where: { abs(hz - $0) < 5 }) { return false }
        }
        return store.setup.light.mains == 50
    }

    private var fps: Double {
        for rate in [store.activeCamera.fps, store.reading.fps] where rate.isFinite && rate > 0 { return rate }
        return 30
    }

    private func angleText(_ denominator: Int) -> String {
        let angle = min(360, 360 * fps / Double(denominator))
        return "\(angle.formatted(.number.precision(.fractionLength(0...1))))°"
    }

    private func isShutterActive(_ denominator: Int) -> Bool {
        let light = store.setup.light
        guard light.speed > 0 || light.way == .hand || light.degrees > 0 else { return false }
        let seconds = light.speed > 0 ? 1 / light.speed : light.seconds(fps)
        guard seconds.isFinite, seconds > 0 else { return false }
        return abs(1 / seconds - Double(denominator)) / Double(denominator) < 0.02
    }

    private var mainsBinding: Binding<Int> {
        Binding(
            get: { [50, 60].contains(store.setup.light.mains) ? store.setup.light.mains : 0 },
            set: { hz in store.updateSetup { $0.light.mains = hz } }
        )
    }

    private func toggle() {
        isRunning.toggle()
        store.backend?.setFlickerAnalysisActive(isRunning)
        WT.hapticSelect()
    }
}

// MARK: - Severity Mapping

private enum FlickerSeverity: Equatable, Sendable {
    case none
    case low
    case moderate
    case severe

    init(raw: String) {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "low": self = .low
        case "moderate", "medium": self = .moderate
        case "severe", "high": self = .severe
        default: self = .none
        }
    }

    var label: String {
        switch self {
        case .none: "None"
        case .low: "Low"
        case .moderate: "Moderate"
        case .severe: "Severe"
        }
    }

}

// MARK: - 40–400 Hz FFT Spectrum Canvas

private struct FlickerSpectrumCanvas: View {
    let spectrum: [Float]
    let detectedHz: Double?
    let severity: FlickerSeverity
    let prefer50Hz: Bool
    let isPaused: Bool
    let placeholder: String
    let height: CGFloat

    var body: some View {
        ZStack {
            Canvas { context, size in
                FlickerSpectrumRenderer.draw(
                    context: &context,
                    size: size,
                    spectrum: spectrum,
                    detectedHz: detectedHz,
                    severity: severity,
                    prefer50Hz: prefer50Hz,
                    isPaused: isPaused
                )
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Flicker frequency spectrum, 40 to 400 hertz")
            .accessibilityValue(accessibilitySummary)
            .accessibilityIdentifier("flicker.spectrum")

            if spectrum.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "waveform")
                        .font(.system(size: 18, weight: .regular))
                        .foregroundStyle(WT.inkTertiary)
                        .accessibilityHidden(true)
                    Text(placeholder)
                        .font(.system(size: 13).monospacedDigit())
                        .foregroundStyle(WT.inkSecondary)
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 20)
                .allowsHitTesting(false)
                .accessibilityIdentifier("flicker.spectrum_empty")
            }
        }
        .frame(height: height)
        .background(WT.base, in: RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous)
                .strokeBorder(WT.hairlineSoft, lineWidth: WT.hairlineWidth)
        }
    }

    private var accessibilitySummary: String {
        guard !spectrum.isEmpty else { return placeholder }
        var parts: [String] = []
        if let hz = detectedHz, hz.isFinite, hz > 0 {
            parts.append(String(format: "Peak at %.1f hertz", hz))
        } else {
            parts.append("No dominant peak")
        }
        parts.append("Severity \(severity.label.lowercased())")
        if isPaused {
            parts.append("Paused")
        }
        return parts.joined(separator: ", ")
    }
}

private enum FlickerSpectrumRenderer {
    private static let minHz: Double = 40
    private static let maxHz: Double = 400
    private static let gridFrequencies: [Int] = [50, 60, 100, 120, 200, 240, 400]

    static func draw(
        context: inout GraphicsContext,
        size: CGSize,
        spectrum: [Float],
        detectedHz: Double?,
        severity: FlickerSeverity,
        prefer50Hz: Bool,
        isPaused: Bool
    ) {
        let leftPad: CGFloat = 12
        let rightPad: CGFloat = 14
        let topPad: CGFloat = 26
        let bottomPad: CGFloat = 24
        let plotW = size.width - leftPad - rightPad
        let plotH = size.height - topPad - bottomPad
        guard plotW > 8, plotH > 8 else { return }

        let plotRect = CGRect(x: leftPad, y: topPad, width: plotW, height: plotH)
        let xForHz: (Double) -> CGFloat = { hz in
            let t = (hz - minHz) / (maxHz - minHz)
            return plotRect.minX + CGFloat(min(max(t, 0), 1)) * plotRect.width
        }

        let primaryFreqs: [Int] = prefer50Hz ? [50, 100, 200, 400] : [60, 120, 240, 400]
        let secondaryFreqs: [Int] = prefer50Hz ? [60, 120, 240] : [50, 100, 200]
        let highlightColor: Color = severity == .severe ? WT.tally : WT.warn

        // Horizontal reference lines (100% and 50%)
        var topLine = Path()
        topLine.move(to: CGPoint(x: plotRect.minX, y: plotRect.minY))
        topLine.addLine(to: CGPoint(x: plotRect.maxX, y: plotRect.minY))
        context.stroke(topLine, with: .color(Color.white.opacity(0.055)), lineWidth: 0.5)

        var midLine = Path()
        midLine.move(to: CGPoint(x: plotRect.minX, y: plotRect.midY))
        midLine.addLine(to: CGPoint(x: plotRect.maxX, y: plotRect.midY))
        context.stroke(
            midLine,
            with: .color(Color.white.opacity(0.06)),
            style: StrokeStyle(lineWidth: 0.5, dash: [2, 3])
        )

        // Vertical frequency gridlines across 40...400 Hz
        for freq in gridFrequencies {
            let x = xForHz(Double(freq))
            let isPrimary = primaryFreqs.contains(freq)
            var vLine = Path()
            vLine.move(to: CGPoint(x: x, y: plotRect.minY))
            vLine.addLine(to: CGPoint(x: x, y: plotRect.maxY))
            if isPrimary {
                context.stroke(vLine, with: .color(Color.white.opacity(0.085)), lineWidth: 0.5)
            } else {
                context.stroke(
                    vLine,
                    with: .color(Color.white.opacity(0.05)),
                    style: StrokeStyle(lineWidth: 0.5, dash: [2, 3])
                )
            }
        }

        let validPeakHz: Double? = {
            guard let hz = detectedHz, hz.isFinite, hz >= minHz - 0.5, hz <= maxHz + 0.5 else {
                return nil
            }
            return hz
        }()

        // FFT magnitude bars
        if !spectrum.isEmpty {
            let count = spectrum.count
            let slotW = plotRect.width / CGFloat(count)
            let gap: CGFloat
            if slotW >= 4.0 {
                gap = 1.25
            } else if slotW >= 2.2 {
                gap = 0.75
            } else if slotW >= 1.2 {
                gap = 0.35
            } else {
                gap = 0
            }
            let barW = gap > 0 ? max(0.75, slotW - gap) : slotW
            let barInset = (slotW - barW) * 0.5
            let binSpanHz = (maxHz - minHz) / Double(count)
            let coreBandHz = max(3.5, binSpanHz * 0.75)
            let shoulderBandHz = max(7.5, binSpanHz * 1.75)
            let alphaScale: Double = isPaused ? 0.72 : 1.0

            for index in 0..<count {
                let raw = spectrum[index]
                guard raw.isFinite else { continue }
                let value = min(max(CGFloat(raw), 0), 1)
                guard value > 0.003 else { continue }

                let barH = max(1.2, value * plotRect.height)
                let x = plotRect.minX + CGFloat(index) * slotW + barInset
                let barRect = CGRect(x: x, y: plotRect.maxY - barH, width: barW, height: barH)
                let binHz = minHz + (Double(index) + 0.5) * binSpanHz

                let fillColor: Color
                if let peakHz = validPeakHz {
                    let dist = abs(binHz - peakHz)
                    if dist <= coreBandHz {
                        fillColor = highlightColor.opacity(0.96 * alphaScale)
                    } else if dist <= shoulderBandHz {
                        let t = 1.0 - (dist - coreBandHz) / max(0.001, shoulderBandHz - coreBandHz)
                        fillColor = highlightColor.opacity((0.45 + 0.40 * t) * alphaScale)
                    } else {
                        fillColor = WT.ink.opacity((0.30 + 0.40 * Double(value)) * alphaScale)
                    }
                } else {
                    fillColor = WT.ink.opacity((0.30 + 0.40 * Double(value)) * alphaScale)
                }

                let barPath: Path
                if barW >= 2.5 && barH >= 3.0 {
                    let r = min(1.5, barW * 0.35)
                    barPath = Path(
                        roundedRect: barRect,
                        cornerRadii: RectangleCornerRadii(
                            topLeading: r,
                            bottomLeading: 0,
                            bottomTrailing: 0,
                            topTrailing: r
                        ),
                        style: .continuous
                    )
                } else {
                    barPath = Path(barRect)
                }
                context.fill(barPath, with: .color(fillColor))
            }
        }

        // Baseline and frequency ticks
        var baseline = Path()
        baseline.move(to: CGPoint(x: plotRect.minX, y: plotRect.maxY))
        baseline.addLine(to: CGPoint(x: plotRect.maxX, y: plotRect.maxY))
        context.stroke(baseline, with: .color(WT.hairlineStrong), lineWidth: 0.75)

        var originTick = Path()
        originTick.move(to: CGPoint(x: plotRect.minX, y: plotRect.maxY))
        originTick.addLine(to: CGPoint(x: plotRect.minX, y: plotRect.maxY + 2.5))
        context.stroke(originTick, with: .color(WT.inkTertiary.opacity(0.4)), lineWidth: 0.75)

        for freq in gridFrequencies {
            let x = xForHz(Double(freq))
            let isPrimary = primaryFreqs.contains(freq)
            var tick = Path()
            tick.move(to: CGPoint(x: x, y: plotRect.maxY))
            tick.addLine(to: CGPoint(x: x, y: plotRect.maxY + (isPrimary ? 4.5 : 3.0)))
            context.stroke(
                tick,
                with: .color(WT.inkTertiary.opacity(isPrimary ? 0.85 : 0.55)),
                lineWidth: 0.75
            )
        }

        // Non-overlapping tabular frequency labels (primary first, secondary only when spaced cleanly)
        let orderedLabels: [(Int, Bool)] = primaryFreqs.map { ($0, true) } + secondaryFreqs.map { ($0, false) }
        var placedRects: [CGRect] = []
        let labelY = plotRect.maxY + 6.5
        let edgeMargin: CGFloat = 6

        for (freq, isPrimary) in orderedLabels {
            let x = xForHz(Double(freq))
            let text = freq == 400 ? "400 Hz" : "\(freq)"
            var resolved = context.resolve(Text(text).font(WT.mono(9.5, weight: .medium)))
            resolved.shading = .color(isPrimary ? WT.inkTertiary : WT.inkTertiary.opacity(0.75))
            let measured = resolved.measure(in: CGSize(width: 200, height: 24))
            let idealX = freq == 400 ? (x - measured.width + 2) : (x - measured.width * 0.5)
            let clampedX = min(max(idealX, edgeMargin), max(edgeMargin, size.width - edgeMargin - measured.width))
            let rect = CGRect(x: clampedX, y: labelY, width: measured.width, height: measured.height)
            let clearance: CGFloat = isPrimary ? 3.0 : 6.0
            let padded = rect.insetBy(dx: -clearance, dy: 0)
            if placedRects.contains(where: { $0.intersects(padded) }) {
                continue
            }
            placedRects.append(rect)
            context.draw(resolved, at: rect.origin, anchor: .topLeading)
        }

        // Peak marker line and Hz tag
        if !spectrum.isEmpty, let peakHz = validPeakHz {
            let px = xForHz(peakHz)
            let alphaScale: Double = isPaused ? 0.78 : 1.0
            let tagText = String(format: "%.1f Hz", peakHz)
            var resolvedTag = context.resolve(Text(tagText).font(WT.mono(10, weight: .semibold)))
            resolvedTag.shading = .color(highlightColor.opacity(alphaScale))
            let textSize = resolvedTag.measure(in: CGSize(width: 140, height: 24))
            let tagW = textSize.width + 10
            let tagH: CGFloat = 17
            let tagY: CGFloat = 4.5
            let tagX = min(max(px - tagW * 0.5, 6), max(6, size.width - 6 - tagW))
            let tagRect = CGRect(x: tagX, y: tagY, width: tagW, height: tagH)

            var markerLine = Path()
            markerLine.move(to: CGPoint(x: px, y: tagRect.maxY))
            markerLine.addLine(to: CGPoint(x: px, y: plotRect.maxY))
            context.stroke(
                markerLine,
                with: .color(highlightColor.opacity(0.88 * alphaScale)),
                lineWidth: 1.0
            )

            let tagPath = Path(roundedRect: tagRect, cornerRadius: 4.5, style: .continuous)
            context.fill(tagPath, with: .color(WT.base))
            context.fill(tagPath, with: .color(highlightColor.opacity(0.14 * alphaScale)))
            context.stroke(
                tagPath,
                with: .color(highlightColor.opacity(0.72 * alphaScale)),
                lineWidth: 0.75
            )
            context.draw(
                resolvedTag,
                at: CGPoint(x: tagRect.midX, y: tagRect.midY),
                anchor: .center
            )
        }
    }
}
