import SwiftUI
import RealityKit
import RoomPlan

/// The primary 1-tap Witness v2 viewfinder (portrait, landscapeLeft, and landscapeRight).
/// Calm, immediate framing on the surface; full cinema/VFX precision one tap away.
struct MainViewfinderView: View {
    let store: WitnessStore
    let router: WitnessRouter

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var liveFrameAspect: CGFloat?
    @State private var hasPrimaryLiveFrame: Bool = false
    @State private var showTransitionSpinner: Bool = false
    @State private var showFrameStallRetry: Bool = false
    @State private var transitionRetryNonce: Int = 0
    @State private var pipCorner: PiPCorner = .topTrailing
    @GestureState private var pipDragOffset: CGSize = .zero
    @State private var isPhonePiPSwapped: Bool = false
    @State private var ridePresentedViaCover: Bool = false

    private enum PiPCorner: CaseIterable {
        case topLeading, topTrailing, bottomLeading, bottomTrailing
    }

    // MARK: - Derived Mode Flags

    private struct CameraStageSpec {
        let frame: CGRect
        let fill: Bool
        let cornerRadius: CGFloat
        let isShrunk: Bool
        let allowFocus: Bool
        let chromeInsets: EdgeInsets?
    }

    private static let portraitDockHeight: CGFloat = 94 // 74 pt RecordButton + crisp vertical breathing room (never overlaps preview!)
    private static let portraitStageBottomGap: CGFloat = 12

    private var isDoItAllScan: Bool {
        store.mode == .doItAll && store.doItAll.active && store.doItAll.current == .scan
    }

    private var isDoItAllRoomTone: Bool {
        store.mode == .doItAll && store.doItAll.active && store.doItAll.current == .roomTone
    }

    private var isAudioStage: Bool {
        store.mode == .audio || isDoItAllRoomTone
    }

    private var isFullBleedMode: Bool {
        if store.survey.active { return true }
        guard !isAudioStage else { return false }
        if store.setup.beside { return true }
        if store.mode == .scan || store.mode == .hdri { return true }
        if store.mode == .doItAll, store.doItAll.active,
           store.doItAll.current == .scan || store.doItAll.current == .hdri {
            return true
        }
        return false
    }

    private var isAudioCaptureActive: Bool {
        if store.roomTone.phase == .countdown || store.roomTone.phase == .recording { return true }
        if store.isRecordingWildTrack { return true }
        switch store.irSnapshot.phase {
        case .armed, .capturing, .analyzing: return true
        case .idle, .done, .failed: return false
        }
    }

    private var isRecordingOrBusy: Bool {
        if isAudioCaptureActive { return true }
        if store.vfIsNativeScanActive { return true }
        if store.phase.isActivelyRecording || store.phase.isWaiting { return true }
        if case .countdown = store.phase { return true }
        return false
    }

    private var isPhonePiPFeedSwapped: Bool {
        isPhonePiPSwapped && showPiP && !store.setup.beside
    }

    private var shouldHideExtraChrome: Bool {
        store.cameraControlFullscreen || store.phase.isActivelyRecording
    }

    private var showsCinemaOverlays: Bool {
        !isAudioStage && !ViewfinderRenderConfig.suppressesCinemaOverlays(store: store)
    }

    private var showsFalseColorLegend: Bool {
        showsCinemaOverlays && store.setup.screen.falseColor
    }

    private var isPreviewPaused: Bool {
        if store.isRideActive { return true }
        if let sheet = router.activeSheet, sheet.pausesCamera { return true }
        if router.activeCover != nil { return true }
        return router.showOnboarding
    }

    private var isOverlayPaused: Bool {
        store.isRideActive || router.activeSheet != nil || router.activeCover != nil || scenePhase != .active
    }

    private var showPiP: Bool {
        guard !isAudioStage, !store.survey.active else { return false }
        guard store.mode == .dual || store.mode == .take ||
              (store.mode == .doItAll && (!store.doItAll.active || store.doItAll.current == .take)) else { return false }
        guard store.setup.screen.pip else { return false }
        guard store.hasSecondaryFeed || store.isSimulated else { return false }
        if store.mode == .dual { return true }
        if store.hasSecondaryFeed { return true }
        if store.vfEffectiveIsFront && store.setup.room.on { return true }
        if store.setup.beside && store.setup.face.on { return true }
        return false
    }

    private var showLensSwitcher: Bool {
        guard !isAudioStage, !store.survey.active, !isRecordingOrBusy, !store.cameraControlFullscreen else { return false }
        guard !store.vfEffectiveIsFront, !store.setup.beside else { return false }
        guard store.mode == .take || store.mode == .dual ||
              (store.mode == .doItAll && (!store.doItAll.active || store.doItAll.current == .take)) else { return false }
        return true
    }

    private var showPrompterOverlay: Bool {
        guard store.setup.script.on, !isAudioStage, !store.survey.active else { return false }
        guard store.mode == .take || store.mode == .dual ||
              (store.mode == .doItAll && (!store.doItAll.active || store.doItAll.current == .take)) else { return false }
        return store.vfEffectiveIsFront || store.setup.beside || !store.prompter.script.isEmpty
    }

    /// Clears the top bar (including non-full-bleed `chromeTopPad`) plus any active submode/stepper rows
    /// so the tap-to-dismiss `TimedToastView` never overlaps or swallows taps on top chrome.
    private func toastTopOffset(isLandscape: Bool) -> CGFloat {
        let topPad: CGFloat
        if isAudioStage {
            topPad = isLandscape ? 4 : 2
        } else if isFullBleedMode {
            topPad = isLandscape ? 10 : 8
        } else {
            topPad = isLandscape ? 38 : 34
        }
        var offset = topPad + 44 + 10 // top bar height + breathing room
        if !shouldHideExtraChrome && (store.mode == .scan || store.mode == .hdri || store.mode == .audio) {
            offset += 44
        }
        if store.mode == .doItAll && !store.cameraControlFullscreen {
            offset += 52
        }
        if store.appendTarget != nil && !store.phase.isActivelyRecording {
            offset += 34
        }
        return offset
    }

    private func effectiveAspect(isLandscape: Bool) -> CGFloat {
        if let live = liveFrameAspect, !store.isSimulated, live > 0.1, live < 10 {
            return live
        }
        return ViewfinderGeometry.displayAspect(
            rawAspect: store.activePreviewAspect,
            isLandscape: isLandscape,
            camera: store.vfActiveCamera
        )
    }

    // MARK: - Body

    var body: some View {
        GeometryReader { geo in
            let fullSize = geo.size
            let safe = geo.safeAreaInsets
            let isLandscape = fullSize.width > fullSize.height
            let shutterOnLeft = isLandscape && router.interfaceOrientation == .landscapeLeft
            let portraitDrawerOpen = !isLandscape && router.isProDrawerOpen
            let landscapeDrawerOpen = isLandscape && router.isProDrawerOpen

            ZStack(alignment: .topLeading) {
                WT.canvas.ignoresSafeArea()

                // Single persistent cameraStage so drawer toggles, mode changes, and rotation
                // reposition/resize MetalViewfinderView instead of destroying and recreating it.
                // Hosted in an overlay on Color.clear so a full-bleed screenSize frame never
                // expands the ZStack beyond the safe-area-inset `fullSize`.
                if !isAudioStage || store.survey.active {
                    let spec = cameraStageSpec(
                        size: fullSize,
                        safe: safe,
                        isLandscape: isLandscape,
                        shutterOnLeft: shutterOnLeft,
                        drawerOpen: router.isProDrawerOpen
                    )
                    Color.clear
                        .overlay(alignment: .topLeading) {
                            cameraStage(
                                containerSize: spec.frame.size,
                                isLandscape: isLandscape,
                                fill: spec.fill,
                                cornerRadius: spec.cornerRadius,
                                isShrunk: spec.isShrunk,
                                allowFocus: spec.allowFocus,
                                chromeInsets: spec.chromeInsets
                            )
                            .frame(width: spec.frame.width, height: spec.frame.height)
                            .padding(.leading, max(0, spec.frame.minX))
                            .padding(.top, max(0, spec.frame.minY))
                        }
                        .ignoresSafeArea()

                    if spec.fill {
                        Color.clear
                            .overlay {
                                VStack(spacing: 0) {
                                    LinearGradient(
                                        colors: [Color.black.opacity(0.28), .clear],
                                        startPoint: .top,
                                        endPoint: .bottom
                                    )
                                    .frame(height: safe.top + 12)
                                    Spacer(minLength: 0)
                                    LinearGradient(
                                        colors: [.clear, Color.black.opacity(0.32)],
                                        startPoint: .top,
                                        endPoint: .bottom
                                    )
                                    .frame(height: safe.bottom + 80)
                                }
                            }
                            .ignoresSafeArea()
                            .allowsHitTesting(false)
                    }
                }

                if isLandscape {
                    landscapeLayout(
                        size: fullSize,
                        safe: safe,
                        shutterOnLeft: shutterOnLeft,
                        drawerOpen: landscapeDrawerOpen
                    )
                    .frame(width: fullSize.width, height: fullSize.height)
                } else {
                    portraitLayout(
                        size: fullSize,
                        safe: safe,
                        drawerOpen: portraitDrawerOpen
                    )
                    .frame(width: fullSize.width, height: fullSize.height)
                }

                // Embedded practical light during recording (when triggered without closing viewfinder).
                // `ridePresentedViaCover` prevents mounting a duplicate overlay on the frame a `.ride`
                // cover is externally dismissed before its `onDisappear` teardown runs.
                if store.isRideActive && router.activeCover != .ride && !ridePresentedViaCover {
                    RideOverlayView(store: store, isEmbedded: true) {
                        store.backend?.setPracticalLightActive(false, preset: store.setup.elevator.preset)
                    }
                    .frame(width: fullSize.width, height: fullSize.height)
                    .transition(.opacity)
                }

                // Timed status toast (strictly clear of top bar & submode/stepper rows; RootView renders toasts over sheets/covers)
                if let toast = store.statusToast, !toast.isEmpty,
                   router.activeSheet == nil, router.activeCover == nil, !(router.isProDrawerOpen && !router.isLandscape) {
                    VStack {
                        TimedToastView(message: toast) {
                            withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
                                if store.statusToast == toast { store.statusToast = nil }
                            }
                        }
                        .padding(.top, toastTopOffset(isLandscape: isLandscape))
                        .padding(.horizontal, 20)
                        Spacer()
                    }
                    .frame(width: fullSize.width, height: fullSize.height)
                    .transition(.opacity)
                    .zIndex(30)
                }
            }
            .frame(width: fullSize.width, height: fullSize.height)
            .onAppear {
                router.isLandscape = isLandscape
                ridePresentedViaCover = (router.activeCover == .ride)
            }
            .onChange(of: isLandscape) { _, next in
                router.isLandscape = next
            }
            .onChange(of: router.activeCover) { old, next in
                if next == .ride {
                    ridePresentedViaCover = true
                } else if old == .ride {
                    if store.isRideActive {
                        if let backend = store.backend {
                            backend.setPracticalLightActive(false, preset: store.setup.elevator.preset)
                        } else {
                            store.isRideActive = false
                        }
                    }
                    ridePresentedViaCover = false
                }
            }
            .onChange(of: store.isRideActive) { _, active in
                if !active && router.activeCover != .ride {
                    ridePresentedViaCover = false
                }
            }
            .onChange(of: store.mode) { _, _ in
                isPhonePiPSwapped = false
            }
            .onChange(of: store.setup.beside) { _, _ in
                isPhonePiPSwapped = false
            }
            .onChange(of: showPiP) { _, visible in
                if !visible { isPhonePiPSwapped = false }
            }
            .animation(WT.motion(WT.medium, reduce: reduceMotion), value: portraitDrawerOpen)
            .animation(WT.motion(WT.medium, reduce: reduceMotion), value: landscapeDrawerOpen)
            .animation(WT.motion(WT.spring, reduce: reduceMotion), value: store.mode)
            .animation(WT.motion(WT.quick, reduce: reduceMotion), value: shouldHideExtraChrome)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("vf.root")
    }

    // MARK: - Shared Stage Geometry

    private func portraitDrawerAvailableHeight(size: CGSize, safe: EdgeInsets) -> CGFloat {
        let screenH = size.height + safe.top + safe.bottom
        let topBarBottom = safe.top + 2 + WT.hitMin
        // iOS 26/27 portrait `.medium` sheet top sits around ~47% of physical screen height.
        return max(180, screenH * 0.465 - topBarBottom)
    }

    private func portraitDrawerUpperHeight(size: CGSize, safe: EdgeInsets) -> CGFloat {
        max(180, portraitDrawerAvailableHeight(size: size, safe: safe) * 0.90)
    }

    private func fittedPreviewInsets(stageSize: CGSize, innerSize: CGSize, isLandscape: Bool) -> (x: CGFloat, y: CGFloat) {
        let fitted = ViewfinderGeometry.fittedRect(
            in: innerSize,
            aspect: effectiveAspect(isLandscape: isLandscape),
            fill: false
        )
        return (
            x: max(0, (stageSize.width - fitted.width) * 0.5),
            y: max(0, (stageSize.height - fitted.height) * 0.5)
        )
    }

    private func landscapeMetrics(size: CGSize, drawerOpen: Bool) -> (inspectorW: CGFloat, shutterW: CGFloat, gap: CGFloat, stageW: CGFloat, stageH: CGFloat) {
        let inspectorW: CGFloat = drawerOpen ? min(WT.sideInspectorWidth, max(310, size.width * 0.44)) : 0
        let shutterW: CGFloat = (drawerOpen || store.cameraControlFullscreen) ? 0 : 102
        let gap: CGFloat = shutterW > 0 ? 10 : 0
        let stageW = max(180, size.width - inspectorW - shutterW - gap)
        return (inspectorW, shutterW, gap, stageW, size.height)
    }

    private func cameraStageSpec(
        size: CGSize,
        safe: EdgeInsets,
        isLandscape: Bool,
        shutterOnLeft: Bool,
        drawerOpen: Bool
    ) -> CameraStageSpec {
        let screenSize = CGSize(
            width: size.width + safe.leading + safe.trailing,
            height: size.height + safe.top + safe.bottom
        )
        let fullBleed = store.survey.active || (isFullBleedMode && !drawerOpen)
        let canFocus = !store.survey.active && store.mode != .scan && !isDoItAllScan

        if isLandscape {
            let m = landscapeMetrics(size: size, drawerOpen: drawerOpen)
            if fullBleed {
                return CameraStageSpec(
                    frame: CGRect(origin: .zero, size: screenSize),
                    fill: true,
                    cornerRadius: 0,
                    isShrunk: false,
                    allowFocus: canFocus,
                    chromeInsets: EdgeInsets(
                        top: safe.top + 92,
                        leading: safe.leading + (shutterOnLeft ? m.shutterW + m.gap : 14),
                        bottom: safe.bottom + (shouldHideExtraChrome ? 18 : 64),
                        trailing: safe.trailing + (shutterOnLeft ? 14 : m.shutterW + m.gap)
                    )
                )
            }
            let innerW = max(120, m.stageW - 12)
            let innerH = max(120, m.stageH - 12)
            let slotX = safe.leading + (shutterOnLeft && m.shutterW > 0 ? m.shutterW + m.gap : 0)
            return CameraStageSpec(
                frame: CGRect(
                    x: slotX + (m.stageW - innerW) * 0.5,
                    y: safe.top + (m.stageH - innerH) * 0.5,
                    width: innerW,
                    height: innerH
                ),
                fill: false,
                cornerRadius: 18,
                isShrunk: drawerOpen,
                allowFocus: canFocus,
                chromeInsets: nil
            )
        } else {
            let dockHeight = Self.portraitDockHeight
            let stageBottomGap = Self.portraitStageBottomGap
            if fullBleed {
                return CameraStageSpec(
                    frame: CGRect(origin: .zero, size: screenSize),
                    fill: true,
                    cornerRadius: 0,
                    isShrunk: false,
                    allowFocus: canFocus,
                    chromeInsets: EdgeInsets(
                        top: safe.top + 104,
                        leading: safe.leading + 14,
                        bottom: safe.bottom + dockHeight + stageBottomGap + (shouldHideExtraChrome ? 18 : 66),
                        trailing: safe.trailing + 14
                    )
                )
            }
            if drawerOpen {
                let stageW = max(120, size.width - 24)
                let availableH = portraitDrawerAvailableHeight(size: size, safe: safe)
                let stageH = portraitDrawerUpperHeight(size: size, safe: safe)
                let topGap = max(6, (availableH - stageH) * 0.4)
                return CameraStageSpec(
                    frame: CGRect(
                        x: safe.leading + (size.width - stageW) * 0.5,
                        y: safe.top + 2 + WT.hitMin + topGap,
                        width: stageW,
                        height: stageH
                    ),
                    fill: false,
                    cornerRadius: 16,
                    isShrunk: true,
                    allowFocus: canFocus,
                    chromeInsets: nil
                )
            }
            let stageH = max(200, size.height - dockHeight - stageBottomGap - 4)
            let innerW = max(120, size.width - 12)
            return CameraStageSpec(
                frame: CGRect(
                    x: safe.leading + (size.width - innerW) * 0.5,
                    y: safe.top,
                    width: innerW,
                    height: stageH
                ),
                fill: false,
                cornerRadius: 20,
                isShrunk: false,
                allowFocus: canFocus,
                chromeInsets: nil
            )
        }
    }

    private var audioStageView: some View {
        AudioModeStageView(
            store: store,
            router: router,
            attachTarget: store.appendTarget,
            isEmbeddedInSheet: false,
            submodeOverride: isDoItAllRoomTone ? .roomTone : nil
        )
    }

    // MARK: - Portrait Layout

    @ViewBuilder
    private func portraitLayout(size: CGSize, safe: EdgeInsets, drawerOpen: Bool) -> some View {
        let dockHeight = Self.portraitDockHeight
        let stageBottomGap = Self.portraitStageBottomGap
        let drawerUpperHeight = portraitDrawerUpperHeight(size: size, safe: safe)

        ZStack {
            if store.survey.active {
                SurveyOverlayView(store: store) {
                    store.backend?.setSurveyActive(false)
                }
                .transition(.opacity)
            } else {
                VStack(spacing: 0) {
                    if drawerOpen {
                        // Compact top bar + shrunk live preview strictly above the .medium ProDrawer sheet.
                        // NO invisible full-screen dismiss overlay so tap-to-focus keeps working!
                        topBar(isLandscape: false, compact: true)
                            .frame(height: WT.hitMin)
                            .padding(.horizontal, 12)
                            .padding(.top, 2)

                        if isAudioStage {
                            audioStageView
                                .frame(height: drawerUpperHeight)
                                .clipped()
                        }

                        Spacer(minLength: 0)
                    } else if isAudioStage {
                        topBar(isLandscape: false, compact: false)
                            .padding(.horizontal, 12)
                            .padding(.top, 2)

                        belowTopBarStack(isLandscape: false)
                            .padding(.horizontal, 12)
                            .padding(.top, 6)

                        audioStageView
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .padding(.top, 6)

                        if !shouldHideExtraChrome {
                            ModeStripView(selected: store.mode, isDisabled: isRecordingOrBusy) { m in
                                store.backend?.selectMode(m)
                            }
                            .padding(.horizontal, 18)
                            .padding(.top, 6)
                            .padding(.bottom, 10)
                        }

                        ShutterDockView(
                            store: store,
                            router: router,
                            isVertical: false,
                            onOpenLibrary: { router.openLibrary() },
                            onToggleRide: toggleRide
                        )
                        .frame(height: dockHeight)
                        .padding(.bottom, 4)
                    } else {
                        // Dedicated stage slot strictly above the 74 pt ShutterDockView (zero border overlap!)
                        let stageH = max(200, size.height - dockHeight - stageBottomGap - 4)
                        let stageW = size.width
                        let previewInsets = isFullBleedMode
                            ? (x: CGFloat(0), y: CGFloat(0))
                            : fittedPreviewInsets(
                                stageSize: CGSize(width: stageW, height: stageH),
                                innerSize: CGSize(width: max(120, stageW - 12), height: stageH),
                                isLandscape: false
                            )
                        let chromeHPad: CGFloat = isFullBleedMode ? 18 : max(18, min(previewInsets.x, 24) + 10)
                        let chromeTopPad: CGFloat = isFullBleedMode ? 8 : min(previewInsets.y, 24) + 10
                        let chromeBottomPad: CGFloat = isFullBleedMode ? 12 : min(previewInsets.y, 24) + 12

                        ZStack {
                            // Floating viewfinder chrome layered cleanly inside the stage slot
                            VStack(spacing: 0) {
                                topBar(isLandscape: false, compact: false)
                                    .padding(.horizontal, chromeHPad)
                                    .padding(.top, chromeTopPad)

                                belowTopBarStack(isLandscape: false)
                                    .padding(.horizontal, chromeHPad)
                                    .padding(.top, 8)

                                if showPrompterOverlay && !store.setup.beside {
                                    PrompterOverlay(
                                        store: store,
                                        isOtherCameraMode: false,
                                        isLandscape: false,
                                        isLandscapeLeft: false,
                                        onEdit: { router.openSheet(.prompter) }
                                    )
                                    .padding(.horizontal, chromeHPad)
                                    .padding(.top, 8)
                                }

                                Spacer(minLength: 8)

                                // Floating mode-specific bottom HUDs, post-take card, false-color legend, lens pill & mode strip
                                VStack(spacing: 10) {
                                    modeBottomHUD

                                    if let banner = store.postTakeBanner, !isRecordingOrBusy {
                                        PostTakeCard(
                                            banner: banner,
                                            onInspect: {
                                                let rec = banner.recording
                                                store.postTakeBanner = nil
                                                router.openInspector(rec)
                                            },
                                            onScanRoom: {
                                                let rec = banner.recording
                                                store.postTakeBanner = nil
                                                store.backend?.startPostTakeScan(for: rec)
                                            },
                                            onRoomTone: {
                                                let rec = banner.recording
                                                store.postTakeBanner = nil
                                                store.backend?.startAppendCapture(into: rec, mode: .audio, submode: AudioSubmode.roomTone.rawValue)
                                            },
                                            onDismiss: {
                                                withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
                                                    store.postTakeBanner = nil
                                                }
                                            }
                                        )
                                        .transition(.opacity)
                                    }

                                    if showsFalseColorLegend {
                                        FalseColorLegendView()
                                    }

                                    if showPrompterOverlay && store.setup.beside {
                                        PrompterOverlay(
                                            store: store,
                                            isOtherCameraMode: true,
                                            isLandscape: false,
                                            isLandscapeLeft: false,
                                            onEdit: { router.openSheet(.prompter) }
                                        )
                                    }

                                    if showLensSwitcher {
                                        LensSwitcherPill(
                                            gear: store.gear,
                                            activeLens: store.setup.back.lens
                                        ) { lens in
                                            store.backend?.selectBackLens(lens)
                                        }
                                    }

                                    if !shouldHideExtraChrome {
                                        ModeStripView(selected: store.mode, isDisabled: isRecordingOrBusy) { m in
                                            store.backend?.selectMode(m)
                                        }
                                    }
                                }
                                .padding(.horizontal, chromeHPad)
                                .padding(.bottom, chromeBottomPad)
                            }
                        }
                        .frame(width: stageW, height: stageH)

                        Spacer(minLength: stageBottomGap)

                        // Bottom OLED-black shutter dock — strictly separated from the rounded preview border
                        if !store.cameraControlFullscreen {
                            ShutterDockView(
                                store: store,
                                router: router,
                                isVertical: false,
                                onOpenLibrary: { router.openLibrary() },
                                onToggleRide: toggleRide
                            )
                            .frame(height: dockHeight)
                            .padding(.bottom, 4)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Landscape Layout (both landscapeRight & landscapeLeft)

    @ViewBuilder
    private func landscapeLayout(size: CGSize, safe: EdgeInsets, shutterOnLeft: Bool, drawerOpen: Bool) -> some View {
        let m = landscapeMetrics(size: size, drawerOpen: drawerOpen)
        let inspectorW = m.inspectorW
        let shutterW = m.shutterW
        let gap = m.gap
        let stageW = m.stageW
        let stageH = m.stageH

        ZStack {
            if store.survey.active {
                SurveyOverlayView(store: store) {
                    store.backend?.setSurveyActive(false)
                }
                .transition(.opacity)
            } else {
                HStack(spacing: 0) {
                    if shutterOnLeft && shutterW > 0 {
                        ShutterDockView(
                            store: store,
                            router: router,
                            isVertical: true,
                            onOpenLibrary: { router.openLibrary() },
                            onToggleRide: toggleRide
                        )
                        .frame(width: shutterW)
                        Spacer().frame(width: gap)
                    }

                    // Main stage (strictly separated from the shutter column and side inspector)
                    ZStack {
                        if isAudioStage {
                            VStack(spacing: 4) {
                                topBar(isLandscape: true, compact: drawerOpen)
                                    .padding(.horizontal, 12)
                                    .padding(.top, 4)
                                belowTopBarStack(isLandscape: true)
                                    .padding(.horizontal, 12)
                                audioStageView
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                                if !shouldHideExtraChrome && !drawerOpen {
                                    ModeStripView(selected: store.mode, isDisabled: isRecordingOrBusy, isLandscape: true) { m in
                                        store.backend?.selectMode(m)
                                    }
                                    .padding(.bottom, 6)
                                }
                            }
                        } else {
                            let usePreviewInset = !isFullBleedMode && !drawerOpen
                            let previewInsets = usePreviewInset
                                ? fittedPreviewInsets(
                                    stageSize: CGSize(width: stageW, height: stageH),
                                    innerSize: CGSize(width: max(120, stageW - 12), height: max(120, stageH - 12)),
                                    isLandscape: true
                                )
                                : (x: CGFloat(0), y: CGFloat(0))
                            let chromeHPad: CGFloat = usePreviewInset ? max(18, min(previewInsets.x, 24) + 12) : 14
                            let chromeTopPad: CGFloat = usePreviewInset ? min(previewInsets.y, 28) + 10 : 10
                            let chromeBottomPad: CGFloat = usePreviewInset ? min(previewInsets.y, 28) + 10 : 10

                            VStack(spacing: 0) {
                                topBar(isLandscape: true, compact: drawerOpen)
                                    .padding(.horizontal, chromeHPad)
                                    .padding(.top, chromeTopPad)

                                belowTopBarStack(isLandscape: true)
                                    .padding(.horizontal, chromeHPad)
                                    .padding(.top, 6)

                                if showPrompterOverlay && !store.setup.beside && !drawerOpen {
                                    HStack {
                                        if shutterOnLeft { Spacer(minLength: 0) }
                                        PrompterOverlay(
                                            store: store,
                                            isOtherCameraMode: false,
                                            isLandscape: true,
                                            isLandscapeLeft: shutterOnLeft,
                                            onEdit: { router.openSheet(.prompter) }
                                        )
                                        .frame(maxWidth: min(360, stageW * 0.56))
                                        if !shutterOnLeft { Spacer(minLength: 0) }
                                    }
                                    .padding(.horizontal, chromeHPad)
                                    .padding(.top, 6)
                                }

                                Spacer(minLength: 6)

                                VStack(spacing: 8) {
                                    if !drawerOpen {
                                        modeBottomHUD
                                    }

                                    if let banner = store.postTakeBanner, !isRecordingOrBusy, !drawerOpen {
                                        PostTakeCard(
                                            banner: banner,
                                            onInspect: {
                                                let rec = banner.recording
                                                store.postTakeBanner = nil
                                                router.openInspector(rec)
                                            },
                                            onScanRoom: {
                                                let rec = banner.recording
                                                store.postTakeBanner = nil
                                                store.backend?.startPostTakeScan(for: rec)
                                            },
                                            onRoomTone: {
                                                let rec = banner.recording
                                                store.postTakeBanner = nil
                                                store.backend?.startAppendCapture(into: rec, mode: .audio, submode: AudioSubmode.roomTone.rawValue)
                                            },
                                            onDismiss: {
                                                withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
                                                    store.postTakeBanner = nil
                                                }
                                            }
                                        )
                                    }

                                    if showsFalseColorLegend {
                                        FalseColorLegendView()
                                    }

                                    if showPrompterOverlay && store.setup.beside && !drawerOpen {
                                        PrompterOverlay(
                                            store: store,
                                            isOtherCameraMode: true,
                                            isLandscape: true,
                                            isLandscapeLeft: shutterOnLeft,
                                            onEdit: { router.openSheet(.prompter) }
                                        )
                                    }

                                    if !drawerOpen {
                                        HStack(spacing: 10) {
                                            if showLensSwitcher {
                                                LensSwitcherPill(
                                                    gear: store.gear,
                                                    activeLens: store.setup.back.lens
                                                ) { lens in
                                                    store.backend?.selectBackLens(lens)
                                                }
                                                .fixedSize(horizontal: true, vertical: false)
                                            }
                                            if !shouldHideExtraChrome {
                                                ModeStripView(selected: store.mode, isDisabled: isRecordingOrBusy, isLandscape: true) { m in
                                                    store.backend?.selectMode(m)
                                                }
                                            }
                                        }
                                    }
                                }
                                .padding(.horizontal, chromeHPad)
                                .padding(.bottom, chromeBottomPad)
                            }
                        }
                    }
                    .frame(width: stageW, height: stageH)

                    if !shutterOnLeft && shutterW > 0 {
                        Spacer().frame(width: gap)
                        ShutterDockView(
                            store: store,
                            router: router,
                            isVertical: true,
                            onOpenLibrary: { router.openLibrary() },
                            onToggleRide: toggleRide
                        )
                        .frame(width: shutterW)
                    }

                    // Docked trailing Pro Controls side inspector in landscape (keeps live shot visible!)
                    if drawerOpen {
                        HStack(spacing: 0) {
                            Rectangle()
                                .fill(WT.hairline)
                                .frame(width: WT.hairlineWidth)
                            ProDrawerView(store: store, router: router, isDockedSideInspector: true)
                                .frame(width: inspectorW - WT.hairlineWidth)
                        }
                        .background(WT.sheet.ignoresSafeArea(edges: [.top, .bottom, .trailing]))
                        .transition(reduceMotion ? .opacity : .move(edge: .trailing).combined(with: .opacity))
                    }
                }
            }
        }
    }

    // MARK: - Shared Single Top Bar HStack (CoachHint sits strictly BELOW)

    private func topBar(isLandscape: Bool, compact: Bool) -> some View {
        let isBusyPhase = store.phase != .idle
        let hideTopBarActions = shouldHideExtraChrome || (!isLandscape && isBusyPhase)
        let showCriticalStatus = store.telemetry.thermalLevel >= 2 || store.telemetry.exposureShifted || store.permissions.microphone == .denied
        let showMeter = (store.setup.sound.meter || store.permissions.microphone == .denied) && !isAudioStage && !compact
        let showTools = !hideTopBarActions && !compact
        let showPro = !hideTopBarActions && !router.isProDrawerOpen

        return GlassEffectContainer(spacing: 8) {
            HStack(spacing: 8) {
                if !store.cameraControlFullscreen {
                    if isBusyPhase {
                        // Quiet inline warning/status only when critical while active/waiting (avoids crowding portrait tally)
                        if showCriticalStatus {
                            StatusPillButton(store: store) {}
                                .disabled(true)
                        } else if isLandscape {
                            StatusPillButton(store: store) {}
                                .disabled(true)
                                .opacity(0.8)
                        } else {
                            Color.clear.frame(width: 44, height: 44)
                        }
                    } else {
                        StatusPillButton(store: store) {
                            router.togglePro(.camera)
                        }
                    }
                }

                Spacer(minLength: 4)

                // Centered tally when recording/busy (or live TC when showTimecode enabled and not compact)
                if isBusyPhase || (store.setup.screen.showTimecode && isLandscape && !compact) {
                    RecordingTallyPill(store: store)
                }

                Spacer(minLength: 4)

                if !store.cameraControlFullscreen {
                    HStack(spacing: 6) {
                        if showMeter {
                            CompactAudioMeterButton(
                                meterHub: store.meterHub,
                                fallback: store.audioSummary,
                                micDenied: store.permissions.microphone == .denied
                            ) {
                                if !store.phase.isActivelyRecording {
                                    router.openSheet(.audio)
                                } else {
                                    store.backend?.resetClipHold()
                                }
                            }
                        }

                        if showTools {
                            GlassIconButton(
                                symbol: "square.grid.2x2",
                                label: "Tools",
                                id: "vf.tools",
                                size: 40,
                                iconSize: 16,
                                badgeColor: store.offload.isRunning ? WT.ok : nil
                            ) {
                                router.openSheet(.tools)
                            }
                        }

                        if showPro {
                            GlassIconButton(
                                symbol: "slider.horizontal.3",
                                label: "Pro controls",
                                id: "vf.pro",
                                size: 40,
                                iconSize: 16,
                                badgeColor: store.vfCurrentClash != nil ? WT.warn : nil
                            ) {
                                router.togglePro()
                            }
                        }

                        if !isLandscape && isBusyPhase && !showCriticalStatus && !showMeter && !showTools && !showPro {
                            Color.clear.frame(width: 44, height: 44)
                        }
                    }
                }
            }
            .frame(minHeight: WT.hitMin)
        }
    }

    // MARK: - Below Top Bar Stack (never collides with top bar buttons!)

    @ViewBuilder
    private func belowTopBarStack(isLandscape: Bool) -> some View {
        VStack(spacing: 6) {
            if !shouldHideExtraChrome {
                Group {
                    switch store.mode {
                    case .scan:
                        SubmodeStripView(
                            items: ScanSubmode.allCases,
                            selected: store.scanSubmode,
                            label: \.label,
                            idPrefix: "vf.scan_sub"
                        ) { store.backend?.selectScanSubmode($0) }
                    case .hdri:
                        SubmodeStripView(
                            items: HDRISubmode.allCases,
                            selected: store.hdriSubmode,
                            label: \.label,
                            idPrefix: "vf.hdri_sub"
                        ) { store.backend?.selectHDRISubmode($0) }
                    case .audio:
                        SubmodeStripView(
                            items: AudioSubmode.allCases,
                            selected: store.audioSubmode,
                            label: \.label,
                            idPrefix: "vf.audio_sub"
                        ) { store.backend?.selectAudioSubmode($0) }
                    default:
                        EmptyView()
                    }
                }
                .disabled(isRecordingOrBusy)
                .opacity(isRecordingOrBusy ? 0.5 : 1.0)
            }

            if store.mode == .doItAll && !store.cameraControlFullscreen {
                DoItAllStepperBar(
                    state: store.doItAll,
                    isRecording: isRecordingOrBusy,
                    onStart: { store.backend?.startDoItAll() },
                    onSkip: { store.backend?.advanceDoItAll(skip: true) },
                    onFinish: { store.backend?.finishDoItAll() }
                )
            }

            if let target = store.appendTarget, !store.phase.isActivelyRecording {
                AppendTargetChip(bundle: target) {
                    store.appendTarget = nil
                }
            }

            if let err = store.sessionError, !err.isEmpty {
                CoachHintPill(
                    hint: CoachHint(
                        id: "session_err",
                        text: err,
                        tone: .alert,
                        actionLabel: "Retry",
                        actionID: "retry_session"
                    )
                ) { actionID in
                    handleCoachAction(actionID)
                }
            } else if case .between(let prompt) = store.phase, !prompt.isEmpty {
                CoachHintPill(hint: CoachHint(id: "between", text: prompt, tone: .neutral))
            } else if store.telemetry.exposureShifted && store.setup.light.warnOnShift {
                CoachHintPill(hint: CoachHint(id: "exp_shift", text: "Exposure shifted while locked", tone: .warn))
            } else if let hint = store.coachHint, !store.cameraControlFullscreen, !router.isProDrawerOpen {
                CoachHintPill(hint: hint) { actionID in
                    handleCoachAction(actionID)
                }
            }
        }
    }

    // MARK: - Mode-Specific Bottom HUDs

    @ViewBuilder
    private var modeBottomHUD: some View {
        if store.mode == .scan {
            switch store.scanSubmode {
            case .object:
                ObjectCaptureHUD(store: store)
            case .room:
                RoomPlanHUD(store: store)
            case .lidar, .face:
                EmptyView() // Rendered directly inside cameraStage via ScanCoverageOverlay
            }
        }
    }

    // MARK: - Camera Stage (Exact Aspect-Fit + Overlays + Focus + PiP + Scopes)

    private func cameraStage(
        containerSize: CGSize,
        isLandscape: Bool,
        fill: Bool,
        cornerRadius: CGFloat,
        isShrunk: Bool,
        allowFocus: Bool,
        chromeInsets: EdgeInsets? = nil
    ) -> some View {
        let ovInsets = chromeInsets ?? EdgeInsets(
            top: isLandscape ? 64 : 66,
            leading: 12,
            bottom: isLandscape ? 64 : (showLensSwitcher ? 114 : 68),
            trailing: 12
        )
        // Clear the 28 pt FalseColorLegendView plus its 8–10 pt stack spacing.
        let scopeBottomInset = ovInsets.bottom + (showsFalseColorLegend ? 38 : 0)
        let aspect = effectiveAspect(isLandscape: isLandscape)
        let fitted = fill
            ? CGRect(origin: .zero, size: containerSize)
            : ViewfinderGeometry.fittedRect(in: containerSize, aspect: aspect, fill: false)
        let imageRect = fill
            ? ViewfinderGeometry.fittedRect(in: containerSize, aspect: aspect, fill: true)
            : CGRect(origin: .zero, size: fitted.size)
        let isObjectCaptureHost = !store.survey.active && store.mode == .scan && store.scanSubmode == .object && store.objectCaptureSession != nil
        let isRoomPlanHost = !store.survey.active && store.mode == .scan && store.scanSubmode == .room && store.roomCaptureView != nil
        let modeSwipeEnabled = !isShrunk && !store.survey.active && !isRecordingOrBusy && !router.isProDrawerOpen && !isObjectCaptureHost && !isRoomPlanHost
        let swapPhonePiP = isPhonePiPFeedSwapped
        var cfg = ViewfinderRenderConfig.from(
            store: store,
            isSecondary: swapPhonePiP,
            contentMode: fill ? .fill : .fit,
            reduceMotion: reduceMotion,
            isPaused: isPreviewPaused
        )
        if swapPhonePiP && showsCinemaOverlays {
            let sc = store.setup.screen
            cfg.falseColor = sc.falseColor
            cfg.zebras = sc.burnt
            cfg.peaking = sc.sharp
            cfg.scope = sc.scope
        }
        let scopeActive = showsCinemaOverlays && !isShrunk && !isOverlayPaused && cfg.scope != .off
        if !scopeActive {
            cfg.scope = .off
        }
        cfg.holdLastFrame = !store.isSimulated && !isPreviewPaused && store.sessionError == nil && expectsMetalLiveFrame
        let transitioning = isPreviewTransitioning

        return ZStack {
            // Active camera surface sized to the exact fitted rect so overlays & tap-to-focus align 1:1
            ZStack {
                // Bare preview + focus surface: mode-swipe lives here ONLY so it never hijacks
                // drags on PiP, ScopeOverlayView, PostTakeCard, PrompterOverlay, ModeStripView, or Audio sliders.
                ZStack {
                    activePreviewSurface(config: cfg, enableScope: scopeActive)

                    // Apple-Camera-style soft blur over the held last frame during mode/camera switches.
                    // Never blocks gestures or mode-strip taps; spinner only appears after 350 ms.
                    if transitioning {
                        ZStack {
                            Rectangle()
                                .fill(.ultraThinMaterial)
                                .environment(\.colorScheme, .dark)
                            Color.black.opacity(0.26)
                            if showFrameStallRetry {
                                VStack(spacing: 10) {
                                    Text("Waiting for camera preview…")
                                        .font(.system(size: 13, weight: .medium))
                                        .foregroundStyle(WT.inkSecondary)
                                    Button {
                                        showFrameStallRetry = false
                                        transitionRetryNonce &+= 1
                                        store.backend?.retrySession()
                                    } label: {
                                        Text("Retry")
                                            .font(.system(size: 13, weight: .semibold))
                                            .foregroundStyle(WT.base)
                                            .padding(.horizontal, 16)
                                            .frame(minHeight: 34)
                                            .background(WT.ink, in: .capsule)
                                            .frame(minHeight: WT.hitMin)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(WitnessPressStyle())
                                    .accessibilityIdentifier("vf.session_retry")
                                }
                                .transition(.opacity)
                            } else if showTransitionSpinner {
                                ProgressView()
                                    .controlSize(.regular)
                                    .tint(WT.ink.opacity(0.88))
                                    .transition(.opacity)
                            }
                        }
                        .allowsHitTesting(showFrameStallRetry)
                        .transition(.opacity)
                    }

                    // Frame guides, safe areas, rule-of-thirds, crosshair (mapped to exact imageRect, including aspect-fill!)
                    if showsCinemaOverlays && (store.mode == .take || store.mode == .dual || store.mode == .doItAll) {
                        let sc = store.setup.screen
                        if sc.frame != .none || sc.safeAreas || sc.grid || sc.crosshair {
                            FrameGuideOverlay(
                                frame: sc.frame,
                                matteOpacity: sc.matteOpacity,
                                safeAreas: sc.safeAreas,
                                grid: sc.grid,
                                crosshair: sc.crosshair
                            )
                            .frame(width: imageRect.width, height: imageRect.height)
                            .position(x: imageRect.midX, y: imageRect.midY)
                            .allowsHitTesting(false)
                        }
                    }

                    // Horizon level
                    if store.setup.screen.level && !isShrunk && !store.survey.active {
                        HorizonLevelOverlay(
                            meterHub: store.meterHub,
                            fallbackPitch: store.telemetry.pitchDeg,
                            fallbackRoll: store.telemetry.rollDeg,
                            isPaused: isOverlayPaused,
                            suppressHaptics: store.phase.isActivelyRecording
                        )
                        .allowsHitTesting(false)
                    }

                    // Tap-to-focus, long-press AE/AF lock, vertical EV bias slider (mapped through exact imageRect!)
                    if allowFocus && !isUsingNativeARHost && store.phase != .scanning && !showFrameStallRetry {
                        let visibleFocus = store.focusPoint.flatMap {
                            Self.mapImagePointToVisible($0, imageRect: imageRect, visibleSize: fitted.size)
                        }
                        FocusReticleOverlay(
                            normalizedPoint: visibleFocus,
                            isLocked: store.focusLocked || (store.reading.aeLocked && store.reading.afLocked),
                            evBias: store.setup.light.evBias,
                            onTap: { pt in
                                if let mapped = Self.mapVisiblePointToImage(pt, imageRect: imageRect, visibleSize: fitted.size) {
                                    store.focusLocked = false
                                    store.backend?.tapToFocus(normalizedPoint: mapped, lock: false)
                                }
                            },
                            onLongPress: { pt in
                                if let mapped = Self.mapVisiblePointToImage(pt, imageRect: imageRect, visibleSize: fitted.size) {
                                    store.backend?.tapToFocus(normalizedPoint: mapped, lock: true)
                                }
                            },
                            onEVChange: { ev in
                                store.backend?.setEVBias(ev)
                            }
                        )
                    }
                }
                .frame(width: fitted.width, height: fitted.height)
                .contentShape(Rectangle())
                .animation(WT.motion(.easeOut(duration: 0.14), reduce: reduceMotion), value: transitioning)
                .animation(WT.motion(.easeOut(duration: 0.16), reduce: reduceMotion), value: showTransitionSpinner)
                .task(id: "\(transitioning)-\(transitionRetryNonce)") {
                    if !transitioning {
                        showTransitionSpinner = false
                        showFrameStallRetry = false
                        return
                    }
                    do {
                        try await Task.sleep(for: .milliseconds(350))
                    } catch {
                        return
                    }
                    guard !Task.isCancelled && isPreviewTransitioning else { return }
                    showTransitionSpinner = true
                    do {
                        try await Task.sleep(for: .seconds(6.65))
                    } catch {
                        return
                    }
                    if !Task.isCancelled && isPreviewTransitioning && store.sessionError == nil {
                        showFrameStallRetry = true
                    }
                }
                .simultaneousGesture(modeSwipeGesture, isEnabled: modeSwipeEnabled)

                // Scan / HDRI / Chart overlays (respecting exact chrome & shutter-column insets)
                if !isShrunk && !store.survey.active {
                    if store.mode == .scan && (store.scanSubmode == .lidar || store.scanSubmode == .face) {
                        ScanCoverageOverlay(
                            progress: store.scanProgress,
                            isScanning: store.phase == .scanning,
                            submode: store.scanSubmode,
                            isSimulated: store.isSimulated,
                            trackingState: store.telemetry.trackingState
                        )
                        .padding(ovInsets)
                    } else if store.mode == .doItAll && store.doItAll.active && store.doItAll.current == .scan {
                        ScanCoverageOverlay(
                            progress: store.scanProgress,
                            isScanning: store.phase == .scanning,
                            submode: .lidar,
                            trackingState: store.telemetry.trackingState
                        )
                        .padding(ovInsets)
                    } else if store.mode == .hdri || (store.mode == .doItAll && store.doItAll.active && (store.doItAll.current == .hdri || store.doItAll.current == .cleanPlate)) {
                        let isClean = (store.mode == .hdri && store.hdriSubmode == .cleanPlate) ||
                                      (store.mode == .doItAll && store.doItAll.current == .cleanPlate)
                        let isChart = store.mode == .hdri && store.hdriSubmode == .chart
                        if isClean || isChart {
                            ChartGuideOverlay(
                                chartCount: store.hdriProgress.chartCount,
                                cleanPlateCount: store.hdriProgress.cleanPlateCount,
                                isCleanPlate: isClean,
                                matchedTakeName: store.hdriProgress.matchedTakeName
                            )
                            .padding(ovInsets)
                        } else {
                            HDRIGuideOverlay(
                                progress: store.hdriProgress,
                                isBusy: store.phase.isBusy,
                                onCaptureARProbe: { store.backend?.captureAREnvironmentProbe() },
                                onReset: { store.backend?.resetHDRISession() }
                            )
                            .padding(ovInsets)
                        }
                    }
                }

                // Floating draggable GPU Scope (Histogram / Waveform / RGB Parade)
                if showsCinemaOverlays && store.setup.screen.scope != .off && !isShrunk {
                    VStack {
                        Spacer()
                        HStack {
                            ScopeOverlayView(
                                scopeBox: router.scopeBox,
                                mode: store.setup.screen.scope,
                                onCycle: cycleScope,
                                availableSize: CGSize(
                                    width: max(0, fitted.width - ovInsets.leading - ovInsets.trailing),
                                    height: max(0, fitted.height - ovInsets.top - scopeBottomInset)
                                ),
                                isPaused: isOverlayPaused
                            )
                            Spacer()
                        }
                    }
                    .padding(.leading, ovInsets.leading)
                    .padding(.bottom, scopeBottomInset)
                }

                // Draggable secondary camera PiP
                if showPiP && !isShrunk {
                    let pipInsets = EdgeInsets(
                        top: ovInsets.top,
                        leading: ovInsets.leading,
                        bottom: scopeBottomInset,
                        trailing: ovInsets.trailing
                    )
                    pipOverlay(in: fitted.size, isLandscape: isLandscape, insets: pipInsets)
                }

                // Countdown numeral
                if case .countdown(let n) = store.phase {
                    Text("\(n)")
                        .font(.system(size: 84, weight: .semibold).monospacedDigit())
                        .foregroundStyle(WT.ink)
                        .padding(24)
                        .glassEffect(WT.strongGlass, in: .circle)
                        .allowsHitTesting(false)
                        .accessibilityLabel("Countdown \(n)")
                        .accessibilityIdentifier("vf.countdown")
                }
            }
            .frame(width: fitted.width, height: fitted.height)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay {
                if cornerRadius > 0 {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(
                            store.phase == .recording ? WT.tally.opacity(0.55) : WT.hairlineSoft,
                            lineWidth: store.phase == .recording ? 1.5 : 0.75
                        )
                }
            }
            .position(x: fitted.midX, y: fitted.midY)
        }
        .frame(width: containerSize.width, height: containerSize.height)
    }

    private static func mapVisiblePointToImage(_ visible: CGPoint, imageRect: CGRect, visibleSize: CGSize) -> CGPoint? {
        guard visible.x.isFinite, visible.y.isFinite,
              visibleSize.width > 1, visibleSize.height > 1,
              imageRect.width > 1, imageRect.height > 1 else { return nil }
        let loc = CGPoint(x: visible.x * visibleSize.width, y: visible.y * visibleSize.height)
        let nx = (loc.x - imageRect.minX) / imageRect.width
        let ny = (loc.y - imageRect.minY) / imageRect.height
        return CGPoint(x: min(max(nx, 0), 1), y: min(max(ny, 0), 1))
    }

    private static func mapImagePointToVisible(_ image: CGPoint, imageRect: CGRect, visibleSize: CGSize) -> CGPoint? {
        guard image.x.isFinite, image.y.isFinite,
              visibleSize.width > 1, visibleSize.height > 1,
              imageRect.width > 1, imageRect.height > 1 else { return nil }
        let vx = (imageRect.minX + image.x * imageRect.width) / visibleSize.width
        let vy = (imageRect.minY + image.y * imageRect.height) / visibleSize.height
        return CGPoint(x: min(max(vx, 0), 1), y: min(max(vy, 0), 1))
    }

    private var isARScanContext: Bool {
        store.mode == .scan ||
        isDoItAllScan ||
        store.survey.active ||
        store.phase == .scanning ||
        (store.mode == .take && store.setup.what == .scan)
    }

    private var shouldHostNativeARPreview: Bool {
        guard !store.isSimulated, store.arPreviewView != nil, isARScanContext else { return false }
        let isFaceScan = store.mode == .scan && store.scanSubmode == .face
        if !store.survey.active && !isFaceScan && store.setup.scan.showConfidence {
            // Confidence overlay is rendered by MetalViewfinderView; skip ARView host when enabled.
            return false
        }
        return true
    }

    private var isUsingNativeARHost: Bool {
        if !store.survey.active && store.mode == .scan && store.scanSubmode == .object && store.objectCaptureSession != nil { return true }
        if !store.survey.active && store.mode == .scan && store.scanSubmode == .room && store.roomCaptureView != nil { return true }
        if shouldHostNativeARPreview { return true }
        return false
    }

    private var expectsMetalLiveFrame: Bool {
        if store.survey.active { return true }
        if isAudioStage || isUsingNativeARHost { return false }
        if store.mode == .scan {
            switch store.scanSubmode {
            case .object, .room: return false
            case .lidar, .face: return true
            }
        }
        return true
    }

    private var isPreviewTransitioning: Bool {
        guard !store.isSimulated, !isAudioStage, !isUsingNativeARHost, store.sessionError == nil else {
            return false
        }
        if !store.isSessionReady { return true }
        return expectsMetalLiveFrame && !hasPrimaryLiveFrame
    }

    @ViewBuilder
    private func activePreviewSurface(config: ViewfinderRenderConfig, enableScope: Bool) -> some View {
        if !store.survey.active && store.mode == .scan && store.scanSubmode == .object, let session = store.objectCaptureSession {
            ObjectCaptureView(session: session)
        } else if !store.survey.active && store.mode == .scan && store.scanSubmode == .room, let rcv = store.roomCaptureView {
            HostedUIView(view: rcv)
        } else if shouldHostNativeARPreview, let arv = store.arPreviewView {
            HostedUIView(view: arv)
        } else {
            MetalViewfinderView(
                frameHub: store.frameHub,
                config: config,
                scopeBox: enableScope ? router.scopeBox : nil,
                onFittedAspectChange: { newAspect in
                    liveFrameAspect = newAspect
                },
                onLiveFramePresenceChange: { present in
                    hasPrimaryLiveFrame = present
                }
            )
            .accessibilityHidden(true)
        }
    }

    // MARK: - Draggable Secondary PiP

    private func pipOverlay(in bounds: CGSize, isLandscape: Bool, insets: EdgeInsets) -> some View {
        let pipW: CGFloat = isLandscape ? 136 : 96
        let pipH: CGFloat = isLandscape ? 78 : 148
        let topInset: CGFloat = insets.top
        let bottomInset: CGFloat = insets.bottom

        let anchor: CGPoint = {
            let leftX = insets.leading + pipW * 0.5
            let rightX = max(leftX, bounds.width - insets.trailing - pipW * 0.5)
            let topY = topInset + pipH * 0.5
            let bottomY = max(topY, bounds.height - bottomInset - pipH * 0.5)
            switch pipCorner {
            case .topLeading: return CGPoint(x: leftX, y: topY)
            case .topTrailing: return CGPoint(x: rightX, y: topY)
            case .bottomLeading: return CGPoint(x: leftX, y: bottomY)
            case .bottomTrailing: return CGPoint(x: rightX, y: bottomY)
            }
        }()

        let swapPhonePiP = isPhonePiPFeedSwapped
        var secCfg = ViewfinderRenderConfig.from(
            store: store,
            isSecondary: !swapPhonePiP,
            contentMode: .fill,
            reduceMotion: reduceMotion,
            isPaused: isPreviewPaused
        )
        secCfg.isPiP = true
        if swapPhonePiP {
            secCfg.falseColor = false
            secCfg.zebras = false
            secCfg.peaking = false
            secCfg.scope = .off
            secCfg.showConfidence = false
        }
        let minX = min(bounds.width * 0.5, pipW * 0.5 + 4)
        let maxX = max(minX, bounds.width - pipW * 0.5 - 4)
        let minY = min(bounds.height * 0.5, pipH * 0.5 + 4)
        let maxY = max(minY, bounds.height - pipH * 0.5 - 4)
        let renderedX = min(max(anchor.x + pipDragOffset.width, minX), maxX)
        let renderedY = min(max(anchor.y + pipDragOffset.height, minY), maxY)
        let pipLabel: String = {
            if store.setup.beside {
                return store.setup.screen.me ? "ROOM" : "FACE"
            }
            if swapPhonePiP {
                return store.vfEffectiveIsFront ? "FACE" : "BACK"
            }
            return "ROOM"
        }()

        return ZStack(alignment: .bottomLeading) {
            MetalViewfinderView(frameHub: store.frameHub, config: secCfg)
                .allowsHitTesting(false)

            Text(pipLabel)
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundStyle(WT.ink.opacity(0.9))
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(Color.black.opacity(0.55), in: .capsule)
                .padding(6)
        }
        .frame(width: pipW, height: pipH)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.white.opacity(0.28), lineWidth: 1)
                .allowsHitTesting(false)
        }
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .onTapGesture {
            WT.hapticLight()
            if store.setup.beside {
                store.updateSetup { $0.screen.me.toggle() }
            } else {
                isPhonePiPSwapped.toggle()
            }
        }
        .position(x: renderedX, y: renderedY)
        .gesture(
            DragGesture(minimumDistance: 6)
                .updating($pipDragOffset) { v, state, _ in
                    state = v.translation
                }
                .onEnded { v in
                    let finalX = anchor.x + v.predictedEndTranslation.width
                    let finalY = anchor.y + v.predictedEndTranslation.height
                    let isRight = finalX >= bounds.width * 0.5
                    let isBottom = finalY >= bounds.height * 0.5
                    let next: PiPCorner = isBottom
                        ? (isRight ? .bottomTrailing : .bottomLeading)
                        : (isRight ? .topTrailing : .topLeading)
                    withAnimation(WT.motion(WT.spring, reduce: reduceMotion)) {
                        pipCorner = next
                    }
                    WT.hapticSelect()
                }
        )
        .accessibilityLabel("Secondary camera preview")
        .accessibilityHint("Drag to move corner, tap to swap cameras")
        .accessibilityIdentifier("vf.pip")
    }

    // MARK: - Gestures & Actions

    private var modeSwipeGesture: some Gesture {
        DragGesture(minimumDistance: 36)
            .onEnded { v in
                guard !isRecordingOrBusy, !router.isProDrawerOpen, !store.survey.active else { return }
                guard abs(v.translation.width) > abs(v.translation.height) * 2.2,
                      abs(v.predictedEndTranslation.width) > 100 else { return }
                let all = CaptureMode.allCases
                guard let idx = all.firstIndex(of: store.mode) else { return }
                let nextIdx = idx + (v.translation.width < 0 ? 1 : -1)
                guard all.indices.contains(nextIdx) else { return }
                WT.hapticSelect()
                withAnimation(WT.motion(WT.spring, reduce: reduceMotion)) {
                    store.backend?.selectMode(all[nextIdx])
                }
            }
    }

    private func cycleScope() {
        let order: [Setup.Screen.Scope] = [.histogram, .waveform, .parade]
        let cur = store.setup.screen.scope
        let next = order.firstIndex(of: cur).map { order[($0 + 1) % order.count] } ?? .histogram
        store.updateSetup { $0.screen.scope = next }
    }

    private func toggleRide() {
        if store.isRideActive {
            if store.setup.elevator.preset == "elevator" && !store.rideDoorsOpen {
                store.rideDoorsOpen = true
            } else {
                store.backend?.setPracticalLightActive(false, preset: store.setup.elevator.preset)
            }
        } else {
            ridePresentedViaCover = false
            store.rideDoorsOpen = false
            store.backend?.setPracticalLightActive(true, preset: store.setup.elevator.preset)
        }
    }

    private func handleCoachAction(_ id: String) {
        switch id.lowercased() {
        case "settings", "open_settings": WT.openAppSettings()
        case "pro", "camera", "clash": router.openPro(.camera)
        case "exposure": router.openPro(.exposure)
        case "audio", "mic": router.openSheet(.audio)
        case "flicker": router.openSheet(.flicker)
        case "script", "prompter": router.openSheet(.prompter)
        case "calibration": router.openSheet(.calibration)
        case "storage": router.openSheet(.settings)
        case "mic_modes": store.backend?.showSystemMicModePicker()
        case "retry_session": store.backend?.retrySession()
        default: router.openPro(.camera)
        }
    }
}