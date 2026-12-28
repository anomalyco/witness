import SwiftUI
import UIKit

@MainActor
struct ACamSheetView: View {
    let store: WitnessStore
    var attachTarget: RecordingBundle? = nil
    let onClose: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    @State private var draft: ACamMetadata
    @State private var attachToBundle: Bool = true
    @State private var presetFadeLeading: CGFloat = 0
    @State private var presetFadeTrailing: CGFloat = 40
    @FocusState private var focusedField: Field?

    private enum Field: Hashable {
        case body
        case sensorWidth
        case sensorHeight
        case lensModel
        case focalLength
        case tStop
        case focusDistance
        case diffusion
        case fps
        case shutterAngle
        case iso
        case whiteBalance
        case tint
        case colorSpace
        case codec
        case cameraHeight
        case tilt
        case roll
        case subjectDistance
        case offsetX
        case offsetY
        case offsetZ
        case notes
    }

    private static let presetFields: Set<Field> = [
        .body, .sensorWidth, .sensorHeight, .colorSpace, .codec, .iso
    ]

    private static let squeezeOptions: [Double] = [
        1.0, 1.33, 1.5, 1.6, 1.8, 2.0
    ]

    private static let ndOptions: [String] = [
        "Clear", "ND 0.3", "ND 0.6", "ND 0.9", "ND 1.2",
        "ND 1.5", "ND 1.8", "ND 2.1", "ND 2.4", "VND"
    ]

    private static let fpsOptions: [Double] = [
        23.976, 24, 25, 29.97, 30, 48, 50, 60, 120
    ]

    init(
        store: WitnessStore,
        attachTarget: RecordingBundle? = nil,
        onClose: @escaping () -> Void
    ) {
        self.store = store
        self.attachTarget = attachTarget
        self.onClose = onClose
        var initial = store.acam
        initial.mountOffsetCM = Self.normalizedOffset(initial.mountOffsetCM)
        _draft = State(initialValue: initial)
    }

    private var attachCandidate: RecordingBundle? {
        attachTarget ?? store.appendTarget ?? store.lastRecording
    }

    private var availableARHeightM: Double? {
        let raw: Double? = store.survey.cameraHeightM ?? store.telemetry.cameraHeightM
        guard let raw, raw.isFinite, raw > 0 else { return nil }
        return raw
    }

    private var availableSubjectDistanceM: Double? {
        let raw: Double? = store.survey.reticleDistanceM ?? store.reading.focusDistanceM
        guard let raw, raw.isFinite, raw > 0 else { return nil }
        return raw
    }

    private var cropFactor: Double? {
        let w = draft.sensorWidthMM
        let h = draft.sensorHeightMM
        guard w.isFinite, h.isFinite, w > 0, h > 0 else { return nil }
        let diagonal = hypot(w, h)
        guard diagonal > 0 else { return nil }
        let crop = hypot(36.0, 24.0) / diagonal
        return crop.isFinite && crop > 0 ? crop : nil
    }

    private var cropFactorText: String {
        guard let crop = cropFactor else { return "—" }
        return String(format: "%.2f× vs FF", crop)
    }

    private var equivalentFocalText: String {
        guard let crop = cropFactor, draft.focalLengthMM.isFinite, draft.focalLengthMM > 0 else {
            return "—"
        }
        let eq = draft.focalLengthMM * crop
        guard eq.isFinite else { return "—" }
        if abs(eq - eq.rounded()) < 0.05 {
            return String(format: "%.0f mm", eq)
        }
        return String(format: "%.1f mm", eq)
    }

    private var vfxColumns: [GridItem] {
        let count = (verticalSizeClass == .compact || horizontalSizeClass == .regular) ? 4 : 2
        return Array(repeating: GridItem(.flexible(), spacing: 8), count: count)
    }

    var body: some View {
        VStack(spacing: 0) {
            WitnessSheetHeader(
                title: "A-Cam Report",
                subtitle: "VFX supervisor camera sheet",
                onClose: onClose,
                closeID: "acam.close"
            ) {
                headerSaveButton
            }

            ScrollView(.vertical) {
                VStack(spacing: 18) {
                    presetStrip

                    VStack(spacing: 18) {
                        bodyAndSensorSection
                        lensAndOpticsSection
                        exposureAndFormatSection
                        positionAndRigSection
                        vfxTasksSection
                        notesSection
                        if let candidate = attachCandidate {
                            attachSection(for: candidate)
                        }
                        saveReportButton
                    }
                    .padding(.horizontal, 16)
                }
                .padding(.top, 10)
                .padding(.bottom, 28)
                .frame(maxWidth: 680)
                .frame(maxWidth: .infinity)
            }
            .scrollIndicators(.hidden)
            .scrollDismissesKeyboard(.interactively)
            .scrollEdgeEffectStyle(.soft, for: .vertical)
        }
        .background(WT.sheet.ignoresSafeArea())
        .tint(WT.ink)
        .preferredColorScheme(.dark)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") {
                    focusedField = nil
                }
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(WT.ink)
                .accessibilityIdentifier("acam.keyboard_done")
                .accessibilityLabel("Dismiss keyboard")
            }
        }
    }

    // MARK: - Header & Footer Actions

    private var headerSaveButton: some View {
        Button(action: save) {
            Text("Save")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(WT.ink)
                .lineLimit(1)
                .padding(.horizontal, 14)
                .frame(height: 32)
                .background(WT.elevated, in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(WT.hairline, lineWidth: 0.5)
                )
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(ACamPressButtonStyle())
        .accessibilityIdentifier("acam.save_header")
        .accessibilityLabel("Save A-Cam report")
    }

    private var saveReportButton: some View {
        Button(action: save) {
            Text("Save Report")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(WT.base)
                .frame(maxWidth: .infinity)
                .frame(height: 50)
                .background(WT.ink, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(ACamPressButtonStyle())
        .padding(.top, 4)
        .accessibilityIdentifier("acam.save")
        .accessibilityLabel("Save Report")
    }

    // MARK: - Body Presets

    private var presetStrip: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Body Presets")
                .font(.system(size: 11, weight: .semibold))
                .tracking(0.6)
                .foregroundStyle(WT.inkSecondary)
                .padding(.horizontal, 20)

            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    ForEach(ACamMetadata.presets, id: \.id) { preset in
                        let isSelected = isPresetSelected(
                            body: preset.body,
                            sensorWidthMM: preset.sensorW,
                            sensorHeightMM: preset.sensorH
                        )
                        Button {
                            let shouldResign = focusedField.map { Self.presetFields.contains($0) } ?? false
                            resignFocusedField(shouldResign) {
                                withAnimation(WT.motion(WT.spring, reduce: reduceMotion)) {
                                    draft.body = preset.body
                                    draft.sensorWidthMM = preset.sensorW
                                    draft.sensorHeightMM = preset.sensorH
                                    draft.colorSpace = preset.colorSpace
                                    draft.codec = preset.codec
                                    draft.iso = preset.baseISO
                                }
                            }
                            WT.hapticSelect()
                        } label: {
                            Text(preset.body)
                                .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                                .foregroundStyle(isSelected ? WT.base : WT.ink)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .padding(.horizontal, 14)
                                .frame(height: 36)
                                .background(isSelected ? WT.ink : WT.row, in: Capsule())
                                .overlay(
                                    Capsule()
                                        .strokeBorder(isSelected ? Color.clear : WT.hairline, lineWidth: 0.5)
                                )
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(ACamPressButtonStyle())
                        .accessibilityIdentifier("acam.preset.\(preset.id)")
                        .accessibilityLabel("\(preset.body) preset")
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                    }
                }
                .padding(.leading, 16)
                .padding(.trailing, 24)
            }
            .scrollIndicators(.hidden)
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            .onScrollGeometryChange(for: [CGFloat].self) { g in
                [g.contentOffset.x + g.contentInsets.leading, g.contentSize.width, g.containerSize.width]
            } action: { _, vals in
                let offset = vals[0], contentW = vals[1], containerW = vals[2]
                if contentW <= containerW + 2 {
                    presetFadeLeading = 0
                    presetFadeTrailing = 0
                } else {
                    presetFadeLeading = offset <= 2 ? 0 : min(24, (offset - 2) * 1.2)
                    let rem = contentW - containerW - offset
                    presetFadeTrailing = rem <= 2 ? 0 : min(40, (rem - 2) * 1.2)
                }
            }
            .mask(EdgeFadeMask(leading: presetFadeLeading, trailing: presetFadeTrailing))
        }
    }

    // MARK: - 1. Body & Sensor

    private var bodyAndSensorSection: some View {
        WitnessSection(title: "Body & Sensor") {
            formRow("Body", focus: .body) {
                TextField(
                    "Body",
                    text: $draft.body,
                    prompt: Text("Camera body").foregroundStyle(WT.inkTertiary)
                )
                .font(.system(size: 14, weight: .regular))
                .foregroundStyle(WT.ink)
                .multilineTextAlignment(.trailing)
                .textInputAutocapitalization(.words)
                .autocorrectionDisabled()
                .submitLabel(.done)
                .focused($focusedField, equals: .body)
                .accessibilityIdentifier("acam.body")
                .accessibilityLabel("Camera body")
            }

            WitnessDivider()

            formRow("Sensor Width", unit: "mm", focus: .sensorWidth) {
                TextField(
                    "Sensor Width",
                    value: $draft.sensorWidthMM,
                    format: .number.precision(.fractionLength(0...2)),
                    prompt: Text("36").foregroundStyle(WT.inkTertiary)
                )
                .font(.system(size: 14, weight: .regular))
                .monospacedDigit()
                .foregroundStyle(WT.ink)
                .multilineTextAlignment(.trailing)
                .keyboardType(.decimalPad)
                .focused($focusedField, equals: .sensorWidth)
                .accessibilityIdentifier("acam.sensor_width")
                .accessibilityLabel("Sensor width in millimeters")
            }

            WitnessDivider()

            formRow("Sensor Height", unit: "mm", focus: .sensorHeight) {
                TextField(
                    "Sensor Height",
                    value: $draft.sensorHeightMM,
                    format: .number.precision(.fractionLength(0...2)),
                    prompt: Text("24").foregroundStyle(WT.inkTertiary)
                )
                .font(.system(size: 14, weight: .regular))
                .monospacedDigit()
                .foregroundStyle(WT.ink)
                .multilineTextAlignment(.trailing)
                .keyboardType(.decimalPad)
                .focused($focusedField, equals: .sensorHeight)
                .accessibilityIdentifier("acam.sensor_height")
                .accessibilityLabel("Sensor height in millimeters")
            }

            WitnessDivider()

            readoutRow("Crop Factor", value: cropFactorText, id: "acam.crop_factor")

            WitnessDivider()

            readoutRow("35mm Eq", value: equivalentFocalText, id: "acam.focal_eq")
        }
    }

    // MARK: - 2. Lens & Optics

    private var lensAndOpticsSection: some View {
        WitnessSection(title: "Lens & Optics") {
            formRow("Lens Model", focus: .lensModel) {
                TextField(
                    "Lens Model",
                    text: $draft.lensModel,
                    prompt: Text("e.g. Cooke S4/i 32mm").foregroundStyle(WT.inkTertiary)
                )
                .font(.system(size: 14, weight: .regular))
                .foregroundStyle(WT.ink)
                .multilineTextAlignment(.trailing)
                .textInputAutocapitalization(.words)
                .autocorrectionDisabled()
                .submitLabel(.done)
                .focused($focusedField, equals: .lensModel)
                .accessibilityIdentifier("acam.lens_model")
                .accessibilityLabel("Lens model")
            }

            WitnessDivider()

            formRow("Focal Length", unit: "mm", focus: .focalLength) {
                TextField(
                    "Focal Length",
                    value: $draft.focalLengthMM,
                    format: .number.precision(.fractionLength(0...2)),
                    prompt: Text("35").foregroundStyle(WT.inkTertiary)
                )
                .font(.system(size: 14, weight: .regular))
                .monospacedDigit()
                .foregroundStyle(WT.ink)
                .multilineTextAlignment(.trailing)
                .keyboardType(.decimalPad)
                .focused($focusedField, equals: .focalLength)
                .accessibilityIdentifier("acam.focal_length")
                .accessibilityLabel("Focal length in millimeters")
            }

            WitnessDivider()

            formRow("T-Stop", focus: .tStop) {
                TextField(
                    "T-Stop",
                    value: $draft.tStop,
                    format: .number.precision(.fractionLength(0...2)),
                    prompt: Text("2.8").foregroundStyle(WT.inkTertiary)
                )
                .font(.system(size: 14, weight: .regular))
                .monospacedDigit()
                .foregroundStyle(WT.ink)
                .multilineTextAlignment(.trailing)
                .keyboardType(.decimalPad)
                .focused($focusedField, equals: .tStop)
                .accessibilityIdentifier("acam.t_stop")
                .accessibilityLabel("T-stop")
            }

            WitnessDivider()

            formRow("Focus Distance", unit: "m", focus: .focusDistance) {
                TextField(
                    "Focus Distance",
                    value: $draft.focusDistanceM,
                    format: .number.precision(.fractionLength(0...2)),
                    prompt: Text("—").foregroundStyle(WT.inkTertiary)
                )
                .font(.system(size: 14, weight: .regular))
                .monospacedDigit()
                .foregroundStyle(WT.ink)
                .multilineTextAlignment(.trailing)
                .keyboardType(.decimalPad)
                .focused($focusedField, equals: .focusDistance)
                .accessibilityIdentifier("acam.focus_distance")
                .accessibilityLabel("Focus distance in meters")
            }

            WitnessDivider()

            HStack(spacing: 12) {
                Text("Anamorphic Squeeze")
                    .font(.system(size: 14, weight: .regular))
                    .foregroundStyle(WT.ink)
                    .lineLimit(1)

                Spacer(minLength: 8)

                Menu {
                    ForEach(Self.squeezeOptions, id: \.self) { option in
                        let selected = abs(draft.anamorphicSqueeze - option) < 0.005
                        Button {
                            draft.anamorphicSqueeze = option
                            WT.hapticSelect()
                        } label: {
                            if selected {
                                Label(formatSqueeze(option), systemImage: "checkmark")
                            } else {
                                Text(formatSqueeze(option))
                            }
                        }
                    }
                } label: {
                    menuValueLabel(formatSqueeze(draft.anamorphicSqueeze), monospaced: true)
                }
                .accessibilityIdentifier("acam.squeeze")
                .accessibilityLabel("Anamorphic squeeze, \(formatSqueeze(draft.anamorphicSqueeze))")
            }
            .frame(minHeight: 44)
            .padding(.horizontal, 14)

            WitnessDivider()

            let activeND = draft.ndFilter.isEmpty ? "Clear" : draft.ndFilter
            HStack(spacing: 12) {
                Text("ND Filter")
                    .font(.system(size: 14, weight: .regular))
                    .foregroundStyle(WT.ink)
                    .lineLimit(1)

                Spacer(minLength: 8)

                Menu {
                    ForEach(Self.ndOptions, id: \.self) { option in
                        Button {
                            draft.ndFilter = option
                            WT.hapticSelect()
                        } label: {
                            if activeND == option {
                                Label(option, systemImage: "checkmark")
                            } else {
                                Text(option)
                            }
                        }
                    }
                } label: {
                    menuValueLabel(activeND, monospaced: true)
                }
                .accessibilityIdentifier("acam.nd_filter")
                .accessibilityLabel("ND filter, \(activeND)")
            }
            .frame(minHeight: 44)
            .padding(.horizontal, 14)

            WitnessDivider()

            formRow("Diffusion", focus: .diffusion) {
                TextField(
                    "Diffusion",
                    text: $draft.diffusionFilter,
                    prompt: Text("None").foregroundStyle(WT.inkTertiary)
                )
                .font(.system(size: 14, weight: .regular))
                .foregroundStyle(WT.ink)
                .multilineTextAlignment(.trailing)
                .textInputAutocapitalization(.words)
                .autocorrectionDisabled()
                .submitLabel(.done)
                .focused($focusedField, equals: .diffusion)
                .accessibilityIdentifier("acam.diffusion")
                .accessibilityLabel("Diffusion filter")
            }
        }
    }

    // MARK: - 3. Exposure & Format

    private var exposureAndFormatSection: some View {
        WitnessSection(title: "Exposure & Format") {
            HStack(spacing: 8) {
                Text("FPS")
                    .font(.system(size: 14, weight: .regular))
                    .foregroundStyle(WT.ink)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .frame(minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture { focusedField = .fps }

                HStack(spacing: 4) {
                    TextField(
                        "FPS",
                        value: $draft.fps,
                        format: .number.precision(.fractionLength(0...3)),
                        prompt: Text("24").foregroundStyle(WT.inkTertiary)
                    )
                    .font(.system(size: 14, weight: .regular))
                    .monospacedDigit()
                    .foregroundStyle(WT.ink)
                    .multilineTextAlignment(.trailing)
                    .keyboardType(.decimalPad)
                    .focused($focusedField, equals: .fps)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .trailing)
                    .accessibilityIdentifier("acam.fps")
                    .accessibilityLabel("Frame rate in frames per second")

                    Text("fps")
                        .font(.system(size: 13, weight: .regular))
                        .foregroundStyle(WT.inkTertiary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }

                Menu {
                    ForEach(Self.fpsOptions, id: \.self) { option in
                        let selected = abs(draft.fps - option) < 0.001
                        let title = "\(formatFPS(option)) fps"
                        Button {
                            resignFocusedField(focusedField == .fps) {
                                draft.fps = option
                            }
                            WT.hapticSelect()
                        } label: {
                            if selected {
                                Label(title, systemImage: "checkmark")
                            } else {
                                Text(title)
                            }
                        }
                    }
                } label: {
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(WT.inkSecondary)
                        .frame(width: 28, height: 28)
                        .background(WT.elevated, in: Circle())
                        .overlay(
                            Circle()
                                .strokeBorder(WT.hairline, lineWidth: 0.5)
                        )
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityIdentifier("acam.fps_menu")
                .accessibilityLabel("Choose common frame rate")
            }
            .frame(minHeight: 44)
            .padding(.leading, 14)
            .padding(.trailing, 6)

            WitnessDivider()

            formRow("Shutter Angle", unit: "°", focus: .shutterAngle) {
                TextField(
                    "Shutter Angle",
                    value: $draft.shutterAngleDeg,
                    format: .number.precision(.fractionLength(0...2)),
                    prompt: Text("180").foregroundStyle(WT.inkTertiary)
                )
                .font(.system(size: 14, weight: .regular))
                .monospacedDigit()
                .foregroundStyle(WT.ink)
                .multilineTextAlignment(.trailing)
                .keyboardType(.decimalPad)
                .focused($focusedField, equals: .shutterAngle)
                .accessibilityIdentifier("acam.shutter_angle")
                .accessibilityLabel("Shutter angle in degrees")
            }

            WitnessDivider()

            formRow("ISO", focus: .iso) {
                TextField(
                    "ISO",
                    value: $draft.iso,
                    format: .number.grouping(.never),
                    prompt: Text("800").foregroundStyle(WT.inkTertiary)
                )
                .font(.system(size: 14, weight: .regular))
                .monospacedDigit()
                .foregroundStyle(WT.ink)
                .multilineTextAlignment(.trailing)
                .keyboardType(.numberPad)
                .focused($focusedField, equals: .iso)
                .accessibilityIdentifier("acam.iso")
                .accessibilityLabel("ISO")
            }

            WitnessDivider()

            formRow("White Balance", unit: "K", focus: .whiteBalance) {
                TextField(
                    "White Balance",
                    value: $draft.kelvin,
                    format: .number.grouping(.never),
                    prompt: Text("5600").foregroundStyle(WT.inkTertiary)
                )
                .font(.system(size: 14, weight: .regular))
                .monospacedDigit()
                .foregroundStyle(WT.ink)
                .multilineTextAlignment(.trailing)
                .keyboardType(.numberPad)
                .focused($focusedField, equals: .whiteBalance)
                .accessibilityIdentifier("acam.white_balance")
                .accessibilityLabel("White balance in kelvin")
            }

            WitnessDivider()

            formRow("Tint", focus: .tint) {
                TextField(
                    "Tint",
                    value: $draft.tint,
                    format: .number,
                    prompt: Text("0").foregroundStyle(WT.inkTertiary)
                )
                .font(.system(size: 14, weight: .regular))
                .monospacedDigit()
                .foregroundStyle(WT.ink)
                .multilineTextAlignment(.trailing)
                .keyboardType(.numbersAndPunctuation)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.done)
                .focused($focusedField, equals: .tint)
                .accessibilityIdentifier("acam.tint")
                .accessibilityLabel("White balance tint")
            }

            WitnessDivider()

            formRow("Color Space", focus: .colorSpace) {
                TextField(
                    "Color Space",
                    text: $draft.colorSpace,
                    prompt: Text("e.g. ARRI LogC4").foregroundStyle(WT.inkTertiary)
                )
                .font(.system(size: 14, weight: .regular))
                .foregroundStyle(WT.ink)
                .multilineTextAlignment(.trailing)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.done)
                .focused($focusedField, equals: .colorSpace)
                .accessibilityIdentifier("acam.color_space")
                .accessibilityLabel("Color space")
            }

            WitnessDivider()

            formRow("Codec", focus: .codec) {
                TextField(
                    "Codec",
                    text: $draft.codec,
                    prompt: Text("e.g. ProRes 4444").foregroundStyle(WT.inkTertiary)
                )
                .font(.system(size: 14, weight: .regular))
                .foregroundStyle(WT.ink)
                .multilineTextAlignment(.trailing)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.done)
                .focused($focusedField, equals: .codec)
                .accessibilityIdentifier("acam.codec")
                .accessibilityLabel("Codec")
            }
        }
    }

    // MARK: - 4. Position & Rig

    private var positionAndRigSection: some View {
        WitnessSection(title: "Position & Rig") {
            HStack(spacing: 10) {
                Text("Camera Height")
                    .font(.system(size: 14, weight: .regular))
                    .foregroundStyle(WT.ink)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .frame(minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture { focusedField = .cameraHeight }

                HStack(spacing: 4) {
                    TextField(
                        "Camera Height",
                        value: $draft.cameraHeightM,
                        format: .number.precision(.fractionLength(0...2)),
                        prompt: Text("—").foregroundStyle(WT.inkTertiary)
                    )
                    .font(.system(size: 14, weight: .regular))
                    .monospacedDigit()
                    .foregroundStyle(WT.ink)
                    .multilineTextAlignment(.trailing)
                    .keyboardType(.decimalPad)
                    .focused($focusedField, equals: .cameraHeight)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .trailing)
                    .accessibilityIdentifier("acam.camera_height")
                    .accessibilityLabel("Camera height in meters")

                    Text("m")
                        .font(.system(size: 13, weight: .regular))
                        .foregroundStyle(WT.inkTertiary)
                        .fixedSize(horizontal: true, vertical: false)
                }

                inlineFillButton(
                    "Fill from AR",
                    id: "acam.fill_ar",
                    accessibilityLabel: "Fill camera height from AR",
                    available: availableARHeightM != nil,
                    action: fillFromAR
                )
            }
            .frame(minHeight: 44)
            .padding(.horizontal, 14)

            WitnessDivider()

            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Text("Tilt & Roll")
                        .font(.system(size: 14, weight: .regular))
                        .foregroundStyle(WT.ink)
                        .lineLimit(1)

                    Spacer(minLength: 8)

                    inlineFillButton(
                        "Fill from IMU",
                        id: "acam.fill_imu",
                        accessibilityLabel: "Fill tilt and roll from IMU",
                        action: fillFromIMU
                    )
                }
                .frame(minHeight: 44)
                .padding(.horizontal, 14)

                Rectangle()
                    .fill(WT.hairlineSoft)
                    .frame(height: 0.5)
                    .padding(.horizontal, 14)

                HStack(spacing: 0) {
                    angleCell(
                        label: "Tilt",
                        field: .tilt,
                        id: "acam.tilt",
                        accessibilityLabel: "Tilt in degrees"
                    ) {
                        TextField(
                            "Tilt",
                            value: $draft.tiltDeg,
                            format: .number.precision(.fractionLength(0...2)),
                            prompt: Text("—").foregroundStyle(WT.inkTertiary)
                        )
                    }

                    Rectangle()
                        .fill(WT.hairlineSoft)
                        .frame(width: 0.5, height: 24)

                    angleCell(
                        label: "Roll",
                        field: .roll,
                        id: "acam.roll",
                        accessibilityLabel: "Roll in degrees"
                    ) {
                        TextField(
                            "Roll",
                            value: $draft.rollDeg,
                            format: .number.precision(.fractionLength(0...2)),
                            prompt: Text("—").foregroundStyle(WT.inkTertiary)
                        )
                    }
                }
                .frame(minHeight: 44)
            }

            WitnessDivider()

            HStack(spacing: 10) {
                Text("Subject Distance")
                    .font(.system(size: 14, weight: .regular))
                    .foregroundStyle(WT.ink)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .frame(minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture { focusedField = .subjectDistance }

                HStack(spacing: 4) {
                    TextField(
                        "Subject Distance",
                        value: $draft.subjectDistanceM,
                        format: .number.precision(.fractionLength(0...2)),
                        prompt: Text("—").foregroundStyle(WT.inkTertiary)
                    )
                    .font(.system(size: 14, weight: .regular))
                    .monospacedDigit()
                    .foregroundStyle(WT.ink)
                    .multilineTextAlignment(.trailing)
                    .keyboardType(.decimalPad)
                    .focused($focusedField, equals: .subjectDistance)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .trailing)
                    .accessibilityIdentifier("acam.subject_distance")
                    .accessibilityLabel("Subject distance in meters")

                    Text("m")
                        .font(.system(size: 13, weight: .regular))
                        .foregroundStyle(WT.inkTertiary)
                        .fixedSize(horizontal: true, vertical: false)
                }

                inlineFillButton(
                    "Fill",
                    id: "acam.fill_distance",
                    accessibilityLabel: "Fill subject distance from sensor",
                    available: availableSubjectDistanceM != nil,
                    action: fillSubjectDistance
                )
            }
            .frame(minHeight: 44)
            .padding(.horizontal, 14)

            WitnessDivider()

            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Text("Mount Offset")
                        .font(.system(size: 14, weight: .regular))
                        .foregroundStyle(WT.ink)
                        .lineLimit(1)

                    Spacer(minLength: 8)

                    Text("cm · from optical center")
                        .font(.system(size: 12, weight: .regular))
                        .foregroundStyle(WT.inkTertiary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 14)
                .padding(.top, 11)
                .padding(.bottom, 6)

                HStack(spacing: 0) {
                    offsetCell(axis: "X", index: 0, field: .offsetX, id: "acam.offset_x")

                    Rectangle()
                        .fill(WT.hairlineSoft)
                        .frame(width: 0.5, height: 24)

                    offsetCell(axis: "Y", index: 1, field: .offsetY, id: "acam.offset_y")

                    Rectangle()
                        .fill(WT.hairlineSoft)
                        .frame(width: 0.5, height: 24)

                    offsetCell(axis: "Z", index: 2, field: .offsetZ, id: "acam.offset_z")
                }
                .frame(minHeight: 44)
                .padding(.bottom, 2)
            }
        }
    }

    // MARK: - 5. VFX Tasks

    private var vfxTasksSection: some View {
        WitnessSection(title: "VFX Tasks") {
            LazyVGrid(columns: vfxColumns, spacing: 8) {
                ForEach(ACamMetadata.allVFXTags, id: \.self) { tag in
                    let isSelected = draft.vfxTags.contains(tag)
                    Button {
                        toggleVFXTag(tag)
                    } label: {
                        Text(tag)
                            .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                            .foregroundStyle(isSelected ? WT.base : WT.inkSecondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                            .padding(.horizontal, 10)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(
                                isSelected ? WT.ink : WT.base,
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(isSelected ? Color.clear : WT.hairlineSoft, lineWidth: 0.5)
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(ACamPressButtonStyle())
                    .accessibilityIdentifier("acam.vfx.\(sanitizedID(tag))")
                    .accessibilityLabel(tag)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
            .padding(12)
        }
    }

    // MARK: - 6. Notes

    private var notesSection: some View {
        WitnessSection(title: "Notes") {
            TextField(
                "Set notes, lighting, rigging…",
                text: $draft.notes,
                prompt: Text("Set notes, lighting, rigging…").foregroundStyle(WT.inkTertiary),
                axis: .vertical
            )
            .lineLimit(3...6)
            .font(.system(size: 14, weight: .regular))
            .foregroundStyle(WT.ink)
            .focused($focusedField, equals: .notes)
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, minHeight: 88, alignment: .topLeading)
            .background(
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture { focusedField = .notes }
            )
            .accessibilityIdentifier("acam.notes")
            .accessibilityLabel("Notes")
        }
    }

    // MARK: - 7. Attach

    private func attachSection(for candidate: RecordingBundle) -> some View {
        let displayName = bundleDisplayName(candidate)
        return WitnessSection(title: "Attach") {
            Toggle(isOn: $attachToBundle) {
                Text("Attach to \(displayName)")
                    .font(.system(size: 14, weight: .regular))
                    .foregroundStyle(WT.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .toggleStyle(.witness)
            .frame(minHeight: 48)
            .padding(.horizontal, 14)
            .accessibilityIdentifier("acam.attach_toggle")
            .accessibilityLabel("Attach to \(displayName)")
        }
    }

    // MARK: - Row Primitives

    private func formRow<Content: View>(
        _ label: String,
        unit: String? = nil,
        focus: Field? = nil,
        @ViewBuilder content: () -> Content
    ) -> some View {
        HStack(spacing: 12) {
            Text(label)
                .font(.system(size: 14, weight: .regular))
                .foregroundStyle(WT.ink)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .frame(minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture {
                    if let focus {
                        focusedField = focus
                    }
                }

            HStack(spacing: 4) {
                content()
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .trailing)

                if let unit {
                    Text(unit)
                        .font(.system(size: 13, weight: .regular))
                        .foregroundStyle(WT.inkTertiary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if let focus {
                                focusedField = focus
                            }
                        }
                }
            }
        }
        .frame(minHeight: 44)
        .padding(.horizontal, 14)
    }

    private func readoutRow(_ label: String, value: String, id: String) -> some View {
        HStack(spacing: 12) {
            Text(label)
                .font(.system(size: 14, weight: .regular))
                .foregroundStyle(WT.inkSecondary)
                .lineLimit(1)

            Spacer(minLength: 8)

            Text(value)
                .font(.system(size: 14, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(WT.inkSecondary)
                .lineLimit(1)
        }
        .frame(minHeight: 44)
        .padding(.horizontal, 14)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(id)
    }

    private func menuValueLabel(_ value: String, monospaced: Bool) -> some View {
        HStack(spacing: 6) {
            Text(value)
                .font(.system(size: 14, weight: .regular))
                .if(monospaced) { $0.monospacedDigit() }
                .foregroundStyle(WT.ink)
                .lineLimit(1)

            Image(systemName: "chevron.up.chevron.down")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(WT.inkTertiary)
        }
        .frame(minWidth: 72, minHeight: 44, alignment: .trailing)
        .contentShape(Rectangle())
    }

    private func inlineFillButton(
        _ title: String,
        id: String,
        accessibilityLabel: String,
        available: Bool = true,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(available ? WT.ink : WT.inkSecondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 11)
                .frame(height: 28)
                .background(available ? WT.elevated : WT.base, in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(WT.hairline, lineWidth: 0.5)
                )
                .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                .contentShape(Rectangle())
        }
        .buttonStyle(ACamPressButtonStyle())
        .accessibilityIdentifier(id)
        .accessibilityLabel(accessibilityLabel)
    }

    private func angleCell<Content: View>(
        label: String,
        field: Field,
        id: String,
        accessibilityLabel: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        HStack(spacing: 6) {
            Text(label)
                .font(.system(size: 13, weight: .regular))
                .foregroundStyle(WT.inkSecondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
                .onTapGesture { focusedField = field }

            HStack(spacing: 3) {
                content()
                    .font(.system(size: 14, weight: .regular))
                    .monospacedDigit()
                    .foregroundStyle(WT.ink)
                    .multilineTextAlignment(.trailing)
                    .keyboardType(.numbersAndPunctuation)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.done)
                    .focused($focusedField, equals: field)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .trailing)
                    .accessibilityIdentifier(id)
                    .accessibilityLabel(accessibilityLabel)

                Text("°")
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(WT.inkTertiary)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, minHeight: 44)
    }

    private func offsetCell(axis: String, index: Int, field: Field, id: String) -> some View {
        HStack(spacing: 6) {
            Text(axis)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(WT.inkTertiary)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
                .onTapGesture { focusedField = field }

            TextField(
                "Offset \(axis)",
                value: mountOffsetBinding(at: index),
                format: .number.precision(.fractionLength(0...2)),
                prompt: Text("0").foregroundStyle(WT.inkTertiary)
            )
            .font(.system(size: 14, weight: .regular))
            .monospacedDigit()
            .foregroundStyle(WT.ink)
            .multilineTextAlignment(.trailing)
            .keyboardType(.numbersAndPunctuation)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .submitLabel(.done)
            .focused($focusedField, equals: field)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .trailing)
            .accessibilityIdentifier(id)
            .accessibilityLabel("Mount offset \(axis) in centimeters")
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, minHeight: 44)
    }

    // MARK: - Actions & Helpers

    private func resignFocusedField(_ shouldResign: Bool, then mutate: @escaping @MainActor () -> Void) {
        guard shouldResign else {
            mutate()
            return
        }
        focusedField = nil
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        Task { @MainActor in
            mutate()
        }
    }

    private func fillFromAR() {
        guard let height = availableARHeightM else {
            WT.hapticNotify(.warning)
            store.showToast("AR camera height unavailable")
            return
        }
        let value = rounded(height, places: 2)
        resignFocusedField(focusedField == .cameraHeight) {
            draft.cameraHeightM = value
        }
        WT.hapticSelect()
    }

    private func fillFromIMU() {
        let motion = store.meterHub.latestMotion()
        let g = motion.gravity
        let magSq = g.x * g.x + g.y * g.y + g.z * g.z
        guard motion.tHost > 0,
              g.x.isFinite, g.y.isFinite, g.z.isFinite,
              magSq > 1e-6 else {
            WT.hapticNotify(.warning)
            store.showToast("IMU orientation unavailable")
            return
        }

        let gRight: Double
        let gDown: Double
        switch store.interfaceOrientation {
        case .landscapeRight:
            gRight = -g.y
            gDown = -g.x
        case .landscapeLeft:
            gRight = g.y
            gDown = g.x
        case .portraitUpsideDown:
            gRight = -g.x
            gDown = g.y
        default:
            gRight = g.x
            gDown = -g.y
        }

        let horiz = hypot(gRight, gDown)
        let radToDeg = 180.0 / Double.pi
        let roll = horiz >= 0.05 ? atan2(gRight, gDown) * radToDeg : 0
        // +Z points out of the screen; tilting the rear camera (-Z) upward gives g.z > 0.
        let tilt = atan2(g.z, horiz) * radToDeg
        guard tilt.isFinite, roll.isFinite else {
            WT.hapticNotify(.warning)
            store.showToast("IMU orientation unavailable")
            return
        }
        let tiltVal = rounded(tilt, places: 2)
        let rollVal = rounded(roll, places: 2)
        resignFocusedField(focusedField == .tilt || focusedField == .roll) {
            draft.tiltDeg = tiltVal
            draft.rollDeg = rollVal
        }
        WT.hapticSelect()
    }

    private func fillSubjectDistance() {
        guard let distance = availableSubjectDistanceM else {
            WT.hapticNotify(.warning)
            store.showToast("Subject distance unavailable")
            return
        }
        let value = rounded(distance, places: 2)
        resignFocusedField(focusedField == .subjectDistance) {
            draft.subjectDistanceM = value
        }
        WT.hapticSelect()
    }

    private func toggleVFXTag(_ tag: String) {
        withAnimation(WT.motion(WT.spring, reduce: reduceMotion)) {
            if let index = draft.vfxTags.firstIndex(of: tag) {
                draft.vfxTags.remove(at: index)
            } else {
                draft.vfxTags.append(tag)
            }
        }
        WT.hapticSelect()
    }

    private func save() {
        focusedField = nil

        var sanitized = draft
        sanitized.body = draft.body.trimmingCharacters(in: .whitespacesAndNewlines)
        sanitized.lensModel = draft.lensModel.trimmingCharacters(in: .whitespacesAndNewlines)
        sanitized.diffusionFilter = draft.diffusionFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        sanitized.colorSpace = draft.colorSpace.trimmingCharacters(in: .whitespacesAndNewlines)
        sanitized.codec = draft.codec.trimmingCharacters(in: .whitespacesAndNewlines)
        sanitized.notes = draft.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        if sanitized.ndFilter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            sanitized.ndFilter = "Clear"
        }
        sanitized.mountOffsetCM = Self.normalizedOffset(draft.mountOffsetCM)

        let candidate = attachCandidate
        store.backend?.saveACamMetadata(sanitized, attachTo: attachToBundle ? candidate : nil)

        let bodyName = sanitized.body
        let lensName = sanitized.lensModel
        if !bodyName.isEmpty || !lensName.isEmpty {
            store.updateSetup { setup in
                if !bodyName.isEmpty {
                    setup.files.camera = bodyName
                }
                if !lensName.isEmpty {
                    setup.files.lens = lensName
                }
            }
        }

        WT.hapticNotify(.success)
        store.showToast("A-Cam report saved")
        onClose()
    }

    private func isPresetSelected(body: String, sensorWidthMM: Double, sensorHeightMM: Double) -> Bool {
        let currentBody = draft.body.trimmingCharacters(in: .whitespacesAndNewlines)
        return currentBody.caseInsensitiveCompare(body) == .orderedSame
            && abs(draft.sensorWidthMM - sensorWidthMM) < 0.05
            && abs(draft.sensorHeightMM - sensorHeightMM) < 0.05
    }

    private func mountOffsetBinding(at index: Int) -> Binding<Double> {
        Binding(
            get: {
                guard draft.mountOffsetCM.indices.contains(index) else { return 0 }
                return draft.mountOffsetCM[index]
            },
            set: { newValue in
                if draft.mountOffsetCM.count < 3 {
                    draft.mountOffsetCM = Self.normalizedOffset(draft.mountOffsetCM)
                }
                guard draft.mountOffsetCM.indices.contains(index) else { return }
                draft.mountOffsetCM[index] = newValue.isFinite ? newValue : 0
            }
        )
    }

    private static func normalizedOffset(_ values: [Double]) -> [Double] {
        var result = Array(values.prefix(3)).map { $0.isFinite ? ($0 == 0 ? 0 : $0) : 0 }
        if result.count < 3 {
            result.append(contentsOf: repeatElement(0, count: 3 - result.count))
        }
        return result
    }

    private func rounded(_ value: Double, places: Int) -> Double {
        let factor = pow(10.0, Double(places))
        let result = (value * factor).rounded() / factor
        return result == 0 ? 0 : result
    }

    private func formatSqueeze(_ value: Double) -> String {
        let two = (value * 100).rounded() / 100
        if abs(two * 10 - (two * 10).rounded()) < 0.001 {
            return String(format: "%.1f×", two)
        }
        return String(format: "%.2f×", two)
    }

    private func formatFPS(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...3)))
    }

    private func bundleDisplayName(_ bundle: RecordingBundle) -> String {
        if let code = bundle.slateCode, !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return code
        }
        return bundle.name
    }

    private func sanitizedID(_ raw: String) -> String {
        let mapped = raw.lowercased().map { ch -> Character in
            (ch.isASCII && (ch.isLetter || ch.isNumber)) ? ch : "_"
        }
        let collapsed = String(mapped)
            .split(separator: "_", omittingEmptySubsequences: true)
            .joined(separator: "_")
        return collapsed.isEmpty ? "tag" : collapsed
    }
}

private struct ACamPressButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.78 : 1.0)
    }
}

private extension View {
    @ViewBuilder
    func `if`<Transformed: View>(_ condition: Bool, transform: (Self) -> Transformed) -> some View {
        if condition {
            transform(self)
        } else {
            self
        }
    }
}
