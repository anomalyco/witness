import SwiftUI

/// Flat-dark modal sheet wrapper hosting the shared audio stage (routing,
/// metering, room tone, wild track, and impulse response) without duplication.
struct AudioSheetView: View {
    let store: WitnessStore
    var router: WitnessRouter? = nil
    var attachTarget: RecordingBundle? = nil
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            WitnessSheetHeader(
                title: "Audio",
                subtitle: store.audioRoute.inputName,
                onClose: onClose,
                closeID: "audio.close"
            )

            Rectangle()
                .fill(WT.hairline)
                .frame(height: WT.hairlineWidth)
                .ignoresSafeArea(edges: .horizontal)

            AudioModeStageView(
                store: store,
                router: router,
                attachTarget: attachTarget,
                isEmbeddedInSheet: true
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .scrollEdgeEffectStyle(.soft, for: .vertical)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(WT.sheet)
        .presentationBackground(WT.sheet)
        .tint(WT.ink)
        .preferredColorScheme(.dark)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("audio.sheet")
        .accessibilityAction(.escape) {
            onClose()
        }
        .onAppear {
            store.backend?.refreshAudioRoute()
        }
        .onDisappear {
            store.backend?.reconcileSessionIfIdle()
        }
    }
}
