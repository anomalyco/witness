import SwiftUI
import UIKit

/// The few things people really write down about the main camera, with the rest one tap away.
@MainActor
struct ACamSheetView: View {
    let store: WitnessStore
    var attachTarget: RecordingBundle? = nil
    let onClose: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var draft: ACamMetadata
    @State private var attachToBundle: Bool = true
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

    var body: some View {
        NavigationStack {
            Form {
                mainSection
                notesSection
                mountSection
                Section {
                    NavigationLink("More") { morePage }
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
                keyboardDone
            }
        }
        .tint(WT.ink)
        .animation(WT.motion(WT.quick, reduce: reduceMotion), value: store.setup.beside)
    }

    private var keyboardDone: some ToolbarContent {
        ToolbarItemGroup(placement: .keyboard) {
            Spacer()
            Button("Done") { focusedField = nil }
                .fontWeight(.semibold)
                .accessibilityIdentifier("acam.keyboard_done")
        }
    }

    // MARK: - First Page

    private var mainSection: some View {
        Section {
            LabeledContent("Body") {
                HStack(spacing: 8) {
                    input("Camera", text: $draft.body, field: .body, id: "acam.body")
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
                input("Cooke S4/i", text: $draft.lensModel, field: .lensModel, id: "acam.lens_model")
            }
            number("Focal Length", unit: "mm", value: $draft.focalLengthMM, field: .focalLength, id: "acam.focal_length")
            number("Stop", prefix: "T", value: $draft.tStop, field: .tStop, id: "acam.t_stop")
        }
    }

    private var notesSection: some View {
        Section("Notes") {
            TextField("Lighting, rigging, anything to remember", text: $draft.notes, axis: .vertical)
                .lineLimit(3...6)
                .focused($focusedField, equals: .notes)
                .accessibilityLabel("Notes")
                .accessibilityIdentifier("acam.notes")
        }
    }

    private var mountSection: some View {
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

    private func apply(_ preset: ACamMetadata.Preset) {
        resignFocusedField(focusedField.map(Self.presetFields.contains) ?? false) {
            draft.body = preset.body
            draft.sensorWidthMM = preset.sensorW
            draft.sensorHeightMM = preset.sensorH
            draft.colorSpace = preset.colorSpace
            draft.codec = preset.codec
            draft.iso = preset.baseISO
        }
        WT.hapticSelect()
    }

    // MARK: - More

    private var morePage: some View {
        Form {
            Section("Lens") {
                number("Focus Distance", unit: "m", value: $draft.focusDistanceM, field: .focusDistance, id: "acam.focus_distance")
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
                    input("None", text: $draft.diffusionFilter, field: .diffusion, id: "acam.diffusion")
                }
            }

            Section("Exposure") {
                Picker("Frame Rate", selection: $draft.fps) {
                    ForEach(options(Self.fpsOptions, including: draft.fps), id: \.self) {
                        Text("\(formatFPS($0)) fps").tag($0)
                    }
                }
                .tint(.secondary)
                .accessibilityIdentifier("acam.fps")
                number("Shutter Angle", unit: "°", value: $draft.shutterAngleDeg, field: .shutterAngle, id: "acam.shutter_angle")
                whole("ISO", value: $draft.iso, field: .iso, id: "acam.iso")
                whole("White Balance", unit: "K", value: $draft.kelvin, field: .whiteBalance, id: "acam.white_balance")
                whole("Tint", value: $draft.tint, field: .tint, keyboard: .numbersAndPunctuation, id: "acam.tint")
            }

            Section("Format") {
                LabeledContent("Color") {
                    input("ARRI LogC4", text: $draft.colorSpace, field: .colorSpace, id: "acam.color_space")
                }
                LabeledContent("Codec") {
                    input("ProRes 4444", text: $draft.codec, field: .codec, id: "acam.codec")
                }
            }

            Section("Sensor") {
                number("Width", unit: "mm", value: $draft.sensorWidthMM, field: .sensorWidth, id: "acam.sensor_width")
                number("Height", unit: "mm", value: $draft.sensorHeightMM, field: .sensorHeight, id: "acam.sensor_height")
                LabeledContent("Crop", value: cropFactorText)
                    .accessibilityIdentifier("acam.crop_factor")
                LabeledContent("Full-Frame Equivalent", value: equivalentFocalText)
                    .accessibilityIdentifier("acam.focal_eq")
            }

            Section {
                optional("Camera Height", unit: "m", value: $draft.cameraHeightM, field: .cameraHeight, id: "acam.camera_height")
                optional("Tilt", unit: "°", value: $draft.tiltDeg, field: .tilt, id: "acam.tilt")
                optional("Roll", unit: "°", value: $draft.rollDeg, field: .roll, id: "acam.roll")
                optional("Subject Distance", unit: "m", value: $draft.subjectDistanceM, field: .subjectDistance, id: "acam.subject_distance")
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

            Section {
                number("Side (X)", unit: "cm", value: mountOffsetBinding(at: 0), field: .offsetX, keyboard: .numbersAndPunctuation, id: "acam.offset_x")
                number("Height (Y)", unit: "cm", value: mountOffsetBinding(at: 1), field: .offsetY, keyboard: .numbersAndPunctuation, id: "acam.offset_y")
                number("Depth (Z)", unit: "cm", value: mountOffsetBinding(at: 2), field: .offsetZ, keyboard: .numbersAndPunctuation, id: "acam.offset_z")
            } header: {
                Text("iPhone mount")
            } footer: {
                Text("Measured from the center of your main camera’s lens.")
            }

            Section("VFX work") {
                ForEach(ACamMetadata.allVFXTags, id: \.self) { tag in
                    let isOn = draft.vfxTags.contains(tag)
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
        .monospacedDigit()
        .witnessSheetForm()
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("More")
        .navigationBarTitleDisplayMode(.inline)
        .containerBackground(.clear, for: .navigation)
        .toolbar { keyboardDone }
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

    // MARK: - Rows

    private func input(_ prompt: String, text: Binding<String>, field: Field, id: String) -> some View {
        TextField(prompt, text: text)
            .foregroundStyle(.primary)
            .multilineTextAlignment(.trailing)
            .autocorrectionDisabled()
            .submitLabel(.done)
            .focused($focusedField, equals: field)
            .accessibilityIdentifier(id)
    }

    private func number(
        _ title: String, prefix: String = "", unit: String = "", value: Binding<Double>,
        field: Field, keyboard: UIKeyboardType = .decimalPad, id: String
    ) -> some View {
        numberRow(title, prefix: prefix, unit: unit, keyboard: keyboard, field: field, id: id) {
            TextField(title, value: value, format: .number.precision(.fractionLength(0...2)), prompt: Text("0"))
        }
    }

    private func whole(
        _ title: String, unit: String = "", value: Binding<Int>,
        field: Field, keyboard: UIKeyboardType = .numberPad, id: String
    ) -> some View {
        numberRow(title, unit: unit, keyboard: keyboard, field: field, id: id) {
            TextField(title, value: value, format: .number.grouping(.never), prompt: Text("0"))
        }
    }

    private func optional(_ title: String, unit: String, value: Binding<Double?>, field: Field, id: String) -> some View {
        numberRow(title, unit: unit, keyboard: .numbersAndPunctuation, field: field, id: id) {
            TextField(title, value: value, format: .number.precision(.fractionLength(0...2)), prompt: Text("—"))
        }
    }

    private func numberRow<Input: View>(
        _ title: String, prefix: String = "", unit: String, keyboard: UIKeyboardType,
        field: Field, id: String, @ViewBuilder input: () -> Input
    ) -> some View {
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
                    .focused($focusedField, equals: field)
                    .fixedSize(horizontal: !prefix.isEmpty, vertical: false)
                    .accessibilityLabel(title)
                    .accessibilityIdentifier(id)
                if !unit.isEmpty { Text(unit) }
            }
            .contentShape(Rectangle())
            .onTapGesture { focusedField = field }
        }
    }

    /// Keeps a value typed in an older version from disappearing out of its menu.
    private func options<Value: Hashable>(_ list: [Value], including current: Value) -> [Value] {
        list.contains(current) ? list : [current] + list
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
            store.showToast("Turn on 3D Tracking to measure the height")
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
        resignFocusedField(focusedField == .tilt || focusedField == .roll) {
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

        WT.hapticNotify(.success)
        store.showToast("A-Cam notes saved")
        onClose()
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
