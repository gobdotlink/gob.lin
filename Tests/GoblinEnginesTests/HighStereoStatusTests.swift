import Testing
@testable import GoblinEngines

/// The popover's headphones line comes from this: call mode at a call rate must never read as High Stereo.
@Test func headsetStatusNamesTheModeItIsIn() {
    #expect(HighStereoStatus(supported: true, allowed: true, inCallMode: true, rate: 48_000) == .highStereo(rate: 48_000))
    #expect(HighStereoStatus(supported: true, allowed: true, inCallMode: true, rate: 24_000) == .callQuality(rate: 24_000))
    #expect(HighStereoStatus(supported: false, allowed: nil, inCallMode: true, rate: 16_000) == .callQuality(rate: 16_000))
    #expect(HighStereoStatus(supported: true, allowed: false, inCallMode: false, rate: 48_000) == .blocked)
    // Older drivers don't publish the blocking flag at all.
    #expect(HighStereoStatus(supported: true, allowed: nil, inCallMode: false, rate: 48_000) == .ready)
    #expect(HighStereoStatus(supported: false, allowed: nil, inCallMode: false, rate: 48_000) == .unsupported)
}
