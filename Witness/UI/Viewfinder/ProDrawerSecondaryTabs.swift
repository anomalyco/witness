import SwiftUI

// MARK: - 4. Pro Drawer: Audio Tab

struct ProDrawerAudioTab: View {
    let store: WitnessStore
    let router: WitnessRouter

    var body: some View {
        let snd = store.setup.sound
        let route = store.audioRoute
        let isARFilm = store.vfIsARFilmActive

        VStack(alignment: .leading, spacing: 14) {
            if route.activeMicMode == "voiceIsolation" {
                HStack(spacing: 8) {
                    Circle().fill(WT.warn).frame(width: 6, height: 6)
                    Text("Voice Isolation is active and alters room sound.")
                        .font(.system(size: 12.5))
                        .foregroundStyle(WT.ink)
                    Spacer(minLength: 4)
                    Button {
                        store.backend?.showSystemMicModePicker()
                    } label: {
                        Text("Mic Modes")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(WT.base)
                            .padding(.horizontal, 10)
                            .frame(minHeight: 30)
                            .background(WT.ink, in: .capsule)
                            .frame(minHeight: WT.hitMin)
                    }
                    .buttonStyle(WitnessPressStyle())
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .background(WT.warn.opacity(0.08), in: RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous)
                        .strokeBorder(WT.warn.opacity(0.28), lineWidth: 0.75)
                }
            }

            WitnessSection(
                title: "Routing",
                footer: isARFilm ? "ARKit owns capture and records mono audio while Live ARKit Tracking is on. Routing options apply when tracking is off." : nil
            ) {
                AudioInputPickerButton(title: "Audio Input", currentInput: route.inputName) {
                    store.backend?.refreshAudioRoute()
                }
                .frame(minHeight: 48)

                WitnessDivider()
                Group {
                    HStack {
                        Text("Strategy")
                            .font(.system(size: 15))
                            .foregroundStyle(WT.ink)
                        Spacer()
                        Menu {
                            ForEach(Setup.Sound.Strategy.allCases, id: \.self) { st in
                                Button {
                                    store.updateSetup { $0.sound.strategy = st }
                                } label: {
                                    if snd.strategy == st {
                                        Label(strategyLabel(st), systemImage: "checkmark")
                                    } else {
                                        Text(strategyLabel(st))
                                    }
                                }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text(strategyLabel(snd.strategy))
                                    .font(.system(size: 14, weight: .medium))
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.system(size: 11, weight: .semibold))
                            }
                            .foregroundStyle(WT.inkSecondary)
                            .frame(minHeight: WT.hitMin)
                        }
                        .accessibilityIdentifier("pro.audio.strategy")
                    }
                    .padding(.horizontal, 14)
                    .frame(minHeight: WT.rowHeight)

                    WitnessDivider()
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Mic Direction")
                            .font(.system(size: 13))
                            .foregroundStyle(WT.inkSecondary)
                        WitnessSegmentedBar(
                            items: Setup.Sound.Side.allCases,
                            selection: Binding(
                                get: { snd.side },
                                set: { v in store.updateSetup { $0.sound.side = v } }
                            ),
                            label: {
                                switch $0 {
                                case .me: "Front"
                                case .room: "Back"
                                case .around: "Omni"
                                case .bottom: "Bottom"
                                }
                            },
                            idPrefix: "pro.audio.side",
                            compact: true
                        )
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)

                    WitnessDivider()
                    if route.supportedPolarPatterns.isEmpty {
                        WitnessValueRow(title: "Polar Pattern", value: "Fixed by iOS")
                    } else {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Polar Pattern")
                                .font(.system(size: 13))
                                .foregroundStyle(WT.inkSecondary)
                            WitnessSegmentedBar(
                                items: route.supportedPolarPatterns,
                                selection: Binding(
                                    get: { snd.polar },
                                    set: { p in
                                        store.updateSetup { $0.sound.polar = p }
                                        store.backend?.setAudioPolarPattern(p)
                                    }
                                ),
                                label: {
                                    switch $0 {
                                    case .cardioid: "Cardioid"
                                    case .subcardioid: "Sub"
                                    case .omnidirectional: "Omni"
                                    case .stereo: "Stereo"
                                    }
                                },
                                idPrefix: "pro.audio.polar",
                                compact: true
                            )
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                    }
                }
                .disabled(isARFilm)
                .opacity(isARFilm ? 0.5 : 1.0)

                WitnessDivider()
                if route.isInputGainSettable {
                    let g = snd.inputGain >= 0 ? snd.inputGain : Double(route.inputGain)
                    WitnessSliderRow(
                        title: "Input Gain",
                        valueText: WT.percentString(g),
                        value: Binding(
                            get: { g },
                            set: { v in
                                store.updateSetup { $0.sound.inputGain = v }
                                store.backend?.setInputGain(Float(v))
                            }
                        ),
                        range: 0...1,
                        step: 0.01,
                        accessibilityID: "pro.audio.gain"
                    )
                } else {
                    WitnessValueRow(title: "Input Gain", value: "Fixed by iOS")
                }

                WitnessDivider()
                Button {
                    store.backend?.showSystemMicModePicker()
                } label: {
                    HStack {
                        Text("Open Mic Modes")
                            .font(.system(size: 15))
                            .foregroundStyle(WT.ink)
                        Spacer()
                        Text(micModeLabel(route.activeMicMode))
                            .font(.system(size: 13.5))
                            .foregroundStyle(WT.inkSecondary)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(WT.inkTertiary)
                    }
                    .padding(.horizontal, 14)
                    .frame(minHeight: WT.rowHeight)
                    .contentShape(Rectangle())
                }
                .buttonStyle(WitnessPressStyle())
                .accessibilityIdentifier("pro.audio.mic_modes")
            }

            WitnessSection(
                title: "Recording & Stems",
                footer: isARFilm ? "Multi-channel audio, FOA, and wind removal are unavailable during Live ARKit Tracking." : nil
            ) {
                Toggle("Dual-Mic (Front + Back)", isOn: Binding(
                    get: { snd.both },
                    set: { v in store.updateSetup { $0.sound.both = v } }
                ))
                .toggleStyle(.witness)
                .padding(.horizontal, 14)
                .disabled(isARFilm)
                .opacity(isARFilm ? 0.5 : 1.0)

                WitnessDivider()
                Toggle("Save 24-bit WAV Stems", isOn: Binding(
                    get: { snd.saveWAVStems },
                    set: { v in store.updateSetup { $0.sound.saveWAVStems = v } }
                ))
                .toggleStyle(.witness)
                .padding(.horizontal, 14)

                if store.gear.supportsFOA || route.supportsFOA {
                    WitnessDivider()
                    Toggle("Save Raw 4-ch FOA", isOn: Binding(
                        get: { snd.saveRawFOA },
                        set: { v in store.updateSetup { $0.sound.saveRawFOA = v } }
                    ))
                    .toggleStyle(.witness)
                    .padding(.horizontal, 14)
                    .disabled(isARFilm)
                    .opacity(isARFilm ? 0.5 : 1.0)

                    WitnessDivider()
                    Toggle("Flip FOA X Axis", isOn: Binding(
                        get: { snd.foaFlipX },
                        set: { v in store.updateSetup { $0.sound.foaFlipX = v } }
                    ))
                    .toggleStyle(.witness)
                    .padding(.horizontal, 14)
                    .disabled(isARFilm)
                    .opacity(isARFilm ? 0.5 : 1.0)
                }

                if store.gear.supportsWindNoiseRemoval {
                    WitnessDivider()
                    Toggle("Wind Noise Removal", isOn: Binding(
                        get: { snd.windNoiseRemoval },
                        set: { v in store.updateSetup { $0.sound.windNoiseRemoval = v } }
                    ))
                    .toggleStyle(.witness)
                    .padding(.horizontal, 14)
                    .disabled(isARFilm)
                    .opacity(isARFilm ? 0.5 : 1.0)
                }

                WitnessDivider()
                Toggle("Bluetooth HQ Input", isOn: Binding(
                    get: { snd.bluetooth },
                    set: { v in store.updateSetup { $0.sound.bluetooth = v } }
                ))
                .toggleStyle(.witness)
                .padding(.horizontal, 14)

                WitnessDivider()
                Toggle("Viewfinder Meter", isOn: Binding(
                    get: { snd.meter },
                    set: { v in store.updateSetup { $0.sound.meter = v } }
                ))
                .toggleStyle(.witness)
                .padding(.horizontal, 14)

                WitnessDivider()
                Toggle("Sync Chirp (1–6 kHz)", isOn: Binding(
                    get: { snd.beep },
                    set: { v in store.updateSetup { $0.sound.beep = v } }
                ))
                .toggleStyle(.witness)
                .padding(.horizontal, 14)

                if snd.beep {
                    WitnessDivider()
                    WitnessSliderRow(
                        title: "Chirp Volume",
                        valueText: WT.percentString(snd.volume),
                        value: Binding(
                            get: { snd.volume },
                            set: { v in store.updateSetup { $0.sound.volume = v } }
                        ),
                        range: 0.1...1.0,
                        step: 0.05
                    )
                }
            }

            Button {
                store.backend?.selectAudioSubmode(.console)
                router.openSheet(.audio)
            } label: {
                HStack {
                    Label("Open Full Audio Console", systemImage: "waveform")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(WT.base)
                    Spacer()
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(WT.base)
                }
                .padding(.horizontal, 16)
                .frame(minHeight: 48)
                .background(WT.ink, in: RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(WitnessPressStyle())
            .accessibilityIdentifier("pro.audio.open_console")
        }
    }

    private func strategyLabel(_ s: Setup.Sound.Strategy) -> String {
        switch s {
        case .auto: "Auto"
        case .foa: "FOA (4-ch)"
        case .ports: "Dual Ports"
        case .stereo: "Stereo"
        case .directional: "Directional"
        case .external: "External"
        }
    }

    private func micModeLabel(_ raw: String) -> String {
        switch raw {
        case "voiceIsolation": "Voice Isolation"
        case "wideSpectrum": "Wide Spectrum"
        default: "Standard"
        }
    }
}

// MARK: - 5. Pro Drawer: Scan & HDRI Tab

struct ProDrawerScanTab: View {
    let store: WitnessStore

    private var enabledSteps: [DoItAllStep] {
        let parsed = store.setup.doItAllSteps.compactMap(DoItAllStep.init(rawValue:))
        return parsed.isEmpty ? DoItAllStep.allCases : parsed
    }

    private var orderedAllSteps: [DoItAllStep] {
        let cur = enabledSteps
        return cur + DoItAllStep.allCases.filter { !cur.contains($0) }
    }

    var body: some View {
        let sc = store.setup.scan
        let h = store.setup.hdri

        VStack(alignment: .leading, spacing: 14) {
            WitnessSection(title: "LiDAR & 3D Scan") {
                Toggle("Room Mesh", isOn: Binding(
                    get: { sc.mesh },
                    set: { v in store.updateSetup { $0.scan.mesh = v } }
                ))
                .toggleStyle(.witness)
                .padding(.horizontal, 14)

                WitnessDivider()
                Toggle("Mesh Classification", isOn: Binding(
                    get: { sc.classification },
                    set: { v in store.updateSetup { $0.scan.classification = v } }
                ))
                .toggleStyle(.witness)
                .padding(.horizontal, 14)

                WitnessDivider()
                Toggle("Vertex Color", isOn: Binding(
                    get: { sc.vertexColor },
                    set: { v in store.updateSetup { $0.scan.vertexColor = v } }
                ))
                .toggleStyle(.witness)
                .padding(.horizontal, 14)

                WitnessDivider()
                Toggle("Save Keyframes (3DGS)", isOn: Binding(
                    get: { sc.saveKeyframes },
                    set: { v in store.updateSetup { $0.scan.saveKeyframes = v } }
                ))
                .toggleStyle(.witness)
                .padding(.horizontal, 14)

                if sc.saveKeyframes {
                    WitnessDivider()
                    WitnessSliderRow(
                        title: "Keyframe Spacing",
                        valueText: String(format: "%.2f m", sc.keyframeMinSpacingM),
                        value: Binding(
                            get: { sc.keyframeMinSpacingM },
                            set: { v in store.updateSetup { $0.scan.keyframeMinSpacingM = v } }
                        ),
                        range: 0.05...0.60,
                        step: 0.01
                    )
                    WitnessDivider()
                    WitnessSliderRow(
                        title: "Keyframe Angle",
                        valueText: "\(Int(sc.keyframeMinAngleDeg.rounded()))°",
                        value: Binding(
                            get: { sc.keyframeMinAngleDeg },
                            set: { v in store.updateSetup { $0.scan.keyframeMinAngleDeg = v } }
                        ),
                        range: 5...35,
                        step: 1
                    )
                }

                WitnessDivider()
                Toggle("Lamp Exposure Brackets", isOn: Binding(
                    get: { sc.lamps },
                    set: { v in store.updateSetup { $0.scan.lamps = v } }
                ))
                .toggleStyle(.witness)
                .padding(.horizontal, 14)

                if store.gear.supportsFaceTracking {
                    WitnessDivider()
                    Toggle("Face Blendshapes", isOn: Binding(
                        get: { sc.face },
                        set: { v in store.updateSetup { $0.scan.face = v } }
                    ))
                    .toggleStyle(.witness)
                    .padding(.horizontal, 14)
                }

                WitnessDivider()
                Toggle("AR Environment Probe", isOn: Binding(
                    get: { sc.envProbe },
                    set: { v in store.updateSetup { $0.scan.envProbe = v } }
                ))
                .toggleStyle(.witness)
                .padding(.horizontal, 14)

                WitnessDivider()
                Toggle("Save ARWorldMap", isOn: Binding(
                    get: { sc.saveWorldMap },
                    set: { v in store.updateSetup { $0.scan.saveWorldMap = v } }
                ))
                .toggleStyle(.witness)
                .padding(.horizontal, 14)

                WitnessDivider()
                Toggle("Confidence Overlay", isOn: Binding(
                    get: { sc.showConfidence },
                    set: { v in store.updateSetup { $0.scan.showConfidence = v } }
                ))
                .toggleStyle(.witness)
                .padding(.horizontal, 14)
                .accessibilityIdentifier("pro.scan.confidence")
            }

            WitnessSection(title: "HDRI & Clean Plate") {
                let bracketPresets: [(String, [Double])] = [
                    ("3 (-4/0/+2)", [-4, 0, 2]),
                    ("3 (-3/0/+3)", [-3, 0, 3]),
                    ("5 (-6..+2)", [-6, -3, 0, 1, 2]),
                ]
                VStack(alignment: .leading, spacing: 6) {
                    Text("Brackets (EV)")
                        .font(.system(size: 13))
                        .foregroundStyle(WT.inkSecondary)
                    WitnessSegmentedBar(
                        items: bracketPresets.map(\.0),
                        selection: Binding(
                            get: { bracketPresets.first { $0.1 == h.bracketStops }?.0 ?? bracketPresets[0].0 },
                            set: { lbl in
                                if let found = bracketPresets.first(where: { $0.0 == lbl }) {
                                    store.updateSetup { $0.hdri.bracketStops = found.1 }
                                }
                            }
                        ),
                        label: { $0 },
                        compact: true
                    )
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)

                WitnessDivider()
                VStack(alignment: .leading, spacing: 6) {
                    Text("Equirectangular Width")
                        .font(.system(size: 13))
                        .foregroundStyle(WT.inkSecondary)
                    WitnessSegmentedBar(
                        items: [1024, 2048, 4096],
                        selection: Binding(
                            get: { h.resolutionWidth },
                            set: { v in store.updateSetup { $0.hdri.resolutionWidth = v } }
                        ),
                        label: { "\($0 / 1024)K" },
                        compact: true
                    )
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)

                WitnessDivider()
                Toggle("Save Raw DNG Brackets", isOn: Binding(
                    get: { h.saveRawDNG },
                    set: { v in store.updateSetup { $0.hdri.saveRawDNG = v } }
                ))
                .toggleStyle(.witness)
                .padding(.horizontal, 14)

                let lockEXR = h.writeEXR && !h.writeHDR
                let lockHDR = h.writeHDR && !h.writeEXR
                WitnessDivider()
                Toggle("Write OpenEXR (.exr)", isOn: Binding(
                    get: { h.writeEXR },
                    set: { v in
                        guard v || h.writeHDR else {
                            store.showToast("Keep at least one HDRI output format enabled")
                            return
                        }
                        store.updateSetup { $0.hdri.writeEXR = v }
                    }
                ))
                .toggleStyle(.witness)
                .padding(.horizontal, 14)
                .disabled(lockEXR)
                .opacity(lockEXR ? 0.55 : 1.0)

                WitnessDivider()
                Toggle("Write Radiance (.hdr)", isOn: Binding(
                    get: { h.writeHDR },
                    set: { v in
                        guard v || h.writeEXR else {
                            store.showToast("Keep at least one HDRI output format enabled")
                            return
                        }
                        store.updateSetup { $0.hdri.writeHDR = v }
                    }
                ))
                .toggleStyle(.witness)
                .padding(.horizontal, 14)
                .disabled(lockHDR)
                .opacity(lockHDR ? 0.55 : 1.0)

                WitnessDivider()
                VStack(alignment: .leading, spacing: 6) {
                    Text("Clean Plate Frames")
                        .font(.system(size: 13))
                        .foregroundStyle(WT.inkSecondary)
                    WitnessSegmentedBar(
                        items: [1, 3, 5, 9],
                        selection: Binding(
                            get: { h.cleanPlateFrames },
                            set: { v in store.updateSetup { $0.hdri.cleanPlateFrames = v } }
                        ),
                        label: { "\($0)" },
                        compact: true
                    )
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)

                if store.gear.supportsConstantColor {
                    WitnessDivider()
                    Toggle("Constant Color (Charts)", isOn: Binding(
                        get: { h.useConstantColor },
                        set: { v in store.updateSetup { $0.hdri.useConstantColor = v } }
                    ))
                    .toggleStyle(.witness)
                    .padding(.horizontal, 14)
                }
            }

            WitnessSection(title: "Do It All Steps") {
                let active = enabledSteps
                let all = orderedAllSteps
                ForEach(Array(all.enumerated()), id: \.element.id) { idx, step in
                    if idx > 0 { WitnessDivider() }
                    let isOn = active.contains(step)
                    let activeIdx = active.firstIndex(of: step)
                    HStack(spacing: 8) {
                        Button {
                            toggleStep(step)
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                                    .font(.system(size: 17))
                                    .foregroundStyle(isOn ? WT.ink : WT.inkTertiary)
                                Text(step.label)
                                    .font(.system(size: 15))
                                    .foregroundStyle(isOn ? WT.ink : WT.inkTertiary)
                                Spacer()
                            }
                            .frame(minHeight: WT.rowHeight)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        if let ai = activeIdx {
                            Button {
                                moveStep(from: ai, delta: -1)
                            } label: {
                                Image(systemName: "chevron.up")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(ai > 0 ? WT.inkSecondary : WT.inkTertiary.opacity(0.3))
                                    .frame(width: WT.hitMin, height: WT.hitMin)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(ai == 0)
                            .accessibilityLabel("Move \(step.label) up")

                            Button {
                                moveStep(from: ai, delta: 1)
                            } label: {
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(ai + 1 < active.count ? WT.inkSecondary : WT.inkTertiary.opacity(0.3))
                                    .frame(width: WT.hitMin, height: WT.hitMin)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(ai + 1 >= active.count)
                            .accessibilityLabel("Move \(step.label) down")
                        }
                    }
                    .padding(.leading, 14)
                    .padding(.trailing, 6)
                }
            }
        }
    }

    private func toggleStep(_ step: DoItAllStep) {
        var list = enabledSteps
        if let i = list.firstIndex(of: step) {
            guard list.count > 1 else { return }
            list.remove(at: i)
        } else {
            list.append(step)
        }
        applySteps(list)
    }

    private func moveStep(from idx: Int, delta: Int) {
        var list = enabledSteps
        let dest = idx + delta
        guard list.indices.contains(idx), list.indices.contains(dest) else { return }
        list.swapAt(idx, dest)
        applySteps(list)
    }

    private func applySteps(_ list: [DoItAllStep]) {
        WT.hapticSelect()
        store.updateSetup { $0.doItAllSteps = list.map(\.rawValue) }
        store.backend?.setDoItAllSteps(list)
    }
}

// MARK: - 6. Pro Drawer: Presets & Files Tab

struct ProDrawerFilesTab: View {
    let store: WitnessStore
    let router: WitnessRouter

    private let ridePresets = ["elevator", "tv", "siren", "fire", "warm", "cool"]

    var body: some View {
        let f = store.setup.files
        let el = store.setup.elevator
        let isBusy = store.vfIsSessionBusy
        let isARFilm = store.vfIsARFilmActive

        VStack(alignment: .leading, spacing: 14) {
            WitnessSection(title: "Presets") {
                ForEach(Array(store.ways.all.enumerated()), id: \.element.id) { idx, way in
                    if idx > 0 { WitnessDivider() }
                    let isSelected = way.id == store.ways.chosen
                    HStack(spacing: 8) {
                        Button {
                            WT.hapticSelect()
                            store.backend?.selectWay(way.id)
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                    .font(.system(size: 17))
                                    .foregroundStyle(isSelected ? WT.ink : WT.inkTertiary)
                                VStack(alignment: .leading, spacing: 1) {
                                    HStack(spacing: 6) {
                                        Text(way.name)
                                            .font(.system(size: 15, weight: isSelected ? .semibold : .regular))
                                            .foregroundStyle(WT.ink)
                                        if way.changed {
                                            Circle().fill(WT.warn).frame(width: 5, height: 5)
                                        }
                                    }
                                    Text(way.about)
                                        .font(.system(size: 12))
                                        .foregroundStyle(WT.inkTertiary)
                                        .lineLimit(1)
                                }
                                Spacer()
                            }
                            .frame(minHeight: 48)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("pro.way.\(way.id)")

                        if way.own {
                            let disableDelete = isSelected && isBusy
                            Button {
                                let wasChosen = way.id == store.ways.chosen
                                if wasChosen {
                                    guard !store.vfIsSessionBusy else {
                                        store.showToast("Stop capture before deleting the active preset")
                                        return
                                    }
                                    let fallbackID = store.ways.strip.first(where: { $0.id != way.id })?.id
                                        ?? store.ways.all.first(where: { $0.id != way.id })?.id
                                        ?? "go"
                                    if let backend = store.backend {
                                        // Transition via selectWay BEFORE removing so the backend checks
                                        // canTransitionSession() and diffs `previous` against the deleted preset.
                                        backend.selectWay(fallbackID)
                                        guard store.ways.chosen != way.id else { return }
                                    }
                                    store.ways.remove(way.id)
                                } else {
                                    store.ways.remove(way.id)
                                }
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 13.5))
                                    .foregroundStyle(WT.tally)
                                    .frame(width: WT.hitMin, height: WT.hitMin)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(WitnessPressStyle())
                            .disabled(disableDelete)
                            .opacity(disableDelete ? 0.4 : 1.0)
                            .accessibilityLabel("Delete preset \(way.name)")
                        }
                    }
                    .padding(.leading, 14)
                    .padding(.trailing, way.own ? 4 : 14)
                }
            }

            WitnessSection(title: "Script & Practical Light") {
                Toggle("Teleprompter", isOn: Binding(
                    get: { store.setup.script.on },
                    set: { v in store.updateSetup { $0.script.on = v } }
                ))
                .toggleStyle(.witness)
                .padding(.horizontal, 14)

                WitnessDivider()
                Button {
                    router.openSheet(.prompter)
                } label: {
                    HStack {
                        Text("Edit Script")
                            .font(.system(size: 15))
                            .foregroundStyle(WT.ink)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(WT.inkTertiary)
                    }
                    .padding(.horizontal, 14)
                    .frame(minHeight: WT.rowHeight)
                    .contentShape(Rectangle())
                }
                .buttonStyle(WitnessPressStyle())

                WitnessDivider()
                Toggle("Practical Light (Ride)", isOn: Binding(
                    get: { el.on },
                    set: { v in store.updateSetup { $0.elevator.on = v } }
                ))
                .toggleStyle(.witness)
                .padding(.horizontal, 14)

                if el.on {
                    WitnessDivider()
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Light Preset")
                            .font(.system(size: 13))
                            .foregroundStyle(WT.inkSecondary)
                        WitnessSegmentedBar(
                            items: ridePresets,
                            selection: Binding(
                                get: { el.preset },
                                set: { v in store.updateSetup { $0.elevator.preset = v } }
                            ),
                            label: { $0 == "tv" ? "TV" : $0.capitalized },
                            scrollable: true,
                            compact: true
                        )
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)

                    if el.preset == "elevator" {
                        WitnessDivider()
                        WitnessSliderRow(
                            title: "Ride Duration",
                            valueText: "\(Int(el.seconds.rounded()))s",
                            value: Binding(
                                get: { el.seconds },
                                set: { v in store.updateSetup { $0.elevator.seconds = v } }
                            ),
                            range: 5...60,
                            step: 1
                        )
                    }

                    WitnessDivider()
                    WitnessSliderRow(
                        title: "Brightness",
                        valueText: WT.percentString(el.brightness),
                        value: Binding(
                            get: { el.brightness },
                            set: { v in store.updateSetup { $0.elevator.brightness = v } }
                        ),
                        range: 0.1...1.0,
                        step: 0.05
                    )
                }
            }

            WitnessSection(title: "Timecode & Integrity") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Timecode Source")
                        .font(.system(size: 13))
                        .foregroundStyle(WT.inkSecondary)
                    WitnessSegmentedBar(
                        items: Setup.Files.TimecodeSource.allCases,
                        selection: Binding(
                            get: { f.timecode },
                            set: { v in store.updateSetup { $0.files.timecode = v } }
                        ),
                        label: {
                            switch $0 {
                            case .rtc: "RTC"
                            case .frameCount: "Frame"
                            case .external: "External"
                            }
                        },
                        compact: true
                    )
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)

                WitnessDivider()
                Toggle("NTP Clock Sync", isOn: Binding(
                    get: { f.ntpSync },
                    set: { v in store.updateSetup { $0.files.ntpSync = v } }
                ))
                .toggleStyle(.witness)
                .padding(.horizontal, 14)

                WitnessDivider()
                Toggle("SHA-256 Manifest", isOn: Binding(
                    get: { f.computeManifest },
                    set: { v in store.updateSetup { $0.files.computeManifest = v } }
                ))
                .toggleStyle(.witness)
                .padding(.horizontal, 14)

                WitnessDivider()
                VStack(alignment: .leading, spacing: 6) {
                    Text("Movie Fragment Interval")
                        .font(.system(size: 13))
                        .foregroundStyle(WT.inkSecondary)
                    WitnessSegmentedBar(
                        items: isARFilm ? [1.0, 2.0] : [1.0, 2.0, 5.0, 10.0],
                        selection: Binding(
                            get: { isARFilm ? min(f.fragmentSeconds, 2.0) : f.fragmentSeconds },
                            set: { v in store.updateSetup { $0.files.fragmentSeconds = v } }
                        ),
                        label: { "\(Int($0))s" },
                        compact: true
                    )
                    if isARFilm {
                        Text("Capped at 2 s while Live ARKit Tracking is on.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(WT.inkTertiary)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)

                if store.gear.supportsSmudgeDetection {
                    WitnessDivider()
                    Toggle("Lens Smudge Detection", isOn: Binding(
                        get: { f.smudgeDetection },
                        set: { v in store.updateSetup { $0.files.smudgeDetection = v } }
                    ))
                    .toggleStyle(.witness)
                    .padding(.horizontal, 14)
                }

                WitnessDivider()
                Toggle("Auto-Save Copy to Photos", isOn: Binding(
                    get: { f.photos },
                    set: { v in store.updateSetup { $0.files.photos = v } }
                ))
                .toggleStyle(.witness)
                .padding(.horizontal, 14)
            }

            WitnessSection(title: "Storage") {
                if store.storageTargets.isEmpty {
                    WitnessValueRow(
                        title: "iPhone",
                        value: "\(Formatters.bytes(store.telemetry.freeBytes)) free"
                    )
                } else {
                    ForEach(Array(store.storageTargets.enumerated()), id: \.element.id) { idx, t in
                        if idx > 0 { WitnessDivider() }
                        let active = store.activeStorageTarget?.id == t.id
                        let isSelectable = t.kind != .avExternal || t.url != nil
                        let subtitle = !t.isConnected
                            ? "Disconnected"
                            : (isSelectable
                                ? "\(Formatters.bytes(t.freeBytes)) free"
                                : "\(Formatters.bytes(t.freeBytes)) free · Tap Add SSD Folder in Settings")
                        Button {
                            guard isSelectable, t.isConnected else { return }
                            store.backend?.selectStorageTarget(id: t.id)
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: !isSelectable ? "externaldrive" : (active ? "checkmark.circle.fill" : "circle"))
                                    .foregroundStyle((isSelectable && active) ? WT.ink : WT.inkTertiary)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(t.name)
                                        .font(.system(size: 14.5, weight: .medium))
                                        .foregroundStyle((t.isConnected && isSelectable) ? WT.ink : WT.inkSecondary)
                                    Text(subtitle)
                                        .font(.system(size: 12).monospacedDigit())
                                        .foregroundStyle(WT.inkTertiary)
                                }
                                Spacer()
                                if t.kind != .internalDisk {
                                    Text("SSD")
                                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(WT.inkSecondary)
                                }
                            }
                            .padding(.horizontal, 14)
                            .frame(minHeight: 48)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(!t.isConnected || !isSelectable)
                    }
                }

                WitnessDivider()
                Button {
                    router.openSheet(.settings)
                } label: {
                    HStack {
                        Label("All Settings & SSDs", systemImage: "gearshape")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(WT.ink)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(WT.inkTertiary)
                    }
                    .padding(.horizontal, 14)
                    .frame(minHeight: WT.rowHeight)
                    .contentShape(Rectangle())
                }
                .buttonStyle(WitnessPressStyle())
                .accessibilityIdentifier("pro.open_settings")
            }
        }
    }
}