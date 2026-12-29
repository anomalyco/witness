import SwiftUI
import UIKit

/// Send to Mac. Nothing is on the network until Start is tapped, and closing the sheet stops it.
@MainActor
struct OffloadSheetView: View {
    let store: WitnessStore
    /// Kept for callers. The computer always sees every recording.
    var selectedBundle: RecordingBundle? = nil
    let onClose: () -> Void

    private enum CopiedItem: Equatable { case address, pin }

    /// Changed in Settings › Advanced.
    @AppStorage("witness.offload.requirePIN") private var requirePIN = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var detent: PresentationDetent?
    @State private var isStarting = false
    @State private var copied: CopiedItem?
    @State private var confirmsClose = false

    init(
        store: WitnessStore,
        selectedBundle: RecordingBundle? = nil,
        onClose: @escaping () -> Void
    ) {
        self.store = store
        self.selectedBundle = selectedBundle
        self.onClose = onClose
    }

    private var status: OffloadStatus { store.offload }
    private var showsPIN: Bool { status.requirePIN && !status.pin.isEmpty }
    private var isSending: Bool {
        status.isRunning && (status.activeConnections > 0 || status.speedMBps > 0)
    }

    private var selectedDetent: Binding<PresentationDetent> {
        let initial: PresentationDetent = dynamicTypeSize.isAccessibilitySize || status.isRunning ? .large : .medium
        return Binding(get: { detent ?? initial }, set: { detent = $0 })
    }

    var body: some View {
        NavigationStack {
            Group {
                if status.isRunning { runningView } else { idleView }
            }
            .animation(WT.motion(WT.spring, reduce: reduceMotion), value: status.isRunning)
            // The start screen already says it in large type.
            .navigationTitle(status.isRunning ? "Send to Mac" : "")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Close", systemImage: "xmark") {
                        if isSending { confirmsClose = true } else { onClose() }
                    }
                    .labelStyle(.iconOnly)
                    .accessibilityIdentifier("offload.close")
                    .confirmationDialog(
                        "Stop copying files?",
                        isPresented: $confirmsClose,
                        titleVisibility: .visible
                    ) {
                        Button("Stop and Close", role: .destructive, action: onClose)
                        Button("Keep Copying", role: .cancel) {}
                    } message: {
                        Text("Files that are still copying won’t finish.")
                    }
                }
            }
        }
        .presentationDetents([.medium, .large], selection: selectedDetent)
        .interactiveDismissDisabled(isSending)
        .onChange(of: dynamicTypeSize.isAccessibilitySize) { _, isAccessibilitySize in
            if isAccessibilitySize { detent = .large }
        }
        .onChange(of: status) { old, new in
            if !old.isRunning && new.isRunning { detent = .large }
            if new.isRunning || new.errorMessage != nil { isStarting = false }
        }
        .task(id: isStarting) {
            // Never leave Start spinning if the network does not answer.
            guard isStarting else { return }
            try? await Task.sleep(for: .seconds(12))
            if !Task.isCancelled { isStarting = false }
        }
        .task(id: copied) {
            guard copied != nil else { return }
            try? await Task.sleep(for: .seconds(1.8))
            if !Task.isCancelled { copied = nil }
        }
        .onDisappear(perform: stop)
    }

    // MARK: - Off

    private var idleView: some View {
        ScrollView {
            VStack(spacing: 10) {
                Image(systemName: "laptopcomputer.and.iphone")
                    .font(.system(size: 52, weight: .light))
                    .foregroundStyle(.secondary)
                    .padding(.bottom, 10)
                    .accessibilityHidden(true)

                Text("Send to Mac")
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)

                Text("Copy recordings to a computer on the same Wi-Fi.")
                    .foregroundStyle(Color.white.opacity(0.75))

                if requirePIN {
                    Text("A 6-digit PIN protects your files.")
                        .font(.footnote)
                        .foregroundStyle(Color.white.opacity(0.72))
                        .padding(.top, 4)
                }

                if let error = status.errorMessage, !error.isEmpty {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(WT.caution)
                        .padding(.top, 12)
                        .accessibilityIdentifier("offload.error")
                }
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 320)
            .frame(maxWidth: .infinity)
            .padding(24)
        }
        .defaultScrollAnchor(.center, for: .alignment)
        .scrollBounceBehavior(.basedOnSize)
        .scrollEdgeEffectStyle(.soft, for: .bottom)
        .safeAreaBar(edge: .bottom, spacing: 0) {
            Button(action: start) {
                Text(isStarting ? "Starting…" : "Start")
                    .frame(maxWidth: .infinity)
            }
            .witnessProminent()
            .disabled(isStarting)
            .accessibilityIdentifier("offload.start")
            .modifier(BottomButtonLayout())
        }
    }

    // MARK: - On

    private var runningView: some View {
        Form {
            if let link {
                Section {
                    VStack(spacing: 16) {
                        QRCodeView(payload: link, size: 184)
                            .accessibilityIdentifier("offload.qr")
                        Text("Open this address on your Mac")
                            .font(.headline)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                }

                Section {
                    copyRow("Address", value: status.urlString, item: .address, id: "offload.copy_url")
                    if showsPIN {
                        copyRow("PIN", value: status.pin, item: .pin, id: "offload.copy_pin")
                    }
                } footer: {
                    Text("Keep Witness open while files copy.")
                }
            } else {
                Section {
                    Label("Connect this iPhone to Wi-Fi, then stop and start again.", systemImage: "wifi")
                        .accessibilityIdentifier("offload.no_wifi")
                }
            }

            if isSending {
                Section {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text(sendingText)
                            .monospacedDigit()
                            .contentTransition(reduceMotion ? .identity : .numericText())
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("offload.sending")
                }
            }
        }
        .witnessSheetForm()
        .animation(WT.motion(WT.spring, reduce: reduceMotion), value: isSending)
        .safeAreaBar(edge: .bottom, spacing: 0) {
            Button(role: .destructive) {
                WT.hapticLight()
                stop()
            } label: {
                Text("Stop")
                    .fontWeight(.semibold)
                    .foregroundStyle(WT.tally)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glass)
            .controlSize(.large)
            .accessibilityIdentifier("offload.stop")
            .modifier(BottomButtonLayout())
        }
    }

    private var sendingText: String {
        let speed = status.speedMBps
        guard speed.isFinite, speed > 0 else { return "Sending…" }
        return String(format: speed >= 10 ? "Sending… %.0f MB/s" : "Sending… %.1f MB/s", speed)
    }

    /// The address with the PIN inside it, so scanning is the only step.
    private var link: String? {
        guard !status.urlString.isEmpty, var parts = URLComponents(string: status.urlString) else { return nil }
        if parts.path.isEmpty { parts.path = "/" }
        if showsPIN { parts.queryItems = [URLQueryItem(name: "pin", value: status.pin)] }
        return parts.string
    }

    private func copyRow(_ title: String, value: String, item: CopiedItem, id: String) -> some View {
        Button {
            UIPasteboard.general.string = value
            WT.hapticLight()
            copied = item
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.footnote)
                        .foregroundStyle(Color.secondary)
                    Text(value)
                        .font(item == .pin ? .title2.weight(.semibold) : .body)
                        .monospacedDigit()
                        .kerning(item == .pin ? 3 : 0)
                        .foregroundStyle(Color.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .multilineTextAlignment(.leading)
                Spacer(minLength: 8)
                Image(systemName: copied == item ? "checkmark" : "doc.on.doc")
                    .foregroundStyle(copied == item ? WT.ok : Color.secondary)
                    .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
            }
            .frame(minHeight: WT.hitMin)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("\(title), \(value)")
        .accessibilityValue(copied == item ? "Copied" : "")
        .accessibilityHint("Copies it")
        .accessibilityIdentifier(id)
    }

    // MARK: - Actions

    private func start() {
        WT.hapticLight()
        store.offload.errorMessage = nil
        isStarting = true
        store.backend?.setOffloadServer(enabled: true, requirePIN: requirePIN)
    }

    private func stop() {
        guard status.isRunning || isStarting else { return }
        isStarting = false
        store.backend?.setOffloadServer(enabled: false, requirePIN: requirePIN)
    }
}

private struct BottomButtonLayout: ViewModifier {
    func body(content: Content) -> some View {
        content
            .frame(maxWidth: 420)
            .padding(.horizontal, 24)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity)
    }
}
