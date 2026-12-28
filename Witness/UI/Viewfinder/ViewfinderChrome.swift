import SwiftUI

// MARK: - Viewfinder Store Helpers (mirrors LiveWitnessBackend effective state)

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

    var vfIsNativeScanActive: Bool {
        switch objectCapture.stage {
        case .detecting, .capturing, .passDone, .reconstructing:
            return true
        default:
            break
        }
        switch roomPlan.stage {
        case .scanning, .processing:
            return true
        default:
            return false
        }
    }

    var vfIsSessionBusy: Bool {
        phase.isBusy || vfIsAudioCaptureActive || vfIsNativeScanActive
    }

    private func vfAlternateBackLens(excluding lensName: String) -> String? {
        let available = gear.names(front: false)
        if available.isEmpty {
            guard !didDiscoverGear else { return nil }
            return lensName == "ultra wide" ? "wide" : "ultra wide"
        }
        let preferred = ["ultra wide", "wide", "telephoto"]
        for name in preferred where name != lensName && available.contains(name) {
            return name
        }
        return available.first { $0 != lensName }
    }

    /// Mirrors `LiveWitnessBackend.effectiveSetup` so viewfinder chrome and Pro Drawer
    /// reflect Dual-mode overrides (`live = false`, forced secondary camera, distinct rear lens).
    var vfEffectiveSetup: Setup {
        var s = setup
        if mode == .dual {
            s.live = false
            if s.beside {
                s.face.on = true
            } else {
                s.room.on = true
                if !isFront && s.back.lens == s.room.lens,
                   let alt = vfAlternateBackLens(excluding: s.back.lens) {
                    s.room.lens = alt
                    let roomFormats = gear.formats(s, \.room)
                    if !roomFormats.isEmpty {
                        s.room = Gear.nearest(roomFormats, s.room, beside: roomFormats.contains(where: \.beside))
                    }
                }
            }
        }
        return s
    }

    /// Mirrors `LiveWitnessBackend.effectiveIsFront`.
    var vfEffectiveIsFront: Bool {
        let s = vfEffectiveSetup
        if s.beside { return false }
        if mode == .dual && !isFront && s.back.lens == s.room.lens {
            return true
        }
        return isFront
    }

    var vfActiveCamera: Setup.Camera {
        let s = vfEffectiveSetup
        return s[keyPath: s.lead(front: vfEffectiveIsFront)]
    }

    var vfCurrentClash: Gear.Clash? {
        guard didDiscoverGear, mode == .take || mode == .dual || mode == .doItAll else { return nil }
        return gear.clash(vfEffectiveSetup, front: vfEffectiveIsFront)
    }

    /// True when ARKit (`ARScanEngine`) owns film capture instead of `AVCaptureEngine`.
    var vfIsARFilmActive: Bool {
        guard mode == .take || (mode == .doItAll && (!doItAll.active || doItAll.current == .take)) else {
            return false
        }
        return gear.tracks(vfEffectiveSetup, front: vfEffectiveIsFront)
    }
}

// MARK: - Top Bar Status Pill

struct StatusPillButton: View {
    let store: WitnessStore
    let action: () -> Void

    private var statusDotColor: Color {
        if store.sessionError != nil || store.telemetry.thermalLevel >= 3 { return WT.tally }
        if store.telemetry.thermalLevel == 2 || store.telemetry.exposureShifted || store.telemetry.lensSmudged {
            return WT.caution
        }
        if store.vfCurrentClash != nil { return WT.warn }
        guard store.isSessionReady else { return WT.inkTertiary }
        if case .arWorld = store.sessionOwner {
            switch store.telemetry.trackingState {
            case 0: return WT.tally
            case 1: return WT.caution
            default: return WT.ok
            }
        }
        return WT.ok
    }

    private var primaryText: String {
        switch store.mode {
        case .audio:
            let hz = store.audioRoute.sampleRate
            let safeHz = (hz.isFinite && hz > 0) ? hz : 48_000
            let sr = Int((safeHz / 1000.0).rounded())
            return "\(sr) kHz · 24-BIT"
        case .hdri:
            if store.hdriSubmode == .probe {
                let w = store.setup.hdri.resolutionWidth
                return "\(w >= 2048 ? "\(w / 1024)K" : "\(w)p") · \(store.setup.hdri.bracketStops.count) EV"
            }
            return store.hdriSubmode == .cleanPlate ? "PLATE · \(store.setup.hdri.cleanPlateFrames)F" : "REF · CHART"
        case .scan:
            switch store.scanSubmode {
            case .lidar: return "LiDAR · 3D"
            case .object: return "OBJECT · 3D"
            case .room: return "ROOMPLAN"
            case .face: return "TRUEDEPTH"
            }
        case .take, .dual, .doItAll:
            let cam = store.vfActiveCamera
            let colorTag = store.isSessionReady && !store.isSimulated
                ? WT.colorSpaceShort(store.telemetry.activeColor)
                : cam.colour.shortTag
            let codecSuffix = cam.codec == .hevc ? "" : " · \(cam.codec.shortTag)"
            return "\(cam.picture) · \(colorTag)\(codecSuffix)"
        }
    }

    private var inlineFlags: [(text: String, color: Color)] {
        var out: [(String, Color)] = []
        if store.telemetry.thermalLevel >= 3 {
            out.append(("HOT", WT.tally))
        } else if store.telemetry.thermalLevel == 2 {
            out.append(("WARM", WT.caution))
        }
        if store.permissions.microphone == .denied {
            out.append(("MIC OFF", WT.tally))
        }
        if store.telemetry.storageIsExternal || (store.activeStorageTarget != nil && store.activeStorageTarget?.kind != .internalDisk) {
            out.append(("SSD", WT.inkSecondary))
        }
        if store.telemetry.lensSmudged {
            out.append(("SMUDGE", WT.warn))
        }
        #if targetEnvironment(simulator)
        if store.isSimulated {
            out.append(("SIM", WT.inkSecondary))
        }
        #endif
        return out
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Circle()
                    .fill(statusDotColor)
                    .frame(width: 6, height: 6)

                HStack(spacing: 4) {
                    Text(primaryText)
                        .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(WT.ink)
                        .lineLimit(1)

                    ForEach(Array(inlineFlags.prefix(2).enumerated()), id: \.offset) { _, flag in
                        Text("·")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(WT.inkSecondary.opacity(0.7))
                        Text(flag.text)
                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(flag.color)
                            .lineLimit(1)
                    }
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 36)
            .glassEffect(WT.interactiveGlass, in: .capsule)
            .frame(minHeight: WT.hitMin)
            .contentShape(Rectangle())
        }
        .buttonStyle(WitnessPressStyle())
        .accessibilityLabel("Format \(primaryText), open camera controls")
        .accessibilityIdentifier("vf.status_pill")
    }
}

// MARK: - Centered Recording Tally Pill

struct RecordingTallyPill: View {
    let store: WitnessStore

    private var labelText: String {
        switch store.phase {
        case .preparing:
            return "PREPARING"
        case .saving(let label):
            return label.uppercased()
        case .processing(let p, let label):
            return "\(label.uppercased()) \(WT.percentString(p))"
        case .capturingPhoto(let p, let label):
            return p > 0 ? "\(label.uppercased()) \(WT.percentString(p))" : label.uppercased()
        case .countdown(let n):
            return "\(n)s"
        case .between:
            return "READY"
        case .recording, .scanning:
            if store.setup.screen.showTimecode && store.telemetry.timecode != "00:00:00:00" {
                return store.telemetry.timecode
            }
            return Formatters.duration(store.elapsedSeconds, showTenths: true)
        case .idle:
            return store.telemetry.timecode
        }
    }

    private var isLiveTally: Bool {
        switch store.phase {
        case .recording, .scanning, .capturingPhoto: true
        default: false
        }
    }

    var body: some View {
        let content = HStack(spacing: 6) {
            if isLiveTally {
                Circle()
                    .fill(Color.white)
                    .frame(width: 7, height: 7)
            } else if store.phase.isWaiting {
                ProgressView()
                    .controlSize(.mini)
                    .tint(WT.ink)
            }

            Text(labelText)
                .font(.system(size: 13.5, weight: isLiveTally ? .bold : .semibold, design: .monospaced).monospacedDigit())
                .foregroundStyle(isLiveTally ? Color.white : WT.ink)
                .lineLimit(1)

            if isLiveTally && store.telemetry.liveDropsTotal > 0 {
                Text("\(store.telemetry.liveDropsTotal) DROP")
                    .font(.system(size: 10, weight: .bold, design: .monospaced).monospacedDigit())
                    .foregroundStyle(WT.tally)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Color.white, in: .capsule)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 34)

        Group {
            if isLiveTally {
                content
                    .background(WT.tally, in: .capsule)
                    .overlay {
                        Capsule().strokeBorder(Color.white.opacity(0.22), lineWidth: 0.75)
                    }
            } else {
                content
                    .glassEffect(WT.strongGlass, in: .capsule)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(isLiveTally ? "Recording \(labelText)" : labelText)
        .accessibilityIdentifier("vf.tally")
    }
}

// MARK: - Coach Hint & Append Target (strictly below top bar)

struct CoachHintPill: View {
    let hint: CoachHint
    var onAction: ((String) -> Void)? = nil

    private var dotColor: Color {
        switch hint.tone {
        case .neutral: WT.inkSecondary
        case .warn: WT.warn
        case .alert: WT.tally
        case .good: WT.ok
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(dotColor)
                .frame(width: 6, height: 6)

            Text(hint.text)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(WT.ink)
                .lineLimit(2)
                .multilineTextAlignment(.leading)

            if let label = hint.actionLabel, let id = hint.actionID, let onAction {
                Button {
                    onAction(id)
                } label: {
                    Text(label)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(WT.base)
                        .padding(.horizontal, 10)
                        .frame(minHeight: 28)
                        .background(WT.ink, in: .capsule)
                        .frame(minHeight: WT.hitMin)
                        .contentShape(Rectangle())
                }
                .buttonStyle(WitnessPressStyle())
            }
        }
        .padding(.horizontal, 13)
        .padding(.vertical, hint.actionLabel == nil ? 7 : 0)
        .frame(minHeight: 32)
        .glassEffect(WT.strongGlass, in: .capsule)
        .accessibilityIdentifier("vf.coach_hint")
    }
}

struct AppendTargetChip: View {
    let bundle: RecordingBundle
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "plus.rectangle.on.folder")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(WT.inkSecondary)
            Text("Adding to \(bundle.slateCode?.isEmpty == false ? bundle.slateCode! : bundle.name)")
                .font(.system(size: 12.5, weight: .medium).monospacedDigit())
                .foregroundStyle(WT.ink)
                .lineLimit(1)
            Button(action: onCancel) {
                Image(systemName: "xmark")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(WT.inkSecondary)
                    .frame(width: 24, height: 24)
                    .background(Color.white.opacity(0.12), in: .circle)
                    .frame(width: WT.hitMin, height: WT.hitMin)
                    .contentShape(Rectangle())
            }
            .buttonStyle(WitnessPressStyle())
            .accessibilityLabel("Cancel appending to shot")
            .accessibilityIdentifier("vf.append_cancel")
            .padding(.trailing, -10)
        }
        .padding(.leading, 12)
        .padding(.trailing, 8)
        .frame(height: 34)
        .glassEffect(WT.strongGlass, in: .capsule)
        .accessibilityIdentifier("vf.append_chip")
    }
}

// MARK: - Do It All 5-Step Progress Rail

struct DoItAllStepperBar: View {
    let state: DoItAllState
    let isRecording: Bool
    let onStart: () -> Void
    let onSkip: () -> Void
    let onFinish: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Step rail
            HStack(spacing: 4) {
                ForEach(Array(state.steps.enumerated()), id: \.element.id) { idx, step in
                    let isDone = state.completed.contains(step)
                    let isSkipped = state.skipped.contains(step)
                    let isCurrent = state.active && idx == state.currentIndex
                    VStack(spacing: 4) {
                        Capsule()
                            .fill(
                                isDone ? WT.ok :
                                isCurrent ? WT.ink :
                                isSkipped ? WT.inkTertiary.opacity(0.45) :
                                Color.white.opacity(0.18)
                            )
                            .frame(height: 3)
                        HStack(spacing: 3) {
                            if isDone {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 8.5, weight: .bold))
                                    .foregroundStyle(WT.ok)
                            }
                            Text(step.shortLabel)
                                .font(.system(size: 10.5, weight: isCurrent ? .semibold : .medium))
                                .foregroundStyle(
                                    isCurrent ? WT.ink :
                                    isDone ? WT.inkSecondary :
                                    WT.inkTertiary
                                )
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
            }

            // Instruction + compact actions
            HStack(spacing: 8) {
                Text(instructionText)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(WT.ink)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if state.active && !isRecording {
                    if !state.isFinished {
                        Button(action: onSkip) {
                            Text("Skip")
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(WT.inkSecondary)
                                .padding(.horizontal, 10)
                                .frame(minHeight: 30)
                                .background(Color.white.opacity(0.12), in: .capsule)
                                .frame(minHeight: WT.hitMin)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(WitnessPressStyle())
                        .accessibilityIdentifier("doitall.skip")
                    }
                    Button(action: onFinish) {
                        Text("Finish")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(WT.base)
                            .padding(.horizontal, 11)
                            .frame(minHeight: 30)
                            .background(WT.ink, in: .capsule)
                            .frame(minHeight: WT.hitMin)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(WitnessPressStyle())
                    .accessibilityIdentifier("doitall.finish")
                } else if !state.active {
                    Button(action: onStart) {
                        Text("Begin")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(WT.base)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 30)
                            .background(WT.ink, in: .capsule)
                            .frame(minHeight: WT.hitMin)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(WitnessPressStyle())
                    .accessibilityIdentifier("doitall.start")
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .padding(.bottom, 6)
        .frame(maxWidth: 440)
        .glassEffect(WT.strongGlass, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .accessibilityIdentifier("doitall.stepper")
    }

    private var instructionText: String {
        if !state.active {
            return "Guided \(state.steps.count)-step shot in one synced bundle."
        }
        if state.isFinished {
            return "All steps done. Tap Finish to close the bundle."
        }
        return state.current?.instruction ?? "Ready."
    }
}

// MARK: - Sub-mode Floating Glass Pill

struct SubmodeStripView<Item: Hashable & Identifiable>: View where Item.ID == String {
    let items: [Item]
    let selected: Item
    let label: (Item) -> String
    let idPrefix: String
    let onSelect: (Item) -> Void
    @Namespace private var ns
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GlassEffectContainer(spacing: 4) {
            HStack(spacing: 2) {
                ForEach(items) { item in
                    let isOn = item == selected
                    Button {
                        guard !isOn else { return }
                        WT.hapticSelect()
                        withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
                            onSelect(item)
                        }
                    } label: {
                        Text(label(item))
                            .font(.system(size: 12.5, weight: isOn ? .semibold : .medium))
                            .foregroundStyle(isOn ? WT.base : WT.ink.opacity(0.82))
                            .lineLimit(1)
                            .fixedSize()
                            .padding(.horizontal, 11)
                            .frame(height: 30)
                            .background {
                                if isOn {
                                    Capsule()
                                        .fill(WT.ink)
                                        .matchedGeometryEffect(id: "sub_pill", in: ns)
                                }
                            }
                            .frame(minHeight: WT.hitMin)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isOn ? .isSelected : [])
                    .accessibilityIdentifier("\(idPrefix).\(item.id)")
                }
            }
            .padding(.horizontal, 4)
            .frame(height: 36)
            .glassEffect(WT.chromeGlass, in: .capsule)
        }
    }
}

// MARK: - Lens Switcher Pill (0.5× / 1× / 4×)

struct LensSwitcherPill: View {
    let gear: Gear
    let activeLens: String
    let onSelect: (String) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var lenses: [String] {
        let order = ["ultra wide", "wide", "telephoto"]
        return gear.names(front: false).sorted { a, b in
            (order.firstIndex(of: a) ?? 99) < (order.firstIndex(of: b) ?? 99)
        }
    }

    var body: some View {
        let list = lenses
        if list.count > 1 {
            GlassEffectContainer(spacing: 4) {
                HStack(spacing: 2) {
                    ForEach(list, id: \.self) { name in
                        let isOn = name == activeLens
                        let title = gear.zoom(name) ?? WT.lensDisplayName(name)
                        Button {
                            guard !isOn else { return }
                            WT.hapticSelect()
                            withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
                                onSelect(name)
                            }
                        } label: {
                            Text(title)
                                .font(.system(size: isOn ? 12.5 : 11.5, weight: isOn ? .bold : .semibold).monospacedDigit())
                                .foregroundStyle(isOn ? WT.base : WT.ink.opacity(0.88))
                                .frame(width: 34, height: 34)
                                .background {
                                    if isOn {
                                        Circle().fill(WT.ink)
                                    }
                                }
                                .frame(minWidth: WT.hitMin, minHeight: WT.hitMin)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(WitnessPressStyle())
                        .accessibilityLabel("\(WT.lensDisplayName(name)) lens, \(title)")
                        .accessibilityAddTraits(isOn ? .isSelected : [])
                        .accessibilityIdentifier("vf.lens.\(name.replacingOccurrences(of: " ", with: "_"))")
                    }
                }
                .padding(.horizontal, 2)
                .frame(height: 38)
                .glassEffect(WT.chromeGlass, in: .capsule)
            }
        }
    }
}

// MARK: - Dismissible Post-Take Card (2 pt emptying timer bar)

struct PostTakeCard: View {
    let banner: PostTakeBanner
    let onInspect: () -> Void
    let onScanRoom: () -> Void
    let onRoomTone: () -> Void
    let onDismiss: () -> Void

    @State private var remaining: CGFloat = 1.0
    @State private var dragX: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var totalSeconds: Double {
        max(2.0, banner.expiresAt.timeIntervalSinceNow)
    }

    private var titleText: String {
        if let code = banner.recording.slateCode, !code.isEmpty { return code }
        if let v = banner.verdict { return v.grade.rawValue }
        return "Take saved"
    }

    private var detailText: String {
        if let why = banner.verdict?.why, !why.isEmpty { return why }
        return banner.health.summary
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                HealthBadge(grade: banner.health.grade)
                Text(titleText)
                    .font(.system(size: 14, weight: .semibold).monospacedDigit())
                    .foregroundStyle(WT.ink)
                    .lineLimit(1)
                if let v = banner.verdict, titleText != v.grade.rawValue {
                    Text("· \(v.grade.rawValue)")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(WT.inkSecondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(WT.inkSecondary)
                        .frame(width: 26, height: 26)
                        .background(Color.white.opacity(0.10), in: .circle)
                        .frame(width: WT.hitMin, height: WT.hitMin)
                        .contentShape(Rectangle())
                }
                .buttonStyle(WitnessPressStyle())
                .accessibilityLabel("Dismiss")
                .accessibilityIdentifier("posttake.dismiss")
                .padding(.trailing, -10)
                .padding(.vertical, -8)
            }

            if !detailText.isEmpty {
                Text(detailText)
                    .font(.system(size: 12.5))
                    .foregroundStyle(WT.inkSecondary)
                    .lineLimit(2)
            }

            HStack(spacing: 8) {
                if banner.offerScanAfter {
                    Button(action: onScanRoom) {
                        Label("Scan room", systemImage: "cube")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(WT.ink)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 34)
                            .background(Color.white.opacity(0.14), in: .capsule)
                            .frame(minHeight: WT.hitMin)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(WitnessPressStyle())
                    .accessibilityIdentifier("posttake.scan")
                }
                if banner.offerRoomTone {
                    Button(action: onRoomTone) {
                        Label("Room tone", systemImage: "waveform")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(WT.ink)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 34)
                            .background(Color.white.opacity(0.14), in: .capsule)
                            .frame(minHeight: WT.hitMin)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(WitnessPressStyle())
                    .accessibilityIdentifier("posttake.roomtone")
                }
                Spacer(minLength: 0)
                Button(action: onInspect) {
                    Text("Inspect")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(WT.base)
                        .padding(.horizontal, 14)
                        .frame(minHeight: 34)
                        .background(WT.ink, in: .capsule)
                        .frame(minHeight: WT.hitMin)
                        .contentShape(Rectangle())
                }
                .buttonStyle(WitnessPressStyle())
                .accessibilityIdentifier("posttake.inspect")
            }
            .padding(.bottom, -4)
        }
        .padding(.horizontal, 14)
        .padding(.top, 10)
        .padding(.bottom, 10)
        .overlay(alignment: .bottom) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Rectangle().fill(Color.white.opacity(0.10))
                    Rectangle()
                        .fill(WT.ink.opacity(0.6))
                        .frame(width: max(0, geo.size.width * remaining))
                }
            }
            .frame(height: 2)
        }
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .glassEffect(WT.strongGlass, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .frame(maxWidth: 400)
        .offset(x: dragX)
        .opacity(max(0.2, 1.0 - abs(dragX) / 220.0))
        .gesture(
            DragGesture(minimumDistance: 12)
                .onChanged { v in
                    if abs(v.translation.width) > abs(v.translation.height) {
                        dragX = v.translation.width
                    }
                }
                .onEnded { v in
                    if abs(v.translation.width) > 90 || v.translation.height > 50 {
                        onDismiss()
                    } else {
                        withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) { dragX = 0 }
                    }
                }
        )
        .task(id: banner.id) {
            let dur = totalSeconds
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                dragX = 0
                remaining = 1.0
            }
            await Task.yield()
            guard !Task.isCancelled else { return }
            withAnimation(.linear(duration: dur)) { remaining = 0.0 }
            try? await Task.sleep(for: .seconds(dur))
            if !Task.isCancelled { onDismiss() }
        }
        .accessibilityIdentifier("posttake.card")
    }
}

// MARK: - Mode Strip (Liquid Glass + Soft Edge-Fade Mask)

struct ModeStripView: View {
    let selected: CaptureMode
    let isDisabled: Bool
    var isLandscape: Bool = false
    let onSelect: (CaptureMode) -> Void

    @Namespace private var fitNS
    @Namespace private var scrollNS
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var fadeLeading: CGFloat = 0
    @State private var fadeTrailing: CGFloat = 0

    private func modeRow(namespace: Namespace.ID) -> some View {
        let itemHPad: CGFloat = isLandscape ? 13 : 10
        return HStack(spacing: 1) {
            ForEach(CaptureMode.allCases) { mode in
                let isOn = mode == selected
                Button {
                    guard !isDisabled, !isOn else { return }
                    WT.hapticSelect()
                    withAnimation(WT.motion(WT.spring, reduce: reduceMotion)) {
                        onSelect(mode)
                    }
                } label: {
                    Text(mode.label)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(isOn ? WT.base : WT.ink.opacity(0.76))
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, itemHPad)
                        .frame(height: 36)
                        .background {
                            if isOn {
                                Capsule()
                                    .fill(WT.ink)
                                    .matchedGeometryEffect(id: "mode_active", in: namespace)
                            }
                        }
                        .frame(minHeight: WT.hitMin)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isDisabled)
                .id(mode)
                .accessibilityAddTraits(isOn ? .isSelected : [])
                .accessibilityIdentifier("vf.mode.\(mode.rawValue)")
            }
        }
        .padding(.horizontal, 4)
    }

    var body: some View {
        GlassEffectContainer(spacing: 6) {
            ViewThatFits(in: .horizontal) {
                modeRow(namespace: fitNS)

                ScrollViewReader { proxy in
                    ScrollView(.horizontal) {
                        modeRow(namespace: scrollNS)
                    }
                    .scrollIndicators(.hidden)
                    .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                    .onScrollGeometryChange(for: [CGFloat].self) { g in
                        [g.contentOffset.x + g.contentInsets.leading, g.contentSize.width, g.containerSize.width]
                    } action: { _, vals in
                        let offset = vals[0], contentW = vals[1], containerW = vals[2]
                        if contentW <= containerW + 2 {
                            fadeLeading = 0
                            fadeTrailing = 0
                        } else {
                            fadeLeading = offset <= 2 ? 0 : min(20, (offset - 2) * 1.2)
                            let rem = contentW - containerW - offset
                            fadeTrailing = rem <= 2 ? 0 : min(20, (rem - 2) * 1.2)
                        }
                    }
                    .mask(EdgeFadeMask(leading: fadeLeading, trailing: fadeTrailing))
                    .onAppear {
                        proxy.scrollTo(selected, anchor: .center)
                    }
                    .onChange(of: selected) { _, next in
                        withAnimation(WT.motion(WT.spring, reduce: reduceMotion)) {
                            proxy.scrollTo(next, anchor: .center)
                        }
                    }
                }
                .frame(maxWidth: 420)
            }
            .frame(height: max(44, WT.hitMin))
            .glassEffect(WT.chromeGlass, in: .capsule)
            .opacity(isDisabled ? 0.45 : 1.0)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("vf.mode_strip")
    }
}

// MARK: - Iconic 74×74 Record Button

struct RecordButton: View {
    enum Look: Equatable {
        case record
        case photo
        case photoProgress(Double)
        case stop
        case progress(Double, isStop: Bool)
        case wait(label: String)
    }

    let look: Look
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isWaiting: Bool {
        if case .wait = look { return true }
        return false
    }

    private var progressValue: Double? {
        switch look {
        case .progress(let p, _), .photoProgress(let p): return min(max(p, 0), 1)
        default: return nil
        }
    }

    private var isStopShape: Bool {
        switch look {
        case .stop: true
        case .progress(_, let isStop): isStop
        default: false
        }
    }

    private var coreColor: Color {
        switch look {
        case .record, .stop: WT.tally
        case .photo, .photoProgress: WT.ink
        case .progress(_, let isStop): isStop ? WT.tally : WT.ink
        case .wait: WT.elevated
        }
    }

    private var accessibilityText: String {
        switch look {
        case .record: "Record"
        case .photo: "Capture"
        case .photoProgress(let p): "Capture, \(WT.percentString(p)) complete"
        case .stop: "Stop"
        case .progress(let p, let isStop):
            isStop ? "Stop, \(WT.percentString(p)) complete" : "Continue, \(WT.percentString(p)) complete"
        case .wait(let label):
            label
        }
    }

    var body: some View {
        Button {
            WT.hapticMedium()
            action()
        } label: {
            ZStack {
                // Outer #F2F2EF ring
                Circle()
                    .strokeBorder(
                        WT.ink.opacity(isWaiting ? 0.35 : (progressValue != nil ? 0.28 : 1.0)),
                        lineWidth: 4
                    )

                // Progress arc (Scan / HDRI / Room Tone / Clean Plate)
                if let p = progressValue {
                    Circle()
                        .inset(by: 2)
                        .trim(from: 0, to: max(0.02, p))
                        .stroke(WT.ink, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }

                // Core
                RoundedRectangle(
                    cornerRadius: isStopShape ? 7 : 29,
                    style: .continuous
                )
                .fill(coreColor)
                .frame(
                    width: isStopShape ? 28 : 58,
                    height: isStopShape ? 28 : 58
                )

                if case .progress(_, let isStop) = look, !isStop {
                    Image(systemName: "checkmark")
                        .font(.system(size: 20, weight: .bold))
                        .foregroundStyle(WT.base)
                }

                if isWaiting {
                    ProgressView()
                        .tint(WT.ink)
                }
            }
            .frame(width: WT.shutterSize, height: WT.shutterSize)
            .contentShape(Circle())
            .animation(WT.motion(WT.spring, reduce: reduceMotion), value: look)
        }
        .buttonStyle(WitnessPressStyle(pressedScale: 0.93))
        .disabled(isWaiting)
        .accessibilityLabel(accessibilityText)
        .accessibilityIdentifier("vf.record")
    }
}

// MARK: - Library Thumbnail Button (ALWAYS visible, even with 0 recordings)

struct LibraryThumbButton: View {
    let thumbnail: UIImage?
    let count: Int
    let autoSaveProgress: Double?
    let hasRecovery: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack(alignment: .topTrailing) {
                Group {
                    if let thumbnail {
                        Image(uiImage: thumbnail)
                            .resizable()
                            .scaledToFill()
                    } else {
                        ZStack {
                            WT.row.opacity(0.9)
                            Image(systemName: "film.stack")
                                .font(.system(size: 19, weight: .medium))
                                .foregroundStyle(WT.ink.opacity(0.88))
                        }
                    }
                }
                .frame(width: 50, height: 50)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.28), lineWidth: 1)
                }
                .overlay {
                    if let p = autoSaveProgress {
                        ZStack {
                            Color.black.opacity(0.55)
                            Circle()
                                .stroke(Color.white.opacity(0.25), lineWidth: 2.5)
                                .padding(12)
                            Circle()
                                .trim(from: 0, to: min(max(p, 0), 1))
                                .stroke(WT.ink, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                                .rotationEffect(.degrees(-90))
                                .padding(12)
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                }

                if hasRecovery {
                    Circle()
                        .fill(WT.warn)
                        .frame(width: 9, height: 9)
                        .overlay(Circle().stroke(WT.canvas, lineWidth: 1.5))
                        .offset(x: 2, y: -2)
                }
            }
            .frame(width: 52, height: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(WitnessPressStyle())
        .accessibilityLabel(count == 0 ? "Library, empty" : "Library, \(count) \(count == 1 ? "take" : "takes")")
        .accessibilityIdentifier("vf.library")
    }
}

// MARK: - Shutter Dock (Portrait Horizontal & Landscape Vertical)

struct ShutterDockView: View {
    let store: WitnessStore
    let router: WitnessRouter
    let isVertical: Bool
    let onOpenLibrary: () -> Void
    let onToggleRide: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showPreparingSpinner: Bool = false

    private var isSessionPreparing: Bool {
        store.phase == .idle && !store.isSessionReady && store.sessionError == nil && !store.isSimulated
            && store.mode != .audio
            && !(store.mode == .doItAll && store.doItAll.active && store.doItAll.current == .roomTone)
    }

    private var recordLook: RecordButton.Look {
        switch store.phase {
        case .preparing:
            return .wait(label: "Preparing")
        case .saving(let label):
            return .wait(label: label.isEmpty ? "Saving" : label)
        case .processing(_, let label):
            return .wait(label: label.isEmpty ? "Processing" : label)
        case .countdown:
            return .stop
        case .recording:
            return .stop
        case .scanning:
            return .progress(store.scanProgress.coverageFraction, isStop: store.mode == .scan)
        case .capturingPhoto(let p, _):
            return .progress(p, isStop: false)
        case .between:
            return .record
        case .idle:
            if store.mode == .audio || (store.mode == .doItAll && store.doItAll.active && store.doItAll.current == .roomTone) {
                if store.roomTone.phase == .recording || store.roomTone.phase == .countdown {
                    let frac = store.roomTone.targetSeconds > 0
                        ? store.roomTone.elapsedSeconds / store.roomTone.targetSeconds
                        : 0
                    return .progress(frac, isStop: true)
                }
                if store.isRecordingWildTrack { return .stop }
                if store.irSnapshot.phase == .armed || store.irSnapshot.phase == .capturing { return .stop }
                if store.irSnapshot.phase == .analyzing { return .wait(label: "Analyzing") }
                return .record
            }
            if isHDRIPhotoContext {
                if store.hdriProgress.isStitching { return .wait(label: "Stitching") }
                if isSessionPreparing && showPreparingSpinner {
                    return .wait(label: "Preparing")
                }
                if isHDRIProbeContext && store.hdriProgress.capturedCount > 0 {
                    return .photoProgress(store.hdriProgress.coverageFraction)
                }
                return .photo
            }
            if store.mode == .scan && store.scanSubmode == .object {
                switch store.objectCapture.stage {
                case .reconstructing: return .wait(label: "Reconstructing")
                case .capturing: return .photo
                default: return .record
                }
            }
            if store.mode == .scan && store.scanSubmode == .room {
                if store.roomPlan.stage == .scanning { return .stop }
                if store.roomPlan.stage == .processing { return .wait(label: "Processing") }
            }
            if isSessionPreparing && showPreparingSpinner {
                return .wait(label: "Preparing")
            }
            return .record
        }
    }

    private var isPrimaryDisabled: Bool {
        if isSessionPreparing { return true }
        guard store.phase == .idle, store.mode == .scan else { return false }
        if store.scanSubmode == .object {
            if store.objectCapture.stage == .unsupported { return true }
            if store.objectCapture.stage == .capturing && !store.objectCapture.canCaptureShot { return true }
        }
        if store.scanSubmode == .room && store.roomPlan.stage == .unsupported { return true }
        if store.scanSubmode == .face && !store.gear.supportsFaceTracking && !store.isSimulated { return true }
        return false
    }

    private func handlePrimary() {
        guard !isPrimaryDisabled else { return }
        switch store.mode {
        case .hdri where store.phase == .idle:
            switch store.hdriSubmode {
            case .probe: store.backend?.captureHDRISector()
            case .cleanPlate: store.backend?.captureCleanPlate()
            case .chart: store.backend?.captureReferenceChart(label: "chart_\(store.hdriProgress.chartCount + 1)")
            }
        case .audio where store.phase == .idle:
            // Stop any active audio capture first so switching submodes never starts a second capture.
            if store.roomTone.phase == .recording || store.roomTone.phase == .countdown {
                store.backend?.stopRoomTone(discard: false)
                return
            }
            if store.isRecordingWildTrack {
                store.backend?.stopWildTrack()
                return
            }
            if store.irSnapshot.phase == .armed || store.irSnapshot.phase == .capturing {
                store.backend?.cancelIRCapture()
                return
            }
            if store.irSnapshot.phase == .analyzing {
                return
            }
            let target = store.appendTarget ?? (router.audioAttachToLast ? store.lastRecording : nil)
            switch store.audioSubmode {
            case .roomTone, .console:
                store.backend?.startRoomTone(seconds: store.setup.sound.roomToneSeconds, attachTo: target)
            case .wild:
                let tag = store.wildTrackTag.isEmpty ? "Dialogue" : store.wildTrackTag
                let note = router.wildNoteDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                store.backend?.startWildTrack(tag: tag, note: note, attachTo: target)
            case .ir:
                store.backend?.startIRCapture(method: router.selectedIRMethod, attachTo: target)
            }
        case .scan where store.scanSubmode == .object && store.phase == .idle:
            switch store.objectCapture.stage {
            case .unsupported, .reconstructing: return
            case .idle, .ready, .completed, .failed: store.backend?.objectCaptureStartDetecting()
            case .detecting: store.backend?.objectCaptureStartCapturing()
            case .capturing: store.backend?.objectCaptureRequestShot()
            case .passDone: store.backend?.objectCaptureFinish(reconstructOnDevice: true)
            }
        case .scan where store.scanSubmode == .room && store.phase == .idle:
            switch store.roomPlan.stage {
            case .unsupported, .processing: return
            case .scanning: store.backend?.roomPlanFinish()
            case .idle, .completed, .failed: store.backend?.roomPlanStart()
            }
        default:
            store.backend?.triggerPrimaryAction()
        }
    }

    var body: some View {
        let primaryDisabled = isPrimaryDisabled
        GlassEffectContainer(spacing: 12) {
            if isVertical {
                let showsDualAux = store.phase == .recording && store.setup.elevator.on
                let auxHeight: CGFloat = showsDualAux ? 96 : 68
                VStack(spacing: 0) {
                    trailingSlot
                        .frame(width: 56, height: auxHeight)
                    Spacer(minLength: 12)
                    RecordButton(look: recordLook, action: handlePrimary)
                        .disabled(primaryDisabled)
                        .opacity(isSessionPreparing ? 0.72 : (primaryDisabled ? 0.38 : 1.0))
                    Spacer(minLength: 12)
                    leadingSlot
                        .frame(width: 56, height: auxHeight)
                }
                .padding(.vertical, showsDualAux ? 14 : 20)
            } else {
                HStack(spacing: 0) {
                    leadingSlot
                        .frame(width: 96, height: 56, alignment: .leading)
                    Spacer(minLength: 12)
                    RecordButton(look: recordLook, action: handlePrimary)
                        .disabled(primaryDisabled)
                        .opacity(isSessionPreparing ? 0.72 : (primaryDisabled ? 0.38 : 1.0))
                    Spacer(minLength: 12)
                    trailingSlot
                        .frame(width: 96, height: 56, alignment: .trailing)
                }
                .padding(.horizontal, 28)
            }
        }
        .task(id: isSessionPreparing) {
            if !isSessionPreparing {
                showPreparingSpinner = false
                return
            }
            do {
                try await Task.sleep(for: .milliseconds(350))
            } catch {
                return
            }
            if !Task.isCancelled && isSessionPreparing {
                showPreparingSpinner = true
            }
        }
    }

    @ViewBuilder
    private var leadingSlot: some View {
        switch store.phase {
        case .countdown, .between:
            GlassIconButton(symbol: "xmark", label: "Cancel", id: "vf.cancel", size: 50, iconSize: 18) {
                store.backend?.cancelPendingAction()
            }
        case .recording:
            let layout = isVertical ? AnyLayout(VStackLayout(spacing: 6)) : AnyLayout(HStackLayout(spacing: 8))
            layout {
                Button {
                    WT.hapticLight()
                    let n = store.liveMarkers.count + 1
                    store.backend?.addVFXMarker(label: "M\(n)")
                    store.showToast("Marker M\(n)")
                } label: {
                    VStack(spacing: 1) {
                        Image(systemName: "flag.fill")
                            .font(.system(size: 14, weight: .semibold))
                        if !store.liveMarkers.isEmpty {
                            Text("\(store.liveMarkers.count)")
                                .font(.system(size: 9.5, weight: .bold).monospacedDigit())
                        }
                    }
                    .foregroundStyle(WT.ink)
                    .frame(width: 44, height: 44)
                    .glassEffect(WT.interactiveGlass, in: .circle)
                    .contentShape(Rectangle())
                }
                .buttonStyle(WitnessPressStyle())
                .accessibilityLabel("Add VFX marker")
                .accessibilityIdentifier("vf.mark")

                if store.setup.elevator.on {
                    GlassIconButton(
                        symbol: store.isRideActive ? "arrow.left.and.right" : "lightbulb.max",
                        label: store.isRideActive ? "Open doors" : "Practical light",
                        id: "vf.ride",
                        size: 44,
                        iconSize: 15,
                        isActive: store.isRideActive,
                        action: onToggleRide
                    )
                }
            }
        case .scanning:
            GlassIconButton(symbol: "xmark", label: "Cancel scan", id: "vf.cancel", size: 50, iconSize: 18) {
                store.backend?.cancelPendingAction()
            }
        default:
            if store.mode == .scan && store.scanSubmode == .object &&
               (store.objectCapture.stage == .capturing || store.objectCapture.stage == .passDone) {
                GlassIconButton(symbol: "xmark", label: "Cancel scan", id: "obj.cancel", size: 50, iconSize: 18) {
                    store.backend?.objectCaptureCancel()
                }
            } else {
                LibraryThumbButton(
                    thumbnail: store.latestThumbnail,
                    count: store.recordings.count,
                    autoSaveProgress: store.autoSaveProgress,
                    hasRecovery: !store.recoveries.isEmpty,
                    action: onOpenLibrary
                )
            }
        }
    }

    private var isHDRIProbeContext: Bool {
        (store.mode == .hdri && store.hdriSubmode == .probe) ||
        (store.mode == .doItAll && store.doItAll.active && store.doItAll.current == .hdri)
    }

    private var isHDRIPhotoContext: Bool {
        store.mode == .hdri ||
        (store.mode == .doItAll && store.doItAll.active &&
         (store.doItAll.current == .hdri || store.doItAll.current == .cleanPlate))
    }

    private var canShowCameraFlip: Bool {
        guard !store.phase.isActivelyRecording,
              !store.phase.isWaiting,
              !store.vfIsAudioCaptureActive,
              !store.vfIsNativeScanActive,
              !store.setup.beside else { return false }
        return store.mode == .take ||
               store.mode == .dual ||
               (store.mode == .doItAll && (!store.doItAll.active || store.doItAll.current == .take))
    }

    @ViewBuilder
    private var trailingSlot: some View {
        if store.mode == .scan && store.scanSubmode == .face && !store.phase.isWaiting {
            let faceSupported = store.gear.supportsFaceTracking || store.isSimulated
            dockTextButton("Neutral", symbol: "face.smiling", id: "vf.neutral_face") {
                WT.hapticLight()
                store.backend?.captureNeutralFace()
            }
            .disabled(!faceSupported)
            .opacity(faceSupported ? 1.0 : 0.45)
        } else if store.phase == .scanning && (store.mode == .doItAll || store.setup.what == .both) {
            dockTextButton("Skip", symbol: "forward.end", id: "vf.skip") {
                store.backend?.skipCurrentStep()
            }
        } else if store.phase.isActivelyRecording || store.phase.isWaiting {
            Color.clear.frame(width: 50, height: 50)
        } else if isHDRIProbeContext && store.hdriProgress.capturedCount >= 1 && !store.hdriProgress.isStitching {
            dockTextButton("Stitch", symbol: "checkmark", id: "vf.stitch", prominent: true) {
                store.backend?.finishHDRIStitch()
            }
        } else if store.mode == .scan && store.scanSubmode == .object && (store.objectCapture.stage == .capturing || store.objectCapture.stage == .passDone) {
            dockTextButton(store.objectCapture.stage == .passDone ? "Done" : "Pass", symbol: store.objectCapture.stage == .passDone ? "checkmark" : "arrow.triangle.2.circlepath", id: "vf.object_next") {
                if store.objectCapture.stage == .passDone {
                    store.backend?.objectCaptureFinish(reconstructOnDevice: true)
                } else {
                    store.backend?.objectCaptureBeginNewPass(flipped: false)
                }
            }
        } else if canShowCameraFlip {
            GlassIconButton(
                symbol: "arrow.triangle.2.circlepath",
                label: store.vfEffectiveIsFront ? "Switch to back camera" : "Switch to front camera",
                id: "vf.flip",
                size: 50,
                iconSize: 19
            ) {
                guard canShowCameraFlip else { return }
                WT.hapticLight()
                withAnimation(WT.motion(WT.spring, reduce: reduceMotion)) {
                    store.backend?.setFrontCamera(!store.vfEffectiveIsFront)
                }
            }
        } else if store.mode == .doItAll && store.doItAll.active && !store.phase.isBusy {
            dockTextButton("Skip", symbol: "forward.end", id: "vf.skip") {
                store.backend?.advanceDoItAll(skip: true)
            }
        } else {
            Color.clear.frame(width: 50, height: 50)
        }
    }

    private func dockTextButton(_ title: String, symbol: String, id: String, prominent: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: symbol)
                    .font(.system(size: 14, weight: .semibold))
                Text(title)
                    .font(.system(size: 10.5, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(prominent ? WT.base : WT.ink)
            .frame(width: 52, height: 52)
            .glassEffect(
                prominent ? .regular.tint(WT.ink).interactive() : WT.interactiveGlass,
                in: .circle
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(WitnessPressStyle())
        .accessibilityLabel(title)
        .accessibilityIdentifier(id)
    }
}

// MARK: - Object Capture & RoomPlan Interactive HUDs

struct ObjectCaptureHUD: View {
    let store: WitnessStore
    private var snap: ObjectCaptureSnapshot { store.objectCapture }

    var body: some View {
        VStack(spacing: 8) {
            if let first = snap.feedback.first, !first.isEmpty {
                Text(first)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(WT.warn)
                    .lineLimit(1)
            }
            if let err = snap.errorMessage, !err.isEmpty {
                Text(err)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(WT.tally)
                    .lineLimit(2)
            }

            HStack(spacing: 10) {
                Text("Pass \(snap.passCount)")
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                    .foregroundStyle(WT.ink)
                Text("·")
                    .foregroundStyle(WT.inkTertiary)
                Text("\(snap.shotsTaken)/\(snap.maxShots) shots")
                    .font(.system(size: 12, weight: .medium).monospacedDigit())
                    .foregroundStyle(WT.inkSecondary)
                Spacer(minLength: 4)
                Text(stageLabel)
                    .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(WT.inkSecondary)
            }

            if snap.stage == .reconstructing {
                ProgressView(value: min(max(snap.reconstructionProgress, 0), 1))
                    .tint(WT.ink)
            }

            HStack(spacing: 6) {
                switch snap.stage {
                case .unsupported:
                    Text("Object Capture requires a LiDAR iPhone.")
                        .font(.system(size: 12.5))
                        .foregroundStyle(WT.inkSecondary)
                case .idle, .ready, .failed, .completed:
                    hudButton("Detect Object", prominent: true, id: "obj.detect") {
                        store.backend?.objectCaptureStartDetecting()
                    }
                case .detecting:
                    hudButton("Reset Box", id: "obj.reset") {
                        store.backend?.objectCaptureResetDetection()
                    }
                    hudButton("Start Capture", prominent: true, id: "obj.start") {
                        store.backend?.objectCaptureStartCapturing()
                    }
                    hudButton("Cancel", id: "obj.cancel") {
                        store.backend?.objectCaptureCancel()
                    }
                case .capturing:
                    hudButton(snap.isAutoCapture ? "Auto: On" : "Auto: Off", id: "obj.auto") {
                        store.backend?.objectCaptureSetAuto(!snap.isAutoCapture)
                    }
                    if !snap.isAutoCapture {
                        hudButton("Shot", prominent: true, id: "obj.shot") {
                            store.backend?.objectCaptureRequestShot()
                        }
                        .disabled(!snap.canCaptureShot)
                    }
                    hudButton("Flip", id: "obj.flip") {
                        store.backend?.objectCaptureBeginNewPass(flipped: true)
                    }
                    hudButton("Finish", prominent: true, id: "obj.finish") {
                        store.backend?.objectCaptureFinish(reconstructOnDevice: true)
                    }
                case .passDone:
                    hudButton("New Pass", id: "obj.new_pass") {
                        store.backend?.objectCaptureBeginNewPass(flipped: false)
                    }
                    hudButton("Flip Object", id: "obj.flip") {
                        store.backend?.objectCaptureBeginNewPass(flipped: true)
                    }
                    hudButton("Photos Only", id: "obj.finish_raw") {
                        store.backend?.objectCaptureFinish(reconstructOnDevice: false)
                    }
                    hudButton("Build USDZ", prominent: true, id: "obj.finish") {
                        store.backend?.objectCaptureFinish(reconstructOnDevice: true)
                    }
                case .reconstructing:
                    hudButton("Cancel", id: "obj.cancel") {
                        store.backend?.objectCaptureCancel()
                    }
                }
            }

            Text("On-device USDZ uses reduced detail. Raw photos are kept for full-detail Mac builds.")
                .font(.system(size: 11))
                .foregroundStyle(WT.inkTertiary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: 400)
        .glassEffect(WT.strongGlass, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .accessibilityIdentifier("obj.hud")
    }

    private var stageLabel: String {
        switch snap.stage {
        case .unsupported: "Unsupported"
        case .idle, .ready: "Ready"
        case .detecting: "Frame box"
        case .capturing: "Capturing"
        case .passDone: "Pass complete"
        case .reconstructing: WT.percentString(snap.reconstructionProgress)
        case .completed: "Saved"
        case .failed: "Failed"
        }
    }

    private func hudButton(_ title: String, prominent: Bool = false, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(prominent ? WT.base : WT.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .padding(.horizontal, 10)
                .frame(minHeight: 34)
                .frame(maxWidth: .infinity)
                .background(prominent ? WT.ink : Color.white.opacity(0.13), in: .capsule)
                .frame(minHeight: WT.hitMin)
                .contentShape(Rectangle())
        }
        .buttonStyle(WitnessPressStyle())
        .accessibilityIdentifier(id)
    }
}

struct RoomPlanHUD: View {
    let store: WitnessStore
    private var snap: RoomPlanSnapshot { store.roomPlan }

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 0) {
                stat("Walls", "\(snap.wallCount)")
                stat("Doors", "\(snap.doorCount)")
                stat("Windows", "\(snap.windowCount)")
                stat("Objects", "\(snap.objectCount)")
                stat("Area", snap.floorAreaM2 > 0 ? String(format: "%.0f m²", snap.floorAreaM2) : "—")
                stat("Height", snap.ceilingHeightM > 0 ? String(format: "%.2f m", snap.ceilingHeightM) : "—")
            }

            if let err = snap.errorMessage, !err.isEmpty {
                Text(err)
                    .font(.system(size: 12))
                    .foregroundStyle(WT.tally)
            }

            HStack(spacing: 8) {
                switch snap.stage {
                case .unsupported:
                    Text("RoomPlan requires a LiDAR iPhone.")
                        .font(.system(size: 12.5))
                        .foregroundStyle(WT.inkSecondary)
                case .idle, .completed, .failed:
                    actionBtn(snap.stage == .completed ? "Scan Again" : "Start RoomPlan", prominent: true, id: "roomplan.start") {
                        store.backend?.roomPlanStart()
                    }
                case .scanning:
                    actionBtn("Cancel", id: "roomplan.cancel") {
                        store.backend?.roomPlanCancel()
                    }
                    actionBtn("Finish", prominent: true, id: "roomplan.finish") {
                        store.backend?.roomPlanFinish()
                    }
                case .processing:
                    HStack(spacing: 8) {
                        ProgressView().tint(WT.ink).controlSize(.small)
                        Text("Building parametric USDZ…")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(WT.inkSecondary)
                        Spacer(minLength: 4)
                        actionBtn("Cancel", id: "roomplan.cancel_processing") {
                            store.backend?.roomPlanCancel()
                        }
                    }
                    .frame(minHeight: 36)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: 400)
        .glassEffect(WT.strongGlass, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .accessibilityIdentifier("roomplan.hud")
    }

    private func stat(_ label: String, _ value: String) -> some View {
        VStack(spacing: 1) {
            Text(value)
                .font(.system(size: 13, weight: .semibold).monospacedDigit())
                .foregroundStyle(WT.ink)
                .lineLimit(1)
            Text(label)
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(WT.inkTertiary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
    }

    private func actionBtn(_ title: String, prominent: Bool = false, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(prominent ? WT.base : WT.ink)
                .frame(maxWidth: .infinity, minHeight: 36)
                .background(prominent ? WT.ink : Color.white.opacity(0.13), in: .capsule)
                .frame(minHeight: WT.hitMin)
                .contentShape(Rectangle())
        }
        .buttonStyle(WitnessPressStyle())
        .accessibilityIdentifier(id)
    }
}