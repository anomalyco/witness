import SwiftUI

struct WelcomeView: View {
    let store: WitnessStore
    var router: WitnessRouter? = nil
    var initialStep: Int = 0
    let onFinish: () -> Void

    @State private var step: Int
    @State private var isRequestingCore: Bool = false
    @State private var requestingOptional: Set<OptionalPermission> = []
    @State private var didFinishInitialPaint: Bool = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    init(
        store: WitnessStore,
        router: WitnessRouter? = nil,
        initialStep: Int = 0,
        onFinish: @escaping () -> Void
    ) {
        self.store = store
        self.router = router
        self.initialStep = initialStep
        self.onFinish = onFinish
        self._step = State(initialValue: Self.clampStep(initialStep))
    }

    var body: some View {
        ZStack {
            WT.canvas.ignoresSafeArea()

            GeometryReader { proxy in
                let size = proxy.size
                let isLandscape = size.width > size.height

                Group {
                    if isLandscape {
                        landscapeLayout(size: size)
                    } else {
                        portraitLayout(size: size)
                    }
                }
                .frame(width: size.width, height: size.height)
            }
        }
        .preferredColorScheme(.dark)
        .tint(WT.ink)
        .onAppear {
            store.backend?.refreshPermissions()
            if !didFinishInitialPaint {
                Task { @MainActor in
                    didFinishInitialPaint = true
                }
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active {
                store.backend?.refreshPermissions()
            }
        }
        .onChange(of: initialStep) { _, newStep in
            goToStep(newStep)
        }
    }

    // MARK: - Layouts

    @MainActor
    private func portraitLayout(size: CGSize) -> some View {
        let sceneHeight = step == 0
            ? portraitHeroSceneHeight(for: size.height)
            : portraitCompactSceneHeight(for: size.height)

        return ZStack(alignment: .top) {
            VStack(spacing: 0) {
                sceneStage(
                    topFade: step == 0 ? 0.08 : 0.14,
                    bottomFade: step == 0 ? 0.22 : 0.24,
                    sideFade: step == 0 ? 0.06 : 0.10
                )
                .frame(maxWidth: .infinity)
                .frame(height: sceneHeight)
                .padding(.top, step == 0 ? 6 : WT.hitMin + 4)

                ZStack(alignment: .bottom) {
                    if step == 0 {
                        heroStepBody(isLandscape: false)
                            .transition(stepTransition(offset: -24))
                    } else {
                        permissionsStepBody(isLandscape: false)
                            .transition(stepTransition(offset: 24))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
            }

            if step == 1 {
                stepTopBar
                    .padding(.horizontal, 15)
                    .padding(.top, 2)
                    .transition(.opacity)
            }
        }
    }

    @MainActor
    private func landscapeLayout(size: CGSize) -> some View {
        let horizontalPadding: CGFloat = 20
        let columnSpacing: CGFloat = 28
        let containerWidth = min(size.width, 940)
        let usableWidth = max(0, containerWidth - horizontalPadding * 2 - columnSpacing)
        let leftWidth = min(usableWidth * 0.5, max(180, min(usableWidth * 0.45, 420)))

        return ZStack(alignment: .top) {
            HStack(spacing: columnSpacing) {
                sceneStage(topFade: 0.10, bottomFade: 0.14, sideFade: 0.12)
                    .frame(width: leftWidth)
                    .frame(maxHeight: .infinity)
                    .padding(.top, step == 1 ? 38 : 8)
                    .padding(.bottom, 8)

                ZStack {
                    if step == 0 {
                        heroStepBody(isLandscape: true)
                            .transition(stepTransition(offset: -24))
                    } else {
                        permissionsStepBody(isLandscape: true)
                            .padding(.top, WT.hitMin + 2)
                            .transition(stepTransition(offset: 24))
                    }
                }
                .frame(maxWidth: 440, maxHeight: .infinity)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
            }
            .padding(.horizontal, horizontalPadding)
            .frame(maxWidth: 940)
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if step == 1 {
                stepTopBar
                    .padding(.horizontal, 15)
                    .padding(.top, 2)
                    .transition(.opacity)
            }
        }
    }

    private func sceneStage(topFade: CGFloat, bottomFade: CGFloat, sideFade: CGFloat) -> some View {
        OnboardingSceneView(step: step)
            .mask {
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0),
                        .init(color: .black, location: topFade),
                        .init(color: .black, location: 1 - bottomFade),
                        .init(color: .clear, location: 1)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .mask {
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0),
                            .init(color: .black, location: sideFade),
                            .init(color: .black, location: 1 - sideFade),
                            .init(color: .clear, location: 1)
                        ],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                }
            }
            .accessibilityHidden(true)
    }

    // MARK: - Step 0 (Hero)

    @MainActor
    private func heroStepBody(isLandscape: Bool) -> some View {
        ViewThatFits(in: .vertical) {
            heroContent(isLandscape: isLandscape)

            ScrollView(.vertical) {
                heroContent(isLandscape: isLandscape)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .vertical)
            .scrollEdgeEffectStyle(.soft, for: .vertical)
        }
        .frame(
            maxWidth: .infinity,
            maxHeight: .infinity,
            alignment: isLandscape ? .center : .bottom
        )
    }

    @MainActor
    private func heroContent(isLandscape: Bool) -> some View {
        let items = hardwareItems

        return VStack(alignment: .leading, spacing: 0) {
            WitnessMark(size: 46, showTile: true)
                .accessibilityHidden(true)
                .padding(.bottom, isLandscape ? 14 : 20)

            Text("Film here.\nBe anywhere.")
                .font(.system(size: isLandscape ? 34 : 40, weight: .bold))
                .tracking(-0.8)
                .lineSpacing(isLandscape ? 1 : 2)
                .foregroundStyle(WT.ink)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
                .padding(.bottom, isLandscape ? 10 : 12)

            Text("Video, depth, 3D space, lighting, and dual-mic sound in one synced take.")
                .font(.system(size: 16, weight: .regular))
                .lineSpacing(2.5)
                .foregroundStyle(WT.inkSecondary)
                .frame(maxWidth: 360, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)

            if !items.isEmpty {
                Text(items.joined(separator: " · "))
                    .font(.system(size: 12.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(WT.inkTertiary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .padding(.top, isLandscape ? 12 : 16)
                    .accessibilityLabel("Detected hardware: \(items.joined(separator: ", "))")
                    .accessibilityIdentifier("onboarding.hardware")
            }

            primaryButton(
                title: "Continue",
                id: "onboarding.continue"
            ) {
                WT.hapticLight()
                goToStep(1)
            }
            .padding(.top, isLandscape ? 22 : 28)
        }
        .frame(maxWidth: 420, alignment: .leading)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, isLandscape ? 4 : 24)
        .padding(.top, isLandscape ? 12 : 8)
        .padding(.bottom, isLandscape ? 12 : 16)
    }

    @MainActor
    private var hardwareItems: [String] {
        let gear = store.gear
        let hasLog = gear.lenses.contains { lens in
            lens.formats.contains { $0.colours.contains(.log) || $0.colours.contains(.log2) }
        }

        var items: [String] = []
        if hasLog {
            items.append(gear.supportsAppleLog2 ? "Apple Log 2" : "Apple Log")
        }
        if gear.laser {
            items.append("LiDAR")
        }
        if gear.supportsFOA || gear.supportsStereoAudio {
            items.append("Dual-Mic")
        }
        if gear.supportsMultiCam {
            items.append("Multi-Cam")
        }
        if gear.proRes {
            items.append("ProRes")
        }
        return Array(items.prefix(4))
    }

    // MARK: - Step 1 (Permissions)

    @MainActor
    private var stepTopBar: some View {
        HStack(spacing: 0) {
            Button {
                WT.hapticSelect()
                goToStep(0)
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(WT.ink)
                    .offset(x: -0.5)
                    .frame(width: 34, height: 34)
                    .background(WT.sheet, in: .circle)
                    .overlay {
                        Circle()
                            .strokeBorder(WT.hairlineSoft, lineWidth: WT.hairlineWidth)
                    }
                    .frame(width: WT.hitMin, height: WT.hitMin)
                    .contentShape(Rectangle())
            }
            .buttonStyle(WitnessPressStyle())
            .accessibilityLabel("Back")
            .accessibilityIdentifier("onboarding.back")

            Spacer(minLength: 8)

            HStack(spacing: 7) {
                ForEach(0..<2, id: \.self) { index in
                    Circle()
                        .fill(index == step ? WT.ink : WT.inkTertiary.opacity(0.45))
                        .frame(width: 6, height: 6)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Step \(step + 1) of 2")
            .accessibilityIdentifier("onboarding.progress")

            Spacer(minLength: 8)

            Color.clear
                .frame(width: WT.hitMin, height: WT.hitMin)
                .accessibilityHidden(true)
        }
        .frame(height: WT.hitMin)
    }

    @MainActor
    private func permissionsStepBody(isLandscape: Bool) -> some View {
        VStack(spacing: 0) {
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: isLandscape ? 16 : 20) {
                    permissionsHeader(isLandscape: isLandscape)

                    WitnessSection(title: "Required") {
                        PermissionRow(
                            symbol: "video",
                            title: "Camera",
                            subtitle: "Video, 3D scan, and lighting probes",
                            state: store.permissions.camera,
                            isOptional: false,
                            isRequesting: false,
                            allowID: nil,
                            settingsID: "onboarding.settings_camera",
                            animateChanges: didFinishInitialPaint,
                            onAllow: nil
                        )
                        WitnessDivider(leading: 50)
                        PermissionRow(
                            symbol: "mic",
                            title: "Microphone",
                            subtitle: "Dual-mic stems, room tone, and sync",
                            state: store.permissions.microphone,
                            isOptional: false,
                            isRequesting: false,
                            allowID: nil,
                            settingsID: "onboarding.settings_microphone",
                            animateChanges: didFinishInitialPaint,
                            onAllow: nil
                        )
                    }

                    WitnessSection(title: "Optional") {
                        PermissionRow(
                            symbol: "location",
                            title: "Location",
                            subtitle: "Sun angle & compass",
                            state: store.permissions.location,
                            isOptional: true,
                            isRequesting: requestingOptional.contains(.location),
                            allowID: "onboarding.allow_location",
                            settingsID: "onboarding.settings_location",
                            animateChanges: didFinishInitialPaint,
                            onAllow: { requestOptional(.location) }
                        )
                        WitnessDivider(leading: 50)
                        PermissionRow(
                            symbol: "barometer",
                            title: "Motion",
                            subtitle: "Barometric height",
                            state: store.permissions.motion,
                            isOptional: true,
                            isRequesting: requestingOptional.contains(.motion),
                            allowID: "onboarding.allow_motion",
                            settingsID: "onboarding.settings_motion",
                            animateChanges: didFinishInitialPaint,
                            onAllow: { requestOptional(.motion) }
                        )
                    }
                }
                .frame(maxWidth: 420, alignment: .leading)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, isLandscape ? 4 : 20)
                .padding(.top, isLandscape ? 4 : 8)
                .padding(.bottom, 14)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .vertical)
            .scrollEdgeEffectStyle(.soft, for: .vertical)

            permissionsCTA(isLandscape: isLandscape)
                .frame(maxWidth: 420)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, isLandscape ? 4 : 20)
                .padding(.top, isLandscape ? 8 : 12)
                .padding(.bottom, isLandscape ? 10 : 16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func permissionsHeader(isLandscape: Bool) -> some View {
        if isLandscape {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    WitnessMark(size: 34, showTile: true)
                        .accessibilityHidden(true)

                    Text("Before your first take")
                        .font(.system(size: 23, weight: .bold))
                        .tracking(-0.4)
                        .foregroundStyle(WT.ink)
                        .lineLimit(2)
                        .minimumScaleFactor(0.9)
                        .accessibilityAddTraits(.isHeader)
                }

                Text("Camera and microphone record the take. The rest are optional.")
                    .font(.system(size: 14, weight: .regular))
                    .lineSpacing(1.5)
                    .foregroundStyle(WT.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else {
            VStack(alignment: .leading, spacing: 0) {
                WitnessMark(size: 34, showTile: true)
                    .accessibilityHidden(true)
                    .padding(.bottom, 12)

                Text("Before your first take")
                    .font(.system(size: 28, weight: .bold))
                    .tracking(-0.5)
                    .foregroundStyle(WT.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.bottom, 6)

                Text("Camera and microphone record the take. The rest are optional.")
                    .font(.system(size: 15, weight: .regular))
                    .lineSpacing(2)
                    .foregroundStyle(WT.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @MainActor
    private func permissionsCTA(isLandscape: Bool) -> some View {
        let camera = store.permissions.camera
        let microphone = store.permissions.microphone

        return VStack(spacing: isLandscape ? 2 : 6) {
            if camera == .undetermined || microphone == .undetermined {
                let ctaTitle = (camera == .undetermined && microphone == .undetermined)
                    ? "Allow Camera & Mic"
                    : (camera == .undetermined ? "Allow Camera" : "Allow Microphone")
                primaryButton(
                    title: ctaTitle,
                    id: "onboarding.allow_core",
                    isLoading: isRequestingCore,
                    action: requestCorePermissions
                )

                if camera == .granted {
                    secondaryButton(
                        title: "Start filming without mic",
                        id: "onboarding.start_without_mic"
                    ) {
                        WT.hapticLight()
                        onFinish()
                    }
                    .disabled(isRequestingCore)
                    .opacity(isRequestingCore ? 0.5 : 1.0)
                } else if camera == .denied {
                    secondaryButton(
                        title: "Continue to Library",
                        id: "onboarding.start"
                    ) {
                        WT.hapticLight()
                        onFinish()
                        router?.openSheet(.library)
                    }
                    .disabled(isRequestingCore)
                    .opacity(isRequestingCore ? 0.5 : 1.0)
                }
            } else if camera == .granted {
                primaryButton(
                    title: "Start filming",
                    id: "onboarding.start"
                ) {
                    WT.hapticMedium()
                    onFinish()
                }
            } else {
                primaryButton(
                    title: "Open Settings",
                    id: "onboarding.open_settings"
                ) {
                    WT.hapticLight()
                    WT.openAppSettings()
                }

                secondaryButton(
                    title: "Continue to Library",
                    id: "onboarding.start"
                ) {
                    WT.hapticLight()
                    onFinish()
                    router?.openSheet(.library)
                }
            }
        }
        .animation(
            didFinishInitialPaint ? WT.motion(WT.quick, reduce: reduceMotion) : nil,
            value: store.permissions
        )
    }

    // MARK: - Buttons

    private func primaryButton(
        title: String,
        id: String,
        isLoading: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                if isLoading {
                    ProgressView()
                        .controlSize(.small)
                        .tint(WT.base)
                }
                Text(title)
                    .font(.system(size: 16.5, weight: .semibold))
                    .foregroundStyle(WT.base)
                    .lineLimit(1)
            }
            .padding(.horizontal, 20)
            .frame(maxWidth: 420, minHeight: 54)
            .background(WT.ink.opacity(isLoading ? 0.88 : 1.0), in: .capsule)
            .contentShape(Capsule())
        }
        .buttonStyle(WitnessPressStyle(pressedScale: 0.97))
        .disabled(isLoading)
        .accessibilityLabel(isLoading ? "Requesting camera and microphone access" : title)
        .accessibilityIdentifier(id)
    }

    private func secondaryButton(
        title: String,
        id: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 14.5, weight: .medium))
                .foregroundStyle(WT.inkSecondary)
                .lineLimit(1)
                .frame(maxWidth: 420, minHeight: WT.hitMin)
                .contentShape(Rectangle())
        }
        .buttonStyle(WitnessPressStyle(pressedScale: 0.98))
        .accessibilityLabel(title)
        .accessibilityIdentifier(id)
    }

    // MARK: - Actions & Metrics

    @MainActor
    private func goToStep(_ target: Int) {
        let clamped = Self.clampStep(target)
        guard clamped != step else { return }
        if clamped == 1 {
            store.backend?.refreshPermissions()
        }
        withAnimation(WT.motion(WT.medium, reduce: reduceMotion)) {
            step = clamped
        }
    }

    @MainActor
    private func requestCorePermissions() {
        guard !isRequestingCore else { return }
        isRequestingCore = true
        WT.hapticLight()
        Task { @MainActor in
            defer { isRequestingCore = false }
            await store.backend?.requestCorePermissions()
            store.backend?.refreshPermissions()
            if store.permissions.camera == .granted && store.permissions.microphone == .granted {
                WT.hapticNotify(.success)
            }
        }
    }

    @MainActor
    private func requestOptional(_ kind: OptionalPermission) {
        guard !requestingOptional.contains(kind) else { return }
        requestingOptional.insert(kind)
        WT.hapticLight()
        Task { @MainActor in
            defer { requestingOptional.remove(kind) }
            await store.backend?.requestOptionalPermission(kind)
            store.backend?.refreshPermissions()
        }
    }

    private func stepTransition(offset: CGFloat) -> AnyTransition {
        reduceMotion ? .opacity : .offset(x: offset).combined(with: .opacity)
    }

    private func portraitHeroSceneHeight(for height: CGFloat) -> CGFloat {
        guard height > 0 else { return 0 }
        let reserved: CGFloat = height < 620 ? 344 : 378
        let cap = height * 0.54
        return min(cap, max(160, height - reserved))
    }

    private func portraitCompactSceneHeight(for height: CGFloat) -> CGFloat {
        guard height > 0 else { return 0 }
        let target: CGFloat = height < 680 ? 104 : 130
        return min(target, height * 0.22)
    }

    private nonisolated static func clampStep(_ value: Int) -> Int {
        min(max(value, 0), 1)
    }
}

// MARK: - Permission Row

private struct PermissionRow: View {
    let symbol: String
    let title: String
    let subtitle: String
    let state: PermissionState
    let isOptional: Bool
    let isRequesting: Bool
    let allowID: String?
    let settingsID: String
    let animateChanges: Bool
    let onAllow: (() -> Void)?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 12) {
                Image(systemName: symbol)
                    .font(.system(size: 16.5, weight: .medium))
                    .foregroundStyle(WT.inkSecondary)
                    .frame(width: 24, height: 24)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(WT.ink)
                        .lineLimit(1)

                    Text(subtitle)
                        .font(.system(size: 12.5, weight: .regular))
                        .foregroundStyle(WT.inkSecondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)

            trailingControl
                .fixedSize()
                .animation(
                    animateChanges ? WT.motion(WT.quick, reduce: reduceMotion) : nil,
                    value: state
                )
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .frame(minHeight: 58)
    }

    @MainActor
    @ViewBuilder
    private var trailingControl: some View {
        switch state {
        case .granted:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 19, weight: .medium))
                .foregroundStyle(WT.ok)
                .frame(width: 24, height: 24)
                .accessibilityLabel("Granted")

        case .denied:
            Button {
                WT.hapticLight()
                WT.openAppSettings()
            } label: {
                Text("Settings")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(WT.ink)
                    .padding(.horizontal, 12)
                    .frame(height: 30)
                    .background(WT.elevated, in: .capsule)
                    .overlay {
                        Capsule()
                            .strokeBorder(WT.hairlineStrong, lineWidth: WT.hairlineWidth)
                    }
                    .frame(minWidth: WT.hitMin, minHeight: WT.hitMin)
                    .contentShape(Rectangle())
            }
            .buttonStyle(WitnessPressStyle())
            .accessibilityLabel("Open Settings for \(title)")
            .accessibilityIdentifier(settingsID)

        case .undetermined:
            if isOptional {
                Button {
                    onAllow?()
                } label: {
                    ZStack {
                        Text("Allow")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(WT.ink)
                            .opacity(isRequesting ? 0 : 1)

                        if isRequesting {
                            ProgressView()
                                .controlSize(.small)
                                .tint(WT.ink)
                        }
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 30)
                    .background(WT.elevated, in: .capsule)
                    .overlay {
                        Capsule()
                            .strokeBorder(WT.hairlineStrong, lineWidth: WT.hairlineWidth)
                    }
                    .frame(minWidth: WT.hitMin, minHeight: WT.hitMin)
                    .contentShape(Rectangle())
                }
                .buttonStyle(WitnessPressStyle())
                .disabled(isRequesting)
                .accessibilityLabel(isRequesting ? "Requesting \(title) access" : "Allow \(title)")
                .modifier(OptionalAccessibilityID(id: allowID))
            } else {
                Circle()
                    .strokeBorder(WT.inkTertiary.opacity(0.65), lineWidth: 1.5)
                    .frame(width: 19, height: 19)
                    .frame(width: 24, height: 24)
                    .accessibilityLabel("Not yet allowed")
            }
        }
    }
}
