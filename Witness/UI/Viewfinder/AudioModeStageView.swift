import Foundation
import SwiftUI

struct AudioModeStageView: View {
    let store: WitnessStore
    var router: WitnessRouter? = nil
    var attachTarget: RecordingBundle? = nil
    var isEmbeddedInSheet: Bool = false
    var submodeOverride: AudioSubmode? = nil

    @State private var localAttachToLast: Bool = false
    @State private var localWildNote: String = ""
    @State private var localIRMethodOverride: IRSnapshot.Method? = nil
    @State private var localGain: Double? = nil
    @State private var isDraggingGain: Bool = false
    @State private var gainResyncTask: Task<Void, Never>? = nil
    @FocusState private var isWildNoteFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    private static let roomToneDurations: [Int] = [10, 15, 30]
    private static let wildTags: [String] = ["Dialogue", "Foley", "Ambience", "SFX", "Note"]

    // MARK: - Derived State

    private var attachToLastRecording: Bool {
        get { router?.audioAttachToLast ?? localAttachToLast }
        nonmutating set {
            if let router {
                router.audioAttachToLast = newValue
            } else {
                localAttachToLast = newValue
            }
        }
    }

    private var wildNote: String {
        get { router?.wildNoteDraft ?? localWildNote }
        nonmutating set {
            if let router {
                router.wildNoteDraft = newValue
            } else {
                localWildNote = newValue
            }
        }
    }

    private var wildNoteBinding: Binding<String> {
        Binding(
            get: { wildNote },
            set: { wildNote = $0 }
        )
    }

    private var effectiveSubmode: AudioSubmode {
        if let submodeOverride { return submodeOverride }
        if !isEmbeddedInSheet && store.mode == .doItAll && store.doItAll.active && store.doItAll.current == .roomTone {
            return .roomTone
        }
        return store.audioSubmode
    }

    private var isActiveDoItAllStage: Bool {
        !isEmbeddedInSheet && store.mode == .doItAll && store.doItAll.active
    }

    private var explicitTarget: RecordingBundle? {
        attachTarget ?? store.appendTarget
    }

    private var effectiveTarget: RecordingBundle? {
        if isActiveDoItAllStage {
            return nil
        }
        if let explicit = explicitTarget {
            return explicit
        }
        return attachToLastRecording ? store.lastRecording : nil
    }

    private var hasAttachTargetRow: Bool {
        isActiveDoItAllStage || explicitTarget != nil || store.lastRecording != nil
    }

    private var isMicDenied: Bool {
        store.permissions.microphone == .denied
    }

    private var isRoomToneActive: Bool {
        switch store.roomTone.phase {
        case .countdown, .recording: true
        case .idle, .done, .failed: false
        }
    }

    private var isIRBusy: Bool {
        switch store.irSnapshot.phase {
        case .armed, .capturing, .analyzing: true
        case .idle, .done, .failed: false
        }
    }

    private var isAudioCaptureBusy: Bool {
        isRoomToneActive || store.isRecordingWildTrack || isIRBusy
    }

    private var selectedIRMethod: IRSnapshot.Method {
        router?.selectedIRMethod ?? localIRMethodOverride ?? store.irSnapshot.method
    }

    private var supportsFOA: Bool {
        store.gear.supportsFOA || store.audioRoute.supportsFOA
    }

    private var displayedGain: Double {
        localGain ?? clampedGain(Double(store.audioRoute.inputGain))
    }

    private var submodeBinding: Binding<AudioSubmode> {
        Binding(
            get: { store.audioSubmode },
            set: { next in
                guard store.audioSubmode != next else { return }
                if let backend = store.backend {
                    backend.selectAudioSubmode(next)
                } else {
                    store.audioSubmode = next
                }
            }
        )
    }

    private var roomToneDurationBinding: Binding<Int> {
        Binding(
            get: { store.setup.sound.roomToneSeconds },
            set: { seconds in
                store.updateSetup { $0.sound.roomToneSeconds = seconds }
            }
        )
    }

    private var irMethodBinding: Binding<IRSnapshot.Method> {
        Binding(
            get: { selectedIRMethod },
            set: { next in
                if let router {
                    router.selectedIRMethod = next
                } else {
                    localIRMethodOverride = next
                }
                switch store.irSnapshot.phase {
                case .idle, .done, .failed:
                    if store.irSnapshot.method != next {
                        store.irSnapshot.method = next
                    }
                case .armed, .capturing, .analyzing:
                    break
                }
            }
        )
    }

    private var inputGainBinding: Binding<Double> {
        Binding(
            get: { displayedGain },
            set: { next in
                let clamped = clampedGain(next)
                localGain = clamped
                store.updateSetup { $0.sound.inputGain = clamped }
                store.backend?.setInputGain(Float(clamped))
                if !isDraggingGain {
                    scheduleGainResync()
                }
            }
        )
    }

    private func scheduleGainResync() {
        gainResyncTask?.cancel()
        gainResyncTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, !isDraggingGain else { return }
            localGain = nil
        }
    }

    private var activeFormatCaption: String {
        let summary = store.audioSummary
        let hz = summary.sampleRate > 0 ? summary.sampleRate : store.audioRoute.sampleRate
        let safeHz = (hz.isFinite && hz > 0) ? hz : 48_000
        let khz = safeHz / 1000.0
        let rate = abs(khz - khz.rounded()) < 0.01
            ? "\(Int(khz.rounded())) kHz"
            : String(format: "%.1f kHz", khz)
        let bits = summary.bitDepth > 0 ? summary.bitDepth : 24
        return "\(rate) · \(bits)-bit"
    }

    // MARK: - Body

    var body: some View {
        GeometryReader { geo in
            let width = max(0, geo.size.width)
            let height = max(0, geo.size.height)
            let isWide = width >= 560
            let contentWidth = max(0, width - 32)
            let isCompactHeight = verticalSizeClass == .compact

            VStack(spacing: 0) {
                if isEmbeddedInSheet {
                    WitnessSegmentedBar(
                        items: AudioSubmode.allCases,
                        selection: submodeBinding,
                        label: \.label,
                        idPrefix: "audio.submode",
                        compact: isCompactHeight || width < 380
                    )
                    .disabled(isAudioCaptureBusy)
                    .opacity(isAudioCaptureBusy ? 0.5 : 1.0)
                    .padding(.horizontal, 16)
                    .padding(.top, 4)
                    .padding(.bottom, isCompactHeight ? 8 : 10)
                }

                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: isCompactHeight ? 10 : 12) {
                        if isMicDenied {
                            micDeniedRow
                        }

                        if effectiveSubmode != .console, hasAttachTargetRow {
                            attachTargetRow
                        }

                        switch effectiveSubmode {
                        case .roomTone:
                            roomToneStage(isWide: isWide, contentWidth: contentWidth)
                        case .wild:
                            wildTrackStage(isWide: isWide)
                        case .ir:
                            irStage(isWide: isWide, contentWidth: contentWidth)
                        case .console:
                            consoleStage(isWide: width >= 620)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, isEmbeddedInSheet ? 2 : 8)
                    .padding(.bottom, isEmbeddedInSheet ? 24 : 18)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollIndicators(.hidden)
                .scrollBounceBehavior(.basedOnSize)
                .scrollEdgeEffectStyle(.soft, for: .vertical)
                .scrollDismissesKeyboard(.interactively)
            }
            .frame(width: width, height: height, alignment: .top)
        }
        .background(isEmbeddedInSheet ? WT.sheet : WT.base)
        .tint(WT.ink)
        .onAppear {
            if effectiveSubmode == .console {
                store.backend?.refreshAudioRoute()
            }
        }
        .onChange(of: effectiveSubmode) { _, next in
            if next != .wild {
                isWildNoteFocused = false
            }
            if next == .console {
                store.backend?.refreshAudioRoute()
            }
        }
        .onChange(of: store.lastRecording?.id) { oldID, newID in
            if oldID != newID {
                attachToLastRecording = false
            }
        }
        .onChange(of: store.isRecordingWildTrack) { wasRecording, isRecording in
            if wasRecording && !isRecording {
                wildNote = ""
            }
        }
        .onChange(of: store.irSnapshot.method) { _, next in
            if let router {
                router.selectedIRMethod = next
            } else {
                localIRMethodOverride = next
            }
        }
        .onChange(of: store.audioRoute.inputGain) { _, _ in
            guard !isDraggingGain else { return }
            localGain = nil
        }
        .onDisappear {
            gainResyncTask?.cancel()
            gainResyncTask = nil
        }
    }

    // MARK: - Inline Context Rows

    private var micDeniedRow: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(WT.tally)
                .frame(width: 6, height: 6)

            Text("Microphone access is off")
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(WT.ink)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                WT.hapticLight()
                WT.openAppSettings()
            } label: {
                Text("Settings")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(WT.ink)
                    .padding(.horizontal, 12)
                    .frame(height: 30)
                    .background(WT.elevated, in: .capsule)
                    .overlay {
                        Capsule()
                            .strokeBorder(WT.hairlineStrong, lineWidth: WT.hairlineWidth)
                    }
                    .frame(minHeight: WT.hitMin)
                    .contentShape(Rectangle())
            }
            .buttonStyle(WitnessPressStyle())
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityLabel("Open Settings for microphone access")
            .accessibilityIdentifier("audio.mic_denied.settings")
        }
        .padding(.horizontal, 14)
        .frame(minHeight: WT.rowHeight)
        .background(WT.row, in: RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous)
                .strokeBorder(WT.tally.opacity(0.30), lineWidth: 0.75)
        }
    }

    @ViewBuilder
    private var attachTargetRow: some View {
        if isActiveDoItAllStage {
            let trimmedDoItAll = store.doItAll.bundleName.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedActive = (store.activeBundleName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let name = !trimmedDoItAll.isEmpty ? trimmedDoItAll : (!trimmedActive.isEmpty ? trimmedActive : "Active Do It All bundle")
            HStack(spacing: 6) {
                Image(systemName: "link")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(WT.inkSecondary)
                Text("Attaching to")
                    .font(.system(size: 12.5))
                    .foregroundStyle(WT.inkSecondary)
                    .fixedSize(horizontal: true, vertical: false)
                Text(name)
                    .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(WT.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 2)
            .frame(minHeight: 24)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Attaching to \(name)")
            .accessibilityIdentifier("audio.attach.do_it_all")
        } else if let explicit = explicitTarget {
            let name = targetDisplayName(explicit)
            HStack(spacing: 6) {
                Image(systemName: "link")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(WT.inkSecondary)
                Text("Attaching to")
                    .font(.system(size: 12.5))
                    .foregroundStyle(WT.inkSecondary)
                    .fixedSize(horizontal: true, vertical: false)
                Text(name)
                    .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(WT.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 2)
            .frame(minHeight: 24)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Attaching to \(name)")
            .accessibilityIdentifier("audio.attach.explicit")
        } else if let last = store.lastRecording {
            let name = targetDisplayName(last)
            HStack(spacing: 8) {
                Button {
                    withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
                        attachToLastRecording = !attachToLastRecording
                    }
                    WT.hapticSelect()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: attachToLastRecording ? "checkmark.circle.fill" : "link")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(attachToLastRecording ? WT.ink : WT.inkSecondary)
                        Text("Attach to \(name)")
                            .font(.system(size: 12.5, weight: attachToLastRecording ? .semibold : .medium).monospacedDigit())
                            .foregroundStyle(attachToLastRecording ? WT.ink : WT.inkSecondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .padding(.horizontal, 11)
                    .frame(height: 30)
                    .background(attachToLastRecording ? WT.elevated : WT.row, in: .capsule)
                    .overlay {
                        Capsule()
                            .strokeBorder(
                                attachToLastRecording ? WT.ink.opacity(0.55) : WT.hairlineSoft,
                                lineWidth: attachToLastRecording ? 0.9 : WT.hairlineWidth
                            )
                    }
                    .frame(minHeight: WT.hitMin, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(WitnessPressStyle(pressedScale: 0.97))
                .disabled(isAudioCaptureBusy)
                .opacity(isAudioCaptureBusy ? 0.5 : 1.0)
                .accessibilityLabel("Attach to \(name)")
                .accessibilityValue(attachToLastRecording ? "On" : "Off")
                .accessibilityAddTraits(.isToggle)
                .accessibilityIdentifier("audio.attach.toggle")

                Spacer(minLength: 4)

                Text(attachToLastRecording ? "Linked" : "Standalone")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(attachToLastRecording ? WT.inkSecondary : WT.inkTertiary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .accessibilityHidden(true)
            }
            .padding(.vertical, -4)
        }
    }

    private var slimMeter: some View {
        SlimLiveMeterStrip(
            meterHub: store.meterHub,
            fallback: store.audioSummary,
            inputName: store.audioRoute.inputName,
            isMuted: isMicDenied,
            onResetClip: { store.backend?.resetClipHold() }
        )
    }

    // MARK: - 1. Room Tone

    @ViewBuilder
    private func roomToneStage(isWide: Bool, contentWidth: CGFloat) -> some View {
        let rt = store.roomTone
        if isWide {
            let leftWidth = max(0, floor((contentWidth - 14) * 0.45))
            HStack(alignment: .top, spacing: 14) {
                VStack(spacing: 12) {
                    roomToneDurationBar
                    roomToneHero(rt)
                    roomToneActions(rt, stacked: leftWidth < 330)
                    slimMeter
                }
                .frame(width: leftWidth)

                roomToneInstrumentPanel(rt)
                    .frame(maxWidth: .infinity)
            }
        } else {
            VStack(spacing: 12) {
                slimMeter
                roomToneDurationBar
                roomToneHero(rt)
                roomToneInstrumentPanel(rt)
                roomToneActions(rt, stacked: contentWidth < 330)
            }
        }
    }

    private var roomToneDurationBar: some View {
        WitnessSegmentedBar(
            items: Self.roomToneDurations,
            selection: roomToneDurationBinding,
            label: { "\($0)s" },
            idPrefix: "audio.roomtone.duration",
            compact: true
        )
        .disabled(isRoomToneActive)
        .opacity(isRoomToneActive ? 0.5 : 1.0)
        .accessibilityLabel("Room tone duration")
    }

    private func roomToneHero(_ rt: RoomToneSnapshot) -> some View {
        let status = roomToneStatus(rt)
        let progress = roomToneProgress(rt)
        let progressColor: Color = {
            switch rt.phase {
            case .recording: WT.tally
            case .done: rt.isClean ? WT.ok : WT.warn
            case .idle, .countdown, .failed: WT.inkTertiary
            }
        }()

        return VStack(spacing: 6) {
            roomToneTimerText(rt)
                .frame(maxWidth: .infinity)
                .accessibilityIdentifier("audio.roomtone.timer")

            HStack(spacing: 6) {
                Circle()
                    .fill(status.dot)
                    .frame(width: 6, height: 6)
                Text(status.text)
                    .font(.system(size: 13, weight: .medium).monospacedDigit())
                    .foregroundStyle(status.textColor)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(status.text)
            .accessibilityIdentifier("audio.roomtone.status")

            GeometryReader { barGeo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(WT.row)
                    if progress > 0 {
                        Capsule()
                            .fill(progressColor)
                            .frame(width: max(2.5, barGeo.size.width * progress))
                    }
                }
            }
            .frame(height: 2.5)
            .padding(.top, 4)
            .animation(
                (rt.phase == .recording && !reduceMotion) ? .linear(duration: 0.1) : nil,
                value: progress
            )
            .accessibilityHidden(true)
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func roomToneTimerText(_ rt: RoomToneSnapshot) -> some View {
        let configured = Double(max(1, store.setup.sound.roomToneSeconds))
        let targetSeconds = (rt.targetSeconds.isFinite && rt.targetSeconds > 0) ? rt.targetSeconds : configured

        switch rt.phase {
        case .countdown:
            let count = max(1, rt.countdownRemaining)
            Text("\(count)")
                .font(.system(size: 40, weight: .semibold).monospacedDigit())
                .foregroundStyle(WT.ink)
                .lineLimit(1)
                .accessibilityLabel("Countdown \(count)")

        case .recording:
            let elapsed = Formatters.duration(max(0, rt.elapsedSeconds), showTenths: true)
            let target = paddedWholeDuration(targetSeconds)
            let elapsedPart: Text = Text(elapsed)
                .font(.system(size: 40, weight: .semibold).monospacedDigit())
                .foregroundStyle(WT.ink)
            let targetPart: Text = Text(" / \(target)")
                .font(.system(size: 22, weight: .medium).monospacedDigit())
                .foregroundStyle(WT.inkTertiary)
            Text("\(elapsedPart)\(targetPart)")
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .accessibilityLabel("\(elapsed) of \(target)")

        case .done:
            let finalSeconds = (rt.elapsedSeconds.isFinite && rt.elapsedSeconds > 0) ? rt.elapsedSeconds : targetSeconds
            let formatted = Formatters.duration(finalSeconds, showTenths: true)
            Text(formatted)
                .font(.system(size: 40, weight: .semibold).monospacedDigit())
                .foregroundStyle(WT.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .accessibilityLabel("Recorded \(formatted)")

        case .idle, .failed:
            let ready = paddedWholeDuration(configured)
            Text(ready)
                .font(.system(size: 40, weight: .medium).monospacedDigit())
                .foregroundStyle(WT.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .accessibilityLabel("Target duration \(ready)")
        }
    }

    private func roomToneStatus(_ rt: RoomToneSnapshot) -> (dot: Color, text: String, textColor: Color) {
        switch rt.phase {
        case .idle:
            return (WT.inkTertiary, "Ready · \(activeFormatCaption)", WT.inkSecondary)
        case .countdown:
            return (WT.warn, "Starting — stay quiet", WT.ink)
        case .recording:
            if rt.spikes.isEmpty {
                return (WT.tally, "Stay quiet", WT.ink)
            }
            let count = rt.spikes.count
            return (WT.warn, "\(count) \(count == 1 ? "spike" : "spikes") detected", WT.warn)
        case .done:
            if rt.isClean {
                return (WT.ok, "Clean · 0 spikes", WT.ok)
            }
            if !rt.spikes.isEmpty {
                let count = rt.spikes.count
                return (WT.warn, "\(count) \(count == 1 ? "spike" : "spikes") detected", WT.warn)
            }
            return (WT.warn, "Elevated floor · \(WT.dbString(rt.noiseFloorDBFS)) dBFS", WT.warn)
        case .failed:
            let trimmed = rt.errorMessage?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return (WT.tally, trimmed.isEmpty ? "Room tone capture failed" : trimmed, WT.tally)
        }
    }

    private func roomToneProgress(_ rt: RoomToneSnapshot) -> CGFloat {
        switch rt.phase {
        case .idle, .countdown, .failed:
            return 0
        case .done:
            return 1
        case .recording:
            let target = (rt.targetSeconds.isFinite && rt.targetSeconds > 0)
                ? rt.targetSeconds
                : Double(max(1, store.setup.sound.roomToneSeconds))
            let elapsed = rt.elapsedSeconds.isFinite ? max(0, rt.elapsedSeconds) : 0
            return CGFloat(min(max(elapsed / target, 0), 1))
        }
    }

    private func roomToneInstrumentPanel(_ rt: RoomToneSnapshot) -> some View {
        let floorValid = rt.noiseFloorDBFS.isFinite && rt.noiseFloorDBFS > -90
        let floorColor: Color = {
            guard floorValid else { return WT.inkTertiary }
            if rt.noiseFloorDBFS >= -35 { return WT.warn }
            if rt.phase == .done && rt.isClean { return WT.ok }
            return WT.ink
        }()
        let rmsValid = rt.currentRMSDBFS.isFinite && rt.currentRMSDBFS > -90
        let lufsValid = rt.lufsM.isFinite && rt.lufsM > -70

        return VStack(spacing: 0) {
            RoomToneTraceChart(snapshot: rt, height: 118)
                .padding(.horizontal, 10)
                .padding(.top, 10)
                .padding(.bottom, 10)

            WitnessDivider(leading: 0)

            HStack(spacing: 0) {
                statCell(
                    label: "FLOOR",
                    value: WT.dbString(rt.noiseFloorDBFS),
                    valueColor: floorColor,
                    spokenValue: floorValid ? "\(WT.dbString(rt.noiseFloorDBFS)) dBFS" : "silent",
                    showTrailingDivider: true
                )
                statCell(
                    label: "RMS",
                    value: WT.dbString(rt.currentRMSDBFS),
                    valueColor: rmsValid ? WT.ink : WT.inkTertiary,
                    spokenValue: rmsValid ? "\(WT.dbString(rt.currentRMSDBFS)) dBFS" : "silent",
                    showTrailingDivider: true
                )
                statCell(
                    label: "PEAK",
                    value: WT.dbString(rt.peakDBFS),
                    valueColor: peakColor(rt.peakDBFS),
                    spokenValue: (rt.peakDBFS.isFinite && rt.peakDBFS > -90) ? "\(WT.dbString(rt.peakDBFS)) dBFS" : "silent",
                    showTrailingDivider: true
                )
                statCell(
                    label: "LUFS-M",
                    value: WT.lufsString(rt.lufsM),
                    valueColor: lufsValid ? WT.ink : WT.inkTertiary,
                    spokenValue: lufsValid ? "\(WT.lufsString(rt.lufsM)) LUFS" : "unavailable",
                    showTrailingDivider: false
                )
            }

            WitnessDivider(leading: 0)

            HStack(spacing: 0) {
                bandCell(label: "LOW <200", spokenLabel: "Low band under 200 Hz", db: rt.lowBandDB, showTrailingDivider: true)
                bandCell(label: "MID", spokenLabel: "Mid band 200 to 2500 Hz", db: rt.midBandDB, showTrailingDivider: true)
                bandCell(label: "HIGH >2.5k", spokenLabel: "High band above 2.5 kHz", db: rt.highBandDB, showTrailingDivider: false)
            }

            if rt.phase == .done && !rt.spikes.isEmpty {
                WitnessDivider(leading: 0)
                Text(spikeSummaryText(rt.spikes))
                    .font(.system(size: 11.5).monospacedDigit())
                    .foregroundStyle(WT.inkSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
            }
        }
        .background(WT.row, in: RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous)
                .strokeBorder(WT.hairlineSoft, lineWidth: WT.hairlineWidth)
        }
    }

    @ViewBuilder
    private func roomToneActions(_ rt: RoomToneSnapshot, stacked: Bool) -> some View {
        VStack(spacing: 8) {
            switch rt.phase {
            case .idle, .failed:
                Button {
                    WT.hapticMedium()
                    store.backend?.startRoomTone(
                        seconds: store.setup.sound.roomToneSeconds,
                        attachTo: effectiveTarget
                    )
                } label: {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(WT.tally)
                            .frame(width: 8, height: 8)
                        Text("Record Room Tone")
                            .font(.system(size: 15.5, weight: .semibold))
                    }
                    .foregroundStyle(WT.base)
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .background(WT.ink, in: RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(WitnessPressStyle(pressedScale: 0.97))
                .disabled(isMicDenied || isAudioCaptureBusy)
                .opacity((isMicDenied || isAudioCaptureBusy) ? 0.45 : 1.0)
                .accessibilityLabel("Record Room Tone, \(store.setup.sound.roomToneSeconds) seconds")
                .accessibilityIdentifier("audio.roomtone.start")

            case .countdown, .recording:
                if stacked {
                    VStack(spacing: 8) {
                        roomToneStopButton
                        HStack(spacing: 8) {
                            roomToneExtendButton
                            roomToneDiscardButton
                        }
                    }
                } else {
                    HStack(spacing: 8) {
                        roomToneExtendButton
                        roomToneDiscardButton
                        roomToneStopButton
                    }
                }

            case .done:
                Button {
                    WT.hapticMedium()
                    store.backend?.startRoomTone(
                        seconds: store.setup.sound.roomToneSeconds,
                        attachTo: effectiveTarget
                    )
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 14, weight: .semibold))
                        Text("Re-take")
                            .font(.system(size: 15.5, weight: .semibold))
                    }
                    .foregroundStyle(WT.base)
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .background(WT.ink, in: RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(WitnessPressStyle(pressedScale: 0.97))
                .disabled(isMicDenied || isAudioCaptureBusy)
                .opacity((isMicDenied || isAudioCaptureBusy) ? 0.45 : 1.0)
                .accessibilityLabel("Re-take room tone")
                .accessibilityIdentifier("audio.roomtone.retake")

                if let saved = savedConfirmationText(path: rt.savedPath, bundleName: rt.attachedBundleName) {
                    savedLine(saved)
                }
            }
        }
        .animation(WT.motion(WT.quick, reduce: reduceMotion), value: rt.phase)
    }

    private var roomToneExtendButton: some View {
        Button {
            WT.hapticLight()
            store.backend?.extendRoomTone(by: 10)
        } label: {
            Text("Extend +10s")
                .font(.system(size: 14, weight: .semibold).monospacedDigit())
                .foregroundStyle(WT.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .padding(.horizontal, 10)
                .frame(maxWidth: .infinity, minHeight: 48)
                .background(WT.row, in: RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous)
                        .strokeBorder(WT.hairlineStrong, lineWidth: WT.hairlineWidth)
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(WitnessPressStyle(pressedScale: 0.97))
        .accessibilityLabel("Extend room tone by 10 seconds")
        .accessibilityIdentifier("audio.roomtone.extend")
    }

    private var roomToneDiscardButton: some View {
        Button {
            WT.hapticLight()
            store.backend?.stopRoomTone(discard: true)
        } label: {
            Text("Discard")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(WT.inkSecondary)
                .lineLimit(1)
                .padding(.horizontal, 10)
                .frame(maxWidth: .infinity, minHeight: 48)
                .background(WT.row, in: RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous)
                        .strokeBorder(WT.hairlineSoft, lineWidth: WT.hairlineWidth)
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(WitnessPressStyle(pressedScale: 0.97))
        .accessibilityLabel("Discard room tone")
        .accessibilityIdentifier("audio.roomtone.discard")
    }

    private var roomToneStopButton: some View {
        Button {
            WT.hapticMedium()
            store.backend?.stopRoomTone(discard: false)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "stop.fill")
                    .font(.system(size: 11, weight: .bold))
                Text("Stop")
                    .font(.system(size: 15, weight: .semibold))
            }
            .foregroundStyle(.white)
            .lineLimit(1)
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 48)
            .background(WT.tally, in: RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(WitnessPressStyle(pressedScale: 0.97))
        .accessibilityLabel("Stop and save room tone")
        .accessibilityIdentifier("audio.roomtone.stop")
    }

    // MARK: - 2. Wild Track

    @ViewBuilder
    private func wildTrackStage(isWide: Bool) -> some View {
        if isWide {
            HStack(alignment: .top, spacing: 14) {
                VStack(spacing: 10) {
                    wildTagSelector
                    wildNoteField
                    wildHero
                    wildActionButton
                }
                .frame(maxWidth: .infinity)

                VStack(spacing: 12) {
                    slimMeter
                    wildRecentSection
                }
                .frame(maxWidth: .infinity)
            }
        } else {
            VStack(spacing: 12) {
                slimMeter
                wildTagSelector
                wildNoteField
                wildHero
                wildActionButton
                wildRecentSection
                    .padding(.top, 4)
            }
        }
    }

    private var wildTagSelector: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                ForEach(Self.wildTags, id: \.self) { tag in
                    let isSelected = store.wildTrackTag == tag
                    Button {
                        guard store.wildTrackTag != tag else { return }
                        withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
                            store.wildTrackTag = tag
                        }
                        WT.hapticSelect()
                    } label: {
                        Text(tag)
                            .font(.system(size: 13.5, weight: isSelected ? .semibold : .medium))
                            .foregroundStyle(isSelected ? WT.base : WT.inkSecondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 13)
                            .frame(height: 34)
                            .background(
                                isSelected ? WT.ink : WT.row,
                                in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                            )
                            .overlay {
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .strokeBorder(
                                        isSelected ? Color.clear : WT.hairlineSoft,
                                        lineWidth: WT.hairlineWidth
                                    )
                            }
                            .frame(minHeight: WT.hitMin)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(WitnessPressStyle())
                    .accessibilityLabel("\(tag) tag")
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                    .accessibilityIdentifier("audio.wild.tag.\(tag.lowercased())")
                }
            }
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .disabled(store.isRecordingWildTrack)
        .opacity(store.isRecordingWildTrack ? 0.5 : 1.0)
        .padding(.vertical, -2)
    }

    private var wildNoteField: some View {
        let showClear = !wildNote.isEmpty && !store.isRecordingWildTrack
        return HStack(spacing: 6) {
            TextField(
                "Optional note (e.g. footsteps on concrete)",
                text: wildNoteBinding,
                prompt: Text("Optional note (e.g. footsteps on concrete)")
                    .foregroundStyle(WT.inkTertiary)
            )
            .font(.system(size: 14.5))
            .foregroundStyle(WT.ink)
            .tint(WT.ink)
            .lineLimit(1)
            .submitLabel(.done)
            .focused($isWildNoteFocused)
            .onSubmit { isWildNoteFocused = false }
            .disabled(store.isRecordingWildTrack)
            .accessibilityLabel("Wild track note")
            .accessibilityIdentifier("audio.wild.note")

            if showClear {
                Button {
                    wildNote = ""
                    WT.hapticLight()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(WT.inkTertiary)
                        .frame(width: WT.hitMin, height: WT.hitMin)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear note")
                .accessibilityIdentifier("audio.wild.note.clear")
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, showClear ? 2 : 14)
        .frame(minHeight: WT.rowHeight)
        .background(WT.row, in: RoundedRectangle(cornerRadius: WT.radiusSM, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: WT.radiusSM, style: .continuous)
                .strokeBorder(
                    isWildNoteFocused ? WT.hairlineStrong : WT.hairlineSoft,
                    lineWidth: isWildNoteFocused ? 0.9 : WT.hairlineWidth
                )
        }
        .opacity(store.isRecordingWildTrack ? 0.55 : 1.0)
    }

    private var wildHero: some View {
        let isRecording = store.isRecordingWildTrack
        let activeTag = store.wildTrackTag.isEmpty ? "Dialogue" : store.wildTrackTag
        let elapsed = Formatters.duration(max(0, store.wildTrackElapsed), showTenths: true)
        let statusText = isRecording
            ? "Recording · \(activeTag)"
            : "\(activeTag) · \(activeFormatCaption)"

        return VStack(spacing: 5) {
            Text(elapsed)
                .font(.system(size: 40, weight: isRecording ? .semibold : .medium).monospacedDigit())
                .foregroundStyle(WT.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .accessibilityLabel("Elapsed \(elapsed)")
                .accessibilityIdentifier("audio.wild.timer")

            HStack(spacing: 6) {
                Circle()
                    .fill(isRecording ? WT.tally : WT.inkTertiary)
                    .frame(width: 6, height: 6)
                Text(statusText)
                    .font(.system(size: 13, weight: .medium).monospacedDigit())
                    .foregroundStyle(isRecording ? WT.ink : WT.inkSecondary)
                    .lineLimit(1)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(statusText)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
    }

    private var wildActionButton: some View {
        let isRecording = store.isRecordingWildTrack
        return Button {
            isWildNoteFocused = false
            WT.hapticMedium()
            if isRecording {
                store.backend?.stopWildTrack()
            } else {
                let tag = store.wildTrackTag.isEmpty ? "Dialogue" : store.wildTrackTag
                let note = wildNote.trimmingCharacters(in: .whitespacesAndNewlines)
                store.backend?.startWildTrack(tag: tag, note: note, attachTo: effectiveTarget)
            }
        } label: {
            HStack(spacing: 8) {
                if isRecording {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 11.5, weight: .bold))
                    Text("Stop")
                        .font(.system(size: 15.5, weight: .semibold))
                } else {
                    Circle()
                        .fill(WT.tally)
                        .frame(width: 8, height: 8)
                    Text("Record Wild Track")
                        .font(.system(size: 15.5, weight: .semibold))
                }
            }
            .foregroundStyle(isRecording ? Color.white : WT.base)
            .frame(maxWidth: .infinity, minHeight: 50)
            .background(
                isRecording ? WT.tally : WT.ink,
                in: RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(WitnessPressStyle(pressedScale: 0.97))
        .disabled(!isRecording && (isMicDenied || isAudioCaptureBusy))
        .opacity((!isRecording && (isMicDenied || isAudioCaptureBusy)) ? 0.45 : 1.0)
        .animation(WT.motion(WT.quick, reduce: reduceMotion), value: isRecording)
        .accessibilityLabel(isRecording ? "Stop wild track" : "Record Wild Track")
        .accessibilityIdentifier("audio.wild.toggle")
    }

    private var wildRecentSection: some View {
        WitnessSection(title: "Recent Wild Tracks") {
            if store.recentWildTracks.isEmpty {
                Text("No wild tracks recorded yet")
                    .font(.system(size: 13.5))
                    .foregroundStyle(WT.inkTertiary)
                    .frame(maxWidth: .infinity, minHeight: WT.rowHeight, alignment: .leading)
                    .padding(.horizontal, 14)
            } else {
                ForEach(Array(store.recentWildTracks.enumerated()), id: \.element.id) { index, track in
                    if index > 0 {
                        WitnessDivider()
                    }
                    wildTrackRow(track)
                }
            }
        }
    }

    private func wildTrackRow(_ track: WildTrackInfo) -> some View {
        let trimmedNote = track.note.trimmingCharacters(in: .whitespacesAndNewlines)
        let subtitle = trimmedNote.isEmpty ? track.filename : trimmedNote
        let duration = Formatters.duration(max(0, track.durationSeconds), showTenths: true)
        let peakStr = WT.dbString(track.peakDBFS)
        let lufsStr = WT.lufsString(track.lufsI)
        let peakDisplay = "\(peakStr) dB"
        let lufsDisplay = lufsStr == "—" ? "LUFS —" : "\(lufsStr) LUFS"
        let peakHotColor: Color = {
            guard track.peakDBFS.isFinite else { return WT.inkTertiary }
            if track.peakDBFS >= -0.5 { return WT.tally }
            if track.peakDBFS >= -6.0 { return WT.caution }
            return WT.inkTertiary
        }()

        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(track.tag.isEmpty ? "Wild" : track.tag)
                    .font(.system(size: 14.5, weight: .semibold))
                    .foregroundStyle(WT.ink)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.system(size: 12.5))
                    .foregroundStyle(WT.inkSecondary)
                    .lineLimit(1)
                    .truncationMode(trimmedNote.isEmpty ? .middle : .tail)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .trailing, spacing: 2) {
                Text(duration)
                    .font(WT.mono(13, weight: .semibold))
                    .foregroundStyle(WT.ink)
                    .lineLimit(1)
                HStack(spacing: 4) {
                    Text(peakDisplay)
                        .foregroundStyle(peakHotColor)
                    Text("·")
                        .foregroundStyle(WT.inkTertiary)
                    Text(lufsDisplay)
                        .foregroundStyle(WT.inkTertiary)
                }
                .font(WT.mono(10.5, weight: .medium))
                .lineLimit(1)
            }
            .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(minHeight: 50)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(track.tag), \(subtitle)")
        .accessibilityValue("\(duration), peak \(peakStr) dBFS, \(lufsDisplay)")
    }

    // MARK: - 3. Clap IR

    @ViewBuilder
    private func irStage(isWide: Bool, contentWidth: CGFloat) -> some View {
        let ir = store.irSnapshot
        if isWide {
            let leftWidth = max(0, floor((contentWidth - 14) * 0.45))
            HStack(alignment: .top, spacing: 14) {
                VStack(alignment: .leading, spacing: 12) {
                    irMethodBar
                    irStatusLine(ir)
                    irMetricsGrid(ir)
                        .background(WT.row, in: RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous)
                                .strokeBorder(WT.hairlineSoft, lineWidth: WT.hairlineWidth)
                        }
                    irActionBlock(ir)
                }
                .frame(width: leftWidth)

                VStack(spacing: 12) {
                    SchroederDecayChart(snapshot: ir, height: 132)
                        .padding(10)
                        .background(WT.row, in: RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous)
                                .strokeBorder(WT.hairlineSoft, lineWidth: WT.hairlineWidth)
                        }
                    irOctaveSection(ir)
                }
                .frame(maxWidth: .infinity)
            }
        } else {
            VStack(alignment: .leading, spacing: 12) {
                irMethodBar
                irStatusLine(ir)

                VStack(spacing: 0) {
                    SchroederDecayChart(snapshot: ir, height: 132)
                        .padding(10)
                    WitnessDivider(leading: 0)
                    irMetricsGrid(ir)
                }
                .background(WT.row, in: RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous)
                        .strokeBorder(WT.hairlineSoft, lineWidth: WT.hairlineWidth)
                }

                irActionBlock(ir)
                irOctaveSection(ir)
            }
        }
    }

    private var irMethodBar: some View {
        WitnessSegmentedBar(
            items: IRSnapshot.Method.allCases,
            selection: irMethodBinding,
            label: { method in
                switch method {
                case .clap: "Clap"
                case .sweep: "Sweep"
                }
            },
            idPrefix: "audio.ir.method",
            compact: true
        )
        .disabled(isIRBusy)
        .opacity(isIRBusy ? 0.5 : 1.0)
        .accessibilityLabel("Impulse response method")
    }

    private func irStatusLine(_ ir: IRSnapshot) -> some View {
        let note = ir.qualityNote.trimmingCharacters(in: .whitespacesAndNewlines)
        let elapsedText = String(format: "%.1fs", ir.elapsedSeconds.isFinite ? max(0, ir.elapsedSeconds) : 0)

        return HStack(spacing: 7) {
            switch ir.phase {
            case .idle:
                Circle().fill(WT.inkTertiary).frame(width: 6, height: 6)
                Text("Capture the room's reverb decay")
                    .foregroundStyle(WT.inkSecondary)

            case .armed:
                Circle().fill(WT.tally).frame(width: 6, height: 6)
                Text(ir.method == .clap ? "Armed — clap once sharply" : "Armed — starting sweep…")
                    .foregroundStyle(WT.ink)

            case .capturing:
                Circle().fill(WT.tally).frame(width: 6, height: 6)
                Text("Capturing tail…")
                    .foregroundStyle(WT.ink)
                Spacer(minLength: 6)
                Text(elapsedText)
                    .font(WT.mono(13, weight: .semibold))
                    .foregroundStyle(WT.ink)

            case .analyzing:
                ProgressView()
                    .controlSize(.mini)
                    .tint(WT.ink)
                Text("Analyzing decay…")
                    .foregroundStyle(WT.ink)

            case .done:
                Circle().fill(WT.ok).frame(width: 6, height: 6)
                Text(note.isEmpty ? "Measured" : "Measured · \(note)")
                    .foregroundStyle(WT.ink)

            case .failed:
                Circle().fill(WT.tally).frame(width: 6, height: 6)
                Text(note.isEmpty ? "Measurement failed" : note)
                    .foregroundStyle(WT.tally)
            }

            if ir.phase != .capturing {
                Spacer(minLength: 0)
            }
        }
        .font(.system(size: 13.5, weight: .medium).monospacedDigit())
        .lineLimit(2)
        .padding(.horizontal, 2)
        .frame(minHeight: 20)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("audio.ir.status")
    }

    private func irMetricsGrid(_ ir: IRSnapshot) -> some View {
        let rt60 = formatIRSeconds(ir.rt60Seconds)
        let edt = formatIRSeconds(ir.edtSeconds)
        let t20 = formatIRSeconds(ir.t20Seconds)
        let t30 = formatIRSeconds(ir.t30Seconds)

        let hasSNR = ir.snrDB.isFinite && (ir.snrDB > 0 || ir.phase == .done)
        let snrText = hasSNR ? String(format: "%.1f dB", ir.snrDB) : "—"
        let snrColor: Color = {
            guard hasSNR else { return WT.inkTertiary }
            if ir.phase == .done && ir.snrDB < 25 { return WT.warn }
            return WT.ink
        }()

        let hasPeak = ir.peakDBFS.isFinite && ir.peakDBFS > -90
        let peakText = hasPeak ? "\(WT.dbString(ir.peakDBFS)) dB" : "—"

        return VStack(spacing: 0) {
            HStack(spacing: 0) {
                statCell(
                    label: "RT60",
                    value: rt60,
                    valueColor: rt60 == "—" ? WT.inkTertiary : WT.ink,
                    spokenValue: rt60 == "—" ? "unavailable" : rt60,
                    emphasized: true,
                    showTrailingDivider: true
                )
                statCell(
                    label: "EDT",
                    value: edt,
                    valueColor: edt == "—" ? WT.inkTertiary : WT.ink,
                    spokenValue: edt == "—" ? "unavailable" : edt,
                    showTrailingDivider: true
                )
                statCell(
                    label: "T20",
                    value: t20,
                    valueColor: t20 == "—" ? WT.inkTertiary : WT.ink,
                    spokenValue: t20 == "—" ? "unavailable" : t20,
                    showTrailingDivider: false
                )
            }

            WitnessDivider(leading: 0)

            HStack(spacing: 0) {
                statCell(
                    label: "T30",
                    value: t30,
                    valueColor: t30 == "—" ? WT.inkTertiary : WT.ink,
                    spokenValue: t30 == "—" ? "unavailable" : t30,
                    showTrailingDivider: true
                )
                statCell(
                    label: "SNR",
                    value: snrText,
                    valueColor: snrColor,
                    spokenValue: hasSNR ? snrText : "unavailable",
                    showTrailingDivider: true
                )
                statCell(
                    label: "PEAK",
                    value: peakText,
                    valueColor: hasPeak ? peakColor(ir.peakDBFS) : WT.inkTertiary,
                    spokenValue: hasPeak ? "\(WT.dbString(ir.peakDBFS)) dBFS" : "unavailable",
                    showTrailingDivider: false
                )
            }
        }
    }

    private func irOctaveSection(_ ir: IRSnapshot) -> some View {
        WitnessSection(title: "Octave RT60") {
            OctaveRT60Bars(octaveRT60: ir.octaveRT60, height: 88)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
        }
    }

    private func irActionBlock(_ ir: IRSnapshot) -> some View {
        let busy = isIRBusy
        let title: String = {
            switch ir.phase {
            case .idle, .failed:
                return selectedIRMethod == .clap ? "Arm Clap IR" : "Run Sweep"
            case .armed, .capturing, .analyzing:
                return "Cancel"
            case .done:
                return "Measure Again"
            }
        }()

        return VStack(spacing: 8) {
            Button {
                if busy {
                    WT.hapticLight()
                    store.backend?.cancelIRCapture()
                } else {
                    WT.hapticMedium()
                    store.backend?.startIRCapture(method: selectedIRMethod, attachTo: effectiveTarget)
                }
            } label: {
                HStack(spacing: 8) {
                    switch ir.phase {
                    case .idle, .failed:
                        if selectedIRMethod == .clap {
                            Circle()
                                .fill(WT.tally)
                                .frame(width: 8, height: 8)
                        } else {
                            Image(systemName: "speaker.wave.2.fill")
                                .font(.system(size: 13.5, weight: .semibold))
                        }
                    case .armed, .capturing, .analyzing:
                        Image(systemName: "xmark")
                            .font(.system(size: 13, weight: .semibold))
                    case .done:
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 14, weight: .semibold))
                    }
                    Text(title)
                        .font(.system(size: 15.5, weight: .semibold))
                }
                .foregroundStyle(busy ? WT.tally : WT.base)
                .frame(maxWidth: .infinity, minHeight: 50)
                .background(
                    busy ? WT.tally.opacity(0.10) : WT.ink,
                    in: RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous)
                )
                .overlay {
                    if busy {
                        RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous)
                            .strokeBorder(WT.tally.opacity(0.32), lineWidth: 0.9)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(WitnessPressStyle(pressedScale: 0.97))
            .disabled(!busy && isMicDenied)
            .opacity((!busy && isMicDenied) ? 0.45 : 1.0)
            .animation(WT.motion(WT.quick, reduce: reduceMotion), value: ir.phase)
            .accessibilityLabel(title)
            .accessibilityIdentifier("audio.ir.action")

            if ir.phase == .done, let saved = savedConfirmationText(path: ir.savedPath, bundleName: nil) {
                savedLine(saved)
            }
        }
    }

    // MARK: - 4. Console (Mics)

    @ViewBuilder
    private func consoleStage(isWide: Bool) -> some View {
        let isVoiceIsolation = store.audioRoute.activeMicMode == "voiceIsolation"

        if isWide {
            VStack(spacing: 14) {
                if isVoiceIsolation {
                    voiceIsolationWarningRow
                }

                HStack(alignment: .top, spacing: 14) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Meters")
                            .font(WT.sectionFont())
                            .foregroundStyle(WT.inkSecondary)
                            .padding(.horizontal, 4)
                        ConsoleAudioMeterView(
                            meterHub: store.meterHub,
                            fallback: store.audioSummary,
                            onResetClip: { store.backend?.resetClipHold() }
                        )
                    }
                    .frame(maxWidth: .infinity)

                    consoleInputSection
                        .frame(maxWidth: .infinity)
                }

                consoleCaptureSection
            }
        } else {
            VStack(spacing: 14) {
                ConsoleAudioMeterView(
                    meterHub: store.meterHub,
                    fallback: store.audioSummary,
                    onResetClip: { store.backend?.resetClipHold() }
                )

                if isVoiceIsolation {
                    voiceIsolationWarningRow
                }

                consoleInputSection
                consoleCaptureSection
            }
        }
    }

    private var voiceIsolationWarningRow: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(WT.warn)
                .frame(width: 6, height: 6)

            Text("Voice Isolation is on — suppresses room acoustics")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(WT.ink)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                WT.hapticLight()
                store.backend?.showSystemMicModePicker()
            } label: {
                Text("Mic Modes")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(WT.ink)
                    .lineLimit(1)
                    .padding(.horizontal, 11)
                    .frame(height: 30)
                    .background(WT.elevated, in: .capsule)
                    .overlay {
                        Capsule()
                            .strokeBorder(WT.hairlineStrong, lineWidth: WT.hairlineWidth)
                    }
                    .frame(minHeight: WT.hitMin)
                    .contentShape(Rectangle())
            }
            .buttonStyle(WitnessPressStyle())
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityLabel("Open system Mic Modes")
            .accessibilityIdentifier("audio.voice_isolation.mic_modes")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 2)
        .frame(minHeight: WT.rowHeight)
        .background(WT.row, in: RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous)
                .strokeBorder(WT.warn.opacity(0.32), lineWidth: 0.75)
        }
        .accessibilityIdentifier("audio.voice_isolation_warning")
    }

    private var consoleInputSection: some View {
        let route = store.audioRoute
        let note = route.hardwareNote.trimmingCharacters(in: .whitespacesAndNewlines)
        let dataSources = uniquePreservingOrder(route.availableDataSources)
        let polarPatterns = uniquePreservingOrder(route.supportedPolarPatterns)
        let isVoiceIsolation = route.activeMicMode == "voiceIsolation"

        return WitnessSection(title: "Input", footer: note.isEmpty ? nil : note) {
            AudioInputPickerButton(
                title: "Audio Input",
                currentInput: route.inputName,
                onDismiss: { store.backend?.refreshAudioRoute() }
            )
            .frame(maxWidth: .infinity, minHeight: WT.rowHeight)

            WitnessDivider()

            Button {
                WT.hapticLight()
                store.backend?.showSystemMicModePicker()
            } label: {
                HStack(spacing: 12) {
                    Text("System Mic Mode")
                        .font(.system(size: 15))
                        .foregroundStyle(WT.ink)
                    Spacer(minLength: 8)
                    HStack(spacing: 5) {
                        if isVoiceIsolation {
                            Circle()
                                .fill(WT.warn)
                                .frame(width: 6, height: 6)
                        }
                        Text(micModeLabel(route.activeMicMode))
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(isVoiceIsolation ? WT.warn : WT.inkSecondary)
                            .lineLimit(1)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(WT.inkTertiary)
                    }
                }
                .padding(.horizontal, 14)
                .frame(maxWidth: .infinity, minHeight: WT.rowHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("System Mic Mode")
            .accessibilityValue(micModeLabel(route.activeMicMode))
            .accessibilityIdentifier("audio.mic_mode")

            if !dataSources.isEmpty {
                WitnessDivider()
                let selectedSource = route.selectedDataSource.isEmpty ? dataSources[0] : route.selectedDataSource
                if dataSources.count == 1 {
                    WitnessValueRow(title: "Data Source", value: selectedSource, monospaced: false)
                        .accessibilityIdentifier("audio.data_source")
                } else {
                    Menu {
                        ForEach(dataSources, id: \.self) { source in
                            Button {
                                WT.hapticSelect()
                                store.backend?.setAudioDataSource(source)
                            } label: {
                                if source == selectedSource {
                                    Label(source, systemImage: "checkmark")
                                } else {
                                    Text(source)
                                }
                            }
                        }
                    } label: {
                        menuRowLabel(title: "Data Source", value: selectedSource)
                    }
                    .menuIndicator(.hidden)
                    .buttonStyle(.plain)
                    .tint(WT.ink)
                    .accessibilityLabel("Data Source")
                    .accessibilityValue(selectedSource)
                    .accessibilityIdentifier("audio.data_source")
                }
            }

            if !polarPatterns.isEmpty {
                WitnessDivider()
                let selectedPolar = polarPatterns.contains(route.selectedPolarPattern)
                    ? route.selectedPolarPattern
                    : (polarPatterns.contains(store.setup.sound.polar) ? store.setup.sound.polar : route.selectedPolarPattern)
                if polarPatterns.count == 1 {
                    WitnessValueRow(title: "Polar Pattern", value: polarLabel(polarPatterns[0]), monospaced: false)
                        .accessibilityIdentifier("audio.polar_pattern")
                } else {
                    Menu {
                        ForEach(polarPatterns, id: \.self) { pattern in
                            Button {
                                WT.hapticSelect()
                                store.updateSetup { $0.sound.polar = pattern }
                                store.backend?.setAudioPolarPattern(pattern)
                            } label: {
                                if pattern == selectedPolar {
                                    Label(polarLabel(pattern), systemImage: "checkmark")
                                } else {
                                    Text(polarLabel(pattern))
                                }
                            }
                        }
                    } label: {
                        menuRowLabel(title: "Polar Pattern", value: polarLabel(selectedPolar))
                    }
                    .menuIndicator(.hidden)
                    .buttonStyle(.plain)
                    .tint(WT.ink)
                    .accessibilityLabel("Polar Pattern")
                    .accessibilityValue(polarLabel(selectedPolar))
                    .accessibilityIdentifier("audio.polar_pattern")
                }
            }

            WitnessDivider()

            if route.isInputGainSettable {
                let gainText = "\(Int((displayedGain * 100).rounded()))%"
                VStack(spacing: 4) {
                    HStack {
                        Text("Input Gain")
                            .font(.system(size: 15))
                            .foregroundStyle(WT.ink)
                        Spacer()
                        Text(gainText)
                            .font(.system(size: 14, weight: .medium).monospacedDigit())
                            .foregroundStyle(WT.inkSecondary)
                    }
                    Slider(value: inputGainBinding, in: 0...1) { editing in
                        isDraggingGain = editing
                        if editing {
                            gainResyncTask?.cancel()
                        } else {
                            scheduleGainResync()
                        }
                    }
                    .tint(WT.ink)
                    .frame(minHeight: 34)
                    .accessibilityLabel("Input Gain")
                    .accessibilityValue(gainText)
                    .accessibilityIdentifier("audio.input_gain")
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .frame(minHeight: 58)
            } else {
                WitnessValueRow(title: "Input Gain", value: "Fixed by iOS", monospaced: false)
            }

            if route.inputLatencyMs > 0 || route.outputLatencyMs > 0 {
                WitnessDivider()
                WitnessValueRow(title: "Latency", value: latencyText(route))
            }
        }
    }

    private var consoleCaptureSection: some View {
        let currentStrategy = store.setup.sound.strategy

        return WitnessSection(title: "Capture & Stems") {
            Menu {
                ForEach(Setup.Sound.Strategy.allCases, id: \.self) { strategy in
                    Button {
                        WT.hapticSelect()
                        store.updateSetup { $0.sound.strategy = strategy }
                    } label: {
                        if strategy == currentStrategy {
                            Label(strategyLabel(strategy), systemImage: "checkmark")
                        } else {
                            Text(strategyLabel(strategy))
                        }
                    }
                }
            } label: {
                menuRowLabel(title: "Strategy", value: strategyLabel(currentStrategy))
            }
            .menuIndicator(.hidden)
            .buttonStyle(.plain)
            .tint(WT.ink)
            .accessibilityLabel("Audio capture strategy")
            .accessibilityValue(strategyLabel(currentStrategy))
            .accessibilityIdentifier("audio.strategy")

            WitnessDivider()

            toggleRow(
                "Save 24-bit WAV stems",
                id: "audio.toggle.wav_stems",
                isOn: Binding(
                    get: { store.setup.sound.saveWAVStems },
                    set: { value in store.updateSetup { $0.sound.saveWAVStems = value } }
                )
            )

            if supportsFOA {
                WitnessDivider()
                toggleRow(
                    "Save raw 4-ch FOA",
                    id: "audio.toggle.raw_foa",
                    isOn: Binding(
                        get: { store.setup.sound.saveRawFOA },
                        set: { value in store.updateSetup { $0.sound.saveRawFOA = value } }
                    )
                )
            }

            if supportsFOA || currentStrategy == .foa {
                WitnessDivider()
                toggleRow(
                    "Flip FOA X axis",
                    id: "audio.toggle.foa_flip_x",
                    isOn: Binding(
                        get: { store.setup.sound.foaFlipX },
                        set: { value in store.updateSetup { $0.sound.foaFlipX = value } }
                    )
                )
            }

            if store.gear.supportsWindNoiseRemoval {
                WitnessDivider()
                toggleRow(
                    "Wind noise removal",
                    id: "audio.toggle.wind_nr",
                    isOn: Binding(
                        get: { store.setup.sound.windNoiseRemoval },
                        set: { value in store.updateSetup { $0.sound.windNoiseRemoval = value } }
                    )
                )
            }

            WitnessDivider()

            toggleRow(
                "Bluetooth input",
                id: "audio.toggle.bluetooth",
                isOn: Binding(
                    get: { store.setup.sound.bluetooth },
                    set: { value in store.updateSetup { $0.sound.bluetooth = value } }
                )
            )

            WitnessDivider()

            toggleRow(
                "Sync chirp (1–6 kHz)",
                id: "audio.toggle.sync_chirp",
                isOn: Binding(
                    get: { store.setup.sound.beep },
                    set: { value in store.updateSetup { $0.sound.beep = value } }
                )
            )
        }
    }

    // MARK: - Shared Flat Cells & Rows

    private func statCell(
        label: String,
        value: String,
        valueColor: Color,
        spokenValue: String,
        emphasized: Bool = false,
        showTrailingDivider: Bool
    ) -> some View {
        VStack(spacing: 3) {
            Text(label)
                .font(.system(size: 9.5, weight: .semibold))
                .tracking(0.3)
                .foregroundStyle(WT.inkTertiary)
                .lineLimit(1)
            Text(value)
                .font(WT.mono(emphasized ? 15.5 : 14, weight: emphasized ? .semibold : .medium))
                .foregroundStyle(valueColor)
                .lineLimit(1)
                .minimumScaleFactor(0.78)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, minHeight: 48)
        .overlay(alignment: .trailing) {
            if showTrailingDivider {
                Rectangle()
                    .fill(WT.hairlineSoft)
                    .frame(width: WT.hairlineWidth)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(spokenValue)
    }

    private func bandCell(
        label: String,
        spokenLabel: String,
        db: Float,
        showTrailingDivider: Bool
    ) -> some View {
        let valid = db.isFinite && db > -90
        let display = valid ? "\(WT.dbString(db)) dB" : "-∞"
        let fraction: CGFloat = {
            guard db.isFinite, db > -80 else { return 0 }
            return CGFloat(min(max((db + 80) / 70, 0), 1))
        }()
        let isElevated = valid && db >= -28

        return VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
                .tracking(0.2)
                .foregroundStyle(WT.inkTertiary)
                .lineLimit(1)
                .minimumScaleFactor(0.82)

            Text(display)
                .font(WT.mono(12.5, weight: .medium))
                .foregroundStyle(valid ? (isElevated ? WT.warn : WT.inkSecondary) : WT.inkTertiary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)

            Canvas { ctx, size in
                guard size.width > 1, size.height > 0.5 else { return }
                let track = Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: size.height * 0.5)
                ctx.fill(track, with: .color(WT.base))
                if fraction > 0 {
                    let fillW = max(size.height, size.width * fraction)
                    let fill = Path(
                        roundedRect: CGRect(x: 0, y: 0, width: min(size.width, fillW), height: size.height),
                        cornerRadius: size.height * 0.5
                    )
                    ctx.fill(fill, with: .color(isElevated ? WT.warn : WT.inkSecondary.opacity(0.75)))
                }
            }
            .frame(height: 2.5)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .trailing) {
            if showTrailingDivider {
                Rectangle()
                    .fill(WT.hairlineSoft)
                    .frame(width: WT.hairlineWidth)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spokenLabel)
        .accessibilityValue(valid ? "\(WT.dbString(db)) dBFS" : "silent")
    }

    private func menuRowLabel(title: String, value: String) -> some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.system(size: 15))
                .foregroundStyle(WT.ink)
            Spacer(minLength: 8)
            HStack(spacing: 5) {
                Text(value)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(WT.inkSecondary)
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(WT.inkTertiary)
            }
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, minHeight: WT.rowHeight)
        .contentShape(Rectangle())
    }

    private func toggleRow(_ title: String, id: String, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            Text(title)
                .font(.system(size: 15))
        }
        .toggleStyle(.witness)
        .padding(.horizontal, 14)
        .accessibilityIdentifier(id)
    }

    private func savedLine(_ text: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "checkmark.circle")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(WT.inkSecondary)
            Text(text)
                .font(.system(size: 12).monospacedDigit())
                .foregroundStyle(WT.inkSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .accessibilityElement(children: .combine)
    }

    // MARK: - Formatting Helpers

    private func targetDisplayName(_ bundle: RecordingBundle) -> String {
        if let code = bundle.slateCode?.trimmingCharacters(in: .whitespacesAndNewlines), !code.isEmpty {
            return code
        }
        return bundle.name
    }

    private func paddedWholeDuration(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "00:00" }
        let total = Int(seconds.rounded())
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0
            ? String(format: "%d:%02d:%02d", h, m, s)
            : String(format: "%02d:%02d", m, s)
    }

    private func formatIRSeconds(_ value: Double?) -> String {
        guard let value, value.isFinite, value > 0 else { return "—" }
        return value >= 10 ? String(format: "%.1fs", value) : String(format: "%.2fs", value)
    }

    private func peakColor(_ db: Float) -> Color {
        guard db.isFinite, db > -90 else { return WT.inkTertiary }
        if db >= -0.5 { return WT.tally }
        if db >= -6.0 { return WT.caution }
        if db >= -12.0 { return WT.warn }
        return WT.ink
    }

    private func spikeSummaryText(_ spikes: [RoomToneSpike]) -> String {
        let items = spikes.prefix(3).map { spike -> String in
            let time = Formatters.duration(max(0, spike.atSeconds), showTenths: true)
            if spike.deltaAboveFloorDB.isFinite, spike.deltaAboveFloorDB > 0 {
                return String(format: "%@ (+%.0f dB)", time, spike.deltaAboveFloorDB)
            }
            return time
        }
        let extra = spikes.count > 3 ? " +\(spikes.count - 3) more" : ""
        return "Spikes: " + items.joined(separator: ", ") + extra
    }

    private func savedConfirmationText(path: String?, bundleName: String?) -> String? {
        let file = path.flatMap { raw -> String? in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let last = URL(fileURLWithPath: trimmed).lastPathComponent
            return last.isEmpty ? nil : last
        }
        let bundle = bundleName.flatMap { raw -> String? in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        switch (file, bundle) {
        case let (f?, b?): return "Saved \(f) to \(b)"
        case let (f?, nil): return "Saved \(f)"
        case let (nil, b?): return "Saved to \(b)"
        case (nil, nil): return nil
        }
    }

    private func micModeLabel(_ raw: String) -> String {
        switch raw {
        case "standard": return "Standard"
        case "wideSpectrum": return "Wide Spectrum"
        case "voiceIsolation": return "Voice Isolation"
        default:
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "Standard" : trimmed.capitalized
        }
    }

    private func polarLabel(_ polar: Setup.Sound.Polar) -> String {
        switch polar {
        case .cardioid: "Cardioid"
        case .subcardioid: "Subcardioid"
        case .omnidirectional: "Omnidirectional"
        case .stereo: "Stereo"
        }
    }

    private func strategyLabel(_ strategy: Setup.Sound.Strategy) -> String {
        switch strategy {
        case .auto: "Auto"
        case .foa: "FOA (4-ch)"
        case .ports: "Dual Ports"
        case .stereo: "Stereo"
        case .directional: "Directional"
        case .external: "External"
        }
    }

    private func latencyText(_ route: AudioRouteInfo) -> String {
        var parts: [String] = []
        if route.inputLatencyMs.isFinite, route.inputLatencyMs > 0 {
            parts.append(String(format: "In %.1f ms", route.inputLatencyMs))
        }
        if route.outputLatencyMs.isFinite, route.outputLatencyMs > 0 {
            parts.append(String(format: "Out %.1f ms", route.outputLatencyMs))
        }
        return parts.joined(separator: " · ")
    }

    private func clampedGain(_ value: Double) -> Double {
        guard value.isFinite else { return 0.5 }
        return min(max(value, 0), 1)
    }

    private func uniquePreservingOrder<T: Hashable>(_ items: [T]) -> [T] {
        var seen = Set<T>()
        return items.filter { seen.insert($0).inserted }
    }
}

// MARK: - Slim Live Input Meter Strip (24 Hz isolated polling)

private struct SlimLiveMeterStrip: View {
    let meterHub: MeterHub
    let fallback: AudioMeterSnapshot
    let inputName: String
    var isMuted: Bool = false
    let onResetClip: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    nonisolated private static let minDB: Float = -54
    nonisolated private static let maxDB: Float = 0
    nonisolated private static let notches: [Float] = [-36, -24, -12, -6]
    nonisolated private static let clipCapWidth: CGFloat = 4
    nonisolated private static let clipCapGap: CGFloat = 2.5

    nonisolated private static let restingChannels: [AudioChannelMeter] = [
        AudioChannelMeter(id: "front", label: "F", role: "Talent (Front)"),
        AudioChannelMeter(id: "back", label: "B", role: "Room (Back)"),
    ]

    var body: some View {
        Button {
            WT.hapticLight()
            onResetClip()
        } label: {
            TimelineView(
                .animation(
                    minimumInterval: reduceMotion ? (1.0 / 10.0) : (1.0 / 24.0),
                    paused: scenePhase == .background
                )
            ) { _ in
                let allChannels = resolveChannels()
                let anyClipped = allChannels.contains { $0.clipped }
                content(channels: Array(allChannels.prefix(4)), anyClipped: anyClipped)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: WT.hitMin)
            .background(WT.row, in: RoundedRectangle(cornerRadius: WT.radiusSM, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: WT.radiusSM, style: .continuous)
                    .strokeBorder(WT.hairlineSoft, lineWidth: WT.hairlineWidth)
            }
            .opacity(isMuted ? 0.5 : 1.0)
            .contentShape(Rectangle())
        }
        .buttonStyle(WitnessPressStyle(pressedScale: 0.99))
        .accessibilityLabel("Live input meters")
        .accessibilityValue(accessibilitySummary)
        .accessibilityHint("Tap to clear peak and clip holds")
        .accessibilityIdentifier("audio.slim_meter")
    }

    private func content(channels: [AudioChannelMeter], anyClipped: Bool) -> some View {
        let trimmedInput = inputName.trimmingCharacters(in: .whitespacesAndNewlines)
        return VStack(spacing: 5) {
            HStack(spacing: 6) {
                Text(trimmedInput.isEmpty ? "Input" : trimmedInput)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(WT.inkTertiary)
                    .lineLimit(1)
                Spacer(minLength: 6)
                Text(anyClipped ? "CLIP · CLEAR" : "dBFS")
                    .font(WT.mono(9.5, weight: anyClipped ? .semibold : .medium))
                    .foregroundStyle(anyClipped ? WT.tally : WT.inkTertiary)
                    .lineLimit(1)
            }

            VStack(spacing: 4) {
                ForEach(Array(channels.enumerated()), id: \.element.id) { index, channel in
                    let isClipped = channel.clipped
                    HStack(spacing: 7) {
                        Text(Self.shortLabel(channel.label, index: index))
                            .font(WT.mono(10, weight: .semibold))
                            .foregroundStyle(isClipped ? WT.tally : WT.inkSecondary)
                            .frame(width: 12, alignment: .leading)
                            .lineLimit(1)

                        Canvas { ctx, size in
                            Self.drawBar(channel, in: &ctx, size: size)
                        }
                        .frame(height: 6)

                        Text(WT.dbString(channel.peakDBFS))
                            .font(WT.mono(10.5, weight: .medium))
                            .foregroundStyle(Self.readoutColor(channel.peakDBFS, clipped: isClipped))
                            .frame(width: 38, alignment: .trailing)
                            .lineLimit(1)
                    }
                }
            }
        }
    }

    private func resolveChannels() -> [AudioChannelMeter] {
        let live = meterHub.latestAudio()
        if !live.channels.isEmpty { return live.channels }
        if !fallback.channels.isEmpty { return fallback.channels }
        return Self.restingChannels
    }

    private var accessibilitySummary: String {
        let channels = resolveChannels()
        let clipped = channels.contains { $0.clipped }
        let maxPeak = channels.map(\.peakDBFS).filter(\.isFinite).max() ?? -96
        let peakText = maxPeak > -90 ? "peak \(WT.dbString(maxPeak)) dBFS" : "quiet"
        return clipped ? "Clipped, \(peakText)" : "\(channels.count) channels, \(peakText)"
    }

    nonisolated private static func shortLabel(_ raw: String, index: Int) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "\(index + 1)" }
        if trimmed.count == 1 { return trimmed.uppercased() }
        if trimmed.lowercased().hasPrefix("ch") {
            let digits = trimmed.dropFirst(2).trimmingCharacters(in: .whitespaces)
            if let first = digits.first, first.isNumber { return String(first) }
        }
        return String(trimmed.prefix(1)).uppercased()
    }

    nonisolated private static func fraction(for db: Float) -> CGFloat {
        guard !db.isNaN else { return 0 }
        if db <= minDB { return 0 }
        if db >= maxDB { return 1 }
        return CGFloat((db - minDB) / (maxDB - minDB))
    }

    nonisolated private static func readoutColor(_ db: Float, clipped: Bool) -> Color {
        if clipped { return WT.tally }
        guard db.isFinite, db > -90 else { return WT.inkTertiary }
        if db >= -0.5 { return WT.tally }
        if db >= -6.0 { return WT.caution }
        if db >= -12.0 { return WT.warn }
        return WT.inkSecondary
    }

    nonisolated private static func holdColor(_ db: Float) -> Color {
        guard !db.isNaN else { return WT.ink }
        if db >= -0.5 { return WT.tally }
        if db >= -6.0 { return WT.caution }
        if db >= -12.0 { return WT.warn }
        return WT.ink
    }

    nonisolated private static func fillZones(
        in ctx: inout GraphicsContext,
        rect: CGRect,
        from start: CGFloat,
        to end: CGFloat,
        opacity: Double
    ) {
        guard end > start, rect.width > 0, rect.height > 0 else { return }
        let bands: [(Float, Float, Color)] = [
            (-54.0, -12.0, WT.ok),
            (-12.0, -6.0, WT.warn),
            (-6.0, -0.5, WT.caution),
            (-0.5, 0.0, WT.tally),
        ]
        for (lowDB, highDB, color) in bands {
            let lo = max(start, fraction(for: lowDB))
            let hi = min(end, fraction(for: highDB))
            guard hi > lo else { continue }
            ctx.fill(
                Path(CGRect(x: rect.minX + lo * rect.width, y: rect.minY, width: (hi - lo) * rect.width, height: rect.height)),
                with: .color(color.opacity(opacity))
            )
        }
    }

    nonisolated private static func drawBar(
        _ channel: AudioChannelMeter,
        in ctx: inout GraphicsContext,
        size: CGSize
    ) {
        let trackWidth = size.width - clipCapWidth - clipCapGap
        guard trackWidth > 1, size.height > 1 else { return }

        let trackRect = CGRect(x: 0, y: 0, width: trackWidth, height: size.height)
        let trackPath = Path(roundedRect: trackRect, cornerRadius: 2, style: .continuous)
        let rmsFrac = fraction(for: channel.rmsDBFS)
        let peakFrac = fraction(for: channel.peakDBFS)

        ctx.drawLayer { layer in
            layer.clip(to: trackPath)
            layer.fill(Path(trackRect), with: .color(WT.base))

            fillZones(in: &layer, rect: trackRect, from: 0, to: rmsFrac, opacity: 0.94)
            if peakFrac > rmsFrac {
                fillZones(in: &layer, rect: trackRect, from: rmsFrac, to: peakFrac, opacity: 0.34)
            }

            let active = max(rmsFrac, peakFrac)
            for db in notches {
                let f = fraction(for: db)
                let x = f * trackWidth
                var line = Path()
                line.move(to: CGPoint(x: x, y: 0))
                line.addLine(to: CGPoint(x: x, y: size.height))
                layer.stroke(
                    line,
                    with: .color(f < active ? WT.base.opacity(0.65) : Color.white.opacity(0.07)),
                    lineWidth: 0.6
                )
            }

            if !channel.peakHoldDBFS.isNaN && channel.peakHoldDBFS > minDB {
                let holdFrac = fraction(for: channel.peakHoldDBFS)
                let tickW: CGFloat = 1.5
                let x = min(max(holdFrac * trackWidth - tickW * 0.5, 0), max(0, trackWidth - tickW))
                layer.fill(
                    Path(CGRect(x: x, y: 0, width: tickW, height: size.height)),
                    with: .color(holdColor(channel.peakHoldDBFS))
                )
            }
        }

        let isClipped = channel.clipped
        let capRect = CGRect(x: trackWidth + clipCapGap, y: 0, width: clipCapWidth, height: size.height)
        ctx.fill(
            Path(roundedRect: capRect, cornerRadius: 1.5, style: .continuous),
            with: .color(isClipped ? WT.tally : WT.base)
        )
    }
}
