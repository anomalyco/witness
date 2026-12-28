import SwiftUI
import UIKit
import AVFoundation

// MARK: - App & Scene Delegates (iOS 26/27 effectiveGeometry + Orientation Lock)

final class WitnessAppDelegate: NSObject, UIApplicationDelegate {
    @MainActor static var orientationMask: UIInterfaceOrientationMask = [
        .portrait, .landscapeLeft, .landscapeRight
    ]
    @MainActor private static var isLocked = false
    @MainActor static var pendingLaunchOrientation: UIInterfaceOrientationMask?
    @MainActor private static var pendingOrientationDeadline: ContinuousClock.Instant?
    @MainActor private static var orientationRetryTask: Task<Void, Never>?
    @MainActor private static var pendingOrientationClearTask: Task<Void, Never>?

    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        let config = UISceneConfiguration(name: "Default Configuration", sessionRole: connectingSceneSession.role)
        config.delegateClass = WitnessSceneDelegate.self
        return config
    }

    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        MainActor.assumeIsolated {
            Self.orientationMask
        }
    }

    @MainActor
    static func setOrientationLocked(_ locked: Bool, current: UIInterfaceOrientation) {
        let target: UIInterfaceOrientationMask
        if locked {
            switch current {
            case .landscapeLeft: target = .landscapeLeft
            case .landscapeRight: target = .landscapeRight
            default: target = .portrait
            }
        } else {
            target = [.portrait, .landscapeLeft, .landscapeRight]
        }
        guard isLocked != locked || orientationMask != target else { return }
        isLocked = locked
        orientationMask = target
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            for window in scene.windows {
                window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
            }
        }
    }

    @MainActor
    static func mask(_ mask: UIInterfaceOrientationMask, contains orientation: UIInterfaceOrientation) -> Bool {
        switch orientation {
        case .portrait: return mask.contains(.portrait)
        case .portraitUpsideDown: return mask.contains(.portraitUpsideDown)
        case .landscapeLeft: return mask.contains(.landscapeLeft)
        case .landscapeRight: return mask.contains(.landscapeRight)
        case .unknown: return false
        @unknown default: return false
        }
    }

    /// Returns `false` while waiting for a pending programmatic orientation request to take effect,
    /// preventing `sceneDidBecomeActive` / `scenePhase == .active` from clobbering it back to portrait.
    @MainActor
    static func shouldAcceptSceneOrientation(_ orientation: UIInterfaceOrientation) -> Bool {
        guard let pending = pendingLaunchOrientation else { return true }
        if let deadline = pendingOrientationDeadline, ContinuousClock.now >= deadline {
            clearPendingOrientation()
            return true
        }
        if mask(pending, contains: orientation) {
            clearPendingOrientation()
            return true
        }
        return false
    }

    @MainActor
    private static func clearPendingOrientation() {
        pendingLaunchOrientation = nil
        pendingOrientationDeadline = nil
        pendingOrientationClearTask?.cancel()
        pendingOrientationClearTask = nil
    }

    @MainActor
    private static func clearPendingOrientationAndSync(scene: UIWindowScene? = nil) {
        clearPendingOrientation()
        if let ws = scene ?? WitnessSceneDelegate.activeScene ?? WT.activeWindowScene {
            let actual = ws.effectiveGeometry.interfaceOrientation
            if actual != .unknown {
                WitnessSceneDelegate.onOrientationChange?(actual)
            }
        }
    }

    @MainActor
    static func requestOrientation(_ mask: UIInterfaceOrientationMask) {
        orientationRetryTask?.cancel()
        orientationRetryTask = nil

        pendingLaunchOrientation = mask
        pendingOrientationDeadline = ContinuousClock.now + .seconds(2)
        pendingOrientationClearTask?.cancel()
        pendingOrientationClearTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            clearPendingOrientationAndSync()
        }

        if applyOrientationIfReady(mask) {
            return
        }

        orientationRetryTask = Task { @MainActor in
            for _ in 0..<15 {
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled else { return }
                if applyOrientationIfReady(mask) {
                    orientationRetryTask = nil
                    return
                }
            }
            if let scene = WT.activeWindowScene {
                performGeometryUpdate(mask, on: scene)
            }
            orientationRetryTask = nil
        }
    }

    @MainActor
    private static func applyOrientationIfReady(_ mask: UIInterfaceOrientationMask) -> Bool {
        guard let scene = WT.activeWindowScene, scene.activationState == .foregroundActive else {
            return false
        }
        performGeometryUpdate(mask, on: scene)
        return true
    }

    @MainActor
    private static func performGeometryUpdate(_ mask: UIInterfaceOrientationMask, on scene: UIWindowScene) {
        if !isLocked {
            orientationMask = [.portrait, .landscapeLeft, .landscapeRight]
        }
        for window in scene.windows {
            window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        }
        if Self.mask(mask, contains: scene.effectiveGeometry.interfaceOrientation) {
            clearPendingOrientation()
            return
        }
        let prefs = UIWindowScene.GeometryPreferences.iOS(interfaceOrientations: mask)
        scene.requestGeometryUpdate(prefs) { [weak scene] _ in
            Task { @MainActor in
                guard pendingLaunchOrientation == mask else { return }
                clearPendingOrientationAndSync(scene: scene)
            }
        }
    }
}

final class WitnessSceneDelegate: NSObject, UIWindowSceneDelegate {
    @MainActor static var onOrientationChange: ((UIInterfaceOrientation) -> Void)?
    @MainActor static weak var activeScene: UIWindowScene?

    @MainActor static var currentScreen: UIScreen? {
        activeScene?.screen ?? WT.activeScreen
    }

    @MainActor static var currentEDRHeadroom: CGFloat {
        max(1.0, currentScreen?.currentEDRHeadroom ?? 1.0)
    }

    func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions
    ) {
        guard let ws = scene as? UIWindowScene else { return }
        Self.activeScene = ws
        Self.publish(ws.effectiveGeometry.interfaceOrientation)
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        guard let ws = scene as? UIWindowScene else { return }
        Self.activeScene = ws
        Self.publish(ws.effectiveGeometry.interfaceOrientation)
    }

    func windowScene(
        _ windowScene: UIWindowScene,
        didUpdateEffectiveGeometry previousEffectiveGeometry: UIWindowScene.Geometry
    ) {
        Self.activeScene = windowScene
        let next = windowScene.effectiveGeometry.interfaceOrientation
        if next != previousEffectiveGeometry.interfaceOrientation {
            Self.publish(next)
        }
    }

    @MainActor
    private static func publish(_ orientation: UIInterfaceOrientation) {
        guard orientation != .unknown else { return }
        guard WitnessAppDelegate.shouldAcceptSceneOrientation(orientation) else { return }
        onOrientationChange?(orientation)
    }
}

// MARK: - Witness v2 App Entry Point

@main
struct WitnessApp: App {
    @UIApplicationDelegateAdaptor(WitnessAppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase

    @State private var store: WitnessStore
    @State private var router: WitnessRouter
    @State private var didBootstrap = false

    init() {
        let initialStore = WitnessStore()
        let initialRouter = WitnessRouter()
        #if targetEnvironment(simulator)
        initialStore.permissions.camera = initialStore.launch.refused ? .denied : .granted
        #else
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: initialStore.permissions.camera = .granted
        case .notDetermined: initialStore.permissions.camera = .undetermined
        default: initialStore.permissions.camera = .denied
        }
        #endif
        Self.configureInitialOnboarding(launch: initialStore.launch, router: initialRouter)
        Self.configureOpeningMode(initialStore)
        _store = State(initialValue: initialStore)
        _router = State(initialValue: initialRouter)
    }

    @MainActor
    private static func configureInitialOnboarding(launch: LaunchOptions, router: WitnessRouter) {
        let defaults = UserDefaults.standard
        #if DEBUG || targetEnvironment(simulator)
        if launch.fresh {
            defaults.removeObject(forKey: "witness_v2_started")
            defaults.removeObject(forKey: "started")
        }
        if let screen = launch.screen {
            let isWelcome = screen == "onboarding" || screen == "welcome"
            router.onboardingStep = OnboardingStep(launchArg: launch.tab)
            router.showOnboarding = isWelcome
            if !isWelcome { defaults.set(true, forKey: "witness_v2_started") }
            return
        }
        if launch.skipWelcome {
            defaults.set(true, forKey: "witness_v2_started")
            return
        }
        #endif
        if defaults.bool(forKey: "witness_v2_started") || defaults.bool(forKey: "started") {
            defaults.set(true, forKey: "witness_v2_started")
        } else {
            router.onboardingStep = .welcome
            router.showOnboarding = true
        }
    }

    /// Opens straight in the mode the person chose. This runs before the camera starts, so nothing
    /// switches on screen. Another camera needs no work here: its preset already carries it.
    @MainActor
    private static func configureOpeningMode(_ store: WitnessStore) {
        #if DEBUG || targetEnvironment(simulator)
        if store.launch.mode != nil || store.launch.setupMode != nil { return }
        #endif
        guard store.setupMode.openingMode == .scan else { return }
        store.mode = .scan
        store.scanSubmode = store.setupMode.openingScan(gear: store.gear) ?? .room
    }

    /// Moves off a scan type this iPhone cannot run, once its hardware is known.
    @MainActor
    private func settleScanType() {
        guard store.didDiscoverGear, !store.gear.supports(store.scanSubmode) else { return }
        if let scan = store.setupMode.openingScan(gear: store.gear) {
            store.backend?.selectScanSubmode(scan)
        } else if store.mode == .scan {
            store.backend?.selectViewfinderMode(.capture)
        }
    }
    var body: some Scene {
        WindowGroup {
            RootView(store: store, router: router)
                .preferredColorScheme(.dark)
                .tint(WT.ink)
                .onAppear {
                    bootstrapIfNeeded()
                }
                .onChange(of: scenePhase) { _, phase in
                    handleScenePhase(phase)
                }
                .onChange(of: store.didDiscoverGear) { _, _ in
                    settleScanType()
                }
                .onChange(of: store.shouldLockOrientation) { _, locked in
                    WitnessAppDelegate.setOrientationLocked(locked, current: router.interfaceOrientation)
                }
                .onChange(of: shouldDisableIdleTimer) { _, disable in
                    UIApplication.shared.isIdleTimerDisabled = disable
                }
                .onChange(of: store.phase) { _, _ in
                    UIApplication.shared.isIdleTimerDisabled = shouldDisableIdleTimer
                }
                .onChange(of: store.activeBundleName) { _, _ in
                    UIApplication.shared.isIdleTimerDisabled = shouldDisableIdleTimer
                }
                .onChange(of: isAudioOnlyCaptureActive) { _, _ in
                    UIApplication.shared.isIdleTimerDisabled = shouldDisableIdleTimer
                }
                .onChange(of: router.activeCover) { _, _ in
                    UIApplication.shared.isIdleTimerDisabled = shouldDisableIdleTimer
                }
                .onChange(of: router.activeSheet) { _, _ in
                    UIApplication.shared.isIdleTimerDisabled = shouldDisableIdleTimer
                }
                .onOpenURL { url in
                    handleOpenURL(url)
                }
        }
    }

    private var isAudioOnlyCaptureActive: Bool {
        store.roomTone.phase == .countdown
            || store.roomTone.phase == .recording
            || store.isRecordingWildTrack
            || store.irSnapshot.phase == .armed
            || store.irSnapshot.phase == .capturing
            || store.irSnapshot.phase == .analyzing
    }

    /// Keep the display awake ONLY while actively framing, recording, showing slate/markers/light, or offloading.
    private var shouldDisableIdleTimer: Bool {
        guard scenePhase != .background else { return false }
        if store.phase.isBusy || isAudioOnlyCaptureActive { return true }
        if let export = store.exportProgress, !export.isDone, export.errorMessage == nil { return true }
        if store.offload.isRunning || store.isRideActive { return true }
        if router.activeCover != nil { return true }
        if case .offload = router.activeSheet { return true }
        if router.showOnboarding || store.permissions.camera != .granted { return false }
        if let sheet = router.activeSheet, sheet.pausesCamera { return false }
        return true
    }

    @MainActor
    private func bootstrapIfNeeded() {
        guard !didBootstrap else { return }
        didBootstrap = true

        // Wire scene orientation updates and programmatic rotation requests.
        router.onRequestOrientation = { mask in
            WitnessAppDelegate.requestOrientation(mask)
        }
        WitnessSceneDelegate.onOrientationChange = { [weak store, weak router] orientation in
            guard let store, let router else { return }
            router.interfaceOrientation = orientation
            router.isLandscape = orientation.isLandscape
            store.backend?.setInterfaceOrientation(orientation)
        }
        if let ws = WT.activeWindowScene {
            let o = ws.effectiveGeometry.interfaceOrientation
            if o != .unknown {
                router.interfaceOrientation = o
                router.isLandscape = o.isLandscape
                store.interfaceOrientation = o
            }
        }

        let launch = store.launch

        // Start the capture backend.
        let backend = makeWitnessBackend(store: store)
        store.backend = backend
        backend.start(launch: launch)
        if router.interfaceOrientation != .unknown {
            backend.setInterfaceOrientation(router.interfaceOrientation)
        }

        ScreenBrightnessGuard.recoverIfNeeded()
        UIApplication.shared.isIdleTimerDisabled = shouldDisableIdleTimer

        #if DEBUG || targetEnvironment(simulator)
        // Apply launch options once, after the backend has started.
        Task { @MainActor in
            await applyLaunchOptions(launch, backend: backend)
        }
        #endif
    }

    @MainActor
    private func handleScenePhase(_ phase: ScenePhase) {
        switch phase {
        case .active:
            if let ws = WT.activeWindowScene {
                let o = ws.effectiveGeometry.interfaceOrientation
                if o != .unknown, WitnessAppDelegate.shouldAcceptSceneOrientation(o) {
                    router.interfaceOrientation = o
                    router.isLandscape = o.isLandscape
                    store.backend?.setInterfaceOrientation(o)
                }
            }
            ScreenBrightnessGuard.recoverIfNeeded()
            store.backend?.enterForeground()
            store.backend?.refreshPermissions()
            UIApplication.shared.isIdleTimerDisabled = shouldDisableIdleTimer
        case .inactive:
            break
        case .background:
            UIApplication.shared.isIdleTimerDisabled = false
            store.backend?.enterBackground()
        @unknown default:
            break
        }
    }

    @MainActor
    private func handleOpenURL(_ url: URL) {
        bootstrapIfNeeded()
        let ext = url.pathExtension.lowercased()
        let accessing = url.startAccessingSecurityScopedResource()
        if ext == "cube" {
            Task { @MainActor in
                defer { if accessing { url.stopAccessingSecurityScopedResource() } }
                do {
                    if let item = try await store.backend?.importLUT(from: url) {
                        store.backend?.selectLUT(filename: item.filename)
                        WT.hapticNotify(.success)
                        store.showToast("Imported \(item.title)")
                    }
                } catch {
                    WT.hapticNotify(.error)
                    store.showToast(error.localizedDescription)
                }
            }
        } else if ext == "witness" {
            Task { @MainActor in
                defer { if accessing { url.stopAccessingSecurityScopedResource() } }
                if let bundle = await store.backend?.importExternalBundle(from: url) {
                    if store.phase.isBusy || isAudioOnlyCaptureActive {
                        WT.hapticNotify(.success)
                        store.showToast("Imported \(bundle.name) to Library")
                    } else {
                        if store.permissions.camera == .granted {
                            router.showOnboarding = false
                        }
                        router.openInspector(bundle)
                    }
                } else {
                    store.showToast("Couldn't open .witness bundle")
                }
            }
        } else if accessing {
            url.stopAccessingSecurityScopedResource()
        }
    }

    // MARK: - Launch Options (Debug and Simulator only)

    #if DEBUG || targetEnvironment(simulator)
    @MainActor
    private func applyLaunchOptions(_ launch: LaunchOptions, backend: any WitnessBackend) async {
        // Orientation first so layout settles into the requested geometry.
        if let ori = launch.orientation?.lowercased() {
            switch ori {
            case "landscapeleft", "left":
                router.interfaceOrientation = .landscapeLeft
                router.isLandscape = true
                backend.setInterfaceOrientation(.landscapeLeft)
                WitnessAppDelegate.requestOrientation(.landscapeLeft)
            case "landscaperight", "right", "landscape":
                router.interfaceOrientation = .landscapeRight
                router.isLandscape = true
                backend.setInterfaceOrientation(.landscapeRight)
                WitnessAppDelegate.requestOrientation(.landscapeRight)
            case "portrait":
                router.interfaceOrientation = .portrait
                router.isLandscape = false
                backend.setInterfaceOrientation(.portrait)
                WitnessAppDelegate.requestOrientation(.portrait)
            default:
                break
            }
        }

        if launch.refused {
            store.permissions.camera = .denied
        }

        // The setup comes first, so `-mode` and `-submode` can still override where it opens.
        if let setup = launch.setupMode {
            backend.applySetupMode(setup)
        }

        if let front = launch.front {
            backend.setFrontCamera(front)
        }

        if let mode = launch.mode {
            backend.selectMode(mode)
        }

        if let sub = launch.submode {
            applySubmode(sub, backend: backend)
        }

        // Monitoring look, frame guide, and overlays.
        if launch.lut != nil || launch.frameGuide != nil || !launch.overlays.isEmpty {
            store.updateSetup { s in
                if let lut = launch.lut { s.screen.look = lut }
                let ov = launch.overlays
                if !ov.isEmpty {
                    // Reset overlay flags first so `-overlay none` or a subsequent `-overlay pip`
                    // never leaves stale overlays enabled from an earlier launch.
                    s.screen.falseColor = false
                    s.screen.burnt = false
                    s.screen.sharp = false
                    s.screen.scope = .off
                    s.screen.frame = .none
                    s.screen.safeAreas = false
                    s.screen.grid = false
                    s.screen.crosshair = false
                    s.screen.level = false
                    s.screen.pip = false
                    s.screen.showTimecode = false
                    s.scan.showConfidence = false
                }
                if let fg = launch.frameGuide { s.screen.frame = fg }
                if !ov.isEmpty && !ov.contains("none") && !ov.contains("off") {
                    let all = ov.contains("all")
                    if all || ov.contains("falsecolor") || ov.contains("false_color") {
                        s.screen.falseColor = !all || ov.contains("falsecolor") || ov.contains("false_color")
                    }
                    if all || ov.contains("zebras") || ov.contains("zebra") || ov.contains("burnt") {
                        s.screen.burnt = true
                    }
                    if all || ov.contains("peaking") || ov.contains("sharp") {
                        s.screen.sharp = true
                    }
                    if ov.contains("histogram") || ov.contains("hist") {
                        s.screen.scope = .histogram
                    } else if ov.contains("parade") || ov.contains("rgb") {
                        s.screen.scope = .parade
                    } else if all || ov.contains("waveform") || ov.contains("wfm") {
                        s.screen.scope = .waveform
                    }
                    if all || ov.contains("guides") || ov.contains("guide") {
                        if s.screen.frame == .none { s.screen.frame = .scope }
                    }
                    if all || ov.contains("safe") || ov.contains("safeareas") { s.screen.safeAreas = true }
                    if all || ov.contains("grid") || ov.contains("thirds") { s.screen.grid = true }
                    if all || ov.contains("crosshair") { s.screen.crosshair = true }
                    if all || ov.contains("level") || ov.contains("horizon") { s.screen.level = true }
                    if all || ov.contains("pip") { s.screen.pip = true }
                    if ov.contains("timecode") || ov.contains("tc") { s.screen.showTimecode = true }
                    if ov.contains("confidence") || ov.contains("depth") { s.scan.showConfidence = true }
                }
            }
        }

        // Seed demo bundles / refresh library before opening library, inspector, or export.
        let screen = launch.screen?.lowercased()
        let waitsForLibrary = screen == "library" || screen == "recordings"
            || screen == "inspector" || screen == "detail" || screen == "result"
            || screen == "export" || screen == "files"
        let needsLibrary = launch.seedDemo || waitsForLibrary || screen == "offload" || screen == "wifi"
        if launch.seedDemo {
            await backend.seedDemoBundlesIfNeeded(force: false)
        }
        if needsLibrary {
            await backend.refreshLibrary()
            if waitsForLibrary {
                for _ in 0..<40 where store.isLoadingLibrary || (launch.seedDemo && store.recordings.isEmpty) {
                    try? await Task.sleep(for: .milliseconds(150))
                    if !store.isLoadingLibrary && launch.seedDemo && store.recordings.isEmpty {
                        await backend.refreshLibrary()
                    }
                }
            }
        }

        // Brief settle for window scene presentation & orientation update.
        if launch.orientation != nil || screen != nil {
            try? await Task.sleep(for: .milliseconds(180))
        }

        if let screen {
            let targetBundle: RecordingBundle? = {
                guard !store.recordings.isEmpty else { return nil }
                let idx = min(max(0, launch.inspectorIndex), store.recordings.count - 1)
                return store.recordings[idx]
            }()

            switch screen {
            case "main", "viewfinder", "camera":
                router.dismissAll()
            case "onboarding", "welcome":
                router.onboardingStep = OnboardingStep(launchArg: launch.tab)
                router.showOnboarding = true
            case "controls", "pro":
                let page: ControlsPage? = (screen == "pro" || launch.tab == "pro") ? .pro : nil
                router.openControls(page, tall: launch.tallSheet)
            case "tools":
                router.openSheet(.tools)
            case "audio", "sound":
                if let t = launch.tab { applySubmode(t, backend: backend) }
                router.openSheet(.audio)
            case "slate":
                router.openCover(.slate)
            case "markers", "tracking":
                let isGrid = launch.tab == "grid" || launch.tab == "checkerboard"
                if let t = launch.tab, let st = TrackingMarkerConfig.Style(rawValue: t) {
                    store.trackingMarkers.style = st
                }
                router.openMarkers(checkerboard: isGrid)
            case "ride", "light", "practical":
                if let t = launch.tab, ["elevator", "tv", "siren", "fire", "warm", "cool"].contains(t) {
                    store.updateSetup { $0.elevator.preset = t }
                }
                router.openCover(.ride)
            case "ruler", "survey":
                backend.setSurveyActive(true)
            case "flicker":
                router.openSheet(.flicker)
            case "acam", "a-cam":
                router.openSheet(.acam)
            case "calibration", "cal", "lenses":
                router.openSheet(.calibration)
            case "prompter", "script":
                if launch.tab == "overlay" {
                    store.updateSetup { $0.script.on = true }
                } else {
                    router.openSheet(.prompter)
                }
            case "doitall":
                backend.selectMode(.doItAll)
                backend.startDoItAll()
            case "library", "recordings":
                UserDefaults.standard.set(launch.tab == "list", forKey: WitnessRouter.libraryListKey)
                router.openLibrary()
            case "inspector", "detail", "result":
                if let b = targetBundle {
                    router.openInspector(b, tab: InspectorTab(launchArg: launch.tab))
                } else {
                    router.openLibrary()
                }
            case "files":
                if let b = targetBundle {
                    router.openFiles(b)
                } else {
                    router.openLibrary()
                }
            case "export":
                router.openLibrary()
                if let b = targetBundle {
                    try? await Task.sleep(for: .milliseconds(650))
                    router.openExport(b, expanded: launch.tab == "more")
                }
            case "offload", "wifi":
                // Always the off state, presented over the Library like the real user path.
                router.openLibrary()
                try? await Task.sleep(for: .milliseconds(650))
                router.openOffload(targetBundle)
            case "settings":
                router.openSettings(launch.tab == "advanced" ? .advanced : nil)
            default:
                break
            }
        }

        if launch.startRecording && !store.phase.isActivelyRecording && !router.showOnboarding {
            try? await Task.sleep(for: .milliseconds(250))
            backend.triggerPrimaryAction()
        }
    }

    @MainActor
    private func applySubmode(_ raw: String, backend: any WitnessBackend) {
        if let s = ScanSubmode(rawValue: raw) { backend.selectScanSubmode(s); return }
        if let h = HDRISubmode(rawValue: raw) { backend.selectHDRISubmode(h); return }
        if let a = AudioSubmode(rawValue: raw) { backend.selectAudioSubmode(a); return }
        switch raw {
        case "cleanplate", "clean_plate", "plate": backend.selectHDRISubmode(.cleanPlate)
        case "360", "hdri": backend.selectHDRISubmode(.probe)
        case "ball", "charts": backend.selectHDRISubmode(.chart)
        case "room_tone", "tone": backend.selectAudioSubmode(.roomTone)
        case "wildtrack", "wild_track": backend.selectAudioSubmode(.wild)
        case "clap", "sweep": backend.selectAudioSubmode(.ir)
        case "mics", "mic", "mixer": backend.selectAudioSubmode(.console)
        case "roomplan": backend.selectScanSubmode(.room)
        case "mesh": backend.selectScanSubmode(.lidar)
        case "obj": backend.selectScanSubmode(.object)
        default: break
        }
    }
    #endif
}
