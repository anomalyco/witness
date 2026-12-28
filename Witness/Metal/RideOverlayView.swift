import SwiftUI
import MetalKit
import QuartzCore
import CoreMedia
import UIKit
import simd

// MARK: - Practical Light (Ride) Overlay

@MainActor
struct RideOverlayView: View {
    let store: WitnessStore
    var isEmbedded: Bool = false
    var onDismiss: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.layoutDirection) private var layoutDirection
    @Namespace private var presetNamespace

    @State private var engine: RideEngine
    @State private var brightnessGuard: ScreenBrightnessGuard
    @State private var activePreset: RidePreset
    @State private var brightness: Double
    @State private var edrHeadroom: Double = 1.0
    @State private var elevatorStage: ElevatorStage = .riding
    @State private var controlsVisible: Bool = true
    @State private var isAdjustingBrightness: Bool = false
    @State private var isMounted: Bool = false
    @State private var isBackgrounded: Bool = false
    @State private var isFinishedPaused: Bool = false
    @State private var isReportedActive: Bool = false
    @State private var hasAppliedBrightness: Bool = false
    @State private var didDismiss: Bool = false
    @State private var presetContentWidth: CGFloat = 0
    @State private var autoHideTask: Task<Void, Never>?

    init(
        store: WitnessStore,
        isEmbedded: Bool = false,
        onDismiss: @escaping () -> Void
    ) {
        self.store = store
        self.isEmbedded = isEmbedded
        self.onDismiss = onDismiss
        let elevator = store.setup.elevator
        let initialPreset = RidePreset.from(elevator.preset)
        let initialBrightness = Self.clampedBrightness(elevator.brightness)
        _activePreset = State(initialValue: initialPreset)
        _brightness = State(initialValue: initialBrightness)
        _engine = State(initialValue: RideEngine(preset: initialPreset, brightness: initialBrightness))
        _brightnessGuard = State(initialValue: ScreenBrightnessGuard())
    }

    var body: some View {
        ZStack {
            lightSurface
                .ignoresSafeArea()

            GeometryReader { proxy in
                let extraInsets = fallbackSafeInsets(for: proxy)
                let isLandscape = proxy.size.width > proxy.size.height
                let horizontalPad: CGFloat = 16
                let innerWidth = max(0, proxy.size.width - extraInsets.leading - extraInsets.trailing - horizontalPad * 2)

                VStack(spacing: 0) {
                    if controlsVisible {
                        topBar
                            .transition(topTransition)
                    }

                    Spacer(minLength: 12)
                        .allowsHitTesting(false)

                    if controlsVisible {
                        bottomBar(isLandscape: isLandscape, innerWidth: innerWidth)
                            .transition(bottomTransition)
                    }
                }
                .padding(.top, extraInsets.top + (isLandscape ? 10 : 8))
                .padding(.bottom, extraInsets.bottom + (isLandscape ? 10 : 12))
                .padding(.leading, extraInsets.leading + horizontalPad)
                .padding(.trailing, extraInsets.trailing + horizontalPad)
                .frame(width: proxy.size.width, height: proxy.size.height)
            }
        }
        .environment(\.colorScheme, .dark)
        .tint(WT.ink)
        .onAppear {
            activate()
        }
        .onDisappear {
            teardown()
        }
        .onChange(of: store.rideDoorsOpen) { _, isOpen in
            if isOpen {
                triggerOpenDoors(fromUserTap: false)
            }
        }
        .onChange(of: store.setup.elevator.preset) { _, newRaw in
            guard isMounted, !didDismiss else { return }
            let mapped = RidePreset.from(newRaw)
            guard mapped != activePreset else { return }
            applyPreset(mapped, persist: false, haptic: false)
        }
        .onChange(of: store.setup.elevator.brightness) { _, newValue in
            guard !isAdjustingBrightness else { return }
            let clamped = Self.clampedBrightness(newValue)
            guard abs(clamped - brightness) > 0.001 else { return }
            brightness = clamped
            engine.brightness = clamped
        }
        .onChange(of: store.setup.elevator.seconds) { _, newSeconds in
            engine.updateDuration(newSeconds)
        }
        .onChange(of: reduceMotion) { _, newValue in
            engine.reduceMotion = newValue
        }
        .onChange(of: voiceOverEnabled) { _, enabled in
            if enabled {
                cancelAutoHide()
                if !controlsVisible {
                    withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
                        controlsVisible = true
                    }
                }
            } else if controlsVisible, !isAdjustingBrightness {
                scheduleAutoHide()
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            handleScenePhase(newPhase)
        }
        .modifier(RideFullscreenModifier(enabled: !isEmbedded))
    }

    // MARK: - Light Surface

    private var lightSurface: some View {
        ZStack {
            WT.canvas

            RideMetalView(
                store: store,
                engine: engine,
                brightnessGuard: brightnessGuard,
                isPaused: !isMounted || isBackgrounded || isFinishedPaused,
                isRecording: store.phase == .recording,
                isAdjustingBrightness: isAdjustingBrightness,
                brightness: brightness,
                reduceMotion: reduceMotion,
                onScreenAttached: { screen in
                    if isMounted, !didDismiss, !isBackgrounded, scenePhase == .active, !hasAppliedBrightness {
                        applyMaxBrightness(on: screen)
                    }
                },
                onTelemetry: { headroom, stage, token in
                    guard isMounted, !didDismiss else { return }
                    if abs(edrHeadroom - headroom) >= 0.05 {
                        edrHeadroom = headroom
                    }
                    if token == engine.runToken, activePreset == .elevator, elevatorStage != stage {
                        withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
                            elevatorStage = stage
                        }
                    }
                },
                onElevatorFinished: { token in
                    handleElevatorFinished(token: token)
                }
            )

            Color.clear
                .contentShape(Rectangle())
                .onTapGesture {
                    toggleControls()
                }
                .accessibilityIdentifier("ride.canvas")
                .accessibilityLabel(controlsVisible ? "Hide light controls" : "Show light controls")
                .accessibilityAddTraits(.isButton)
        }
    }

    // MARK: - Floating Chrome

    private var topBar: some View {
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 10) {
                GlassPill(strong: true, horizontalPadding: 14, minHeight: 40) {
                    HStack(spacing: 9) {
                        Text(activePreset.title)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(WT.ink)
                            .lineLimit(1)
                            .accessibilityIdentifier("ride.preset_title")

                        Rectangle()
                            .fill(WT.hairlineStrong)
                            .frame(width: 0.75, height: 12)
                            .accessibilityHidden(true)

                        Text(headroomText)
                            .font(WT.mono(12, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(WT.inkSecondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .accessibilityIdentifier("ride.headroom")
                            .accessibilityLabel("EDR headroom \(headroomText)")
                    }
                }

                Spacer(minLength: 12)

                GlassIconButton(
                    symbol: "xmark",
                    label: "Close",
                    id: "ride.close",
                    size: 44,
                    iconSize: 16,
                    weight: .semibold
                ) {
                    WT.hapticLight()
                    dismissOverlay()
                }
            }
        }
    }

    private func bottomBar(isLandscape: Bool, innerWidth: CGFloat) -> some View {
        let useWideRow = isLandscape && innerWidth >= 560
        let accessoryTransition: AnyTransition = reduceMotion
            ? .opacity
            : .opacity.combined(with: .offset(y: 6))

        return GlassEffectContainer(spacing: 8) {
            VStack(spacing: 10) {
                if reduceMotion && activePreset.isFlickering {
                    reduceMotionNote
                        .transition(.opacity)
                }

                if activePreset == .elevator {
                    elevatorActions
                        .transition(accessoryTransition)
                }

                if useWideRow {
                    let sliderWidth = min(236, max(190, innerWidth * 0.32))
                    let presetMax = max(160, innerWidth - sliderWidth - 10)
                    HStack(spacing: 10) {
                        presetBar(maxWidth: presetMax)
                        brightnessPill
                            .frame(width: sliderWidth)
                    }
                } else {
                    let stackMax = max(120, min(innerWidth, 400))
                    let alignedWidth = presetContentWidth > 0
                        ? min(ceil(presetContentWidth) + 1, stackMax)
                        : stackMax
                    brightnessPill
                        .frame(maxWidth: alignedWidth)
                    presetBar(maxWidth: stackMax)
                }
            }
            .frame(maxWidth: .infinity)
        }
    }

    private var reduceMotionNote: some View {
        GlassPill(strong: true, horizontalPadding: 12, minHeight: 28) {
            Text("Flicker softened for Reduce Motion")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(WT.inkSecondary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        .accessibilityIdentifier("ride.reduce_motion_note")
    }

    private var elevatorActions: some View {
        let canOpen = elevatorStage == .riding
        let highlightRestart = !canOpen

        return HStack(spacing: 10) {
            Button {
                triggerOpenDoors(fromUserTap: true)
            } label: {
                HStack(spacing: 7) {
                    if canOpen {
                        Image(systemName: "arrow.left.and.right")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    Text(canOpen ? "Open Doors" : elevatorStage.statusLabel)
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(canOpen ? WT.base : WT.inkSecondary)
                .padding(.horizontal, 18)
                .frame(minWidth: 132, minHeight: WT.hitMin)
                .modifier(RideActionCapsuleStyle(isPrimary: canOpen, isInteractive: canOpen))
                .contentShape(Capsule())
            }
            .buttonStyle(WitnessPressStyle())
            .disabled(!canOpen)
            .accessibilityIdentifier("ride.open_doors")
            .accessibilityLabel("Open Doors")
            .accessibilityValue(canOpen ? "Ready" : elevatorStage.statusLabel)

            Button {
                restartElevator()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.system(size: 13, weight: .semibold))
                    Text("Restart")
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(highlightRestart ? WT.base : WT.ink)
                .padding(.horizontal, 16)
                .frame(minHeight: WT.hitMin)
                .modifier(RideActionCapsuleStyle(isPrimary: highlightRestart, isInteractive: true))
                .contentShape(Capsule())
            }
            .buttonStyle(WitnessPressStyle())
            .accessibilityIdentifier("ride.restart")
            .accessibilityLabel("Restart elevator")
        }
    }

    private var brightnessPill: some View {
        HStack(spacing: 10) {
            Image(systemName: "sun.max.fill")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(WT.inkSecondary)
                .accessibilityHidden(true)

            Slider(
                value: brightnessBinding,
                in: 0.1...1.0,
                onEditingChanged: { editing in
                    isAdjustingBrightness = editing
                    if editing {
                        cancelAutoHide()
                    } else {
                        persistBrightness(brightness, force: true)
                        scheduleAutoHide()
                    }
                }
            )
            .tint(WT.ink)
            .accessibilityIdentifier("ride.brightness")
            .accessibilityLabel("Brightness")
            .accessibilityValue(WT.percentString(brightness))

            Text(WT.percentString(brightness))
                .font(WT.mono(12, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(WT.ink)
                .lineLimit(1)
                .frame(width: 40, alignment: .trailing)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 14)
        .frame(minHeight: WT.hitMin)
        .glassEffect(WT.strongGlass, in: .capsule)
        .onDisappear {
            finishBrightnessAdjustmentIfNeeded()
        }
    }

    private func presetBar(maxWidth: CGFloat) -> some View {
        let safeMax = max(120, maxWidth)
        let resolvedMax = presetContentWidth > 0
            ? min(ceil(presetContentWidth) + 1, safeMax)
            : safeMax

        return ScrollViewReader { scrollProxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 2) {
                    ForEach(RidePreset.allCases) { preset in
                        presetButton(preset)
                    }
                }
                .padding(.horizontal, 4)
                .onGeometryChange(for: CGFloat.self) { geo in
                    geo.size.width
                } action: { width in
                    if abs(width - presetContentWidth) > 0.5 {
                        presetContentWidth = width
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            .onScrollPhaseChange { oldPhase, newPhase in
                guard oldPhase != newPhase else { return }
                if newPhase == .idle {
                    if controlsVisible && !isAdjustingBrightness {
                        scheduleAutoHide()
                    }
                } else {
                    cancelAutoHide()
                }
            }
            .frame(maxWidth: resolvedMax)
            .frame(height: WT.hitMin)
            .clipShape(Capsule())
            .glassEffect(WT.strongGlass, in: .capsule)
            .onAppear {
                scrollProxy.scrollTo(activePreset, anchor: .center)
            }
            .onChange(of: activePreset) { _, newPreset in
                if reduceMotion {
                    scrollProxy.scrollTo(newPreset, anchor: .center)
                } else {
                    withAnimation(WT.motion(WT.quick, reduce: false)) {
                        scrollProxy.scrollTo(newPreset, anchor: .center)
                    }
                }
            }
        }
    }

    private func presetButton(_ preset: RidePreset) -> some View {
        let isSelected = preset == activePreset
        return Button {
            applyPreset(preset, persist: true, haptic: true)
        } label: {
            ZStack {
                Text(preset.title)
                    .font(.system(size: 13, weight: .semibold))
                    .hidden()
                    .accessibilityHidden(true)

                Text(preset.title)
                    .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? WT.base : WT.ink.opacity(0.86))
            }
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 12)
            .frame(minWidth: WT.hitMin, minHeight: 36)
            .background {
                if isSelected {
                    if reduceMotion {
                        Capsule()
                            .fill(WT.ink)
                            .transition(.opacity)
                    } else {
                        Capsule()
                            .fill(WT.ink)
                            .matchedGeometryEffect(id: "ride.preset.selection", in: presetNamespace)
                    }
                }
            }
            .frame(minHeight: WT.hitMin)
            .contentShape(Capsule())
        }
        .buttonStyle(WitnessPressStyle(pressedScale: 0.96))
        .id(preset)
        .accessibilityIdentifier("ride.preset.\(preset.rawValue)")
        .accessibilityLabel(preset.title)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    // MARK: - Helpers & Transitions

    private var headroomText: String {
        let safe = (edrHeadroom.isFinite && edrHeadroom >= 1.0) ? edrHeadroom : 1.0
        return String(format: "%.1f× EDR", safe)
    }

    private var topTransition: AnyTransition {
        reduceMotion ? .opacity : .opacity.combined(with: .offset(y: -10))
    }

    private var bottomTransition: AnyTransition {
        reduceMotion ? .opacity : .opacity.combined(with: .offset(y: 12))
    }

    private var brightnessBinding: Binding<Double> {
        Binding(
            get: { brightness },
            set: { newValue in
                let clamped = Self.clampedBrightness(newValue)
                guard abs(clamped - brightness) > 0.0005 else { return }
                brightness = clamped
                engine.brightness = clamped
                if !isAdjustingBrightness {
                    persistBrightness(clamped, force: true)
                    scheduleAutoHide()
                }
            }
        )
    }

    private static func clampedBrightness(_ value: Double) -> Double {
        guard value.isFinite else { return 1.0 }
        return min(max(value, 0.1), 1.0)
    }

    private func fallbackSafeInsets(for proxy: GeometryProxy) -> EdgeInsets {
        let current = proxy.safeAreaInsets
        guard current.top == 0,
              current.bottom == 0,
              current.leading == 0,
              current.trailing == 0,
              let window = engine.metalView?.window
                  ?? WT.activeWindowScene?.keyWindow
                  ?? WT.activeWindowScene?.windows.first else {
            return EdgeInsets()
        }
        let matchesWindow = abs(proxy.size.width - window.bounds.width) < 2
            && abs(proxy.size.height - window.bounds.height) < 2
        guard matchesWindow else { return EdgeInsets() }
        let raw = window.safeAreaInsets
        let isRTL = layoutDirection == .rightToLeft
        return EdgeInsets(
            top: raw.top,
            leading: isRTL ? raw.right : raw.left,
            bottom: raw.bottom,
            trailing: isRTL ? raw.left : raw.right
        )
    }

    // MARK: - Lifecycle & Actions

    private func activate() {
        let elevator = store.setup.elevator
        let syncedPreset = RidePreset.from(elevator.preset)
        let syncedBrightness = Self.clampedBrightness(elevator.brightness)

        activePreset = syncedPreset
        brightness = syncedBrightness
        elevatorStage = .riding
        isMounted = true
        didDismiss = false
        isFinishedPaused = false
        isBackgrounded = (scenePhase == .background)

        if store.rideDoorsOpen {
            store.rideDoorsOpen = false
        }

        engine.brightness = syncedBrightness
        engine.reduceMotion = reduceMotion
        engine.setPaused(isBackgrounded)
        engine.start(preset: syncedPreset, duration: elevator.seconds, at: store.hostTimeNow())

        if !isBackgrounded, scenePhase == .active {
            applyMaxBrightness(on: engine.hostScreen)
        }

        store.backend?.setPracticalLightActive(true, preset: syncedPreset.rawValue)
        isReportedActive = true

        if controlsVisible {
            scheduleAutoHide()
        }
    }

    private func teardown() {
        let wasAdjusting = isAdjustingBrightness
        isMounted = false
        isAdjustingBrightness = false
        if wasAdjusting {
            persistBrightness(brightness, force: true)
        }
        cancelAutoHide()
        engine.stop()
        brightnessGuard.restore()
        hasAppliedBrightness = false

        if isReportedActive {
            isReportedActive = false
            store.backend?.setPracticalLightActive(false, preset: activePreset.rawValue)
        }
        if store.rideDoorsOpen {
            store.rideDoorsOpen = false
        }
    }

    private func dismissOverlay() {
        guard !didDismiss else { return }
        didDismiss = true
        teardown()
        onDismiss()
    }

    private func applyMaxBrightness(on explicitScreen: UIScreen?) {
        guard let target = explicitScreen ?? engine.hostScreen ?? WT.activeScreen else { return }
        brightnessGuard.set(1.0, on: target)
        hasAppliedBrightness = true
    }

    private func handleScenePhase(_ phase: ScenePhase) {
        switch phase {
        case .background:
            isBackgrounded = true
            engine.setPaused(true)
            brightnessGuard.restore()
            hasAppliedBrightness = false
            cancelAutoHide()
        case .active:
            let wasBackgrounded = isBackgrounded
            isBackgrounded = false
            guard isMounted, !didDismiss else { return }
            applyMaxBrightness(on: engine.hostScreen)
            if wasBackgrounded, !engine.didFinish {
                engine.setPaused(false)
            }
            if controlsVisible, !isAdjustingBrightness {
                scheduleAutoHide()
            }
        case .inactive:
            brightnessGuard.restore()
            hasAppliedBrightness = false
            cancelAutoHide()
        @unknown default:
            brightnessGuard.restore()
            hasAppliedBrightness = false
            cancelAutoHide()
        }
    }

    private func applyPreset(_ preset: RidePreset, persist: Bool, haptic: Bool) {
        guard isMounted, !didDismiss else { return }
        guard preset != activePreset else {
            scheduleAutoHide()
            return
        }
        if haptic {
            WT.hapticSelect()
        }
        isFinishedPaused = false

        withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
            activePreset = preset
            elevatorStage = .riding
        }

        if persist {
            store.updateSetup { $0.elevator.preset = preset.rawValue }
        }
        if store.rideDoorsOpen {
            store.rideDoorsOpen = false
        }

        engine.start(preset: preset, duration: store.setup.elevator.seconds, at: store.hostTimeNow())

        if !hasAppliedBrightness, !isBackgrounded, scenePhase == .active {
            applyMaxBrightness(on: engine.hostScreen)
        }

        store.backend?.setPracticalLightActive(true, preset: preset.rawValue)
        isReportedActive = true
        scheduleAutoHide()
    }

    private func persistBrightness(_ value: Double, force: Bool) {
        let clamped = Self.clampedBrightness(value)
        let current = store.setup.elevator.brightness
        let threshold = force ? 0.0001 : 0.005
        guard !current.isFinite || abs(current - clamped) >= threshold else { return }
        store.updateSetup { $0.elevator.brightness = clamped }
    }

    private func triggerOpenDoors(fromUserTap: Bool) {
        guard isMounted, !didDismiss, activePreset == .elevator, !engine.didFinish else { return }
        engine.openDoors(at: store.hostTimeNow())
        if elevatorStage == .riding {
            withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
                elevatorStage = .arriving
            }
        }
        if fromUserTap {
            WT.hapticMedium()
            if !store.rideDoorsOpen {
                store.rideDoorsOpen = true
            }
            scheduleAutoHide()
        }
    }

    private func restartElevator() {
        guard isMounted, !didDismiss else { return }
        WT.hapticMedium()
        isFinishedPaused = false

        if store.rideDoorsOpen {
            store.rideDoorsOpen = false
        }
        withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
            elevatorStage = .riding
        }

        engine.start(preset: .elevator, duration: store.setup.elevator.seconds, at: store.hostTimeNow())

        if !hasAppliedBrightness, !isBackgrounded, scenePhase == .active {
            applyMaxBrightness(on: engine.hostScreen)
        }
        if !isReportedActive {
            store.backend?.setPracticalLightActive(true, preset: RidePreset.elevator.rawValue)
            isReportedActive = true
        }
        scheduleAutoHide()
    }

    private func handleElevatorFinished(token: UInt64) {
        guard isMounted,
              !didDismiss,
              activePreset == .elevator,
              engine.runToken == token,
              engine.didFinish else { return }
        isFinishedPaused = true
        elevatorStage = .finished
        dismissOverlay()
    }

    private func finishBrightnessAdjustmentIfNeeded() {
        guard isAdjustingBrightness else { return }
        isAdjustingBrightness = false
        persistBrightness(brightness, force: true)
        if controlsVisible {
            scheduleAutoHide()
        }
    }

    private func toggleControls() {
        let next = !controlsVisible
        withAnimation(WT.motion(WT.spring, reduce: reduceMotion)) {
            controlsVisible = next
        }
        if next {
            scheduleAutoHide()
        } else {
            finishBrightnessAdjustmentIfNeeded()
            cancelAutoHide()
        }
    }

    private func scheduleAutoHide() {
        cancelAutoHide()
        guard isMounted,
              !didDismiss,
              !isBackgrounded,
              !isAdjustingBrightness,
              !voiceOverEnabled else { return }
        autoHideTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .seconds(3.0))
            } catch {
                return
            }
            guard !Task.isCancelled,
                  isMounted,
                  !didDismiss,
                  !isBackgrounded,
                  !isAdjustingBrightness,
                  !voiceOverEnabled,
                  controlsVisible else { return }
            withAnimation(WT.motion(WT.spring, reduce: reduceMotion)) {
                controlsVisible = false
            }
        }
    }

    private func cancelAutoHide() {
        autoHideTask?.cancel()
        autoHideTask = nil
    }
}

// MARK: - Preset & Elevator State

private enum RidePreset: String, CaseIterable, Identifiable, Sendable {
    case elevator
    case tv
    case siren
    case fire
    case warm
    case cool

    var id: String { rawValue }

    var title: String {
        switch self {
        case .elevator: "Elevator"
        case .tv: "TV"
        case .siren: "Siren"
        case .fire: "Fire"
        case .warm: "Warm"
        case .cool: "Cool"
        }
    }

    /// Matches `enum ride_Preset` in `Ride.metal`.
    var shaderIndex: Int {
        switch self {
        case .elevator: 0
        case .tv: 1
        case .siren: 2
        case .fire: 3
        case .warm: 4
        case .cool: 5
        }
    }

    var isFlickering: Bool {
        switch self {
        case .tv, .siren, .fire: true
        case .elevator, .warm, .cool: false
        }
    }

    var isStatic: Bool {
        switch self {
        case .warm, .cool: true
        case .elevator, .tv, .siren, .fire: false
        }
    }

    static func from(_ raw: String) -> RidePreset {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let exact = RidePreset(rawValue: key) {
            return exact
        }
        switch key {
        case "tv_flicker", "tvflicker", "television":
            return .tv
        case "police", "emergency":
            return .siren
        case "fireplace", "flame", "candle":
            return .fire
        case "warm_key", "warmkey", "tungsten", "3200k":
            return .warm
        case "cool_key", "coolkey", "daylight", "5600k":
            return .cool
        default:
            return .elevator
        }
    }
}

private enum ElevatorStage: Equatable, Sendable {
    case riding
    case arriving
    case opening
    case open
    case fading
    case finished

    var statusLabel: String {
        switch self {
        case .riding: "Open Doors"
        case .arriving: "Arriving"
        case .opening: "Opening"
        case .open: "Doors Open"
        case .fading: "Fading Out"
        case .finished: "Finished"
        }
    }
}

private struct RideSample {
    let preset: RidePreset
    let elapsed: Double
    let travel: Double
    let speed: Double
    let doors: Double
    let level: Double
    let over: Bool
    let stage: ElevatorStage
}

/// Matches `struct ride_Uniforms` in `Ride.metal` (32 bytes, 16-byte aligned).
private struct RideUniforms {
    var a: SIMD4<Float>
    var b: SIMD4<Float>
}

// MARK: - Elevator Physics & Playback Clock

@MainActor
private final class RideEngine {
    static let speed: Double = 2.6
    static let floorHeight: Double = 3.6
    static let ramp: Double = 1.6
    private static let defaultDuration: Double = 15.0

    private(set) var preset: RidePreset
    private(set) var isRunning: Bool = false
    private(set) var didFinish: Bool = false
    private(set) var runToken: UInt64 = 0

    var brightness: Double {
        didSet {
            if abs(brightness - oldValue) > 0.0001 {
                needsImmediateStaticFrame = true
                syncViewPause()
            }
        }
    }
    var reduceMotion: Bool = false
    var isRecording: Bool = false
    var isAdjustingBrightness: Bool = false
    private(set) var isAppBackgrounded: Bool = false
    private(set) var needsImmediateStaticFrame: Bool = true
    private(set) var isEDRRamping: Bool = false
    weak var hostScreen: UIScreen?
    weak var metalView: MTKView?

    private var began: Double = 0
    private var leaving: Double?
    private var earlyOpenRequested: Bool = false
    private var isExternallyPaused: Bool = false
    private var lastRenderedHeadroom: Double?
    private var lastHeadroomChangeTime: Double = 0

    init(preset: RidePreset, brightness: Double) {
        self.preset = preset
        self.brightness = brightness
    }

    func start(preset: RidePreset, duration: Double, at t: Double) {
        let now = t.isFinite ? t : CMClockGetTime(CMClockGetHostTimeClock()).seconds
        let safeDuration = duration.isFinite ? max(0, duration) : Self.defaultDuration
        self.preset = preset
        began = now
        leaving = now + safeDuration
        earlyOpenRequested = false
        didFinish = false
        isRunning = true
        needsImmediateStaticFrame = true
        lastRenderedHeadroom = nil
        lastHeadroomChangeTime = now
        isEDRRamping = false
        runToken &+= 1
        syncViewPause()
    }

    func openDoors(at t: Double) {
        guard preset == .elevator, isRunning, !didFinish, t.isFinite else { return }
        earlyOpenRequested = true
        if let scheduled = leaving, t < scheduled {
            leaving = t
        }
    }

    func updateDuration(_ duration: Double) {
        guard preset == .elevator, isRunning, !didFinish, !earlyOpenRequested else { return }
        let safeDuration = duration.isFinite ? max(0, duration) : Self.defaultDuration
        let now = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        guard now.isFinite, let scheduled = leaving, now < scheduled else { return }
        leaving = max(now, began + safeDuration)
    }

    func markFinished() {
        didFinish = true
        syncViewPause()
    }

    func setPaused(_ paused: Bool) {
        let wasPaused = isExternallyPaused
        isExternallyPaused = paused
        if wasPaused && !paused {
            needsImmediateStaticFrame = true
        }
        syncViewPause()
    }

    func setAppBackgrounded(_ backgrounded: Bool) {
        isAppBackgrounded = backgrounded
        if !backgrounded {
            needsImmediateStaticFrame = true
            lastRenderedHeadroom = nil
        }
        syncViewPause()
    }

    func requestImmediateFrame() {
        needsImmediateStaticFrame = true
        syncViewPause()
    }

    func markFrameRendered(headroom: Double = 1.0, potentialHeadroom: Double = 1.0, at t: Double = 0) {
        let changed = lastRenderedHeadroom.map { abs(headroom - $0) > 0.002 } ?? true
        if changed {
            lastHeadroomChangeTime = t
        }
        lastRenderedHeadroom = headroom
        let sinceChange = max(0, t - lastHeadroomChangeTime)
        let belowPotential = potentialHeadroom.isFinite && (potentialHeadroom - headroom) > 0.01
        // Hold 60 FPS while OLED EDR headroom is actively changing or still ramping toward potential,
        // with a bounded settle window so thermal-capped displays still throttle to 2 FPS.
        let nextRamping = changed || sinceChange < 0.75 || (belowPotential && sinceChange < 3.0)
        guard needsImmediateStaticFrame || nextRamping != isEDRRamping else { return }
        needsImmediateStaticFrame = false
        isEDRRamping = nextRamping
        syncViewPause()
    }

    func stop() {
        isRunning = false
        syncViewPause()
    }

    func syncViewPause() {
        guard let view = metalView else { return }
        let targetFPS: Int
        if preset.isStatic && !isRecording && !needsImmediateStaticFrame {
            targetFPS = (isAdjustingBrightness || isEDRRamping) ? 60 : 2
        } else {
            targetFPS = 120
        }
        if view.preferredFramesPerSecond != targetFPS {
            view.preferredFramesPerSecond = targetFPS
        }
        let inBackground = isAppBackgrounded || UIApplication.shared.applicationState == .background
        let shouldPause = !isRunning || didFinish || isExternallyPaused || inBackground || view.device == nil
        if view.isPaused != shouldPause {
            view.isPaused = shouldPause
        }
    }

    func sample(at t: Double) -> RideSample {
        let e = max(0, t - began)
        let clampedBrightness = brightness.isFinite ? min(max(brightness, 0), 1) : 1

        guard preset == .elevator else {
            return RideSample(
                preset: preset,
                elapsed: e,
                travel: 0,
                speed: 0,
                doors: 0,
                level: clampedBrightness,
                over: false,
                stage: .riding
            )
        }

        let v = Self.speed
        let r = Self.ramp
        let stop = max(r, (leaving ?? t) - began)

        let travel: Double
        let currentSpeed: Double
        if e < r {
            travel = v * e * e / (2 * r)
            currentSpeed = v * e / r
        } else if e < stop {
            travel = v * (e - r / 2)
            currentSpeed = v
        } else {
            let d = min(e - stop, r)
            travel = v * (stop - r / 2) + v * d - v * d * d / (2 * r)
            currentSpeed = v * (1 - d / r)
        }

        let o = e - stop - r - 0.7
        var doors = 0.0
        var envelope = 1.0
        var over = false
        if o > 0 {
            let x = min(1, o / 2.2)
            doors = x * x * (3 - 2 * x)
        }
        if o > 7 {
            envelope = max(0, 1 - (o - 7) / 2)
            over = o > 9
        }

        let stage: ElevatorStage
        if over {
            stage = .finished
        } else if o > 7 {
            stage = .fading
        } else if doors >= 0.999 {
            stage = .open
        } else if o > 0 {
            stage = .opening
        } else if earlyOpenRequested || e >= stop {
            stage = .arriving
        } else {
            stage = .riding
        }

        let level = min(max(envelope * clampedBrightness, 0), 1)
        return RideSample(
            preset: .elevator,
            elapsed: e,
            travel: travel,
            speed: currentSpeed,
            doors: doors,
            level: level,
            over: over,
            stage: stage
        )
    }
}

// MARK: - 120 Hz EDR Metal View

private final class RideMTKView: MTKView {
    var onScreenChange: ((UIScreen) -> Void)?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if let screen = window?.windowScene?.screen {
            onScreenChange?(screen)
        }
    }
}

private struct RideMetalView: UIViewRepresentable {
    let store: WitnessStore
    let engine: RideEngine
    let brightnessGuard: ScreenBrightnessGuard
    let isPaused: Bool
    let isRecording: Bool
    let isAdjustingBrightness: Bool
    let brightness: Double
    let reduceMotion: Bool
    let onScreenAttached: (UIScreen) -> Void
    let onTelemetry: (Double, ElevatorStage, UInt64) -> Void
    let onElevatorFinished: (UInt64) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            store: store,
            engine: engine,
            brightnessGuard: brightnessGuard,
            onScreenAttached: onScreenAttached,
            onTelemetry: onTelemetry,
            onElevatorFinished: onElevatorFinished
        )
    }

    func makeUIView(context: Context) -> RideMTKView {
        let device = MTLCreateSystemDefaultDevice()
        let view = RideMTKView(frame: .zero, device: device)
        view.colorPixelFormat = .rgba16Float
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        view.preferredFramesPerSecond = 120
        view.framebufferOnly = true
        view.enableSetNeedsDisplay = false
        view.autoResizeDrawable = true
        view.isOpaque = true
        view.backgroundColor = .black
        view.isUserInteractionEnabled = false

        if let metalLayer = view.layer as? CAMetalLayer {
            metalLayer.wantsExtendedDynamicRangeContent = true
            metalLayer.colorspace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
            metalLayer.pixelFormat = .rgba16Float
            metalLayer.framebufferOnly = true
            metalLayer.isOpaque = true
        }

        let coordinator = context.coordinator
        view.onScreenChange = { [weak coordinator] screen in
            coordinator?.handleScreenAttached(screen)
        }
        view.delegate = coordinator
        engine.metalView = view
        engine.isRecording = isRecording
        engine.isAdjustingBrightness = isAdjustingBrightness
        engine.brightness = brightness
        engine.reduceMotion = reduceMotion
        coordinator.attach(view: view)
        engine.setPaused(isPaused)
        return view
    }

    func updateUIView(_ view: RideMTKView, context: Context) {
        let coordinator = context.coordinator
        coordinator.store = store
        coordinator.onScreenAttached = onScreenAttached
        coordinator.onTelemetry = onTelemetry
        coordinator.onElevatorFinished = onElevatorFinished

        engine.metalView = view
        engine.isRecording = isRecording
        engine.isAdjustingBrightness = isAdjustingBrightness
        engine.brightness = brightness
        engine.reduceMotion = reduceMotion
        engine.setPaused(isPaused)
    }

    static func dismantleUIView(_ uiView: RideMTKView, coordinator: Coordinator) {
        coordinator.dismantle(view: uiView)
    }

    @MainActor
    final class Coordinator: NSObject, MTKViewDelegate {
        weak var store: WitnessStore?
        private let engine: RideEngine
        private let brightnessGuard: ScreenBrightnessGuard
        var onScreenAttached: ((UIScreen) -> Void)?
        var onTelemetry: ((Double, ElevatorStage, UInt64) -> Void)?
        var onElevatorFinished: ((UInt64) -> Void)?

        private var commandQueue: (any MTLCommandQueue)?
        private var pipelineState: (any MTLRenderPipelineState)?
        private var pipelineFailed: Bool = false

        private var lastHeadroomReportTime: Double = -.infinity
        private var lastReportedHeadroom: Double = 1.0
        private var lastReportedStage: ElevatorStage = .riding
        nonisolated(unsafe) private var lifecycleObservers: [NSObjectProtocol] = []

        init(
            store: WitnessStore,
            engine: RideEngine,
            brightnessGuard: ScreenBrightnessGuard,
            onScreenAttached: @escaping (UIScreen) -> Void,
            onTelemetry: @escaping (Double, ElevatorStage, UInt64) -> Void,
            onElevatorFinished: @escaping (UInt64) -> Void
        ) {
            self.store = store
            self.engine = engine
            self.brightnessGuard = brightnessGuard
            self.onScreenAttached = onScreenAttached
            self.onTelemetry = onTelemetry
            self.onElevatorFinished = onElevatorFinished
        }

        deinit {
            let nc = NotificationCenter.default
            for token in lifecycleObservers {
                nc.removeObserver(token)
            }
        }

        func attach(view: RideMTKView) {
            removeLifecycleObservers()
            engine.setAppBackgrounded(UIApplication.shared.applicationState == .background)
            let nc = NotificationCenter.default
            let bg = nc.addObserver(
                forName: UIApplication.didEnterBackgroundNotification,
                object: nil,
                queue: .main
            ) { [weak self, weak view] _ in
                MainActor.assumeIsolated {
                    view?.isPaused = true
                    self?.engine.setAppBackgrounded(true)
                    self?.brightnessGuard.restore()
                }
            }
            let fg = nc.addObserver(
                forName: UIApplication.willEnterForegroundNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.engine.setAppBackgrounded(false)
                }
            }
            let active = nc.addObserver(
                forName: UIApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.engine.setAppBackgrounded(false)
                }
            }
            lifecycleObservers = [bg, fg, active]
        }

        private func removeLifecycleObservers() {
            guard !lifecycleObservers.isEmpty else { return }
            let nc = NotificationCenter.default
            for token in lifecycleObservers {
                nc.removeObserver(token)
            }
            lifecycleObservers.removeAll()
        }

        func handleScreenAttached(_ screen: UIScreen) {
            engine.hostScreen = screen
            onScreenAttached?(screen)
        }

        func dismantle(view: RideMTKView) {
            removeLifecycleObservers()
            view.onScreenChange = nil
            view.delegate = nil
            view.isPaused = true
            onScreenAttached = nil
            onTelemetry = nil
            onElevatorFinished = nil
            if engine.metalView === view {
                engine.metalView = nil
            }
            brightnessGuard.restore()
        }

        nonisolated func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
            guard size.width > 0, size.height > 0 else { return }
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self.engine.requestImmediateFrame()
                }
            } else {
                Task { @MainActor [weak self] in
                    self?.engine.requestImmediateFrame()
                }
            }
        }

        nonisolated func draw(in view: MTKView) {
            MainActor.assumeIsolated {
                self.render(in: view)
            }
        }

        private func ensurePipeline(device: any MTLDevice, pixelFormat: MTLPixelFormat) -> Bool {
            if pipelineState != nil, commandQueue != nil {
                return true
            }
            guard !pipelineFailed else { return false }

            guard let library = device.makeDefaultLibrary(),
                  let vertexFunction = library.makeFunction(name: "ride_vertex"),
                  let fragmentFunction = library.makeFunction(name: "ride_fragment"),
                  let queue = device.makeCommandQueue() else {
                pipelineFailed = true
                return false
            }

            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.label = "Witness.Ride"
            descriptor.vertexFunction = vertexFunction
            descriptor.fragmentFunction = fragmentFunction
            descriptor.colorAttachments[0].pixelFormat = pixelFormat
            descriptor.colorAttachments[0].isBlendingEnabled = false

            do {
                pipelineState = try device.makeRenderPipelineState(descriptor: descriptor)
                queue.label = "Witness.Ride.Queue"
                commandQueue = queue
                return true
            } catch {
                pipelineFailed = true
                return false
            }
        }

        private func render(in view: MTKView) {
            guard !engine.isAppBackgrounded,
                  UIApplication.shared.applicationState != .background else {
                view.isPaused = true
                return
            }
            guard engine.isRunning, !engine.didFinish, let device = view.device else { return }
            let drawableSize = view.drawableSize
            guard drawableSize.width > 0, drawableSize.height > 0 else { return }
            guard ensurePipeline(device: device, pixelFormat: view.colorPixelFormat),
                  let pipelineState,
                  let commandQueue else {
                view.isPaused = true
                return
            }

            let t = CMClockGetTime(CMClockGetHostTimeClock()).seconds
            guard t.isFinite else { return }

            let token = engine.runToken
            let sample = engine.sample(at: t)
            guard sample.travel.isFinite,
                  sample.speed.isFinite,
                  sample.doors.isFinite,
                  sample.level.isFinite else { return }

            let screen = view.window?.windowScene?.screen ?? WT.activeScreen
            if let screen {
                engine.hostScreen = screen
            }
            let rawHeadroom = Double(screen?.currentEDRHeadroom ?? 1.0)
            let headroom = (rawHeadroom.isFinite && rawHeadroom >= 1.0) ? min(rawHeadroom, 64.0) : 1.0
            let rawPotential = Double(screen?.potentialEDRHeadroom ?? CGFloat(headroom))
            let potentialHeadroom = (rawPotential.isFinite && rawPotential >= 1.0) ? min(rawPotential, 64.0) : headroom

            let floorPhase: Float
            if sample.preset == .elevator {
                let rem = (sample.travel / RideEngine.floorHeight).truncatingRemainder(dividingBy: 1.0)
                if rem.isFinite {
                    floorPhase = Float(rem < 0 ? rem + 1.0 : rem)
                } else {
                    floorPhase = 0
                }
            } else {
                floorPhase = 0
            }

            let rawAspect = drawableSize.width / drawableSize.height
            let aspect = (rawAspect.isFinite && rawAspect > 0.01)
                ? Float(min(max(rawAspect, 0.2), 5.0))
                : 0.46

            let clampedElapsed = Float(min(max(sample.elapsed, 0), 864_000))
            let clampedDoors = Float(min(max(sample.doors, 0), 1))
            let clampedLevel = Float(min(max(sample.level, 0), 1))

            guard !engine.isAppBackgrounded,
                  UIApplication.shared.applicationState != .background,
                  let pass = view.currentRenderPassDescriptor,
                  let drawable = view.currentDrawable,
                  let commandBuffer = commandQueue.makeCommandBuffer() else { return }

            pass.colorAttachments[0].loadAction = .dontCare
            pass.colorAttachments[0].storeAction = .store

            guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }

            var uniforms = RideUniforms(
                a: SIMD4<Float>(floorPhase, clampedDoors, clampedLevel, Float(headroom)),
                b: SIMD4<Float>(
                    clampedElapsed,
                    Float(sample.preset.shaderIndex),
                    engine.reduceMotion ? 1.0 : 0.0,
                    aspect
                )
            )

            encoder.setRenderPipelineState(pipelineState)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<RideUniforms>.stride, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            encoder.endEncoding()

            guard !engine.isAppBackgrounded,
                  UIApplication.shared.applicationState != .background else {
                view.isPaused = true
                return
            }

            let shouldLogRide = (store?.backend != nil) && (store?.phase == .recording)
            let recordedBundleName = store?.activeBundleName
            let travelM = sample.travel
            let speedMps = sample.speed
            let doorsVal = sample.doors
            let levelVal = sample.level
            let headroomVal = headroom

            let committed = AppForegroundGate.withForegroundCommit { () -> Bool in
                if shouldLogRide, let store {
                    let logSample: @Sendable (Double) -> Void = { [weak store] tHost in
                        guard tHost.isFinite,
                              travelM.isFinite,
                              speedMps.isFinite,
                              doorsVal.isFinite,
                              levelVal.isFinite,
                              headroomVal.isFinite else { return }
                        Task { @MainActor [weak store] in
                            guard let store, store.activeBundleName == recordedBundleName else { return }
                            switch store.phase {
                            case .recording, .saving:
                                break
                            default:
                                return
                            }
                            store.backend?.logRideFrame(
                                tHost: tHost,
                                travelM: travelM,
                                speedMps: speedMps,
                                doors: doorsVal,
                                level: levelVal,
                                headroom: headroomVal
                            )
                        }
                    }
                    #if targetEnvironment(simulator)
                    // MTLDrawable.addPresentedHandler is omitted from the iOS Simulator SDK.
                    commandBuffer.addCompletedHandler { cb in
                        guard cb.status == .completed else { return }
                        logSample(CMClockGetTime(CMClockGetHostTimeClock()).seconds)
                    }
                    #else
                    drawable.addPresentedHandler { presented in
                        let rawPresented = presented.presentedTime
                        // `presentedTime` is 0.0 when a drawable is dropped without being displayed.
                        guard rawPresented.isFinite, rawPresented > 0 else { return }
                        logSample(rawPresented)
                    }
                    #endif
                }
                commandBuffer.present(drawable)
                commandBuffer.commit()
                return true
            } ?? false

            guard committed else {
                if engine.isAppBackgrounded || UIApplication.shared.applicationState == .background {
                    view.isPaused = true
                }
                return
            }
            engine.markFrameRendered(headroom: headroom, potentialHeadroom: potentialHeadroom, at: t)

            reportTelemetryIfNeeded(at: t, headroom: headroom, stage: sample.stage, token: token)

            if sample.over && sample.preset == .elevator {
                engine.markFinished()
                view.isPaused = true
                Task { @MainActor [weak self] in
                    self?.onElevatorFinished?(token)
                }
            }
        }

        private func reportTelemetryIfNeeded(
            at t: Double,
            headroom: Double,
            stage: ElevatorStage,
            token: UInt64
        ) {
            let canReportHeadroom = (t - lastHeadroomReportTime) >= 0.5
            let roundedHeadroom = (headroom * 10.0).rounded() / 10.0
            let headroomChanged = canReportHeadroom && abs(roundedHeadroom - lastReportedHeadroom) >= 0.05
            let stageChanged = stage != lastReportedStage

            if canReportHeadroom {
                lastHeadroomReportTime = t
            }
            guard headroomChanged || stageChanged else { return }

            if headroomChanged {
                lastReportedHeadroom = roundedHeadroom
            }
            lastReportedStage = stage

            let reportedHeadroom = lastReportedHeadroom
            Task { @MainActor [weak self] in
                self?.onTelemetry?(reportedHeadroom, stage, token)
            }
        }
    }
}

// MARK: - View Modifiers

private struct RideActionCapsuleStyle: ViewModifier {
    let isPrimary: Bool
    let isInteractive: Bool

    func body(content: Content) -> some View {
        if isPrimary {
            content
                .background(WT.ink, in: .capsule)
                .overlay {
                    Capsule()
                        .strokeBorder(Color.black.opacity(0.26), lineWidth: WT.hairlineWidth)
                }
        } else {
            content
                .glassEffect(isInteractive ? WT.strongGlass.interactive() : WT.strongGlass, in: .capsule)
        }
    }
}

private struct RideFullscreenModifier: ViewModifier {
    let enabled: Bool

    func body(content: Content) -> some View {
        if enabled {
            content
                .statusBarHidden(true)
                .persistentSystemOverlays(.hidden)
        } else {
            content
        }
    }
}
