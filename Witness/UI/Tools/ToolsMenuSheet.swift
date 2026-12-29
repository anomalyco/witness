import SwiftUI

/// Every on-set tool, one line each. The setup chosen at the start decides what comes first.
struct ToolsMenuSheet: View {
    let store: WitnessStore
    let router: WitnessRouter

    private struct Tool: Identifiable {
        let id: String
        let title: String
        let detail: String
        let symbol: String
        /// Only when it matters.
        var value: String? = nil
        var isWarning = false
        let action: @MainActor () -> Void
    }

    private struct ToolGroup: Identifiable {
        let title: String
        let tools: [Tool]
        var id: String { title }
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(groups) { group in
                    Section(group.title) {
                        ForEach(group.tools) { row($0) }
                    }
                }
                Section {
                    row(settings)
                    row(feedback)
                }
            }
            .witnessSheetForm()
            .navigationTitle("Tools")
            .navigationBarTitleDisplayMode(.inline)
            .containerBackground(.clear, for: .navigation)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Close", systemImage: "xmark") { router.activeSheet = nil }
                        .accessibilityIdentifier("tools.close")
                }
            }
        }
        .tint(WT.ink)
    }

    private func row(_ tool: Tool) -> some View {
        Button {
            WT.hapticLight()
            tool.action()
        } label: {
            HStack(spacing: 12) {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(tool.title)
                            .foregroundStyle(.primary)
                        if !tool.detail.isEmpty {
                            Text(tool.detail)
                                .font(.subheadline)
                                .foregroundStyle(Color.white.opacity(0.75))
                        }
                    }
                } icon: {
                    Image(systemName: tool.symbol)
                        .foregroundStyle(.primary)
                }
                Spacer(minLength: 8)
                if let value = tool.value {
                    Text(value)
                        .font(.subheadline)
                        .monospacedDigit()
                        .foregroundStyle(tool.isWarning ? AnyShapeStyle(WT.warn) : AnyShapeStyle(.secondary))
                        .lineLimit(1)
                }
            }
            .contentShape(Rectangle())
        }
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(tool.title)
        .accessibilityValue(tool.value ?? "")
        .accessibilityHint(tool.detail)
        .accessibilityIdentifier(tool.id)
    }

    // MARK: - Groups

    private var groups: [ToolGroup] {
        let companion = store.setupMode == .companion
        let before = ToolGroup(title: "Before the take", tools: companion ? [acam, slate, markers] : [slate, acam, markers])
        let onSet = ToolGroup(title: "On set", tools: [guidedSet, audio, cleanPlate, chart, scripts, practicalLight])
        let measure = ToolGroup(title: "Measure", tools: [ruler, flicker, calibration])
        return store.setupMode == .scan ? [measure, before, onSet] : [before, onSet, measure]
    }

    // MARK: - Before the take

    private var slate: Tool {
        Tool(
            id: "tools.slate", title: "Slate", detail: "Set the scene and take, then clap",
            symbol: "movieclapper",
            value: "\(store.slate.scene)\(store.slate.shot), take \(store.slate.take)"
        ) { router.openCover(.slate) }
    }

    private var acam: Tool {
        let body = store.acam.body.trimmingCharacters(in: .whitespacesAndNewlines)
        return Tool(
            id: "tools.acam", title: "A-Cam Notes", detail: "Save your main camera’s lens and settings",
            symbol: "camera", value: body.isEmpty ? nil : body
        ) { router.openSheet(.acam) }
    }

    private var markers: Tool {
        Tool(
            id: "tools.markers", title: "Tracking Markers", detail: "Show tracking marks on this screen",
            symbol: "plus.viewfinder"
        ) { router.openMarkers() }
    }

    // MARK: - On set

    private var guidedSet: Tool {
        Tool(
            id: "tools.guided", title: ToolCapture.guidedSet.title,
            detail: "Scan, light, take, plate, and sound in one go", symbol: "list.bullet.clipboard"
        ) { begin(.guidedSet) }
    }

    private var audio: Tool {
        Tool(
            id: "tools.audio", title: "Room Tone & Audio", detail: "Record the room or check your mics",
            symbol: "waveform", value: store.audioRoute.isExternal ? store.audioRoute.inputName : nil
        ) { router.openSheet(.audio) }
    }

    private var cleanPlate: Tool {
        Tool(
            id: "tools.clean_plate", title: ToolCapture.cleanPlate.title, detail: "Photograph the empty frame",
            symbol: "photo"
        ) { begin(.cleanPlate) }
    }

    private var chart: Tool {
        Tool(
            id: "tools.chart", title: ToolCapture.chart.title, detail: "Photograph a chart or ball",
            symbol: "swatchpalette"
        ) { begin(.chart) }
    }

    private var scripts: Tool {
        let count = store.scripts.filter { !$0.isArchived }.count
        let saved = count == 0 ? nil : count == 1 ? "1 script" : "\(count) scripts"
        return Tool(
            id: "tools.scripts", title: "Scripts", detail: "Saved scripts and teleprompter",
            symbol: "text.alignleft", value: store.setup.script.on ? "On" : saved
        ) { router.openScripts() }
    }

    private var practicalLight: Tool {
        Tool(
            id: "tools.ride", title: "Practical Light", detail: "Light a face with this screen",
            symbol: "lightbulb.max", value: store.setup.elevator.on || store.isRideActive ? "On" : nil
        ) {
            // Leaves a button beside the shutter, so the light can also run during a take.
            store.updateSetup { $0.elevator.on = true }
            router.openCover(.ride)
        }
    }

    // MARK: - Measure

    private var ruler: Tool {
        let count = store.survey.points.count
        let hasLiDAR = store.gear.laser || store.isSimulated
        return Tool(
            id: "tools.ruler", title: "Ruler",
            detail: hasLiDAR ? "Measure real distances" : "Measure real distances, less exact without LiDAR",
            symbol: "ruler", value: count == 0 ? nil : count == 1 ? "1 point" : "\(count) points"
        ) {
            router.activeSheet = nil
            router.closeControls()
            store.backend?.setSurveyActive(true)
        }
    }

    private var flicker: Tool {
        let reading = store.flicker
        let flickers = reading.systemFlickerSignal || ["moderate", "severe"].contains(reading.severity)
        return Tool(
            id: "tools.flicker", title: "Flicker Check", detail: "Find flickering lights before you film",
            symbol: "lightbulb.led", value: flickers ? "Flicker found" : nil, isWarning: true
        ) { router.openSheet(.flicker) }
    }

    private var calibration: Tool {
        Tool(
            id: "tools.calibration", title: "Lens Calibration", detail: "Measure this iPhone’s lenses",
            symbol: "camera.aperture", value: store.isCalibrating ? "Running" : nil
        ) { router.openSheet(.calibration) }
    }

    // MARK: - Settings & Feedback

    private var settings: Tool {
        let target = store.activeStorageTarget
        return Tool(
            id: "tools.settings", title: "Settings", detail: "", symbol: "gearshape",
            value: target.flatMap { $0.kind == .internalDisk ? nil : $0.name }
        ) { router.openSettings() }
    }

    private var feedback: Tool {
        Tool(
            id: "tools.feedback", title: "Send Feedback", detail: "", symbol: "exclamationmark.bubble"
        ) { router.openFeedback() }
    }

    private func begin(_ tool: ToolCapture) {
        router.activeSheet = nil
        router.closeControls()
        store.backend?.beginToolCapture(tool)
    }
}
