import SwiftUI

// MARK: - Viewfinder State

@MainActor
extension WitnessStore {
    var vfIsAudioCaptureActive: Bool {
        roomTone.phase == .countdown
            || roomTone.phase == .recording
            || isRecordingWildTrack
            || irSnapshot.phase == .armed
            || irSnapshot.phase == .capturing
            || irSnapshot.phase == .analyzing
    }

    /// Room and Object scans run outside the shared capture phase.
    var vfIsNativeScanActive: Bool {
        switch objectCapture.stage {
        case .detecting, .capturing, .passDone, .reconstructing: return true
        case .unsupported, .idle, .ready, .completed, .failed: break
        }
        switch roomPlan.stage {
        case .scanning, .processing: return true
        case .unsupported, .idle, .completed, .failed: return false
        }
    }

    var vfIsSessionBusy: Bool {
        phase.isBusy || vfIsAudioCaptureActive || vfIsNativeScanActive
    }

    /// The guided 360° light capture, on its own or as a step of Guided Set Capture.
    var vfIsLightProbe: Bool {
        if mode == .hdri { return hdriSubmode == .probe }
        return mode == .doItAll && doItAll.active && doItAll.current == .hdri
    }

    /// From the first shot until Done or Cancel, so modes and Tools stay out of the way between shots.
    var vfIsLightSessionOpen: Bool { vfIsLightProbe && hdriProgress.capturedCount > 0 }

    /// Something is being captured or saved: every control that could interrupt it is hidden.
    var vfIsCapturing: Bool { vfIsSessionBusy || vfIsLightSessionOpen }

    /// The camera films a take in this mode, so lens and camera choices apply.
    var vfIsFilmMode: Bool {
        mode == .take || mode == .dual
            || (mode == .doItAll && (!doItAll.active || doItAll.current == .take))
    }

    /// The camera that leads the picture, after the engine's own adjustments.
    var vfLeadCamera: Setup.Camera {
        let s = effectiveSetup()
        return s[keyPath: s.lead(front: effectiveIsFront(for: s))]
    }
}

extension ScanSubmode {
    var viewfinderLabel: String {
        switch self {
        case .room: "Room"
        case .lidar: "Mesh"
        case .object: "Object"
        case .face: "Face"
        }
    }

    var viewfinderLine: String {
        switch self {
        case .room: "Walls, doors, and a floor plan"
        case .lidar: "Detailed 3D surface for VFX"
        case .object: "One prop from every side"
        case .face: "Expressions and head movement"
        }
    }
}

// MARK: - Glass Buttons

/// Round floating control. The glass sits on the button itself, so callers can add glassEffectID.
struct GlassCircleButton: View {
    let symbol: String
    let label: String
    let id: String
    var size: CGFloat = WT.hitMin
    var badge: Color? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size * 0.39, weight: .medium))
                .foregroundStyle(.primary)
                .frame(width: size, height: size)
                .overlay(alignment: .topTrailing) {
                    if let badge {
                        Circle()
                            .fill(badge)
                            .frame(width: 8, height: 8)
                            .padding(size * 0.2)
                    }
                }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(WT.interactiveGlass, in: .circle)
        .accessibilityLabel(label)
        .accessibilityShowsLargeContentViewer { Label(label, systemImage: symbol) }
        .accessibilityIdentifier(id)
    }
}

struct GlassTextButton: View {
    let title: String
    let id: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 16)
                .frame(minHeight: WT.hitMin)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .glassEffect(WT.interactiveGlass, in: .capsule)
        .accessibilityIdentifier(id)
    }
}

// MARK: - Segmented Glass Pill (modes and scan types)

struct GlassSegmentedPill<Item: Hashable & Identifiable>: View where Item.ID == String {
    let items: [Item]
    let selected: Item
    let label: (Item) -> String
    let idPrefix: String
    let accessibilityName: String
    var isVertical: Bool = false
    let onSelect: (Item) -> Void

    @Namespace private var selection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let layout = isVertical ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
        layout {
            ForEach(items) { item in
                segment(item)
            }
        }
        .fixedSize()
        .glassEffect(WT.chromeGlass, in: .rect(cornerRadius: WT.hitMin / 2))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilityName)
        .accessibilityIdentifier("\(idPrefix)_strip")
    }

    private func segment(_ item: Item) -> some View {
        let isOn = item == selected
        return Button {
            guard !isOn else { return }
            WT.hapticSelect()
            withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) { onSelect(item) }
        } label: {
            Text(label(item))
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(isOn ? AnyShapeStyle(.primary) : AnyShapeStyle(Color.white.opacity(0.85)))
                .lineLimit(1)
                .padding(.horizontal, isVertical ? 13 : 16)
                .frame(minWidth: WT.hitMin, maxWidth: isVertical ? .infinity : nil, minHeight: WT.hitMin)
                .background {
                    if isOn {
                        Capsule()
                            .fill(Color.white.opacity(0.22))
                            .padding(4)
                            // Without movement each item keeps its own shape, so the change fades.
                            .matchedGeometryEffect(id: reduceMotion ? item.id : "selection", in: selection)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .accessibilityIdentifier("\(idPrefix).\(item.id.replacingOccurrences(of: " ", with: "_"))")
    }
}

struct ModeStripView: View {
    let selected: ViewfinderMode
    var isVertical: Bool = false
    let onSelect: (ViewfinderMode) -> Void

    var body: some View {
        GlassSegmentedPill(
            items: ViewfinderMode.allCases,
            selected: selected,
            label: \.label,
            idPrefix: "vf.mode",
            accessibilityName: "Mode",
            isVertical: isVertical,
            onSelect: onSelect
        )
    }
}

// MARK: - Lens Zoom

struct LensSwitcherPill: View {
    let gear: Gear
    let activeLens: String
    let onSelect: (String) -> Void

    private struct Lens: Hashable, Identifiable {
        let id: String
        let title: String
    }

    private var lenses: [Lens] {
        let order = ["ultra wide", "wide", "telephoto"]
        return gear.names(front: false)
            .sorted { (order.firstIndex(of: $0) ?? 99) < (order.firstIndex(of: $1) ?? 99) }
            .map { Lens(id: $0, title: gear.zoom($0) ?? WT.lensDisplayName($0)) }
    }

    var body: some View {
        let list = lenses
        if list.count > 1, let active = list.first(where: { $0.id == activeLens }) ?? list.first {
            GlassSegmentedPill(
                items: list,
                selected: active,
                label: \.title,
                idPrefix: "vf.lens",
                accessibilityName: "Zoom",
                onSelect: { onSelect($0.id) }
            )
            .monospacedDigit()
        }
    }
}

// MARK: - Format Pill

/// "4K 30 · 42m". Opens Controls. A yellow dot means the current settings clash.
struct FormatPill: View {
    let store: WitnessStore
    let action: () -> Void

    private var remaining: (short: String, spoken: String)? {
        let seconds = store.telemetry.remainingSeconds
        guard seconds.isFinite, seconds > 0, seconds < 36_000 else { return nil }
        if seconds < 60 { return ("<1m", "less than a minute left") }
        if seconds < 5_400 {
            let minutes = Int(seconds / 60)
            return ("\(minutes)m", "\(minutes) minutes left")
        }
        let hours = Int(seconds / 3_600)
        return ("\(hours)h left", "\(hours) hours left")
    }

    var body: some View {
        let picture = store.vfLeadCamera.picture
        let hasClash = store.currentClash != nil
        Button(action: action) {
            HStack(spacing: 7) {
                if hasClash {
                    Circle()
                        .fill(WT.warn)
                        .frame(width: 7, height: 7)
                }
                HStack(spacing: 5) {
                    Text(picture)
                    if let remaining {
                        Text("· \(remaining.short)")
                            .fontWeight(.regular)
                            .foregroundStyle(Color.white.opacity(0.8))
                    }
                }
                .lineLimit(1)
                .fixedSize()
            }
            .font(.subheadline.weight(.semibold))
            .monospacedDigit()
            .foregroundStyle(.primary)
            .padding(.horizontal, 15)
            .frame(minHeight: WT.hitMin)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .glassEffect(WT.interactiveGlass, in: .capsule)
        .accessibilityLabel("Video format \(picture)")
        .accessibilityValue([remaining?.spoken, hasClash ? "Settings need attention" : nil].compactMap { $0 }.joined(separator: ", "))
        .accessibilityHint("Opens Controls")
        .accessibilityIdentifier("vf.status_pill")
    }
}

// MARK: - Recording Timer & Progress

struct RecordingTimer: View {
    let store: WitnessStore

    private var text: String {
        if store.setup.screen.showTimecode, store.telemetry.timecode != "00:00:00:00" {
            return store.telemetry.timecode
        }
        let total = store.elapsedSeconds.isFinite ? max(0, Int(store.elapsedSeconds)) : 0
        let hours = total / 3_600, minutes = (total % 3_600) / 60, seconds = total % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, seconds)
            : String(format: "%02d:%02d", minutes, seconds)
    }

    var body: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(.white)
                .frame(width: 7, height: 7)
            Text(text)
                .font(.headline)
                .monospacedDigit()
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 15)
        .frame(minHeight: 38)
        .background(WT.tally, in: .capsule)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Recording")
        .accessibilityValue(text)
        .accessibilityIdentifier("vf.tally")
    }
}

struct WorkingPill: View {
    let label: String

    var body: some View {
        HStack(spacing: 9) {
            ProgressView()
                .controlSize(.small)
            Text(label)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .padding(.horizontal, 15)
        .frame(minHeight: WT.hitMin)
        .glassEffect(WT.chromeGlass, in: .capsule)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("vf.working")
    }
}

// MARK: - Message Slot

/// The single line under the top bar. The viewfinder picks the most important one.
struct ViewfinderMessage: Equatable {
    enum Tone { case plain, warning, error }

    var id: String
    var text: String
    var tone: Tone = .plain
    var actionLabel: String? = nil
    var actionID: String? = nil
    /// Goes away by itself, or with a tap.
    var isTemporary = false
}

struct MessagePill: View {
    let message: ViewfinderMessage
    let onAction: (String) -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            switch message.tone {
            case .plain:
                EmptyView()
            case .warning:
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(WT.warn)
            case .error:
                Image(systemName: "exclamationmark.circle.fill")
                    .foregroundStyle(WT.tally)
            }

            Text(message.text)
                .foregroundStyle(.primary)
                .multilineTextAlignment(.leading)
                .lineLimit(3)
                .padding(.vertical, 10)

            if let label = message.actionLabel, let id = message.actionID {
                Button { onAction(id) } label: {
                    Text(label)
                        .fontWeight(.semibold)
                        .foregroundStyle(.primary)
                        .frame(minWidth: WT.hitMin, minHeight: WT.hitMin)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier(id == "retry_session" ? "vf.session_retry" : "vf.message_action")
            }
        }
        .font(.subheadline.weight(.medium))
        .padding(.horizontal, 16)
        .frame(minHeight: WT.hitMin)
        .contentShape(Rectangle())
        .onTapGesture { if message.isTemporary { onDismiss() } }
        .glassEffect(WT.chromeGlass, in: .rect(cornerRadius: WT.hitMin / 2))
        .frame(maxWidth: 440)
        .accessibilityElement(children: message.actionLabel == nil ? .combine : .contain)
        .accessibilityIdentifier(message.isTemporary ? "toast.banner" : "vf.coach_hint")
        .task(id: message.id) {
            guard message.isTemporary else { return }
            AccessibilityNotification.Announcement(message.text).post()
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { onDismiss() }
        }
    }
}

struct AppendTargetChip: View {
    let title: String
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Text("Adding to \(title)")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
            Button(action: onCancel) {
                Image(systemName: "xmark")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: WT.hitMin, height: WT.hitMin)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Stop adding to this recording")
            .accessibilityIdentifier("vf.append_cancel")
        }
        .padding(.leading, 16)
        .frame(minHeight: WT.hitMin)
        .glassEffect(WT.chromeGlass, in: .capsule)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("vf.append_chip")
    }
}

/// Plain text on the picture. The scrim behind it keeps it readable.
struct QuietLine: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.subheadline.weight(.medium))
            .monospacedDigit()
            .foregroundStyle(.white)
            .multilineTextAlignment(.center)
            .shadow(color: .black.opacity(0.55), radius: 3, y: 1)
            .fixedSize(horizontal: false, vertical: true)
            .allowsHitTesting(false)
            .accessibilityIdentifier("vf.quiet_line")
    }
}

// MARK: - Guided Set Capture Steps

struct GuidedStepsView: View {
    let state: DoItAllState
    let onSkip: () -> Void
    let onFinish: () -> Void

    private var isLast: Bool { state.currentIndex >= state.steps.count - 1 }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
                ForEach(Array(state.steps.enumerated()), id: \.element.id) { index, step in
                    Capsule()
                        .fill(fill(index: index, step: step))
                        .frame(height: 4)
                }
            }
            .padding(.top, 14)
            .accessibilityHidden(true)

            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(line)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)

                if state.active {
                    Button(action: isLast ? onFinish : onSkip) {
                        Text(isLast ? "Finish" : "Skip")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .frame(minWidth: WT.hitMin, minHeight: WT.hitMin)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier(isLast ? "doitall.finish" : "doitall.skip")
                }
            }
            .padding(.vertical, 6)
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: 440)
        .glassEffect(WT.chromeGlass, in: .rect(cornerRadius: 22))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("doitall.stepper")
    }

    private func fill(index: Int, step: DoItAllStep) -> Color {
        if state.completed.contains(step) { return WT.ok }
        if state.active && index == state.currentIndex { return .white }
        return .white.opacity(0.25)
    }

    private var title: String {
        guard state.active, let step = state.current else { return "\(state.steps.count) steps, one recording" }
        let name = switch step {
        case .scan: "Scan the room"
        case .hdri: "Capture the light"
        case .take: "Film the take"
        case .cleanPlate: "Clean plate"
        case .roomTone: "Room tone"
        }
        return "\(state.currentIndex + 1) of \(state.steps.count) · \(name)"
    }

    private var line: String {
        guard state.active, let step = state.current else { return "Press the shutter to begin." }
        return switch step {
        case .scan: "Turn slowly, then tilt up and down once."
        case .hdri: "Stand where your subject will be."
        case .take: "Frame the shot and record."
        case .cleanPlate: "Clear the frame and hold steady."
        case .roomTone: "Keep everyone quiet for a few seconds."
        }
    }
}

// MARK: - After a Take

struct PostTakeToast: View {
    let banner: PostTakeBanner
    let title: String
    var isKept: Bool = false
    let onView: () -> Void
    let onAddScan: () -> Void
    var onToggleKeep: (() -> Void)? = nil
    var onNextTake: (() -> Void)? = nil
    let onDismiss: () -> Void

    @State private var dragX: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Only something the person may need to act on. A good take says nothing more.
    private var problem: String? {
        if banner.health.grade != .clean, !banner.health.summary.isEmpty { return banner.health.summary }
        if banner.verdict?.grade == .hard { return banner.verdict?.why ?? "This take may be hard to use" }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if banner.scriptID != nil {
                scriptTakeContent
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 14) {
                        titleText.fixedSize()
                        Spacer(minLength: 4)
                        if banner.offerScanAfter { addScanButton }
                        viewButton
                        closeButton
                    }
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(spacing: 14) {
                            titleText
                            Spacer(minLength: 4)
                            viewButton
                            closeButton
                        }
                        if banner.offerScanAfter { addScanButton }
                    }
                }
            }
            if let problem {
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(WT.warn)
                    Text(problem)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                .font(.footnote)
                .padding(.trailing, 16)
                .padding(.bottom, 12)
                .accessibilityElement(children: .combine)
            }
        }
        .padding(.leading, 18)
        .padding(.vertical, 3)
        .frame(maxWidth: 420)
        .glassEffect(WT.chromeGlass, in: .rect(cornerRadius: 25))
        .offset(x: dragX)
        .gesture(
            DragGesture(minimumDistance: 12)
                .onChanged { dragX = $0.translation.width }
                .onEnded { value in
                    if abs(value.predictedEndTranslation.width) > 140 || value.predictedEndTranslation.height > 90 {
                        onDismiss()
                    } else {
                        withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) { dragX = 0 }
                    }
                }
        )
        .task(id: banner.id) {
            dragX = 0
            // Someone using VoiceOver needs time to reach it, so it waits for them.
            guard !UIAccessibility.isVoiceOverRunning else { return }
            try? await Task.sleep(for: .seconds(max(2, banner.expiresAt.timeIntervalSinceNow)))
            if !Task.isCancelled { onDismiss() }
        }
        .accessibilityElement(children: .contain)
        .accessibilityAction(.escape, onDismiss)
        .accessibilityIdentifier("posttake.card")
    }

    // MARK: Script Takes

    private var scriptTakeLabel: String {
        guard let number = banner.scriptTakeNumber ?? banner.recording.scriptTakeNumber else { return "Take saved" }
        return "Take \(number) saved"
    }

    /// One row on most iPhones. The close button goes first when space is short, because a swipe also closes it.
    private var scriptTakeContent: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                scriptTakeTitle
                Spacer(minLength: 2)
                scriptTakeActions
                closeButton
                    .padding(.leading, 6)
            }
            HStack(spacing: 6) {
                scriptTakeTitle
                Spacer(minLength: 2)
                scriptTakeActions
            }
            .padding(.trailing, 9)
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 6) {
                    scriptTakeTitle
                    Spacer(minLength: 2)
                    scriptPill("View", id: "posttake.inspect", action: onView)
                    closeButton
                        .padding(.leading, 6)
                }
                HStack(spacing: 6) {
                    keepButton
                    if let onNextTake {
                        scriptPill("Next Take", id: "posttake.next_take", action: onNextTake)
                    }
                }
                .padding(.trailing, 9)
                .padding(.bottom, 3)
            }
        }
    }

    private var scriptTakeTitle: some View {
        Text(scriptTakeLabel)
            .font(.subheadline.weight(.semibold))
            .monospacedDigit()
            .foregroundStyle(.primary)
            .lineLimit(1)
            .fixedSize()
    }

    @ViewBuilder
    private var scriptTakeActions: some View {
        keepButton
        if let onNextTake {
            scriptPill("Next Take", id: "posttake.next_take", action: onNextTake)
        }
        scriptPill("View", id: "posttake.inspect", action: onView)
    }

    @ViewBuilder
    private var keepButton: some View {
        if let onToggleKeep {
            scriptPill(
                isKept ? "Kept" : "Keep",
                symbol: isKept ? "star.fill" : "star",
                isOn: isKept,
                id: "posttake.keep",
                action: onToggleKeep
            )
            .accessibilityLabel("Keep take")
            .accessibilityAddTraits(isKept ? .isSelected : [])
        }
    }

    private func scriptPill(
        _ title: String,
        symbol: String? = nil,
        isOn: Bool = false,
        id: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let symbol { Image(systemName: symbol) }
                Text(title)
            }
            .font(.footnote.weight(.semibold))
            .foregroundStyle(isOn ? Color.black : Color.primary)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 11)
            .frame(minHeight: 32)
            .background(isOn ? Color.white : Color.white.opacity(0.18), in: .capsule)
            .frame(minHeight: WT.hitMin)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }

    private var titleText: some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .monospacedDigit()
            .foregroundStyle(.primary)
            .lineLimit(1)
    }

    private var addScanButton: some View {
        textButton("Add 3D Scan", id: "posttake.scan", action: onAddScan)
    }

    private var viewButton: some View {
        textButton("View", id: "posttake.inspect", action: onView)
    }

    private func textButton(_ title: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 14)
                .frame(minHeight: 32)
                .background(Color.white.opacity(0.18), in: .capsule)
                .frame(minHeight: WT.hitMin)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }

    private var closeButton: some View {
        Button(action: onDismiss) {
            Image(systemName: "xmark")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: WT.hitMin, height: WT.hitMin)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.leading, -14)
        .accessibilityLabel("Close")
        .accessibilityIdentifier("posttake.dismiss")
    }
}

// MARK: - Scan Progress

/// One instruction while a scan runs, with coverage or room size when there is something to show.
struct ScanProgressCard: View {
    let store: WitnessStore

    private struct Content {
        var title: String
        var detail: String? = nil
        var showsCoverage = false
        var isWorking = false
        var action: (title: String, id: String, run: @MainActor () -> Void)? = nil
    }

    var body: some View {
        if let content {
            HStack(spacing: 12) {
                if content.showsCoverage {
                    ScanCoverageRing(progress: store.scanProgress)
                        .frame(width: 44, height: 44)
                        .accessibilityLabel("Coverage")
                        .accessibilityValue(WT.percentString(store.scanProgress.coverageFraction))
                } else if content.isWorking {
                    ProgressView()
                        .controlSize(.small)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(content.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    if let detail = content.detail {
                        Text(detail)
                            .font(.footnote)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .combine)

                if let action = content.action {
                    Spacer(minLength: 4)
                    Button(action: action.run) {
                        Text(action.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .frame(minWidth: WT.hitMin, minHeight: WT.hitMin)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier(action.id)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 8)
            .frame(minHeight: 56)
            .glassEffect(WT.chromeGlass, in: .rect(cornerRadius: 28))
            .frame(maxWidth: 420)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("vf.scan_progress")
        }
    }

    private var content: Content? {
        if store.phase == .scanning {
            return store.mode == .scan && store.scanSubmode == .face ? faceContent : meshContent
        }
        guard store.mode == .scan else { return nil }
        switch store.scanSubmode {
        case .room: return roomContent
        case .object: return objectContent
        case .lidar, .face: return nil
        }
    }

    private var meshContent: Content {
        let p = store.scanProgress
        let title: String
        if store.telemetry.trackingState < 2 {
            title = "Move slowly"
        } else if p.coverageFraction >= 0.999 {
            title = "All covered. Stop when you're ready"
        } else if !p.azimuthBins.allSatisfy({ $0 }) {
            title = "Turn slowly, all the way around"
        } else if !p.lookedUp {
            title = "Tilt up to the ceiling"
        } else if !p.lookedDown {
            title = "Tilt down to the floor"
        } else {
            title = "Walk closer to add detail"
        }
        return Content(title: title, showsCoverage: true)
    }

    private var faceContent: Content {
        Content(title: store.scanProgress.seesFace ? "Turn slowly and make expressions" : "Center your face")
    }

    private var roomContent: Content? {
        let snap = store.roomPlan
        switch snap.stage {
        case .scanning:
            let size = Self.roomSize(areaM2: snap.floorAreaM2, heightM: snap.ceilingHeightM)
            return Content(title: "Point at walls, corners, and doors", detail: size)
        case .processing:
            return Content(title: "Building your room", isWorking: true)
        case .unsupported, .idle, .completed, .failed:
            return nil
        }
    }

    private var objectContent: Content? {
        let snap = store.objectCapture
        let photos = "\(snap.shotsTaken) \(snap.shotsTaken == 1 ? "photo" : "photos")"
        switch snap.stage {
        case .detecting:
            return Content(
                title: "Fit the box around the object",
                action: ("Reset", "obj.reset", { store.backend?.objectCaptureResetDetection() })
            )
        case .capturing:
            let feedback = snap.feedback.first ?? ""
            return Content(
                title: feedback.isEmpty ? "Walk slowly around the object" : feedback,
                detail: photos,
                action: ("Flip", "obj.flip", { store.backend?.objectCaptureBeginNewPass(flipped: true) })
            )
        case .passDone:
            return Content(
                title: "Turn the object over to scan the bottom",
                detail: photos,
                action: ("Flip", "obj.flip", { store.backend?.objectCaptureBeginNewPass(flipped: true) })
            )
        case .reconstructing:
            return Content(
                title: "Building the 3D model",
                detail: WT.percentString(snap.reconstructionProgress),
                isWorking: true
            )
        case .unsupported, .idle, .ready, .completed, .failed:
            return nil
        }
    }

    /// "18 m² · 2.4 m high", or feet where people use them.
    static func roomSize(areaM2: Double, heightM: Double, locale: Locale = .current) -> String? {
        let usesFeet = locale.measurementSystem == .us
        var parts: [String] = []
        if areaM2.isFinite, areaM2 > 0 {
            let area = (usesFeet ? areaM2 * 10.7639 : areaM2).formatted(.number.precision(.fractionLength(0)))
            parts.append(usesFeet ? "\(area) ft²" : "\(area) m²")
        }
        if heightM.isFinite, heightM > 0 {
            if usesFeet {
                let inches = Int((heightM * 39.3701).rounded())
                parts.append("\(inches / 12)′ \(inches % 12)″ high")
            } else {
                parts.append("\(heightM.formatted(.number.precision(.fractionLength(1)))) m high")
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

// MARK: - Light Progress

struct LightProgressPill: View {
    let progress: HDRIProgress
    let isShooting: Bool

    var body: some View {
        let total = progress.sectors.count
        HStack(spacing: 8) {
            Text("\(progress.capturedCount) of \(total)")
                .fontWeight(.semibold)
                .monospacedDigit()
                .foregroundStyle(.primary)
            Text(line(total: total))
                .foregroundStyle(.secondary)
        }
        .font(.subheadline)
        .lineLimit(1)
        .padding(.horizontal, 18)
        .frame(minHeight: WT.hitMin)
        .glassEffect(WT.chromeGlass, in: .capsule)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("vf.light_progress")
    }

    private func line(total: Int) -> String {
        if progress.capturedCount >= total { return "Ready to finish" }
        return isShooting || progress.alignedToTarget ? "Hold still" : "Aim at the next dot"
    }
}

// MARK: - Shutter

struct RecordButton: View {
    enum Look: Equatable {
        /// Red core: starts a recording or a scan.
        case record
        /// White core: takes a photo.
        case photo
        /// White core with progress around it.
        case photoProgress(Double)
        case stop
        /// Red square with progress around it.
        case stopProgress(Double)
        /// Everything is captured; the next press finishes.
        case finish
        case wait(label: String)
    }

    let look: Look
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var progress: Double? {
        switch look {
        case .photoProgress(let p), .stopProgress(let p): min(max(p.isFinite ? p : 0, 0), 1)
        case .finish: 1
        case .record, .photo, .stop, .wait: nil
        }
    }

    private var isStop: Bool {
        switch look {
        case .stop, .stopProgress: true
        case .record, .photo, .photoProgress, .finish, .wait: false
        }
    }

    private var isWaiting: Bool {
        if case .wait = look { return true }
        return false
    }

    private var coreColor: Color {
        switch look {
        case .record, .stop, .stopProgress: WT.tally
        case .photo, .photoProgress, .finish: .white
        case .wait: .white.opacity(0.14)
        }
    }

    private var label: String {
        switch look {
        case .record: "Record"
        case .photo, .photoProgress: "Take photo"
        case .stop, .stopProgress: "Stop"
        case .finish: "Finish"
        case .wait(let label): label
        }
    }

    var body: some View {
        Button {
            WT.hapticMedium()
            action()
        } label: {
            ZStack {
                Circle()
                    .strokeBorder(.white.opacity(isWaiting || progress != nil ? 0.32 : 1), lineWidth: 4)

                Circle()
                    .inset(by: 2)
                    .trim(from: 0, to: progress ?? 0)
                    .stroke(.white, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .opacity(progress == nil ? 0 : 1)

                RoundedRectangle(cornerRadius: isStop ? 8 : 30, style: .continuous)
                    .fill(coreColor)
                    .frame(width: isStop ? 30 : 60, height: isStop ? 30 : 60)

                if look == .finish {
                    Image(systemName: "checkmark")
                        .font(.system(size: 24, weight: .bold))
                        .foregroundStyle(.black)
                }
                if isWaiting {
                    ProgressView()
                        .tint(.white)
                }
            }
            .frame(width: WT.shutterSize, height: WT.shutterSize)
            .contentShape(Circle())
            .animation(WT.motion(WT.spring, reduce: reduceMotion), value: look)
        }
        .buttonStyle(WitnessPressStyle(pressedScale: 0.93))
        .frame(width: WT.shutterSize, height: WT.shutterSize)
        .contentShape(.accessibility, Circle())
        .disabled(isWaiting)
        .accessibilityLabel(label)
        .accessibilityValue(progress.map { WT.percentString($0) } ?? "")
        .accessibilityIdentifier("vf.record")
    }
}

// MARK: - Library Thumbnail

struct LibraryThumbButton: View {
    let thumbnail: UIImage?
    let count: Int
    let autoSaveProgress: Double?
    let hasRecovery: Bool
    let action: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 13, style: .continuous)
        Button(action: action) {
            ZStack {
                Color(white: 0.16)
                if let thumbnail {
                    Image(uiImage: thumbnail)
                        .resizable()
                        .scaledToFill()
                } else {
                    Image(systemName: "film.stack")
                        .font(.system(size: 19, weight: .medium))
                        .foregroundStyle(.white.opacity(0.85))
                }
                if let autoSaveProgress {
                    Color.black.opacity(0.55)
                    Circle()
                        .stroke(.white.opacity(0.25), lineWidth: 2.5)
                        .padding(13)
                    Circle()
                        .trim(from: 0, to: min(max(autoSaveProgress, 0), 1))
                        .stroke(.white, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .padding(13)
                }
            }
            .frame(width: 50, height: 50)
            .clipShape(shape)
            .overlay { shape.strokeBorder(.white.opacity(0.15), lineWidth: 1) }
            .overlay(alignment: .topTrailing) {
                if hasRecovery {
                    Circle()
                        .fill(WT.warn)
                        .frame(width: 10, height: 10)
                        .offset(x: 3, y: -3)
                }
            }
            .contentShape(shape)
        }
        .buttonStyle(WitnessPressStyle())
        .accessibilityLabel("Library")
        .accessibilityValue(count == 0 ? "Empty" : "\(count) \(count == 1 ? "recording" : "recordings")")
        .accessibilityIdentifier("vf.library")
    }
}

// MARK: - Camera Control (Back, Both, Front)

struct CameraControl: View {
    let store: WitnessStore

    var body: some View {
        let choices = store.cameraChoices
        let current = store.captureCameras
        Group {
            if choices.count > 2 {
                Menu {
                    ForEach(choices) { choice in
                        Button { select(choice) } label: {
                            if choice == current { Image(systemName: "checkmark") }
                            Text(choice.label)
                            if let detail = detail(choice) { Text(detail) }
                        }
                        .accessibilityAddTraits(choice == current ? .isSelected : [])
                    }
                } label: {
                    pill(current, symbol: "arrow.triangle.2.circlepath.camera")
                }
                .menuOrder(.fixed)
                .accessibilityHint("Chooses which cameras record")
            } else if let other = choices.first(where: { $0 != current }) {
                Button { select(other) } label: {
                    pill(current, symbol: "arrow.triangle.2.circlepath.camera")
                }
                .accessibilityHint("Switches to \(other.label)")
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Camera")
        .accessibilityValue(current.label)
        .accessibilityIdentifier("vf.flip")
    }

    private func pill(_ choice: CaptureCameraChoice, symbol: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.caption.weight(.semibold))
                .foregroundStyle(Color.white.opacity(0.85))
            Text(choice.label)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
        }
        .lineLimit(1)
        .fixedSize()
        .padding(.horizontal, 13)
        .frame(minHeight: WT.hitMin)
        .contentShape(Capsule())
        .glassEffect(WT.interactiveGlass, in: .capsule)
    }

    private func select(_ choice: CaptureCameraChoice) {
        guard choice != store.captureCameras else { return }
        WT.hapticSelect()
        store.backend?.setCaptureCameras(choice)
    }

    private func detail(_ choice: CaptureCameraChoice) -> String? {
        switch choice {
        case .back: store.gear.tracks(store.setup, front: false) ? "3D tracking" : nil
        case .both: "Front and back, no 3D tracking"
        case .front: "Front camera only"
        }
    }
}

// MARK: - Shutter Dock

/// Library, shutter and camera control. In landscape the same controls stack beside the picture,
/// with the mode strip above the shutter.
struct ShutterDockView: View {
    let store: WitnessStore
    let router: WitnessRouter
    let isVertical: Bool
    var showsModeStrip: Bool = false
    let onToggleRide: () -> Void

    @State private var showPreparingSpinner = false

    private var isAudioStep: Bool {
        store.mode == .audio
            || (store.mode == .doItAll && store.doItAll.active && store.doItAll.current == .roomTone)
    }

    private var isPhotoMode: Bool {
        store.mode == .hdri || store.vfIsLightProbe
            || (store.mode == .doItAll && store.doItAll.active && store.doItAll.current == .cleanPlate)
    }

    private var isSessionPreparing: Bool {
        store.phase == .idle && !store.isSessionReady && store.sessionError == nil
            && !store.isSimulated && !isAudioStep
    }

    private var isLightComplete: Bool {
        store.vfIsLightProbe && store.hdriProgress.coverageFraction >= 1
    }

    // MARK: Shutter

    private var look: RecordButton.Look {
        switch store.phase {
        case .preparing:
            return .wait(label: "Getting ready")
        case .saving:
            return .wait(label: "Saving")
        case .processing:
            return .wait(label: "Working")
        case .countdown, .recording, .scanning:
            return .stop
        case .capturingPhoto(let fraction, _):
            return .photoProgress(store.vfIsLightProbe ? store.hdriProgress.coverageFraction : fraction)
        case .between:
            return .record
        case .idle:
            return idleLook
        }
    }

    private var idleLook: RecordButton.Look {
        if isAudioStep { return audioLook }
        if isPhotoMode && store.hdriProgress.isStitching { return .wait(label: "Working") }
        if isSessionPreparing && showPreparingSpinner { return .wait(label: "Getting ready") }
        if isPhotoMode {
            if isLightComplete { return .finish }
            return store.vfIsLightSessionOpen ? .photoProgress(store.hdriProgress.coverageFraction) : .photo
        }
        if store.mode == .scan, store.scanSubmode == .object {
            switch store.objectCapture.stage {
            case .capturing:
                let shots = Double(store.objectCapture.shotsTaken) / Double(max(1, store.objectCapture.maxShots))
                return .photoProgress(shots)
            case .passDone: return .finish
            case .reconstructing: return .wait(label: "Building the 3D model")
            case .unsupported, .idle, .ready, .detecting, .completed, .failed: return .record
            }
        }
        if store.mode == .scan, store.scanSubmode == .room {
            if store.roomPlan.stage == .scanning { return .stop }
            if store.roomPlan.stage == .processing { return .wait(label: "Building your room") }
        }
        return .record
    }

    private var audioLook: RecordButton.Look {
        if store.roomTone.phase == .recording || store.roomTone.phase == .countdown {
            let target = store.roomTone.targetSeconds
            return .stopProgress(target > 0 ? store.roomTone.elapsedSeconds / target : 0)
        }
        if store.isRecordingWildTrack || store.irSnapshot.phase == .armed || store.irSnapshot.phase == .capturing {
            return .stop
        }
        return store.irSnapshot.phase == .analyzing ? .wait(label: "Working") : .record
    }

    private var isShutterDisabled: Bool {
        if isSessionPreparing { return true }
        guard store.phase == .idle, store.mode == .scan else { return false }
        if !store.gear.supports(store.scanSubmode) { return true }
        return store.scanSubmode == .object
            && store.objectCapture.stage == .capturing
            && !store.objectCapture.canCaptureShot
    }

    private var shutter: some View {
        RecordButton(look: look) {
            guard !isShutterDisabled else { return }
            if store.mode == .hdri, store.hdriSubmode == .chart, store.phase == .idle {
                // Numbered, so a second chart never replaces the first.
                store.backend?.captureReferenceChart(label: "chart_\(store.hdriProgress.chartCount + 1)")
            } else {
                // Also finishes a light capture once every direction is covered.
                store.backend?.triggerPrimaryAction()
            }
        }
        .disabled(isShutterDisabled)
        .opacity(isShutterDisabled ? 0.45 : 1)
    }

    // MARK: Layout

    var body: some View {
        GlassEffectContainer(spacing: 8) {
            if isVertical {
                VStack(spacing: 8) {
                    VStack(spacing: 8) {
                        if showsModeStrip {
                            ModeStripView(selected: store.viewfinderMode, isVertical: true) {
                                store.backend?.selectViewfinderMode($0)
                            }
                        }
                        trailingActions
                    }
                    .frame(minHeight: 0, maxHeight: .infinity, alignment: .top)

                    shutter

                    VStack(spacing: 8) {
                        if showsCameraControl { CameraControl(store: store) }
                        leadingActions
                    }
                    .frame(minHeight: 0, maxHeight: .infinity, alignment: .bottom)
                }
                .padding(.vertical, 8)
            } else {
                HStack(spacing: 8) {
                    HStack(spacing: 8) {
                        leadingActions
                    }
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    shutter
                    HStack(spacing: 8) {
                        trailingActions
                        if showsCameraControl { CameraControl(store: store) }
                    }
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .trailing)
                }
                .padding(.horizontal, 24)
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .task(id: isSessionPreparing) {
            showPreparingSpinner = false
            guard isSessionPreparing else { return }
            try? await Task.sleep(for: .milliseconds(350))
            if !Task.isCancelled { showPreparingSpinner = true }
        }
    }

    private var showsCameraControl: Bool {
        store.vfIsFilmMode && store.toolCapture == nil && !store.vfIsCapturing && store.cameraChoices.count > 1
    }

    private var isRoomScanOpen: Bool {
        store.roomPlan.stage == .scanning || store.roomPlan.stage == .processing
    }

    /// Library when idle. While something runs, the way out of it.
    @ViewBuilder
    private var leadingActions: some View {
        switch store.phase {
        case .countdown, .between, .scanning:
            GlassTextButton(title: "Cancel", id: "vf.cancel") { store.backend?.cancelPendingAction() }
        case .recording:
            if store.setupMode == .companion || store.setup.beside { markButton }
        case .capturingPhoto:
            if store.vfIsLightSessionOpen { lightCancelButton.disabled(true) }
        case .idle, .preparing, .saving, .processing:
            if store.vfIsNativeScanActive {
                GlassTextButton(title: "Cancel", id: isRoomScanOpen ? "roomplan.cancel" : "obj.cancel") {
                    if isRoomScanOpen { store.backend?.roomPlanCancel() } else { store.backend?.objectCaptureCancel() }
                }
            } else if store.vfIsLightSessionOpen {
                lightCancelButton.disabled(store.phase != .idle)
            } else if !store.vfIsAudioCaptureActive {
                LibraryThumbButton(
                    thumbnail: store.latestThumbnail,
                    count: store.recordings.count,
                    autoSaveProgress: store.autoSaveProgress,
                    hasRecovery: !store.recoveries.isEmpty
                ) { router.openLibrary() }
            }
        }
    }

    @ViewBuilder
    private var trailingActions: some View {
        if store.vfIsLightSessionOpen {
            GlassTextButton(title: "Done", id: "vf.stitch") { store.backend?.finishHDRIStitch() }
                .disabled(store.phase != .idle || store.hdriProgress.isStitching)
        } else if store.mode == .scan, store.scanSubmode == .object,
                  store.objectCapture.stage == .capturing || store.objectCapture.stage == .passDone {
            GlassTextButton(title: "Done", id: "obj.finish") {
                store.backend?.objectCaptureFinish(reconstructOnDevice: true)
            }
        } else if store.phase == .scanning, store.mode == .scan, store.scanSubmode == .face {
            GlassTextButton(title: "Neutral", id: "vf.neutral_face") {
                WT.hapticLight()
                store.backend?.captureNeutralFace()
            }
            .accessibilityHint("Saves a relaxed face as the starting point")
        } else if store.phase == .scanning, store.vfIsFilmMode, store.setup.what == .both {
            GlassTextButton(title: "Skip", id: "vf.skip") { store.backend?.skipCurrentStep() }
        } else if store.phase == .recording, store.setup.elevator.on {
            GlassCircleButton(
                symbol: store.isRideActive ? "arrow.left.and.right" : "lightbulb.max",
                label: store.isRideActive ? "Open doors" : "Practical light",
                id: "vf.ride",
                action: onToggleRide
            )
        }
    }

    private var lightCancelButton: some View {
        GlassTextButton(title: "Cancel", id: "vf.cancel") { store.backend?.resetHDRISession() }
    }

    private var markButton: some View {
        Button {
            WT.hapticLight()
            store.backend?.addVFXMarker(label: "M\(store.liveMarkers.count + 1)")
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "flag.fill")
                Text(store.liveMarkers.isEmpty ? "Mark" : "\(store.liveMarkers.count)")
                    .monospacedDigit()
                    .contentTransition(.numericText())
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.primary)
            .padding(.horizontal, 15)
            .frame(minHeight: WT.hitMin)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .glassEffect(WT.interactiveGlass, in: .capsule)
        .accessibilityLabel("Mark this moment")
        .accessibilityValue(store.liveMarkers.isEmpty ? "" : "\(store.liveMarkers.count) marked")
        .accessibilityIdentifier("vf.mark")
    }
}
