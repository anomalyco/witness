import SwiftUI
import AVKit

/// Top-level coordinator switching between `WelcomeView`, `CameraRefusedView`, and `MainViewfinderView`,
/// and presenting all sheets, the portrait `ProDrawerView`, full-screen covers, and hardware capture events.
struct RootView: View {
    let store: WitnessStore
    @Bindable var router: WitnessRouter

    @AppStorage("witness_v2_started") private var hasStartedV2 = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isCameraPausedForModal = false
    @State private var showStopAudioCloseConfirm = false

    private var shouldPresentPortraitPro: Bool {
        router.isProDrawerOpen &&
        !router.isLandscape &&
        router.activeSheet == nil &&
        router.activeCover == nil &&
        !router.isDismissing &&
        !router.showOnboarding &&
        store.permissions.camera == .granted
    }

    private var portraitProBinding: Binding<Bool> {
        Binding(
            get: { shouldPresentPortraitPro },
            set: { open in
                // Only close when dismissed in portrait; rotating to landscape docks the inspector.
                if !open && !router.isLandscape && router.activeSheet == nil && router.activeCover == nil {
                    router.closePro()
                }
            }
        )
    }

    private var isAudioOnlyCaptureActive: Bool {
        store.roomTone.phase == .countdown ||
        store.roomTone.phase == .recording ||
        store.isRecordingWildTrack ||
        store.irSnapshot.phase == .armed ||
        store.irSnapshot.phase == .capturing ||
        store.irSnapshot.phase == .analyzing
    }

    private var isObjectOrRoomPlanActive: Bool {
        switch store.objectCapture.stage {
        case .detecting, .capturing, .passDone, .reconstructing:
            return true
        default:
            break
        }
        switch store.roomPlan.stage {
        case .scanning, .processing:
            return true
        default:
            return false
        }
    }

    private var isAudioStage: Bool {
        store.mode == .audio ||
        (store.mode == .doItAll && store.doItAll.active && store.doItAll.current == .roomTone)
    }

    private var canHandleHardwareCapture: Bool {
        !router.showOnboarding &&
        store.permissions.camera == .granted &&
        !isCameraPausedForModal &&
        !router.isDismissing &&
        router.pendingPresentation == nil &&
        router.activeSheet == nil &&
        router.activeCover == nil &&
        !store.survey.active &&
        !isAudioStage
    }

    var body: some View {
        ZStack {
            WT.canvas.ignoresSafeArea()

            if router.showOnboarding {
                WelcomeView(store: store, router: router, initialStep: router.onboardingStep) {
                    hasStartedV2 = true
                    UserDefaults.standard.set(true, forKey: "started")
                    withAnimation(WT.motion(WT.medium, reduce: reduceMotion)) {
                        router.showOnboarding = false
                    }
                    store.backend?.refreshPermissions()
                }
                .transition(.opacity)
            } else if store.permissions.camera == .denied {
                CameraRefusedView {
                    router.openLibrary()
                }
                .transition(.opacity)
            } else if store.permissions.camera == .undetermined {
                WelcomeView(store: store, router: router, initialStep: 1) {
                    hasStartedV2 = true
                    UserDefaults.standard.set(true, forKey: "started")
                    store.backend?.refreshPermissions()
                }
                .transition(.opacity)
            } else {
                MainViewfinderView(store: store, router: router)
                    .transition(.opacity)
            }
        }
        .onCameraCaptureEvent(isEnabled: canHandleHardwareCapture, action: handleCameraCaptureEvent)
        // Portrait Pro Controls drawer (interactive above .medium so tap-to-focus works on the shrunk preview!)
        .sheet(isPresented: portraitProBinding, onDismiss: {
            router.isPortraitProPresented = false
            router.handleSheetDismissed()
        }) {
            ProDrawerView(store: store, router: router, isDockedSideInspector: false)
                .overlay(alignment: .top) { modalToastOverlay }
                .presentationDetents([.medium, .large], selection: $router.proDetent)
                .presentationDragIndicator(.visible)
                .presentationBackground(WT.sheet)
                .presentationBackgroundInteraction(.enabled(upThrough: .medium))
                .presentationCornerRadius(24)
                .preferredColorScheme(.dark)
                .tint(WT.ink)
        }
        // Modal sheets
        .sheet(item: $router.activeSheet, onDismiss: {
            router.isSheetPresented = (router.activeSheet != nil)
            router.handleSheetDismissed()
        }) { sheet in
            sheetContent(sheet)
                .overlay(alignment: .top) {
                    if !sheetMountsOwnToast(sheet) {
                        modalToastOverlay
                    }
                }
                .presentationBackground(WT.sheet)
                .preferredColorScheme(.dark)
                .tint(WT.ink)
        }
        // Full-screen covers (Smart Slate, Tracking Markers, Practical Light)
        .fullScreenCover(item: $router.activeCover, onDismiss: {
            router.isCoverPresented = (router.activeCover != nil)
            router.handleSheetDismissed()
        }) { cover in
            coverContent(cover)
                .overlay(alignment: .top) { modalToastOverlay }
                .preferredColorScheme(.dark)
                .tint(WT.ink)
        }
        .onChange(of: shouldPresentPortraitPro, initial: true) { _, presented in
            if presented {
                router.isPortraitProPresented = true
            } else if router.isPortraitProPresented {
                router.noteDismissalInFlight()
            }
        }
        // Pause/resume camera cleanly when browsing Library, Inspector, Export, Offload, or Settings.
        .onChange(of: router.activeSheet, initial: true) { old, next in
            if next != nil {
                router.isSheetPresented = true
            } else if old != nil && router.isSheetPresented {
                router.noteDismissalInFlight()
            }
            syncModalCameraPause()
        }
        .onChange(of: router.activeCover, initial: true) { old, next in
            if next != nil {
                router.isCoverPresented = true
            } else if old != nil && router.isCoverPresented {
                router.noteDismissalInFlight()
            }
            syncModalCameraPause()
        }
        .onChange(of: router.pendingPresentation) { _, _ in
            syncModalCameraPause()
        }
        .onChange(of: router.isDismissing) { _, _ in
            syncModalCameraPause()
        }
        .onChange(of: isAudioOnlyCaptureActive) { _, active in
            if !active {
                showStopAudioCloseConfirm = false
            }
            syncModalCameraPause()
        }
        .onChange(of: isObjectOrRoomPlanActive) { _, _ in
            syncModalCameraPause()
        }
        .onChange(of: store.phase.isBusy) { _, _ in
            syncModalCameraPause()
        }
        .onChange(of: router.showOnboarding, initial: true) { _, _ in
            syncModalCameraPause()
        }
        .onChange(of: store.sessionOwner) { _, _ in
            syncModalCameraPause()
        }
        .onChange(of: store.didDiscoverGear) { _, _ in
            syncModalCameraPause()
        }
        .task {
            syncModalCameraPause()
        }
        .onChange(of: store.prompter.pendingCue) { _, cue in
            guard let cue else { return }
            defer { store.prompter.pendingCue = nil }
            if cue == "ride" && !store.isRideActive {
                store.rideDoorsOpen = false
                store.backend?.setPracticalLightActive(true, preset: store.setup.elevator.preset)
            } else if cue == "doors" && store.isRideActive {
                store.rideDoorsOpen = true
            }
        }
    }

    // MARK: - Sheet & Cover Builders

    @ViewBuilder
    private func sheetContent(_ sheet: ActiveSheet) -> some View {
        switch sheet {
        case .tools:
            ToolsMenuSheet(store: store, router: router)
                .presentationDetents(store.launch.tallSheet ? [.large] : [.fraction(0.76), .large])
                .presentationDragIndicator(.visible)
        case .audio:
            AudioSheetView(store: store, router: router, attachTarget: store.appendTarget) {
                if isAudioOnlyCaptureActive {
                    showStopAudioCloseConfirm = true
                } else {
                    router.activeSheet = nil
                }
            }
            .presentationDetents([.large])
            .presentationDragIndicator(isAudioOnlyCaptureActive ? .hidden : .visible)
            .interactiveDismissDisabled(isAudioOnlyCaptureActive)
            .confirmationDialog(
                "Stop audio capture?",
                isPresented: $showStopAudioCloseConfirm,
                titleVisibility: .visible
            ) {
                Button("Stop & Close", role: .destructive) {
                    stopActiveAudioOnlyCapture()
                    router.activeSheet = nil
                }
                Button("Keep Recording", role: .cancel) {}
            } message: {
                Text("Closing the Audio sheet will stop the active audio capture.")
            }
        case .acam:
            ACamSheetView(store: store, attachTarget: store.appendTarget) {
                router.activeSheet = nil
            }
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        case .flicker:
            FlickerSheetView(store: store) {
                router.activeSheet = nil
            }
            .presentationDetents(store.launch.tallSheet ? [.large] : [.fraction(0.76), .large])
            .presentationDragIndicator(.visible)
        case .calibration:
            CalibrationSheetView(
                store: store,
                onShowGrid: { router.openMarkers(checkerboard: true) },
                onClose: { router.activeSheet = nil }
            )
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        case .prompter:
            PrompterEditorSheet(store: store) {
                router.activeSheet = nil
            }
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        case .library:
            LibraryView(store: store, router: router)
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        case .inspector(let bundle, let tab):
            InspectorView(store: store, router: router, bundle: bundle, initialTab: tab) {
                router.activeSheet = nil
            }
            .presentationDetents([.large])
            .presentationDragIndicator(.hidden)
            .interactiveDismissDisabled()
        case .export(let bundle):
            ExportSheetView(store: store, router: router, bundle: bundle) {
                router.activeSheet = nil
            }
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        case .offload(let bundle):
            OffloadSheetView(store: store, selectedBundle: bundle) {
                router.activeSheet = nil
            }
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        case .settings:
            SettingsSheetView(store: store, router: router) {
                router.activeSheet = nil
            }
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        }
    }

    @ViewBuilder
    private func coverContent(_ cover: ActiveCover) -> some View {
        switch cover {
        case .slate:
            SmartSlateView(store: store) {
                router.activeCover = nil
            }
        case .markers(let checkerboard):
            TrackingMarkersView(store: store, startInCheckerboard: checkerboard) {
                router.activeCover = nil
            }
        case .ride:
            RideOverlayView(store: store, isEmbedded: false) {
                router.activeCover = nil
            }
        }
    }

    private func sheetMountsOwnToast(_ sheet: ActiveSheet) -> Bool {
        switch sheet {
        case .library, .export:
            true
        case .tools, .audio, .acam, .flicker, .calibration, .prompter, .inspector, .offload, .settings:
            false
        }
    }

    @ViewBuilder
    private var modalToastOverlay: some View {
        if let toast = store.statusToast, !toast.isEmpty {
            TimedToastView(message: toast) {
                withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
                    if store.statusToast == toast {
                        store.statusToast = nil
                    }
                }
            }
            .padding(.top, 52)
            .padding(.horizontal, 16)
            .transition(.opacity)
        }
    }

    // MARK: - Hardware Capture & Modal Pause

    private func stopActiveAudioOnlyCapture() {
        if store.roomTone.phase == .countdown || store.roomTone.phase == .recording {
            store.backend?.stopRoomTone(discard: false)
        }
        if store.isRecordingWildTrack {
            store.backend?.stopWildTrack()
        }
        if store.irSnapshot.phase == .armed || store.irSnapshot.phase == .capturing || store.irSnapshot.phase == .analyzing {
            store.backend?.cancelIRCapture()
        }
    }

    private func handleCameraCaptureEvent(_ event: AVCaptureEvent) {
        guard event.phase == .ended,
              canHandleHardwareCapture,
              !router.isSheetPresented,
              !router.isCoverPresented else { return }
        if router.isProDrawerOpen {
            router.closePro()
        }
        store.backend?.triggerPrimaryAction()
    }

    private func syncModalCameraPause() {
        guard let backend = store.backend else { return }
        let sheet = router.activeSheet
        let isCapturing = store.phase.isBusy || isAudioOnlyCaptureActive || isObjectOrRoomPlanActive
        let wantsPause = (sheet?.pausesCamera == true)
            || router.activeCover != nil
            || router.showOnboarding
        let shouldPause = wantsPause && !isCapturing
        let pendingPauses = (router.pendingSheet?.pausesCamera == true) || router.pendingCover != nil
        if shouldPause && !isCameraPausedForModal {
            let allowPassive = (sheet?.allowsPassiveCalibration ?? false)
                && router.activeCover == nil
                && !router.showOnboarding
            isCameraPausedForModal = true
            backend.pauseForModal(allowPassiveCalibration: allowPassive)
        } else if !shouldPause && isCameraPausedForModal && (!pendingPauses || isCapturing) {
            isCameraPausedForModal = false
            backend.resumeFromModal()
        }
    }
}