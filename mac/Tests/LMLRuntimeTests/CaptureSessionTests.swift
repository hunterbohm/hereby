import AVFoundation
import CoreAudio
import Foundation
import LMLCore
import Synchronization
import Testing
@testable import hereby

@MainActor private final class ReconfiguringMic: MicrophoneSource {
    var isOpen = false
    var attempts = 0
    var stops = 0
    var failures: Int
    private var count = 0
    var delivered: Int { if isOpen { count += 1 }; return count }
    init(failures: Int = 1) { self.failures = failures }
    func start(on device: AudioDeviceID, restart: Bool) throws {
        attempts += 1; isOpen = true
        if failures > 0 {
            failures -= 1
            throw NSError(domain: "hereby.test.configuration-pending", code: 254)
        }
    }
    func stop() { stops += 1; isOpen = false }
    func dispose() { stop() }
}

@MainActor private final class DeviceMic: MicrophoneSource {
    var isOpen = false
    var device: AudioDeviceID?
    var broken: Set<AudioDeviceID>
    var stalled: Set<AudioDeviceID> = []
    var attempts: [AudioDeviceID] = []
    private var count = 0
    var delivered: Int { if isOpen, let device, !stalled.contains(device) { count += 1 }; return count }
    init(broken: Set<AudioDeviceID>) { self.broken = broken }
    func start(on device: AudioDeviceID, restart: Bool) throws {
        if self.device == device && isOpen && !restart { return }
        attempts.append(device)
        if broken.contains(device) { isOpen = false; self.device = nil; throw NSError(domain: "hereby.mic.format_pending", code: 2) }
        isOpen = true; self.device = device
    }
    func stop() { isOpen = false; device = nil }
    func dispose() { stop() }
}

private struct QuietTranscriber: Transcriber {
    func run(_ chunks: AsyncStream<CaptureEvent>) async throws { for await _ in chunks {} }
}
private struct BrokenTranscriber: Transcriber {
    func run(_ chunks: AsyncStream<CaptureEvent>) async throws { throw NSError(domain: "hereby.test.asr", code: 1) }
}
/// Finishes a run where the speech analyzer does (at a run end, at audio from a new run, or when its input ends),
/// and fails doing so, `after` a while: a held call's analyzer that broke during the hold.
private struct FailsFinishingARunTranscriber: Transcriber {
    var after: Duration = .zero
    func run(_ events: AsyncStream<CaptureEvent>) async throws {
        var run: UUID?
        func finish() async throws {
            guard run != nil else { return }
            try await Task.sleep(for: after)
            throw NSError(domain: "hereby.test.asr", code: 2)
        }
        for await event in events {
            switch event {
            case .chunk(let chunk): if run != nil && run != chunk.runID { try await finish() }; run = chunk.runID
            case .endRun: try await finish()
            case .context: break
            }
        }
        try await finish()
    }
}
/// The audio runs each analyzer heard, one list per analyzer, in the order the analyzers started.
private final class Hearing: Sendable {
    let runs = Mutex<[[UUID]]>([])
}
private struct HearingTranscriber: Transcriber {
    let hearing: Hearing
    func run(_ events: AsyncStream<CaptureEvent>) async throws {
        let index = hearing.runs.withLock { $0.append([]); return $0.count - 1 }
        for await event in events {
            if case .chunk(let chunk) = event, let id = chunk.runID { hearing.runs.withLock { if !$0[index].contains(id) { $0[index].append(id) } } }
        }
    }
}
/// The samples each analyzer was given, one list per analyzer, in the order the analyzers started.
private final class SampleTranscriber: Transcriber {
    let heard = Mutex<[[Float]]>([])
    func run(_ events: AsyncStream<CaptureEvent>) async throws {
        let index = heard.withLock { $0.append([]); return $0.count - 1 }
        for await event in events { if case .chunk(let chunk) = event { heard.withLock { $0[index] += chunk.samples } } }
    }
}
/// Holds back whatever waits on it until the test opens it. A wait that is cancelled throws, as an analyzer does.
private final class Gate: Sendable {
    private let opened = Mutex(false)
    func open() { opened.withLock { $0 = true } }
    func wait() async throws { while !opened.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(2)) } }
}
/// Hears the call and, once its input ends, finishes only when `release` opens: a held part still finishing.
private struct SlowToFinishTranscriber: Transcriber {
    let release: Gate
    var fails = false
    func run(_ events: AsyncStream<CaptureEvent>) async throws {
        for await _ in events {}
        try await release.wait()
        if fails { throw NSError(domain: "hereby.test.asr", code: 2) }
    }
}
/// The call's first analyzers hear it through; any started after them fail at once.
private final class BreaksAfterTheHoldTranscriber: Transcriber {
    private let started = Mutex(0)
    func run(_ events: AsyncStream<CaptureEvent>) async throws {
        if started.withLock({ $0 += 1; return $0 }) > Channel.channels(for: .call).count { throw NSError(domain: "hereby.test.asr", code: 3) }
        for await _ in events {}
    }
}
/// System audio that sends one chunk of a new run each time it starts, as the tap and ScreenCaptureKit do.
@MainActor private final class FakeSystemAudio: SystemAudioSource {
    var sink: (@Sendable (AudioChunk) -> Void)?
    var onRebuild: ((SystemAudioRebuild) -> Void)?
    /// The level of the chunk each start sends: 0 for a tap that comes back as broken as it went.
    var level: Float = 0.1
    var runs: [UUID] = []
    /// Started and not stopped since.
    private(set) var running = false
    private(set) var startAttempts = 0
    private(set) var stops = 0
    /// While set and shut, a start or stop waits for it: one that takes a while, as ScreenCaptureKit's do.
    var starting: Gate?, stopping: Gate?
    var failsToStart = false
    func start() async throws {
        startAttempts += 1
        try await starting?.wait()
        if failsToStart { throw NSError(domain: "hereby.test.system-audio", code: 1) }
        let run = UUID(); runs.append(run); running = true
        sink?(AudioChunk(samples: [Float](repeating: level, count: 1600), sampleRate: 16_000, at: Date(), runID: run))
    }
    func stop() async {
        stops += 1
        try? await stopping?.wait()
        running = false
    }
}
/// The Mac's audio as these calls read it: the default mic is device 7, which `forceMic` opens.
private struct FakeMonitor: AudioStateReader {
    func read() async -> AudioState { AudioState(snapshot: ProcessSnapshot(procs: [], ts: Date()), defaultInput: 7) }
}
@MainActor private func call(_ audio: FakeSystemAudio, mic: ReconfiguringMic = ReconfiguringMic(failures: 0), transcriber: any Transcriber,
                             writer: SessionWriter = SessionWriter(sid: "20261013-190012-a3f1", startedAt: .distantPast, directory: nil, test: true, kind: .call),
                             recording: URL? = nil) -> CaptureSession {
    CaptureSession(writer: writer, startedAt: .distantPast, options: RunOptions(forceMic: true), monitor: FakeMonitor(), clients: MeetingClients(),
                   backend: .tap, audio: recording, microphone: { _ in mic }, transcriber: transcriber, systemAudio: { sink in audio.sink = sink; return audio })
}
/// Waits up to a second for `condition`.
@MainActor private func until(_ condition: () -> Bool) async {
    for _ in 0..<100 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
}

private let epoch = Date(timeIntervalSince1970: 1_800_000_000)
private func state(_ seconds: TimeInterval) -> AudioState {
    AudioState(snapshot: ProcessSnapshot(procs: [], ts: epoch.addingTimeInterval(seconds)), defaultInput: 7)
}

private func state(_ seconds: TimeInterval, builtIn: AudioDeviceID) -> AudioState {
    AudioState(snapshot: ProcessSnapshot(procs: [], ts: epoch.addingTimeInterval(seconds)), defaultInput: 7, builtInInput: builtIn)
}

@MainActor struct CaptureSessionTests {
    private func session(mic: any MicrophoneSource, transcriber: any Transcriber, kind: CaptureKind = .inPerson) -> CaptureSession {
        let writer = SessionWriter(sid: "20261013-190012-a3f1", startedAt: .distantPast, directory: nil, test: true, kind: kind)
        return CaptureSession(writer: writer, startedAt: .distantPast, options: RunOptions(), monitor: ProcessMonitor(),
                              clients: MeetingClients(), backend: .tap, audio: nil, microphone: { _ in mic }, transcriber: transcriber)
    }
    /// Whether the capture reports a failed analyzer within a second.
    private func fails(_ capture: CaptureSession) async -> Bool {
        for _ in 0..<100 where !capture.failure { try? await Task.sleep(for: .milliseconds(10)) }
        return capture.failure
    }
    @Test func micReconfigurationFailureBacksOffThenRestartsInTheSameSession() async throws {
        let mic = ReconfiguringMic(failures: 2)
        let capture = session(mic: mic, transcriber: QuietTranscriber())
        try await capture.tick(state(0), schedule: nil)
        #expect(mic.attempts == 1); #expect(mic.stops == 2); #expect(!mic.isOpen)
        #expect(!capture.failure)
        #expect(await capture.writer.metadata().state == .active)
        capture.refreshMic(state(0.5), restart: true)
        try await capture.tick(state(0.9), schedule: nil)
        #expect(mic.attempts == 1)
        try await capture.tick(state(1), schedule: nil)
        #expect(mic.attempts == 2); #expect(!mic.isOpen)
        try await capture.tick(state(2.9), schedule: nil)
        #expect(mic.attempts == 2)
        try await capture.tick(state(3), schedule: nil)
        #expect(mic.attempts == 3); #expect(mic.isOpen)
        #expect(capture.micRetry == MicRetry())
        #expect(!capture.failure)
        #expect(capture.writer.sid == "20261013-190012-a3f1")
        #expect(await capture.writer.metadata().state == .active)
        try await capture.stop()
    }
    @Test func micThatNeverRestartsKeepsTheCallAndRetriesEveryFifteenSeconds() async throws {
        let mic = ReconfiguringMic(failures: .max)
        let capture = session(mic: mic, transcriber: QuietTranscriber())
        var now: TimeInterval = 0
        for delay in MicRetry.delays {
            try await capture.tick(state(now), schedule: nil)
            now += delay
        }
        let afterBackoff = mic.attempts
        for _ in 0..<240 {
            try await capture.tick(state(now), schedule: nil)
            now += 15
        }
        #expect(!capture.failure)
        #expect(mic.attempts == afterBackoff + 240)
        #expect(await capture.writer.metadata().state == .active)
        mic.failures = 0
        try await capture.tick(state(now), schedule: nil)
        #expect(mic.isOpen)
        await capture.stopSources()
    }
    @Test func aMicThatWillNotStartFallsBackToTheBuiltInMicWithinSeconds() async throws {
        let mic = DeviceMic(broken: [7])
        let capture = session(mic: mic, transcriber: QuietTranscriber())
        try await capture.tick(state(0, builtIn: 9), schedule: nil)
        try await capture.tick(state(1, builtIn: 9), schedule: nil)
        #expect(mic.attempts == [7, 7, 9])
        #expect(mic.isOpen && mic.device == 9)
        for second in stride(from: 2.0, through: 3600, by: 1) { try await capture.tick(state(second, builtIn: 9), schedule: nil) }
        #expect(mic.attempts == [7, 7, 9])
        #expect(mic.device == 9)
        #expect(!capture.failure)
        await capture.stopSources()
    }
    @Test func aNewlyChosenMicGetsItsOwnTwoAttemptsBeforeTheFallback() async throws {
        let mic = DeviceMic(broken: [7, 8])
        let capture = session(mic: mic, transcriber: QuietTranscriber())
        try await capture.tick(state(0, builtIn: 9), schedule: nil)
        let other = AudioState(snapshot: ProcessSnapshot(procs: [], ts: epoch.addingTimeInterval(0.5)), defaultInput: 8, builtInInput: 9)
        try await capture.tick(other, schedule: nil)
        #expect(mic.attempts == [7, 8])
        #expect(!mic.isOpen)
        let later = AudioState(snapshot: ProcessSnapshot(procs: [], ts: epoch.addingTimeInterval(1.5)), defaultInput: 8, builtInInput: 9)
        try await capture.tick(later, schedule: nil)
        #expect(mic.attempts == [7, 8, 8, 9])
        #expect(mic.device == 9)
        await capture.stopSources()
    }
    @Test func aBrokenBuiltInMicKeepsRetryingWithoutEndingTheCall() async throws {
        let mic = DeviceMic(broken: [7, 9])
        let capture = session(mic: mic, transcriber: QuietTranscriber())
        for second in stride(from: 0.0, through: 600, by: 1) { try await capture.tick(state(second, builtIn: 9), schedule: nil) }
        #expect(!capture.failure)
        #expect(mic.attempts.count > 30)
        mic.broken = []
        for second in stride(from: 601.0, through: 620, by: 1) { try await capture.tick(state(second, builtIn: 9), schedule: nil) }
        #expect(mic.isOpen)
        await capture.stopSources()
    }
    @Test func aMicThatGoesQuietRestartsThenFallsBackToTheBuiltInMic() async throws {
        let mic = DeviceMic(broken: [])
        mic.stalled = [7]
        let capture = session(mic: mic, transcriber: QuietTranscriber())
        for second in stride(from: 0.0, through: 4, by: 1) { try await capture.tick(state(second, builtIn: 9), schedule: nil) }
        #expect(mic.attempts == [7])
        try await capture.tick(state(5, builtIn: 9), schedule: nil)
        #expect(mic.attempts == [7, 7])
        for second in stride(from: 6.0, through: 10, by: 1) { try await capture.tick(state(second, builtIn: 9), schedule: nil) }
        #expect(mic.attempts == [7, 7])
        try await capture.tick(state(11, builtIn: 9), schedule: nil)
        #expect(mic.attempts == [7, 7, 9])
        for second in stride(from: 12.0, through: 120, by: 1) { try await capture.tick(state(second, builtIn: 9), schedule: nil) }
        #expect(mic.attempts == [7, 7, 9]); #expect(mic.device == 9)
        #expect(!capture.micDown); #expect(!capture.failure)
        await capture.stopSources()
    }
    @Test func aMicThatStaysDownIsReportedAfterThirtySecondsAndClearsWhenAudioArrives() async throws {
        let mic = ReconfiguringMic(failures: .max)
        let capture = session(mic: mic, transcriber: QuietTranscriber())
        try await capture.tick(state(0), schedule: nil)
        try await capture.tick(state(29), schedule: nil)
        #expect(!capture.micDown)
        try await capture.tick(state(30), schedule: nil)
        #expect(capture.micDown)
        mic.failures = 0
        try await capture.tick(state(45), schedule: nil)
        try await capture.tick(state(46), schedule: nil)
        #expect(mic.isOpen); #expect(!capture.micDown)
        await capture.stopSources()
    }
    @Test func aCallWhoseMeetingAppHoldsNoMicIsNotReportedDown() async throws {
        let mic = DeviceMic(broken: [7])
        let capture = session(mic: mic, transcriber: QuietTranscriber(), kind: .call)
        try await capture.tick(state(0), schedule: nil)
        for second in stride(from: 1.0, through: 60, by: 1) {
            try await capture.tick(AudioState(snapshot: ProcessSnapshot(procs: [], ts: epoch.addingTimeInterval(second)), defaultInput: 0), schedule: nil)
        }
        #expect(!capture.micDown)
        await capture.stopSources()
    }
    @Test func anInPersonRecordingWithNoInputDeviceIsReportedDown() async throws {
        let mic = DeviceMic(broken: [])
        let capture = session(mic: mic, transcriber: QuietTranscriber())
        for second in stride(from: 0.0, through: 30, by: 1) {
            try await capture.tick(AudioState(snapshot: ProcessSnapshot(procs: [], ts: epoch.addingTimeInterval(second)), defaultInput: 0), schedule: nil)
        }
        #expect(capture.micDown)
        await capture.stopSources()
    }
    @Test func genuineTranscriberFailureStillFailsCapture() async throws {
        let mic = ReconfiguringMic(failures: 0)
        let capture = session(mic: mic, transcriber: BrokenTranscriber())
        await capture.stopSources()
        await #expect(throws: (any Error).self) { try await capture.finishAnalyzers(discard: false) }
        #expect(capture.failure)
    }
    @Test func anAnalyzerThatFailsWhileTheCallIsHeldStillLetsItFileClosed() async throws {
        let capture = session(mic: ReconfiguringMic(failures: 0), transcriber: BrokenTranscriber())
        await capture.suspend()
        try await capture.stop()
        #expect(capture.failure, "the main loop sees the failure and files the held call through end()")
    }
    /// The call's analyzer breaks during the hold. The main loop files a held call that failed, closed, so the failure
    /// must show while the call is held, not once it comes back and is listening again.
    @Test func aHeldCallsAnalyzerThatBrokeFailsWhileHeldAndTheCallDoesNotResumeIntoIt() async throws {
        let audio = FakeSystemAudio()
        let capture = call(audio, transcriber: FailsFinishingARunTranscriber())
        try await capture.start()
        await capture.suspend()
        #expect(await fails(capture), "known while held")
        await #expect(throws: (any Error).self, "the held call files closed instead") { try await capture.resume() }
        #expect(capture.suspended); #expect(audio.runs.count == 1, "system audio did not restart into the failed call")
        try await capture.stop()
    }
    /// The held part's analyzer is still finishing, and then fails, when the call comes back.
    @Test func aCallThatComesBackWhileTheHeldPartIsStillFinishingStaysHeldIfThatFails() async throws {
        let audio = FakeSystemAudio()
        let capture = call(audio, transcriber: FailsFinishingARunTranscriber(after: .milliseconds(500)))
        try await capture.start()
        await capture.suspend()
        #expect(!capture.failure, "not known yet when the call comes back")
        await #expect(throws: (any Error).self) { try await capture.resume() }
        #expect(capture.suspended); #expect(capture.failure); #expect(audio.runs.count == 1)
        try await capture.stop()
    }
    /// Stop, Pause, sleep and quit end a call that came back, and is still arming, through `stop()`.
    @Test func endingACallThatCameBackNeverFailsItForTheHeldPartsAnalyzer() async throws {
        let capture = call(FakeSystemAudio(), transcriber: FailsFinishingARunTranscriber())
        try await capture.start()
        await capture.suspend()
        try? await capture.resume()
        try await capture.stop()
    }
    @Test func aHeldCallThatComesBackResumesIntoNewAnalyzers() async throws {
        let audio = FakeSystemAudio(), hearing = Hearing()
        let capture = call(audio, transcriber: HearingTranscriber(hearing: hearing))
        try await capture.start()
        await capture.suspend()
        try await capture.resume()
        #expect(!capture.suspended); #expect(!capture.failure); #expect(audio.runs.count == 2)
        try await capture.stop()
        #expect(hearing.runs.withLock { $0.filter { !$0.isEmpty } } == audio.runs.map { [$0] }, "the held part and the call that came back each had their own")
    }
    /// A sleep stops the held call while it comes back and its held part is still finishing. Nothing may listen
    /// after that stop: a mic reopened then stays open, orange dot and all, until the app quits.
    @Test func aStopThatLandsWhileAHeldCallComesBackLeavesNothingListening() async throws {
        let audio = FakeSystemAudio(), mic = ReconfiguringMic(failures: 0), release = Gate()
        let capture = call(audio, mic: mic, transcriber: SlowToFinishTranscriber(release: release))
        try await capture.start()
        await capture.suspend()
        let resuming = Task { try await capture.resume() }
        try await Task.sleep(for: .milliseconds(20))
        audio.stopping = Gate()
        let stopping = Task { try await capture.stop() }
        await until { audio.stops == 2 }
        release.open()
        await #expect(throws: Never.self, "the stop files the call, not the resume") { try await resuming.value }
        audio.stopping?.open()
        try await stopping.value
        #expect(!mic.isOpen); #expect(mic.attempts == 1, "the mic did not reopen")
        #expect(audio.runs.count == 1, "system audio did not restart")
    }
    @Test func aStopThatLandsWhileSystemAudioRestartsStopsItOnceItHasStarted() async throws {
        let audio = FakeSystemAudio(), mic = ReconfiguringMic(failures: 0)
        let capture = call(audio, mic: mic, transcriber: QuietTranscriber())
        try await capture.start()
        await capture.suspend()
        audio.starting = Gate()
        let resuming = Task { try await capture.resume() }
        await until { audio.startAttempts == 2 }
        try await capture.stop()
        audio.starting?.open()
        await #expect(throws: Never.self) { try await resuming.value }
        #expect(!audio.running); #expect(!mic.isOpen)
    }
    /// A forget stops the sources and cancels the analyzers. The held part's, cancelled while the call comes back,
    /// did not fail: the forgotten call must not then file as closed.
    @Test func aForgetWhileAHeldCallComesBackNeitherFailsNorResumesIt() async throws {
        let audio = FakeSystemAudio(), mic = ReconfiguringMic(failures: 0)
        let capture = call(audio, mic: mic, transcriber: SlowToFinishTranscriber(release: Gate()))
        try await capture.start()
        await capture.suspend()
        let resuming = Task { try await capture.resume() }
        try await Task.sleep(for: .milliseconds(20))
        await capture.stopSources()
        try await capture.finishAnalyzers(discard: true)
        await #expect(throws: Never.self, "nothing files the forgotten call") { try await resuming.value }
        #expect(!capture.failure)
        #expect(!mic.isOpen); #expect(mic.attempts == 1); #expect(audio.runs.count == 1)
    }
    /// System audio will not restart, and a new analyzer fails meanwhile. The call stays held with nothing listening,
    /// so it files closed with the held part's transcript and speaker audio.
    @Test func aHeldCallWhoseSystemAudioWillNotRestartStaysHeldWithNothingListening() async throws {
        let audio = FakeSystemAudio(), mic = ReconfiguringMic(failures: 0)
        let capture = call(audio, mic: mic, transcriber: BreaksAfterTheHoldTranscriber())
        try await capture.start()
        await capture.suspend()
        audio.failsToStart = true
        await #expect(throws: (any Error).self) { try await capture.resume() }
        #expect(capture.suspended); #expect(!mic.isOpen); #expect(mic.attempts == 1, "the mic never opened")
        try await capture.stop()
    }
}

/// A call in a browser that plays the other side, with the user's mic open on device 7.
private func onCall(_ seconds: TimeInterval) -> AudioState {
    AudioState(snapshot: ProcessSnapshot(procs: [ProcessRow(bundle: "com.google.Chrome", input: true, output: true, pid: 4242, inputDevices: [7])],
                                         ts: epoch.addingTimeInterval(seconds)), defaultInput: 7)
}
private func chunk(_ level: Float) -> AudioChunk { AudioChunk(samples: [Float](repeating: level, count: 1600), sampleRate: 16_000, at: Date()) }

/// The other side of the call keeps reaching the transcript after the audio route changes or system audio goes silent.
@MainActor struct SystemAudioRecoveryTests {
    private final class Voice: @unchecked Sendable { var sink: (@Sendable (AudioChunk) -> Void)? }
    private func call(_ audio: FakeSystemAudio, voice: Voice = Voice()) -> CaptureSession {
        let writer = SessionWriter(sid: "20261013-190012-a3f1", startedAt: .distantPast, directory: nil, test: true, kind: .call)
        return CaptureSession(writer: writer, startedAt: .distantPast, options: RunOptions(forceMic: true), monitor: FakeMonitor(), clients: MeetingClients(),
                              backend: .tap, audio: nil, microphone: { sink in voice.sink = sink; return ReconfiguringMic(failures: 0) },
                              transcriber: QuietTranscriber(), systemAudio: { sink in audio.sink = sink; return audio })
    }
    @Test func aRouteChangeRebuildsSystemAudioAndOneSoonAfterWaitsItsTurn() async throws {
        let audio = FakeSystemAudio()
        let capture = call(audio)
        try await capture.start()
        audio.onRebuild?(.sampleRate)
        try await capture.tick(onCall(0), schedule: nil)
        #expect(audio.runs.count == 2); #expect(audio.running)
        audio.onRebuild?(.outputDevice)
        try await capture.tick(onCall(1), schedule: nil)
        try await capture.tick(onCall(2), schedule: nil)
        #expect(audio.runs.count == 2, "three seconds apart at most")
        try await capture.tick(onCall(3), schedule: nil)
        #expect(audio.runs.count == 3, "held back, not dropped")
        for second in stride(from: 4.0, through: 30, by: 1) { try await capture.tick(onCall(second), schedule: nil) }
        #expect(audio.runs.count == 3, "nothing else changed")
        try await capture.stop()
    }
    @Test func systemAudioThatGoesSilentUnderTheUsersVoiceIsRebuiltOnceAndWarnsIfThatFails() async throws {
        let audio = FakeSystemAudio(), voice = Voice()
        let capture = call(audio, voice: voice)
        try await capture.start()
        try await capture.tick(onCall(0), schedule: nil)
        audio.level = 0
        for second in stride(from: 1.0, through: 3, by: 1) {
            audio.sink?(chunk(0)); voice.sink?(chunk(0.2))
            try await capture.tick(onCall(second), schedule: nil)
        }
        #expect(audio.runs.count == 1)
        audio.sink?(chunk(0)); voice.sink?(chunk(0.2))
        try await capture.tick(onCall(4), schedule: nil)
        #expect(audio.runs.count == 2, "three seconds of zeros while the user spoke")
        for second in stride(from: 5.0, through: 60, by: 1) {
            audio.sink?(chunk(0)); voice.sink?(chunk(0.2))
            try await capture.tick(onCall(second), schedule: nil)
            #expect(!capture.systemAudioSilent)
        }
        #expect(audio.runs.count == 2, "once: a rebuild that brought nothing back waits for the call to be heard")
        audio.sink?(chunk(0)); voice.sink?(chunk(0.2))
        try await capture.tick(onCall(61), schedule: nil)
        #expect(capture.systemAudioSilent, "a minute of silence the user talked into")
        audio.sink?(chunk(0.1))
        try await capture.tick(onCall(62), schedule: nil)
        #expect(!capture.systemAudioSilent)
        try await capture.stop()
    }
    @Test func aQuietWaitingRoomIsNeitherRebuiltNorWarnedAbout() async throws {
        let audio = FakeSystemAudio(), voice = Voice()
        let capture = call(audio, voice: voice)
        try await capture.start()
        for second in stride(from: 0.0, through: 300, by: 1) {
            audio.sink?(chunk(0)); voice.sink?(chunk(0.004))
            try await capture.tick(onCall(second), schedule: nil)
        }
        #expect(audio.runs.count == 1); #expect(!capture.systemAudioSilent)
        try await capture.stop()
    }
    @Test func aRebuildThatFailsKeepsTheCallAndTriesAgain() async throws {
        let audio = FakeSystemAudio()
        let capture = call(audio)
        try await capture.start()
        audio.failsToStart = true
        audio.onRebuild?(.ioStopped)
        try await capture.tick(onCall(0), schedule: nil)
        #expect(audio.startAttempts == 2); #expect(!audio.running); #expect(!capture.failure)
        audio.failsToStart = false
        try await capture.tick(onCall(1), schedule: nil)
        #expect(audio.startAttempts == 2)
        try await capture.tick(onCall(3), schedule: nil)
        #expect(audio.runs.count == 2); #expect(audio.running)
        try await capture.stop()
    }
    @Test func aHeldCallIgnoresRouteChangesAndResumesOnAFreshTap() async throws {
        let audio = FakeSystemAudio()
        let capture = call(audio)
        try await capture.start()
        await capture.suspend()
        audio.onRebuild?(.outputDevice)
        try await capture.resume()
        try await capture.tick(onCall(0), schedule: nil)
        #expect(audio.runs.count == 2, "the resume built it; no second rebuild")
        try await capture.stop()
    }
}

@MainActor struct HeldCallFilingTests {
    /// The Mac sleeps while a held call comes back, and the held part's analyzer then fails. The sleep files the call;
    /// the failed resume must not file it a second time, with a second speaker labeling of the same audio.
    @Test func aSleepThatFilesAHeldCallAsItComesBackFilesItOnce() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lml-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = SessionPaths(root: root, test: true)
        let labels = Mutex(0)
        let listener = Listener(paths: paths, options: RunOptions(test: true, noSync: true, noControl: true),
                                configURL: root.appendingPathComponent("config.json"), settings: Settings(),
                                labelSpeakers: { _, _, expected in labels.withLock { $0 += 1 }; return SpeakerTurns(expected: expected, turns: []) })
        let sid = "20261013-190012-a3f1", release = Gate()
        let writer = SessionWriter(sid: sid, startedAt: epoch, directory: paths.session(sid), test: true, kind: .call)
        try await writer.activate(at: epoch)
        let capture = call(FakeSystemAudio(), transcriber: SlowToFinishTranscriber(release: release, fails: true), writer: writer,
                           recording: paths.audio.appendingPathComponent(sid + ".wav"))
        listener.capture = capture
        try await capture.start()
        try await listener.holdCall(at: epoch.addingTimeInterval(60))
        let resuming = Task { try await listener.resumeHeld(capture, at: epoch.addingTimeInterval(90)) }
        try await Task.sleep(for: .milliseconds(20))
        let sleeping = Task { try await listener.end(at: epoch.addingTimeInterval(91), discard: false) }
        try await Task.sleep(for: .milliseconds(20))
        release.open()
        _ = await resuming.result; _ = await sleeping.result
        try await Task.sleep(for: .milliseconds(100))
        await listener.finishLabeling()
        #expect(labels.withLock { $0 } == 1)
        #expect(listener.capture == nil)
        #expect(await writer.metadata().state == .closed)
    }

    /// Sleep claims the capture first and pauses inside capture.stop(); a Forget landing meanwhile deletes the
    /// session and must stop the sleep path from launching speaker labeling or closing the forgotten session.
    @Test func aForgetDuringASleepStopPreventsSpeakerLabelingAndClosesNothing() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lml-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = SessionPaths(root: root, test: true)
        let labels = Mutex(0)
        let listener = Listener(paths: paths, options: RunOptions(test: true, noSync: true, noControl: true),
                                configURL: root.appendingPathComponent("config.json"), settings: Settings(),
                                labelSpeakers: { _, _, expected in labels.withLock { $0 += 1 }; return SpeakerTurns(expected: expected, turns: []) })
        let sid = "20261013-190012-b4c2", audio = FakeSystemAudio()
        let writer = SessionWriter(sid: sid, startedAt: epoch, directory: paths.session(sid), test: true, kind: .call)
        try await writer.activate(at: epoch)
        let capture = call(audio, transcriber: QuietTranscriber(), writer: writer,
                           recording: paths.audio.appendingPathComponent(sid + ".wav"))
        listener.capture = capture
        try await capture.start()
        audio.stopping = Gate()
        let sleeping = Task { try await listener.end(at: epoch.addingTimeInterval(60), discard: false) }
        await until { audio.stops == 1 }
        try await listener.forgetSession(sid, reply: {})
        audio.stopping?.open()
        _ = await sleeping.result
        await listener.finishLabeling()
        #expect(labels.withLock { $0 } == 0)
        #expect(await writer.metadata().state != .closed)
        #expect(!FileManager.default.fileExists(atPath: paths.session(sid).path))
    }

    /// The whole point: the notes start while the call may still come back, and one that does stays one meeting.
    @Test func aHeldCallIsFiledAtOnceAndFiledAgainIfItComesBack() async throws {
        let labels = Mutex<[Double]>([])
        let held = try await heldCall { url in
            let audio = try AVAudioFile(forReading: url)
            labels.withLock { $0.append(Double(audio.length) / audio.processingFormat.sampleRate) }
        }
        defer { try? FileManager.default.removeItem(at: held.root) }
        let capture = try #require(held.listener.capture), sid = held.writer.sid
        await held.listener.finishLabeling()
        #expect(await held.writer.metadata().state == .closed)
        #expect(await held.writer.metadata().ended_at == epoch.addingTimeInterval(60))
        #expect(FileManager.default.fileExists(atPath: held.speakers.path))
        #expect(held.listener.capture === capture, "still held")
        try await held.listener.resumeHeld(capture, at: epoch.addingTimeInterval(90))
        var meta = await held.writer.metadata()
        #expect(meta.state == .active); #expect(meta.ended_at == nil); #expect(meta.resumed == 1); #expect(!capture.suspended)
        try await held.listener.holdCall(at: epoch.addingTimeInterval(200))
        try await held.listener.end(at: epoch.addingTimeInterval(700), discard: false)
        await held.listener.finishLabeling()
        meta = await held.writer.metadata()
        #expect(meta.state == .closed); #expect(meta.ended_at == epoch.addingTimeInterval(200))
        let heard = labels.withLock { $0 }
        #expect(heard.count == 2, "labeled once per end, not again as the wait runs out")
        #expect(heard[1] > heard[0], "the second labeling hears both parts")
        #expect(!FileManager.default.fileExists(atPath: held.root.appendingPathComponent("audio/\(sid).wav").path) && held.listener.capture == nil)
    }
    /// It comes back while its speakers are still being labeled: that filing must not close it under the live call.
    @Test func aCallThatComesBackMidFilingStaysOpen() async throws {
        let labeled = Gate(), stubborn = Mutex(0)
        let held = try await heldCall { _ in
            // Does not stop when cancelled, as a model mid-run does not.
            while (try? await labeled.wait()) == nil { await Task.yield() }
            stubborn.withLock { $0 += 1 }
        }
        defer { try? FileManager.default.removeItem(at: held.root) }
        try await Task.sleep(for: .milliseconds(30))
        let capture = try #require(held.listener.capture)
        try await held.listener.resumeHeld(capture, at: epoch.addingTimeInterval(70))
        labeled.open()
        for _ in 0..<100 where stubborn.withLock({ $0 }) == 0 { try await Task.sleep(for: .milliseconds(5)) }
        try await Task.sleep(for: .milliseconds(30))
        #expect(stubborn.withLock { $0 } == 1)
        #expect(await held.writer.metadata().state == .active)
        #expect(!FileManager.default.fileExists(atPath: held.speakers.path))
        try await held.listener.end(at: epoch.addingTimeInterval(120), discard: false)
        await held.listener.finishLabeling()
        #expect(await held.writer.metadata().state == .closed)
        #expect(FileManager.default.fileExists(atPath: held.speakers.path))
    }
    /// The Mac may sleep once this returns, and the mini files only a closed session.
    @Test func aSleepLabelsAndClosesAHeldCallFirst() async throws {
        let held = try await heldCall { _ in try await Task.sleep(for: .milliseconds(100)) }
        defer { try? FileManager.default.removeItem(at: held.root) }
        await held.listener.prepareForSleep()
        #expect(await held.writer.metadata().state == .closed)
        #expect(FileManager.default.fileExists(atPath: held.speakers.path))
    }
    @Test func labelingTooLongForTheSleepGoesOnAndKeepsItsSpeakers() async throws {
        let labeled = Gate()
        let held = try await heldCall { _ in try await labeled.wait() }
        defer { try? FileManager.default.removeItem(at: held.root) }
        await held.listener.prepareForSleep(labelingWithin: 0.05)
        #expect(await held.writer.metadata().state == .active)
        labeled.open()
        await held.listener.finishLabeling()
        #expect(await held.writer.metadata().state == .closed)
        #expect(FileManager.default.fileExists(atPath: held.speakers.path))
    }
    /// A held call on a Mac with a mini, whose speakers are labeled once `labeling` returns.
    private func heldCall(labeling: @escaping @Sendable (URL) async throws -> Void) async throws -> (root: URL, listener: Listener, writer: SessionWriter, speakers: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lml-test-\(UUID().uuidString)")
        let paths = SessionPaths(root: root, test: true), sid = "20261013-190012-c5d3"
        var settings = Settings()
        settings.sshHost = "mini.test"
        let listener = Listener(paths: paths, options: RunOptions(test: true, noSync: true, noControl: true),
                                configURL: root.appendingPathComponent("config.json"), settings: settings,
                                labelSpeakers: { url, _, expected in try await labeling(url); return SpeakerTurns(expected: expected, turns: []) })
        let writer = SessionWriter(sid: sid, startedAt: epoch, directory: paths.session(sid), test: true, kind: .call)
        try await writer.activate(at: epoch)
        let capture = call(FakeSystemAudio(), transcriber: QuietTranscriber(), writer: writer,
                           recording: paths.audio.appendingPathComponent(sid + ".wav"))
        listener.capture = capture
        try await capture.start()
        try await listener.holdCall(at: epoch.addingTimeInterval(60))
        return (root, listener, writer, paths.session(sid).appendingPathComponent("speakers.json"))
    }
}

@MainActor struct ChunkBatchTests {
    private static let rate = 48_000.0, size = 512
    /// Device callback `n` of a run: 512 samples, each its own number, where the device's clock puts them.
    private func piece(_ n: Int, run: UUID, late: TimeInterval = 0, rate: Double = rate) -> AudioChunk {
        AudioChunk(samples: (0..<Self.size).map { Float(n * Self.size + $0) }, sampleRate: rate,
                   at: epoch.addingTimeInterval(Double(n * Self.size) / Self.rate + late), runID: run)
    }
    private func batched(_ pieces: [AudioChunk], flush: Bool = true) -> [AudioChunk] {
        let sent = Mutex<[AudioChunk]>([])
        let batch = ChunkBatch { chunk in sent.withLock { $0.append(chunk) } }
        for piece in pieces { batch.add(piece) }
        if flush { batch.flush(); batch.flush() }
        return sent.withLock { $0 }
    }
    @Test func aSecondOfCallbacksArrivesWholeInTenthsOfASecond() {
        let run = UUID(), pieces = (0..<94).map { piece($0, run: run) }
        let sent = batched(pieces)
        #expect(sent.count == 10)
        #expect(sent.flatMap(\.samples) == pieces.flatMap(\.samples))
        for chunk in sent { #expect(abs(chunk.at.timeIntervalSince(epoch) - Double(chunk.samples[0]) / Self.rate) < 0.001) }
        #expect(batched(pieces, flush: false).count == 9)
    }
    @Test func aNewRunAGapOrANewRateStartsItsOwnChunk() {
        let run = UUID()
        let pieces = [piece(0, run: run), piece(1, run: run), piece(2, run: UUID()), piece(3, run: run), piece(4, run: run, late: 0.03), piece(5, run: run, late: 0.03, rate: 16_000)]
        let sent = batched(pieces)
        #expect(sent.map(\.samples.count) == [2, 1, 1, 1, 1].map { $0 * Self.size })
        #expect(sent.map(\.at) == [0, 2, 3, 4, 5].map { pieces[$0].at })
        #expect(sent.flatMap(\.samples) == pieces.flatMap(\.samples))
    }
    @Test func aFullChunkGoesStraightOn() {
        let whole = AudioChunk(samples: [Float](repeating: 0.1, count: 4800), sampleRate: Self.rate, at: epoch)
        #expect(batched([whole], flush: false).map(\.samples.count) == [4800])
    }
    /// The converter holds some of each chunk back, and once dropped a short last chunk whole.
    @Test(arguments: [16_000.0, 24_000, 44_100, 48_000]) func everySampleComesOutOfTheConverterOnceTheStreamEnds(rate: Double) throws {
        let input = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
        let output = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
        for last in [1, 37, 480, 1111] {
            let converter = try #require(AVAudioConverter(from: input, to: output))
            var given = 0, got = 0
            for size in [Int](repeating: Int(rate / 10), count: 23) + [last, 512, last] {
                let buffer = try #require(AVAudioPCMBuffer(pcmFormat: input, frameCapacity: AVAudioFrameCount(size)))
                buffer.frameLength = buffer.frameCapacity
                given += size; got += Int(try converter.next(buffer).frameLength)
            }
            got += Int(try converter.next(nil).frameLength)
            #expect(abs(Double(got) - Double(given) * 16_000 / rate) <= 1)
        }
    }
    /// The last few hundredths of a second before a hold and before a stop are held in a batch; both must be heard.
    @Test func aHoldAndAStopSendTheLastPartialChunk() async throws {
        let audio = FakeSystemAudio(), hears = SampleTranscriber()
        let capture = call(audio, transcriber: hears)
        try await capture.start()
        for n in 0..<13 { audio.sink?(piece(n, run: audio.runs[0])) }
        await capture.suspend()
        try await capture.resume()
        for n in 0..<3 { audio.sink?(piece(n, run: audio.runs[1])) }
        try await capture.stop()
        let sizes = hears.heard.withLock { $0.map(\.count) }.filter { $0 > 0 }
        #expect(sizes == [1600 + 13 * Self.size, 1600 + 3 * Self.size])
    }
}

struct SuppressionTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    @Test func aFailedCaptureReArmsDuringTheSameMeeting() {
        let held = Suppression.until(now.addingTimeInterval(Suppression.rearmAfterFailure))
        #expect(!held.lifts(at: now.addingTimeInterval(29), meetingSignal: true))
        #expect(held.lifts(at: now.addingTimeInterval(30), meetingSignal: true))
    }
    @Test func aMeetingCountsAsOverOnlyAfterItsSignalIsGoneTwoMinutes() {
        var presence = MeetingPresence()
        let seen = [(true, 0.0), (false, 1), (false, 120), (true, 121), (false, 122), (false, 242)].map { signal, at in
            presence.isOn(signal: signal, at: now.addingTimeInterval(at))
        }
        #expect(seen == [true, true, true, true, true, false])
    }
    @Test func aStopHoldsUntilTheMeetingEnds() {
        #expect(!Suppression.untilMeetingEnds.lifts(at: now.addingTimeInterval(86_400), meetingSignal: true))
        #expect(Suppression.untilMeetingEnds.lifts(at: now, meetingSignal: false))
    }
}

@MainActor struct AccessWatchTests {
    @Test func rereadsEverySecondWhileTheSetupWindowIsOpenEvenAfterTheFiveMinutes() {
        let now = Date(timeIntervalSince1970: 10_000)
        let expired = now.addingTimeInterval(-1)
        #expect(!Listener.watchesAccess(ready: true, until: expired, setupOpen: false, at: now), "closed and quiet: once a minute")
        #expect(!Listener.watchesAccess(ready: true, until: nil, setupOpen: false, at: now))
        #expect(Listener.watchesAccess(ready: true, until: expired, setupOpen: true, at: now), "open: still fast after the five minutes")
        #expect(Listener.watchesAccess(ready: true, until: now.addingTimeInterval(60), setupOpen: false, at: now), "just clicked Allow")
        #expect(Listener.watchesAccess(ready: false, until: nil, setupOpen: false, at: now), "a call can't be recorded")
    }
}
