import SwiftUI

struct CameraRefusedView: View {
    let onOpenLibrary: () -> Void

    @Environment(\.verticalSizeClass) private var verticalSizeClass

    var body: some View {
        ZStack {
            WT.canvas
                .ignoresSafeArea()

            GeometryReader { proxy in
                let isLandscape = verticalSizeClass == .compact || proxy.size.width > proxy.size.height

                ViewThatFits(in: .vertical) {
                    content(isLandscape: isLandscape, availableWidth: proxy.size.width)

                    ScrollView(.vertical) {
                        content(isLandscape: isLandscape, availableWidth: proxy.size.width)
                    }
                    .scrollIndicators(.hidden)
                    .scrollBounceBehavior(.basedOnSize)
                    .scrollEdgeEffectStyle(.soft, for: .vertical)
                }
                .frame(width: proxy.size.width, height: proxy.size.height)
            }
        }
        .tint(WT.ink)
        .preferredColorScheme(.dark)
    }

    @MainActor
    @ViewBuilder
    private func content(isLandscape: Bool, availableWidth: CGFloat) -> some View {
        if isLandscape {
            landscapeLayout(availableWidth: availableWidth)
        } else {
            portraitLayout
        }
    }

    @MainActor
    private var portraitLayout: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 32)

            messageBlock

            Spacer(minLength: 36)

            actionStack
                .frame(maxWidth: 340)
        }
        .padding(.horizontal, 28)
        .padding(.top, 24)
        .padding(.bottom, 24)
        .frame(maxWidth: .infinity)
    }

    @MainActor
    private func landscapeLayout(availableWidth: CGFloat) -> some View {
        let horizontalPadding: CGFloat = availableWidth >= 700 ? 32 : 24
        let columnSpacing: CGFloat = availableWidth >= 740 ? 52 : 36

        return HStack(alignment: .center, spacing: columnSpacing) {
            messageBlock
                .frame(maxWidth: 340)

            actionStack
                .frame(maxWidth: 276)
        }
        .padding(.horizontal, horizontalPadding)
        .padding(.vertical, 20)
        .frame(maxWidth: .infinity)
    }

    @MainActor
    private var messageBlock: some View {
        VStack(spacing: 20) {
            emblem

            VStack(spacing: 10) {
                Text("Camera access is off")
                    .font(.system(size: 26, weight: .bold))
                    .tracking(-0.3)
                    .foregroundStyle(WT.ink)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("refused.title")

                Text("Turn on Camera for Witness in Settings to film, scan, and capture lighting. You can still inspect and export saved takes.")
                    .font(.system(size: 15, weight: .regular))
                    .lineSpacing(3)
                    .foregroundStyle(WT.inkSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 340)
            }
        }
    }

    @MainActor
    private var emblem: some View {
        WitnessMark(size: 52, showTile: true)
            .overlay(alignment: .bottomTrailing) {
                Image(systemName: "video.slash")
                    .font(.system(size: 11, weight: .medium))
                    .symbolRenderingMode(.monochrome)
                    .foregroundStyle(WT.inkSecondary)
                    .frame(width: 26, height: 26)
                    .background(WT.row, in: Circle())
                    .overlay {
                        Circle()
                            .strokeBorder(WT.hairlineStrong, lineWidth: 0.75)
                    }
                    .padding(2)
                    .background(WT.canvas, in: Circle())
                    .offset(x: 10, y: 10)
            }
            .padding(.bottom, 8)
            .accessibilityHidden(true)
    }

    @MainActor
    private var actionStack: some View {
        VStack(spacing: 12) {
            Button {
                WT.hapticLight()
                WT.openAppSettings()
            } label: {
                Text("Open Settings")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(WT.base)
                    .padding(.horizontal, 20)
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .background(WT.ink, in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(WitnessPressStyle(pressedScale: 0.97))
            .accessibilityIdentifier("refused.open_settings")
            .accessibilityLabel("Open Settings")
            .accessibilityHint("Opens Settings to turn on Camera access for Witness.")

            Button {
                WT.hapticLight()
                onOpenLibrary()
            } label: {
                Text("Open Library")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(WT.ink)
                    .padding(.horizontal, 20)
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .background(WT.row, in: Capsule())
                    .overlay {
                        Capsule()
                            .strokeBorder(WT.hairlineSoft, lineWidth: 1)
                    }
                    .contentShape(Capsule())
            }
            .buttonStyle(WitnessPressStyle(pressedScale: 0.97))
            .accessibilityIdentifier("refused.open_library")
            .accessibilityLabel("Open Library")
            .accessibilityHint("Opens saved takes to inspect and export.")
        }
    }
}
