import SwiftUI
import UniformTypeIdentifiers

/// Controls: one short page for filming, with everything manual on the pushed Pro page.
/// A sheet in portrait and a floating glass panel in landscape. Both hosts supply the glass.
struct ProDrawerView: View {
    let store: WitnessStore
    @Bindable var router: WitnessRouter
    var isDockedSideInspector: Bool = false

    var body: some View {
        NavigationStack(path: $router.controlsPath) {
            ControlsPageView(store: store)
                .navigationTitle("Controls")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { closeItem }
                .containerBackground(.clear, for: .navigation)
                .navigationDestination(for: ControlsPage.self) { page in
                    switch page {
                    case .pro:
                        ProPageView(store: store)
                            .navigationTitle("Pro")
                            .navigationBarTitleDisplayMode(.inline)
                            .toolbar { closeItem }
                            .containerBackground(.clear, for: .navigation)
                    }
                }
        }
        .tint(WT.ink)
        .onChange(of: store.viewfinderMode) { _, mode in
            if mode != .capture { router.controlsPath = [] }
        }
        .accessibilityIdentifier("pro.drawer")
    }

    /// In landscape the panel is already glass, so the button drops its own.
    private var closeItem: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Button("Close", systemImage: "xmark") { router.closeControls() }
                .accessibilityIdentifier("pro.close")
        }
        .sharedBackgroundVisibility(isDockedSideInspector ? .hidden : .automatic)
    }
}

// MARK: - Controls

private struct ControlsPageView: View {
    let store: WitnessStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var light: Setup.Light { store.setup.light }
    private var isCapture: Bool { store.viewfinderMode == .capture }

    var body: some View {
        Form {
            if isCapture, let clash = store.currentClash {
                ClashSection(store: store, clash: clash)
            }

            Section {
                if isCapture { lockRow }
                brightnessRow
                focusRow
                if light.focus == .fixed { focusDistanceRow }
            }

            if isCapture {
                Section {
                    QualityRow(store: store)
                        .disabled(store.phase.isBusy)
                } footer: {
                    Text(qualityFooter)
                        .monospacedDigit()
                }
            }

            Section {
                Toggle("Grid", isOn: store.screenBinding(\.grid))
                    .witnessSwitch()
                    .accessibilityIdentifier("pro.grid")
                Toggle("Level", isOn: store.screenBinding(\.level))
                    .witnessSwitch()
                    .accessibilityIdentifier("pro.level")
                if isCapture {
                    Toggle("Scopes", isOn: scopesBinding)
                        .witnessSwitch()
                        .accessibilityIdentifier("pro.scope")
                    Picker("Timer", selection: store.screenBinding(\.countdown)) {
                        Text("Off").tag(0)
                        ForEach([3, 5, 10], id: \.self) { Text("\($0) seconds").tag($0) }
                    }
                    .tint(.secondary)
                    .accessibilityIdentifier("pro.countdown")
                }
            }

            if isCapture {
                Section {
                    NavigationLink(value: ControlsPage.pro) {
                        LabeledContent("Pro", value: isManual ? "Manual" : "Exposure, format, monitor")
                    }
                    .accessibilityIdentifier("controls.pro")
                }
            }
        }
        .witnessSheetForm()
        .contentMargins(.top, 8, for: .scrollContent)
        .listSectionSpacing(.compact)
        .animation(WT.motion(WT.quick, reduce: reduceMotion), value: light.focus)
        .animation(WT.motion(WT.quick, reduce: reduceMotion), value: isCapture)
    }

    // MARK: Lock for VFX

    private var isHeldByHand: Bool {
        light.way == .hand && light.focus == .fixed && light.whiteByHand
    }

    private var isManual: Bool {
        light.way == .hand || light.focus == .fixed || light.whiteByHand
    }

    private var lockDetail: String {
        if isHeldByHand { return "Held by your manual settings." }
        let reading = store.reading
        if light.way == .held, !reading.aeLocked, !reading.afLocked, !reading.awbLocked {
            return "Locks when you record."
        }
        return "Holds exposure, focus, and white balance"
    }

    private var lockRow: some View {
        Toggle(isOn: Binding(
            get: { store.vfxLock.isOn },
            set: { store.backend?.setVFXLock($0) }
        )) {
            Text("Lock for VFX")
            Text(lockDetail)
        }
        .witnessSwitch()
        .disabled(isHeldByHand)
        .accessibilityIdentifier("controls.vfx_lock")
    }

    // MARK: Brightness & Focus

    /// ISO and shutter set the brightness by hand, so the camera ignores this slider then.
    private var brightnessRow: some View {
        let isByHand = light.way == .hand
        return SliderRow(
            title: "Brightness",
            valueText: isByHand ? "Set in Pro" : Self.signed(light.evBias),
            value: Binding(
                get: { min(max(light.evBias, -2), 2) },
                set: { next in
                    let rounded = (next * 10).rounded() / 10
                    guard rounded != light.evBias else { return }
                    store.backend?.setEVBias(rounded)
                }
            ),
            range: -2...2,
            neutral: 0,
            id: "pro.ev"
        )
        .disabled(isByHand)
    }

    private var focusRow: some View {
        SegmentRow(title: "Focus", id: "pro.focus", selection: Binding(
            get: { light.focus == .fixed },
            set: { manual in
                let position = store.reading.lensPosition
                store.updateSetup { setup in
                    if manual, setup.light.focus != .fixed, position.isFinite {
                        setup.light.distance = min(max(position, 0), 1)
                    }
                    setup.light.focus = manual ? .fixed : .auto
                }
            }
        ))
    }

    private var focusDistanceRow: some View {
        Slider(
            value: Binding(
                get: { light.distance },
                set: { next in store.updateSetup { $0.light.distance = next } }
            ),
            in: 0...1
        ) {
            Text("Focus distance")
        } minimumValueLabel: {
            Text("Near").font(.footnote).foregroundStyle(.secondary)
        } maximumValueLabel: {
            Text("Far").font(.footnote).foregroundStyle(.secondary)
        }
        .accessibilityIdentifier("pro.focus_pos")
    }

    // MARK: Quality & Scopes

    private var qualityFooter: String {
        var lines: [String] = []
        if store.captureCameras == .both, store.activeCamera.fps > store.vfLeadCamera.fps { lines.append("Uses 4K 30 with two cameras.") }
        if let note = store.telemetry.activeFallbackNote, !note.isEmpty { lines.append(note) }
        if let left = Self.timeLeft(store.telemetry.remainingSeconds) { lines.append(left) }
        return lines.joined(separator: "\n")
    }

    private var scopesBinding: Binding<Bool> {
        Binding(
            get: { store.setup.screen.scope != .off },
            set: { on in
                store.updateSetup { setup in
                    if !on {
                        setup.screen.scope = .off
                    } else if setup.screen.scope == .off {
                        setup.screen.scope = .waveform
                    }
                }
            }
        )
    }

    // MARK: Formatting

    private static func signed(_ value: Double) -> String {
        guard value.isFinite, abs(value) >= 0.05 else { return "0.0" }
        return String(format: "%+.1f", value)
    }

    private static func timeLeft(_ seconds: Double) -> String? {
        guard seconds.isFinite, seconds > 0, seconds < 1_000_000_000 else { return nil }
        let minutes = Int(seconds / 60)
        guard minutes > 0 else { return "Less than a minute left" }
        let hours = minutes / 60, rest = minutes % 60
        if hours == 0 { return "\(rest) min left" }
        return rest == 0 ? "\(hours) hr left" : "\(hours) hr \(rest) min left"
    }
}

/// The shared Quality menu, plus the person's own saved settings once they have some.
private struct QualityRow: View {
    let store: WitnessStore

    private var saved: [Way] { store.ways.all.filter(\.own) }

    private var title: String {
        let now = store.ways.now
        if now.own, !store.hasProChanges { return now.name }
        return store.videoQuality?.label ?? "Custom"
    }

    var body: some View {
        if saved.isEmpty {
            VideoQualityMenu(store: store)
                .foregroundStyle(.primary)
        } else {
            Menu {
                Section {
                    ForEach(VideoQualityPreset.allCases) { preset in
                        Button {
                            store.selectVideoQuality(preset)
                        } label: {
                            if title == preset.label { Image(systemName: "checkmark") }
                            Text(preset.label)
                            Text(preset.detail(tracked: !store.setup.beside))
                        }
                    }
                }
                Section("Saved") {
                    ForEach(saved) { way in
                        Button {
                            open(way)
                        } label: {
                            if way.id == store.ways.chosen, !store.hasProChanges { Image(systemName: "checkmark") }
                            Text(way.name)
                        }
                    }
                }
                Menu("Delete Saved Settings", systemImage: "trash") {
                    ForEach(saved) { way in
                        Button(way.name, role: .destructive) { delete(way) }
                    }
                }
            } label: {
                LabeledContent("Quality") {
                    HStack(spacing: 4) {
                        Text(title).lineLimit(1)
                        Image(systemName: "chevron.up.chevron.down").font(.footnote)
                    }
                }
            }
            .foregroundStyle(.primary)
        }
    }

    /// Always opens the settings as they were saved, dropping later edits.
    private func open(_ way: Way) {
        guard move(to: way.id), store.hasProChanges else { return }
        store.resetProChanges()
    }

    private func delete(_ way: Way) {
        if way.id == store.ways.chosen, !move(to: store.setupMode.wayID) { return }
        store.ways.remove(way.id)
    }

    /// Storage, script, and everyday screen choices belong to the person, so they come along.
    private func move(to id: String) -> Bool {
        guard id != store.ways.chosen else { return true }
        let old = store.setup
        store.backend?.selectWay(id)
        guard id == store.ways.chosen else { return false }
        store.updateSetup { $0.adoptPreferences(from: old) }
        return true
    }
}

private struct ClashSection: View {
    let store: WitnessStore
    let clash: Gear.Clash

    var body: some View {
        Section {
            Label {
                Text(clash.line)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(WT.warn)
            }
            ForEach(clash.ways) { fix in
                Button(fix.title) { apply(fix) }
                    .fontWeight(.medium)
            }
        }
        .disabled(store.phase.isBusy)
        .accessibilityIdentifier("pro.clash")
    }

    private func apply(_ fix: Gear.Clash.Fix) {
        guard !store.phase.isBusy else { return }
        let second = fix.setup.second(front: store.isFront)
        if store.recordsBothCameras, !fix.setup[keyPath: second].on {
            store.backend?.setRecordBothCameras(false)
            guard !store.recordsBothCameras else { return }
        }
        // Fixes start from what two cameras can run: no ARKit path, and a smaller front picture beside the back.
        // Keep the person's own choices for both.
        let now = store.setup
        store.setup = fix.setup.with {
            $0.live = now.live
            if !$0.beside, !store.isFront { $0.face = now.face }
        }
        WT.hapticLight()
    }
}

// MARK: - Pro

private struct ProPageView: View {
    let store: WitnessStore

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isImportingLUT = false
    @State private var importError: String?
    @State private var isNaming = false
    @State private var newName = ""

    private var light: Setup.Light { store.setup.light }

    var body: some View {
        let lead = LeadFormat(store: store)

        Form {
            exposureSection(lead)
            formatSection(lead)
            monitorSection
            if store.hasProChanges { changesSection }
        }
        .witnessSheetForm()
        .animation(WT.motion(WT.quick, reduce: reduceMotion), value: light.way)
        .animation(WT.motion(WT.quick, reduce: reduceMotion), value: light.whiteByHand)
        .animation(WT.motion(WT.quick, reduce: reduceMotion), value: store.hasProChanges)
        .onAppear { store.backend?.refreshLUTs() }
        .fileImporter(
            isPresented: $isImportingLUT,
            allowedContentTypes: [.witnessCubeLUT, .plainText, .data],
            allowsMultipleSelection: false,
            onCompletion: importLUT
        )
        .alert("Couldn’t import this look", isPresented: Binding(
            get: { importError != nil },
            set: { if !$0 { importError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(importError ?? "")
        }
        .alert("Save these settings", isPresented: $isNaming) {
            TextField("Name", text: $newName)
                .accessibilityIdentifier("pro.preset_name")
            Button("Save", action: saveSettings)
                .disabled(trimmedName.isEmpty)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Find them later under Quality.")
        }
    }

    // MARK: Exposure

    @ViewBuilder
    private func exposureSection(_ lead: LeadFormat) -> some View {
        Section("Exposure") {
            Toggle("Manual Exposure", isOn: Binding(
                get: { light.way == .hand },
                set: { setManualExposure($0, lead: lead) }
            ))
            .witnessSwitch()
            .accessibilityIdentifier("pro.manual_exposure")

            if light.way == .hand {
                shutterRow(lead)
                isoRow(lead)
                if lead.apertures.count > 1 { apertureRow(lead) }
            }

            SegmentRow(title: "White Balance", id: "pro.wb_manual", selection: Binding(
                get: { light.whiteByHand },
                set: setManualWhiteBalance
            ))

            if light.whiteByHand {
                SliderRow(
                    title: "Temperature",
                    valueText: "\(Int(light.kelvin.rounded())) K",
                    value: Binding(
                        get: { min(max(light.kelvin, 2500), 9500) },
                        set: { next in store.updateSetup { $0.light.kelvin = (next / 50).rounded() * 50 } }
                    ),
                    range: 2500...9500,
                    id: "pro.kelvin"
                )
                SliderRow(
                    title: "Tint",
                    valueText: light.tint.rounded() == 0 ? "0" : String(format: "%+.0f", light.tint),
                    value: Binding(
                        get: { min(max(light.tint, -100), 100) },
                        set: { next in store.updateSetup { $0.light.tint = next.rounded() } }
                    ),
                    range: -100...100,
                    neutral: 0,
                    id: "pro.tint"
                )
            }
        }
    }

    /// On copies the live shutter and ISO in the same change, so the picture does not jump.
    private func setManualExposure(_ on: Bool, lead: LeadFormat) {
        let reading = store.reading
        let made = store.ways.now.made.light
        store.updateSetup { setup in
            guard on else {
                setup.light.way = made.way == .hand ? .follow : made.way
                setup.light.degrees = made.degrees
                setup.light.speed = made.speed
                setup.light.iso = made.iso
                setup.light.aperture = made.aperture
                return
            }
            if reading.exposureSeconds.isFinite, reading.exposureSeconds > 0 {
                setup.light.degrees = 180
                setup.light.speed = 0
                let half = setup.light.seconds(lead.fps)
                if abs(reading.exposureSeconds - half) / half > 0.03 {
                    setup.light.degrees = 0
                    setup.light.speed = max((1 / reading.exposureSeconds).rounded(), lead.fps.rounded())
                }
            }
            if reading.iso.isFinite, reading.iso > 0 {
                // A flicker-safe shutter can differ a little from the live one. ISO makes up the difference.
                let applied = setup.light.seconds(lead.fps)
                let gain = reading.exposureSeconds.isFinite && reading.exposureSeconds > 0
                    ? reading.exposureSeconds / applied : 1
                setup.light.iso = min(max((reading.iso * gain).rounded(), lead.isoRange.lowerBound), lead.isoRange.upperBound)
            }
            setup.light.way = .hand
        }
    }

    private func setManualWhiteBalance(_ on: Bool) {
        let reading = store.reading
        let made = store.ways.now.made.light
        store.updateSetup { setup in
            if on, !setup.light.whiteByHand {
                if reading.kelvin.isFinite {
                    setup.light.kelvin = min(max((reading.kelvin / 50).rounded() * 50, 2500), 9500)
                }
                if reading.tint.isFinite { setup.light.tint = min(max(reading.tint.rounded(), -100), 100) }
            } else if !on {
                setup.light.kelvin = made.kelvin
                setup.light.tint = made.tint
            }
            setup.light.whiteByHand = on
        }
    }

    private enum Shutter: Hashable {
        case angle(Double), speed(Double)
    }

    private func shutterRow(_ lead: LeadFormat) -> some View {
        let current: Shutter = light.speed > 0
            ? .speed(light.speed)
            : .angle(light.degrees > 0 ? light.degrees : 180)
        var angles: [Double] = [45, 90, 144, 172.8, 180, 270, 360]
        var speeds: [Double] = [24, 25, 30, 48, 50, 60, 100, 120, 200, 240, 500, 1000, 2000]
            .filter { $0 + 0.01 >= lead.fps }
        switch current {
        case .angle(let degrees): if !angles.contains(degrees) { angles = (angles + [degrees]).sorted() }
        case .speed(let speed): if !speeds.contains(speed) { speeds = (speeds + [speed]).sorted() }
        }

        return Picker("Shutter", selection: Binding(
            get: { current },
            set: { next in
                store.updateSetup { setup in
                    switch next {
                    case .angle(let degrees): setup.light.degrees = degrees; setup.light.speed = 0
                    case .speed(let speed): setup.light.speed = speed; setup.light.degrees = 0
                    }
                }
            }
        )) {
            Section("Angle") {
                ForEach(angles, id: \.self) { Text(angleLabel($0, fps: lead.fps)).tag(Shutter.angle($0)) }
            }
            Section("Speed") {
                ForEach(speeds, id: \.self) { Text("1/\(Int($0.rounded()))").tag(Shutter.speed($0)) }
            }
        }
        .tint(.secondary)
        .monospacedDigit()
        .accessibilityIdentifier("pro.shutter")
    }

    /// "180° · 1/60", using the speed the camera really runs.
    private func angleLabel(_ degrees: Double, fps: Double) -> String {
        var trial = light
        trial.degrees = degrees
        trial.speed = 0
        let speed = Int((1 / max(trial.seconds(fps), 0.00001)).rounded())
        return "\(degrees.formatted(.number.precision(.fractionLength(0...1))))° · 1/\(speed)"
    }

    private func isoRow(_ lead: LeadFormat) -> some View {
        let low = lead.isoRange.lowerBound, high = lead.isoRange.upperBound
        let current = min(max(light.iso.isFinite ? light.iso : low, low), high)
        return SliderRow(
            title: "ISO",
            valueText: "\(Int(current.rounded()))",
            // Stops, not numbers, so the slider feels even from end to end.
            value: Binding(
                get: { log2(current) },
                set: { next in
                    let raw = pow(2, next)
                    let step: Double = raw < 100 ? 5 : 25
                    let snapped = raw - low <= step / 2 ? low
                        : high - raw <= step / 2 ? high
                        : (raw / step).rounded() * step
                    store.updateSetup { $0.light.iso = min(max(snapped, low), high) }
                }
            ),
            range: log2(low)...log2(high),
            id: "pro.iso"
        )
    }

    private func apertureRow(_ lead: LeadFormat) -> some View {
        Picker("Aperture", selection: Binding(
            get: { light.aperture },
            set: { stop in store.updateSetup { $0.light.aperture = stop } }
        )) {
            Text("Auto").tag(0.0)
            ForEach(lead.apertures, id: \.self) { Text(String(format: "ƒ/%.1f", $0)).tag($0) }
        }
        .tint(.secondary)
        .monospacedDigit()
        .accessibilityIdentifier("pro.aperture")
    }

    // MARK: Format

    private func formatSection(_ lead: LeadFormat) -> some View {
        Section("Format") {
            if store.gear.supportsMultiCam {
                Toggle("Record Both Cameras", isOn: Binding(
                    get: { store.recordsBothCameras },
                    set: { store.backend?.setRecordBothCameras($0) }
                ))
                .witnessSwitch()
                .accessibilityIdentifier("pro.both_cameras")
            }
            if lead.canTrack {
                Toggle(isOn: Binding(get: { lead.isTracking }, set: setTracking)) {
                    Text("Live ARKit Path")
                    if !lead.isTracking { Text("Back 1× only") }
                }
                .witnessSwitch()
                .accessibilityIdentifier("pro.live_arkit")
            }

            ChoiceRow(title: "Resolution", items: lead.sizes, current: [lead.camera.width, lead.camera.height], id: "pro.res") {
                Setup.Camera.size($0[0], $0[1])
            } onSelect: { size in
                lead.update(store, keep: .size) { $0.width = size[0]; $0.height = size[1] }
            }
            ChoiceRow(title: "Frame Rate", items: lead.rates, current: lead.camera.fps, id: "pro.fps") {
                "\(Setup.Camera.formatFPS($0)) fps"
            } onSelect: { fps in
                lead.update(store, keep: .rate) { $0.fps = fps }
            }
            ChoiceRow(title: "Color", items: lead.colours, current: lead.camera.colour, id: "pro.color") {
                $0.name
            } onSelect: { colour in
                lead.update(store, keep: .colour) { $0.colour = colour }
            }
            ChoiceRow(title: "Codec", items: lead.codecs, current: lead.camera.codec, id: "pro.codec") {
                $0.name
            } onSelect: { codec in
                store.updateSetup { $0[keyPath: lead.path].codec = codec }
            }
        }
        .disabled(store.phase.isBusy)
    }

    /// ARKit runs alone on the main lens, in the few formats the iPhone can track.
    private func setTracking(_ on: Bool) {
        if on, store.recordsBothCameras {
            store.backend?.setRecordBothCameras(false)
            guard !store.recordsBothCameras else { return }
        }
        store.updateSetup { setup in
            setup.live = on
            if on {
                setup.back.lens = "wide"
                setup.back = Gear.nearest(store.gear.live, setup.back)
            }
        }
    }

    // MARK: Monitor

    private var monitorSection: some View {
        Section {
            lookRow
            Toggle("False Color", isOn: store.screenBinding(\.falseColor))
                .witnessSwitch()
                .accessibilityIdentifier("pro.false_color")
            Toggle("Zebras", isOn: store.screenBinding(\.burnt))
                .witnessSwitch()
                .accessibilityIdentifier("pro.zebras")
            Toggle("Focus Peaking", isOn: store.screenBinding(\.sharp))
                .witnessSwitch()
                .accessibilityIdentifier("pro.peaking")
            Picker("Frame Guide", selection: store.screenBinding(\.frame)) {
                ForEach(Setup.Screen.Frame.allCases, id: \.self) { Text($0 == .none ? "None" : $0.rawValue).tag($0) }
            }
            .tint(.secondary)
            .accessibilityIdentifier("pro.guide")
        } header: {
            Text("Monitor")
        } footer: {
            Text("These only affect the preview.")
        }
    }

    private enum Look: Hashable {
        case builtIn(Setup.Screen.PreviewLook), lut(String)
    }

    private var lookRow: some View {
        let screen = store.setup.screen
        let current: Look = screen.look == .customLUT ? .lut(screen.customLUT) : .builtIn(screen.look)
        let title = screen.look == .customLUT
            ? store.luts.first { $0.filename == screen.customLUT }?.title ?? screen.look.label
            : screen.look.label

        return Menu {
            Picker("Look", selection: Binding(get: { current }, set: selectLook)) {
                ForEach(Setup.Screen.PreviewLook.allCases.filter { $0 != .customLUT }, id: \.self) {
                    Text($0.label).tag(Look.builtIn($0))
                }
                ForEach(store.luts) { Text($0.title).tag(Look.lut($0.filename)) }
            }
            .pickerStyle(.inline)
            .labelsHidden()

            Button("Import LUT…", systemImage: "square.and.arrow.down") { isImportingLUT = true }
                .accessibilityIdentifier("pro.import_lut")
            if !store.luts.isEmpty {
                Menu("Delete LUT", systemImage: "trash") {
                    ForEach(store.luts) { item in
                        Button(item.title, role: .destructive) { store.backend?.deleteLUT(item) }
                    }
                }
            }
        } label: {
            LabeledContent("Look") {
                HStack(spacing: 4) {
                    Text(title).lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down").font(.footnote)
                }
            }
        }
        .foregroundStyle(.primary)
        .accessibilityIdentifier("pro.look")
    }

    private func selectLook(_ look: Look) {
        switch look {
        case .lut(let filename): store.backend?.selectLUT(filename: filename)
        case .builtIn(let builtIn): store.updateSetup { $0.screen.look = builtIn }
        }
    }

    private func importLUT(_ result: Result<[URL], any Error>) {
        switch result {
        case .failure(let error):
            importError = error.localizedDescription
        case .success(let urls):
            guard let url = urls.first else { return }
            let accessed = url.startAccessingSecurityScopedResource()
            Task { @MainActor in
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                do {
                    guard let item = try await store.backend?.importLUT(from: url) else { return }
                    store.backend?.selectLUT(filename: item.filename)
                    WT.hapticNotify(.success)
                    store.showToast("Imported \(item.title)")
                } catch {
                    importError = error.localizedDescription
                    WT.hapticNotify(.error)
                }
            }
        }
    }

    // MARK: Save & Reset

    private var trimmedName: String { newName.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var changesSection: some View {
        Section {
            Button("Save These Settings…") {
                newName = store.ways.now.own ? store.ways.now.name : ""
                isNaming = true
            }
            .accessibilityIdentifier("pro.changed.save")
            Button("Reset") {
                WT.hapticLight()
                store.resetProChanges()
            }
            .disabled(store.phase.isBusy)
            .accessibilityIdentifier("pro.changed.reset")
        }
    }

    private func saveSettings() {
        let name = trimmedName
        guard !name.isEmpty else { return }
        if store.ways.now.own, name == store.ways.now.name {
            store.ways.settle()
        } else {
            store.ways.keep(as: name)
        }
        WT.hapticNotify(.success)
        store.showToast("Saved “\(name)”")
    }
}

// MARK: - Main camera format

/// What the main camera can record right now, and how to change it safely.
@MainActor
private struct LeadFormat {
    let path: WritableKeyPath<Setup, Setup.Camera>
    let camera: Setup.Camera
    let sizes: [[Int]]
    let rates: [Double]
    let colours: [Setup.Colour]
    let codecs: [Setup.Codec]
    let apertures: [Double]
    let isoRange: ClosedRange<Double>
    let canTrack: Bool
    let isTracking: Bool
    let hasTwoCameras: Bool

    var fps: Double { camera.fps.isFinite && camera.fps > 0 ? camera.fps : 30 }

    init(store: WitnessStore) {
        let gear = store.gear
        let setup = store.effectiveSetup()
        let front = store.effectiveIsFront(for: setup)
        path = setup.lead(front: front)
        camera = setup[keyPath: path]
        hasTwoCameras = store.captureCameras == .both

        // Two cameras top out at 4K 30, so higher rates are not offered.
        let two = hasTwoCameras
        let formats = gear.formats(setup, path).filter { !two || $0.beside }
        sizes = Gear.sizes(formats).filter { !two || $0[0] * $0[1] <= 3840 * 2160 }
        rates = Gear.rates(formats, camera).filter { !two || $0 <= 30 }
        let available = Gear.colours(formats, camera)
        colours = [Setup.Colour.log2, .log, .hlg, .normal].filter { available.contains($0) }
        codecs = gear.proRes ? Setup.Codec.allCases : [.hevc]

        let lens = gear.lens(front: path == \Setup.face, camera.lens)
        apertures = lens?.apertures ?? []
        let low = max(20, lens?.iso.first ?? 25)
        isoRange = low...max(low + 100, lens?.iso.last ?? 6400)

        canTrack = !setup.beside && path == \Setup.back && !gear.live.isEmpty
        isTracking = gear.tracks(setup, front: front)
    }

    /// Changes one value and moves the others to the nearest format the camera supports.
    func update(_ store: WitnessStore, keep: Gear.Kept, _ change: (inout Setup.Camera) -> Void) {
        store.updateSetup { setup in
            change(&setup[keyPath: path])
            var trial = setup
            if hasTwoCameras { trial.live = false }
            let formats = store.gear.formats(trial, path)
            guard !formats.isEmpty else { return }
            setup[keyPath: path] = Gear.nearest(formats, setup[keyPath: path], keep: keep, beside: hasTwoCameras)
        }
    }
}

// MARK: - Changes made in Pro

private extension WitnessStore {
    func screenBinding<Value>(_ path: WritableKeyPath<Setup.Screen, Value>) -> Binding<Value> {
        Binding(
            get: { self.setup.screen[keyPath: path] },
            set: { next in self.updateSetup { $0.screen[keyPath: path] = next } }
        )
    }

    /// The current setup with only Pro's own rows put back. Cameras, lenses, sound, files,
    /// and everyday screen choices stay as they are.
    private var proBaseline: Setup {
        let made = ways.now.made
        var next = setup
        next.light.way = made.light.way
        next.light.degrees = made.light.degrees
        next.light.speed = made.light.speed
        next.light.iso = made.light.iso
        next.light.aperture = made.light.aperture
        next.light.whiteByHand = made.light.whiteByHand
        next.light.kelvin = made.light.kelvin
        next.light.tint = made.light.tint
        next.light.focus = made.light.focus
        next.light.distance = made.light.distance
        next.live = made.live
        next.lidar = made.lidar
        next.depth = made.depth
        for path in [\Setup.face, \Setup.back, \Setup.room] as [WritableKeyPath<Setup, Setup.Camera>] {
            next[keyPath: path].width = made[keyPath: path].width
            next[keyPath: path].height = made[keyPath: path].height
            next[keyPath: path].fps = made[keyPath: path].fps
            next[keyPath: path].colour = made[keyPath: path].colour
            next[keyPath: path].codec = made[keyPath: path].codec
        }
        next = fittingFormats(next)
        next.screen.look = made.screen.look
        next.screen.customLUT = made.screen.customLUT
        next.screen.falseColor = made.screen.falseColor
        next.screen.burnt = made.screen.burnt
        next.screen.sharp = made.screen.sharp
        next.screen.frame = made.screen.frame
        return next
    }

    /// Moves each camera to a format this iPhone has, so an unsupported default never reads as a change.
    private func fittingFormats(_ setup: Setup) -> Setup {
        var next = setup
        for path in [\Setup.face, \Setup.back, \Setup.room] as [WritableKeyPath<Setup, Setup.Camera>] {
            let formats = gear.formats(next, path)
            if !formats.isEmpty { next[keyPath: path] = Gear.nearest(formats, next[keyPath: path]) }
        }
        return next
    }

    /// Focus and Brightness live in Controls, so changing only those is not a Pro change.
    var hasProChanges: Bool {
        var baseline = proBaseline
        baseline.light.focus = setup.light.focus
        baseline.light.distance = setup.light.distance
        // A LUT that is loaded but not in use changes nothing.
        if setup.screen.look != .customLUT { baseline.screen.customLUT = setup.screen.customLUT }
        return baseline != fittingFormats(setup)
    }

    func resetProChanges() {
        guard !phase.isBusy else { return }
        let next = proBaseline
        if next.screen.look == .customLUT, next.screen.customLUT != setup.screen.customLUT {
            backend?.selectLUT(filename: next.screen.customLUT)
        }
        setup = next
    }
}

// MARK: - Rows

private struct SliderRow: View {
    let title: String
    let valueText: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var neutral: Double? = nil
    let id: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            LabeledContent(title) {
                Text(valueText).monospacedDigit()
            }
            .accessibilityHidden(true)
            Slider(value: $value, in: range, neutralValue: neutral) {
                Text(title)
            }
            .labelsHidden()
            .accessibilityValue(valueText)
            .accessibilityIdentifier(id)
        }
    }
}

private struct SegmentRow: View {
    let title: String
    let id: String
    /// True is Manual.
    @Binding var selection: Bool

    var body: some View {
        LabeledContent(title) {
            Picker(title, selection: $selection) {
                Text("Auto").tag(false)
                Text("Manual").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .accessibilityIdentifier(id)
        }
    }
}

/// A menu when there is a choice, plain text when there is not.
private struct ChoiceRow<Item: Hashable>: View {
    let title: String
    let items: [Item]
    let current: Item
    let id: String
    let label: (Item) -> String
    let onSelect: (Item) -> Void

    var body: some View {
        let options = items.contains(current) ? items : [current] + items
        Group {
            if options.count > 1 {
                Picker(title, selection: Binding(get: { current }, set: { onSelect($0) })) {
                    ForEach(options, id: \.self) { Text(label($0)).tag($0) }
                }
                .tint(.secondary)
            } else {
                LabeledContent(title, value: label(current))
            }
        }
        .monospacedDigit()
        .accessibilityIdentifier(id)
    }
}
