import SwiftUI

struct CameraRefusedView: View {
    let onOpenLibrary: () -> Void

    var body: some View {
        GeometryReader { geo in
            let isLandscape = geo.size.width > geo.size.height
            let layout = isLandscape
                ? AnyLayout(HStackLayout(spacing: 48))
                : AnyLayout(VStackLayout(spacing: 0))
            ScrollView {
                layout {
                    message
                        .frame(maxWidth: 360, maxHeight: isLandscape ? nil : .infinity)
                    actions
                        .frame(maxWidth: isLandscape ? 280 : 480)
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, minHeight: geo.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .tint(WT.ink)
    }

    private var message: some View {
        VStack(spacing: 10) {
            Image(systemName: "video.slash")
                .font(.system(size: 60, weight: .light))
                .foregroundStyle(.secondary)
                .padding(.bottom, 14)
                .accessibilityHidden(true)

            Text("Camera access is off")
                .font(.title.bold())
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("refused.title")

            Text("Turn it on in Settings to film and scan.")
                .font(.body)
                .foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var actions: some View {
        VStack(spacing: 12) {
            Button {
                WT.openAppSettings()
            } label: {
                Text("Open Settings")
                    .frame(maxWidth: .infinity)
            }
            .witnessProminent()
            .accessibilityIdentifier("refused.open_settings")

            Button(action: onOpenLibrary) {
                Text("Open Library")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glass)
            .controlSize(.large)
            .accessibilityIdentifier("refused.open_library")
        }
    }
}
