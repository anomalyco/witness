import Testing
import simd
@testable import Witness

@Suite("Shared Contract Smoke")
struct ContractSmokeTests {
    @Test("Apple Log 18% grey and round-trip")
    func appleLogRoundTrip() {
        let encoded = ColorScience.linearToAppleLog(0.18)
        #expect(abs(encoded - 0.4883) < 0.001)
        let decoded = ColorScience.appleLogToLinear(encoded)
        #expect(abs(decoded - 0.18) < 1e-5)
    }

    @Test("Apple Wide Gamut preserves D65 white")
    func awgWhite() {
        let w = ColorScience.appleWideGamutToBT709 * SIMD3<Float>(1, 1, 1)
        #expect(abs(w.x - 1) < 1e-5 && abs(w.y - 1) < 1e-5 && abs(w.z - 1) < 1e-5)
    }
}