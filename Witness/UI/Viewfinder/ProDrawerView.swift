import SwiftUI
import UniformTypeIdentifiers

/// Pro Controls drawer: presented as a `.medium`/`.large` interactive sheet in portrait
/// (with the live preview shrunk cleanly above it) and docked as a trailing side inspector
/// in landscape. Flat-dark `WT.sheet` — never muddy translucent glass over busy video.
struct ProDrawerView: View {
    let store: WitnessStore
    let router: WitnessRouter
    var isDockedSideInspector: Bool = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showSavePreset = false
    @State private var newPresetName = ""
    @State private var showLUTImporter = false
    @State private var lutError: String?
    @State private var shutterByAngle = true

    var body: some View {
        VStack(spacing: 0) {
            header
            tabBar
                .padding(.horizontal, 12)
                .padding(.bottom, 8)

            Rectangle()
                .fill(WT.hairlineSoft)
                .frame(height: WT.hairlineWidth)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let clash = store.vfCurrentClash {
                        clashBar(clash)
                    }
                    if let note = store.telemetry.activeFallbackNote, !note.isEmpty {
                        fallbackLine(note)
                    }
                    if store.ways.now.changed {
                        changedBar
                    }

                    switch router.proTab {
                    case .camera:
                        cameraTab
                    case .exposure:
                        exposureTab
                    case .monitor:
                        monitorTab
                    case .audio:
                        ProDrawerAudioTab(store: store, router: router)
                    case .scan:
                        ProDrawerScanTab(store: store)
                    case .files:
                        ProDrawerFilesTab(store: store, router: router)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 12)
                .padding(.bottom, 28)
            }
            .scrollIndicators(.hidden)
            .scrollEdgeEffectStyle(.soft, for: .vertical)
            .scrollDismissesKeyboard(.interactively)
        }
        .background(WT.sheet.ignoresSafeArea())
        .tint(WT.ink)
        .onAppear {
            shutterByAngle = store.setup.light.speed == 0
            store.backend?.refreshLUTs()
            store.backend?.refreshAudioRoute()
            store.backend?.refreshStorageTargets()
        }
        .onChange(of: store.setup.light.speed) { _, speed in
            shutterByAngle = speed == 0
        }
        .fileImporter(
            isPresented: $showLUTImporter,
            allowedContentTypes: [.witnessCubeLUT, .plainText, .data],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                let accessed = url.startAccessingSecurityScopedResource()
                Task { @MainActor in
                    defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                    do {
                        let item = try await store.backend?.importLUT(from: url)
                        if let item {
                            if applySelectedLUT(filename: item.filename, title: item.title) {
                                WT.hapticNotify(.success)
                                store.showToast("Imported \(item.title)")
                            }
                        }
                    } catch {
                        lutError = error.localizedDescription
                        WT.hapticNotify(.error)
                    }
                }
            case .failure(let err):
                lutError = err.localizedDescription
            }
        }
        .accessibilityIdentifier("pro.drawer")
    }

    // MARK: - Header & Tab Strip

    private var header: some View {
        let estMB = store.gear.estimatedMBps(store.vfEffectiveSetup, front: store.vfEffectiveIsFront)
        let rem = store.telemetry.remainingSeconds
        let subtitle = "\(store.ways.now.name) · \(String(format: "%.0f MB/s", estMB)) · \(Formatters.duration(rem)) left"

        return WitnessSheetHeader(
            title: router.proTab.label,
            subtitle: subtitle,
            onClose: { router.closePro() },
            closeID: "pro.close"
        )
        .padding(.top, isDockedSideInspector ? 2 : 4)
    }

    private var tabBar: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(spacing: 4) {
                    ForEach(ProDrawerTab.allCases) { tab in
                        let isOn = router.proTab == tab
                        Button {
                            guard !isOn else { return }
                            WT.hapticSelect()
                            withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
                                router.proTab = tab
                            }
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: tab.symbol)
                                    .font(.system(size: 12, weight: .semibold))
                                Text(tab.shortLabel)
                                    .font(.system(size: 12.5, weight: isOn ? .semibold : .medium))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(isOn ? WT.base : WT.inkSecondary)
                            .padding(.horizontal, 11)
                            .frame(height: 32)
                            .background(
                                isOn ? WT.ink : WT.row,
                                in: Capsule()
                            )
                            .frame(minHeight: WT.hitMin)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .id(tab)
                        .accessibilityAddTraits(isOn ? .isSelected : [])
                        .accessibilityIdentifier("pro.tab.\(tab.rawValue)")
                    }
                }
                .padding(.horizontal, 2)
            }
            .scrollIndicators(.hidden)
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            .mask(EdgeFadeMask(leading: 6, trailing: 18))
            .onAppear { proxy.scrollTo(router.proTab, anchor: .center) }
            .onChange(of: router.proTab) { _, next in
                withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
                    proxy.scrollTo(next, anchor: .center)
                }
            }
        }
    }

    // MARK: - Inline Clash, Fallback & Changed Bars

    private func clashBar(_ clash: Gear.Clash) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Circle().fill(WT.warn).frame(width: 6, height: 6)
                Text(clash.line)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(WT.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !clash.ways.isEmpty {
                let isRecording = store.phase.isActivelyRecording
                VStack(spacing: 6) {
                    ForEach(clash.ways) { fix in
                        Button {
                            guard !store.phase.isActivelyRecording else { return }
                            WT.hapticLight()
                            let exitsDual = store.mode == .dual && (fix.setup.beside ? !fix.setup.face.on : !fix.setup.room.on)
                            if exitsDual {
                                if let backend = store.backend {
                                    backend.selectMode(.take)
                                    guard store.mode == .take else { return }
                                } else {
                                    store.mode = .take
                                }
                            }
                            store.setup = fix.setup
                        } label: {
                            HStack {
                                Text(fix.title)
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(WT.base)
                                Spacer()
                                Image(systemName: "arrow.right")
                                    .font(.system(size: 11.5, weight: .bold))
                                    .foregroundStyle(WT.base)
                            }
                            .padding(.horizontal, 12)
                            .frame(minHeight: WT.hitMin)
                            .background(WT.ink, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(WitnessPressStyle())
                        .disabled(isRecording)
                        .opacity(isRecording ? 0.45 : 1.0)
                    }
                }
            }
        }
        .padding(12)
        .background(WT.warn.opacity(0.08), in: RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous)
                .strokeBorder(WT.warn.opacity(0.28), lineWidth: 0.75)
        }
        .accessibilityIdentifier("pro.clash")
    }

    private func fallbackLine(_ note: String) -> some View {
        HStack(spacing: 7) {
            Circle().fill(WT.caution).frame(width: 6, height: 6)
            Text(note)
                .font(.system(size: 12.5))
                .foregroundStyle(WT.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 4)
        .accessibilityIdentifier("pro.fallback_note")
    }

    private var changedBar: some View {
        let way = store.ways.now
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("Edited")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(WT.inkSecondary)
                Spacer(minLength: 4)

                let isRecording = store.phase.isActivelyRecording
                Button {
                    guard !store.phase.isActivelyRecording else { return }
                    WT.hapticLight()
                    let old = store.setup
                    store.ways.reset()
                    store.backend?.applySetup(store.ways.setup, previous: old)
                    showSavePreset = false
                    newPresetName = ""
                } label: {
                    Text("Reset")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(WT.ink)
                        .padding(.horizontal, 10)
                        .frame(minHeight: 32)
                        .background(WT.elevated, in: .capsule)
                        .frame(minHeight: WT.hitMin)
                        .contentShape(Rectangle())
                }
                .buttonStyle(WitnessPressStyle())
                .disabled(isRecording)
                .opacity(isRecording ? 0.45 : 1.0)
                .accessibilityIdentifier("pro.changed.reset")

                if way.own {
                    Button {
                        WT.hapticNotify(.success)
                        store.ways.settle()
                        showSavePreset = false
                        newPresetName = ""
                        store.showToast("Updated \(way.name)")
                    } label: {
                        Text("Keep")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(WT.base)
                            .padding(.horizontal, 11)
                            .frame(minHeight: 32)
                            .background(WT.ink, in: .capsule)
                            .frame(minHeight: WT.hitMin)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(WitnessPressStyle())
                    .accessibilityIdentifier("pro.changed.keep")
                }

                Button {
                    withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
                        showSavePreset.toggle()
                    }
                } label: {
                    Text("Save preset")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(way.own ? WT.ink : WT.base)
                        .padding(.horizontal, 11)
                        .frame(minHeight: 32)
                        .background(way.own ? WT.elevated : WT.ink, in: .capsule)
                        .frame(minHeight: WT.hitMin)
                        .contentShape(Rectangle())
                }
                .buttonStyle(WitnessPressStyle())
                .accessibilityIdentifier("pro.changed.save")
            }

            if showSavePreset {
                HStack(spacing: 8) {
                    TextField("Preset name", text: $newPresetName)
                        .font(.system(size: 14))
                        .foregroundStyle(WT.ink)
                        .padding(.horizontal, 12)
                        .frame(height: 40)
                        .background(WT.base, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .accessibilityIdentifier("pro.preset_name")

                    Button {
                        let name = newPresetName.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !name.isEmpty else { return }
                        store.ways.keep(as: name)
                        newPresetName = ""
                        showSavePreset = false
                        WT.hapticNotify(.success)
                        store.showToast("Saved \"\(name)\"")
                    } label: {
                        Text("Save")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(WT.base)
                            .padding(.horizontal, 14)
                            .frame(minHeight: WT.hitMin)
                            .background(WT.ink, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(WitnessPressStyle())
                    .disabled(newPresetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(WT.row, in: RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous)
                .strokeBorder(WT.hairlineSoft, lineWidth: WT.hairlineWidth)
        }
        .accessibilityIdentifier("pro.changed_bar")
    }

    // MARK: - 1. Camera Tab

    private var cameraTab: some View {
        let s = store.vfEffectiveSetup
        let effFront = store.vfEffectiveIsFront
        let isDualMode = store.mode == .dual
        let isARFilm = store.vfIsARFilmActive
        let leadKP = s.lead(front: effFront)
        let cam = s[keyPath: leadKP]
        let isLeadFront = leadKP == \Setup.face
        let fmts = store.gear.formats(s, leadKP)
        let sizes = Gear.sizes(fmts)
        let rates = Gear.rates(fmts, cam)
        let colours = Gear.colours(fmts, cam)
        let stabs = Gear.steadying(fmts, cam)
        let lensObj = store.gear.lens(front: isLeadFront, cam.lens)
        let lensNames = store.gear.names(front: isLeadFront)
        let usedCams = store.gear.cameras(s, front: effFront)
        let hasLaser = s.lidar && store.gear.laser
        let sameLaser = hasLaser && ((!s.beside && !effFront && cam.lens == "wide") || ((s.beside || s.room.on) && s.room.lens == "wide"))
        let isMultiCam = !store.gear.tracks(s, front: effFront) && (usedCams.count + (hasLaser && !sameLaser ? 1 : 0) > 1)
        let activeFmt = Gear.format(fmts, cam, beside: isMultiCam)
        let isRecording = store.phase.isActivelyRecording
        let showLiveRow = !s.beside && !effFront && !store.gear.live.isEmpty
        let showSecondaryRow = store.gear.supportsMultiCam
        let showLidarRow = store.gear.laser
        let showTrueDepthRow = store.gear.trueDepth

        return VStack(alignment: .leading, spacing: 14) {
            WitnessSection(title: "Role") {
                HStack {
                    Text("Main Camera")
                        .font(.system(size: 15))
                        .foregroundStyle(WT.ink)
                    Spacer()
                    WitnessSegmentedBar(
                        items: Setup.Main.allCases,
                        selection: Binding(
                            get: { store.setup.main },
                            set: { v in store.updateSetup { $0.main = v } }
                        ),
                        label: { $0 == .phone ? "iPhone" : "A-Cam" },
                        idPrefix: "pro.main",
                        compact: true
                    )
                    .frame(width: 164)
                }
                .padding(.horizontal, 14)
                .frame(minHeight: 48)

                if lensNames.count > 1 {
                    WitnessDivider()
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Lens")
                            .font(.system(size: 13))
                            .foregroundStyle(WT.inkSecondary)
                        WitnessSegmentedBar(
                            items: lensNames,
                            selection: Binding(
                                get: { cam.lens },
                                set: { next in
                                    if !isLeadFront && !s.beside {
                                        if next == "wide" && s.live && cam.lens == "wide" { return }
                                        store.backend?.selectBackLens(next)
                                    } else {
                                        store.updateSetup { u in
                                            u[keyPath: leadKP].lens = next
                                            var effU = u
                                            if isDualMode { effU.live = false }
                                            u[keyPath: leadKP] = Gear.nearest(store.gear.formats(effU, leadKP), u[keyPath: leadKP])
                                        }
                                    }
                                }
                            ),
                            label: { name in
                                if let f = store.gear.focalLabel(front: isLeadFront, name) {
                                    return "\(store.gear.zoom(name) ?? WT.lensDisplayName(name)) \(f)"
                                }
                                return WT.lensDisplayName(name)
                            },
                            idPrefix: "pro.lens",
                            compact: true
                        )
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                }
            }

            WitnessSection(title: "Format") {
                if !sizes.isEmpty {
                    let sizeKeys = sizes.map { "\($0[0])x\($0[1])" }
                    let curKey = "\(cam.width)x\(cam.height)"
                    proPickerRow(title: "Resolution", items: sizeKeys, selected: curKey, scrollable: sizeKeys.count > 4, idPrefix: "pro.res") { key in
                        let p = key.split(separator: "x").compactMap { Int($0) }
                        return p.count == 2 ? Setup.Camera.size(p[0], p[1]) : key
                    } onSelect: { key in
                        let p = key.split(separator: "x").compactMap { Int($0) }
                        guard p.count == 2 else { return }
                        store.updateSetup { u in
                            u[keyPath: leadKP].width = p[0]
                            u[keyPath: leadKP].height = p[1]
                            var effU = u; if isDualMode { effU.live = false }
                            u[keyPath: leadKP] = Gear.nearest(store.gear.formats(effU, leadKP), u[keyPath: leadKP], keep: .size)
                        }
                    }
                    WitnessDivider()
                }

                let availRates = rates.isEmpty ? [24.0, 30.0, 60.0] : rates
                proPickerRow(title: "Frame Rate", items: availRates, selected: cam.fps, scrollable: availRates.count > 5, idPrefix: "pro.fps") {
                    Setup.Camera.formatFPS($0)
                } onSelect: { r in
                    store.updateSetup { u in
                        u[keyPath: leadKP].fps = r
                        var effU = u; if isDualMode { effU.live = false }
                        u[keyPath: leadKP] = Gear.nearest(store.gear.formats(effU, leadKP), u[keyPath: leadKP], keep: .rate)
                    }
                }
                WitnessDivider()

                let availColours = colours.isEmpty ? Setup.Colour.allCases : colours
                let orderedColours = [Setup.Colour.log2, .log, .hlg, .normal].filter { availColours.contains($0) }
                proPickerRow(title: "Color Space", items: orderedColours.isEmpty ? Setup.Colour.allCases : orderedColours, selected: cam.colour, scrollable: false, idPrefix: "pro.color") {
                    $0.name
                } onSelect: { c in
                    store.updateSetup { u in
                        u[keyPath: leadKP].colour = c
                    }
                }
                WitnessDivider()

                let codecs: [Setup.Codec] = store.gear.proRes ? Setup.Codec.allCases : [.hevc]
                HStack {
                    Text("Codec")
                        .font(.system(size: 15))
                        .foregroundStyle(WT.ink)
                    Spacer()
                    Menu {
                        ForEach(codecs, id: \.self) { codec in
                            Button {
                                store.updateSetup { $0[keyPath: leadKP].codec = codec }
                            } label: {
                                HStack {
                                    Text(codec.name)
                                    if cam.codec == codec { Image(systemName: "checkmark") }
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(cam.codec.name)
                                .font(.system(size: 14, weight: .medium))
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .foregroundStyle(WT.inkSecondary)
                        .frame(minHeight: WT.hitMin)
                        .contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("pro.codec")
                }
                .padding(.horizontal, 14)
                .frame(minHeight: WT.rowHeight)

                if cam.codec == .hevc {
                    WitnessDivider()
                    let bitrateOptions = [0, 40, 60, 90, 130, 180, 240]
                    HStack {
                        Text("HEVC Bitrate")
                            .font(.system(size: 15))
                            .foregroundStyle(WT.ink)
                        Spacer()
                        Menu {
                            ForEach(bitrateOptions, id: \.self) { mb in
                                Button {
                                    store.updateSetup { $0[keyPath: leadKP].megabits = mb }
                                } label: {
                                    let txt = mb == 0 ? "Auto (\(cam.suits) Mb/s)" : "\(mb) Mb/s"
                                    if cam.megabits == mb {
                                        Label(txt, systemImage: "checkmark")
                                    } else {
                                        Text(txt)
                                    }
                                }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text(cam.megabits == 0 ? "Auto · \(cam.suits) Mb/s" : "\(cam.megabits) Mb/s")
                                    .font(.system(size: 14, weight: .medium).monospacedDigit())
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.system(size: 11, weight: .semibold))
                            }
                            .foregroundStyle(WT.inkSecondary)
                            .frame(minHeight: WT.hitMin)
                        }
                    }
                    .padding(.horizontal, 14)
                    .frame(minHeight: WT.rowHeight)
                } else {
                    WitnessDivider()
                    WitnessValueRow(title: "Data Rate", value: "~\(cam.rate) Mb/s")
                }
            }

            if showLiveRow || showSecondaryRow || showLidarRow || showTrueDepthRow {
                WitnessSection(
                    title: "Tracking & Depth",
                    footer: isARFilm
                        ? "ARKit owns capture while Live ARKit Tracking is on: LiDAR depth stays active, and secondary camera and TrueDepth are unavailable."
                        : nil
                ) {
                    if showLiveRow {
                        Toggle(isOn: Binding(
                            get: { s.live },
                            set: { v in
                                guard !isDualMode else { return }
                                store.updateSetup { u in
                                    u.live = v
                                    if v {
                                        u.back.lens = "wide"
                                        u.back = Gear.nearest(store.gear.live, u.back)
                                    }
                                }
                            }
                        )) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text("Live ARKit Tracking").font(.system(size: 15))
                                Text(isDualMode ? "Unavailable in Dual mode" : "Logs 6-DoF pose and room mesh while filming")
                                    .font(.system(size: 12)).foregroundStyle(WT.inkTertiary)
                            }
                        }
                        .toggleStyle(.witness)
                        .padding(.horizontal, 14)
                        .disabled(isDualMode)
                        .opacity(isDualMode ? 0.5 : 1.0)
                        .accessibilityIdentifier("pro.live_arkit")
                        if showSecondaryRow || showLidarRow || showTrueDepthRow {
                            WitnessDivider()
                        }
                    }

                    if showSecondaryRow {
                        let secTitle = s.beside ? "Front Face Camera" : "Secondary Room Camera"
                        let secKP: WritableKeyPath<Setup, Setup.Camera> = s.beside ? \.face : \.room
                        let secDisabled = isDualMode || isARFilm
                        let secSubtitle = isDualMode
                            ? "Required in Dual mode · \(s[keyPath: secKP].picture)"
                            : (isARFilm ? "Unavailable during Live ARKit Tracking" : s[keyPath: secKP].picture)
                        Toggle(isOn: Binding(
                            get: { isARFilm ? false : s[keyPath: secKP].on },
                            set: { v in
                                guard !secDisabled else { return }
                                store.updateSetup { $0[keyPath: secKP].on = v }
                            }
                        )) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(secTitle).font(.system(size: 15))
                                Text(secSubtitle)
                                    .font(.system(size: 12).monospacedDigit())
                                    .foregroundStyle(WT.inkTertiary)
                            }
                        }
                        .toggleStyle(.witness)
                        .padding(.horizontal, 14)
                        .disabled(secDisabled)
                        .opacity(secDisabled ? 0.5 : 1.0)
                        .accessibilityIdentifier("pro.secondary_cam")
                        if showLidarRow || showTrueDepthRow {
                            WitnessDivider()
                        }
                    }

                    if showLidarRow {
                        Toggle("LiDAR Depth", isOn: Binding(
                            get: { isARFilm ? true : store.setup.lidar },
                            set: { v in
                                guard !isARFilm else { return }
                                store.updateSetup { $0.lidar = v }
                            }
                        ))
                        .toggleStyle(.witness)
                        .padding(.horizontal, 14)
                        .disabled(isARFilm)
                        .opacity(isARFilm ? 0.5 : 1.0)
                        .accessibilityIdentifier("pro.lidar")
                        if showTrueDepthRow {
                            WitnessDivider()
                        }
                    }

                    if showTrueDepthRow {
                        Toggle("TrueDepth Face Depth", isOn: Binding(
                            get: { isARFilm ? false : store.setup.depth },
                            set: { v in
                                guard !isARFilm else { return }
                                store.updateSetup { $0.depth = v }
                            }
                        ))
                        .toggleStyle(.witness)
                        .padding(.horizontal, 14)
                        .disabled(isARFilm)
                        .opacity(isARFilm ? 0.5 : 1.0)
                        .accessibilityIdentifier("pro.truedepth")
                    }
                }
            }

            WitnessSection(
                title: "Sensor & Optics",
                footer: "Stabilization: Off recommended for VFX tracking. Distortion correction stays off so raw calibration LUTs match."
            ) {
                let stabList = stabs.isEmpty ? [0] : stabs
                HStack {
                    Text("Stabilization")
                        .font(.system(size: 15))
                        .foregroundStyle(WT.ink)
                    Spacer()
                    Menu {
                        ForEach(stabList, id: \.self) { raw in
                            Button {
                                store.updateSetup { $0[keyPath: leadKP].stabilisation = raw }
                            } label: {
                                let name = WT.stabilizationLabel(raw)
                                if cam.stabilisation == raw {
                                    Label(name, systemImage: "checkmark")
                                } else {
                                    Text(name)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(WT.stabilizationLabel(cam.stabilisation))
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(cam.stabilisation == 0 ? WT.inkSecondary : WT.warn)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(WT.inkSecondary)
                        }
                        .frame(minHeight: WT.hitMin)
                    }
                    .accessibilityIdentifier("pro.stabilization")
                }
                .padding(.horizontal, 14)
                .frame(minHeight: WT.rowHeight)

                if lensObj?.straightens == true {
                    WitnessDivider()
                    Toggle("Distortion Correction", isOn: Binding(
                        get: { cam.straightened },
                        set: { v in store.updateSetup { $0[keyPath: leadKP].straightened = v } }
                    ))
                    .toggleStyle(.witness)
                    .padding(.horizontal, 14)
                }

                if activeFmt?.supportsLowLightNR == true {
                    WitnessDivider()
                    Toggle("Low-Light Noise Reduction", isOn: Binding(
                        get: { cam.lowLightNR },
                        set: { v in store.updateSetup { $0[keyPath: leadKP].lowLightNR = v } }
                    ))
                    .toggleStyle(.witness)
                    .padding(.horizontal, 14)
                }

                WitnessDivider()
                Toggle("Lock Frame Duration", isOn: Binding(
                    get: { cam.lockFrameDuration },
                    set: { v in store.updateSetup { $0[keyPath: leadKP].lockFrameDuration = v } }
                ))
                .toggleStyle(.witness)
                .padding(.horizontal, 14)
            }
        }
        .disabled(isRecording)
        .opacity(isRecording ? 0.5 : 1.0)
    }

    // MARK: - 2. Exposure Tab

    private var exposureTab: some View {
        let s = store.vfEffectiveSetup
        let effFront = store.vfEffectiveIsFront
        let l = s.light
        let leadKP = s.lead(front: effFront)
        let cam = s[keyPath: leadKP]
        let r = store.reading
        let lensObj = store.gear.lens(front: leadKP == \Setup.face, cam.lens)
        let minISO = max(20, lensObj?.iso.first ?? 25)
        let maxISO = max(minISO + 100, lensObj?.iso.last ?? 6400)
        let apertures = lensObj?.apertures ?? []

        return VStack(alignment: .leading, spacing: 14) {
            // Live reading strip
            HStack(spacing: 0) {
                liveCell("SHUTTER", r.shutterLabel)
                liveCell("ISO", r.iso.isFinite ? "\(Int(r.iso.rounded()))" : "—")
                liveCell("IRIS", r.apertureLabel)
                liveCell("WB", r.kelvin.isFinite ? "\(Int(r.kelvin.rounded()))K" : "—")
            }
            .padding(.vertical, 10)
            .background(WT.row, in: RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous)
                    .strokeBorder(WT.hairlineSoft, lineWidth: WT.hairlineWidth)
            }

            WitnessSection(title: "Exposure") {
                VStack(spacing: 8) {
                    WitnessSegmentedBar(
                        items: Setup.Light.Way.allCases,
                        selection: Binding(
                            get: { store.setup.light.way },
                            set: { v in store.updateSetup { $0.light.way = v } }
                        ),
                        label: {
                            switch $0 {
                            case .follow: "Follow"
                            case .held: "Lock"
                            case .hand: "Manual"
                            }
                        },
                        idPrefix: "pro.exp_way"
                    )

                    Button {
                        WT.hapticLight()
                        store.backend?.seedManualFromLiveReading()
                        shutterByAngle = store.setup.light.speed == 0
                        store.showToast("Matched live exposure")
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "eyedropper.halffull")
                                .font(.system(size: 13, weight: .semibold))
                            Text("Match live reading")
                                .font(.system(size: 13.5, weight: .medium))
                        }
                        .foregroundStyle(WT.ink)
                        .frame(maxWidth: .infinity, minHeight: WT.hitMin)
                        .background(WT.base, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(WitnessPressStyle())
                    .accessibilityIdentifier("pro.match_live")
                }
                .padding(12)

                if l.way == .hand {
                    WitnessDivider()
                    HStack {
                        Text("Shutter Mode")
                            .font(.system(size: 15))
                            .foregroundStyle(WT.ink)
                        Spacer()
                        WitnessSegmentedBar(
                            items: [true, false],
                            selection: Binding(
                                get: { shutterByAngle },
                                set: { byAngle in
                                    shutterByAngle = byAngle
                                    let safeFPS = (cam.fps.isFinite && cam.fps > 0) ? cam.fps : 24
                                    store.updateSetup { u in
                                        if byAngle {
                                            if u.light.degrees <= 0 {
                                                u.light.degrees = 180
                                            }
                                            u.light.speed = 0
                                        } else {
                                            let sec = max(u.light.seconds(safeFPS), 0.0001)
                                            let denom = u.light.speed > 0 ? u.light.speed : (1.0 / sec).rounded()
                                            u.light.speed = max(safeFPS.rounded(), denom)
                                            u.light.degrees = 0
                                        }
                                    }
                                }
                            ),
                            label: { $0 ? "Angle" : "Speed" },
                            compact: true
                        )
                        .frame(width: 148)
                    }
                    .padding(.horizontal, 14)
                    .frame(minHeight: 48)

                    WitnessDivider()
                    if shutterByAngle {
                        let angles: [Double] = [45, 90, 144, 172.8, 180, 270, 360]
                        let curAngle = l.degrees > 0 ? l.degrees : 180
                        proPickerRow(title: "Shutter Angle", items: angles, selected: curAngle, scrollable: true, idPrefix: "pro.angle") {
                            $0 == $0.rounded() ? "\(Int($0))°" : String(format: "%.1f°", $0)
                        } onSelect: { a in
                            store.updateSetup { $0.light.degrees = a; $0.light.speed = 0 }
                        }
                    } else {
                        let allSpeeds: [Double] = [24, 30, 48, 50, 60, 100, 120, 200, 240, 500, 1000, 2000]
                        let minDenom = (cam.fps.isFinite && cam.fps > 0) ? cam.fps : 24
                        let filteredSpeeds = allSpeeds.filter { $0 + 0.001 >= minDenom }
                        let speeds = filteredSpeeds.isEmpty ? [allSpeeds.last ?? 2000] : filteredSpeeds
                        let curSpeed = l.speed > 0 ? l.speed : (1.0 / max(l.seconds(cam.fps), 0.0001)).rounded()
                        proPickerRow(title: "Shutter Speed", items: speeds, selected: curSpeed, scrollable: true, idPrefix: "pro.speed") {
                            "1/\(Int($0))"
                        } onSelect: { sp in
                            store.updateSetup { $0.light.speed = sp; $0.light.degrees = 0 }
                        }
                    }

                    WitnessDivider()
                    WitnessSliderRow(
                        title: "ISO",
                        valueText: l.iso.isFinite ? "\(Int(l.iso.rounded()))" : "—",
                        value: Binding(
                            get: { log2(max(minISO, min(maxISO, l.iso.isFinite ? l.iso : minISO))) },
                            set: { v in
                                let minLog = log2(minISO)
                                let maxLog = log2(maxISO)
                                let raw = pow(2.0, v)
                                let step: Double = raw < 100 ? 5 : 25
                                let nextISO: Double
                                if v <= minLog + 0.0005 || raw - minISO <= step * 0.5 {
                                    nextISO = minISO
                                } else if v >= maxLog - 0.0005 || maxISO - raw <= step * 0.5 {
                                    nextISO = maxISO
                                } else {
                                    let snapped = (raw / step).rounded() * step
                                    nextISO = min(maxISO, max(minISO, snapped))
                                }
                                store.updateSetup { $0.light.iso = nextISO }
                            }
                        ),
                        range: log2(minISO)...log2(maxISO),
                        accessibilityID: "pro.iso"
                    )
                }

                WitnessDivider()
                WitnessSliderRow(
                    title: "EV Bias",
                    valueText: String(format: "%+.1f EV", l.evBias),
                    value: Binding(
                        get: { l.evBias },
                        set: { store.backend?.setEVBias($0) }
                    ),
                    range: -2.0...2.0,
                    step: 0.1,
                    accessibilityID: "pro.ev"
                )

                if !apertures.isEmpty {
                    WitnessDivider()
                    let stops = [0.0] + apertures
                    proPickerRow(title: "Aperture", items: stops, selected: l.aperture, scrollable: stops.count > 5, idPrefix: "pro.aperture") {
                        $0 == 0 ? "Auto" : String(format: "ƒ/%.1f", $0)
                    } onSelect: { stop in
                        store.updateSetup { $0.light.aperture = stop }
                    }
                }
            }

            WitnessSection(title: "White Balance") {
                Toggle("Manual White Balance", isOn: Binding(
                    get: { l.whiteByHand },
                    set: { v in store.updateSetup { $0.light.whiteByHand = v } }
                ))
                .toggleStyle(.witness)
                .padding(.horizontal, 14)
                .accessibilityIdentifier("pro.wb_manual")

                if l.whiteByHand {
                    WitnessDivider()
                    let presets: [(String, Double)] = [("3200K", 3200), ("4300K", 4300), ("5600K", 5600), ("6500K", 6500), ("7500K", 7500)]
                    HStack(spacing: 6) {
                        ForEach(presets, id: \.0) { label, k in
                            let on = abs(l.kelvin - k) < 50
                            Button {
                                WT.hapticSelect()
                                store.updateSetup { $0.light.kelvin = k; $0.light.tint = 0 }
                            } label: {
                                Text(label)
                                    .font(.system(size: 11.5, weight: on ? .semibold : .medium).monospacedDigit())
                                    .foregroundStyle(on ? WT.base : WT.inkSecondary)
                                    .frame(maxWidth: .infinity, minHeight: 32)
                                    .background(on ? WT.ink : WT.base, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                    .frame(minHeight: WT.hitMin)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)

                    WitnessDivider()
                    WitnessSliderRow(
                        title: "Temperature",
                        valueText: l.kelvin.isFinite ? "\(Int(l.kelvin.rounded())) K" : "—",
                        value: Binding(
                            get: { l.kelvin },
                            set: { v in store.updateSetup { $0.light.kelvin = v } }
                        ),
                        range: 2500...9500,
                        step: 50,
                        accessibilityID: "pro.kelvin"
                    )
                    WitnessDivider()
                    WitnessSliderRow(
                        title: "Tint",
                        valueText: String(format: "%+.0f", l.tint),
                        value: Binding(
                            get: { l.tint },
                            set: { v in store.updateSetup { $0.light.tint = v } }
                        ),
                        range: -100...100,
                        step: 1,
                        accessibilityID: "pro.tint"
                    )
                }
            }

            WitnessSection(title: "Focus & Locks") {
                HStack {
                    Text("Focus")
                        .font(.system(size: 15))
                        .foregroundStyle(WT.ink)
                    Spacer()
                    WitnessSegmentedBar(
                        items: Setup.Light.Focus.allCases,
                        selection: Binding(
                            get: { l.focus },
                            set: { v in store.updateSetup { $0.light.focus = v } }
                        ),
                        label: { $0 == .auto ? "Auto" : "Manual" },
                        idPrefix: "pro.focus",
                        compact: true
                    )
                    .frame(width: 152)
                }
                .padding(.horizontal, 14)
                .frame(minHeight: 48)

                if l.focus == .fixed {
                    WitnessDivider()
                    let posText = String(format: "%.2f", l.distance)
                    let focusValueText = r.focusDistanceM.flatMap { $0.isFinite ? "\(posText) · \(Formatters.distance($0))" : nil } ?? posText
                    WitnessSliderRow(
                        title: "Lens Position",
                        valueText: focusValueText,
                        value: Binding(
                            get: { l.distance },
                            set: { v in store.updateSetup { $0.light.distance = v } }
                        ),
                        range: 0...1,
                        step: 0.01,
                        accessibilityID: "pro.focus_pos"
                    )
                } else if let d = r.focusDistanceM {
                    WitnessDivider()
                    WitnessValueRow(title: "Focus Distance", value: Formatters.distance(d), subtitle: r.focusDistanceSource.capitalized)
                }

                let isManualExposure = l.way == .hand
                let isManualFocus = l.focus == .fixed
                let aeafManualLocked = isManualExposure && isManualFocus
                // In Manual exposure, AVCaptureEngine reports `reading.aeLocked == true` for `.custom`
                // even when its `aeafLocked` toggle is false; track `store.focusLocked` so toggling
                // never inverts the underlying hardware lock.
                let aeafDisplayLocked = aeafManualLocked ? true : (isManualExposure ? store.focusLocked : (r.aeLocked || store.focusLocked))
                WitnessDivider()
                Toggle(isOn: Binding(
                    get: { aeafDisplayLocked },
                    set: { target in
                        guard !aeafManualLocked else { return }
                        let current = isManualExposure ? store.focusLocked : (store.reading.aeLocked || store.focusLocked)
                        guard target != current else { return }
                        store.backend?.toggleAEAFLock()
                    }
                )) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("AE / AF Lock").font(.system(size: 15))
                        if aeafManualLocked {
                            Text("Fixed by Manual exposure and focus")
                                .font(.system(size: 12)).foregroundStyle(WT.inkTertiary)
                        } else if isManualExposure {
                            Text("Exposure is Manual; locks focus")
                                .font(.system(size: 12)).foregroundStyle(WT.inkTertiary)
                        }
                    }
                }
                .toggleStyle(.witness)
                .padding(.horizontal, 14)
                .disabled(aeafManualLocked)
                .opacity(aeafManualLocked ? 0.5 : 1.0)
                .accessibilityIdentifier("pro.aeaf_lock")

                let isManualWB = l.whiteByHand
                WitnessDivider()
                Toggle(isOn: Binding(
                    get: { isManualWB || r.awbLocked },
                    set: { target in
                        guard !isManualWB else { return }
                        guard target != store.reading.awbLocked else { return }
                        store.backend?.toggleAWBLock()
                    }
                )) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("AWB Lock").font(.system(size: 15))
                        if isManualWB {
                            Text("Fixed by Manual white balance")
                                .font(.system(size: 12)).foregroundStyle(WT.inkTertiary)
                        }
                    }
                }
                .toggleStyle(.witness)
                .padding(.horizontal, 14)
                .disabled(isManualWB)
                .opacity(isManualWB ? 0.5 : 1.0)
                .accessibilityIdentifier("pro.awb_lock")

                WitnessDivider()
                Toggle("Lock Secondary Camera", isOn: Binding(
                    get: { l.lockSecondary },
                    set: { v in store.updateSetup { $0.light.lockSecondary = v } }
                ))
                .toggleStyle(.witness)
                .padding(.horizontal, 14)

                WitnessDivider()
                Toggle("Warn on Exposure Shift", isOn: Binding(
                    get: { l.warnOnShift },
                    set: { v in store.updateSetup { $0.light.warnOnShift = v } }
                ))
                .toggleStyle(.witness)
                .padding(.horizontal, 14)
            }

            WitnessSection(title: "Anti-Flicker") {
                proPickerRow(title: "Mains Frequency", items: [0, 50, 60], selected: l.mains, scrollable: false, idPrefix: "pro.mains") {
                    $0 == 0 ? "Off" : "\($0) Hz"
                } onSelect: { hz in
                    store.updateSetup { $0.light.mains = hz }
                }
                WitnessDivider()
                Button {
                    router.openSheet(.flicker)
                } label: {
                    HStack {
                        Label("Detect Flicker", systemImage: "waveform.path.ecg")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(WT.ink)
                        Spacer()
                        if let hz = store.flicker.detectedHz, hz.isFinite {
                            Text("\(Int(hz.rounded())) Hz")
                                .font(.system(size: 13.5).monospacedDigit())
                                .foregroundStyle(WT.inkSecondary)
                        }
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(WT.inkTertiary)
                    }
                    .padding(.horizontal, 14)
                    .frame(minHeight: WT.rowHeight)
                    .contentShape(Rectangle())
                }
                .buttonStyle(WitnessPressStyle())
                .accessibilityIdentifier("pro.detect_flicker")
            }
        }
    }

    // MARK: - 3. Monitor Tab

    /// Delegates async LUT loading and resulting `screen.look` / error toast to `backend.selectLUT`.
    @discardableResult
    private func applySelectedLUT(filename: String, title: String? = nil) -> Bool {
        guard let backend = store.backend else { return false }
        lutError = nil
        backend.selectLUT(filename: filename)
        return true
    }

    private var monitorTab: some View {
        let sc = store.setup.screen
        return VStack(alignment: .leading, spacing: 14) {
            WitnessSection(title: "Preview Look", footer: "Screen-only. Recorded files stay untouched.") {
                proPickerRow(
                    title: "Transform",
                    items: Setup.Screen.PreviewLook.allCases,
                    selected: sc.look,
                    scrollable: false,
                    idPrefix: "pro.look"
                ) { Self.compactLookLabel($0) } onSelect: { look in
                    if look == .customLUT {
                        let validCurrent = store.luts.first { $0.filename == sc.customLUT }
                        if let chosen = validCurrent ?? store.luts.first {
                            applySelectedLUT(filename: chosen.filename, title: chosen.title)
                        } else {
                            showLUTImporter = true
                        }
                    } else {
                        lutError = nil
                        store.updateSetup { $0.screen.look = look }
                    }
                }

                if !store.luts.isEmpty {
                    ForEach(store.luts) { item in
                        WitnessDivider()
                        let isSelected = sc.look == .customLUT && sc.customLUT == item.filename
                        HStack(spacing: 10) {
                            Button {
                                WT.hapticSelect()
                                applySelectedLUT(filename: item.filename, title: item.title)
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                        .font(.system(size: 16))
                                        .foregroundStyle(isSelected ? WT.ink : WT.inkTertiary)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(item.title)
                                            .font(.system(size: 14, weight: .medium))
                                            .foregroundStyle(WT.ink)
                                            .lineLimit(1)
                                        Text(item.kind == .threeD ? "3D · \(item.size)³" : "1D · \(item.size)")
                                            .font(.system(size: 11.5).monospacedDigit())
                                            .foregroundStyle(WT.inkTertiary)
                                    }
                                    Spacer()
                                }
                                .frame(minHeight: WT.rowHeight)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            Button {
                                store.backend?.deleteLUT(item)
                                if sc.customLUT == item.filename {
                                    store.backend?.selectLUT(filename: nil)
                                    store.updateSetup {
                                        $0.screen.customLUT = ""
                                        if $0.screen.look == .customLUT { $0.screen.look = .rec709 }
                                    }
                                }
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 13.5))
                                    .foregroundStyle(WT.tally)
                                    .frame(width: WT.hitMin, height: WT.hitMin)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(WitnessPressStyle())
                            .accessibilityLabel("Delete \(item.title)")
                        }
                        .padding(.leading, 14)
                        .padding(.trailing, 4)
                    }
                }

                WitnessDivider()
                Button {
                    showLUTImporter = true
                } label: {
                    HStack {
                        Label("Import .cube LUT", systemImage: "plus.circle")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(WT.ink)
                        Spacer()
                    }
                    .padding(.horizontal, 14)
                    .frame(minHeight: WT.rowHeight)
                    .contentShape(Rectangle())
                }
                .buttonStyle(WitnessPressStyle())
                .accessibilityIdentifier("pro.import_lut")

                if let lutError {
                    WitnessDivider()
                    Text(lutError)
                        .font(.system(size: 12))
                        .foregroundStyle(WT.tally)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                }
            }

            WitnessSection(title: "Exposure & Focus Assist") {
                Toggle("False Color (IRE)", isOn: Binding(
                    get: { sc.falseColor },
                    set: { v in store.updateSetup { $0.screen.falseColor = v } }
                ))
                .toggleStyle(.witness)
                .padding(.horizontal, 14)
                .accessibilityIdentifier("pro.false_color")

                WitnessDivider()
                Toggle("Zebras", isOn: Binding(
                    get: { sc.burnt },
                    set: { v in store.updateSetup { $0.screen.burnt = v } }
                ))
                .toggleStyle(.witness)
                .padding(.horizontal, 14)
                .accessibilityIdentifier("pro.zebras")

                if sc.burnt {
                    WitnessDivider()
                    WitnessSliderRow(
                        title: "Zebra Threshold",
                        valueText: sc.zebraThreshold.isFinite ? "\(Int((sc.zebraThreshold * 100).rounded()))%" : "—",
                        value: Binding(
                            get: { sc.zebraThreshold },
                            set: { v in store.updateSetup { $0.screen.zebraThreshold = v } }
                        ),
                        range: 0.70...1.00,
                        step: 0.01,
                        accessibilityID: "pro.zebra_threshold"
                    )
                    WitnessDivider()
                    Toggle("Per-Channel RGB Clip", isOn: Binding(
                        get: { sc.zebraRGB },
                        set: { v in store.updateSetup { $0.screen.zebraRGB = v } }
                    ))
                    .toggleStyle(.witness)
                    .padding(.horizontal, 14)
                }

                WitnessDivider()
                Toggle("Focus Peaking", isOn: Binding(
                    get: { sc.sharp },
                    set: { v in store.updateSetup { $0.screen.sharp = v } }
                ))
                .toggleStyle(.witness)
                .padding(.horizontal, 14)
                .accessibilityIdentifier("pro.peaking")

                if sc.sharp {
                    WitnessDivider()
                    WitnessSliderRow(
                        title: "Peaking Sensitivity",
                        valueText: WT.percentString(sc.peakingSensitivity),
                        value: Binding(
                            get: { sc.peakingSensitivity },
                            set: { v in store.updateSetup { $0.screen.peakingSensitivity = v } }
                        ),
                        range: 0.1...1.0,
                        step: 0.05,
                        accessibilityID: "pro.peaking_sens"
                    )
                    WitnessDivider()
                    HStack {
                        Text("Peaking Color")
                            .font(.system(size: 15))
                            .foregroundStyle(WT.ink)
                        Spacer()
                        HStack(spacing: 4) {
                            ForEach(Setup.Screen.PeakingColor.allCases, id: \.self) { c in
                                let on = sc.peakingColor == c
                                Button {
                                    WT.hapticSelect()
                                    store.updateSetup { $0.screen.peakingColor = c }
                                } label: {
                                    Circle()
                                        .fill(WT.peakingSwiftUIColor(c))
                                        .frame(width: 22, height: 22)
                                        .overlay {
                                            Circle()
                                                .strokeBorder(WT.ink, lineWidth: on ? 2.5 : 0)
                                                .padding(-3)
                                        }
                                        .frame(width: WT.hitMin, height: WT.hitMin)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(c.rawValue.capitalized)
                                .accessibilityAddTraits(on ? .isSelected : [])
                            }
                        }
                    }
                    .padding(.leading, 14)
                    .padding(.trailing, 6)
                    .frame(minHeight: WT.rowHeight)
                }

                WitnessDivider()
                proPickerRow(title: "Scope", items: Setup.Screen.Scope.allCases, selected: sc.scope, scrollable: false, idPrefix: "pro.scope") {
                    switch $0 {
                    case .off: "Off"
                    case .histogram: "Hist"
                    case .waveform: "Wave"
                    case .parade: "Parade"
                    }
                } onSelect: { scope in
                    store.updateSetup { $0.screen.scope = scope }
                }
            }

            WitnessSection(title: "Guides & Framing") {
                proPickerRow(title: "Frame Guide", items: Setup.Screen.Frame.allCases, selected: sc.frame, scrollable: true, idPrefix: "pro.guide") {
                    $0 == .none ? "Off" : $0.rawValue
                } onSelect: { f in
                    store.updateSetup { $0.screen.frame = f }
                }

                if sc.frame != .none {
                    WitnessDivider()
                    WitnessSliderRow(
                        title: "Matte Opacity",
                        valueText: WT.percentString(sc.matteOpacity),
                        value: Binding(
                            get: { sc.matteOpacity },
                            set: { v in store.updateSetup { $0.screen.matteOpacity = v } }
                        ),
                        range: 0.0...0.95,
                        step: 0.05
                    )
                }

                WitnessDivider()
                Toggle("Safe Areas (90% / 80%)", isOn: Binding(
                    get: { sc.safeAreas },
                    set: { v in store.updateSetup { $0.screen.safeAreas = v } }
                ))
                .toggleStyle(.witness)
                .padding(.horizontal, 14)

                WitnessDivider()
                Toggle("Rule of Thirds", isOn: Binding(
                    get: { sc.grid },
                    set: { v in store.updateSetup { $0.screen.grid = v } }
                ))
                .toggleStyle(.witness)
                .padding(.horizontal, 14)

                WitnessDivider()
                Toggle("Center Crosshair", isOn: Binding(
                    get: { sc.crosshair },
                    set: { v in store.updateSetup { $0.screen.crosshair = v } }
                ))
                .toggleStyle(.witness)
                .padding(.horizontal, 14)

                WitnessDivider()
                Toggle("Horizon Level", isOn: Binding(
                    get: { sc.level },
                    set: { v in store.updateSetup { $0.screen.level = v } }
                ))
                .toggleStyle(.witness)
                .padding(.horizontal, 14)
                .accessibilityIdentifier("pro.level")
            }

            WitnessSection(title: "Display") {
                Toggle("Picture-in-Picture", isOn: Binding(
                    get: { sc.pip },
                    set: { v in store.updateSetup { $0.screen.pip = v } }
                ))
                .toggleStyle(.witness)
                .padding(.horizontal, 14)

                WitnessDivider()
                Toggle("Show SMPTE Timecode", isOn: Binding(
                    get: { sc.showTimecode },
                    set: { v in store.updateSetup { $0.screen.showTimecode = v } }
                ))
                .toggleStyle(.witness)
                .padding(.horizontal, 14)

                if store.setup.beside {
                    WitnessDivider()
                    Toggle("Preview Front Camera", isOn: Binding(
                        get: { sc.me },
                        set: { v in store.updateSetup { $0.screen.me = v } }
                    ))
                    .toggleStyle(.witness)
                    .padding(.horizontal, 14)
                }

                WitnessDivider()
                proPickerRow(title: "Countdown", items: [0, 3, 5, 10], selected: sc.countdown, scrollable: false, idPrefix: "pro.countdown") {
                    $0 == 0 ? "Off" : "\($0)s"
                } onSelect: { n in
                    store.updateSetup { $0.screen.countdown = n }
                }
            }
        }
    }

    // MARK: - Helpers

    private func liveCell(_ title: String, _ value: String) -> some View {
        VStack(spacing: 2) {
            Text(title)
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(WT.inkTertiary)
            Text(value)
                .font(.system(size: 14, weight: .semibold).monospacedDigit())
                .foregroundStyle(WT.ink)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
    }

    private static func compactLookLabel(_ look: Setup.Screen.PreviewLook) -> String {
        switch look {
        case .rec709: "Rec.709"
        case .agx: "AgX"
        case .agxPunchy: "Punchy"
        case .raw: "Raw"
        case .customLUT: "LUT"
        }
    }

    private func proPickerRow<Item: Hashable>(
        title: String,
        items: [Item],
        selected: Item,
        scrollable: Bool,
        idPrefix: String,
        label: @escaping (Item) -> String,
        onSelect: @escaping (Item) -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 13))
                .foregroundStyle(WT.inkSecondary)
            WitnessSegmentedBar(
                items: items,
                selection: Binding(get: { selected }, set: { onSelect($0) }),
                label: label,
                idPrefix: idPrefix,
                scrollable: scrollable,
                compact: true
            )
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }
}