import SwiftUI
import UIKit
import AVFoundation
import Metal
import CoreVideo
import Observation
import os

// MARK: - Navigation & Tab Enums

enum ProDrawerTab: String, CaseIterable, Identifiable, Sendable {
    case camera, exposure, monitor, audio, scan, files

    var id: String { rawValue }
    var label: String {
        switch self {
        case .camera: "Camera"
        case .exposure: "Exposure"
        case .monitor: "Monitor"
        case .audio: "Audio"
        case .scan: "Scan & HDRI"
        case .files: "Presets & Files"
        }
    }
    var shortLabel: String {
        switch self {
        case .camera: "Camera"
        case .exposure: "Exposure"
        case .monitor: "Monitor"
        case .audio: "Audio"
        case .scan: "Scan"
        case .files: "Files"
        }
    }
    var symbol: String {
        switch self {
        case .camera: "camera"
        case .exposure: "sun.max"
        case .monitor: "eye"
        case .audio: "waveform"
        case .scan: "cube"
        case .files: "folder"
        }
    }

    init?(launchArg: String?) {
        guard let raw = launchArg?.lowercased() else { return nil }
        switch raw {
        case "camera", "cam", "format", "video": self = .camera
        case "exposure", "exp", "light", "wb", "focus": self = .exposure
        case "monitor", "mon", "screen", "lut", "look", "scopes": self = .monitor
        case "audio", "sound", "mic", "mics": self = .audio
        case "scan", "hdri", "lidar", "doitall": self = .scan
        case "files", "presets", "ways", "storage", "script", "ride": self = .files
        default: return nil
        }
    }
}

enum InspectorTab: String, CaseIterable, Identifiable, Sendable {
    case split, video, space, depth, audio, data

    var id: String { rawValue }
    var label: String {
        switch self {
        case .split: "Split"
        case .video: "Video"
        case .space: "3D"
        case .depth: "Depth"
        case .audio: "Audio"
        case .data: "Data"
        }
    }

    init?(launchArg: String?) {
        guard let raw = launchArg?.lowercased() else { return nil }
        switch raw {
        case "split": self = .split
        case "video", "play", "player": self = .video
        case "3d", "space", "mesh", "room": self = .space
        case "depth", "lidar": self = .depth
        case "audio", "sound", "wave": self = .audio
        case "data", "info", "meta", "metadata", "health", "drops": self = .data
        default: return nil
        }
    }
}

enum SpaceShadingMode: String, CaseIterable, Identifiable, Sendable {
    case clay, color, classes, wire

    var id: String { rawValue }
    var label: String {
        switch self {
        case .clay: "Clay"
        case .color: "Color"
        case .classes: "Classes"
        case .wire: "Wire"
        }
    }
}

enum ActiveSheet: Identifiable, Equatable {
    case tools
    case audio
    case acam
    case flicker
    case calibration
    case prompter
    case library
    case inspector(RecordingBundle, InspectorTab?)
    case export(RecordingBundle)
    case offload(RecordingBundle?)
    case settings

    var id: String {
        switch self {
        case .tools: "tools"
        case .audio: "audio"
        case .acam: "acam"
        case .flicker: "flicker"
        case .calibration: "calibration"
        case .prompter: "prompter"
        case .library: "library"
        case .inspector(let b, let t): "inspector_\(b.id)_\(t?.rawValue ?? "")"
        case .export(let b): "export_\(b.id)"
        case .offload(let b): "offload_\(b?.id ?? "all")"
        case .settings: "settings"
        }
    }

    /// Sheets that should pause the live camera session while presented.
    var pausesCamera: Bool {
        switch self {
        case .library, .inspector, .export, .offload, .settings:
            true
        case .tools, .audio, .acam, .flicker, .calibration, .prompter:
            false
        }
    }

    var allowsPassiveCalibration: Bool {
        switch self {
        case .library, .settings: true
        default: false
        }
    }
}

enum ActiveCover: Identifiable, Equatable {
    case slate
    case markers(checkerboard: Bool)
    case ride

    var id: String {
        switch self {
        case .slate: "slate"
        case .markers(let cb): cb ? "markers_grid" : "markers"
        case .ride: "ride"
        }
    }
}

/// Queued modal presentation serialized behind an in-flight sheet, portrait Pro drawer, or cover dismissal.
enum PendingPresentation: Equatable {
    case sheet(ActiveSheet)
    case cover(ActiveCover)
    case pro(ProDrawerTab?, tall: Bool = false)
}

/// Centralized UI navigation and presentation coordinator.
@MainActor
@Observable
final class WitnessRouter {
    var isProDrawerOpen: Bool = false
    var proTab: ProDrawerTab = .camera
    var proDetent: PresentationDetent = .medium
    var activeSheet: ActiveSheet?
    var activeCover: ActiveCover?
    var showOnboarding: Bool = false
    var onboardingStep: Int = 0
    var inspectorTab: InspectorTab = .split
    var interfaceOrientation: UIInterfaceOrientation = .portrait
    var isLandscape: Bool = false {
        didSet {
            // Avoid colliding a portrait Pro sheet with an open/dismissing modal when rotating from landscape.
            if oldValue && !isLandscape && isProDrawerOpen &&
                (activeSheet != nil || activeCover != nil || isSheetPresented || isCoverPresented || isDismissing) {
                isProDrawerOpen = false
            }
        }
    }
    var pendingPresentation: PendingPresentation?
    private(set) var isDismissing: Bool = false

    // Shared audio-stage state (used by AudioModeStageView & ShutterDockView).
    var audioAttachToLast: Bool = false
    var wildNoteDraft: String = ""
    var selectedIRMethod: IRSnapshot.Method = .clap

    /// Tracks whether each SwiftUI modal presenter in `RootView` is actually active so transitions
    /// never wait on an `onDismiss` that will not fire (e.g. dock-only, onboarding, or camera denied).
    @ObservationIgnored var isPortraitProPresented: Bool = false
    @ObservationIgnored var isSheetPresented: Bool = false
    @ObservationIgnored var isCoverPresented: Bool = false
    @ObservationIgnored private var dismissWatchdogTask: Task<Void, Never>?
    @ObservationIgnored var onRequestOrientation: ((UIInterfaceOrientationMask) -> Void)?
    @ObservationIgnored let scopeBox = ScopeDataBox()

    var pendingSheet: ActiveSheet? {
        get {
            if case .sheet(let sheet) = pendingPresentation { return sheet }
            return nil
        }
        set {
            if let newValue {
                pendingPresentation = .sheet(newValue)
            } else if case .sheet = pendingPresentation {
                pendingPresentation = nil
            }
        }
    }

    var pendingCover: ActiveCover? {
        get {
            if case .cover(let cover) = pendingPresentation { return cover }
            return nil
        }
        set {
            if let newValue {
                pendingPresentation = .cover(newValue)
            } else if case .cover = pendingPresentation {
                pendingPresentation = nil
            }
        }
    }

    /// True when the phone is rotated such that the Dynamic Island sits on the right (`landscapeLeft`).
    var isLandscapeLeft: Bool {
        isLandscape && interfaceOrientation == .landscapeLeft
    }

    /// True when any modal sheet or full-screen cover is open (excluding the docked/medium ProDrawer).
    var hasBlockingModal: Bool {
        activeSheet != nil || activeCover != nil || showOnboarding
    }

    func openPro(_ tab: ProDrawerTab? = nil, tall: Bool = false) {
        if let tab { proTab = tab }
        proDetent = tall ? .large : .medium
        if isDismissing {
            pendingPresentation = .pro(tab, tall: tall)
            return
        }
        if isSheetPresented || isCoverPresented {
            pendingPresentation = .pro(tab, tall: tall)
            activeSheet = nil
            activeCover = nil
            beginDismissing()
            return
        }
        pendingPresentation = nil
        activeSheet = nil
        activeCover = nil
        isProDrawerOpen = true
    }

    func closePro() {
        if case .pro = pendingPresentation {
            pendingPresentation = nil
        }
        guard isProDrawerOpen else { return }
        isProDrawerOpen = false
        if isPortraitProPresented {
            beginDismissing()
        }
    }

    func togglePro(_ tab: ProDrawerTab? = nil) {
        if isProDrawerOpen && (tab == nil || tab == proTab) {
            closePro()
        } else {
            openPro(tab)
        }
    }

    func openSheet(_ sheet: ActiveSheet) {
        if activeSheet == sheet && !isDismissing {
            pendingPresentation = nil
            return
        }
        if !isLandscape {
            isProDrawerOpen = false
        }
        if isDismissing {
            pendingPresentation = .sheet(sheet)
            return
        }
        if isPortraitProPresented || isSheetPresented || isCoverPresented {
            pendingPresentation = .sheet(sheet)
            activeSheet = nil
            activeCover = nil
            beginDismissing()
            return
        }
        pendingPresentation = nil
        activeCover = nil
        activeSheet = sheet
    }

    func openCover(_ cover: ActiveCover) {
        if activeCover == cover && !isDismissing {
            pendingPresentation = nil
            return
        }
        isProDrawerOpen = false
        if isDismissing {
            pendingPresentation = .cover(cover)
            return
        }
        if isPortraitProPresented || isSheetPresented || isCoverPresented {
            pendingPresentation = .cover(cover)
            activeSheet = nil
            activeCover = nil
            beginDismissing()
            return
        }
        pendingPresentation = nil
        activeSheet = nil
        activeCover = cover
    }

    func noteDismissalInFlight() {
        guard isPortraitProPresented || isSheetPresented || isCoverPresented else { return }
        beginDismissing()
    }

    func handleSheetDismissed() {
        guard !isPortraitProPresented && !isSheetPresented && !isCoverPresented else {
            return
        }
        cancelDismissWatchdog()
        isDismissing = false
        guard activeSheet == nil && activeCover == nil else { return }
        guard let next = pendingPresentation else { return }
        pendingPresentation = nil
        switch next {
        case .cover(let cover):
            isProDrawerOpen = false
            activeCover = cover
        case .sheet(let sheet):
            if !isLandscape { isProDrawerOpen = false }
            activeSheet = sheet
        case .pro(let tab, let tall):
            if let tab { proTab = tab }
            proDetent = tall ? .large : .medium
            isProDrawerOpen = true
        }
    }

    func openLibrary() {
        openSheet(.library)
    }

    func openInspector(_ bundle: RecordingBundle, tab: InspectorTab? = nil) {
        if let tab { inspectorTab = tab }
        openSheet(.inspector(bundle, tab))
    }

    func openExport(_ bundle: RecordingBundle) {
        openSheet(.export(bundle))
    }

    func openOffload(_ bundle: RecordingBundle? = nil) {
        openSheet(.offload(bundle))
    }

    func openMarkers(checkerboard: Bool = false) {
        openCover(.markers(checkerboard: checkerboard))
    }

    func dismissAll() {
        pendingPresentation = nil
        let hadPresented = isPortraitProPresented || isSheetPresented || isCoverPresented
        activeSheet = nil
        activeCover = nil
        isProDrawerOpen = false
        if hadPresented {
            beginDismissing()
        } else {
            cancelDismissWatchdog()
            isDismissing = false
        }
    }

    func requestOrientation(_ mask: UIInterfaceOrientationMask) {
        onRequestOrientation?(mask)
    }

    private func beginDismissing() {
        isDismissing = true
        dismissWatchdogTask?.cancel()
        // Safety fallback in case UIKit/SwiftUI drops an `onDismiss` callback during rotation or teardown.
        dismissWatchdogTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled, let self, self.isDismissing else { return }
            if self.activeSheet == nil { self.isSheetPresented = false }
            if self.activeCover == nil { self.isCoverPresented = false }
            self.isPortraitProPresented = false
            self.handleSheetDismissed()
        }
    }

    private func cancelDismissWatchdog() {
        dismissWatchdogTask?.cancel()
        dismissWatchdogTask = nil
    }
}

// MARK: - GPU Scope Data Mailbox (zero CPU pixel readback; compact histogram/waveform bins)

struct ScopeSnapshot: Sendable {
    static let bins = 128
    static let waveWidth = 128
    static let waveHeight = 64

    var version: UInt64 = 0
    var mode: Setup.Screen.Scope = .off
    /// 128 bins each (R, G, B, Luma).
    var histR: [UInt32] = []
    var histG: [UInt32] = []
    var histB: [UInt32] = []
    var histL: [UInt32] = []
    /// Row-major `waveWidth * waveHeight` (y = 0 is 0 IRE bottom, y = 63 is 100 IRE top).
    var waveL: [UInt16] = []
    var waveR: [UInt16] = []
    var waveG: [UInt16] = []
    var waveB: [UInt16] = []
    var maxHist: UInt32 = 1
    var maxWave: UInt16 = 1
}

final class ScopeDataBox: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: ScopeSnapshot())
    func push(_ snapshot: ScopeSnapshot) {
        lock.withLock {
            guard snapshot.version > $0.version else { return }
            $0 = snapshot
        }
    }
    func latest() -> ScopeSnapshot {
        lock.withLock { $0 }
    }
    func clear() {
        lock.withLock {
            var empty = ScopeSnapshot()
            empty.version = $0.version
            empty.mode = .off
            $0 = empty
        }
    }
}

// MARK: - Live Synced Video Frame for 3D Camera Frustum

final class SpaceVideoGlimpse: @unchecked Sendable {
    let output: AVPlayerItemVideoOutput
    private let lock = NSLock()
    private var _isComposedUpright: Bool = false
    private var _texture: MTLTexture?
    private var _textureSize: CGSize = .zero
    private var _generation: UInt64 = 0
    private var cache: CVMetalTextureCache?
    private var kept: CVMetalTexture?
    private var framesSinceFlush: Int = 0

    /// True when the `AVPlayerItem` has a `videoComposition` that already rotates frames upright.
    var isComposedUpright: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _isComposedUpright
        }
        set {
            lock.lock()
            _isComposedUpright = newValue
            lock.unlock()
        }
    }

    var texture: MTLTexture? {
        lock.lock()
        defer { lock.unlock() }
        return _texture
    }

    var textureSize: CGSize {
        lock.lock()
        defer { lock.unlock() }
        return _textureSize
    }

    /// Monotonic counter incremented on every `reset()` so `SpaceView` detects look/item swaps while paused.
    var generation: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return _generation
    }

    init() {
        output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ])
    }

    func reset() {
        lock.lock()
        kept = nil
        _texture = nil
        _textureSize = .zero
        _generation &+= 1
        framesSinceFlush = 0
        if let cache {
            CVMetalTextureCacheFlush(cache, 0)
        }
        lock.unlock()
    }

    /// Pulls the latest decoded frame for the current host time (or explicit `itemTime` while scrubbing).
    @discardableResult
    func refresh(device: MTLDevice, explicitTime: CMTime? = nil) -> MTLTexture? {
        lock.lock()
        defer { lock.unlock() }
        let t = explicitTime ?? output.itemTime(forHostTime: CACurrentMediaTime())
        guard t.isValid, t.isNumeric else { return _texture }
        if output.hasNewPixelBuffer(forItemTime: t),
           let pb = output.copyPixelBuffer(forItemTime: t, itemTimeForDisplay: nil) {
            if cache == nil {
                CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
            }
            if let cache {
                let w = CVPixelBufferGetWidth(pb)
                let h = CVPixelBufferGetHeight(pb)
                var cvTex: CVMetalTexture?
                if CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, .bgra8Unorm, w, h, 0, &cvTex) == kCVReturnSuccess,
                   let cvTex,
                   let mtl = CVMetalTextureGetTexture(cvTex) {
                    kept = cvTex
                    _texture = mtl
                    _textureSize = CGSize(width: w, height: h)
                    framesSinceFlush += 1
                    if framesSinceFlush >= 60 {
                        framesSinceFlush = 0
                        CVMetalTextureCacheFlush(cache, 0)
                    }
                }
            }
        }
        return _texture
    }
}

// MARK: - Viewfinder Render Config & Aspect-Fit Geometry

struct ViewfinderRenderConfig: Equatable, Sendable {
    enum ContentMode: Equatable, Sendable { case fit, fill }

    var isSecondary: Bool = false
    var isPiP: Bool = false
    var isSimulated: Bool = false
    var contentMode: ContentMode = .fit
    var mode: CaptureMode = .take
    var scanSubmode: ScanSubmode = .lidar
    var hdriSubmode: HDRISubmode = .probe
    var isFront: Bool = false
    var colour: Setup.Colour = .log2
    var look: Setup.Screen.PreviewLook = .rec709
    var falseColor: Bool = false
    var zebras: Bool = false
    var zebraThreshold: Float = 0.95
    var zebraRGB: Bool = true
    var peaking: Bool = false
    var peakingSensitivity: Float = 0.5
    var peakingColor: Setup.Screen.PeakingColor = .green
    var showConfidence: Bool = false
    var scope: Setup.Screen.Scope = .off
    var evBias: Float = 0
    var iso: Float = 200
    var shutterSeconds: Float = 1.0 / 60.0
    var kelvin: Float = 5600
    var tint: Float = 0
    var aperture: Float = 1.6
    var manualExposure: Bool = false
    var manualWB: Bool = false
    var lensName: String = "wide"
    var hdriAzimuthDeg: Float = 0
    var hdriElevationDeg: Float = 0
    var reduceMotion: Bool = false
    var activePreviewAspect: CGFloat = 16.0 / 9.0
    var interfaceOrientation: UIInterfaceOrientation = .portrait
    var isPaused: Bool = false
    /// Keeps the last presented CAMetalLayer drawable on screen (without retaining any CVPixelBuffer)
    /// while a mode/camera switch is in flight so SwiftUI can blur it instead of flashing black.
    var holdLastFrame: Bool = false

    /// Cinema monitoring overlays (false color, zebras, peaking, frame guides, safe areas, scopes)
    /// are suppressed in Scan, HDRI, and AR Survey modes so they never collide with capture guides.
    @MainActor
    static func suppressesCinemaOverlays(store: WitnessStore) -> Bool {
        if store.survey.active { return true }
        if store.mode == .scan || store.mode == .hdri { return true }
        if store.mode == .doItAll, store.doItAll.active,
           store.doItAll.current == .scan || store.doItAll.current == .hdri {
            return true
        }
        return false
    }

    @MainActor
    static func from(
        store: WitnessStore,
        isSecondary: Bool = false,
        contentMode: ContentMode = .fit,
        reduceMotion: Bool,
        isPaused: Bool = false
    ) -> ViewfinderRenderConfig {
        let s = store.setup
        let cam = isSecondary ? (s.beside ? s.face : s.room) : store.activeCamera
        // Populate exposure/WB/HDRI-angle fields only when simulated (and manual when applicable)
        // so real-hardware auto-exposure telemetry never triggers redundant `configChanged` renders.
        let isSim = store.isSimulated
        let manualExp = isSim && s.light.way == .hand
        let manualWB = isSim && s.light.whiteByHand
        let evBias: Float = (isSim && !manualExp) ? Float(s.light.evBias) : 0
        let shutter: Float = manualExp ? Float(s.light.seconds(cam.fps)) : (1.0 / 60.0)
        let iso: Float = manualExp ? Float(s.light.iso) : 200
        let aperture: Float = manualExp ? Float(s.light.aperture > 0 ? s.light.aperture : store.reading.aperture) : 1.6
        let kelvin: Float = manualWB ? Float(s.light.kelvin) : 5600
        let tint: Float = manualWB ? Float(s.light.tint) : 0
        let hdriAz: Float = isSim ? Float(store.hdriProgress.currentAzimuthDeg) : 0
        let hdriEl: Float = isSim ? Float(store.hdriProgress.currentElevationDeg) : 0
        let previewAspect: CGFloat = (!isSecondary && cam.width > 0 && cam.height > 0 && cam.width < cam.height && store.activePreviewAspect >= 1.0)
            ? (CGFloat(cam.width) / CGFloat(cam.height))
            : store.activePreviewAspect
        let showScanDepth = !isSecondary && (
            (store.phase == .scanning && !(store.mode == .scan && store.scanSubmode == .face)) ||
            (store.mode == .take && s.what == .scan && s.scan.showConfidence) ||
            (store.mode == .scan && store.scanSubmode == .lidar && s.scan.showConfidence) ||
            (store.mode == .doItAll && store.doItAll.active && store.doItAll.current == .scan && s.scan.showConfidence)
        )
        let suppressCinema = isSecondary || suppressesCinemaOverlays(store: store)
        return ViewfinderRenderConfig(
            isSecondary: isSecondary,
            isSimulated: isSim,
            contentMode: contentMode,
            mode: store.mode,
            scanSubmode: store.scanSubmode,
            hdriSubmode: store.hdriSubmode,
            isFront: isSecondary ? (s.beside && !s.screen.me) : (s.beside ? s.screen.me : store.isFront),
            colour: cam.colour,
            look: s.screen.look,
            falseColor: suppressCinema ? false : s.screen.falseColor,
            zebras: suppressCinema ? false : s.screen.burnt,
            zebraThreshold: Float(s.screen.zebraThreshold),
            zebraRGB: s.screen.zebraRGB,
            peaking: suppressCinema ? false : s.screen.sharp,
            peakingSensitivity: Float(s.screen.peakingSensitivity),
            peakingColor: s.screen.peakingColor,
            showConfidence: showScanDepth,
            scope: suppressCinema ? .off : s.screen.scope,
            evBias: evBias,
            iso: iso,
            shutterSeconds: shutter,
            kelvin: kelvin,
            tint: tint,
            aperture: aperture,
            manualExposure: manualExp,
            manualWB: manualWB,
            lensName: cam.lens,
            hdriAzimuthDeg: hdriAz,
            hdriElevationDeg: hdriEl,
            reduceMotion: reduceMotion,
            activePreviewAspect: previewAspect,
            interfaceOrientation: store.interfaceOrientation,
            isPaused: isPaused
        )
    }
}

enum ViewfinderGeometry {
    /// Returns the upright width/height aspect ratio for the current UI orientation.
    /// Respects explicit portrait formats (e.g. `w < h`) as well as rotated landscape sensors (16:9, 4:3).
    static func displayAspect(rawAspect: CGFloat, isLandscape: Bool, camera: Setup.Camera? = nil) -> CGFloat {
        if let camera, camera.width > 0, camera.height > 0, camera.width < camera.height {
            if rawAspect.isFinite, rawAspect > 0.1, rawAspect < 1.0 {
                return rawAspect
            }
            return CGFloat(camera.width) / CGFloat(camera.height)
        }
        let base: CGFloat
        if rawAspect.isFinite, rawAspect > 0.1, rawAspect < 10.0 {
            base = rawAspect
        } else if let camera, camera.width > 0, camera.height > 0 {
            base = CGFloat(camera.width) / CGFloat(camera.height)
        } else {
            base = 16.0 / 9.0
        }
        // Preserve explicit portrait formats (w < h); rotate landscape sensor aspects with the UI.
        if base < 1.0 {
            return base
        }
        return isLandscape ? base : (1.0 / base)
    }

    /// Computes exact aspect-fit (or aspect-fill) rect centered inside `container`.
    static func fittedRect(in container: CGSize, aspect: CGFloat, fill: Bool = false) -> CGRect {
        guard container.width > 1, container.height > 1, aspect.isFinite, aspect > 0.05 else {
            return CGRect(origin: .zero, size: container)
        }
        let containerAspect = container.width / container.height
        let w: CGFloat
        let h: CGFloat
        if fill ? (containerAspect > aspect) : (containerAspect < aspect) {
            w = container.width
            h = container.width / aspect
        } else {
            h = container.height
            w = container.height * aspect
        }
        return CGRect(
            x: (container.width - w) * 0.5,
            y: (container.height - h) * 0.5,
            width: w,
            height: h
        )
    }

    /// Maps a tap point in `container` coordinates into normalized `0...1` inside `fittedRect`.
    /// Returns `nil` if the tap landed outside the active picture (in letterbox/pillarbox bars).
    static func normalizedPoint(for location: CGPoint, in fittedRect: CGRect) -> CGPoint? {
        guard fittedRect.width > 1, fittedRect.height > 1, fittedRect.contains(location) else {
            return nil
        }
        let nx = (location.x - fittedRect.minX) / fittedRect.width
        let ny = (location.y - fittedRect.minY) / fittedRect.height
        return CGPoint(x: min(max(nx, 0), 1), y: min(max(ny, 0), 1))
    }
}