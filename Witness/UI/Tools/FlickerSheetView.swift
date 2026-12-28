import SwiftUI
import UIKit

struct FlickerSheetView: View {
    let store: WitnessStore
    let onClose: () -> Void

    @State private var requestedActive = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var flicker: FlickerReading { store.flicker }

    var body: some View {
        VStack(spacing: 0) {
            WitnessSheetHeader(
                title: "Flicker Detector",
                subtitle: "40–400 Hz light analysis",
                onClose: onClose,
                closeID: "flicker.close"
            ) {
                toggleButton
            }

            GeometryReader { geo in
                let contentWidth = max(0, geo.size.width - 32)
                let isWide = geo.size.width >= 640 && geo.size.width > geo.size.height

                ScrollView(.vertical) {
                    Group {
                        if isWide {
                            wideContent(contentWidth: contentWidth)
                        } else {
                            compactContent(contentWidth: contentWidth)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
                    .padding(.bottom, 20)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollIndicators(.hidden)
                .scrollBounceBehavior(.basedOnSize, axes: .vertical)
                .scrollEdgeEffectStyle(.soft, for: .vertical)
            }
        }
        .background(WT.sheet.ignoresSafeArea())
        .presentationBackground(WT.sheet)
        .tint(WT.ink)
        .preferredColorScheme(.dark)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("flicker.sheet")
        .onAppear {
            requestedActive = true
            store.backend?.setFlickerAnalysisActive(true)
        }
        .onDisappear {
            requestedActive = false
            store.backend?.setFlickerAnalysisActive(false)
        }
        .onChange(of: store.flicker.isAnalyzing) { _, isAnalyzing in
            if requestedActive != isAnalyzing {
                withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
                    requestedActive = isAnalyzing
                }
            }
        }
    }

    // MARK: - Layouts

    private func compactContent(contentWidth: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                heroReadout(availableWidth: contentWidth)
                systemSignalRow
            }

            spectrumSection(height: 168)

            shutterSection(columnWidth: contentWidth)

            if shouldShowInlineNote {
                noteCaption
            }
        }
    }

    private func wideContent(contentWidth: CGFloat) -> some View {
        let gap: CGFloat = 14
        let rightWidth = min(340, max(300, (contentWidth - gap) * 0.45))

        return VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 7) {
                heroReadout(availableWidth: contentWidth)
                systemSignalRow
            }

            HStack(alignment: .top, spacing: gap) {
                spectrumSection(height: 168)
                    .frame(maxWidth: .infinity)

                VStack(alignment: .leading, spacing: 12) {
                    shutterSection(columnWidth: rightWidth)
                    if shouldShowInlineNote {
                        noteCaption
                    }
                }
                .frame(width: rightWidth)
            }
        }
    }

    // MARK: - Header Control

    private var toggleButton: some View {
        Button {
            toggleAnalysis()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: requestedActive ? "pause.fill" : "play.fill")
                    .font(.system(size: 10, weight: .semibold))
                Text(requestedActive ? "Pause" : "Resume")
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(requestedActive ? WT.ink : WT.base)
            .padding(.horizontal, 11)
            .frame(height: 32)
            .background(requestedActive ? WT.row : WT.ink, in: .capsule)
            .overlay {
                Capsule()
                    .strokeBorder(
                        requestedActive ? WT.hairlineSoft : Color.clear,
                        lineWidth: WT.hairlineWidth
                    )
            }
            .frame(minWidth: WT.hitMin, minHeight: WT.hitMin)
            .contentShape(Rectangle())
        }
        .buttonStyle(WitnessPressStyle())
        .accessibilityLabel(requestedActive ? "Pause flicker analysis" : "Resume flicker analysis")
        .accessibilityValue(requestedActive ? "Running" : "Paused")
        .accessibilityIdentifier("flicker.toggle")
    }

    // MARK: - Hero Readout & System Signal

    private func heroReadout(availableWidth: CGFloat) -> some View {
        let severity = FlickerSeverity(raw: flicker.severity)
        let detected = detectedText
        let mains = mainsText
        let modulation = modulationText

        return Group {
            if availableWidth == 0 || availableWidth >= 330 {
                FlickerMetricRowLayout(weights: [1.14, 0.78, 0.96, 1.12]) {
                    metricCell(
                        title: "Detected",
                        value: detected,
                        isPlaceholder: detected == "—",
                        accessibilityLabel: "Detected frequency",
                        accessibilityID: "flicker.readout.detected"
                    )
                    .padding(.leading, 14)
                    .padding(.trailing, 8)
                    .overlay(alignment: .trailing) { verticalMetricDivider }

                    metricCell(
                        title: "Mains",
                        value: mains,
                        isPlaceholder: mains == "—",
                        accessibilityLabel: "Mains frequency",
                        accessibilityID: "flicker.readout.mains"
                    )
                    .padding(.horizontal, 10)
                    .overlay(alignment: .trailing) { verticalMetricDivider }

                    metricCell(
                        title: "Modulation",
                        value: modulation,
                        isPlaceholder: modulation == "—",
                        accessibilityLabel: "Modulation",
                        accessibilityID: "flicker.readout.modulation"
                    )
                    .padding(.horizontal, 10)
                    .overlay(alignment: .trailing) { verticalMetricDivider }

                    severityCell(severity)
                        .padding(.leading, 10)
                        .padding(.trailing, 12)
                }
            } else {
                VStack(spacing: 0) {
                    HStack(spacing: 0) {
                        metricCell(
                            title: "Detected",
                            value: detected,
                            isPlaceholder: detected == "—",
                            accessibilityLabel: "Detected frequency",
                            accessibilityID: "flicker.readout.detected"
                        )
                        .padding(.horizontal, 14)
                        .overlay(alignment: .trailing) { verticalMetricDivider }

                        metricCell(
                            title: "Mains",
                            value: mains,
                            isPlaceholder: mains == "—",
                            accessibilityLabel: "Mains frequency",
                            accessibilityID: "flicker.readout.mains"
                        )
                        .padding(.horizontal, 14)
                    }
                    WitnessDivider(leading: 0)
                    HStack(spacing: 0) {
                        metricCell(
                            title: "Modulation",
                            value: modulation,
                            isPlaceholder: modulation == "—",
                            accessibilityLabel: "Modulation",
                            accessibilityID: "flicker.readout.modulation"
                        )
                        .padding(.horizontal, 14)
                        .overlay(alignment: .trailing) { verticalMetricDivider }

                        severityCell(severity)
                            .padding(.horizontal, 14)
                    }
                }
            }
        }
        .background(WT.row, in: RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous)
                .strokeBorder(WT.hairlineSoft, lineWidth: WT.hairlineWidth)
        }
    }

    private func metricCell(
        title: String,
        value: String,
        isPlaceholder: Bool,
        accessibilityLabel: String,
        accessibilityID: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(WT.inkSecondary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
            Text(value)
                .font(.system(size: 16, weight: .semibold).monospacedDigit())
                .foregroundStyle(isPlaceholder ? WT.inkTertiary : WT.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.78)
                .frame(height: 21, alignment: .leading)
        }
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(isPlaceholder ? "Unavailable" : value)
        .accessibilityIdentifier(accessibilityID)
    }

    private func severityCell(_ severity: FlickerSeverity) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Severity")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(WT.inkSecondary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
            HStack(spacing: 5) {
                Circle()
                    .fill(severity.dotColor)
                    .frame(width: 6.5, height: 6.5)
                Text(severity.label)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(severity.textColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.78)
            }
            .frame(height: 21, alignment: .leading)
        }
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Severity")
        .accessibilityValue(severity.label)
        .accessibilityIdentifier("flicker.readout.severity")
    }

    private var verticalMetricDivider: some View {
        Rectangle()
            .fill(WT.hairlineSoft)
            .frame(width: WT.hairlineWidth)
            .padding(.vertical, 12)
    }

    private var systemSignalRow: some View {
        let detected = flicker.systemFlickerSignal
        let text = detected
            ? "iOS exposure flicker signal: Detected"
            : "System flicker signal: Clear"

        return HStack(spacing: 7) {
            Circle()
                .fill(detected ? WT.warn : WT.inkTertiary)
                .frame(width: 6, height: 6)
            Text(text)
                .font(.system(size: 12.5, weight: detected ? .medium : .regular))
                .foregroundStyle(detected ? WT.warn : WT.inkSecondary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
        .accessibilityIdentifier("flicker.system_signal")
    }

    // MARK: - Spectrum

    private func spectrumSection(height: CGFloat) -> some View {
        let status = analysisStatus

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("Spectrum")
                    .font(WT.sectionFont())
                    .foregroundStyle(WT.inkSecondary)
                Spacer(minLength: 8)
                HStack(spacing: 5) {
                    Circle()
                        .fill(status.color)
                        .frame(width: 6, height: 6)
                    Text(status.label)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(requestedActive && status.color == WT.ok ? WT.inkSecondary : WT.inkTertiary)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Analyzer status: \(status.label)")
                .accessibilityIdentifier("flicker.status")
            }
            .padding(.horizontal, 4)

            FlickerSpectrumCanvas(
                spectrum: flicker.spectrum,
                detectedHz: flicker.detectedHz,
                severity: FlickerSeverity(raw: flicker.severity),
                prefer50Hz: prefer50HzAxis,
                isPaused: !requestedActive,
                placeholder: placeholderText,
                height: height
            )
        }
    }

    // MARK: - Safe Shutter Speeds & Mains Lock

    private func shutterSection(columnWidth: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            WitnessSection(title: "Safe Shutter Speeds") {
                VStack(spacing: 0) {
                    shutterGrid
                    WitnessDivider(leading: 0)
                    mainsLockRow(stacked: columnWidth > 0 && columnWidth < 316)
                }
                .clipShape(RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous))
            }

            Text(shutterFooterText)
                .font(.system(size: 12).monospacedDigit())
                .foregroundStyle(WT.inkTertiary)
                .padding(.horizontal, 4)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("flicker.current_shutter")
        }
    }

    private var shutterGrid: some View {
        let rows = shutterRows
        return VStack(spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.offset) { rowIndex, row in
                if rowIndex > 0 {
                    WitnessDivider(leading: 0)
                }
                HStack(spacing: 0) {
                    ForEach(Array(row.enumerated()), id: \.element) { colIndex, denominator in
                        let active = isShutterActive(denominator)
                        let previousActive = colIndex > 0 && isShutterActive(row[colIndex - 1])
                        shutterButton(denominator: denominator, isActive: active)
                            .overlay(alignment: .leading) {
                                if colIndex > 0 && !active && !previousActive {
                                    Rectangle()
                                        .fill(WT.hairlineSoft)
                                        .frame(width: WT.hairlineWidth)
                                }
                            }
                    }
                }
            }
        }
    }

    private func shutterButton(denominator: Int, isActive: Bool) -> some View {
        let angle = shutterAngleText(for: denominator)

        return Button {
            applyShutter(denominator)
        } label: {
            VStack(spacing: 2) {
                HStack(spacing: 5) {
                    if isActive {
                        Image(systemName: "checkmark")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(WT.base)
                    }
                    Text("1/\(denominator)")
                        .font(.system(size: 16, weight: .semibold).monospacedDigit())
                        .foregroundStyle(isActive ? WT.base : WT.ink)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                Text(angle.text)
                    .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(
                        isActive
                            ? WT.base.opacity(0.68)
                            : (angle.isOverFrame ? WT.caution : WT.inkTertiary)
                    )
                    .lineLimit(1)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 54)
            .background(isActive ? WT.ink : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(WitnessPressStyle(pressedScale: 0.97))
        .accessibilityLabel("Apply shutter speed 1 over \(denominator)")
        .accessibilityValue(shutterAccessibilityValue(isActive: isActive, angle: angle))
        .accessibilityAddTraits(isActive ? .isSelected : [])
        .accessibilityIdentifier("flicker.apply.\(denominator)")
    }

    @ViewBuilder
    private func mainsLockRow(stacked: Bool) -> some View {
        let selector = WitnessSegmentedBar(
            items: [0, 50, 60],
            selection: mainsBinding,
            label: { $0 == 0 ? "Off" : "\($0) Hz" },
            idPrefix: "flicker.mains",
            compact: true
        )

        if stacked {
            VStack(alignment: .leading, spacing: 8) {
                Text("Mains Lock")
                    .font(.system(size: 15))
                    .foregroundStyle(WT.ink)
                selector
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        } else {
            HStack(spacing: 0) {
                Text("Mains Lock")
                    .font(.system(size: 15))
                    .foregroundStyle(WT.ink)
                    .lineLimit(1)
                Spacer(minLength: 10)
                selector
                    .frame(width: 192)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(minHeight: 54)
        }
    }

    private var noteCaption: some View {
        Text(trimmedNote)
            .font(.system(size: 12.5).monospacedDigit())
            .foregroundStyle(WT.inkSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 4)
            .accessibilityIdentifier("flicker.note")
    }

    // MARK: - Actions

    @MainActor
    private func toggleAnalysis() {
        let next = !requestedActive
        withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
            requestedActive = next
        }
        store.backend?.setFlickerAnalysisActive(next)
        WT.hapticSelect()
    }

    @MainActor
    private func applyShutter(_ denominator: Int) {
        guard let backend = store.backend else { return }
        let isOverFrame = shutterAngleText(for: denominator).isOverFrame
        let fps = effectiveFPS
        withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
            backend.applyFlickerShutter(denominator: denominator, mainsHz: store.flicker.mainsHz)
        }
        if isOverFrame, fps > 0 {
            let clampedDenom = max(1, Int(fps.rounded()))
            WT.hapticNotify(.warning)
            store.showToast("Shutter 1/\(denominator) clamped to 1/\(clampedDenom) s at \(clampedDenom) fps")
        } else {
            WT.hapticNotify(.success)
        }
    }

    // MARK: - Derived State

    private var detectedText: String {
        guard let hz = flicker.detectedHz, hz.isFinite, hz > 0 else { return "—" }
        return String(format: "%.1f Hz", hz)
    }

    private var mainsText: String {
        guard let hz = flicker.mainsHz, hz > 0 else { return "—" }
        return "\(hz) Hz"
    }

    private var modulationText: String {
        let value = flicker.modulationPercent
        guard value.isFinite else { return "—" }
        if flicker.spectrum.isEmpty && flicker.detectedHz == nil && value <= 0 {
            return "—"
        }
        return String(format: "%.1f%%", max(0, value))
    }

    private var trimmedNote: String {
        flicker.note.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var placeholderText: String {
        trimmedNote.isEmpty ? "Point at a light or lit wall." : trimmedNote
    }

    private var shouldShowInlineNote: Bool {
        !flicker.spectrum.isEmpty && !trimmedNote.isEmpty
    }

    private var analysisStatus: (label: String, color: Color) {
        if !requestedActive {
            return ("Paused", WT.inkTertiary)
        }
        if flicker.isAnalyzing || !flicker.spectrum.isEmpty {
            return ("Live", WT.ok)
        }
        return ("Listening", WT.inkTertiary)
    }

    private var prefer50HzAxis: Bool {
        if let mains = flicker.mainsHz {
            return mains == 50
        }
        if let hz = flicker.detectedHz, hz.isFinite {
            if abs(hz - 50) < 4 || abs(hz - 100) < 5 || abs(hz - 200) < 6 {
                return true
            }
            if abs(hz - 60) < 4 || abs(hz - 120) < 5 || abs(hz - 240) < 6 {
                return false
            }
        }
        return store.setup.light.mains == 50
    }

    private var recommendedShutters: [Int] {
        var seen = Set<Int>()
        let cleaned = flicker.recommendedShutters.filter { $0 > 0 && seen.insert($0).inserted }
        let isUnpopulatedDefault = flicker.spectrum.isEmpty
            && flicker.detectedHz == nil
            && flicker.mainsHz == nil
            && cleaned == [60, 120, 240]
        if cleaned.isEmpty || isUnpopulatedDefault {
            return prefer50HzAxis ? [25, 50, 100] : [24, 30, 60, 120]
        }
        return cleaned
    }

    private var shutterRows: [[Int]] {
        let items = recommendedShutters
        if items.count <= 4 {
            return [items]
        }
        var rows: [[Int]] = []
        var index = 0
        while index < items.count {
            let end = min(index + 3, items.count)
            rows.append(Array(items[index..<end]))
            index = end
        }
        return rows
    }

    private var effectiveFPS: Double {
        let camFPS = store.activeCamera.fps
        if camFPS.isFinite, camFPS > 0 { return camFPS }
        let liveFPS = store.reading.fps
        return liveFPS.isFinite && liveFPS > 0 ? liveFPS : 30
    }

    private var currentShutterLabel: String {
        let light = store.setup.light
        if light.speed > 0, light.speed.isFinite {
            return "1/\(max(1, Int(light.speed.rounded())))"
        }
        if light.way == .hand {
            let sec = light.seconds(effectiveFPS)
            if sec.isFinite, sec > 0 {
                if sec >= 0.5 { return String(format: "%.1fs", sec) }
                return "1/\(max(1, Int((1.0 / sec).rounded())))"
            }
        }
        return store.reading.shutterLabel
    }

    private var shutterFooterText: String {
        let fpsText = Setup.Camera.formatFPS(effectiveFPS)
        let hasOverFrame = recommendedShutters.contains { shutterAngleText(for: $0).isOverFrame }
        if hasOverFrame {
            return "Current \(currentShutterLabel) at \(fpsText) fps. Speeds above 360° clamp to the frame rate."
        }
        return "Current \(currentShutterLabel) at \(fpsText) fps."
    }

    private var mainsBinding: Binding<Int> {
        Binding(
            get: {
                let current = store.setup.light.mains
                return (current == 50 || current == 60) ? current : 0
            },
            set: { newValue in
                store.updateSetup { $0.light.mains = newValue }
            }
        )
    }

    private func isShutterActive(_ denominator: Int) -> Bool {
        guard denominator > 0 else { return false }
        let light = store.setup.light
        let target = Double(denominator)
        if light.speed > 0, light.speed.isFinite {
            return abs(light.speed - target) / target < 0.02
        }
        if light.way == .hand || light.degrees > 0 {
            let sec = light.seconds(effectiveFPS)
            guard sec.isFinite, sec > 0 else { return false }
            let currentDenominator = 1.0 / sec
            return abs(currentDenominator - target) / target < 0.02
        }
        return false
    }

    private func shutterAngleText(for denominator: Int) -> (text: String, isOverFrame: Bool) {
        let fps = effectiveFPS
        guard fps > 0, denominator > 0 else { return ("—", false) }
        let angle = 360.0 * fps / Double(denominator)
        if angle > 360.5 {
            return ("> 360°", true)
        }
        if abs(angle - angle.rounded()) < 0.05 {
            return ("\(Int(angle.rounded()))°", false)
        }
        return (String(format: "%.1f°", angle), false)
    }

    private func shutterAccessibilityValue(isActive: Bool, angle: (text: String, isOverFrame: Bool)) -> String {
        var parts: [String] = []
        if isActive {
            parts.append("Active")
        }
        if angle.isOverFrame {
            parts.append("Slower than current frame rate")
        } else if angle.text != "—" {
            parts.append("\(angle.text) shutter angle")
        }
        return parts.joined(separator: ", ")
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

    var dotColor: Color {
        switch self {
        case .none: WT.ok
        case .low: WT.inkSecondary
        case .moderate: WT.warn
        case .severe: WT.tally
        }
    }

    var textColor: Color {
        switch self {
        case .none: WT.ink
        case .low: WT.inkSecondary
        case .moderate: WT.warn
        case .severe: WT.tally
        }
    }
}

// MARK: - Fixed-Proportion Metric Row Layout

private struct FlickerMetricRowLayout: Layout, Sendable {
    let weights: [CGFloat]

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard !subviews.isEmpty else { return .zero }
        let width: CGFloat
        if let proposed = proposal.width, proposed.isFinite, proposed > 0 {
            width = proposed
        } else {
            width = subviews.reduce(0) { $0 + $1.sizeThatFits(.unspecified).width }
        }
        let widths = columnWidths(for: subviews.count, totalWidth: width)
        var maxHeight: CGFloat = 0
        for (index, subview) in subviews.enumerated() {
            let measured = subview.sizeThatFits(ProposedViewSize(width: widths[index], height: nil))
            maxHeight = max(maxHeight, measured.height)
        }
        return CGSize(width: width, height: maxHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard !subviews.isEmpty else { return }
        let widths = columnWidths(for: subviews.count, totalWidth: bounds.width)
        var x = bounds.minX
        for (index, subview) in subviews.enumerated() {
            let colWidth = widths[index]
            subview.place(
                at: CGPoint(x: x, y: bounds.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: colWidth, height: bounds.height)
            )
            x += colWidth
        }
    }

    private func columnWidths(for count: Int, totalWidth: CGFloat) -> [CGFloat] {
        guard count > 0, totalWidth > 0 else { return Array(repeating: 0, count: count) }
        let active = (0..<count).map { index -> CGFloat in
            index < weights.count && weights[index] > 0 ? weights[index] : 1
        }
        let sum = active.reduce(0, +)
        guard sum > 0 else { return Array(repeating: totalWidth / CGFloat(count), count: count) }
        return active.map { totalWidth * ($0 / sum) }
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
