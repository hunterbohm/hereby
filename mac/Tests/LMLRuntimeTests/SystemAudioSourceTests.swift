import CoreAudio
import Foundation
import Testing
import LMLCore
@testable import hereby

/// Waits up to `seconds` for `condition`.
@MainActor private func until(_ seconds: Double = 1, _ condition: () -> Bool) async {
    for _ in 0..<Int(seconds * 100) where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
}

private let float32Stereo = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
    mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: 8, mFramesPerPacket: 1,
    mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)

/// The tap rebuilds for a route that changed while it was being built, before anything listened for the change.
@MainActor struct TapRouteTests {
    private let built = SystemAudioRoute(output: 73, outputRate: 48_000, outputStreams: [2], tap: float32Stereo)
    /// A tap whose route reads as `now`, with listeners that never fire: the switch already happened.
    private final class Reasons { var all: [SystemAudioRebuild] = [] }
    private func tap(reading now: SystemAudioRoute) -> (TapSource, Reasons) {
        let reasons = Reasons()
        let source = TapSource(clock: CaptureClock(), sink: { _ in }, readRoute: { _ in now }, listen: { _, _, _ in {} })
        source.onRebuild = { reasons.all.append($0) }
        return (source, reasons)
    }
    @Test func anOutputSwitchBeforeTheListenersWereInRebuildsTheTap() async {
        var speakers = built; speakers.output = 91
        let (source, reasons) = tap(reading: speakers)
        source.track(built: built)
        await until { !reasons.all.isEmpty }
        #expect(reasons.all == [.outputDevice])
        await source.stop()
    }
    @Test func aRouteThatHeldStillIsLeftAlone() async {
        let (source, reasons) = tap(reading: built)
        source.track(built: built)
        try? await Task.sleep(for: .milliseconds(800))
        #expect(reasons.all.isEmpty)
        await source.stop()
    }
}

/// A ScreenCaptureKit stream that runs from start to stop, and can hold its first stop as ScreenCaptureKit takes its time.
@MainActor private final class FakeStream: CaptureStream {
    private(set) var running = false
    private var stops = 0
    private var holdsFirstStop: Bool
    private var held: CheckedContinuation<Void, Never>?
    init(holdsFirstStop: Bool = false) { self.holdsFirstStop = holdsFirstStop }
    var holding: Bool { held != nil }
    func release() { held?.resume(); held = nil }
    func startCapture() async throws { running = true }
    func stopCapture() async throws {
        stops += 1
        if holdsFirstStop && stops == 1 { await withCheckedContinuation { held = $0 } }
        running = false
    }
}

/// A held and resumed call keeps exactly one ScreenCaptureKit stream running, whatever stop was still in flight.
@MainActor struct SCKSourceTests {
    @MainActor private final class Streams { var made: [FakeStream] = []; var running: [FakeStream] { made.filter { $0.running } } }
    /// A source whose first stream holds its first stop when `holding`.
    private func source(_ streams: Streams, holding: Bool = false) -> SCKSource {
        SCKSource(clock: CaptureClock(), sink: { _ in }) { _ in
            let stream = FakeStream(holdsFirstStop: holding && streams.made.isEmpty)
            streams.made.append(stream)
            return stream
        }
    }
    @Test func aRecoveryStopStillWaitingWhenTheCallIsHeldAndResumedLeavesTheResumedStreamTracked() async throws {
        let streams = Streams(), source = source(streams, holding: true)
        try await source.start()
        let first = try #require(streams.made.first)
        let recovery = Task { await source.stop() }
        await until { first.holding }
        await source.stop()            // the hold
        try await source.start()       // the resume
        #expect(streams.made.count == 2)
        first.release(); await recovery.value
        #expect(streams.running.count == 1, "the resumed stream")
        await source.stop()
        #expect(streams.running.isEmpty, "the stop reached the resumed stream")
    }
    @Test func aStartWhileAStreamRunsReplacesIt() async throws {
        let streams = Streams(), source = source(streams)
        try await source.start()
        try await source.start()
        #expect(streams.made.count == 2); #expect(streams.running.count == 1)
        await source.stop()
        #expect(streams.running.isEmpty)
    }
}
