import CoreAudio
import Foundation
import Testing
@testable import LMLCore

private let epoch = Date(timeIntervalSince1970: 1_800_000_000)
private func at(_ seconds: TimeInterval) -> Date { epoch.addingTimeInterval(seconds) }
private let speech: Float = 0.2, micNoise: Float = 0.005

/// A watchdog fed one update at a time, so each answer can sit inside `#expect`.
private final class Watch {
    var watchdog = SystemAudioWatchdog()
    func update(peak: Float, micPeak: Float, outputRunning: Bool, at now: Date) -> Bool {
        watchdog.update(peak: peak, micPeak: micPeak, outputRunning: outputRunning, at: now)
    }
}

struct SystemAudioWatchdogTests {
    @Test func zerosUnderTheUsersVoiceWhileTheCallPlaysAskForARebuildAfterThreeSeconds() {
        let watch = Watch()
        #expect(!watch.update(peak: 0.3, micPeak: speech, outputRunning: true, at: at(0)))
        #expect(!watch.update(peak: 0, micPeak: speech, outputRunning: true, at: at(1)))
        #expect(!watch.update(peak: 0, micPeak: speech, outputRunning: true, at: at(3.9)))
        #expect(watch.update(peak: 0, micPeak: speech, outputRunning: true, at: at(4)))
    }
    @Test func aQuietWaitingRoomNeverAsks() {
        let watch = Watch()
        for second in stride(from: 0.0, through: 600, by: 1) {
            #expect(!watch.update(peak: 0, micPeak: micNoise, outputRunning: true, at: at(second)))
        }
    }
    @Test func zerosWhileNoMeetingAppPlaysNeverAsk() {
        let watch = Watch()
        for second in stride(from: 0.0, through: 60, by: 1) {
            #expect(!watch.update(peak: 0, micPeak: speech, outputRunning: false, at: at(second)))
        }
    }
    @Test func itAsksOncePerSilenceAndAgainOnlyAfterTheCallIsHeard() {
        let watch = Watch()
        let asked = stride(from: 0.0, through: 300, by: 1).filter { watch.update(peak: 0, micPeak: speech, outputRunning: true, at: at($0)) }
        #expect(asked == [3])
        #expect(!watch.update(peak: 0, micPeak: speech, outputRunning: false, at: at(301)), "the app pausing its output does not re-arm it")
        #expect(!watch.update(peak: 0, micPeak: speech, outputRunning: true, at: at(310)))
        #expect(!watch.update(peak: 0.1, micPeak: speech, outputRunning: true, at: at(311)))
        let again = stride(from: 312.0, through: 400, by: 1).filter { watch.update(peak: 0, micPeak: speech, outputRunning: true, at: at($0)) }
        #expect(again == [315])
    }
    @Test func theSilenceCountsFromItsStartEvenIfTheUserSpeaksLate() {
        let watch = Watch()
        #expect(!watch.update(peak: 0, micPeak: micNoise, outputRunning: true, at: at(0)))
        #expect(!watch.update(peak: 0, micPeak: micNoise, outputRunning: true, at: at(2)))
        #expect(watch.update(peak: 0, micPeak: speech, outputRunning: true, at: at(3)))
    }
}

struct RebuildLimiterTests {
    @Test func rebuildsAreAtLeastThreeSecondsApart() {
        var limit = RebuildLimiter()
        #expect(limit.allows(at: at(0)))
        limit.record(at: at(0))
        #expect(!limit.allows(at: at(2.9)))
        #expect(limit.allows(at: at(3)))
    }
    @Test func aStormOfChangesGetsAtMostFiveRebuildsAMinute() {
        var limit = RebuildLimiter()
        var done: [TimeInterval] = []
        for tenth in 0...1800 {
            let now = Double(tenth) / 10
            if limit.allows(at: at(now)) { limit.record(at: at(now)); done.append(now) }
        }
        #expect(Array(done.prefix(6)) == [0, 3, 6, 9, 12, 60], "five, then a wait until the first leaves the minute")
        for start in stride(from: 0.0, through: 120, by: 0.5) {
            #expect(done.filter { $0 >= start && $0 < start + RebuildLimiter.window }.count <= RebuildLimiter.cap)
        }
    }
}

struct SystemAudioRouteTests {
    private static let float32Stereo = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: 8, mFramesPerPacket: 1,
        mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
    private let built = SystemAudioRoute(output: 73, outputRate: 48_000, outputStreams: [2], tap: float32Stereo)
    @Test func onlyARealChangeAsksForARebuild() {
        #expect(built.change(from: built) == nil)
        var airPodsCallProfile = built
        airPodsCallProfile.outputRate = 24_000; airPodsCallProfile.outputStreams = [1]
        #expect(airPodsCallProfile.change(from: built) == .sampleRate)
        var tapOnly = built; tapOnly.tap.rate = 16_000
        #expect(tapOnly.change(from: built) == .sampleRate)
        var mono = built; mono.tap.channels = 1
        #expect(mono.change(from: built) == .format)
        var speakers = built; speakers.output = 91
        #expect(speakers.change(from: built) == .outputDevice)
    }
    @Test func aFormatChangeThatKeepsTheRateAndChannelCountStillAsksForARebuild() {
        var int16 = built; int16.tap.flags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked; int16.tap.bits = 16
        #expect(int16.change(from: built) == .format, "the IOProc reads every sample as a 32-bit float")
        var planar = built; planar.tap.flags |= kAudioFormatFlagIsNonInterleaved
        #expect(planar.change(from: built) == .format)
        var compressed = built; compressed.tap.id = kAudioFormatAppleLossless
        #expect(compressed.change(from: built) == .format)
        var split = built; split.outputStreams = [1, 1]
        #expect(split.change(from: built) == .format, "two channels laid out as two streams")
    }
}

struct SilenceGuardRearmTests {
    @Test func callAudioLostMidCallWarnsAgainAfterAMinuteOfTheUserTalkingIntoIt() {
        var guardrail = SilenceGuard()
        guardrail.update(peak: 0.3, sampleCount: 100, outputRunning: true, at: at(0))
        for second in stride(from: 1.0, through: 60, by: 1) {
            guardrail.update(peak: 0, sampleCount: 100, outputRunning: true, speaking: second == 20, at: at(second))
            #expect(!guardrail.warning)
        }
        guardrail.update(peak: 0, sampleCount: 100, outputRunning: true, at: at(61)); #expect(guardrail.warning)
        guardrail.update(peak: 0.05, sampleCount: 100, outputRunning: true, at: at(62)); #expect(!guardrail.warning, "clears once the call is heard")
    }
    @Test func aQuietRoomAfterTheCallWasHeardStaysQuiet() {
        var guardrail = SilenceGuard()
        guardrail.update(peak: 0.3, sampleCount: 100, outputRunning: true, at: at(0))
        for second in stride(from: 1.0, through: 900, by: 1) {
            guardrail.update(peak: 0, sampleCount: 100, outputRunning: true, speaking: false, at: at(second))
        }
        #expect(!guardrail.warning)
    }
    @Test func systemAudioThatStopsDeliveringMidCallWarnsToo() {
        var guardrail = SilenceGuard()
        guardrail.update(peak: 0.3, sampleCount: 100, outputRunning: true, at: at(0))
        for second in stride(from: 1.0, through: 61, by: 1) {
            guardrail.update(peak: 0, sampleCount: 0, outputRunning: true, speaking: true, at: at(second))
        }
        #expect(guardrail.warning)
    }
    @Test func speechBeforeTheSilenceDoesNotCount() {
        var guardrail = SilenceGuard()
        guardrail.update(peak: 0.3, sampleCount: 100, outputRunning: true, speaking: true, at: at(0))
        guardrail.update(peak: 0, sampleCount: 100, outputRunning: false, speaking: true, at: at(1))
        for second in stride(from: 2.0, through: 120, by: 1) {
            guardrail.update(peak: 0, sampleCount: 100, outputRunning: true, at: at(second))
        }
        #expect(!guardrail.warning)
    }
}
