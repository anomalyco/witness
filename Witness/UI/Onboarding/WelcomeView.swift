import SwiftUI

/// First launch: what Witness is, how it will be used, then camera and microphone.
/// RootView applies the chosen setup once this finishes.
struct WelcomeView: View {
    let store: WitnessStore
    var router: WitnessRouter? = nil
    var initialStep: OnboardingStep = .welcome
    let onFinish: () -> Void

    @State private var path: [OnboardingStep]
    @State private var isRequesting = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    init(
        store: WitnessStore,
        router: WitnessRouter? = nil,
        initialStep: OnboardingStep = .welcome,
        onFinish: @escaping () -> Void
    ) {
        self.store = store
        self.router = router
        self.initialStep = initialStep
        self.onFinish = onFinish
        _path = State(initialValue: Self.path(to: initialStep))
    }

    private static func path(to step: OnboardingStep) -> [OnboardingStep] {
        switch step {
        case .welcome: []
        case .mode: [.mode]
        case .permissions: [.mode, .permissions]
        }
    }

    var body: some View {
        NavigationStack(path: $path) {
            welcomeStep
                .containerBackground(Color.black, for: .navigation)
                .toolbarVisibility(.hidden, for: .navigationBar)
                .navigationDestination(for: OnboardingStep.self) { step in
                    destination(step)
                        .containerBackground(Color.black, for: .navigation)
                        .navigationBarTitleDisplayMode(.inline)
                }
        }
        .preferredColorScheme(.dark)
        .tint(WT.ink)
        .onAppear { store.backend?.refreshPermissions() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { store.backend?.refreshPermissions() }
        }
        .onChange(of: initialStep) { _, step in
            path = Self.path(to: step)
        }
    }

    @ViewBuilder
    private func destination(_ step: OnboardingStep) -> some View {
        switch step {
        case .welcome: welcomeStep
        case .mode: modeStep
        case .permissions: permissionsStep
        }
    }

    // MARK: - Welcome

    private var welcomeStep: some View {
        GeometryReader { geo in
            if geo.size.width > geo.size.height {
                HStack(spacing: 24) {
                    scene
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    welcomeText
                        .frame(maxWidth: 400)
                }
                .padding(.horizontal, 24)
                .frame(width: geo.size.width, height: geo.size.height)
            } else {
                VStack(spacing: 0) {
                    scene
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: 120, maxHeight: .infinity)
                    welcomeText
                        .layoutPriority(1)
                }
                .frame(width: geo.size.width, height: geo.size.height)
            }
        }
    }

    private var scene: some View {
        OnboardingSceneView(step: 0)
            .mask {
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0),
                        .init(color: .black, location: 0.10),
                        .init(color: .black, location: 0.80),
                        .init(color: .clear, location: 1),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
            .accessibilityHidden(true)
    }

    private var welcomeText: some View {
        ViewThatFits(in: .vertical) {
            welcomeTextContent
            ScrollView { welcomeTextContent }
                .scrollBounceBehavior(.basedOnSize)
        }
    }

    private var welcomeTextContent: some View {
        VStack(spacing: 0) {
            WitnessMark(size: 64)
                .padding(.bottom, 20)

            Text("Welcome to Witness")
                .font(.largeTitle.bold())
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
                .padding(.bottom, 8)

            Text("Film a shot and capture the space around it.")
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 36)

            continueButton { go(to: .mode) }
        }
        .frame(maxWidth: 480)
        .padding(.horizontal, 24)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity)
    }

    // MARK: - How it will be used

    /// Every setup until the hardware is known, so a card never appears late.
    private var modeChoices: [AppSetupMode] {
        let canScan = store.isSimulated || !store.didDiscoverGear || !store.scanChoices.isEmpty
        return AppSetupMode.allCases.filter { $0 != .scan || canScan }
    }

    private var modeStep: some View {
        page(
            title: "How will you use Witness?",
            subtitle: "You can change this anytime in Settings."
        ) {
            VStack(spacing: 12) {
                ForEach(modeChoices) { mode in
                    SetupModeCard(mode: mode, isSelected: store.setupMode == mode) {
                        guard store.setupMode != mode else { return }
                        WT.hapticLight()
                        withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
                            store.setupMode = mode
                        }
                    }
                }
            }
        } action: {
            if !modeChoices.contains(store.setupMode) { store.setupMode = .solo }
            go(to: .permissions)
        }
    }

    // MARK: - Camera and microphone

    private var permissionsStep: some View {
        page(
            title: "Camera and microphone",
            subtitle: "Witness needs access to film and record sound."
        ) {
            VStack(spacing: 0) {
                PermissionRow(
                    symbol: "video",
                    title: "Camera",
                    state: store.permissions.camera,
                    pendingLabel: "Required",
                    settingsID: "onboarding.settings_camera"
                )
                Divider()
                    .padding(.leading, 56)
                PermissionRow(
                    symbol: "mic",
                    title: "Microphone",
                    state: store.permissions.microphone,
                    pendingLabel: "Recommended",
                    settingsID: "onboarding.settings_microphone"
                )
            }
            .background(Color.white.opacity(0.08), in: .rect(cornerRadius: 20))
        } action: {
            requestAndFinish()
        }
    }

    // MARK: - Shared page

    private func page<Content: View>(
        title: String,
        subtitle: String,
        @ViewBuilder content: () -> Content,
        action: @escaping () -> Void
    ) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text(title)
                    .font(.largeTitle.bold())
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.bottom, 8)

                Text(subtitle)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 28)

                content()
            }
            .frame(maxWidth: 480, alignment: .leading)
            .padding(.horizontal, 24)
            .padding(.top, 8)
            .padding(.bottom, 24)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollEdgeEffectStyle(.soft, for: .bottom)
        .safeAreaBar(edge: .bottom, spacing: 0) {
            continueButton(action: action)
                .frame(maxWidth: 480)
                .padding(.horizontal, 24)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity)
        }
    }

    private func continueButton(action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text("Continue")
                .frame(maxWidth: .infinity)
                .opacity(isRequesting ? 0 : 1)
                .overlay {
                    if isRequesting { ProgressView() }
                }
        }
        .witnessProminent()
        .disabled(isRequesting)
        .accessibilityIdentifier("onboarding.continue")
    }

    // MARK: - Actions

    private func go(to step: OnboardingStep) {
        guard path.last != step else { return }
        path.append(step)
    }

    /// Asks only for what has not been answered. A refused microphone still opens the camera, and
    /// RootView shows CameraRefusedView when the camera itself is refused.
    private func requestAndFinish() {
        guard !isRequesting else { return }
        let permissions = store.permissions
        guard permissions.camera == .undetermined || permissions.microphone == .undetermined else {
            onFinish()
            return
        }
        isRequesting = true
        Task { @MainActor in
            await store.backend?.requestCorePermissions()
            store.backend?.refreshPermissions()
            isRequesting = false
            onFinish()
        }
    }
}

// MARK: - Setup Card

private struct SetupModeCard: View {
    let mode: AppSetupMode
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        Button(action: action) {
            HStack(spacing: 16) {
                Image(systemName: mode.symbol)
                    .font(.title2)
                    .foregroundStyle(.primary)
                    .frame(width: 36)

                VStack(alignment: .leading, spacing: 4) {
                    Text(mode.title)
                        .font(.headline)
                        .foregroundStyle(.primary)
                    Text(mode.detail)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isSelected ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 20)
            .background(Color.white.opacity(isSelected ? 0.16 : 0.08), in: shape)
            .overlay {
                shape.strokeBorder(Color.white.opacity(isSelected ? 0.95 : 0), lineWidth: 1.5)
            }
            .contentShape(shape)
        }
        .buttonStyle(WitnessPressStyle(pressedScale: 0.98))
        .accessibilityLabel(mode.title)
        .accessibilityValue(mode.detail)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("onboarding.mode.\(mode.rawValue)")
    }
}

// MARK: - Permission Row

private struct PermissionRow: View {
    let symbol: String
    let title: String
    let state: PermissionState
    let pendingLabel: String
    let settingsID: String

    var body: some View {
        HStack(spacing: 16) {
            Image(systemName: symbol)
                .font(.title3)
                .frame(width: 24)
                .accessibilityHidden(true)

            Text(title)
                .font(.body)

            Spacer(minLength: 12)

            switch state {
            case .granted:
                Label("Allowed", systemImage: "checkmark")
                    .foregroundStyle(WT.ok)
            case .undetermined:
                Text(pendingLabel)
                    .foregroundStyle(.secondary)
            case .denied:
                Button {
                    WT.openAppSettings()
                } label: {
                    Text("Open Settings")
                        .fontWeight(.semibold)
                        .frame(minHeight: WT.hitMin)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(title) is off. Open Settings")
                .accessibilityIdentifier(settingsID)
            }
        }
        .font(.subheadline)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(minHeight: 60)
        .accessibilityElement(children: state == .denied ? .contain : .combine)
    }
}
