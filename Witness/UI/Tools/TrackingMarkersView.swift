import SwiftUI
import UIKit
import QuartzCore

// MARK: - Full-Screen Prop Tracking Markers & Distortion Grid

struct TrackingMarkersView: View {
    let store: WitnessStore
    var startInCheckerboard: Bool = false
    let onClose: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.scenePhase) private var scenePhase

    @State private var isConfigExpanded = false
    @State private var didApplyInitialStyle = false
    @State private var isVisible = false
    @State private var brightnessGuard: ScreenBrightnessGuard?
    @State private var loggedTapCount = 0
    @State private var showTapTick = false
    @State private var tapTickTask: Task<Void, Never>?
    private struct PendingActorTap {
        let normalized: CGPoint
        let tHost: Double
        let recordedAt: CFTimeInterval
    }

    @State private var recentTapTimes: [CFTimeInterval] = []
    @State private var pendingLockedTaps: [PendingActorTap] = []
    @State private var pendingTapFlushTask: Task<Void, Never>?

    private static let tripleTapWindow: CFTimeInterval = 0.65
    private static let tapTickDurationMs: Int = 180

    private var effectiveStyle: TrackingMarkerConfig.Style {
        (!didApplyInitialStyle && startInCheckerboard) ? .checkerboard : store.trackingMarkers.style
    }

    var body: some View {
        let screenScale = WT.activeScreen?.scale ?? 3
        let style = effectiveStyle
        let isCheckerboard = style == .checkerboard
        let bgColor = TrackingMarkerRenderer.backgroundColor(
            for: store.trackingMarkers.background,
            style: style
        )

        GeometryReader { safeGeo in
            let safeInsets = safeGeo.safeAreaInsets
            let physicalInsets = PhysicalInsets(
                top: safeInsets.top,
                left: layoutDirection == .rightToLeft ? safeInsets.trailing : safeInsets.leading,
                bottom: safeInsets.bottom,
                right: layoutDirection == .rightToLeft ? safeInsets.leading : safeInsets.trailing
            )
            let fullSize = CGSize(
                width: safeGeo.size.width + safeInsets.leading + safeInsets.trailing,
                height: safeGeo.size.height + safeInsets.top + safeInsets.bottom
            )
            let isLandscape = fullSize.width > fullSize.height

            ZStack {
                markerSurface(
                    style: style,
                    physicalInsets: physicalInsets,
                    screenScale: screenScale
                )
                .ignoresSafeArea()

                if !store.trackingMarkers.locked {
                    chromeOverlay(
                        safeSize: safeGeo.size,
                        fullSize: fullSize,
                        physicalInsets: physicalInsets,
                        screenScale: screenScale,
                        isLandscape: isLandscape,
                        isCheckerboard: isCheckerboard
                    )
                    .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(bgColor.ignoresSafeArea())
        .environment(\.colorScheme, .dark)
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .onAppear {
            isVisible = true
            sanitizeConfig()
            if !didApplyInitialStyle {
                didApplyInitialStyle = true
                if startInCheckerboard {
                    store.trackingMarkers.style = .checkerboard
                }
            }
            applyBrightness(store.trackingMarkers.brightness)
        }
        .onChange(of: store.trackingMarkers.brightness) { _, newValue in
            guard isVisible else { return }
            applyBrightness(newValue)
        }
        .onChange(of: scenePhase) { _, newPhase in
            guard isVisible else { return }
            if newPhase == .active {
                applyBrightness(store.trackingMarkers.brightness)
            } else {
                brightnessGuard?.restore()
            }
        }
        .onDisappear {
            isVisible = false
            flushAllPendingLockedTaps()
            tapTickTask?.cancel()
            tapTickTask = nil
            showTapTick = false
            recentTapTimes.removeAll()
            brightnessGuard?.restore()
            if store.trackingMarkers.locked {
                store.trackingMarkers.locked = false
            }
        }
    }

    // MARK: - Full-Bleed Marker Surface

    private func markerSurface(
        style: TrackingMarkerConfig.Style,
        physicalInsets: PhysicalInsets,
        screenScale: CGFloat
    ) -> some View {
        let config = store.trackingMarkers
        return GeometryReader { fullGeo in
            let size = fullGeo.size
            let checkerLayout = style == .checkerboard
                ? TrackingMarkerRenderer.checkerboardLayout(
                    in: size,
                    insets: physicalInsets,
                    configColumns: config.columns,
                    scale: screenScale
                )
                : nil

            ZStack(alignment: .topLeading) {
                Canvas(opaque: true, rendersAsynchronously: false) { context, canvasSize in
                    TrackingMarkerRenderer.draw(
                        in: &context,
                        size: canvasSize,
                        config: config,
                        style: style,
                        insets: physicalInsets,
                        scale: screenScale
                    )
                }
                .frame(width: size.width, height: size.height)
                .contentShape(Rectangle())
                .gesture(
                    SpatialTapGesture(coordinateSpace: .local)
                        .onEnded { value in
                            handleCanvasTap(at: value.location, in: size)
                        }
                )
                .accessibilityElement()
                .accessibilityLabel(canvasAccessibilityLabel(style: style, config: config))
                .accessibilityValue(checkerLayout?.readout ?? "")
                .accessibilityHint(
                    config.locked
                        ? "Triple-tap anywhere or hold top-left corner to unlock"
                        : (config.logActorTaps ? "Tap to log an actor touch point" : "")
                )
                .accessibilityIdentifier("markers.canvas")

                if let checkerLayout {
                    Text(checkerLayout.readout)
                        .font(WT.mono(9.5, weight: .medium))
                        .foregroundStyle(Color(hex: 0x000000, opacity: 0.45))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .frame(
                            width: max(0, checkerLayout.boardRect.maxX - 16),
                            height: max(0, checkerLayout.boardRect.minY - 6),
                            alignment: .bottomTrailing
                        )
                        .offset(x: 16, y: 0)
                        .allowsHitTesting(false)
                        .accessibilityIdentifier("markers.checkerboard_readout")
                }

                if showTapTick {
                    tapTickView(
                        isCheckerboard: style == .checkerboard,
                        background: config.background
                    )
                    .padding(.trailing, 26)
                    .padding(.bottom, 26)
                    .frame(width: size.width, height: size.height, alignment: .bottomTrailing)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }

                if config.locked {
                    UnlockHoldZone(
                        onUnlock: {
                            unlockScreen()
                        },
                        onShortTap: { point in
                            handleCanvasTap(at: point, in: size)
                        }
                    )
                }
            }
            .frame(width: size.width, height: size.height)
        }
        .environment(\.layoutDirection, .leftToRight)
    }

    private func tapTickView(
        isCheckerboard: Bool,
        background: TrackingMarkerConfig.Background
    ) -> some View {
        let fg = isCheckerboard
            ? Color(hex: 0x000000, opacity: 0.45)
            : WT.ink.opacity(0.55)
        let needsBacking = !isCheckerboard && background != .black

        return Canvas { ctx, size in
            var path = Path()
            path.move(to: CGPoint(x: size.width - 1.25, y: 0.75))
            path.addLine(to: CGPoint(x: size.width - 1.25, y: size.height - 1.25))
            path.addLine(to: CGPoint(x: 0.75, y: size.height - 1.25))
            if needsBacking {
                ctx.stroke(
                    path,
                    with: .color(Color(hex: 0x000000, opacity: 0.35)),
                    style: StrokeStyle(lineWidth: 2.5, lineCap: .square, lineJoin: .miter)
                )
            }
            ctx.stroke(
                path,
                with: .color(fg),
                style: StrokeStyle(lineWidth: 1.5, lineCap: .square, lineJoin: .miter)
            )
        }
        .frame(width: 6, height: 6)
    }

    // MARK: - Floating Chrome (Unlocked Only)

    private func chromeOverlay(
        safeSize: CGSize,
        fullSize: CGSize,
        physicalInsets: PhysicalInsets,
        screenScale: CGFloat,
        isLandscape: Bool,
        isCheckerboard: Bool
    ) -> some View {
        let topPad: CGFloat = isLandscape ? 8 : 12
        let bottomPad: CGFloat = isConfigExpanded ? (isLandscape ? 8 : 10) : 6
        let usableHeight = max(180, safeSize.height - topPad - bottomPad)
        let maxPanelHeight: CGFloat = isLandscape
            ? usableHeight
            : min(usableHeight, min(620, safeSize.height > 660 ? safeSize.height - 110 : usableHeight))

        return ZStack(alignment: .bottom) {
            if isConfigExpanded {
                expandedPanel(
                    fullSize: fullSize,
                    physicalInsets: physicalInsets,
                    screenScale: screenScale,
                    isCheckerboard: isCheckerboard,
                    maxPanelHeight: maxPanelHeight
                )
                .transition(
                    reduceMotion
                        ? .opacity
                        : .opacity.combined(with: .scale(scale: 0.96, anchor: .bottom))
                )
            } else {
                collapsedPill
                    .transition(.opacity)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, topPad)
        .padding(.bottom, bottomPad)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
    }

    private var collapsedPill: some View {
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 0) {
                Button {
                    WT.hapticLight()
                    withAnimation(WT.motion(WT.spring, reduce: reduceMotion)) {
                        isConfigExpanded = true
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 14.5, weight: .medium))
                        Text("Configure")
                            .font(.system(size: 13.5, weight: .semibold))
                    }
                    .foregroundStyle(WT.ink)
                    .padding(.leading, 14)
                    .padding(.trailing, 12)
                    .frame(minWidth: WT.hitMin, minHeight: WT.hitMin)
                    .contentShape(Rectangle())
                }
                .buttonStyle(WitnessPressStyle())
                .accessibilityLabel("Configure tracking markers")
                .accessibilityIdentifier("markers.config_toggle")

                Rectangle()
                    .fill(WT.hairlineSoft)
                    .frame(width: WT.hairlineWidth, height: 16)

                Button {
                    lockScreen()
                } label: {
                    Image(systemName: "lock")
                        .font(.system(size: 14.5, weight: .medium))
                        .foregroundStyle(WT.ink)
                        .frame(width: WT.hitMin, height: WT.hitMin)
                        .contentShape(Rectangle())
                }
                .buttonStyle(WitnessPressStyle())
                .accessibilityLabel("Lock screen")
                .accessibilityHint("Hides all controls. Hold top-left 1.2s or triple-tap to unlock.")
                .accessibilityIdentifier("markers.lock")

                Rectangle()
                    .fill(WT.hairlineSoft)
                    .frame(width: WT.hairlineWidth, height: 16)

                Button {
                    WT.hapticLight()
                    closeView()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(WT.ink)
                        .frame(width: WT.hitMin, height: WT.hitMin)
                        .contentShape(Rectangle())
                }
                .buttonStyle(WitnessPressStyle())
                .accessibilityLabel("Close tracking markers")
                .accessibilityIdentifier("markers.close")
            }
            .frame(height: WT.hitMin)
            .padding(.trailing, 2)
            .glassEffect(WT.strongGlass, in: .capsule)
            .overlay {
                Capsule()
                    .strokeBorder(WT.hairlineStrong, lineWidth: WT.hairlineWidth)
            }
            .contentShape(Capsule())
        }
    }

    private func expandedPanel(
        fullSize: CGSize,
        physicalInsets: PhysicalInsets,
        screenScale: CGFloat,
        isCheckerboard: Bool,
        maxPanelHeight: CGFloat
    ) -> some View {
        let panelShape = RoundedRectangle(cornerRadius: WT.radiusLG, style: .continuous)
        let checkerLayout = isCheckerboard
            ? TrackingMarkerRenderer.checkerboardLayout(
                in: fullSize,
                insets: physicalInsets,
                configColumns: store.trackingMarkers.columns,
                scale: screenScale
            )
            : nil
        let subtitle: String = {
            if let checkerLayout {
                return String(
                    format: "%d×%d · %.1f mm/sq",
                    checkerLayout.columns,
                    checkerLayout.rows,
                    checkerLayout.mmPerSquare
                )
            }
            return "\(store.trackingMarkers.columns)×\(store.trackingMarkers.rows) · \(effectiveStyle.label)"
        }()

        return VStack(spacing: 0) {
            WitnessSheetHeader(
                title: "Tracking Markers",
                subtitle: subtitle,
                onClose: {
                    WT.hapticLight()
                    closeView()
                },
                closeID: "markers.close"
            ) {
                Button {
                    WT.hapticLight()
                    withAnimation(WT.motion(WT.spring, reduce: reduceMotion)) {
                        isConfigExpanded = false
                    }
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(WT.inkSecondary)
                        .frame(width: 32, height: 32)
                        .background(WT.row, in: .circle)
                        .frame(width: WT.hitMin, height: WT.hitMin)
                        .contentShape(Rectangle())
                }
                .buttonStyle(WitnessPressStyle())
                .accessibilityLabel("Collapse controls")
                .accessibilityIdentifier("markers.config_toggle")
            }
            .fixedSize(horizontal: false, vertical: true)
            .layoutPriority(1)

            WitnessDivider(leading: 0)

            ViewThatFits(in: .vertical) {
                panelScrollContent(checkerLayout: checkerLayout)

                ScrollView(.vertical) {
                    panelScrollContent(checkerLayout: checkerLayout)
                }
                .scrollIndicators(.automatic)
                .scrollEdgeEffectStyle(.soft, for: .vertical)
                .scrollBounceBehavior(.basedOnSize, axes: .vertical)
            }

            WitnessDivider(leading: 0)

            panelFooter
                .fixedSize(horizontal: false, vertical: true)
                .layoutPriority(1)
        }
        .frame(maxWidth: 360)
        .background(WT.sheet.opacity(0.96), in: panelShape)
        .clipShape(panelShape)
        .overlay {
            panelShape
                .strokeBorder(WT.hairline, lineWidth: 0.75)
        }
        .contentShape(panelShape)
        .frame(maxHeight: maxPanelHeight, alignment: .bottom)
        .accessibilityIdentifier("markers.config_panel")
    }

    private func panelScrollContent(checkerLayout: CheckerboardLayout?) -> some View {
        @Bindable var bindable = store
        let config = store.trackingMarkers

        return VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Style")
                    .font(WT.sectionFont())
                    .foregroundStyle(WT.inkSecondary)
                    .padding(.horizontal, 4)

                WitnessSegmentedBar(
                    items: TrackingMarkerConfig.Style.allCases,
                    selection: $bindable.trackingMarkers.style,
                    label: \.label,
                    idPrefix: "markers.style",
                    compact: true
                )
            }

            if let checkerLayout {
                WitnessSection(title: "Distortion Grid") {
                    MarkerStepperRow(
                        title: "Short Axis",
                        valueText: "\(max(4, config.columns + 3)) sq",
                        canDecrement: config.columns > 2,
                        canIncrement: config.columns < 7,
                        idPrefix: "markers.columns",
                        onDecrement: {
                            store.trackingMarkers.columns = max(2, store.trackingMarkers.columns - 1)
                        },
                        onIncrement: {
                            store.trackingMarkers.columns = min(7, store.trackingMarkers.columns + 1)
                        }
                    )
                    WitnessDivider()
                    WitnessValueRow(
                        title: "Square Size",
                        value: String(
                            format: "%.1f mm · %d×%d",
                            checkerLayout.mmPerSquare,
                            checkerLayout.columns,
                            checkerLayout.rows
                        ),
                        subtitle: "Pure black/white · est. 460 ppi"
                    )
                }
            } else {
                backgroundPicker

                WitnessSection(title: "Layout") {
                    MarkerStepperRow(
                        title: "Columns",
                        valueText: "\(config.columns)",
                        canDecrement: config.columns > 2,
                        canIncrement: config.columns < 7,
                        idPrefix: "markers.columns",
                        onDecrement: {
                            store.trackingMarkers.columns = max(2, store.trackingMarkers.columns - 1)
                        },
                        onIncrement: {
                            store.trackingMarkers.columns = min(7, store.trackingMarkers.columns + 1)
                        }
                    )
                    WitnessDivider()
                    MarkerStepperRow(
                        title: "Rows",
                        valueText: "\(config.rows)",
                        canDecrement: config.rows > 2,
                        canIncrement: config.rows < 10,
                        idPrefix: "markers.rows",
                        onDecrement: {
                            store.trackingMarkers.rows = max(2, store.trackingMarkers.rows - 1)
                        },
                        onIncrement: {
                            store.trackingMarkers.rows = min(10, store.trackingMarkers.rows + 1)
                        }
                    )
                    WitnessDivider()
                    WitnessSliderRow(
                        title: "Size",
                        valueText: "\(Int(config.markerSizePt.rounded())) pt",
                        value: $bindable.trackingMarkers.markerSizePt,
                        range: 12...64,
                        accessibilityID: "markers.size"
                    )
                    WitnessDivider()
                    WitnessSliderRow(
                        title: "Opacity",
                        valueText: WT.percentString(config.opacity),
                        value: $bindable.trackingMarkers.opacity,
                        range: 0.2...1.0,
                        accessibilityID: "markers.opacity"
                    )
                }
            }

            WitnessSection(title: "Display") {
                WitnessSliderRow(
                    title: "Brightness",
                    valueText: WT.percentString(config.brightness),
                    value: $bindable.trackingMarkers.brightness,
                    range: 0.1...1.0,
                    accessibilityID: "markers.brightness"
                )
                WitnessDivider()
                Toggle(isOn: $bindable.trackingMarkers.logActorTaps) {
                    HStack(spacing: 8) {
                        Text("Log actor taps")
                            .font(.system(size: 15))
                        Spacer(minLength: 4)
                        Text("\(loggedTapCount) logged")
                            .font(.system(size: 12, weight: .medium).monospacedDigit())
                            .foregroundStyle(WT.inkTertiary)
                            .accessibilityIdentifier("markers.tap_count")
                    }
                }
                .toggleStyle(.witness)
                .padding(.horizontal, 14)
                .accessibilityLabel("Log actor taps, \(loggedTapCount) logged")
                .accessibilityIdentifier("markers.log_taps")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private var backgroundPicker: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Background")
                .font(WT.sectionFont())
                .foregroundStyle(WT.inkSecondary)
                .padding(.horizontal, 4)

            HStack(spacing: 6) {
                ForEach(TrackingMarkerConfig.Background.allCases, id: \.self) { bg in
                    let isSelected = store.trackingMarkers.background == bg
                    let swatch = TrackingMarkerRenderer.swatchColor(for: bg)
                    Button {
                        guard store.trackingMarkers.background != bg else { return }
                        store.trackingMarkers.background = bg
                        WT.hapticSelect()
                    } label: {
                        VStack(spacing: 5) {
                            Circle()
                                .fill(swatch)
                                .frame(width: 16, height: 16)
                                .overlay {
                                    Circle()
                                        .strokeBorder(
                                            bg == .black ? WT.hairlineStrong : Color.white.opacity(0.22),
                                            lineWidth: 0.75
                                        )
                                }
                            Text(bg.label)
                                .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                                .foregroundStyle(isSelected ? WT.ink : WT.inkSecondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                        .frame(maxWidth: .infinity, minHeight: 50)
                        .padding(.horizontal, 4)
                        .background(
                            isSelected ? WT.elevated : WT.row,
                            in: RoundedRectangle(cornerRadius: WT.radiusSM, style: .continuous)
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: WT.radiusSM, style: .continuous)
                                .strokeBorder(
                                    isSelected ? WT.ink : WT.hairlineSoft,
                                    lineWidth: isSelected ? 1.25 : WT.hairlineWidth
                                )
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(WitnessPressStyle(pressedScale: 0.96))
                    .accessibilityLabel("\(bg.label) background")
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                    .accessibilityIdentifier("markers.bg.\(bg.rawValue)")
                }
            }
        }
    }

    private var panelFooter: some View {
        VStack(spacing: 6) {
            Button {
                lockScreen()
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 13.5, weight: .semibold))
                    Text("Lock Screen")
                        .font(.system(size: 15, weight: .semibold))
                }
                .foregroundStyle(WT.base)
                .frame(maxWidth: .infinity, minHeight: WT.hitMin)
                .background(WT.ink, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(WitnessPressStyle(pressedScale: 0.97))
            .accessibilityLabel("Lock Screen")
            .accessibilityHint("Hold top-left 1.2s or triple-tap to unlock")
            .accessibilityIdentifier("markers.lock")

            Text("Hold top-left 1.2s or triple-tap to unlock")
                .font(.system(size: 11.5))
                .foregroundStyle(WT.inkTertiary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 14)
        .padding(.top, 10)
        .padding(.bottom, 12)
    }

    // MARK: - Actions & Lifecycle Helpers

    @MainActor
    private func handleCanvasTap(at location: CGPoint, in size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        let now = CACurrentMediaTime()

        let normalized = CGPoint(
            x: min(max(location.x / size.width, 0), 1),
            y: min(max(location.y / size.height, 0), 1)
        )
        let tHost = store.hostTimeNow()

        if store.trackingMarkers.locked {
            recentTapTimes.removeAll { now - $0 > Self.tripleTapWindow }
            recentTapTimes.append(now)
            if recentTapTimes.count >= 3 {
                recentTapTimes.removeAll()
                discardPendingLockedTaps()
                unlockScreen()
                return
            }
            if store.trackingMarkers.logActorTaps {
                pendingLockedTaps.append(PendingActorTap(normalized: normalized, tHost: tHost, recordedAt: now))
                schedulePendingTapFlush()
            }
            return
        }

        if store.trackingMarkers.logActorTaps {
            commitActorTap(normalized: normalized, tHost: tHost)
        }
    }

    @MainActor
    private func commitActorTap(normalized: CGPoint, tHost: Double) {
        guard store.trackingMarkers.logActorTaps,
              let backend = store.backend else { return }
        backend.recordTrackingMarkerTap(normalizedPoint: normalized, tHost: tHost)
        loggedTapCount += 1
        triggerTapTick()
    }

    @MainActor
    private func schedulePendingTapFlush() {
        guard pendingTapFlushTask == nil, !pendingLockedTaps.isEmpty else { return }
        pendingTapFlushTask = Task { @MainActor in
            defer { pendingTapFlushTask = nil }
            while !Task.isCancelled, let earliest = pendingLockedTaps.first {
                let elapsed = CACurrentMediaTime() - earliest.recordedAt
                let remaining = Self.tripleTapWindow - elapsed
                if remaining > 0 {
                    try? await Task.sleep(for: .seconds(remaining))
                    guard !Task.isCancelled else { return }
                }
                let now = CACurrentMediaTime()
                var ready: [PendingActorTap] = []
                while let first = pendingLockedTaps.first, now - first.recordedAt >= Self.tripleTapWindow {
                    ready.append(pendingLockedTaps.removeFirst())
                }
                for tap in ready {
                    commitActorTap(normalized: tap.normalized, tHost: tap.tHost)
                }
            }
        }
    }

    @MainActor
    private func discardPendingLockedTaps() {
        pendingTapFlushTask?.cancel()
        pendingTapFlushTask = nil
        pendingLockedTaps.removeAll()
    }

    @MainActor
    private func flushAllPendingLockedTaps() {
        pendingTapFlushTask?.cancel()
        pendingTapFlushTask = nil
        let queued = pendingLockedTaps
        pendingLockedTaps.removeAll()
        for tap in queued {
            commitActorTap(normalized: tap.normalized, tHost: tap.tHost)
        }
    }

    @MainActor
    private func triggerTapTick() {
        tapTickTask?.cancel()
        showTapTick = true
        let durationMs = Self.tapTickDurationMs
        tapTickTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(durationMs))
            if !Task.isCancelled {
                showTapTick = false
            }
        }
    }

    @MainActor
    private func lockScreen() {
        recentTapTimes.removeAll()
        WT.hapticMedium()
        withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
            isConfigExpanded = false
            store.trackingMarkers.locked = true
        }
    }

    @MainActor
    private func unlockScreen() {
        guard store.trackingMarkers.locked else { return }
        flushAllPendingLockedTaps()
        recentTapTimes.removeAll()
        WT.hapticNotify(.success)
        withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
            store.trackingMarkers.locked = false
        }
    }

    @MainActor
    private func closeView() {
        isVisible = false
        flushAllPendingLockedTaps()
        tapTickTask?.cancel()
        tapTickTask = nil
        showTapTick = false
        recentTapTimes.removeAll()
        store.trackingMarkers.locked = false
        brightnessGuard?.restore()
        onClose()
    }

    @MainActor
    private func applyBrightness(_ value: Double) {
        let clamped = CGFloat(min(max(value, 0.1), 1.0))
        let guardRef: ScreenBrightnessGuard
        if let existing = brightnessGuard {
            guardRef = existing
        } else {
            let created = ScreenBrightnessGuard()
            brightnessGuard = created
            guardRef = created
        }
        guardRef.set(clamped)
    }

    @MainActor
    private func sanitizeConfig() {
        var cfg = store.trackingMarkers
        let clampedCols = min(max(cfg.columns, 2), 7)
        let clampedRows = min(max(cfg.rows, 2), 10)
        let clampedSize = min(max(cfg.markerSizePt, 12), 64)
        let clampedOpacity = min(max(cfg.opacity, 0.2), 1.0)
        let clampedBrightness = min(max(cfg.brightness, 0.1), 1.0)
        if cfg.columns != clampedCols ||
            cfg.rows != clampedRows ||
            cfg.markerSizePt != clampedSize ||
            cfg.opacity != clampedOpacity ||
            cfg.brightness != clampedBrightness {
            cfg.columns = clampedCols
            cfg.rows = clampedRows
            cfg.markerSizePt = clampedSize
            cfg.opacity = clampedOpacity
            cfg.brightness = clampedBrightness
            store.trackingMarkers = cfg
        }
    }

    private func canvasAccessibilityLabel(
        style: TrackingMarkerConfig.Style,
        config: TrackingMarkerConfig
    ) -> String {
        if style == .checkerboard {
            return "Checkerboard distortion grid"
        }
        return "\(style.label) tracking markers, \(config.columns) by \(config.rows), \(config.background.label) background"
    }
}

// MARK: - Top-Left 96×96 Hold-to-Unlock Zone

private struct UnlockHoldZone: View {
    let onUnlock: @MainActor () -> Void
    let onShortTap: @MainActor (CGPoint) -> Void

    @Environment(\.scenePhase) private var scenePhase

    @State private var isHolding = false
    @State private var progress: Double = 0
    @GestureState private var gestureActive = false
    @State private var didBeginHold = false
    @State private var didUnlock = false
    @State private var startTime: CFTimeInterval = 0
    @State private var holdTask: Task<Void, Never>?

    private static let zoneSize: CGFloat = 96
    private static let ringSize: CGFloat = 38
    private static let holdDuration: CFTimeInterval = 1.2

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear

            if isHolding {
                ZStack {
                    Circle()
                        .fill(Color(hex: 0x000000, opacity: 0.38))
                        .frame(width: Self.ringSize + 6, height: Self.ringSize + 6)

                    Circle()
                        .stroke(WT.ink.opacity(0.28), lineWidth: 2.5)
                        .frame(width: Self.ringSize, height: Self.ringSize)

                    Circle()
                        .trim(from: 0, to: CGFloat(progress))
                        .stroke(WT.ink, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                        .frame(width: Self.ringSize, height: Self.ringSize)
                        .rotationEffect(.degrees(-90))

                    Image(systemName: "lock.open")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(WT.ink.opacity(0.92))
                }
                .position(x: 54, y: 54)
                .allowsHitTesting(false)
            }
        }
        .frame(width: Self.zoneSize, height: Self.zoneSize)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .local)
                .updating($gestureActive) { _, state, _ in
                    state = true
                }
                .onChanged { value in
                    let bounds = CGRect(x: 0, y: 0, width: Self.zoneSize, height: Self.zoneSize)
                        .insetBy(dx: -8, dy: -8)
                    if !didBeginHold {
                        didBeginHold = true
                        didUnlock = false
                        startTime = CACurrentMediaTime()
                        if bounds.contains(value.location) {
                            startHold()
                        }
                    } else if isHolding && !bounds.contains(value.location) {
                        cancelHoldTimer()
                    }
                }
                .onEnded { value in
                    let wasHolding = isHolding
                    let unlocked = didUnlock
                    let elapsed = CACurrentMediaTime() - startTime
                    let moved = hypot(
                        value.location.x - value.startLocation.x,
                        value.location.y - value.startLocation.y
                    )
                    resetHold()

                    if !unlocked && wasHolding && elapsed < 0.35 && moved < 18 {
                        onShortTap(value.location)
                    }
                }
        )
        .onChange(of: gestureActive) { _, active in
            if !active {
                resetHold()
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase != .active {
                resetHold()
            }
        }
        .onDisappear {
            resetHold()
        }
        .accessibilityElement()
        .accessibilityLabel("Unlock tracking markers")
        .accessibilityHint("Hold for 1.2 seconds or triple-tap anywhere to unlock")
        .accessibilityIdentifier("markers.unlock_zone")
        .accessibilityAction(named: "Unlock") {
            resetHold()
            onUnlock()
        }
    }

    @MainActor
    private func startHold() {
        holdTask?.cancel()
        isHolding = true
        progress = 0
        let startedAt = CACurrentMediaTime()
        let duration = Self.holdDuration
        holdTask = Task { @MainActor in
            while !Task.isCancelled {
                let elapsed = CACurrentMediaTime() - startedAt
                if elapsed >= 0.05 && !gestureActive {
                    resetHold()
                    return
                }
                if elapsed >= duration {
                    progress = 1.0
                    didUnlock = true
                    isHolding = false
                    holdTask = nil
                    onUnlock()
                    return
                }
                progress = max(0, min(1, elapsed / duration))
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
    }

    @MainActor
    private func cancelHoldTimer() {
        holdTask?.cancel()
        holdTask = nil
        isHolding = false
        progress = 0
    }

    @MainActor
    private func resetHold() {
        cancelHoldTimer()
        didBeginHold = false
        didUnlock = false
    }
}

// MARK: - Monochrome Stepper Row

private struct MarkerStepperRow: View {
    let title: String
    let valueText: String
    let canDecrement: Bool
    let canIncrement: Bool
    let idPrefix: String
    let onDecrement: @MainActor () -> Void
    let onIncrement: @MainActor () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 15))
                .foregroundStyle(WT.ink)
            Spacer(minLength: 8)
            HStack(spacing: 2) {
                stepButton(
                    symbol: "minus",
                    label: "Decrease \(title.lowercased())",
                    enabled: canDecrement,
                    id: "\(idPrefix).minus",
                    action: onDecrement
                )
                Text(valueText)
                    .font(.system(size: 14, weight: .semibold).monospacedDigit())
                    .foregroundStyle(WT.ink)
                    .frame(minWidth: 38)
                    .multilineTextAlignment(.center)
                    .accessibilityIdentifier("\(idPrefix).value")
                stepButton(
                    symbol: "plus",
                    label: "Increase \(title.lowercased())",
                    enabled: canIncrement,
                    id: "\(idPrefix).plus",
                    action: onIncrement
                )
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .frame(minHeight: WT.rowHeight)
    }

    private func stepButton(
        symbol: String,
        label: String,
        enabled: Bool,
        id: String,
        action: @escaping @MainActor () -> Void
    ) -> some View {
        Button {
            guard enabled else { return }
            WT.hapticSelect()
            action()
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(enabled ? WT.ink : WT.inkTertiary)
                .frame(width: 32, height: 30)
                .background(WT.elevated, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .opacity(enabled ? 1.0 : 0.45)
                .frame(width: WT.hitMin, height: WT.hitMin)
                .contentShape(Rectangle())
        }
        .buttonStyle(WitnessPressStyle(pressedScale: 0.92))
        .disabled(!enabled)
        .accessibilityLabel(label)
        .accessibilityIdentifier(id)
    }
}

// MARK: - Geometry & Precision Canvas Renderer

private struct PhysicalInsets: Equatable, Sendable {
    var top: CGFloat
    var left: CGFloat
    var bottom: CGFloat
    var right: CGFloat
}

private struct CheckerboardLayout: Equatable, Sendable {
    let origin: CGPoint
    let squarePt: CGFloat
    let columns: Int
    let rows: Int
    let mmPerSquare: Double

    var boardRect: CGRect {
        CGRect(
            x: origin.x,
            y: origin.y,
            width: CGFloat(columns) * squarePt,
            height: CGFloat(rows) * squarePt
        )
    }

    var readout: String {
        String(format: "%.1f mm/sq · %d×%d · est. 460 ppi", mmPerSquare, columns, rows)
    }
}

private enum TrackingMarkerRenderer {
    private static let pureWhite = Color(hex: 0xFFFFFF)
    private static let pureBlack = Color(hex: 0x000000)
    private static let backingColor = Color(hex: 0x0A0B0D, opacity: 0.72)
    private static let estimatedPPI: Double = 460.0

    /// 80 deterministic, distinct, canonical 4×4 binary payloads (5..11 set bits)
    /// whose four 90° rotations are all pairwise distinct (`r0 < r1, r2, r3`).
    static let fiducialCodes: [UInt16] = {
        let targetCount = 80

        func rotate90(_ code: UInt16) -> UInt16 {
            var out: UInt16 = 0
            for r in 0..<4 {
                for c in 0..<4 {
                    if (code & (UInt16(1) << (r * 4 + c))) != 0 {
                        out |= UInt16(1) << (c * 4 + (3 - r))
                    }
                }
            }
            return out
        }

        func transitions(_ code: UInt16) -> Int {
            var count = 0
            for r in 0..<4 {
                for c in 0..<4 {
                    let bit = (code >> (r * 4 + c)) & 1
                    if c + 1 < 4, ((code >> (r * 4 + c + 1)) & 1) != bit {
                        count += 1
                    }
                    if r + 1 < 4, ((code >> ((r + 1) * 4 + c)) & 1) != bit {
                        count += 1
                    }
                }
            }
            return count
        }

        struct Orbit {
            let r0: UInt16
            let r1: UInt16
            let r2: UInt16
            let r3: UInt16
        }

        var selected: [Orbit] = []
        selected.reserveCapacity(targetCount)

        // Bijection over all UInt16 values (gcd(40503, 65536) == 1) with progressive
        // Hamming-distance relaxation so tags stay maximally separable under rotation.
        let passes: [(minDist: Int, minSelf: Int, minTrans: Int)] = [
            (4, 4, 10),
            (4, 3, 6),
            (3, 2, 0),
            (2, 1, 0),
            (1, 1, 0),
        ]

        for pass in passes {
            if selected.count >= targetCount { break }
            for i in 0..<65_536 {
                let r0 = UInt16(truncatingIfNeeded: (UInt32(i) &* 40_503) &+ 1_337)
                let ones = r0.nonzeroBitCount
                guard ones >= 5, ones <= 11 else { continue }

                let r1 = rotate90(r0)
                guard r0 < r1 else { continue }
                let r2 = rotate90(r1)
                guard r0 < r2 else { continue }
                let r3 = rotate90(r2)
                guard r0 < r3 else { continue }

                if pass.minSelf > 1 {
                    guard (r0 ^ r1).nonzeroBitCount >= pass.minSelf,
                          (r0 ^ r2).nonzeroBitCount >= pass.minSelf,
                          (r0 ^ r3).nonzeroBitCount >= pass.minSelf else { continue }
                }
                if pass.minTrans > 0 {
                    guard transitions(r0) >= pass.minTrans else { continue }
                }

                var isSeparated = true
                for existing in selected {
                    if (r0 ^ existing.r0).nonzeroBitCount < pass.minDist ||
                        (r0 ^ existing.r1).nonzeroBitCount < pass.minDist ||
                        (r0 ^ existing.r2).nonzeroBitCount < pass.minDist ||
                        (r0 ^ existing.r3).nonzeroBitCount < pass.minDist {
                        isSeparated = false
                        break
                    }
                }
                if isSeparated {
                    selected.append(Orbit(r0: r0, r1: r1, r2: r2, r3: r3))
                    if selected.count >= targetCount { break }
                }
            }
        }

        return selected.map(\.r0)
    }()

    static func swatchColor(for background: TrackingMarkerConfig.Background) -> Color {
        switch background {
        case .green: Color(hex: 0x00B140)
        case .blue: Color(hex: 0x0047BB)
        case .black: Color(hex: 0x000000)
        case .grey18: Color(hex: 0x777777)
        }
    }

    static func backgroundColor(
        for background: TrackingMarkerConfig.Background,
        style: TrackingMarkerConfig.Style
    ) -> Color {
        style == .checkerboard ? pureWhite : swatchColor(for: background)
    }

    static func checkerboardLayout(
        in size: CGSize,
        insets: PhysicalInsets,
        configColumns: Int,
        scale: CGFloat
    ) -> CheckerboardLayout {
        let safeScale = max(1.0, scale)
        let marginX = max(insets.left, insets.right, 20) + 8
        let marginY = max(insets.top + 20, insets.bottom + 14, 34)
        let availW = max(48, size.width - marginX * 2)
        let availH = max(48, size.height - marginY * 2)

        let shortAvail = min(availW, availH)
        let longAvail = max(availW, availH)
        let clampedCols = min(max(configColumns, 2), 7)
        let shortCount = max(4, clampedCols + 3)

        let squarePx = max(6, floor((shortAvail / CGFloat(shortCount)) * safeScale))
        let squarePt = squarePx / safeScale
        let longCount = max(4, Int(floor((longAvail + 0.001) / squarePt)))

        let gridCols = availW <= availH ? shortCount : longCount
        let gridRows = availW <= availH ? longCount : shortCount

        let boardW = CGFloat(gridCols) * squarePt
        let boardH = CGFloat(gridRows) * squarePt
        let originX = snap((size.width - boardW) * 0.5, scale: safeScale)
        let originY = snap((size.height - boardH) * 0.5, scale: safeScale)

        let mm = (Double(squarePt) * Double(safeScale) / estimatedPPI) * 25.4
        return CheckerboardLayout(
            origin: CGPoint(x: originX, y: originY),
            squarePt: squarePt,
            columns: gridCols,
            rows: gridRows,
            mmPerSquare: mm
        )
    }

    static func draw(
        in ctx: inout GraphicsContext,
        size: CGSize,
        config: TrackingMarkerConfig,
        style: TrackingMarkerConfig.Style,
        insets: PhysicalInsets,
        scale: CGFloat
    ) {
        guard size.width > 1, size.height > 1 else { return }
        let safeScale = max(1.0, scale)
        let fullRect = CGRect(origin: .zero, size: size)
        ctx.fill(Path(fullRect), with: .color(backgroundColor(for: config.background, style: style)))

        if style == .checkerboard {
            drawCheckerboard(
                in: &ctx,
                size: size,
                insets: insets,
                configColumns: config.columns,
                scale: safeScale
            )
            return
        }

        let edgeX = max(insets.left, insets.right, 20) + 8
        // Keep vertical margins symmetric so markers never shift when locking, while giving the
        // unlocked bottom pill (safe bottom + 6 pt + 44 pt) clean clearance below row 5 in portrait.
        let isPortrait = size.height > size.width
        let edgeY = isPortrait
            ? max(insets.top + 10, insets.bottom + 62, 68)
            : max(insets.top, insets.bottom, 24) + 10
        let outerRect = CGRect(
            x: edgeX,
            y: edgeY,
            width: max(40, size.width - edgeX * 2),
            height: max(40, size.height - edgeY * 2)
        )

        let cols = min(max(config.columns, 2), 7)
        let rows = min(max(config.rows, 2), 10)
        let requestedSize = CGFloat(min(max(config.markerSizePt, 12), 64))
        let clampedOpacity = min(max(config.opacity, 0.2), 1.0)
        let needsBacking = config.background != .black

        let renderMarkers: (inout GraphicsContext) -> Void = { layer in
            switch style {
            case .corners:
                drawCorners(
                    in: &layer,
                    outerRect: outerRect,
                    cols: cols,
                    rows: rows,
                    requestedSize: requestedSize,
                    needsBacking: needsBacking,
                    scale: safeScale
                )
            case .crosshairs, .dots, .fiducial:
                drawGrid(
                    in: &layer,
                    outerRect: outerRect,
                    style: style,
                    background: config.background,
                    cols: cols,
                    rows: rows,
                    requestedSize: requestedSize,
                    needsBacking: needsBacking,
                    scale: safeScale
                )
            case .checkerboard:
                break
            }
        }

        if clampedOpacity >= 0.999 {
            renderMarkers(&ctx)
        } else {
            var group = ctx
            group.opacity = clampedOpacity
            group.drawLayer { layer in
                renderMarkers(&layer)
            }
        }
    }

    private static func drawGrid(
        in ctx: inout GraphicsContext,
        outerRect: CGRect,
        style: TrackingMarkerConfig.Style,
        background: TrackingMarkerConfig.Background,
        cols: Int,
        rows: Int,
        requestedSize: CGFloat,
        needsBacking: Bool,
        scale: CGFloat
    ) {
        let gap: CGFloat = 6
        let maxW = (outerRect.width - gap * CGFloat(cols - 1)) / CGFloat(cols)
        let maxHRaw = (outerRect.height - gap * CGFloat(rows - 1)) / CGFloat(rows)

        let wantsID = style == .fiducial && requestedSize >= 24
        let showID: Bool
        let effectiveSize: CGFloat
        if wantsID && (maxHRaw - 13) >= 16 {
            showID = true
            effectiveSize = max(10, min(requestedSize, min(maxW, maxHRaw - 13)))
        } else {
            showID = false
            effectiveSize = max(10, min(requestedSize, min(maxW, maxHRaw)))
        }

        let idReserve: CGFloat = showID ? 12 : 0
        let half = effectiveSize * 0.5
        let minCX = outerRect.minX + half
        let maxCX = outerRect.maxX - half
        let minCY = outerRect.minY + half
        let maxCY = outerRect.maxY - half - idReserve

        var slotIndex = 0
        for r in 0..<rows {
            let ty = rows > 1 ? CGFloat(r) / CGFloat(rows - 1) : 0.5
            let cy = snap(minCY + ty * max(0, maxCY - minCY), scale: scale)
            for c in 0..<cols {
                let tx = cols > 1 ? CGFloat(c) / CGFloat(cols - 1) : 0.5
                let cx = snap(minCX + tx * max(0, maxCX - minCX), scale: scale)
                let center = CGPoint(x: cx, y: cy)

                switch style {
                case .crosshairs:
                    drawCrosshair(
                        in: &ctx,
                        center: center,
                        size: effectiveSize,
                        needsBacking: needsBacking,
                        scale: scale
                    )
                case .dots:
                    drawDot(
                        in: &ctx,
                        center: center,
                        size: effectiveSize,
                        background: background,
                        needsBacking: needsBacking
                    )
                case .fiducial:
                    drawFiducial(
                        in: &ctx,
                        center: center,
                        size: effectiveSize,
                        slotIndex: slotIndex,
                        showID: showID,
                        needsBacking: needsBacking,
                        scale: scale
                    )
                case .corners, .checkerboard:
                    break
                }
                slotIndex += 1
            }
        }
    }

    private static func drawCrosshair(
        in ctx: inout GraphicsContext,
        center: CGPoint,
        size: CGFloat,
        needsBacking: Bool,
        scale: CGFloat
    ) {
        let half = size * 0.5
        let strokePx = max(2, (max(1.4, min(3.0, size * 0.068)) * scale).rounded())
        let strokeW = strokePx / scale
        let halfPxShift: CGFloat = Int(strokePx).isMultiple(of: 2) ? 0 : (0.5 / scale)
        let cx = snap(center.x, scale: scale) + halfPxShift
        let cy = snap(center.y, scale: scale) + halfPxShift

        let outline = snapPositive(max(0.7, min(1.15, strokeW * 0.42)), scale: scale)
        let dotR = max(0.95, min(2.4, size * 0.052))
        let rawGap = min(half - 2.0, dotR + outline * 2.0 + max(0.6, size * 0.035))
        let gap = snapPositive(max(1.8, rawGap), scale: scale)
        let armLen = snapPositive(max(1.5, half - gap), scale: scale)
        let halfStroke = strokeW * 0.5

        let arms = [
            CGRect(x: cx - gap - armLen, y: cy - halfStroke, width: armLen, height: strokeW),
            CGRect(x: cx + gap, y: cy - halfStroke, width: armLen, height: strokeW),
            CGRect(x: cx - halfStroke, y: cy - gap - armLen, width: strokeW, height: armLen),
            CGRect(x: cx - halfStroke, y: cy + gap, width: strokeW, height: armLen),
        ]
        let dotRect = CGRect(x: cx - dotR, y: cy - dotR, width: dotR * 2, height: dotR * 2)

        if needsBacking {
            var backing = Path()
            for arm in arms {
                backing.addRect(arm.insetBy(dx: -outline, dy: -outline))
            }
            backing.addEllipse(in: dotRect.insetBy(dx: -outline, dy: -outline))
            ctx.fill(backing, with: .color(backingColor))
        }

        var foreground = Path()
        for arm in arms {
            foreground.addRect(arm)
        }
        foreground.addEllipse(in: dotRect)
        ctx.fill(foreground, with: .color(WT.ink))
    }

    private static func drawDot(
        in ctx: inout GraphicsContext,
        center: CGPoint,
        size: CGFloat,
        background: TrackingMarkerConfig.Background,
        needsBacking: Bool
    ) {
        let r = size * 0.5
        let ringW = max(0.85, min(1.5, size * 0.036))
        let outerR = max(2.0, r - ringW * 0.5)
        let discR = max(1.8, r * 0.56)
        let pinR = max(0.9, discR * 0.23)

        let outerRect = CGRect(x: center.x - outerR, y: center.y - outerR, width: outerR * 2, height: outerR * 2)
        let discRect = CGRect(x: center.x - discR, y: center.y - discR, width: discR * 2, height: discR * 2)
        let pinRect = CGRect(x: center.x - pinR, y: center.y - pinR, width: pinR * 2, height: pinR * 2)

        if needsBacking {
            ctx.stroke(
                Path(ellipseIn: outerRect),
                with: .color(Color(hex: 0x0A0B0D, opacity: 0.48)),
                lineWidth: ringW + 1.4
            )
            let discOutline = max(0.7, min(1.1, size * 0.03))
            ctx.fill(
                Path(ellipseIn: discRect.insetBy(dx: -discOutline, dy: -discOutline)),
                with: .color(backingColor)
            )
        }

        ctx.stroke(
            Path(ellipseIn: outerRect),
            with: .color(WT.ink.opacity(0.88)),
            lineWidth: ringW
        )
        ctx.fill(Path(ellipseIn: discRect), with: .color(WT.ink))
        let pinholeColor = background == .black ? pureBlack : Color(hex: 0x0A0B0D)
        ctx.fill(Path(ellipseIn: pinRect), with: .color(pinholeColor))
    }

    private static func drawCorners(
        in ctx: inout GraphicsContext,
        outerRect: CGRect,
        cols: Int,
        rows: Int,
        requestedSize: CGFloat,
        needsBacking: Bool,
        scale: CGFloat
    ) {
        let minX = snap(outerRect.minX, scale: scale)
        let minY = snap(outerRect.minY, scale: scale)
        let maxX = snap(outerRect.maxX, scale: scale)
        let maxY = snap(outerRect.maxY, scale: scale)
        let rect = CGRect(x: minX, y: minY, width: max(24, maxX - minX), height: max(24, maxY - minY))

        let thickness = snapPositive(max(1.75, min(3.5, requestedSize * 0.08)), scale: scale)
        let outline = snapPositive(max(0.75, min(1.2, thickness * 0.44)), scale: scale)
        let arm = snapPositive(
            max(14, min(requestedSize * 1.15, min(rect.width, rect.height) * 0.22)),
            scale: scale
        )

        let corners: [(CGPoint, CGFloat, CGFloat)] = [
            (CGPoint(x: rect.minX, y: rect.minY), 1, 1),
            (CGPoint(x: rect.maxX, y: rect.minY), -1, 1),
            (CGPoint(x: rect.minX, y: rect.maxY), 1, -1),
            (CGPoint(x: rect.maxX, y: rect.maxY), -1, -1),
        ]

        if needsBacking {
            var backing = Path()
            for (pt, sx, sy) in corners {
                backing.addPath(lBracketPath(corner: pt, sx: sx, sy: sy, arm: arm, thickness: thickness, expand: outline))
            }
            ctx.fill(backing, with: .color(backingColor))
        }

        var brackets = Path()
        for (pt, sx, sy) in corners {
            brackets.addPath(lBracketPath(corner: pt, sx: sx, sy: sy, arm: arm, thickness: thickness, expand: 0))
        }
        ctx.fill(brackets, with: .color(WT.ink))

        if cols > 2 || rows > 2 {
            let tickLen = snapPositive(
                max(6, min(requestedSize * 0.42, min(rect.width, rect.height) * 0.10)),
                scale: scale
            )
            let tickPx = max(2, (max(1.25, thickness * 0.72) * scale).rounded())
            let tickW = tickPx / scale
            let tickShift: CGFloat = Int(tickPx).isMultiple(of: 2) ? 0 : (0.5 / scale)
            let tickOutline = snapPositive(max(0.6, outline * 0.85), scale: scale)

            var tickRects: [CGRect] = []
            if cols > 2 {
                for c in 1..<(cols - 1) {
                    let t = CGFloat(c) / CGFloat(cols - 1)
                    let x = snap(rect.minX + t * rect.width, scale: scale) + tickShift
                    if x - tickW * 0.5 > rect.minX + arm + 6, x + tickW * 0.5 < rect.maxX - arm - 6 {
                        tickRects.append(CGRect(x: x - tickW * 0.5, y: rect.minY, width: tickW, height: tickLen))
                        tickRects.append(CGRect(x: x - tickW * 0.5, y: rect.maxY - tickLen, width: tickW, height: tickLen))
                    }
                }
            }
            if rows > 2 {
                for r in 1..<(rows - 1) {
                    let t = CGFloat(r) / CGFloat(rows - 1)
                    let y = snap(rect.minY + t * rect.height, scale: scale) + tickShift
                    if y - tickW * 0.5 > rect.minY + arm + 6, y + tickW * 0.5 < rect.maxY - arm - 6 {
                        tickRects.append(CGRect(x: rect.minX, y: y - tickW * 0.5, width: tickLen, height: tickW))
                        tickRects.append(CGRect(x: rect.maxX - tickLen, y: y - tickW * 0.5, width: tickLen, height: tickW))
                    }
                }
            }

            if !tickRects.isEmpty {
                if needsBacking {
                    var tickBacking = Path()
                    for tr in tickRects {
                        tickBacking.addRect(tr.insetBy(dx: -tickOutline, dy: -tickOutline))
                    }
                    ctx.fill(tickBacking, with: .color(Color(hex: 0x0A0B0D, opacity: 0.52)))
                }
                var tickFG = Path()
                for tr in tickRects {
                    tickFG.addRect(tr)
                }
                ctx.fill(tickFG, with: .color(WT.ink.opacity(0.82)))
            }
        }

        let centerSize = min(requestedSize, min(rect.width, rect.height) * 0.35)
        drawCrosshair(
            in: &ctx,
            center: CGPoint(x: rect.midX, y: rect.midY),
            size: centerSize,
            needsBacking: needsBacking,
            scale: scale
        )
    }

    private static func lBracketPath(
        corner: CGPoint,
        sx: CGFloat,
        sy: CGFloat,
        arm: CGFloat,
        thickness: CGFloat,
        expand: CGFloat
    ) -> Path {
        func pt(_ u: CGFloat, _ v: CGFloat) -> CGPoint {
            CGPoint(x: corner.x + sx * u, y: corner.y + sy * v)
        }
        var path = Path()
        path.move(to: pt(-expand, -expand))
        path.addLine(to: pt(arm + expand, -expand))
        path.addLine(to: pt(arm + expand, thickness + expand))
        path.addLine(to: pt(thickness + expand, thickness + expand))
        path.addLine(to: pt(thickness + expand, arm + expand))
        path.addLine(to: pt(-expand, arm + expand))
        path.closeSubpath()
        return path
    }

    private static func drawFiducial(
        in ctx: inout GraphicsContext,
        center: CGPoint,
        size: CGFloat,
        slotIndex: Int,
        showID: Bool,
        needsBacking: Bool,
        scale: CGFloat
    ) {
        let code = fiducialCodes[slotIndex % fiducialCodes.count]
        // 6×6 tag (1-cell solid black border + 4×4 binary payload) inside a ~0.75-cell white quiet zone.
        let cellPx = max(2, floor((size * scale) / 7.5))
        let cell = cellPx / scale
        let quietPx = max(2, (cellPx * 0.75).rounded())
        let quiet = quietPx / scale
        let borderSize = cell * 6.0
        let outerSize = borderSize + quiet * 2.0

        let outerX = snap(center.x - outerSize * 0.5, scale: scale)
        let outerY = snap(center.y - outerSize * 0.5, scale: scale)
        let outerRect = CGRect(x: outerX, y: outerY, width: outerSize, height: outerSize)
        let borderRect = CGRect(x: outerX + quiet, y: outerY + quiet, width: borderSize, height: borderSize)

        ctx.fill(Path(outerRect), with: .color(pureWhite))
        ctx.fill(Path(borderRect), with: .color(pureBlack))

        var whiteCells = Path()
        for r in 0..<4 {
            for c in 0..<4 {
                if (code & (UInt16(1) << (r * 4 + c))) != 0 {
                    let cellRect = CGRect(
                        x: borderRect.minX + CGFloat(c + 1) * cell,
                        y: borderRect.minY + CGFloat(r + 1) * cell,
                        width: cell,
                        height: cell
                    )
                    whiteCells.addRect(cellRect)
                }
            }
        }
        ctx.fill(whiteCells, with: .color(pureWhite))

        if showID {
            let label = String(format: "%02d", slotIndex)
            let fontSize = max(7.5, min(10.0, outerSize * 0.22))
            let textPoint = CGPoint(x: outerRect.midX, y: outerRect.maxY + 2.5)
            var resolved = ctx.resolve(
                Text(label).font(.system(size: fontSize, weight: .semibold, design: .monospaced))
            )
            if needsBacking {
                resolved.shading = .color(Color(hex: 0x0A0B0D, opacity: 0.78))
                let d: CGFloat = 0.6
                ctx.draw(resolved, at: CGPoint(x: textPoint.x - d, y: textPoint.y), anchor: .top)
                ctx.draw(resolved, at: CGPoint(x: textPoint.x + d, y: textPoint.y), anchor: .top)
                ctx.draw(resolved, at: CGPoint(x: textPoint.x, y: textPoint.y - d), anchor: .top)
                ctx.draw(resolved, at: CGPoint(x: textPoint.x, y: textPoint.y + d), anchor: .top)
            }
            resolved.shading = .color(WT.ink)
            ctx.draw(resolved, at: textPoint, anchor: .top)
        }
    }

    private static func drawCheckerboard(
        in ctx: inout GraphicsContext,
        size: CGSize,
        insets: PhysicalInsets,
        configColumns: Int,
        scale: CGFloat
    ) {
        let layout = checkerboardLayout(
            in: size,
            insets: insets,
            configColumns: configColumns,
            scale: scale
        )
        var darkSquares = Path()
        for r in 0..<layout.rows {
            for c in 0..<layout.columns where (r + c).isMultiple(of: 2) {
                let rect = CGRect(
                    x: layout.origin.x + CGFloat(c) * layout.squarePt,
                    y: layout.origin.y + CGFloat(r) * layout.squarePt,
                    width: layout.squarePt,
                    height: layout.squarePt
                )
                darkSquares.addRect(rect)
            }
        }
        ctx.fill(darkSquares, with: .color(pureBlack))
    }

    private static func snap(_ value: CGFloat, scale: CGFloat) -> CGFloat {
        (value * scale).rounded() / scale
    }

    private static func snapPositive(_ value: CGFloat, scale: CGFloat) -> CGFloat {
        max(1.0, (value * scale).rounded()) / scale
    }
}
