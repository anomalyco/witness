#if DEBUG || targetEnvironment(simulator)
import SwiftUI

/// Every explainer card on one scrolling page, for simulator screenshots.
/// `page` picks a subset; nil shows the first page.
struct ExplainerGallery: View {
    let page: String?

    var body: some View {
        Text("Explainers").foregroundStyle(WT.inkSecondary)
    }
}
#endif