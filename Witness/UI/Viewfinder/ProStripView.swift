import SwiftUI

/// Placeholder: the live values as plain text, until the real strip replaces this file.
struct ProStripView: View {
    let store: WitnessStore
    let router: WitnessRouter

    var body: some View {
        let reading = store.reading
        HStack(spacing: 0) {
            value("FPS", Setup.Camera.formatFPS(store.vfLeadCamera.fps))
            value("Shutter", "1/\(Int((1 / max(reading.exposureSeconds, 0.0001)).rounded()))")
            value("ISO", "\(Int(reading.iso.rounded()))")
            value("WB", "\(Int(reading.kelvin.rounded()))K")
            Button {
                WT.hapticLight()
                router.openControls()
            } label: {
                Text("More")
                    .font(.footnote.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: WT.hitMin)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Opens Controls")
            .accessibilityIdentifier("prostrip.more")
        }
        .padding(.horizontal, 8)
        .frame(maxWidth: 440)
        .glassEffect(WT.chromeGlass, in: .rect(cornerRadius: WT.hitMin / 2))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("vf.prostrip")
    }

    private func value(_ name: String, _ text: String) -> some View {
        VStack(spacing: 0) {
            Text(name)
                .font(.caption2.weight(.medium))
                .foregroundStyle(Color.white.opacity(0.8))
            Text(text)
                .font(.footnote.weight(.semibold))
                .monospacedDigit()
        }
        .lineLimit(1)
        .frame(maxWidth: .infinity, minHeight: WT.hitMin)
        .accessibilityElement(children: .combine)
    }
}
