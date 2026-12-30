#if DEBUG || targetEnvironment(simulator)
import SwiftUI

/// Shows one new view on its own so it can be screenshotted in the simulator.
/// Launch with `-screen gallery -tab <name>[:<arg>]`. Compiled out of Release.
struct DebugGalleryView: View {
    let name: String
    let store: WitnessStore
    let router: WitnessRouter

    private var key: String { name.split(separator: ":").first.map(String.init) ?? name }
    private var arg: String? {
        let parts = name.split(separator: ":", maxSplits: 1)
        return parts.count > 1 ? String(parts[1]) : nil
    }

    var body: some View {
        ZStack {
            WT.canvas.ignoresSafeArea()
            content
        }
        .preferredColorScheme(.dark)
    }

    @ViewBuilder private var content: some View {
        switch key {
        case "explainers":
            ExplainerGallery(page: arg)
        case "prostrip", "looks", "controls":
            ControlsGallery(kind: key, arg: arg, store: store, router: router)
        default:
            Text(name).foregroundStyle(WT.inkSecondary)
        }
    }
}
#endif