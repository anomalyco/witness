import SwiftUI

struct CalibrationSheetView: View {
    let store: WitnessStore
    let onShowGrid: () -> Void
    let onClose: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    @State private var runFeedbackTrigger = 0
    @State private var gridFeedbackTrigger = 0
    @State private var calibrationTask: Task<Void, Never>?

    private var trimmedCalibrationNote: String? {
        guard let note = store.calibrationNote?.trimmingCharacters(in: .whitespacesAndNewlines),
              !note.isEmpty else {
            return nil
        }
        return note
    }

    private var peakDistortionScale: Double {
        store.calibrations.reduce(0.0) { current, cal in
            let value = Double(cal.maxDistortion)
            guard value.isFinite else { return current }
            return max(current, abs(value))
        }
    }

    var body: some View {
        let isCompactHeight = verticalSizeClass == .compact
        let scaleMax = peakDistortionScale

        VStack(spacing: 0) {
            WitnessSheetHeader(
                title: "Lens Calibration",
                subtitle: "Intrinsics, distortion & readout",
                onClose: {
                    cancelCalibration()
                    onClose()
                },
                closeID: "cal.close"
            )

            ScrollView {
                VStack(alignment: .leading, spacing: isCompactHeight ? 14 : 18) {
                    VStack(alignment: .leading, spacing: 10) {
                        actionRow

                        if let note = trimmedCalibrationNote {
                            calibrationNoteRow(note)
                                .transition(.opacity)
                        }
                    }

                    if store.calibrations.isEmpty {
                        emptyState(compact: isCompactHeight)
                            .transition(.opacity)
                    } else {
                        calibrationList(scaleMax: scaleMax)
                            .transition(.opacity)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, isCompactHeight ? 8 : 12)
                .padding(.bottom, isCompactHeight ? 20 : 28)
                .frame(maxWidth: 680)
                .frame(maxWidth: .infinity)
                .animation(WT.motion(WT.spring, reduce: reduceMotion), value: store.isCalibrating)
                .animation(WT.motion(WT.spring, reduce: reduceMotion), value: store.calibrations.count)
                .animation(WT.motion(WT.spring, reduce: reduceMotion), value: trimmedCalibrationNote)
            }
            .scrollIndicators(.automatic)
            .scrollEdgeEffectStyle(.soft, for: .vertical)
            .accessibilityIdentifier("cal.scroll")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(WT.sheet.ignoresSafeArea())
        .presentationBackground(WT.sheet)
        .tint(WT.ink)
        .preferredColorScheme(.dark)
        .onDisappear {
            cancelCalibration()
        }
    }

    @ViewBuilder
    private var actionRow: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(spacing: 10) {
                calibrateButton
                if store.isCalibrating {
                    cancelButton
                } else {
                    showGridButton
                }
            }
        } else {
            HStack(spacing: 10) {
                calibrateButton
                if store.isCalibrating {
                    cancelButton
                        .fixedSize(horizontal: true, vertical: false)
                } else {
                    showGridButton
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
        }
    }

    private var calibrateButton: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)

        return Button {
            guard !store.isCalibrating, !store.vfIsSessionBusy else { return }
            runFeedbackTrigger += 1
            calibrationTask?.cancel()
            calibrationTask = Task { @MainActor in
                defer { calibrationTask = nil }
                await store.backend?.runLensCalibration()
            }
        } label: {
            HStack(spacing: 8) {
                if store.isCalibrating {
                    ProgressView()
                        .controlSize(.small)
                        .tint(WT.base)
                }
                Text(store.isCalibrating ? "Calibrating…" : "Calibrate All Lenses")
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .foregroundStyle(WT.base)
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, minHeight: 48)
            .background(WT.ink.opacity(store.isCalibrating ? 0.86 : 1.0), in: shape)
            .contentShape(shape)
        }
        .buttonStyle(CalibrationActionButtonStyle(reduceMotion: reduceMotion))
        .disabled(store.isCalibrating || store.vfIsSessionBusy)
        .opacity((!store.isCalibrating && store.vfIsSessionBusy) ? 0.45 : 1.0)
        .accessibilityIdentifier("cal.run")
        .accessibilityLabel(store.isCalibrating ? "Calibrating all lenses" : "Calibrate All Lenses")
        .sensoryFeedback(.impact(weight: .light, intensity: 0.7), trigger: runFeedbackTrigger)
    }

    private var cancelButton: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let hairlineWidth = 1.0 / max(displayScale, 1.0)

        return Button {
            WT.hapticLight()
            cancelCalibration()
        } label: {
            Text("Cancel")
                .font(.system(size: 15, weight: .medium))
                .lineLimit(1)
                .foregroundStyle(WT.ink)
                .padding(.horizontal, 16)
                .frame(
                    maxWidth: dynamicTypeSize.isAccessibilitySize ? .infinity : nil,
                    minHeight: 48
                )
                .background(WT.row, in: shape)
                .overlay(shape.strokeBorder(WT.hairline, lineWidth: hairlineWidth))
                .contentShape(shape)
        }
        .buttonStyle(CalibrationActionButtonStyle(reduceMotion: reduceMotion))
        .accessibilityIdentifier("cal.cancel")
        .accessibilityLabel("Cancel lens calibration")
    }

    @MainActor
    private func cancelCalibration() {
        let hadTask = calibrationTask != nil
        calibrationTask?.cancel()
        calibrationTask = nil
        guard store.isCalibrating || hadTask else { return }
        Task {
            await LensCalibrationEngine.cancelAndWait()
        }
    }

    private var showGridButton: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let hairlineWidth = 1.0 / max(displayScale, 1.0)

        return Button {
            gridFeedbackTrigger += 1
            onShowGrid()
        } label: {
            HStack(spacing: 7) {
                Image(systemName: "checkerboard.rectangle")
                    .font(.system(size: 15, weight: .medium))
                Text("Show Grid")
                    .font(.system(size: 15, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(WT.ink)
            .padding(.horizontal, 16)
            .frame(
                maxWidth: dynamicTypeSize.isAccessibilitySize ? .infinity : nil,
                minHeight: 48
            )
            .background(WT.row, in: shape)
            .overlay(shape.strokeBorder(WT.hairline, lineWidth: hairlineWidth))
            .contentShape(shape)
        }
        .buttonStyle(CalibrationActionButtonStyle(reduceMotion: reduceMotion))
        .accessibilityIdentifier("cal.show_grid")
        .accessibilityLabel("Show Grid")
        .accessibilityHint("Displays the lens calibration grid")
        .sensoryFeedback(.selection, trigger: gridFeedbackTrigger)
    }

    private func calibrationNoteRow(_ note: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Circle()
                .fill(store.isCalibrating ? WT.ink : WT.inkTertiary)
                .frame(width: 5, height: 5)
                .padding(.top, 6)
                .accessibilityHidden(true)

            Text(note)
                .font(.system(size: 13, weight: .regular))
                .monospacedDigit()
                .foregroundStyle(WT.inkSecondary)
                .lineSpacing(1.5)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 4)
        .padding(.top, 2)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("cal.note")
    }

    private func emptyState(compact: Bool) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "camera.aperture")
                .font(.system(size: 36, weight: .light))
                .foregroundStyle(WT.inkTertiary)
                .accessibilityHidden(true)

            VStack(spacing: 6) {
                Text("No lens calibrations yet")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(WT.ink)

                Text("Run calibration to read factory intrinsics, distortion tables, and extrinsics for every camera.")
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(WT.inkSecondary)
                    .multilineTextAlignment(.center)
                    .lineSpacing(2)
                    .frame(maxWidth: 300)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, compact ? 32 : 64)
        .padding(.horizontal, 24)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("cal.empty")
    }

    private func calibrationList(scaleMax: Double) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            ForEach(Array(store.calibrations.enumerated()), id: \.offset) { index, cal in
                let axisLabel = readoutAxisLabel(cal.readoutAxis, sign: cal.readoutSign)
                let sourceLabel = WT.readoutSourceLabel(cal.readoutSource)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let readoutSubtitle = sourceLabel.isEmpty ? axisLabel : "\(axisLabel) · \(sourceLabel)"
                let extrinsicsValue = formattedTranslation(cal.translationMM)
                let minFocusValue = cal.minFocusDistanceMM > 0
                    ? (cal.minFocusDistanceMM >= 100
                        ? String(format: "%.1f cm", Double(cal.minFocusDistanceMM) / 10.0)
                        : "\(cal.minFocusDistanceMM) mm")
                    : "—"

                CalibrationSectionView(
                    sectionIndex: index,
                    displayName: cal.displayName,
                    focalText: formattedPixelPair(Double(cal.fx), Double(cal.fy)),
                    principalText: formattedPixelPair(Double(cal.cx), Double(cal.cy)),
                    referenceSizeText: "\(cal.refWidth)×\(cal.refHeight)",
                    pixelPitchText: formattedPixelPitch(Double(cal.pixelSizeMM)),
                    focal35mmText: formattedFocal35mm(Double(cal.focalLength35mm)),
                    minFocusText: minFocusValue,
                    lutEntries: Int(cal.lutEntries),
                    maxDistortion: Double(cal.maxDistortion),
                    distortionScaleMax: scaleMax,
                    extrinsicsText: extrinsicsValue,
                    extrinsicsSubtitle: extrinsicsValue == "—" ? nil : "X / Y / Z",
                    readoutText: formattedReadoutMs(cal.readoutMs.map { Double($0) }),
                    readoutSubtitle: readoutSubtitle
                )
            }
        }
    }

    private func formattedPixelPair(_ first: Double, _ second: Double) -> String {
        guard first.isFinite, second.isFinite else { return "—" }
        return String(format: "%.1f / %.1f px", first, second)
    }

    private func formattedPixelPitch(_ pixelSizeMM: Double) -> String {
        guard pixelSizeMM.isFinite, pixelSizeMM > 0 else { return "—" }
        return String(format: "%.2f µm", pixelSizeMM * 1000)
    }

    private func formattedFocal35mm(_ focalLength35mm: Double) -> String {
        guard focalLength35mm.isFinite, focalLength35mm > 0, focalLength35mm < 1_000_000 else {
            return "—"
        }
        return "\(Int(focalLength35mm.rounded())) mm"
    }

    private func formattedTranslation<C: Collection>(_ values: C) -> String where C.Element: BinaryFloatingPoint {
        guard values.count >= 3 else { return "—" }
        let coords = values.prefix(3).map { Double($0) }
        guard coords.count == 3, coords.allSatisfy(\.isFinite) else { return "—" }
        return String(
            format: "%.2f / %.2f / %.2f",
            abs(coords[0]) < 0.005 ? 0.0 : coords[0],
            abs(coords[1]) < 0.005 ? 0.0 : coords[1],
            abs(coords[2]) < 0.005 ? 0.0 : coords[2]
        )
    }

    private func formattedReadoutMs(_ readoutMs: Double?) -> String {
        guard let readoutMs, readoutMs.isFinite else { return "—" }
        let clean = abs(readoutMs) < 0.005 ? 0.0 : readoutMs
        return String(format: "%.2f ms", clean)
    }

    private func readoutAxisLabel<S: SignedNumeric & Comparable>(_ axis: String?, sign: S?) -> String {
        let normalized = (axis ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: " ", with: "_")
        let isReversed = sign.map { $0 < .zero } ?? false
        let isPositive = sign.map { $0 > .zero } ?? false

        switch normalized {
        case "top_to_bottom", "toptobottom":
            return isReversed ? "Bottom → Top" : "Top → Bottom"
        case "bottom_to_top", "bottomtotop":
            return isReversed ? "Top → Bottom" : "Bottom → Top"
        case "left_to_right", "lefttoright":
            return isReversed ? "Right → Left" : "Left → Right"
        case "right_to_left", "righttoleft":
            return isReversed ? "Left → Right" : "Right → Left"
        case "vertical", "y", "row", "rows":
            if isReversed { return "Bottom → Top" }
            if isPositive { return "Top → Bottom" }
            return "Vertical"
        case "horizontal", "x", "column", "columns":
            if isReversed { return "Right → Left" }
            if isPositive { return "Left → Right" }
            return "Horizontal"
        case "", "unknown", "none", "unavailable", "unspecified":
            return "Axis unknown"
        default:
            let readable = normalized
                .replacingOccurrences(of: "_", with: " ")
                .capitalized
            return isReversed ? "\(readable) (inverted)" : readable
        }
    }
}

private struct CalibrationSectionView: View {
    let sectionIndex: Int
    let displayName: String
    let focalText: String
    let principalText: String
    let referenceSizeText: String
    let pixelPitchText: String
    let focal35mmText: String
    let minFocusText: String
    let lutEntries: Int
    let maxDistortion: Double
    let distortionScaleMax: Double
    let extrinsicsText: String
    let extrinsicsSubtitle: String?
    let readoutText: String
    let readoutSubtitle: String

    var body: some View {
        WitnessSection(title: displayName) {
            CalibrationMetricRow(title: "Focal (fx / fy)", value: focalText)
            WitnessDivider()
            CalibrationMetricRow(title: "Principal (cx / cy)", value: principalText)
            WitnessDivider()
            CalibrationMetricRow(title: "Reference Size", value: referenceSizeText)
            WitnessDivider()
            CalibrationMetricRow(title: "Pixel Pitch", value: pixelPitchText)
            WitnessDivider()
            CalibrationMetricRow(title: "35mm Equivalent", value: focal35mmText)
            WitnessDivider()
            CalibrationMetricRow(title: "Min Focus", value: minFocusText)
            WitnessDivider()
            DistortionEnvelopePlot(
                lutEntries: lutEntries,
                maxDistortion: maxDistortion,
                scaleMax: distortionScaleMax
            )
            .accessibilityIdentifier("cal.section.\(sectionIndex).distortion")
            WitnessDivider()
            CalibrationMetricRow(
                title: "Extrinsics (mm)",
                subtitle: extrinsicsSubtitle,
                value: extrinsicsText
            )
            WitnessDivider()
            CalibrationMetricRow(
                title: "Rolling Shutter",
                subtitle: readoutSubtitle,
                value: readoutText
            )
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("cal.section.\(sectionIndex)")
    }
}

private struct CalibrationMetricRow: View {
    let title: String
    var subtitle: String? = nil
    let value: String

    private var isPlaceholder: Bool {
        value == "—"
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 14, weight: .regular))
                    .foregroundStyle(WT.inkSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)

                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 12, weight: .regular))
                        .foregroundStyle(WT.inkTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(minWidth: 100, maxWidth: .infinity, alignment: .leading)

            Text(value)
                .font(.system(size: 14, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(isPlaceholder ? WT.inkTertiary : WT.ink)
                .multilineTextAlignment(.trailing)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .layoutPriority(1)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(minHeight: 44)
        .accessibilityElement(children: .combine)
    }
}

private struct DistortionEnvelopePlot: View {
    let lutEntries: Int
    let maxDistortion: Double
    let scaleMax: Double

    @Environment(\.displayScale) private var displayScale

    private var isFiniteMax: Bool {
        maxDistortion.isFinite
    }

    private var formattedMax: String {
        guard isFiniteMax else { return "max —" }
        let displayValue = abs(maxDistortion) < 0.00005 ? 0.0 : maxDistortion
        return String(format: "max %.4f", displayValue)
    }

    var body: some View {
        let safeMax = isFiniteMax ? maxDistortion : 0.0
        let magnitude = abs(safeMax)
        let isNegative = safeMax < 0
        let safeScale = (scaleMax.isFinite && scaleMax > 0) ? scaleMax : 0.0
        let normalizedAmplitude = safeScale > 0 ? min(max(magnitude / safeScale, 0.0), 1.0) : 0.0
        let pixel = 1.0 / max(displayScale, 1.0)

        let ink = WT.ink
        let tertiary = WT.inkTertiary
        let hairline = WT.hairline
        let hairlineSoft = WT.hairlineSoft

        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text("Distortion · \(lutEntries) LUT entries")
                    .font(.system(size: 14, weight: .regular))
                    .monospacedDigit()
                    .foregroundStyle(WT.inkSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Text(formattedMax)
                    .font(.system(size: 14, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(isFiniteMax ? WT.ink : WT.inkTertiary)
                    .lineLimit(1)
                    .layoutPriority(1)
            }

            Canvas(opaque: false, rendersAsynchronously: false) { context, size in
                let leftPad: CGFloat = 2
                let rightPad: CGFloat = 3
                let topPad: CGFloat = 5
                let labelBand: CGFloat = 17
                let plotWidth = max(size.width - leftPad - rightPad, 1)
                let bottomY = max(size.height - labelBand, topPad + 1)
                let plotHeight = max(bottomY - topPad, 1)
                let baselineY = isNegative ? topPad : bottomY
                let direction: CGFloat = isNegative ? 1.0 : -1.0

                let ticks: [(r: CGFloat, label: String, anchor: UnitPoint)] = [
                    (0.0, "r=0", .topLeading),
                    (0.5, "0.5", .top),
                    (1.0, "1.0", .topTrailing)
                ]

                for tick in ticks {
                    let x = leftPad + tick.r * plotWidth

                    var guide = Path()
                    guide.move(to: CGPoint(x: x, y: topPad))
                    guide.addLine(to: CGPoint(x: x, y: bottomY))
                    context.stroke(guide, with: .color(hairlineSoft), lineWidth: pixel)

                    var mark = Path()
                    mark.move(to: CGPoint(x: x, y: bottomY))
                    mark.addLine(to: CGPoint(x: x, y: bottomY + 3))
                    context.stroke(mark, with: .color(hairline), lineWidth: max(pixel, 0.75))

                    let labelText = Text(tick.label)
                        .font(.system(size: 9.5, weight: .regular).monospacedDigit())
                        .foregroundStyle(tertiary)
                    context.draw(labelText, at: CGPoint(x: x, y: bottomY + 4), anchor: tick.anchor)
                }

                var baseline = Path()
                baseline.move(to: CGPoint(x: leftPad, y: baselineY))
                baseline.addLine(to: CGPoint(x: leftPad + plotWidth, y: baselineY))
                context.stroke(
                    baseline,
                    with: .color(tertiary.opacity(0.75)),
                    style: StrokeStyle(lineWidth: max(pixel, 0.75), dash: [3, 3])
                )

                let endX = leftPad + plotWidth
                if normalizedAmplitude > 0 {
                    let steps = 80
                    var curve = Path()
                    var endY = baselineY

                    for step in 0...steps {
                        let r = Double(step) / Double(steps)
                        let x = leftPad + CGFloat(r) * plotWidth
                        let y = baselineY + direction * CGFloat(r * r * r * normalizedAmplitude) * plotHeight
                        if step == 0 {
                            curve.move(to: CGPoint(x: x, y: y))
                        } else {
                            curve.addLine(to: CGPoint(x: x, y: y))
                        }
                        if step == steps {
                            endY = y
                        }
                    }

                    var area = curve
                    area.addLine(to: CGPoint(x: endX, y: baselineY))
                    area.closeSubpath()
                    context.fill(area, with: .color(ink.opacity(0.06)))

                    context.stroke(
                        curve,
                        with: .color(ink),
                        style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round)
                    )

                    let dotRadius: CGFloat = 2.0
                    let dotRect = CGRect(
                        x: endX - dotRadius,
                        y: endY - dotRadius,
                        width: dotRadius * 2,
                        height: dotRadius * 2
                    )
                    context.fill(Path(ellipseIn: dotRect), with: .color(ink))
                } else {
                    let dotRadius: CGFloat = 1.5
                    let dotRect = CGRect(
                        x: endX - dotRadius,
                        y: baselineY - dotRadius,
                        width: dotRadius * 2,
                        height: dotRadius * 2
                    )
                    context.fill(Path(ellipseIn: dotRect), with: .color(tertiary))
                }
            }
            .frame(height: 56)
            .accessibilityHidden(true)

            Text("Peak radial envelope (from max distortion)")
                .font(.system(size: 11, weight: .regular))
                .foregroundStyle(WT.inkTertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .accessibilityElement(children: .combine)
    }
}

private struct CalibrationActionButtonStyle: ButtonStyle {
    let reduceMotion: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.82 : 1.0)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.985 : 1.0)
            .animation(WT.motion(WT.spring, reduce: reduceMotion), value: configuration.isPressed)
    }
}
