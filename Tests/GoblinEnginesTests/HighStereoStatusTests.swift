#if os(macOS)
import Testing
@testable import GoblinEngines

/// The popover's headphones line comes from this: call mode at a call rate must never read as High Stereo.
@Test func headsetStatusNamesTheModeItIsIn() {
    #expect(HighStereoStatus(supported: true, allowed: true, inCallMode: true, inMusicMode: false, rate: 48_000) == .highStereo(rate: 48_000))
    #expect(HighStereoStatus(supported: true, allowed: true, inCallMode: true, inMusicMode: false, rate: 24_000) == .callQuality(rate: 24_000))
    #expect(HighStereoStatus(supported: false, allowed: nil, inCallMode: true, inMusicMode: false, rate: 16_000) == .callQuality(rate: 16_000))
    #expect(HighStereoStatus(supported: true, allowed: false, inCallMode: false, inMusicMode: true, rate: 48_000) == .blocked)
    // Older drivers don't publish the blocking flag at all.
    #expect(HighStereoStatus(supported: true, allowed: nil, inCallMode: false, inMusicMode: true, rate: 48_000) == .ready)
    #expect(HighStereoStatus(supported: false, allowed: nil, inCallMode: false, inMusicMode: true, rate: 48_000) == .unsupported)
    // No line beats a wrong one: an unreadable rate, or a mode that's neither music nor call.
    #expect(HighStereoStatus(supported: true, allowed: true, inCallMode: true, inMusicMode: false, rate: 0) == nil)
    #expect(HighStereoStatus(supported: true, allowed: true, inCallMode: false, inMusicMode: false, rate: 48_000) == nil)
}
#endif
