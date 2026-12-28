import SwiftUI

struct ToolsMenuSheet: View {
    let store: WitnessStore
    let router: WitnessRouter

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum StatusDot: Equatable {
        case ok
        case warn

        var color: Color {
            switch self {
            case .ok: WT.ok
            case .warn: WT.warn
            }
        }
    }

    private struct ToolItem: Identifiable {
        let id: String
        let title: String
        let symbol: String
        let status: String
        var statusDot: StatusDot? = nil
        let action: @MainActor () -> Void

        var accessibilityValue: String {
            switch statusDot {
            case .none:
                return status
            case .ok:
                let lower = status.lowercased()
                if lower == "on" || lower == "running" {
                    return status
                }
                return "\(status), active"
            case .warn:
                return "\(status), warning"
            }
        }
    }

    var body: some View {
        let items = gridItems

        VStack(spacing: 0) {
            WitnessSheetHeader(
                title: "Tools",
                subtitle: "On-set VFX & supervisor",
                onClose: { router.activeSheet = nil },
                closeID: "tools.close"
            )

            GeometryReader { geo in
                let columnCount = geo.size.width > 620 ? 3 : 2
                let columns = Array(
                    repeating: GridItem(.flexible(), spacing: 10, alignment: .top),
                    count: columnCount
                )

                ScrollView(.vertical) {
                    VStack(spacing: 14) {
                        LazyVGrid(columns: columns, spacing: 10) {
                            ForEach(items) { item in
                                toolTile(item)
                            }
                        }

                        settingsSection
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
                    .padding(.bottom, 20)
                }
                .scrollIndicators(.hidden)
                .scrollBounceBehavior(.basedOnSize, axes: .vertical)
                .scrollEdgeEffectStyle(.soft, for: .vertical)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(WT.sheet.ignoresSafeArea())
        .presentationBackground(WT.sheet)
        .tint(WT.ink)
        .preferredColorScheme(.dark)
    }

    // MARK: - Items

    @MainActor
    private var gridItems: [ToolItem] {
        [
            ToolItem(
                id: "tools.slate",
                title: "Smart Slate",
                symbol: "film",
                status: store.slate.shortCode,
                action: { router.openCover(.slate) }
            ),
            ToolItem(
                id: "tools.markers",
                title: "Tracking Markers",
                symbol: "plus.viewfinder",
                status: store.trackingMarkers.style.label,
                action: { router.openMarkers(checkerboard: false) }
            ),
            ToolItem(
                id: "tools.ruler",
                title: "AR Ruler & Survey",
                symbol: "ruler",
                status: surveyStatus,
                statusDot: store.survey.active ? .ok : nil,
                action: {
                    router.activeSheet = nil
                    router.closePro()
                    store.backend?.setSurveyActive(true)
                }
            ),
            ToolItem(
                id: "tools.flicker",
                title: "Flicker Detector",
                symbol: "waveform.path.ecg",
                status: flickerStatus,
                statusDot: flickerDot,
                action: { router.openSheet(.flicker) }
            ),
            ToolItem(
                id: "tools.acam",
                title: "A-Cam Report",
                symbol: "camera.on.rectangle",
                status: acamStatus,
                action: { router.openSheet(.acam) }
            ),
            ToolItem(
                id: "tools.calibration",
                title: "Lens Calibration",
                symbol: "camera.aperture",
                status: calibrationStatus,
                statusDot: store.isCalibrating ? .ok : nil,
                action: { router.openSheet(.calibration) }
            ),
            ToolItem(
                id: "tools.audio",
                title: "Audio & Room Tone",
                symbol: "waveform",
                status: store.audioRoute.isExternal ? "External" : "Dual-mic",
                statusDot: audioDot,
                action: { router.openSheet(.audio) }
            ),
            ToolItem(
                id: "tools.prompter",
                title: "Teleprompter",
                symbol: "text.alignleft",
                status: store.setup.script.on ? "On" : "Off",
                statusDot: store.setup.script.on ? .ok : nil,
                action: { router.openSheet(.prompter) }
            ),
            ToolItem(
                id: "tools.ride",
                title: "Practical Light",
                symbol: "lightbulb.max",
                status: practicalLightStatus,
                statusDot: store.isRideActive ? .ok : nil,
                action: { router.openCover(.ride) }
            ),
            ToolItem(
                id: "tools.offload",
                title: "Wi-Fi Offload",
                symbol: "wifi",
                status: store.offload.isRunning ? "Running" : "Off",
                statusDot: offloadDot,
                action: { router.openOffload() }
            ),
        ]
    }

    // MARK: - Live Status

    @MainActor
    private var surveyStatus: String {
        let count = store.survey.points.count
        if count == 0 { return "LiDAR" }
        return count == 1 ? "1 pt" : "\(count) pts"
    }

    @MainActor
    private var flickerStatus: String {
        if let hz = store.flicker.detectedHz, hz.isFinite, hz > 0 {
            return "\(Int(hz.rounded())) Hz"
        }
        if store.setup.light.mains > 0 {
            return "\(store.setup.light.mains) Hz mains"
        }
        return "40–400 Hz"
    }

    @MainActor
    private var flickerDot: StatusDot? {
        guard store.flicker.isAnalyzing else { return nil }
        let severity = store.flicker.severity
        if severity == "moderate" || severity == "severe" || store.flicker.systemFlickerSignal {
            return .warn
        }
        return .ok
    }

    @MainActor
    private var acamStatus: String {
        let body = store.acam.body.trimmingCharacters(in: .whitespacesAndNewlines)
        return body.isEmpty ? "Not set" : body
    }

    @MainActor
    private var calibrationStatus: String {
        if store.isCalibrating { return "Running" }
        let count = store.calibrations.count
        if count == 0 { return "Run" }
        return count == 1 ? "1 lens" : "\(count) lenses"
    }

    @MainActor
    private var audioDot: StatusDot? {
        switch store.roomTone.phase {
        case .recording:
            return store.roomTone.spikes.isEmpty ? .ok : .warn
        case .countdown:
            return .ok
        case .idle, .done, .failed:
            break
        }
        if store.isRecordingWildTrack { return .ok }
        switch store.irSnapshot.phase {
        case .armed, .capturing, .analyzing:
            return .ok
        case .idle, .done, .failed:
            return nil
        }
    }

    @MainActor
    private var practicalLightStatus: String {
        let preset = store.setup.elevator.preset.trimmingCharacters(in: .whitespacesAndNewlines)
        if preset.isEmpty { return "Elevator" }
        return preset.lowercased() == "tv" ? "TV" : preset.capitalized
    }

    @MainActor
    private var offloadDot: StatusDot? {
        guard store.offload.isRunning else { return nil }
        if let message = store.offload.errorMessage, !message.isEmpty {
            return .warn
        }
        return .ok
    }

    @MainActor
    private var settingsStatus: String {
        let name = store.activeStorageTarget?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? "iPhone" : name
    }

    // MARK: - Subviews

    @MainActor
    private func toolTile(_ item: ToolItem) -> some View {
        Button {
            WT.hapticLight()
            item.action()
        } label: {
            VStack(alignment: .leading, spacing: 7) {
                Image(systemName: item.symbol)
                    .font(.system(size: 17, weight: .medium))
                    .symbolRenderingMode(.monochrome)
                    .foregroundStyle(WT.ink)
                    .frame(width: 26, height: 20, alignment: .leading)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(WT.ink)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)

                    HStack(spacing: 5) {
                        if let dot = item.statusDot {
                            Circle()
                                .fill(dot.color)
                                .frame(width: 6, height: 6)
                                .transition(.opacity)
                                .accessibilityHidden(true)
                        }
                        Text(item.status)
                            .font(.system(size: 12, weight: .medium).monospacedDigit())
                            .foregroundStyle(WT.inkSecondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .animation(WT.motion(WT.quick, reduce: reduceMotion), value: item.statusDot)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 74, alignment: .leading)
            .background(
                WT.row,
                in: RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous)
                    .strokeBorder(WT.hairlineSoft, lineWidth: WT.hairlineWidth)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(WitnessPressStyle(pressedScale: 0.97))
        .accessibilityLabel(item.title)
        .accessibilityValue(item.accessibilityValue)
        .accessibilityIdentifier(item.id)
    }

    @MainActor
    private var settingsSection: some View {
        let storageLabel = settingsStatus

        return WitnessSection {
            Button {
                WT.hapticLight()
                router.openSheet(.settings)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "gearshape")
                        .font(.system(size: 17, weight: .medium))
                        .symbolRenderingMode(.monochrome)
                        .foregroundStyle(WT.ink)
                        .frame(width: 22, height: 22, alignment: .leading)
                        .accessibilityHidden(true)

                    Text("Settings")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(WT.ink)
                        .lineLimit(1)

                    Spacer(minLength: 8)

                    HStack(spacing: 6) {
                        Text(storageLabel)
                            .font(.system(size: 13.5, weight: .medium).monospacedDigit())
                            .foregroundStyle(WT.inkSecondary)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(WT.inkTertiary)
                            .accessibilityHidden(true)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, minHeight: 48)
                .contentShape(Rectangle())
            }
            .buttonStyle(WitnessPressStyle(pressedScale: 0.985))
            .accessibilityLabel("Settings")
            .accessibilityValue(storageLabel)
            .accessibilityIdentifier("tools.settings")
        }
    }
}
