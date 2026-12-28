import Foundation

/// Entry point connecting `WitnessStore` to the capture engine.
@MainActor
func makeWitnessBackend(store: WitnessStore) -> any WitnessBackend {
    LiveWitnessBackend(store: store)
}
