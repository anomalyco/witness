import SwiftUI

/// Room Tone & Audio, with microphone settings one tap away.
struct AudioSheetView: View {
    let store: WitnessStore
    var router: WitnessRouter? = nil
    var attachTarget: RecordingBundle? = nil
    let onClose: () -> Void

    @State private var showsMicrophone: Bool

    init(
        store: WitnessStore,
        router: WitnessRouter? = nil,
        attachTarget: RecordingBundle? = nil,
        onClose: @escaping () -> Void
    ) {
        self.store = store
        self.router = router
        self.attachTarget = attachTarget
        self.onClose = onClose
        _showsMicrophone = State(initialValue: store.audioSubmode == .console)
    }

    private var isBusy: Bool {
        switch store.irSnapshot.phase {
        case .armed, .capturing, .analyzing: return true
        case .idle, .done, .failed: break
        }
        return store.isRecordingWildTrack || store.roomTone.phase == .countdown || store.roomTone.phase == .recording
    }

    var body: some View {
        NavigationStack {
            AudioModeStageView(
                store: store,
                router: router,
                attachTarget: attachTarget,
                isEmbeddedInSheet: true
            )
            .navigationTitle("Room Tone & Audio")
            .navigationBarTitleDisplayMode(.inline)
            .containerBackground(.clear, for: .navigation)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Microphone", systemImage: "mic") { showsMicrophone = true }
                        .disabled(isBusy)
                        .accessibilityIdentifier("audio.microphone")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Close", systemImage: "xmark", action: onClose)
                        .accessibilityIdentifier("audio.close")
                }
            }
            .navigationDestination(isPresented: $showsMicrophone) {
                MicrophoneSettingsPage(store: store)
            }
        }
        .tint(WT.ink)
        .accessibilityIdentifier("audio.sheet")
        .accessibilityAction(.escape, onClose)
        .onAppear {
            store.backend?.refreshAudioRoute()
        }
        .onDisappear { store.backend?.reconcileSessionIfIdle() }
    }
}
