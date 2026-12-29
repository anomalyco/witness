import SwiftUI
import UIKit

private enum ACamPage: Hashable {
    case more
}

private enum ACamField: Hashable {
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

/// The few things people really write down about the main camera, with the rest one tap away.
@MainActor
struct ACamSheetView: View {
    let store: WitnessStore
    var attachTarget: RecordingBundle? = nil
    let onClose: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var draft: ACamMetadata
    @State private var attachToBundle: Bool = true
    @FocusState private var focusedField: ACamField?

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

    var body: some View {
        NavigationStack {
            Form {
                ACamMainSection(draft: $draft, focusedField: $focusedField)
                ACamNotesSection(notes: $draft.notes, focusedField: $focusedField)
                ACamMountSection(store: store)
                Section {
                    NavigationLink("More", value: ACamPage.more)
                        .accessibilityIdentifier("acam.more")
                }
                if let candidate = attachCandidate {
                    Section {
                        Toggle(isOn: $attachToBundle) {
                            Text("Add to Last Take")
                            Text(bundleDisplayName(candidate))
                        }
                        .witnessSwitch()
                        .accessibilityIdentifier("acam.attach_toggle")
                    }
                }
            }
            .navigationDestination(for: ACamPage.self) { _ in
                ACamMoreView(store: store, draft: $draft)
            }
            .witnessSheetForm()
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("A-Cam Notes")
            .navigationBarTitleDisplayMode(.inline)
            .containerBackground(.clear, for: .navigation)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark", action: onClose)
                        .accessibilityIdentifier("acam.close")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save)
                        .accessibilityIdentifier("acam.save")
                }
                keyboardDone($focusedField)
            }
        }
        .tint(WT.ink)
        .animation(WT.motion(WT.quick, reduce: reduceMotion), value: store.setup.beside)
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

        WT.hapticNotify(.success)
        store.showToast("A-Cam notes saved")
        onClose()
    }

    private func bundleDisplayName(_ bundle: RecordingBundle) -> String {
        if let code = bundle.slateCode, !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return code
        }
        return bundle.name
    }

    fileprivate static func normalizedOffset(_ values: [Double]) -> [Double] {
        var result = Array(values.prefix(3)).map { $0.isFinite ? ($0 == 0 ? 0 : $0) : 0 }
        if result.count < 3 {
            result.append(contentsOf: repeatElement(0, count: 3 - result.count))
        }
        return result
    }
}

// MARK: - First Page

@MainActor
private struct ACamMainSection: View {
    @Binding var draft: ACamMetadata
    let focusedField: FocusState<ACamField?>.Binding

    private static let presetFields: Set<ACamField> = [
        .body, .sensorWidth, .sensorHeight, .colorSpace, .codec, .iso
    ]

    var body: some View {
        Section {
            LabeledContent("Body") {
                HStack(spacing: 8) {
                    ACamTextInput(
                        prompt: "Camera", text: $draft.body,
                        field: .body, focusedField: focusedField, id: "acam.body"
                    )
                    Menu {
                        ForEach(ACamMetadata.presets) { preset in
                            Button(preset.body) { apply(preset) }
                                .accessibilityIdentifier("acam.preset.\(preset.id)")
                        }
                    } label: {
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.footnote.weight(.semibold))
                            .frame(minWidth: 28, minHeight: 32)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Choose a camera")
                    .accessibilityIdentifier("acam.presets")
                }
            }
            LabeledContent("Lens") {
                ACamTextInput(
                    prompt: "Cooke S4/i", text: $draft.lensModel,
                    field: .lensModel, focusedField: focusedField, id: "acam.lens_model"
                )
            }
            ACamDoubleRow(
                title: "Focal Length", unit: "mm", value: $draft.focalLengthMM,
                field: .focalLength, focusedField: focusedField, id: "acam.focal_length"
            )
            ACamDoubleRow(
                title: "Stop", prefix: "T", value: $draft.tStop,
                field: .tStop, focusedField: focusedField, id: "acam.t_stop"
            )
        }
    }

    private func apply(_ preset: ACamMetadata.Preset) {
        resignFocusedField(focusedField, ifIn: Self.presetFields) {
            draft.body = preset.body
            draft.sensorWidthMM = preset.sensorW
            draft.sensorHeightMM = preset.sensorH
            draft.colorSpace = preset.colorSpace
            draft.codec = preset.codec
            draft.iso = preset.baseISO
        }
        WT.hapticSelect()
    }
}

@MainActor
private struct ACamNotesSection: View {
    @Binding var notes: String
    let focusedField: FocusState<ACamField?>.Binding

    var body: some View {
        Section("Notes") {
            TextField("Lighting, rigging, anything to remember", text: $notes, axis: .vertical)
                .lineLimit(3...6)
                .focused(focusedField, equals: .notes)
                .accessibilityLabel("Notes")
                .accessibilityIdentifier("acam.notes")
        }
    }
}

@MainActor
private struct ACamMountSection: View {
    let store: WitnessStore

    var body: some View {
        Section {
            Toggle("Mounted on Another Camera", isOn: Binding(
                get: { store.setup.beside },
                set: { on in store.updateSetup { $0.main = on ? .other : .phone } }
            ))
            .witnessSwitch()
            .accessibilityIdentifier("acam.mounted")

            let lenses = store.gear.names(front: false)
            if store.setup.beside, lenses.count > 1 {
                Picker("iPhone Lens", selection: Binding(
                    get: { store.setup.room.lens },
                    set: { setRoomLens($0) }
                )) {
                    ForEach(lenses, id: \.self) { lens in
                        Text([WT.lensDisplayName(lens), store.gear.zoom(lens)].compactMap(\.self).joined(separator: ", ")).tag(lens)
                    }
                }
                .tint(.secondary)
                .accessibilityIdentifier("acam.room_lens")
            }
        } footer: {
            if store.setup.beside {
                Text("This iPhone films the room while your main camera films the shot.")
            }
        }
        .disabled(store.phase.isBusy)
    }

    private func setRoomLens(_ lens: String) {
        store.updateSetup { setup in
            setup.room.lens = lens
            let formats = store.gear.formats(setup, \.room)
            if !formats.isEmpty { setup.room = Gear.nearest(formats, setup.room) }
        }
    }
}

// MARK: - More

@MainActor
private struct ACamMoreView: View {
    let store: WitnessStore
    @Binding var draft: ACamMetadata
    @FocusState private var focusedField: ACamField?

    var body: some View {
        Form {
            ACamLensSection(draft: $draft, focusedField: $focusedField)
            ACamExposureSection(draft: $draft, focusedField: $focusedField)
            ACamFormatSection(draft: $draft, focusedField: $focusedField)
            ACamSensorSection(draft: $draft, focusedField: $focusedField)
            ACamPositionSection(store: store, draft: $draft, focusedField: $focusedField)
            ACamMountOffsetSection(offset: $draft.mountOffsetCM, focusedField: $focusedField)
            ACamVFXTagsSection(tags: $draft.vfxTags)
        }
        .monospacedDigit()
        .witnessSheetForm()
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("More")
        .navigationBarTitleDisplayMode(.inline)
        .containerBackground(.clear, for: .navigation)
        .toolbar { keyboardDone($focusedField) }
    }
}

@MainActor
private struct ACamLensSection: View {
    @Binding var draft: ACamMetadata
    let focusedField: FocusState<ACamField?>.Binding

    private static let squeezeOptions: [Double] = [
        1.0, 1.33, 1.5, 1.6, 1.8, 2.0
    ]

    private static let ndOptions: [String] = [
        "Clear", "ND 0.3", "ND 0.6", "ND 0.9", "ND 1.2",
        "ND 1.5", "ND 1.8", "ND 2.1", "ND 2.4", "VND"
    ]

    var body: some View {
        Section("Lens") {
            ACamDoubleRow(
                title: "Focus Distance", unit: "m", value: $draft.focusDistanceM,
                field: .focusDistance, focusedField: focusedField, id: "acam.focus_distance"
            )
            Picker("Anamorphic Squeeze", selection: $draft.anamorphicSqueeze) {
                ForEach(options(Self.squeezeOptions, including: draft.anamorphicSqueeze), id: \.self) {
                    Text(formatSqueeze($0)).tag($0)
                }
            }
            .tint(.secondary)
            .accessibilityIdentifier("acam.squeeze")
            Picker("ND Filter", selection: Binding(
                get: { draft.ndFilter.isEmpty ? "Clear" : draft.ndFilter },
                set: { draft.ndFilter = $0 }
            )) {
                ForEach(options(Self.ndOptions, including: draft.ndFilter.isEmpty ? "Clear" : draft.ndFilter), id: \.self) {
                    Text($0).tag($0)
                }
            }
            .tint(.secondary)
            .accessibilityIdentifier("acam.nd_filter")
            LabeledContent("Diffusion") {
                ACamTextInput(
                    prompt: "None", text: $draft.diffusionFilter,
                    field: .diffusion, focusedField: focusedField, id: "acam.diffusion"
                )
            }
        }
    }

    private func formatSqueeze(_ value: Double) -> String {
        let two = (value * 100).rounded() / 100
        if abs(two * 10 - (two * 10).rounded()) < 0.001 {
            return String(format: "%.1f×", two)
        }
        return String(format: "%.2f×", two)
    }
}

@MainActor
private struct ACamExposureSection: View {
    @Binding var draft: ACamMetadata
    let focusedField: FocusState<ACamField?>.Binding

    private static let fpsOptions: [Double] = [
        23.976, 24, 25, 29.97, 30, 48, 50, 60, 120
    ]

    var body: some View {
        Section("Exposure") {
            Picker("Frame Rate", selection: $draft.fps) {
                ForEach(options(Self.fpsOptions, including: draft.fps), id: \.self) {
                    Text("\(formatFPS($0)) fps").tag($0)
                }
            }
            .tint(.secondary)
            .accessibilityIdentifier("acam.fps")
            ACamDoubleRow(
                title: "Shutter Angle", unit: "°", value: $draft.shutterAngleDeg,
                field: .shutterAngle, focusedField: focusedField, id: "acam.shutter_angle"
            )
            ACamIntRow(
                title: "ISO", value: $draft.iso,
                field: .iso, focusedField: focusedField, id: "acam.iso"
            )
            ACamIntRow(
                title: "White Balance", unit: "K", value: $draft.kelvin,
                field: .whiteBalance, focusedField: focusedField, id: "acam.white_balance"
            )
            ACamIntRow(
                title: "Tint", value: $draft.tint,
                field: .tint, focusedField: focusedField, keyboard: .numbersAndPunctuation, id: "acam.tint"
            )
        }
    }

    private func formatFPS(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...3)))
    }
}

@MainActor
private struct ACamFormatSection: View {
    @Binding var draft: ACamMetadata
    let focusedField: FocusState<ACamField?>.Binding

    var body: some View {
        Section("Format") {
            LabeledContent("Color") {
                ACamTextInput(
                    prompt: "ARRI LogC4", text: $draft.colorSpace,
                    field: .colorSpace, focusedField: focusedField, id: "acam.color_space"
                )
            }
            LabeledContent("Codec") {
                ACamTextInput(
                    prompt: "ProRes 4444", text: $draft.codec,
                    field: .codec, focusedField: focusedField, id: "acam.codec"
                )
            }
        }
    }
}

@MainActor
private struct ACamSensorSection: View {
    @Binding var draft: ACamMetadata
    let focusedField: FocusState<ACamField?>.Binding

    var body: some View {
        Section("Sensor") {
            ACamDoubleRow(
                title: "Width", unit: "mm", value: $draft.sensorWidthMM,
                field: .sensorWidth, focusedField: focusedField, id: "acam.sensor_width"
            )
            ACamDoubleRow(
                title: "Height", unit: "mm", value: $draft.sensorHeightMM,
                field: .sensorHeight, focusedField: focusedField, id: "acam.sensor_height"
            )
            LabeledContent("Crop", value: cropFactorText)
                .accessibilityIdentifier("acam.crop_factor")
            LabeledContent("Full-Frame Equivalent", value: equivalentFocalText)
                .accessibilityIdentifier("acam.focal_eq")
        }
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
        return String(format: "%.2f×", crop)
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
}

@MainActor
private struct ACamPositionSection: View {
    let store: WitnessStore
    @Binding var draft: ACamMetadata
    let focusedField: FocusState<ACamField?>.Binding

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

    var body: some View {
        Section {
            ACamOptionalDoubleRow(
                title: "Camera Height", unit: "m", value: $draft.cameraHeightM,
                field: .cameraHeight, focusedField: focusedField, id: "acam.camera_height"
            )
            ACamOptionalDoubleRow(
                title: "Tilt", unit: "°", value: $draft.tiltDeg,
                field: .tilt, focusedField: focusedField, id: "acam.tilt"
            )
            ACamOptionalDoubleRow(
                title: "Roll", unit: "°", value: $draft.rollDeg,
                field: .roll, focusedField: focusedField, id: "acam.roll"
            )
            ACamOptionalDoubleRow(
                title: "Subject Distance", unit: "m", value: $draft.subjectDistanceM,
                field: .subjectDistance, focusedField: focusedField, id: "acam.subject_distance"
            )
            Menu("Fill In from This iPhone") {
                Button("Camera Height", action: fillFromAR)
                    .disabled(availableARHeightM == nil)
                    .accessibilityIdentifier("acam.fill_ar")
                Button("Tilt and Roll", action: fillFromIMU)
                    .accessibilityIdentifier("acam.fill_imu")
                Button("Subject Distance", action: fillSubjectDistance)
                    .disabled(availableSubjectDistanceM == nil)
                    .accessibilityIdentifier("acam.fill_distance")
            }
            .accessibilityIdentifier("acam.fill")
        } header: {
            Text("Position")
        }
    }

    private func fillFromAR() {
        guard let height = availableARHeightM else {
            WT.hapticNotify(.warning)
            store.showToast("Turn on 3D Tracking to measure the height")
            return
        }
        let value = rounded(height, places: 2)
        resignFocusedField(focusedField, ifIn: [.cameraHeight]) {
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
            store.showToast("This iPhone’s angle isn’t available")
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
            store.showToast("This iPhone’s angle isn’t available")
            return
        }
        let tiltVal = rounded(tilt, places: 2)
        let rollVal = rounded(roll, places: 2)
        resignFocusedField(focusedField, ifIn: [.tilt, .roll]) {
            draft.tiltDeg = tiltVal
            draft.rollDeg = rollVal
        }
        WT.hapticSelect()
    }

    private func fillSubjectDistance() {
        guard let distance = availableSubjectDistanceM else {
            WT.hapticNotify(.warning)
            store.showToast("The distance isn’t available")
            return
        }
        let value = rounded(distance, places: 2)
        resignFocusedField(focusedField, ifIn: [.subjectDistance]) {
            draft.subjectDistanceM = value
        }
        WT.hapticSelect()
    }

    private func rounded(_ value: Double, places: Int) -> Double {
        let factor = pow(10.0, Double(places))
        let result = (value * factor).rounded() / factor
        return result == 0 ? 0 : result
    }
}

@MainActor
private struct ACamMountOffsetSection: View {
    @Binding var offset: [Double]
    let focusedField: FocusState<ACamField?>.Binding

    var body: some View {
        Section {
            ACamDoubleRow(
                title: "Side (X)", unit: "cm", value: mountOffsetBinding(at: 0),
                field: .offsetX, focusedField: focusedField, keyboard: .numbersAndPunctuation, id: "acam.offset_x"
            )
            ACamDoubleRow(
                title: "Height (Y)", unit: "cm", value: mountOffsetBinding(at: 1),
                field: .offsetY, focusedField: focusedField, keyboard: .numbersAndPunctuation, id: "acam.offset_y"
            )
            ACamDoubleRow(
                title: "Depth (Z)", unit: "cm", value: mountOffsetBinding(at: 2),
                field: .offsetZ, focusedField: focusedField, keyboard: .numbersAndPunctuation, id: "acam.offset_z"
            )
        } header: {
            Text("iPhone mount")
        } footer: {
            Text("Measured from the center of your main camera’s lens.")
        }
    }

    private func mountOffsetBinding(at index: Int) -> Binding<Double> {
        Binding(
            get: {
                guard offset.indices.contains(index) else { return 0 }
                return offset[index]
            },
            set: { newValue in
                if offset.count < 3 {
                    offset = ACamSheetView.normalizedOffset(offset)
                }
                guard offset.indices.contains(index) else { return }
                offset[index] = newValue.isFinite ? newValue : 0
            }
        )
    }
}

@MainActor
private struct ACamVFXTagsSection: View {
    @Binding var tags: [String]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Section("VFX work") {
            ForEach(ACamMetadata.allVFXTags, id: \.self) { tag in
                let isOn = tags.contains(tag)
                Button {
                    toggleVFXTag(tag)
                } label: {
                    HStack {
                        Text(Self.tagName(tag))
                        Spacer()
                        if isOn { Image(systemName: "checkmark").fontWeight(.semibold) }
                    }
                    .contentShape(Rectangle())
                }
                .foregroundStyle(.primary)
                .accessibilityAddTraits(isOn ? .isSelected : [])
                .accessibilityIdentifier("acam.vfx.\(sanitizedID(tag))")
            }
        }
    }

    /// Full words on screen. The saved tags stay as they were.
    private static func tagName(_ tag: String) -> String {
        switch tag {
        case "Set Ext": "Set extension"
        case "Clean Up": "Cleanup"
        case "CG Char": "CG character"
        case "Screen Rep": "Screen replacement"
        case "3DGS": "Gaussian splat"
        default: tag
        }
    }

    private func toggleVFXTag(_ tag: String) {
        withAnimation(WT.motion(WT.spring, reduce: reduceMotion)) {
            if let index = tags.firstIndex(of: tag) {
                tags.remove(at: index)
            } else {
                tags.append(tag)
            }
        }
        WT.hapticSelect()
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

// MARK: - Rows

@MainActor
private struct ACamTextInput: View {
    let prompt: String
    @Binding var text: String
    let field: ACamField
    let focusedField: FocusState<ACamField?>.Binding
    let id: String

    var body: some View {
        TextField(prompt, text: $text)
            .foregroundStyle(.primary)
            .multilineTextAlignment(.trailing)
            .autocorrectionDisabled()
            .submitLabel(.done)
            .focused(focusedField, equals: field)
            .accessibilityIdentifier(id)
    }
}

@MainActor
private struct ACamDoubleRow: View {
    let title: String
    var prefix: String = ""
    var unit: String = ""
    @Binding var value: Double
    let field: ACamField
    let focusedField: FocusState<ACamField?>.Binding
    var keyboard: UIKeyboardType = .decimalPad
    let id: String

    var body: some View {
        ACamNumberRow(
            title: title, prefix: prefix, unit: unit, keyboard: keyboard,
            field: field, focusedField: focusedField, id: id
        ) {
            TextField(title, value: $value, format: .number.precision(.fractionLength(0...2)), prompt: Text("0"))
        }
    }
}

@MainActor
private struct ACamIntRow: View {
    let title: String
    var unit: String = ""
    @Binding var value: Int
    let field: ACamField
    let focusedField: FocusState<ACamField?>.Binding
    var keyboard: UIKeyboardType = .numberPad
    let id: String

    var body: some View {
        ACamNumberRow(
            title: title, unit: unit, keyboard: keyboard,
            field: field, focusedField: focusedField, id: id
        ) {
            TextField(title, value: $value, format: .number.grouping(.never), prompt: Text("0"))
        }
    }
}

@MainActor
private struct ACamOptionalDoubleRow: View {
    let title: String
    let unit: String
    @Binding var value: Double?
    let field: ACamField
    let focusedField: FocusState<ACamField?>.Binding
    let id: String

    var body: some View {
        ACamNumberRow(
            title: title, unit: unit, keyboard: .numbersAndPunctuation,
            field: field, focusedField: focusedField, id: id
        ) {
            TextField(title, value: $value, format: .number.precision(.fractionLength(0...2)), prompt: Text("—"))
        }
    }
}

@MainActor
private struct ACamNumberRow<Input: View>: View {
    let title: String
    var prefix: String = ""
    let unit: String
    let keyboard: UIKeyboardType
    let field: ACamField
    let focusedField: FocusState<ACamField?>.Binding
    let id: String
    @ViewBuilder let input: () -> Input

    var body: some View {
        LabeledContent(title) {
            HStack(spacing: 4) {
                Spacer(minLength: 0)
                if !prefix.isEmpty { Text(prefix) }
                input()
                    .monospacedDigit()
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.trailing)
                    .keyboardType(keyboard)
                    .submitLabel(.done)
                    .focused(focusedField, equals: field)
                    .fixedSize(horizontal: !prefix.isEmpty, vertical: false)
                    .accessibilityLabel(title)
                    .accessibilityIdentifier(id)
                if !unit.isEmpty { Text(unit) }
            }
            .contentShape(Rectangle())
            .onTapGesture { focusedField.wrappedValue = field }
        }
    }
}

// MARK: - Shared Helpers

@MainActor
private func keyboardDone(_ focusedField: FocusState<ACamField?>.Binding) -> some ToolbarContent {
    ToolbarItemGroup(placement: .keyboard) {
        Spacer()
        Button("Done") { focusedField.wrappedValue = nil }
            .fontWeight(.semibold)
            .accessibilityIdentifier("acam.keyboard_done")
    }
}

@MainActor
private func resignFocusedField(
    _ focusedField: FocusState<ACamField?>.Binding,
    ifIn fields: Set<ACamField>,
    then mutate: @escaping @MainActor () -> Void
) {
    guard let field = focusedField.wrappedValue, fields.contains(field) else {
        mutate()
        return
    }
    focusedField.wrappedValue = nil
    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    Task { @MainActor in
        mutate()
    }
}

/// Keeps a value typed in an older version from disappearing out of its menu.
private func options<Value: Hashable>(_ list: [Value], including current: Value) -> [Value] {
    list.contains(current) ? list : [current] + list
}
