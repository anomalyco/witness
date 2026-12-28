import SwiftUI
import UIKit
import AVFoundation
import CoreMedia
import ImageIO
import Observation

// MARK: - Take / Shot Inspector

struct InspectorView: View {
    let store: WitnessStore
    let router: WitnessRouter
    let bundle: RecordingBundle
    var initialTab: InspectorTab? = nil
    let onClose: () -> Void

    @State private var currentBundle: RecordingBundle
    @State private var selectedTab: InspectorTab
    @State private var userPickedTab: Bool = false

    @State private var detail: RecordingDetail?
    @State private var mesh = MeshData()
    @State private var isLoading: Bool = true
    @State private var isLoadingMesh: Bool = false

    @State private var playback = InspectorPlaybackController()
    @State private var selectedVideoID: String?
    @State private var playbackLook: Setup.Screen.PreviewLook = .rec709
    @State private var isApplyingLook: Bool = false
    @State private var videoLoadToken: UInt64 = 0
    @State private var didTeardown: Bool = false

    @State private var mediaMode: VisualMediaMode = .video
    @State private var hdriImage: UIImage?
    @State private var hdriPixelSize: CGSize?
    @State private var plateImages: [URL: UIImage] = [:]
    @State private var failedPlateURLs: Set<URL> = []
    @State private var didLoadStills: Bool = false
    private enum MeshPoseSource: Equatable {
        case none, take, scan
    }
    @State private var meshPoseSource: MeshPoseSource = .none
    @State private var selectedPlateIndex: Int = 0
    @State private var isStillZoomed: Bool = false
    @State private var stillZoomResetToken: Int = 0

    @State private var shading: SpaceShadingMode = .clay
    @State private var cutCeiling: Bool = true
    @State private var showSurvey: Bool = true
    @State private var showSun: Bool = true
    @State private var spaceResetTrigger: Int = 0

    @State private var cachedTicks: [TimelineTick] = []
    @State private var showExport: Bool = false
    @State private var quickLookItem: QuickLookItem?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    private static let reviewLooks: [Setup.Screen.PreviewLook] = [.rec709, .agx, .raw]

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .none
        f.timeStyle = .short
        return f
    }()

    private static let dateTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    init(
        store: WitnessStore,
        router: WitnessRouter,
        bundle: RecordingBundle,
        initialTab: InspectorTab? = nil,
        onClose: @escaping () -> Void
    ) {
        self.store = store
        self.router = router
        self.bundle = bundle
        self.initialTab = initialTab
        self.onClose = onClose
        _currentBundle = State(initialValue: bundle)
        _selectedTab = State(initialValue: initialTab ?? Self.defaultTab(for: bundle))
    }

    // MARK: - Derived State

    private var currentHealth: HealthGrade {
        detail?.health.grade ?? currentBundle.health
    }

    private var activeVideo: VideoStreamRef? {
        guard let detail else { return nil }
        if let selectedVideoID, let match = detail.videos.first(where: { $0.id == selectedVideoID }) {
            return match
        }
        return detail.videos.first(where: \.isMain) ?? detail.videos.first
    }

    private var computedActiveFPS: Double {
        if let v = activeVideo, v.fps > 0, v.fps.isFinite {
            return v.fps
        }
        if let stat = detail?.streamStats.first(where: { $0.nominalFPS > 0 && $0.nominalFPS.isFinite }) {
            return stat.nominalFPS
        }
        if mesh.poses.count >= 2, let first = mesh.poses.first, let last = mesh.poses.last {
            let span = last.tHost - first.tHost
            if span > 0.1, span.isFinite {
                return min(max(Double(mesh.poses.count - 1) / span, 1), 240)
            }
        }
        return 30
    }

    private var computedFallbackDuration: Double {
        if let d = detail?.bundle.durationSeconds, d.isFinite, d > 0 {
            return d
        }
        if currentBundle.durationSeconds.isFinite, currentBundle.durationSeconds > 0 {
            return currentBundle.durationSeconds
        }
        if let v = activeVideo, v.frameCount > 0, v.fps > 0 {
            return Double(v.frameCount) / v.fps
        }
        if mesh.poses.count >= 2, let first = mesh.poses.first, let last = mesh.poses.last {
            let span = last.tHost - first.tHost
            if span.isFinite, span > 0 { return span }
        }
        if let stats = detail?.streamStats {
            let maxSpan = stats.map { $0.lastTHost - $0.firstTHost }.filter { $0.isFinite && $0 > 0 }.max()
            if let maxSpan { return maxSpan }
        }
        if let depth = detail?.depthStreams.first, depth.frameCount > 1 {
            return Double(depth.frameCount) / 30.0
        }
        return 0
    }

    private var effectiveDuration: Double {
        if playback.hasVideoItem, playback.itemDuration > 0 {
            return playback.itemDuration
        }
        return computedFallbackDuration
    }

    private var showsTimeline: Bool {
        guard detail != nil, effectiveDuration > 0 else { return false }
        switch selectedTab {
        case .split, .video, .space, .depth:
            return true
        case .audio, .data:
            return false
        }
    }

    private var contentSurface: Color {
        if !isLoading && detail == nil { return WT.sheet }
        switch selectedTab {
        case .audio, .data: return WT.sheet
        case .split, .video, .space, .depth: return WT.canvas
        }
    }

    private var headerTitle: String {
        if let code = currentBundle.slateCode?.trimmingCharacters(in: .whitespacesAndNewlines), !code.isEmpty {
            return code
        }
        if let code = detail?.bundle.slateCode?.trimmingCharacters(in: .whitespacesAndNewlines), !code.isEmpty {
            return code
        }
        return Self.timeFormatter.string(from: currentBundle.date)
    }

    private var headerSubtitle: String {
        var parts: [String] = []
        let fmt = currentBundle.formatSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        if !fmt.isEmpty {
            parts.append(fmt)
        } else if !currentBundle.modeName.isEmpty {
            parts.append(currentBundle.modeName)
        }
        let hasSlate = !(currentBundle.slateCode?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            || !(detail?.bundle.slateCode?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        if hasSlate {
            parts.append(Self.timeFormatter.string(from: currentBundle.date))
        }
        if currentBundle.sizeBytes > 0 {
            parts.append(Formatters.bytes(currentBundle.sizeBytes))
        }
        return parts.joined(separator: " · ")
    }

    private var canAppendScan: Bool {
        store.gear.laser || store.isSimulated
    }

    // MARK: - Body

    var body: some View {
        GeometryReader { geo in
            let isLandscape = geo.size.width > geo.size.height
            let inlineTabs = isLandscape && geo.size.width >= 680
            let showTabBar = isLoading || detail != nil

            VStack(spacing: 0) {
                topChrome(
                    width: geo.size.width,
                    isLandscape: isLandscape,
                    inlineTabs: inlineTabs,
                    showTabBar: showTabBar
                )

                Rectangle()
                    .fill(WT.hairlineSoft)
                    .frame(height: WT.hairlineWidth)

                mainContent(size: geo.size, isLandscape: isLandscape)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(contentSurface)

                if showsTimeline {
                    Rectangle()
                        .fill(WT.hairlineSoft)
                        .frame(height: WT.hairlineWidth)

                    InspectorTimelineHost(
                        playback: playback,
                        duration: effectiveDuration,
                        fps: computedActiveFPS,
                        ticks: cachedTicks,
                        compactRow: geo.size.width >= 560
                    )
                    .background(WT.sheet.ignoresSafeArea(edges: [.bottom, .horizontal]))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(contentSurface.ignoresSafeArea())
        }
        .tint(WT.ink)
        .preferredColorScheme(.dark)
        .task(id: bundle.id) {
            await loadBundle()
        }
        .onAppear {
            if didTeardown {
                didTeardown = false
                if let video = activeVideo {
                    loadVideoStream(
                        video,
                        look: playbackLook,
                        seekTo: playback.currentTime,
                        resumePlaying: false
                    )
                }
            }
        }
        .onDisappear {
            didTeardown = true
            videoLoadToken &+= 1
            playback.teardown()
        }
        .onChange(of: store.recordings) { _, recordings in
            if let updated = recordings.first(where: { $0.id == bundle.id }) {
                currentBundle = updated
            } else if !store.isLoadingLibrary && !didTeardown {
                didTeardown = true
                videoLoadToken &+= 1
                playback.teardown()
                onClose()
            }
        }
        .onChange(of: selectedTab) { _, newTab in
            router.inspectorTab = newTab
            if newTab == .audio || newTab == .data {
                playback.pause()
            }
        }
        .onChange(of: playback.itemDuration) { _, _ in
            rebuildTimelineTicks()
        }
        .onChange(of: selectedPlateIndex) { _, _ in
            stillZoomResetToken &+= 1
            isStillZoomed = false
        }
        .onChange(of: showExport) { _, presented in
            if presented { playback.pause() }
        }
        .onChange(of: quickLookItem) { _, item in
            if item != nil { playback.pause() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { playback.pause() }
        }
        .sheet(isPresented: $showExport) {
            ExportSheetView(store: store, router: router, bundle: currentBundle) {
                showExport = false
            }
            .presentationBackground(WT.sheet)
            .preferredColorScheme(.dark)
        }
        .sheet(item: $quickLookItem) { item in
            QuickLookSheet(url: item.url)
                .ignoresSafeArea(edges: .bottom)
                .preferredColorScheme(.dark)
        }
    }

    // MARK: - Top Header & Tab Switcher

    @ViewBuilder
    private func topChrome(
        width: CGFloat,
        isLandscape: Bool,
        inlineTabs: Bool,
        showTabBar: Bool
    ) -> some View {
        Group {
            if inlineTabs {
                HStack(spacing: 10) {
                    HStack(spacing: 8) {
                        Text(headerTitle)
                            .font(.system(size: 16, weight: .semibold).monospacedDigit())
                            .foregroundStyle(WT.ink)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                        HealthBadge(grade: currentHealth, compact: width < 720)
                    }
                    .frame(minWidth: 80, alignment: .leading)

                    Spacer(minLength: 6)

                    if showTabBar {
                        tabSwitcher(compact: true, scrollable: false)
                            .frame(width: min(352, max(296, width * 0.44)))
                            .layoutPriority(1)
                    }

                    Spacer(minLength: 6)

                    headerActions
                        .layoutPriority(2)
                }
                .padding(.leading, 14)
                .padding(.trailing, 6)
                .padding(.vertical, 2)
            } else {
                VStack(spacing: 2) {
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 8) {
                                Text(headerTitle)
                                    .font(.system(size: 17, weight: .semibold).monospacedDigit())
                                    .foregroundStyle(WT.ink)
                                    .lineLimit(1)
                                HealthBadge(grade: currentHealth)
                            }
                            if !headerSubtitle.isEmpty {
                                Text(headerSubtitle)
                                    .font(.system(size: 11.5).monospacedDigit())
                                    .foregroundStyle(WT.inkSecondary)
                                    .lineLimit(1)
                            }
                        }
                        Spacer(minLength: 4)
                        headerActions
                    }
                    .padding(.leading, 14)
                    .padding(.trailing, 6)
                    .padding(.top, isLandscape ? 2 : 8)

                    if showTabBar {
                        tabSwitcher(
                            compact: isLandscape,
                            scrollable: (width - 24) < 350
                        )
                        .padding(.horizontal, 12)
                        .padding(.bottom, 6)
                    } else {
                        Spacer().frame(height: 6)
                    }
                }
            }
        }
        .background(WT.sheet.ignoresSafeArea(edges: [.top, .horizontal]))
    }

    private var headerActions: some View {
        HStack(spacing: 0) {
            Button(action: toggleFlag) {
                Image(systemName: currentBundle.flagged ? "flag.fill" : "flag")
                    .font(.system(size: 14.5, weight: .medium))
                    .foregroundStyle(currentBundle.flagged ? WT.warn : WT.inkSecondary)
                    .frame(width: 34, height: 34)
                    .background(
                        currentBundle.flagged ? WT.warn.opacity(0.14) : WT.row,
                        in: .circle
                    )
                    .frame(width: WT.hitMin, height: WT.hitMin)
                    .contentShape(Rectangle())
            }
            .buttonStyle(WitnessPressStyle())
            .accessibilityLabel(currentBundle.flagged ? "Remove flag" : "Flag take")
            .accessibilityAddTraits(currentBundle.flagged ? .isSelected : [])
            .accessibilityIdentifier("inspector.flag")

            Button {
                WT.hapticLight()
                showExport = true
            } label: {
                Image(systemName: "square.and.arrow.up")
                    .font(.system(size: 14.5, weight: .medium))
                    .foregroundStyle(WT.ink)
                    .frame(width: 34, height: 34)
                    .background(WT.row, in: .circle)
                    .frame(width: WT.hitMin, height: WT.hitMin)
                    .contentShape(Rectangle())
            }
            .buttonStyle(WitnessPressStyle())
            .accessibilityLabel("Export")
            .accessibilityIdentifier("inspector.export")

            Button {
                WT.hapticLight()
                videoLoadToken &+= 1
                playback.teardown()
                InspectorPlaybackAudioSession.restoreIfNeeded(store: store)
                onClose()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(WT.inkSecondary)
                    .frame(width: 34, height: 34)
                    .background(WT.row, in: .circle)
                    .frame(width: WT.hitMin, height: WT.hitMin)
                    .contentShape(Rectangle())
            }
            .buttonStyle(WitnessPressStyle())
            .accessibilityLabel("Done")
            .accessibilityIdentifier("inspector.close")
        }
    }

    private func tabSwitcher(compact: Bool, scrollable: Bool) -> some View {
        let options = InspectorTab.allCases.map { tab in
            InspectorSegmentOption(
                value: tab,
                label: tab.label,
                accessibilityID: "inspector.tab.\(tab.rawValue)",
                dimmed: !hasContent(for: tab)
            )
        }
        return InspectorSegmentedStrip(
            options: options,
            selection: selectedTab,
            fillEqual: !scrollable,
            scrollable: scrollable,
            compact: compact
        ) { tab in
            userPickedTab = true
            withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
                selectedTab = tab
            }
            WT.hapticSelect()
        }
    }

    // MARK: - Main Content

    @ViewBuilder
    private func mainContent(size: CGSize, isLandscape: Bool) -> some View {
        if isLoading {
            VStack(spacing: 10) {
                ProgressView()
                    .tint(WT.inkSecondary)
                Text("Loading take…")
                    .font(.system(size: 13.5))
                    .foregroundStyle(WT.inkSecondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let detail {
            let contentWidth = max(160, size.width - 20)
            switch selectedTab {
            case .split:
                splitPane(detail: detail, isLandscape: isLandscape, contentWidth: contentWidth)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
            case .video:
                videoPane(detail: detail, compact: false, availableWidth: contentWidth)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
            case .space:
                spacePane(detail: detail, compact: false, availableWidth: contentWidth)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
            case .depth:
                InspectorDepthHost(
                    store: store,
                    streams: detail.depthStreams,
                    videos: detail.videos,
                    playback: playback,
                    duration: effectiveDuration
                )
            case .audio:
                InspectorAudioPane(
                    store: store,
                    detail: detail
                )
            case .data:
                InspectorDataPane(
                    store: store,
                    detail: detail,
                    onJumpToTime: { seconds in
                        handleJumpToTime(seconds, detail: detail)
                    },
                    onAppend: { mode, sub in
                        handleAppend(mode: mode, submode: sub)
                    },
                    onDeleted: {
                        videoLoadToken &+= 1
                        playback.teardown()
                        onClose()
                    }
                )
            }
        } else {
            fallbackView
        }
    }

    // MARK: - Split Pane

    @ViewBuilder
    private func splitPane(detail: RecordingDetail, isLandscape: Bool, contentWidth: CGFloat) -> some View {
        let hasVideo = !detail.videos.isEmpty
        let hasStills = detail.hdriPreviewURL != nil || !detail.cleanPlateURLs.isEmpty
        let hasVisual = hasVideo || hasStills
        let hasSpace = !mesh.isEmpty || isLoadingMesh || detail.meshURL != nil
            || detail.objectUSDZURL != nil || detail.roomPlanUSDZURL != nil
        let hasDepth = !detail.depthStreams.isEmpty
        let slotWidth = isLandscape ? max(120, (contentWidth - 8) * 0.5) : contentWidth

        if hasVisual && hasSpace {
            splitPair(isLandscape: isLandscape) {
                videoPane(detail: detail, compact: true, availableWidth: slotWidth)
            } secondary: {
                spacePane(detail: detail, compact: true, availableWidth: slotWidth)
            }
        } else if hasVisual && hasDepth {
            splitPair(isLandscape: isLandscape) {
                videoPane(detail: detail, compact: true, availableWidth: slotWidth)
            } secondary: {
                embeddedDepthPane(detail: detail)
            }
        } else if hasVideo && hasStills {
            let stillMode: VisualMediaMode = detail.hdriPreviewURL != nil ? .hdri : .plates
            splitPair(isLandscape: isLandscape) {
                videoPane(detail: detail, compact: true, availableWidth: slotWidth, forcedMode: .video)
            } secondary: {
                videoPane(detail: detail, compact: true, availableWidth: slotWidth, forcedMode: stillMode)
            }
        } else if !hasVisual && hasSpace && hasDepth {
            splitPair(isLandscape: isLandscape) {
                embeddedDepthPane(detail: detail)
            } secondary: {
                spacePane(detail: detail, compact: true, availableWidth: slotWidth)
            }
        } else if hasVisual {
            VStack(spacing: 6) {
                videoPane(detail: detail, compact: false, availableWidth: contentWidth)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if canAppendScan {
                    HStack(spacing: 8) {
                        Image(systemName: "cube")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(WT.inkTertiary)
                        Text("No 3D scan in this take")
                            .font(.system(size: 12.5))
                            .foregroundStyle(WT.inkSecondary)
                        Spacer(minLength: 8)
                        Button {
                            handleAppend(mode: .scan, submode: ScanSubmode.lidar.rawValue)
                        } label: {
                            Text("Add 3D Scan")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(WT.ink)
                                .padding(.horizontal, 12)
                                .frame(height: 30)
                                .background(WT.row, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay {
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .strokeBorder(WT.hairlineSoft, lineWidth: WT.hairlineWidth)
                                }
                                .frame(minHeight: WT.hitMin)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(WitnessPressStyle())
                        .accessibilityIdentifier("inspector.space.add_scan")
                    }
                    .padding(.horizontal, 4)
                }
            }
        } else if hasSpace {
            spacePane(detail: detail, compact: false, availableWidth: contentWidth)
        } else if hasDepth {
            embeddedDepthPane(detail: detail)
        } else {
            let hasAudio = !detail.audioTracks.isEmpty || detail.roomTone != nil
                || !detail.irSnapshots.isEmpty || !detail.wildTracks.isEmpty
            emptyViewport(
                symbol: "rectangle.split.2x1",
                title: "No video or 3D capture",
                subtitle: "Open \(hasAudio ? "Audio" : "Data") to inspect this bundle.",
                actionTitle: hasAudio ? "Open Audio" : "Open Data",
                actionID: "inspector.split.open_alt"
            ) {
                userPickedTab = true
                withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
                    selectedTab = hasAudio ? .audio : .data
                }
            }
        }
    }

    private func splitPair<First: View, Second: View>(
        isLandscape: Bool,
        @ViewBuilder primary: () -> First,
        @ViewBuilder secondary: () -> Second
    ) -> some View {
        let layout = isLandscape
            ? AnyLayout(HStackLayout(spacing: 8))
            : AnyLayout(VStackLayout(spacing: 8))
        return layout {
            primary()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            secondary()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func embeddedDepthPane(detail: RecordingDetail) -> some View {
        InspectorDepthHost(
            store: store,
            streams: detail.depthStreams,
            videos: detail.videos,
            playback: playback,
            duration: effectiveDuration
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(WT.canvas)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(WT.hairline, lineWidth: 1)
        }
    }

    // MARK: - Video / HDRI / Clean Plates Pane

    private func availableMediaModes(for detail: RecordingDetail) -> [VisualMediaMode] {
        var modes: [VisualMediaMode] = []
        if !detail.videos.isEmpty { modes.append(.video) }
        if detail.hdriPreviewURL != nil { modes.append(.hdri) }
        if !detail.cleanPlateURLs.isEmpty { modes.append(.plates) }
        return modes
    }

    @ViewBuilder
    private func videoPane(
        detail: RecordingDetail,
        compact: Bool,
        availableWidth: CGFloat,
        forcedMode: VisualMediaMode? = nil
    ) -> some View {
        let modes = availableMediaModes(for: detail)
        let mode = forcedMode ?? (modes.contains(mediaMode) ? mediaMode : (modes.first ?? .video))
        let showModePicker = forcedMode == nil && modes.count > 1

        VStack(spacing: compact ? 2 : 6) {
            ZStack {
                WT.canvas

                switch mode {
                case .video:
                    videoViewportContent(detail: detail)
                case .hdri:
                    hdriViewportContent(detail: detail)
                case .plates:
                    platesViewportContent(detail: detail)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(WT.hairline, lineWidth: 1)
            }

            if !modes.isEmpty {
                if compact {
                    compactVideoControls(
                        detail: detail,
                        mode: mode,
                        modes: modes,
                        showModePicker: showModePicker
                    )
                } else {
                    fullVideoControls(
                        detail: detail,
                        mode: mode,
                        modes: modes,
                        showModePicker: showModePicker,
                        availableWidth: availableWidth
                    )
                }
            }
        }
    }

    @ViewBuilder
    private func videoViewportContent(detail: RecordingDetail) -> some View {
        if let video = activeVideo {
            ZStack {
                InspectorPlayerLayerView(player: playback.player)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                if let error = playback.videoError {
                    VStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 20, weight: .medium))
                            .foregroundStyle(WT.inkTertiary)
                        Text(error)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(WT.inkSecondary)
                            .multilineTextAlignment(.center)
                        Text(video.url.lastPathComponent)
                            .font(WT.mono(11, weight: .regular))
                            .foregroundStyle(WT.inkTertiary)
                    }
                    .padding(16)
                } else if !playback.isItemReady {
                    ProgressView()
                        .tint(WT.inkSecondary)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                guard effectiveDuration > 0, playback.videoError == nil else { return }
                WT.hapticLight()
                playback.togglePlayPause()
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(video.label) video preview, \(playbackLook.label)")
            .accessibilityHint(playback.isPlaying ? "Tap to pause" : "Tap to play")
        } else {
            emptyViewport(
                symbol: "video.slash",
                title: "No video or stills in this take",
                subtitle: nil,
                actionTitle: detail.hdriPreviewURL == nil ? "Capture HDRI" : nil,
                actionID: "inspector.video.add_hdri",
                bordered: false
            ) {
                handleAppend(mode: .hdri, submode: HDRISubmode.probe.rawValue)
            }
        }
    }

    @ViewBuilder
    private func hdriViewportContent(detail: RecordingDetail) -> some View {
        if let image = hdriImage {
            ZoomableImageView(
                image: image,
                isZoomed: $isStillZoomed,
                resetToken: stillZoomResetToken
            )
            .accessibilityLabel("HDRI equirectangular preview")
        } else if !didLoadStills {
            ProgressView()
                .tint(WT.inkSecondary)
        } else {
            VStack(spacing: 6) {
                Image(systemName: "sun.max")
                    .font(.system(size: 22, weight: .regular))
                    .foregroundStyle(WT.inkTertiary)
                Text("HDRI preview unavailable")
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(WT.inkSecondary)
                if let url = detail.hdriEXRURL ?? detail.hdriHDRURL {
                    Text(url.lastPathComponent)
                        .font(WT.mono(11, weight: .regular))
                        .foregroundStyle(WT.inkTertiary)
                }
            }
            .padding(16)
        }
    }

    @ViewBuilder
    private func platesViewportContent(detail: RecordingDetail) -> some View {
        let urls = detail.cleanPlateURLs
        if urls.isEmpty {
            Text("No clean plates")
                .font(.system(size: 13.5))
                .foregroundStyle(WT.inkSecondary)
        } else {
            let safeIndex = min(max(selectedPlateIndex, 0), urls.count - 1)
            let selectedURL = urls[safeIndex]
            TabView(selection: $selectedPlateIndex) {
                ForEach(Array(urls.enumerated()), id: \.offset) { index, url in
                    Group {
                        if let image = plateImages[url] {
                            ZoomableImageView(
                                image: image,
                                isZoomed: $isStillZoomed,
                                resetToken: stillZoomResetToken
                            )
                        } else if !failedPlateURLs.contains(url) {
                            ProgressView()
                                .tint(WT.inkSecondary)
                        } else {
                            VStack(spacing: 6) {
                                Image(systemName: "photo")
                                    .font(.system(size: 20))
                                    .foregroundStyle(WT.inkTertiary)
                                Text(url.lastPathComponent)
                                    .font(WT.mono(11, weight: .regular))
                                    .foregroundStyle(WT.inkSecondary)
                            }
                        }
                    }
                    .tag(index)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .task(id: selectedURL) {
                await loadCleanPlateIfNeeded(at: selectedURL)
            }
        }
    }

    @ViewBuilder
    private func compactVideoControls(
        detail: RecordingDetail,
        mode: VisualMediaMode,
        modes: [VisualMediaMode],
        showModePicker: Bool
    ) -> some View {
        HStack(spacing: 6) {
            if showModePicker {
                Menu {
                    ForEach(modes) { candidate in
                        Button {
                            selectMediaMode(candidate)
                        } label: {
                            if candidate == mode {
                                Label(candidate.label, systemImage: "checkmark")
                            } else {
                                Text(candidate.label)
                            }
                        }
                    }
                } label: {
                    InspectorMenuChipLabel(title: mode.label)
                }
                .accessibilityLabel("Media source: \(mode.label)")
                .accessibilityIdentifier("inspector.media_mode.menu")
            }

            switch mode {
            case .video:
                if detail.videos.count > 1 {
                    if detail.videos.count <= 2 && !showModePicker {
                        streamSegmentedStrip(videos: detail.videos, fillEqual: false, compact: true)
                    } else {
                        Menu {
                            ForEach(detail.videos) { stream in
                                Button {
                                    switchVideo(to: stream)
                                } label: {
                                    if stream.id == activeVideo?.id {
                                        Label(stream.label, systemImage: "checkmark")
                                    } else {
                                        Text(stream.label)
                                    }
                                }
                            }
                        } label: {
                            InspectorMenuChipLabel(title: activeVideo?.label ?? "Camera", symbol: "video")
                        }
                        .accessibilityLabel("Camera stream: \(activeVideo?.label ?? "Camera")")
                        .accessibilityIdentifier("inspector.stream.menu")
                    }
                } else if let video = activeVideo {
                    Text("\(video.label) · \(WT.colorSpaceShort(video.colorSpace))")
                        .font(.system(size: 12, weight: .medium).monospacedDigit())
                        .foregroundStyle(WT.inkSecondary)
                        .lineLimit(1)
                        .padding(.leading, showModePicker ? 2 : 4)
                }

                Spacer(minLength: 4)

                if isApplyingLook {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(WT.inkSecondary)
                }

                Menu {
                    ForEach(Self.reviewLooks, id: \.self) { look in
                        Button {
                            switchLook(to: look)
                        } label: {
                            if look == playbackLook {
                                Label(look.label, systemImage: "checkmark")
                            } else {
                                Text(look.label)
                            }
                        }
                    }
                } label: {
                    InspectorMenuChipLabel(title: playbackLook.label)
                }
                .accessibilityLabel("Preview look: \(playbackLook.label)")
                .accessibilityIdentifier("inspector.look.menu")

            case .hdri:
                Text(hdriMetaText(detail: detail))
                    .font(.system(size: 11.5).monospacedDigit())
                    .foregroundStyle(WT.inkSecondary)
                    .lineLimit(1)
                    .padding(.leading, 4)
                Spacer(minLength: 4)
                if isStillZoomed {
                    resetZoomButton
                }

            case .plates:
                plateControlsRow(detail: detail, compact: true)
            }
        }
        .frame(height: WT.hitMin)
    }

    @ViewBuilder
    private func fullVideoControls(
        detail: RecordingDetail,
        mode: VisualMediaMode,
        modes: [VisualMediaMode],
        showModePicker: Bool,
        availableWidth: CGFloat
    ) -> some View {
        let isWide = availableWidth >= 560
        VStack(spacing: 4) {
            if showModePicker && !(isWide && availableWidth >= 680) {
                HStack {
                    mediaModeStrip(modes: modes, current: mode, fillEqual: false)
                    Spacer(minLength: 0)
                }
            }

            switch mode {
            case .video:
                if isWide {
                    HStack(spacing: 8) {
                        if showModePicker && availableWidth >= 680 {
                            mediaModeStrip(modes: modes, current: mode, fillEqual: false)
                        }
                        if detail.videos.count > 1 {
                            streamSegmentedStrip(videos: detail.videos, fillEqual: false, compact: true)
                        } else if let video = activeVideo {
                            HStack(spacing: 8) {
                                Text(videoSpecLine(video))
                                    .font(.system(size: 12).monospacedDigit())
                                    .foregroundStyle(WT.inkSecondary)
                                    .lineLimit(1)
                                if video.droppedCount > 0 {
                                    Text("\(video.droppedCount) \(video.droppedCount == 1 ? "drop" : "drops")")
                                        .font(.system(size: 12, weight: .medium).monospacedDigit())
                                        .foregroundStyle(WT.tally)
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                }
                            }
                            .padding(.leading, 4)
                        }
                        Spacer(minLength: 6)
                        if isApplyingLook {
                            ProgressView()
                                .controlSize(.small)
                                .tint(WT.inkSecondary)
                        }
                        lookSegmentedStrip(fillEqual: false, compact: true)
                    }
                    if detail.videos.count > 1, let video = activeVideo {
                        videoSpecRow(video)
                    }
                } else {
                    if detail.videos.count > 1 {
                        streamSegmentedStrip(
                            videos: detail.videos,
                            fillEqual: detail.videos.count <= 4,
                            compact: true
                        )
                    }
                    HStack(spacing: 8) {
                        lookSegmentedStrip(fillEqual: true, compact: true)
                        if isApplyingLook {
                            ProgressView()
                                .controlSize(.small)
                                .tint(WT.inkSecondary)
                        }
                    }
                    if let video = activeVideo {
                        videoSpecRow(video)
                    }
                }

            case .hdri:
                HStack(spacing: 8) {
                    if showModePicker && isWide && availableWidth >= 680 {
                        mediaModeStrip(modes: modes, current: mode, fillEqual: false)
                    }
                    Text(hdriMetaText(detail: detail))
                        .font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(WT.inkSecondary)
                        .lineLimit(1)
                        .padding(.leading, 4)
                    Spacer(minLength: 4)
                    if isStillZoomed {
                        resetZoomButton
                    }
                }
                .frame(minHeight: WT.hitMin)

            case .plates:
                HStack(spacing: 8) {
                    if showModePicker && isWide && availableWidth >= 680 {
                        mediaModeStrip(modes: modes, current: mode, fillEqual: false)
                    }
                    plateControlsRow(detail: detail, compact: false)
                }
                .frame(minHeight: WT.hitMin)
            }
        }
    }

    private func mediaModeStrip(
        modes: [VisualMediaMode],
        current: VisualMediaMode,
        fillEqual: Bool
    ) -> some View {
        let options = modes.map { m in
            InspectorSegmentOption(
                value: m,
                label: m.label,
                accessibilityID: "inspector.media_mode.\(m.rawValue)"
            )
        }
        return InspectorSegmentedStrip(
            options: options,
            selection: current,
            fillEqual: fillEqual,
            scrollable: false,
            compact: true
        ) { picked in
            selectMediaMode(picked)
        }
    }

    private func streamSegmentedStrip(
        videos: [VideoStreamRef],
        fillEqual: Bool,
        compact: Bool
    ) -> some View {
        let options = videos.map { v in
            InspectorSegmentOption(
                value: v.id,
                label: v.label,
                accessibilityID: "inspector.stream.\(v.id)"
            )
        }
        let selected = activeVideo?.id ?? videos.first?.id ?? ""
        return InspectorSegmentedStrip(
            options: options,
            selection: selected,
            fillEqual: fillEqual,
            scrollable: videos.count > 4,
            compact: compact
        ) { id in
            if let target = videos.first(where: { $0.id == id }) {
                switchVideo(to: target)
            }
        }
    }

    private func lookSegmentedStrip(fillEqual: Bool, compact: Bool) -> some View {
        let options = Self.reviewLooks.map { look in
            InspectorSegmentOption(
                value: look,
                label: look.label,
                accessibilityID: "inspector.look.\(look.rawValue)"
            )
        }
        return InspectorSegmentedStrip(
            options: options,
            selection: playbackLook,
            fillEqual: fillEqual,
            scrollable: false,
            compact: compact
        ) { look in
            switchLook(to: look)
        }
    }

    private func videoSpecRow(_ video: VideoStreamRef) -> some View {
        HStack(spacing: 8) {
            Text(videoSpecLine(video))
                .font(.system(size: 11.5).monospacedDigit())
                .foregroundStyle(WT.inkSecondary)
                .lineLimit(1)
            Spacer(minLength: 4)
            if video.droppedCount > 0 {
                Text("\(video.droppedCount) \(video.droppedCount == 1 ? "drop" : "drops")")
                    .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(WT.tally)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 4)
        .padding(.bottom, 2)
    }

    @ViewBuilder
    private func plateControlsRow(detail: RecordingDetail, compact: Bool) -> some View {
        let urls = detail.cleanPlateURLs
        let count = urls.count
        let safeIndex = min(max(selectedPlateIndex, 0), max(0, count - 1))
        let filename = urls.indices.contains(safeIndex) ? urls[safeIndex].lastPathComponent : "Clean Plate"

        HStack(spacing: 0) {
            if !compact || count <= 1 {
                Text(filename)
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(WT.inkSecondary)
                    .lineLimit(1)
                    .padding(.leading, 4)
            }
            Spacer(minLength: 4)
            if isStillZoomed {
                resetZoomButton
            }
            if count > 1 {
                Button {
                    guard safeIndex > 0 else { return }
                    WT.hapticSelect()
                    withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
                        selectedPlateIndex = safeIndex - 1
                    }
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(safeIndex > 0 ? WT.ink : WT.inkTertiary)
                        .frame(width: 32, height: 32)
                        .background(WT.row, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .frame(width: WT.hitMin, height: WT.hitMin)
                        .contentShape(Rectangle())
                }
                .buttonStyle(WitnessPressStyle())
                .disabled(safeIndex == 0)
                .accessibilityLabel("Previous clean plate")
                .accessibilityIdentifier("inspector.plate.prev")

                Text("\(safeIndex + 1) / \(count)")
                    .font(WT.mono(12, weight: .medium))
                    .foregroundStyle(WT.ink)
                    .padding(.horizontal, 6)

                Button {
                    guard safeIndex + 1 < count else { return }
                    WT.hapticSelect()
                    withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
                        selectedPlateIndex = safeIndex + 1
                    }
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(safeIndex + 1 < count ? WT.ink : WT.inkTertiary)
                        .frame(width: 32, height: 32)
                        .background(WT.row, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .frame(width: WT.hitMin, height: WT.hitMin)
                        .contentShape(Rectangle())
                }
                .buttonStyle(WitnessPressStyle())
                .disabled(safeIndex + 1 >= count)
                .accessibilityLabel("Next clean plate")
                .accessibilityIdentifier("inspector.plate.next")
            }
        }
    }

    private var resetZoomButton: some View {
        Button {
            WT.hapticSelect()
            stillZoomResetToken &+= 1
        } label: {
            Text("1×")
                .font(WT.mono(12, weight: .semibold))
                .foregroundStyle(WT.ink)
                .padding(.horizontal, 10)
                .frame(height: 30)
                .background(WT.row, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(WT.hairlineSoft, lineWidth: WT.hairlineWidth)
                }
                .frame(minWidth: WT.hitMin, minHeight: WT.hitMin)
                .contentShape(Rectangle())
        }
        .buttonStyle(WitnessPressStyle())
        .accessibilityLabel("Reset zoom")
        .accessibilityIdentifier("inspector.still.reset_zoom")
    }

    // MARK: - 3D Space Pane

    @ViewBuilder
    private func spacePane(
        detail: RecordingDetail,
        compact: Bool,
        availableWidth: CGFloat
    ) -> some View {
        let hasUSDZ = detail.objectUSDZURL != nil || detail.roomPlanUSDZURL != nil

        VStack(spacing: compact ? 2 : 6) {
            ZStack(alignment: .topLeading) {
                WT.canvas

                if !mesh.isEmpty {
                    let currentVideo = activeVideo
                    let isTracked = isTrackedVideo(currentVideo, in: detail)
                    InspectorSpaceHost(
                        mesh: mesh,
                        playback: playback,
                        tracksTime: !mesh.poses.isEmpty && (currentVideo == nil || isTracked),
                        showGlimpse: isTracked,
                        shading: shading,
                        cutCeiling: cutCeiling,
                        showSurvey: showSurvey,
                        showSun: showSun,
                        resetTrigger: spaceResetTrigger,
                        videoRotationOverride: currentVideo.map { $0.rotationInFile ?? $0.rotation }
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    if compact, !spaceStatsLine.isEmpty {
                        Text(spaceStatsLine)
                            .font(WT.mono(10.5, weight: .medium))
                            .foregroundStyle(WT.inkSecondary)
                            .lineLimit(1)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .padding(8)
                            .allowsHitTesting(false)
                    }
                } else if isLoadingMesh {
                    VStack(spacing: 8) {
                        ProgressView()
                            .tint(WT.inkSecondary)
                        Text("Loading 3D space…")
                            .font(.system(size: 13))
                            .foregroundStyle(WT.inkSecondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if hasUSDZ {
                    VStack(spacing: 12) {
                        Image(systemName: "cube")
                            .font(.system(size: 26, weight: .regular))
                            .foregroundStyle(WT.inkSecondary)
                        Text("USDZ Model Ready")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(WT.ink)
                        HStack(spacing: 8) {
                            if let objURL = detail.objectUSDZURL {
                                usdzButton(
                                    title: "Object USDZ",
                                    url: objURL,
                                    primary: true,
                                    id: "inspector.space.object_usdz"
                                )
                            }
                            if let roomURL = detail.roomPlanUSDZURL {
                                usdzButton(
                                    title: "Room USDZ",
                                    url: roomURL,
                                    primary: detail.objectUSDZURL == nil,
                                    id: "inspector.space.room_usdz"
                                )
                            }
                        }
                    }
                    .padding(20)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    emptyViewport(
                        symbol: "cube",
                        title: "No 3D mesh in this take",
                        subtitle: nil,
                        actionTitle: canAppendScan ? "Add 3D Scan" : nil,
                        actionID: "inspector.space.add_scan",
                        bordered: false
                    ) {
                        handleAppend(mode: .scan, submode: ScanSubmode.lidar.rawValue)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(WT.hairline, lineWidth: 1)
            }

            if !mesh.isEmpty {
                if compact {
                    compactSpaceControls(detail: detail)
                } else {
                    fullSpaceControls(detail: detail, availableWidth: availableWidth)
                }
            }
        }
    }

    private func compactSpaceControls(detail: RecordingDetail) -> some View {
        HStack(spacing: 0) {
            Menu {
                ForEach(SpaceShadingMode.allCases) { mode in
                    let unavailable = isShadingUnavailable(mode)
                    Button {
                        WT.hapticSelect()
                        shading = mode
                    } label: {
                        let title = unavailable ? "\(mode.label) (Unavailable)" : mode.label
                        if mode == shading {
                            Label(title, systemImage: "checkmark")
                        } else {
                            Text(title)
                        }
                    }
                    .disabled(unavailable)
                }
            } label: {
                InspectorMenuChipLabel(title: shading.label, symbol: "cube")
            }
            .accessibilityLabel("3D shading: \(shading.label)")
            .accessibilityIdentifier("inspector.space.shading.menu")

            Spacer(minLength: 4)

            if let objURL = detail.objectUSDZURL, let roomURL = detail.roomPlanUSDZURL {
                Menu {
                    Button("Object USDZ") { quickLookItem = QuickLookItem(url: objURL) }
                    Button("Room USDZ") { quickLookItem = QuickLookItem(url: roomURL) }
                } label: {
                    InspectorMenuChipLabel(title: "USDZ")
                }
                .accessibilityLabel("Quick Look USDZ models")
                .accessibilityIdentifier("inspector.space.usdz_menu")
            } else if let objURL = detail.objectUSDZURL {
                InspectorIconButton(
                    symbol: "arkit",
                    label: "Object USDZ",
                    isOn: false,
                    isAction: true,
                    accessibilityID: "inspector.space.object_usdz"
                ) {
                    WT.hapticLight()
                    quickLookItem = QuickLookItem(url: objURL)
                }
            } else if let roomURL = detail.roomPlanUSDZURL {
                InspectorIconButton(
                    symbol: "arkit",
                    label: "Room USDZ",
                    isOn: false,
                    isAction: true,
                    accessibilityID: "inspector.space.room_usdz"
                ) {
                    WT.hapticLight()
                    quickLookItem = QuickLookItem(url: roomURL)
                }
            }

            spaceToggleButtons
        }
        .frame(height: WT.hitMin)
    }

    @ViewBuilder
    private func fullSpaceControls(detail: RecordingDetail, availableWidth: CGFloat) -> some View {
        let isWide = availableWidth >= 600
        let hasUSDZ = detail.objectUSDZURL != nil || detail.roomPlanUSDZURL != nil

        if isWide {
            VStack(spacing: 2) {
                HStack(spacing: 8) {
                    shadingSegmentedStrip(fillEqual: false)
                    if !spaceStatsLine.isEmpty && !hasUSDZ {
                        Text(spaceStatsLine)
                            .font(WT.mono(11.5, weight: .regular))
                            .foregroundStyle(WT.inkSecondary)
                            .lineLimit(1)
                            .padding(.leading, 4)
                    }
                    Spacer(minLength: 4)
                    if let objURL = detail.objectUSDZURL {
                        usdzButton(title: "Object USDZ", url: objURL, primary: false, id: "inspector.space.object_usdz")
                    }
                    if let roomURL = detail.roomPlanUSDZURL {
                        usdzButton(title: "Room USDZ", url: roomURL, primary: false, id: "inspector.space.room_usdz")
                    }
                    spaceToggleButtons
                }
                if !spaceStatsLine.isEmpty && hasUSDZ {
                    HStack {
                        Text(spaceStatsLine)
                            .font(WT.mono(11.5, weight: .regular))
                            .foregroundStyle(WT.inkSecondary)
                            .lineLimit(1)
                        Spacer()
                    }
                    .padding(.horizontal, 4)
                }
            }
        } else {
            VStack(spacing: 2) {
                shadingSegmentedStrip(fillEqual: true)
                HStack(spacing: 0) {
                    Text(spaceStatsLine)
                        .font(WT.mono(11, weight: .regular))
                        .foregroundStyle(WT.inkSecondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .padding(.leading, 4)
                    Spacer(minLength: 4)
                    spaceToggleButtons
                }
                .frame(minHeight: WT.hitMin)

                if hasUSDZ {
                    HStack(spacing: 8) {
                        if let objURL = detail.objectUSDZURL {
                            usdzButton(title: "Object USDZ", url: objURL, primary: false, id: "inspector.space.object_usdz")
                        }
                        if let roomURL = detail.roomPlanUSDZURL {
                            usdzButton(title: "Room USDZ", url: roomURL, primary: false, id: "inspector.space.room_usdz")
                        }
                        Spacer(minLength: 0)
                    }
                }
            }
        }
    }

    private func shadingSegmentedStrip(fillEqual: Bool) -> some View {
        let options = SpaceShadingMode.allCases.map { mode in
            InspectorSegmentOption(
                value: mode,
                label: mode.label,
                accessibilityID: "inspector.space.shading.\(mode.rawValue)",
                dimmed: isShadingUnavailable(mode)
            )
        }
        return InspectorSegmentedStrip(
            options: options,
            selection: shading,
            fillEqual: fillEqual,
            scrollable: false,
            compact: true
        ) { mode in
            guard !isShadingUnavailable(mode) else { return }
            withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
                shading = mode
            }
            WT.hapticSelect()
        }
    }

    private var spaceToggleButtons: some View {
        HStack(spacing: 0) {
            InspectorIconButton(
                symbol: "square.topthird.inset.filled",
                label: "Ceiling cutaway",
                isOn: cutCeiling,
                accessibilityID: "inspector.space.ceiling"
            ) {
                WT.hapticSelect()
                cutCeiling.toggle()
            }

            if !mesh.surveyPoints.isEmpty {
                InspectorIconButton(
                    symbol: "mappin.and.ellipse",
                    label: "Survey pins",
                    isOn: showSurvey,
                    accessibilityID: "inspector.space.survey"
                ) {
                    WT.hapticSelect()
                    showSurvey.toggle()
                }
            }

            if mesh.sunDirection != nil {
                InspectorIconButton(
                    symbol: "sun.max",
                    label: "Sun direction",
                    isOn: showSun,
                    accessibilityID: "inspector.space.sun"
                ) {
                    WT.hapticSelect()
                    showSun.toggle()
                }
            }

            InspectorIconButton(
                symbol: "arrow.counterclockwise",
                label: "Reset 3D camera",
                isOn: false,
                isAction: true,
                accessibilityID: "inspector.space.reset"
            ) {
                WT.hapticLight()
                spaceResetTrigger &+= 1
            }
        }
    }

    private func usdzButton(title: String, url: URL, primary: Bool, id: String) -> some View {
        Button {
            WT.hapticLight()
            quickLookItem = QuickLookItem(url: url)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "cube")
                    .font(.system(size: 12.5, weight: .medium))
                Text(title)
                    .font(.system(size: 13, weight: primary ? .semibold : .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(primary ? WT.base : WT.ink)
            .padding(.horizontal, 12)
            .frame(height: primary ? 38 : 32)
            .background(
                primary ? WT.ink : WT.row,
                in: RoundedRectangle(cornerRadius: 8.5, style: .continuous)
            )
            .overlay {
                if !primary {
                    RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                        .strokeBorder(WT.hairlineSoft, lineWidth: WT.hairlineWidth)
                }
            }
            .frame(minHeight: WT.hitMin)
            .contentShape(Rectangle())
        }
        .buttonStyle(WitnessPressStyle())
        .accessibilityLabel("Quick Look \(title)")
        .accessibilityIdentifier(id)
    }

    private func isShadingUnavailable(_ mode: SpaceShadingMode) -> Bool {
        switch mode {
        case .color: return !mesh.hasColors
        case .classes: return !mesh.hasClasses
        case .clay, .wire: return false
        }
    }

    private var spaceStatsLine: String {
        var parts: [String] = []
        if !mesh.vertices.isEmpty {
            parts.append("\(Self.compactCount(mesh.vertices.count)) v")
        }
        if mesh.triangleCount > 0 {
            parts.append("\(Self.compactCount(mesh.triangleCount)) t")
        }
        if !mesh.poses.isEmpty {
            let unit = mesh.poses.count == 1 ? "pose" : "poses"
            parts.append("\(Self.compactCount(mesh.poses.count)) \(unit)")
        }
        if shading == .color && !mesh.hasColors && !mesh.vertices.isEmpty {
            parts.append("No vertex color")
        } else if shading == .classes && !mesh.hasClasses && mesh.triangleCount > 0 {
            parts.append("No face classes")
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - Empty & Fallback Views

    private func emptyViewport(
        symbol: String,
        title: String,
        subtitle: String?,
        actionTitle: String?,
        actionID: String,
        bordered: Bool = true,
        action: @escaping () -> Void
    ) -> some View {
        VStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 24, weight: .regular))
                .foregroundStyle(WT.inkTertiary)
            Text(title)
                .font(.system(size: 14.5, weight: .medium))
                .foregroundStyle(WT.inkSecondary)
            if let subtitle {
                Text(subtitle)
                    .font(.system(size: 12.5))
                    .foregroundStyle(WT.inkTertiary)
                    .multilineTextAlignment(.center)
            }
            if let actionTitle {
                Button(action: action) {
                    Text(actionTitle)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(WT.base)
                        .padding(.horizontal, 16)
                        .frame(height: 36)
                        .background(WT.ink, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .frame(minHeight: WT.hitMin)
                        .contentShape(Rectangle())
                }
                .buttonStyle(WitnessPressStyle())
                .accessibilityIdentifier(actionID)
                .padding(.top, 2)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(WT.canvas)
        .clipShape(RoundedRectangle(cornerRadius: bordered ? 12 : 0, style: .continuous))
        .overlay {
            if bordered {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(WT.hairline, lineWidth: 1)
            }
        }
    }

    private var fallbackView: some View {
        ScrollView {
            VStack(spacing: 18) {
                VStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 26, weight: .regular))
                        .foregroundStyle(WT.inkTertiary)
                    Text("Take Details Unavailable")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(WT.ink)
                    Text("Bundle metadata could not be read. You can still export or delete the package.")
                        .font(.system(size: 13.5))
                        .foregroundStyle(WT.inkSecondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.top, 20)
                .padding(.horizontal, 12)

                WitnessSection(title: "Bundle") {
                    WitnessValueRow(title: "Name", value: currentBundle.name, monospaced: false)
                    WitnessDivider()
                    WitnessValueRow(title: "Recorded", value: Self.dateTimeFormatter.string(from: currentBundle.date))
                    if !currentBundle.modeName.isEmpty {
                        WitnessDivider()
                        WitnessValueRow(title: "Mode", value: currentBundle.modeName, monospaced: false)
                    }
                    if !currentBundle.formatSummary.isEmpty {
                        WitnessDivider()
                        WitnessValueRow(title: "Format", value: currentBundle.formatSummary)
                    }
                    if currentBundle.durationSeconds > 0 {
                        WitnessDivider()
                        WitnessValueRow(
                            title: "Duration",
                            value: Formatters.duration(currentBundle.durationSeconds, showTenths: true)
                        )
                    }
                    WitnessDivider()
                    WitnessValueRow(title: "Size", value: Formatters.bytes(currentBundle.sizeBytes))
                    WitnessDivider()
                    WitnessValueRow(
                        title: "Health",
                        value: currentBundle.healthSummary,
                        valueColor: currentBundle.health == .clean ? WT.inkSecondary : WT.healthColor(currentBundle.health),
                        monospaced: false
                    )
                    if currentBundle.unfinished || currentBundle.recovered {
                        WitnessDivider()
                        WitnessValueRow(
                            title: "State",
                            value: currentBundle.unfinished ? "Unfinished" : "Recovered",
                            valueColor: WT.warn,
                            monospaced: false
                        )
                    }
                    WitnessDivider()
                    WitnessValueRow(
                        title: "Storage",
                        value: currentBundle.isExternal ? "External" : "iPhone",
                        monospaced: false
                    )
                    if !currentBundle.notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        WitnessDivider()
                        WitnessValueRow(title: "Notes", value: currentBundle.notes, monospaced: false)
                    }
                }

                VStack(spacing: 10) {
                    Button {
                        WT.hapticLight()
                        showExport = true
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "square.and.arrow.up")
                                .font(.system(size: 14, weight: .semibold))
                            Text("Export Bundle")
                                .font(.system(size: 15, weight: .semibold))
                        }
                        .foregroundStyle(WT.base)
                        .frame(maxWidth: .infinity, minHeight: WT.hitMin)
                        .background(WT.ink, in: RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(WitnessPressStyle())
                    .accessibilityIdentifier("inspector.fallback.export")

                    Button {
                        WT.hapticLight()
                        videoLoadToken &+= 1
                        playback.teardown()
                        onClose()
                    } label: {
                        Text("Done")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(WT.ink)
                            .frame(maxWidth: .infinity, minHeight: WT.hitMin)
                            .background(WT.row, in: RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous)
                                    .strokeBorder(WT.hairlineSoft, lineWidth: WT.hairlineWidth)
                            }
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(WitnessPressStyle())
                    .accessibilityIdentifier("inspector.fallback.done")

                    InPlaceConfirmButton(
                        title: "Delete Recording",
                        confirmTitle: "Delete",
                        prompt: "Permanently delete \(currentBundle.name)? This cannot be undone.",
                        accessibilityID: "inspector.fallback.delete"
                    ) {
                        let target = currentBundle
                        Task { @MainActor in
                            await store.backend?.deleteRecording(target)
                            videoLoadToken &+= 1
                            playback.teardown()
                            onClose()
                        }
                    }
                }
            }
            .frame(maxWidth: 560)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 16)
            .padding(.bottom, 28)
        }
        .scrollEdgeEffectStyle(.soft, for: .vertical)
    }

    // MARK: - Loading & Actions

    @MainActor
    private func loadBundle() async {
        videoLoadToken &+= 1
        playback.clearVideo(resetTime: true)

        let synced = store.recordings.first(where: { $0.id == bundle.id }) ?? bundle
        currentBundle = synced
        detail = nil
        mesh = MeshData()
        isLoading = true
        isLoadingMesh = false
        userPickedTab = false
        selectedVideoID = nil
        isApplyingLook = false
        mediaMode = .video
        hdriImage = nil
        hdriPixelSize = nil
        plateImages = [:]
        failedPlateURLs = []
        didLoadStills = false
        meshPoseSource = .none
        playback.store = store
        selectedPlateIndex = 0
        isStillZoomed = false
        cachedTicks = []

        let startTab = initialTab ?? Self.defaultTab(for: synced)
        selectedTab = startTab
        router.inspectorTab = startTab

        let loaded = await store.backend?.loadDetail(for: synced)
        guard !Task.isCancelled else { return }

        detail = loaded
        if let loaded {
            meshPoseSource = Self.resolveMeshPoseSource(for: loaded)
        }
        isLoading = false

        guard let loaded else {
            syncPlaybackMetrics()
            return
        }

        if let latest = store.recordings.first(where: { $0.id == bundle.id }) {
            currentBundle = latest
        } else {
            currentBundle = loaded.bundle
        }

        let initialVideo = loaded.videos.first(where: \.isMain) ?? loaded.videos.first
        selectedVideoID = initialVideo?.id

        if !loaded.videos.isEmpty {
            mediaMode = .video
        } else if loaded.hdriPreviewURL != nil {
            mediaMode = .hdri
        } else if !loaded.cleanPlateURLs.isEmpty {
            mediaMode = .plates
        }

        if let initialVideo {
            loadVideoStream(initialVideo, look: playbackLook, seekTo: 0, resumePlaying: false)
        } else {
            playback.clearVideo(resetTime: true)
        }

        syncPlaybackMetrics()
        rebuildTimelineTicks()

        isLoadingMesh = true
        let meshTask = Task { @MainActor in
            await store.backend?.loadMesh(for: loaded) ?? MeshData()
        }
        let stillsTask = Task { @MainActor in
            await loadStillImages(for: loaded)
        }

        let loadedMesh = await withTaskCancellationHandler {
            await meshTask.value
        } onCancel: {
            meshTask.cancel()
            stillsTask.cancel()
        }

        guard !Task.isCancelled else {
            stillsTask.cancel()
            return
        }

        mesh = loadedMesh
        isLoadingMesh = false

        if initialTab == nil && !userPickedTab {
            let refined = Self.defaultTab(for: loaded, mesh: loadedMesh)
            selectedTab = refined
            router.inspectorTab = refined
        }

        syncPlaybackMetrics()
        rebuildTimelineTicks()

        await withTaskCancellationHandler {
            await stillsTask.value
        } onCancel: {
            stillsTask.cancel()
        }
    }

    private func isTrackedVideo(_ video: VideoStreamRef?, in detail: RecordingDetail) -> Bool {
        guard let video, !mesh.poses.isEmpty else { return false }
        switch meshPoseSource {
        case .scan:
            return video.id == "scan"
        case .take:
            return video.id == "back"
        case .none:
            return false
        }
    }

    /// Mirrors `BundleLibrary.loadMesh(for:)`'s pose-file selection so the 3D frustum and
    /// playback clock only bind to the video stream matching the loaded `path.csv`.
    private static func resolveMeshPoseSource(for detail: RecordingDetail) -> MeshPoseSource {
        let root = detail.bundle.url
        let fm = FileManager.default
        func isNonEmpty(_ rel: String) -> Bool {
            let p = root.appending(path: rel).path
            return ((try? fm.attributesOfItem(atPath: p)[.size] as? NSNumber)?.int64Value ?? 0) > 0
        }
        let loadedFromScan = isNonEmpty("scan/room_colored.ply") || isNonEmpty("scan/room.obj")
        let hasTakePath = fm.fileExists(atPath: root.appending(path: "take/path.csv").path)
        let hasScanPath = fm.fileExists(atPath: root.appending(path: "scan/path.csv").path)
        if hasTakePath, (detail.scanSharesSpace || !hasScanPath || !loadedFromScan) {
            return .take
        }
        if hasScanPath {
            return .scan
        }
        if hasTakePath {
            return .take
        }
        return .none
    }

    nonisolated private static func downsampleStill(at url: URL, maxPixelSize: Int = 1600) -> UIImage? {
        guard !Task.isCancelled else { return nil }
        let sourceOptions: [CFString: Any] = [
            kCGImageSourceShouldCache: false
        ]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary),
              !Task.isCancelled else {
            return nil
        }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }

    nonisolated private static func imagePixelSize(at url: URL) -> CGSize? {
        let opts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, opts as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, opts as CFDictionary) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? NSNumber,
              let h = props[kCGImagePropertyPixelHeight] as? NSNumber,
              w.doubleValue.isFinite, h.doubleValue.isFinite,
              w.doubleValue > 0, h.doubleValue > 0 else {
            return nil
        }
        return CGSize(width: w.doubleValue, height: h.doubleValue)
    }

    @MainActor
    private func loadStillImages(for loaded: RecordingDetail) async {
        let hdriURL = loaded.hdriPreviewURL
        let plateURLs = loaded.cleanPlateURLs
        let initialIndex = min(max(selectedPlateIndex, 0), max(0, plateURLs.count - 1))
        let initialPlateURL = plateURLs.indices.contains(initialIndex) ? plateURLs[initialIndex] : nil
        guard hdriURL != nil || initialPlateURL != nil else {
            didLoadStills = true
            return
        }
        let work = Task.detached(priority: .userInitiated) { () -> (UIImage?, CGSize?, UIImage?) in
            let hdri = hdriURL.flatMap { Self.downsampleStill(at: $0, maxPixelSize: 1600) }
            let hdriSize = hdriURL.flatMap { Self.imagePixelSize(at: $0) }
            guard !Task.isCancelled else { return (hdri, hdriSize, nil) }
            let plate = initialPlateURL.flatMap { Self.downsampleStill(at: $0, maxPixelSize: 1600) }
            return (hdri, hdriSize, plate)
        }
        let decoded = await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }
        guard !Task.isCancelled else { return }
        hdriImage = decoded.0
        hdriPixelSize = decoded.1
        if let initialPlateURL, plateImages[initialPlateURL] == nil {
            let currentURLs = detail?.cleanPlateURLs ?? plateURLs
            let currentIndex = min(max(selectedPlateIndex, 0), max(0, currentURLs.count - 1))
            if currentURLs.indices.contains(currentIndex), currentURLs[currentIndex] == initialPlateURL {
                if let img = decoded.2 {
                    plateImages = [initialPlateURL: img]
                    failedPlateURLs.remove(initialPlateURL)
                } else {
                    failedPlateURLs.insert(initialPlateURL)
                }
            }
        }
        didLoadStills = true
    }

    @MainActor
    private func loadCleanPlateIfNeeded(at url: URL) async {
        guard plateImages[url] == nil, !failedPlateURLs.contains(url) else { return }
        let work = Task.detached(priority: .userInitiated) { () -> UIImage? in
            Self.downsampleStill(at: url, maxPixelSize: 1600)
        }
        let image = await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }
        guard !Task.isCancelled else { return }
        if let image {
            // Retain only the selected downsampled plate to prevent OOM on large plate sets.
            plateImages = [url: image]
            failedPlateURLs.remove(url)
        } else {
            failedPlateURLs.insert(url)
        }
    }

    private func loadVideoStream(
        _ video: VideoStreamRef,
        look: Setup.Screen.PreviewLook,
        seekTo: Double?,
        resumePlaying: Bool
    ) {
        videoLoadToken &+= 1
        let token = videoLoadToken
        isApplyingLook = true
        Task { @MainActor in
            let composition = await store.backend?.makePlaybackComposition(for: video, look: look)
            guard token == videoLoadToken else { return }
            isApplyingLook = false
            playback.loadVideo(
                video,
                composition: composition,
                seekTo: seekTo,
                resumePlaying: resumePlaying && selectedTab != .audio && selectedTab != .data
            )
            syncPlaybackMetrics()
            rebuildTimelineTicks()
        }
    }

    private func switchVideo(to video: VideoStreamRef) {
        guard video.id != selectedVideoID else { return }
        WT.hapticSelect()
        let savedTime = playback.currentTime
        let wasPlaying = playback.isPlaying
        selectedVideoID = video.id
        loadVideoStream(video, look: playbackLook, seekTo: savedTime, resumePlaying: wasPlaying)
    }

    private func switchLook(to look: Setup.Screen.PreviewLook) {
        guard look != playbackLook else { return }
        WT.hapticSelect()
        playbackLook = look
        guard let video = activeVideo else { return }
        videoLoadToken &+= 1
        let token = videoLoadToken
        isApplyingLook = true
        Task { @MainActor in
            let composition = await store.backend?.makePlaybackComposition(for: video, look: look)
            guard token == videoLoadToken else { return }
            isApplyingLook = false
            if playback.activeVideoID == video.id {
                playback.applyComposition(composition)
            } else {
                playback.loadVideo(
                    video,
                    composition: composition,
                    seekTo: playback.currentTime,
                    resumePlaying: playback.isPlaying
                )
            }
        }
    }

    private func selectMediaMode(_ mode: VisualMediaMode) {
        guard mode != mediaMode else { return }
        WT.hapticSelect()
        stillZoomResetToken &+= 1
        isStillZoomed = false
        withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
            mediaMode = mode
        }
    }

    private func toggleFlag() {
        WT.hapticSelect()
        let target = currentBundle
        currentBundle.flagged.toggle()
        Task { @MainActor in
            await store.backend?.toggleFlag(target)
            if let updated = store.recordings.first(where: { $0.id == target.id }) {
                currentBundle = updated
            }
        }
    }

    private func handleJumpToTime(_ seconds: Double, detail: RecordingDetail) {
        let hasMeshContent = !mesh.isEmpty || currentBundle.hasMesh || detail.meshURL != nil
        let hasVideoContent = !detail.videos.isEmpty || currentBundle.hasVideo
        let targetTab: InspectorTab
        if hasMeshContent && hasVideoContent {
            targetTab = .split
        } else if hasVideoContent {
            targetTab = .video
        } else if hasMeshContent {
            targetTab = .space
        } else if !detail.depthStreams.isEmpty {
            targetTab = .depth
        } else {
            targetTab = .video
        }
        if !detail.videos.isEmpty {
            mediaMode = .video
        }
        userPickedTab = true
        withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
            selectedTab = targetTab
        }
        router.inspectorTab = targetTab
        playback.pause()
        playback.seek(to: max(0, seconds))
        WT.hapticLight()
    }

    private func handleAppend(mode: CaptureMode, submode: String?) {
        let target = currentBundle
        let backend = store.backend
        videoLoadToken &+= 1
        playback.teardown()
        onClose()
        router.dismissAll()
        Task { @MainActor in
            await Task.yield()
            backend?.startAppendCapture(into: target, mode: mode, submode: submode)
        }
    }

    private func syncPlaybackMetrics() {
        playback.updateMetrics(fallbackDuration: computedFallbackDuration, fps: computedActiveFPS)
    }

    private func rebuildTimelineTicks() {
        guard let detail, effectiveDuration > 0 else {
            cachedTicks = []
            return
        }
        let duration = effectiveDuration
        let t0 = detail.firstHostTime
        var seen = Set<Int>()
        var ticks: [TimelineTick] = []

        func appendTick(seconds: Double, kind: TimelineTick.Kind) {
            guard seconds.isFinite, seconds >= -0.05, seconds <= duration + 0.05 else { return }
            let frac = min(max(seconds / duration, 0), 1)
            let bucket = Int((frac * 600).rounded()) * 4 + kind.rawValue
            if seen.insert(bucket).inserted {
                ticks.append(TimelineTick(fraction: frac, kind: kind))
            }
        }

        for marker in detail.markers {
            var rel = marker.relativeSeconds
            if (!rel.isFinite || rel < 0), t0 > 0 {
                rel = marker.tHost - t0
            }
            switch marker.kind.lowercased() {
            case "marker":
                appendTick(seconds: rel, kind: .marker)
            case "slate", "chirp":
                appendTick(seconds: rel, kind: .slate)
            case "drop":
                appendTick(seconds: rel, kind: .drop)
            default:
                break
            }
        }

        for event in detail.slateEvents {
            appendTick(seconds: event.tHostScheduled - t0, kind: .slate)
        }

        for drop in detail.drops where drop.kind != .ignoredBoundary {
            appendTick(seconds: drop.tHost - t0, kind: .drop)
        }

        ticks.sort { $0.kind.rawValue < $1.kind.rawValue }
        cachedTicks = ticks
    }

    // MARK: - Formatting & Tab Helpers

    private func hasContent(for tab: InspectorTab) -> Bool {
        guard let detail else {
            switch tab {
            case .split:
                return currentBundle.hasVideo || currentBundle.hasMesh || currentBundle.hasHDRI
                    || currentBundle.hasCleanPlate || currentBundle.hasDepth
            case .video:
                return currentBundle.hasVideo || currentBundle.hasHDRI || currentBundle.hasCleanPlate
            case .space:
                return currentBundle.hasMesh || currentBundle.hasObjectScan || currentBundle.hasRoomPlan
            case .depth:
                return currentBundle.hasDepth
            case .audio:
                return currentBundle.hasRoomTone || currentBundle.hasIR || currentBundle.hasVideo
            case .data:
                return true
            }
        }
        let hasStills = detail.hdriPreviewURL != nil || !detail.cleanPlateURLs.isEmpty
        let hasVisual = !detail.videos.isEmpty || hasStills
        let hasSpace = !mesh.isEmpty || isLoadingMesh || detail.meshURL != nil
            || detail.objectUSDZURL != nil || detail.roomPlanUSDZURL != nil
        let hasDepth = !detail.depthStreams.isEmpty
        let hasAudio = !detail.audioTracks.isEmpty || detail.roomTone != nil
            || !detail.irSnapshots.isEmpty || !detail.wildTracks.isEmpty
        switch tab {
        case .split:
            return (hasVisual && hasSpace) || (hasVisual && hasDepth)
                || (hasSpace && hasDepth) || (!detail.videos.isEmpty && hasStills)
        case .video:
            return hasVisual
        case .space:
            return hasSpace
        case .depth:
            return hasDepth
        case .audio:
            return hasAudio
        case .data:
            return true
        }
    }

    private func videoSpecLine(_ video: VideoStreamRef) -> String {
        var parts: [String] = []
        if video.width > 0 && video.height > 0 {
            parts.append("\(video.width)×\(video.height)")
        }
        if video.fps > 0 {
            parts.append("\(Setup.Camera.formatFPS(video.fps)) fps")
        }
        parts.append(WT.colorSpaceLabel(video.colorSpace))
        if video.bitDepth > 0 {
            let sub = video.chromaSubsampling.isEmpty ? "" : " \(video.chromaSubsampling)"
            parts.append("\(video.bitDepth)-bit\(sub)")
        }
        if !video.codec.isEmpty {
            parts.append(video.codec)
        }
        return parts.joined(separator: " · ")
    }

    private func hdriMetaText(detail: RecordingDetail) -> String {
        var parts: [String] = ["2:1 Equirectangular"]
        if let px = hdriPixelSize, px.width.isFinite, px.height.isFinite {
            let w = Int(px.width.rounded())
            let h = Int(px.height.rounded())
            if w > 0 && h > 0 {
                parts.append("\(w)×\(h)")
            }
        } else if let image = hdriImage {
            let w = Int((image.size.width * image.scale).rounded())
            let h = Int((image.size.height * image.scale).rounded())
            if w > 0 && h > 0 {
                parts.append("\(w)×\(h)")
            }
        }
        if detail.hdriEXRURL != nil { parts.append("EXR") }
        if detail.hdriHDRURL != nil { parts.append("HDR") }
        return parts.joined(separator: " · ")
    }

    private static func defaultTab(for b: RecordingBundle) -> InspectorTab {
        if b.hasVideo && b.hasMesh { return .split }
        if b.hasVideo || b.hasHDRI || b.hasCleanPlate { return .video }
        if b.hasMesh || b.hasObjectScan || b.hasRoomPlan { return .space }
        if b.hasDepth { return .depth }
        if b.hasRoomTone || b.hasIR { return .audio }
        return .data
    }

    private static func defaultTab(for detail: RecordingDetail, mesh: MeshData) -> InspectorTab {
        let b = detail.bundle
        let hasVideo = !detail.videos.isEmpty || b.hasVideo
        let hasMesh = !mesh.isEmpty || b.hasMesh || detail.meshURL != nil
        let hasHDRI = detail.hdriPreviewURL != nil || b.hasHDRI
        let hasCleanPlate = !detail.cleanPlateURLs.isEmpty || b.hasCleanPlate
        let hasObject = detail.objectUSDZURL != nil || b.hasObjectScan
        let hasRoom = detail.roomPlanUSDZURL != nil || b.hasRoomPlan
        let hasDepth = !detail.depthStreams.isEmpty || b.hasDepth
        let hasAudio = b.hasRoomTone || b.hasIR || detail.roomTone != nil
            || !detail.irSnapshots.isEmpty || !detail.audioTracks.isEmpty || !detail.wildTracks.isEmpty
        if hasVideo && hasMesh { return .split }
        if hasVideo || hasHDRI || hasCleanPlate { return .video }
        if hasMesh || hasObject || hasRoom { return .space }
        if hasDepth { return .depth }
        if hasAudio { return .audio }
        return .data
    }

    private static func compactCount(_ count: Int) -> String {
        if count >= 1_000_000 {
            return String(format: "%.1fM", Double(count) / 1_000_000.0)
        }
        if count >= 1_000 {
            let k = Double(count) / 1_000.0
            return k >= 100 ? String(format: "%.0fk", k) : String(format: "%.1fk", k)
        }
        return "\(count)"
    }
}

// MARK: - Supporting Models

private enum VisualMediaMode: String, CaseIterable, Identifiable, Hashable, Sendable {
    case video, hdri, plates

    var id: String { rawValue }
    var label: String {
        switch self {
        case .video: "Video"
        case .hdri: "HDRI"
        case .plates: "Plates"
        }
    }
}

private struct QuickLookItem: Identifiable, Equatable {
    let url: URL
    var id: String { url.path }
}

private struct TimelineTick: Equatable, Sendable {
    enum Kind: Int, Sendable {
        case marker = 0
        case slate = 1
        case drop = 2
    }
    let fraction: Double
    let kind: Kind
}

// MARK: - Playback Controller

private final class PlaybackObserverBag: @unchecked Sendable {
    var player: AVPlayer?
    var timeToken: Any?
    var endObserver: NSObjectProtocol?
    var statusObservation: NSKeyValueObservation?
    var durationObservation: NSKeyValueObservation?
    var timeControlObservation: NSKeyValueObservation?
    var syntheticTask: Task<Void, Never>?

    func detachItemObservers() {
        statusObservation?.invalidate()
        statusObservation = nil
        durationObservation?.invalidate()
        durationObservation = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
    }

    func detachAll() {
        syntheticTask?.cancel()
        syntheticTask = nil
        detachItemObservers()
        timeControlObservation?.invalidate()
        timeControlObservation = nil
        if let timeToken, let player {
            player.removeTimeObserver(timeToken)
            self.timeToken = nil
        }
        player?.pause()
    }

    deinit {
        detachAll()
    }
}

@MainActor
@Observable
private final class InspectorPlaybackController {
    @ObservationIgnored let player = AVPlayer()
    @ObservationIgnored let glimpse = SpaceVideoGlimpse()
    @ObservationIgnored private let bag = PlaybackObserverBag()
    @ObservationIgnored weak var store: WitnessStore?
    @ObservationIgnored private var attachedItem: AVPlayerItem?
    @ObservationIgnored private var itemGeneration: UInt64 = 0
    @ObservationIgnored private var seekGeneration: UInt64 = 0
    @ObservationIgnored private var isSeeking: Bool = false
    @ObservationIgnored private var pendingSeekTime: Double?
    @ObservationIgnored private var deferredSeekTime: Double?
    @ObservationIgnored private var pendingPlayAfterSeek: Bool = false
    @ObservationIgnored private var isScrubbing: Bool = false
    @ObservationIgnored private var wasPlayingBeforeScrub: Bool = false
    @ObservationIgnored private var didReachEnd: Bool = false

    var currentTime: Double = 0
    var itemDuration: Double = 0
    var fallbackDuration: Double = 0
    var activeFPS: Double = 30
    var isPlaying: Bool = false
    var hasVideoItem: Bool = false
    var isItemReady: Bool = false
    var activeVideoID: String?
    var videoError: String?

    var effectiveDuration: Double {
        if hasVideoItem, itemDuration > 0 { return itemDuration }
        return fallbackDuration
    }

    init() {
        player.actionAtItemEnd = .pause
        bag.player = player
        ensureTimeControlObserver()
    }

    func updateMetrics(fallbackDuration: Double, fps: Double) {
        self.fallbackDuration = fallbackDuration.isFinite ? max(0, fallbackDuration) : 0
        self.activeFPS = (fps.isFinite && fps > 0) ? fps : 30
        let dur = effectiveDuration
        if dur > 0, currentTime > dur {
            currentTime = dur
        }
    }

    func loadVideo(
        _ video: VideoStreamRef,
        composition: AVVideoComposition?,
        seekTo targetTime: Double?,
        resumePlaying: Bool
    ) {
        stopSyntheticClock()
        player.pause()
        detachGlimpse()
        bag.detachItemObservers()

        itemGeneration &+= 1
        seekGeneration &+= 1
        let itemGen = itemGeneration

        isSeeking = false
        pendingSeekTime = nil
        deferredSeekTime = nil
        pendingPlayAfterSeek = false
        isScrubbing = false
        wasPlayingBeforeScrub = false
        didReachEnd = false
        isItemReady = false
        itemDuration = 0
        videoError = nil
        activeVideoID = video.id
        hasVideoItem = true
        if video.fps > 0, video.fps.isFinite {
            activeFPS = video.fps
        }

        guard FileManager.default.fileExists(atPath: video.url.path) else {
            player.replaceCurrentItem(with: nil)
            hasVideoItem = false
            isPlaying = false
            videoError = "Video file is missing"
            return
        }

        let asset = AVURLAsset(url: video.url)
        let item = AVPlayerItem(asset: asset)
        item.videoComposition = composition
        glimpse.isComposedUpright = (composition != nil)
        item.add(glimpse.output)
        attachedItem = item

        let requestedTime = max(0, targetTime ?? 0)
        currentTime = requestedTime
        if requestedTime > 0.001 {
            deferredSeekTime = requestedTime
        }
        pendingPlayAfterSeek = resumePlaying
        isPlaying = resumePlaying

        bag.statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] observed, _ in
            let statusRaw = observed.status.rawValue
            let errMsg = observed.error?.localizedDescription
            let dur = observed.duration
            let durSeconds: Double? = (dur.isValid && dur.isNumeric && dur.seconds.isFinite && dur.seconds > 0) ? dur.seconds : nil
            Task { @MainActor [weak self] in
                self?.handleItemStatus(
                    generation: itemGen,
                    statusRaw: statusRaw,
                    errorMessage: errMsg,
                    durationSeconds: durSeconds
                )
            }
        }

        bag.durationObservation = item.observe(\.duration, options: [.new]) { [weak self] observed, _ in
            let dur = observed.duration
            let durSeconds: Double? = (dur.isValid && dur.isNumeric && dur.seconds.isFinite && dur.seconds > 0) ? dur.seconds : nil
            guard let durSeconds else { return }
            Task { @MainActor [weak self] in
                guard let self, self.itemGeneration == itemGen else { return }
                self.itemDuration = durSeconds
            }
        }

        bag.endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleDidPlayToEnd(generation: itemGen)
            }
        }

        ensureTimeControlObserver()
        ensureTimeObserver()
        player.replaceCurrentItem(with: item)
    }

    func applyComposition(_ composition: AVVideoComposition?) {
        guard let item = player.currentItem else { return }
        item.videoComposition = composition
        glimpse.isComposedUpright = (composition != nil)
        glimpse.reset()
        if !isPlaying, item.status == .readyToPlay {
            seek(to: currentTime)
        }
    }

    func clearVideo(resetTime: Bool) {
        stopSyntheticClock()
        player.pause()
        detachGlimpse()
        bag.detachItemObservers()
        itemGeneration &+= 1
        seekGeneration &+= 1
        player.replaceCurrentItem(with: nil)

        isSeeking = false
        pendingSeekTime = nil
        deferredSeekTime = nil
        pendingPlayAfterSeek = false
        isScrubbing = false
        wasPlayingBeforeScrub = false
        didReachEnd = false
        isPlaying = false
        hasVideoItem = false
        isItemReady = false
        activeVideoID = nil
        itemDuration = 0
        videoError = nil
        if resetTime {
            currentTime = 0
        }
        InspectorPlaybackAudioSession.deactivate(owner: "videoPlayer", store: store)
    }

    func teardown() {
        stopSyntheticClock()
        detachGlimpse()
        itemGeneration &+= 1
        seekGeneration &+= 1
        bag.detachAll()
        player.replaceCurrentItem(with: nil)

        isSeeking = false
        pendingSeekTime = nil
        deferredSeekTime = nil
        pendingPlayAfterSeek = false
        isScrubbing = false
        wasPlayingBeforeScrub = false
        isPlaying = false
        hasVideoItem = false
        isItemReady = false
        activeVideoID = nil
        InspectorPlaybackAudioSession.deactivate(owner: "videoPlayer", store: store)
    }

    func togglePlayPause() {
        if isPlaying {
            pause()
        } else {
            play()
        }
    }

    func play() {
        isScrubbing = false
        wasPlayingBeforeScrub = false
        let dur = effectiveDuration
        guard dur > 0 else { return }

        if hasVideoItem, let item = player.currentItem {
            guard item.status != .failed else {
                isPlaying = false
                return
            }
            InspectorPlaybackAudioSession.activate(owner: "videoPlayer", store: store)
            if item.status == .unknown || !isItemReady {
                pendingPlayAfterSeek = true
                isPlaying = true
                return
            }
            if didReachEnd || currentTime >= dur - 0.04 {
                didReachEnd = false
                isPlaying = true
                seek(to: 0, playWhenDone: true)
            } else if isSeeking {
                pendingPlayAfterSeek = true
                isPlaying = true
            } else {
                ensureTimeControlObserver()
                ensureTimeObserver()
                player.play()
                isPlaying = true
            }
        } else {
            if didReachEnd || currentTime >= dur - 0.02 {
                currentTime = 0
                didReachEnd = false
            }
            isPlaying = true
            startSyntheticClock()
        }
    }

    func pause() {
        isPlaying = false
        pendingPlayAfterSeek = false
        stopSyntheticClock()
        player.pause()
        InspectorPlaybackAudioSession.deactivate(owner: "videoPlayer", store: store)
    }

    func step(frames: Int) {
        pause()
        let fps = max(1.0, activeFPS)
        let currentFrame = (currentTime * fps).rounded()
        let targetFrame = max(0, currentFrame + Double(frames))
        seek(to: targetFrame / fps)
    }

    func beginScrub() {
        guard !isScrubbing else { return }
        isScrubbing = true
        wasPlayingBeforeScrub = isPlaying
        if isPlaying {
            pause()
        }
    }

    func scrub(to seconds: Double) {
        seek(to: seconds)
    }

    func endScrub(at seconds: Double) {
        let clamped = clampTime(seconds)
        if abs(clamped - currentTime) > 0.0005 {
            seek(to: clamped)
        }
        isScrubbing = false
        let shouldResume = wasPlayingBeforeScrub
        wasPlayingBeforeScrub = false
        if shouldResume, effectiveDuration > 0, clamped < effectiveDuration - 0.04 {
            play()
        }
    }

    func seek(to seconds: Double, playWhenDone: Bool = false) {
        let clamped = clampTime(seconds)
        currentTime = clamped
        if effectiveDuration > 0, clamped < effectiveDuration - 0.04 {
            didReachEnd = false
        }

        guard hasVideoItem, let item = player.currentItem else {
            if playWhenDone { play() }
            return
        }
        guard item.status != .failed else { return }

        if playWhenDone {
            pendingPlayAfterSeek = true
        }
        if item.status == .unknown || !isItemReady {
            deferredSeekTime = clamped
            return
        }
        deferredSeekTime = nil
        if isSeeking {
            pendingSeekTime = clamped
            return
        }
        performSeek(to: clamped)
    }

    private func performSeek(to seconds: Double) {
        isSeeking = true
        pendingSeekTime = nil
        seekGeneration &+= 1
        let gen = seekGeneration
        let target = CMTime(seconds: seconds, preferredTimescale: 60_000)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.seekGeneration == gen else { return }
                if let next = self.pendingSeekTime {
                    self.pendingSeekTime = nil
                    self.performSeek(to: next)
                } else {
                    self.isSeeking = false
                    if self.pendingPlayAfterSeek {
                        self.pendingPlayAfterSeek = false
                        InspectorPlaybackAudioSession.activate(owner: "videoPlayer", store: self.store)
                        self.player.play()
                        self.isPlaying = true
                    }
                }
            }
        }
    }

    private func ensureTimeControlObserver() {
        guard bag.timeControlObservation == nil else { return }
        bag.player = player
        bag.timeControlObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] observed, _ in
            let statusRaw = observed.timeControlStatus.rawValue
            Task { @MainActor [weak self] in
                guard let self,
                      let status = AVPlayer.TimeControlStatus(rawValue: statusRaw),
                      status == .paused,
                      self.player.timeControlStatus == .paused else { return }
                guard self.hasVideoItem,
                      self.isItemReady,
                      self.isPlaying,
                      !self.isSeeking,
                      !self.isScrubbing,
                      !self.pendingPlayAfterSeek else { return }
                self.isPlaying = false
                InspectorPlaybackAudioSession.deactivate(owner: "videoPlayer", store: self.store)
            }
        }
    }

    private func ensureTimeObserver() {
        guard bag.timeToken == nil else { return }
        bag.player = player
        let interval = CMTime(value: 1, timescale: 30)
        bag.timeToken = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            let seconds: Double? = (time.isValid && time.isNumeric && time.seconds.isFinite) ? time.seconds : nil
            MainActor.assumeIsolated {
                self?.handlePeriodicTime(seconds)
            }
        }
    }

    private func handlePeriodicTime(_ seconds: Double?) {
        guard hasVideoItem, isItemReady, deferredSeekTime == nil, !isScrubbing, !isSeeking, let seconds else { return }
        let clamped = max(0, seconds)
        if itemDuration > 0 {
            currentTime = min(clamped, itemDuration)
        } else {
            currentTime = clamped
        }
    }

    private func handleItemStatus(
        generation: UInt64,
        statusRaw: Int,
        errorMessage: String?,
        durationSeconds: Double?
    ) {
        guard itemGeneration == generation, let status = AVPlayerItem.Status(rawValue: statusRaw) else { return }
        if let durationSeconds {
            itemDuration = durationSeconds
        }
        switch status {
        case .readyToPlay:
            isItemReady = true
            videoError = nil
            if let deferred = deferredSeekTime {
                deferredSeekTime = nil
                let clamped = clampTime(deferred)
                currentTime = clamped
                if pendingPlayAfterSeek, effectiveDuration > 0, clamped >= effectiveDuration - 0.04 {
                    pendingPlayAfterSeek = false
                    isPlaying = false
                    didReachEnd = true
                }
                performSeek(to: clamped)
            } else if pendingPlayAfterSeek, !isSeeking {
                pendingPlayAfterSeek = false
                InspectorPlaybackAudioSession.activate(owner: "videoPlayer", store: store)
                player.play()
                isPlaying = true
            }
        case .failed:
            isItemReady = false
            isPlaying = false
            pendingPlayAfterSeek = false
            deferredSeekTime = nil
            videoError = errorMessage ?? "Unable to play video"
        case .unknown:
            break
        @unknown default:
            break
        }
    }

    private func handleDidPlayToEnd(generation: UInt64) {
        guard itemGeneration == generation else { return }
        player.pause()
        isPlaying = false
        pendingPlayAfterSeek = false
        didReachEnd = true
        if effectiveDuration > 0 {
            currentTime = effectiveDuration
        }
        InspectorPlaybackAudioSession.deactivate(owner: "videoPlayer", store: store)
    }

    private func startSyntheticClock() {
        stopSyntheticClock()
        bag.syntheticTask = Task { @MainActor [weak self] in
            var last = ContinuousClock.now
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(33))
                guard !Task.isCancelled, let self, self.isPlaying, !self.hasVideoItem else { break }
                let now = ContinuousClock.now
                let elapsed = now - last
                last = now
                let dt = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) * 1e-18
                let dur = self.effectiveDuration
                guard dur > 0 else {
                    self.isPlaying = false
                    break
                }
                let next = self.currentTime + min(max(dt, 0), 0.25)
                if next >= dur {
                    self.currentTime = dur
                    self.isPlaying = false
                    self.didReachEnd = true
                    break
                } else {
                    self.currentTime = next
                }
            }
        }
    }

    private func stopSyntheticClock() {
        bag.syntheticTask?.cancel()
        bag.syntheticTask = nil
    }

    private func detachGlimpse() {
        if let prev = attachedItem, prev.outputs.contains(where: { $0 === glimpse.output }) {
            prev.remove(glimpse.output)
        }
        attachedItem = nil
        glimpse.isComposedUpright = false
        glimpse.reset()
    }

    private func clampTime(_ seconds: Double) -> Double {
        guard seconds.isFinite else { return 0 }
        let dur = effectiveDuration
        if dur > 0 {
            return min(max(seconds, 0), dur)
        }
        return max(0, seconds)
    }
}

// MARK: - Shared Frame-Accurate Timeline Scrubber

/// Isolates high-frequency `playback.currentTime` observation so `InspectorView.body`
/// (and `MeshData` diffing) does not re-run on every playback tick.
private struct InspectorTimelineHost: View {
    let playback: InspectorPlaybackController
    let duration: Double
    let fps: Double
    let ticks: [TimelineTick]
    let compactRow: Bool

    var body: some View {
        InspectorTimelineBar(
            currentTime: playback.currentTime,
            duration: duration,
            fps: fps,
            isPlaying: playback.isPlaying,
            ticks: ticks,
            compactRow: compactRow,
            onTogglePlay: {
                WT.hapticLight()
                playback.togglePlayPause()
            },
            onStep: { delta in
                WT.hapticSelect()
                playback.step(frames: delta)
            },
            onScrubChanged: { seconds in
                playback.beginScrub()
                playback.scrub(to: seconds)
            },
            onScrubEnded: { seconds in
                playback.endScrub(at: seconds)
            }
        )
    }
}

private struct InspectorDepthHost: View {
    let store: WitnessStore
    let streams: [DepthStreamRef]
    let videos: [VideoStreamRef]
    let playback: InspectorPlaybackController
    let duration: Double

    var body: some View {
        InspectorDepthPane(
            store: store,
            streams: streams,
            currentTime: playback.currentTime,
            duration: duration,
            videos: videos
        )
    }
}

private struct InspectorSpaceHost: View {
    let mesh: MeshData
    let playback: InspectorPlaybackController
    let tracksTime: Bool
    let showGlimpse: Bool
    let shading: SpaceShadingMode
    let cutCeiling: Bool
    let showSurvey: Bool
    let showSun: Bool
    let resetTrigger: Int
    let videoRotationOverride: Int?

    var body: some View {
        SpaceView(
            mesh: mesh,
            time: tracksTime ? playback.currentTime : nil,
            glimpse: showGlimpse ? playback.glimpse : nil,
            shading: shading,
            cutCeiling: cutCeiling,
            showSurvey: showSurvey,
            showSun: showSun,
            isPlaying: playback.isPlaying,
            resetTrigger: resetTrigger,
            videoRotationOverride: videoRotationOverride
        )
    }
}

private struct InspectorTimelineBar: View {
    let currentTime: Double
    let duration: Double
    let fps: Double
    let isPlaying: Bool
    let ticks: [TimelineTick]
    let compactRow: Bool
    let onTogglePlay: () -> Void
    let onStep: (Int) -> Void
    let onScrubChanged: (Double) -> Void
    let onScrubEnded: (Double) -> Void

    @State private var isDragging: Bool = false
    @State private var lastScrubSeconds: Double?
    @GestureState private var isGestureActive: Bool = false

    private var currentText: String {
        Formatters.duration(currentTime, showTenths: true)
    }

    private var durationText: String {
        Formatters.duration(duration, showTenths: true)
    }

    private var frameIndex: Int {
        max(0, Int((currentTime * max(1, fps)).rounded()))
    }

    private var frameText: String {
        String(format: "F %04d", frameIndex)
    }

    var body: some View {
        if compactRow {
            HStack(spacing: 8) {
                transportButtons
                timeReadout
                scrubberTrack
                    .frame(maxWidth: .infinity)
                Text(frameText)
                    .font(WT.mono(11.5, weight: .medium))
                    .foregroundStyle(WT.inkSecondary)
                    .lineLimit(1)
                    .fixedSize()
            }
            .padding(.leading, 6)
            .padding(.trailing, 14)
            .padding(.vertical, 2)
        } else {
            VStack(spacing: 0) {
                scrubberTrack
                    .padding(.horizontal, 12)
                HStack(spacing: 8) {
                    transportButtons
                    Spacer(minLength: 4)
                    timeReadout
                    Rectangle()
                        .fill(WT.hairlineStrong)
                        .frame(width: 1, height: 11)
                    Text(frameText)
                        .font(WT.mono(11.5, weight: .medium))
                        .foregroundStyle(WT.inkSecondary)
                        .lineLimit(1)
                        .fixedSize()
                }
                .padding(.leading, 6)
                .padding(.trailing, 14)
                .padding(.bottom, 4)
            }
        }
    }

    private var transportButtons: some View {
        HStack(spacing: 0) {
            Button {
                onStep(-1)
            } label: {
                Image(systemName: "backward.frame")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(WT.ink)
                    .frame(width: WT.hitMin, height: WT.hitMin)
                    .contentShape(Rectangle())
            }
            .buttonStyle(WitnessPressStyle())
            .accessibilityLabel("Previous frame")
            .accessibilityIdentifier("inspector.step_back")

            Button(action: onTogglePlay) {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(WT.base)
                    .offset(x: isPlaying ? 0 : 1)
                    .frame(width: 34, height: 34)
                    .background(WT.ink, in: .circle)
                    .frame(width: WT.hitMin, height: WT.hitMin)
                    .contentShape(Rectangle())
            }
            .buttonStyle(WitnessPressStyle())
            .accessibilityLabel(isPlaying ? "Pause" : "Play")
            .accessibilityIdentifier("inspector.play_pause")

            Button {
                onStep(1)
            } label: {
                Image(systemName: "forward.frame")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(WT.ink)
                    .frame(width: WT.hitMin, height: WT.hitMin)
                    .contentShape(Rectangle())
            }
            .buttonStyle(WitnessPressStyle())
            .accessibilityLabel("Next frame")
            .accessibilityIdentifier("inspector.step_fwd")
        }
    }

    private var timeReadout: some View {
        HStack(spacing: 0) {
            Text(currentText)
                .foregroundStyle(WT.ink)
            Text(" / \(durationText)")
                .foregroundStyle(WT.inkTertiary)
        }
        .font(WT.mono(12, weight: .medium))
        .lineLimit(1)
        .fixedSize()
    }

    private var scrubberTrack: some View {
        let inset: CGFloat = 6
        let fraction = duration > 0 ? min(max(currentTime / duration, 0), 1) : 0

        return GeometryReader { geo in
            Canvas { ctx, size in
                let usable = max(1, size.width - inset * 2)
                let midY = size.height * 0.5
                let trackH: CGFloat = 6
                let trackRect = CGRect(x: inset, y: midY - trackH * 0.5, width: usable, height: trackH)
                let trackPath = Path(roundedRect: trackRect, cornerRadius: trackH * 0.5)
                ctx.fill(trackPath, with: .color(WT.row))
                ctx.stroke(trackPath, with: .color(WT.hairlineSoft), lineWidth: 0.5)

                let fillW = usable * CGFloat(fraction)
                if fillW > 0.5 {
                    let fillRect = CGRect(x: inset, y: midY - trackH * 0.5, width: fillW, height: trackH)
                    ctx.fill(
                        Path(roundedRect: fillRect, cornerRadius: trackH * 0.5),
                        with: .color(WT.ink.opacity(0.65))
                    )
                }

                for tick in ticks {
                    let x = inset + usable * CGFloat(tick.fraction)
                    let tickH: CGFloat
                    let color: Color
                    switch tick.kind {
                    case .marker:
                        tickH = 12
                        color = WT.ink
                    case .slate:
                        tickH = 14
                        color = WT.warn
                    case .drop:
                        tickH = 16
                        color = WT.tally
                    }
                    let rect = CGRect(x: x - 0.75, y: midY - tickH * 0.5, width: 1.5, height: tickH)
                    ctx.fill(Path(rect), with: .color(color))
                }

                let thumbX = inset + fillW
                let thumbW: CGFloat = 4
                let thumbH: CGFloat = isDragging ? 16 : 12
                let thumbRect = CGRect(
                    x: thumbX - thumbW * 0.5,
                    y: midY - thumbH * 0.5,
                    width: thumbW,
                    height: thumbH
                )
                let thumbPath = Path(roundedRect: thumbRect, cornerRadius: thumbW * 0.5)
                ctx.stroke(thumbPath, with: .color(WT.canvas), lineWidth: 1.5)
                ctx.fill(thumbPath, with: .color(WT.ink))
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($isGestureActive) { _, state, _ in
                        state = true
                    }
                    .onChanged { value in
                        if !isDragging { isDragging = true }
                        let usable = max(1, geo.size.width - inset * 2)
                        let f = min(max((value.location.x - inset) / usable, 0), 1)
                        let target = Double(f) * duration
                        lastScrubSeconds = target
                        onScrubChanged(target)
                    }
                    .onEnded { value in
                        isDragging = false
                        lastScrubSeconds = nil
                        let usable = max(1, geo.size.width - inset * 2)
                        let f = min(max((value.location.x - inset) / usable, 0), 1)
                        onScrubEnded(Double(f) * duration)
                    }
            )
            .onChange(of: isGestureActive) { _, active in
                if !active, isDragging {
                    isDragging = false
                    let target = lastScrubSeconds ?? currentTime
                    lastScrubSeconds = nil
                    onScrubEnded(target)
                }
            }
        }
        .frame(height: WT.hitMin)
        .accessibilityElement()
        .accessibilityLabel("Timeline scrubber")
        .accessibilityValue("\(currentText) of \(durationText), frame \(frameIndex)")
        .accessibilityIdentifier("inspector.scrubber")
        .accessibilityAdjustableAction { direction in
            let delta = max(1.0 / max(1, fps), duration * 0.05)
            switch direction {
            case .increment:
                let next = min(duration, currentTime + delta)
                onScrubChanged(next)
                onScrubEnded(next)
            case .decrement:
                let prev = max(0, currentTime - delta)
                onScrubChanged(prev)
                onScrubEnded(prev)
            @unknown default:
                break
            }
        }
    }
}

// MARK: - Pinch-Zoomable Still Image View (HDRI & Clean Plates)

private struct ZoomableImageView: View {
    let image: UIImage
    @Binding var isZoomed: Bool
    var resetToken: Int = 0

    @State private var scale: CGFloat = 1.0
    @State private var baseScale: CGFloat = 1.0
    @State private var offset: CGSize = .zero
    @State private var baseOffset: CGSize = .zero
    @State private var dragTranslation: CGSize = .zero
    @GestureState private var isPanning: Bool = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geo in
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .frame(width: geo.size.width, height: geo.size.height)
                .scaleEffect(scale)
                .offset(offset)
                .contentShape(Rectangle())
                .gesture(
                    MagnifyGesture()
                        .onChanged { value in
                            let next = min(max(baseScale * value.magnification, 1.0), 6.0)
                            scale = next
                            let raw = CGSize(
                                width: baseOffset.width + dragTranslation.width,
                                height: baseOffset.height + dragTranslation.height
                            )
                            offset = clamp(raw, scale: next, in: geo.size)
                            isZoomed = next > 1.01
                        }
                        .onEnded { _ in
                            if scale <= 1.02 {
                                reset(animated: true)
                            } else {
                                baseScale = scale
                                if !isPanning && dragTranslation == .zero {
                                    baseOffset = offset
                                }
                                isZoomed = true
                            }
                        }
                )
                .simultaneousGesture(
                    DragGesture(minimumDistance: 2)
                        .updating($isPanning) { _, state, _ in
                            state = true
                        }
                        .onChanged { value in
                            dragTranslation = value.translation
                            let raw = CGSize(
                                width: baseOffset.width + dragTranslation.width,
                                height: baseOffset.height + dragTranslation.height
                            )
                            offset = clamp(raw, scale: scale, in: geo.size)
                        }
                        .onEnded { _ in
                            baseOffset = offset
                            dragTranslation = .zero
                        },
                    isEnabled: scale > 1.01
                )
                .onChange(of: isPanning) { _, panning in
                    if !panning, dragTranslation != .zero {
                        baseOffset = offset
                        dragTranslation = .zero
                    }
                }
                .onTapGesture(count: 2) {
                    if scale > 1.01 {
                        reset(animated: true)
                    } else {
                        withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
                            scale = 2.5
                            baseScale = 2.5
                            offset = .zero
                            baseOffset = .zero
                            dragTranslation = .zero
                        }
                        isZoomed = true
                    }
                }
        }
        .clipped()
        .onChange(of: resetToken) { _, _ in
            reset(animated: true)
        }
        .onChange(of: ObjectIdentifier(image)) { _, _ in
            reset(animated: false)
        }
    }

    private func reset(animated: Bool) {
        let apply = {
            scale = 1.0
            baseScale = 1.0
            offset = .zero
            baseOffset = .zero
            dragTranslation = .zero
        }
        if animated {
            withAnimation(WT.motion(WT.quick, reduce: reduceMotion), apply)
        } else {
            apply()
        }
        isZoomed = false
    }

    private func clamp(_ raw: CGSize, scale: CGFloat, in container: CGSize) -> CGSize {
        guard container.width > 1, container.height > 1, image.size.width > 0, image.size.height > 0 else {
            return .zero
        }
        let imgAspect = image.size.width / image.size.height
        let fitted = ViewfinderGeometry.fittedRect(in: container, aspect: imgAspect)
        let maxX = max(0, (fitted.width * scale - container.width) * 0.5)
        let maxY = max(0, (fitted.height * scale - container.height) * 0.5)
        return CGSize(
            width: min(max(raw.width, -maxX), maxX),
            height: min(max(raw.height, -maxY), maxY)
        )
    }
}

// MARK: - Monochrome Inspector Controls

private struct InspectorSegmentOption<Value: Hashable>: Identifiable {
    let value: Value
    let label: String
    let accessibilityID: String
    var dimmed: Bool = false
    var id: Value { value }
}

private struct InspectorSegmentedStrip<Value: Hashable>: View {
    let options: [InspectorSegmentOption<Value>]
    let selection: Value
    var fillEqual: Bool = true
    var scrollable: Bool = false
    var compact: Bool = false
    let onSelect: (Value) -> Void

    @Namespace private var ns
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var trackHeight: CGFloat { compact ? 34 : 38 }
    private var pillHeight: CGFloat { compact ? 28 : 32 }

    var body: some View {
        Group {
            if scrollable {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal) {
                        rowContent
                            .padding(.horizontal, 3)
                    }
                    .scrollIndicators(.hidden)
                    .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                    .mask(EdgeFadeMask(leading: 10, trailing: 18))
                    .onChange(of: selection) { _, newValue in
                        withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
                            proxy.scrollTo(newValue, anchor: .center)
                        }
                    }
                }
            } else {
                rowContent
                    .padding(.horizontal, 3)
            }
        }
        .frame(height: WT.hitMin)
        .background {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(WT.base)
                .overlay {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(WT.hairlineSoft, lineWidth: WT.hairlineWidth)
                }
                .frame(height: trackHeight)
        }
    }

    private var rowContent: some View {
        HStack(spacing: 2) {
            ForEach(options) { option in
                let isSelected = option.value == selection
                Button {
                    guard !isSelected else { return }
                    onSelect(option.value)
                } label: {
                    Text(option.label)
                        .font(.system(size: compact ? 12.5 : 13, weight: isSelected ? .semibold : .medium).monospacedDigit())
                        .foregroundStyle(
                            isSelected ? WT.base : (option.dimmed ? WT.inkTertiary : WT.inkSecondary)
                        )
                        .lineLimit(1)
                        .fixedSize(horizontal: !fillEqual, vertical: false)
                        .minimumScaleFactor(0.82)
                        .padding(.horizontal, fillEqual ? 4 : 11)
                        .frame(maxWidth: fillEqual ? .infinity : nil)
                        .frame(height: pillHeight)
                        .background {
                            if isSelected {
                                if reduceMotion {
                                    RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                                        .fill(WT.ink)
                                } else {
                                    RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                                        .fill(WT.ink)
                                        .matchedGeometryEffect(id: "inspector_seg", in: ns)
                                }
                            }
                        }
                        .frame(minHeight: WT.hitMin)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .id(option.value)
                .accessibilityLabel(option.label)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .accessibilityIdentifier(option.accessibilityID)
            }
        }
    }
}

private struct InspectorMenuChipLabel: View {
    let title: String
    var symbol: String? = nil

    var body: some View {
        HStack(spacing: 5) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(WT.inkSecondary)
            }
            Text(title)
                .font(.system(size: 12.5, weight: .medium).monospacedDigit())
                .foregroundStyle(WT.ink)
                .lineLimit(1)
            Image(systemName: "chevron.up.chevron.down")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(WT.inkSecondary)
        }
        .padding(.horizontal, 10)
        .frame(height: 32)
        .background(WT.row, in: RoundedRectangle(cornerRadius: 8.5, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                .strokeBorder(WT.hairlineSoft, lineWidth: WT.hairlineWidth)
        }
        .frame(minHeight: WT.hitMin)
        .contentShape(Rectangle())
    }
}

private struct InspectorIconButton: View {
    let symbol: String
    let label: String
    let isOn: Bool
    var isAction: Bool = false
    let accessibilityID: String
    let action: () -> Void

    var body: some View {
        let active = isOn && !isAction
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(active ? WT.ink : (isAction ? WT.ink : WT.inkSecondary))
                .frame(width: 34, height: 34)
                .background(
                    active ? WT.ink.opacity(0.16) : WT.row,
                    in: RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                        .strokeBorder(
                            active ? WT.ink.opacity(0.45) : WT.hairline,
                            lineWidth: active ? 1 : WT.hairlineWidth
                        )
                }
                .frame(width: WT.hitMin, height: WT.hitMin)
                .contentShape(Rectangle())
        }
        .buttonStyle(WitnessPressStyle())
        .accessibilityLabel(label)
        .accessibilityValue(isAction ? "" : (isOn ? "On" : "Off"))
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityIdentifier(accessibilityID)
    }
}
