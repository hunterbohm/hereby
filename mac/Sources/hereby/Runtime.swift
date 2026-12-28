import AVFoundation
import Foundation
import LMLCore
import Darwin
import os
import Synchronization

struct RunOptions {
    var test = false
    var duration: Double?
    var meFile: String?
    var themFile: String?
    var forceMic = false
    var noSync = false
    var noControl = false
    var root: URL?
    var stallAfter: Double?
}

@MainActor final class CaptureSession {
    let writer: SessionWriter
    let kind: CaptureKind
    let startedAt: Date
    private let options: RunOptions
    private let monitor: any AudioStateReader
    private let clock = CaptureClock()
    /// Each channel's analyzer input. A hold ends it, and a call that comes back gets new analyzers.
    private var streams: [Channel: AsyncStream<CaptureEvent>.Continuation] = [:]
    /// What the sources send the analyzers, in order. `nil` marks a hold: the analyzers' input ends there.
    private let energy: AsyncStream<(Channel, CaptureEvent)?>.Continuation
    private let makeTranscriber: (Channel) -> any Transcriber
    private let micMeter = PeakMeter()
    private var batches: [ChunkBatch] = []
    private var energyTask: Task<Void, Never>?
    private var source: (any SystemAudioSource)?
    private var mic: (any MicrophoneSource)?
    /// The analyzers listening now or, while the call is held, the held part's.
    private var consumers: [Task<Void, Error>] = []
    private var files: [Task<Void, Error>] = []
    /// Listening: neither held nor stopped.
    private var active: Bool { !suspended && !stopped }
    private var silence = SilenceGuard()
    private var micSilence = SilenceGuard()
    private var systemAudioWatch = SystemAudioWatchdog()
    private var rebuildLimit = RebuildLimiter()
    /// A rebuild system audio or its watchdog asked for, waiting for `rebuildLimit`.
    private var pendingRebuild: SystemAudioRebuild?
    private var meter: PeakMeter?
    private var vocabulary: [String] = []
    private let recording: ThemRecording?
    private let clients: MeetingClients
    private(set) var failure = false
    private(set) var micRetry = MicRetry()
    /// The mic that failed to start twice in a row this session; capture uses the built-in mic in its place.
    private var replacedMic: AudioDeviceID?
    /// The mic `micRetry` counts failures for; a different mic starts with a fresh count.
    private var retriedMic: AudioDeviceID?
    /// The open mic and the device it stands in for, so a mic that goes quiet can fall back like one that fails.
    private var openMic: (device: AudioDeviceID, chosen: AudioDeviceID, builtIn: AudioDeviceID?)?
    private var micDelivered = 0
    private var micQuietSince: Date?
    private var micStalls = 0
    /// When the mic stopped giving audio: a failed start or a stall. Cleared when audio arrives or no mic is wanted.
    private var micDownSince: Date?
    private(set) var micDown = false
    static let fallbackAfterFailures = 2
    static let micStallAfter: TimeInterval = 5
    static let micDownAfter: TimeInterval = 30
    var systemAudioSilent: Bool { silence.warning }
    var micSilent: Bool { micSilence.warning }
    init(writer: SessionWriter, startedAt: Date, options: RunOptions, monitor: any AudioStateReader, clients: MeetingClients, backend: Config.Backend, audio: URL?,
         microphone: ((@escaping @Sendable (AudioChunk) -> Void) -> any MicrophoneSource)? = nil, transcriber: (any Transcriber)? = nil,
         systemAudio: ((@escaping @Sendable (AudioChunk) -> Void) -> any SystemAudioSource)? = nil) {
        self.writer = writer; kind = writer.kind; self.startedAt = startedAt; self.options = options; self.monitor = monitor; self.clients = clients
        let recording = writer.kind == .call ? audio.map(ThemRecording.init) : nil
        self.recording = recording
        let (energyStream, energyContinuation) = AsyncStream.makeStream(of: (Channel, CaptureEvent)?.self)
        energy = energyContinuation
        makeTranscriber = { channel in transcriber ?? AppleTranscriber(channel: channel, writer: writer, downloadAssets: !options.noSync) }
        energyTask = Task { [weak self] in
            for await item in energyStream {
                guard case let (channel, event)? = item else { self?.streams.values.forEach { $0.finish() }; continue }
                if case .chunk(let chunk) = event {
                    await writer.addEnergy(channel: channel, samples: chunk.samples, sampleRate: chunk.sampleRate, at: chunk.at)
                    if channel == .them { await recording?.append(chunk) }
                }
                self?.streams[channel]?.yield(event)
            }
        }
        startAnalyzers()
        let voice: Channel = writer.kind == .call ? .me : .room
        if writer.kind == .call {
            let meter = PeakMeter(); self.meter = meter
            let batch = ChunkBatch { energyContinuation.yield((.them, .chunk($0))) }
            batches.append(batch)
            let themSink: @Sendable (AudioChunk) -> Void = { chunk in meter.add(chunk.samples); batch.add(chunk) }
            if options.themFile == nil {
                source = systemAudio?(themSink) ?? (backend == .tap ? TapSource(clock: clock, sink: themSink) : SCKSource(clock: clock, sink: themSink))
                source?.onRebuild = { [weak self] reason in self?.requestRebuild(reason) }
            }
            if let path = options.themFile {
                let clock = clock
                files.append(Task { [weak self] in
                    do { try await injectFile(path, clock: clock, sink: themSink) }
                    catch is CancellationError {} catch { self?.failure = true; throw error }
                })
            }
        }
        let micMeter = micMeter
        if options.meFile == nil {
            let batch = ChunkBatch { energyContinuation.yield((voice, .chunk($0))) }
            batches.append(batch)
            let voiceSink: @Sendable (AudioChunk) -> Void = { chunk in micMeter.add(chunk.samples); batch.add(chunk) }
            if let microphone { mic = microphone(voiceSink) }
            else {
                let source = MicSource(clock: clock, sink: voiceSink)
                source.onRunEnd = { batch.flush(); energyContinuation.yield((voice, .endRun)) }
                source.onConfigurationChange = { [weak self] in Task { await self?.refreshMic(restart: true) } }
                mic = source
            }
        }
        if let path = options.meFile {
            let clock = clock
            files.append(Task { [weak self] in
                do { try await injectFile(path, clock: clock) { micMeter.add($0.samples); energyContinuation.yield((voice, .chunk($0))) } }
                catch is CancellationError {} catch { self?.failure = true; throw error }
            })
        }
    }
    func start() async throws {
        await refreshMic()
        try await source?.start()
    }
    private func startAnalyzers() {
        consumers = []
        for channel in Channel.channels(for: kind) {
            let (stream, continuation) = AsyncStream.makeStream(of: CaptureEvent.self)
            if !vocabulary.isEmpty { continuation.yield(.context(vocabulary)) }
            streams[channel] = continuation
            let transcriber = makeTranscriber(channel)
            consumers.append(Task { [weak self] in
                do { try await transcriber.run(stream) }
                catch is CancellationError {} catch { self?.failure = true; throw error }
            })
        }
    }
    func refreshMic(restart: Bool = false) async {
        guard active, mic != nil else { return }
        refreshMic(await monitor.read(), restart: restart)
    }
    func refreshMic(_ state: AudioState, restart: Bool = false) {
        guard active, let mic else { return }
        let snapshot = state.snapshot, defaultInput = state.defaultInput
        let required = options.forceMic || kind == .inPerson
        let chosen = required ? (defaultInput == 0 ? nil : defaultInput) :
            MicDeviceSelector(ownPID: getpid(), clients: clients).eligible(snapshot, defaultInput: defaultInput)
        // A call whose meeting app holds no mic needs none; an in-person recording with no input device is down.
        guard let chosen else { mic.stop(); openMic = nil; micDownSince = required ? (micDownSince ?? snapshot.ts) : nil; return }
        let builtIn = state.builtInInput.flatMap { $0 == chosen ? nil : $0 }
        let device = replacedMic == chosen ? (builtIn ?? chosen) : chosen
        let now = snapshot.ts
        if retriedMic != device { micRetry = MicRetry(); retriedMic = device; micStalls = 0 }
        guard micRetry.allows(at: now) else { return }
        let reopens = restart || openMic?.device != device || !mic.isOpen
        // A new mic run must prove itself again: one that gives only zeros warns even after earlier speech. The old
        // run is stopped before the meter is drained and the new run starts, so neither run's samples cross over.
        if reopens { mic.stop(); _ = micMeter.take(); micSilence = SilenceGuard() }
        do { try mic.start(on: device, restart: restart); micRetry.succeeded(); openMic = (device, chosen, builtIn) }
        catch {
            mic.stop(); openMic = nil; micDownSince = micDownSince ?? now
            let at = micRetry.failed(at: now)
            if device == chosen, let builtIn, micRetry.failures >= Self.fallbackAfterFailures {
                replacedMic = chosen; micRetry.succeeded()
                FileHandle.standardError.write(Data("mic_fallback from=\(chosen) to=\(builtIn) error=\(error)\n".utf8))
                refreshMic(state, restart: restart)
                return
            }
            let line = "mic_start_failed attempt=\(micRetry.failures) device=\(device) retry_in=\(at.timeIntervalSince(now))s error=\(error)"
            FileHandle.standardError.write(Data((line + "\n").utf8))
        }
    }
    /// An open mic whose device stops delivering audio (IO stopped, a wedged driver) restarts after 5 s, and after
    /// two stalls in a row it falls back to the built-in mic, as a mic that will not start does.
    func checkMicFlow(_ state: AudioState) {
        let now = state.snapshot.ts
        defer { micDown = micDownSince.map { now.timeIntervalSince($0) >= Self.micDownAfter } ?? false }
        guard active, let mic, mic.isOpen, let current = openMic else { micQuietSince = nil; return }
        let delivered = mic.delivered
        if delivered != micDelivered { micDelivered = delivered; micQuietSince = nil; micStalls = 0; micDownSince = nil; return }
        let since = micQuietSince ?? now; micQuietSince = since
        guard now.timeIntervalSince(since) >= Self.micStallAfter else { return }
        micQuietSince = nil; micStalls += 1; micDownSince = micDownSince ?? since
        FileHandle.standardError.write(Data("mic_stalled device=\(current.device) stalls=\(micStalls)\n".utf8))
        if current.device == current.chosen, let builtIn = current.builtIn, micStalls >= Self.fallbackAfterFailures {
            replacedMic = current.chosen
            FileHandle.standardError.write(Data("mic_fallback from=\(current.chosen) to=\(builtIn) error=stalled\n".utf8))
        }
        refreshMic(state, restart: true)
    }
    func tick(_ state: AudioState, schedule: Schedule?) async throws {
        refreshMic(state)
        checkMicFlow(state)
        let snapshot = state.snapshot
        let (peak, count) = meter?.take() ?? (0, 0)
        let (micPeak, micCount) = micMeter.take()
        let external = snapshot.procs.filter { $0.pid != getpid() }
        let output = external.contains { clients.allowed($0.bundle) && $0.output }
        let wasSilent = silence.warning
        silence.update(peak: peak, sampleCount: count, outputRunning: output, speaking: micPeak >= SystemAudioWatchdog.voice, at: snapshot.ts)
        if silence.warning != wasSilent { FileHandle.standardError.write(Data("system_audio_silent \(silence.warning ? "on" : "off")\n".utf8)) }
        micSilence.update(peak: micPeak, sampleCount: micCount, outputRunning: mic?.isOpen == true || options.meFile != nil, at: snapshot.ts)
        await recoverSystemAudio(peak: peak, micPeak: micPeak, outputRunning: output, at: snapshot.ts)
        let terms = schedule?.vocabulary(at: snapshot.ts) ?? []
        if terms != vocabulary {
            vocabulary = terms
            for continuation in streams.values { continuation.yield(.context(terms)) }
        }
        await writer.setSchedule(schedule)
        let calKeys = schedule?.current(at: snapshot.ts).map(\.key) ?? []
        await writer.setContext(apps: clients.callApps(snapshot, ownPID: getpid(), scheduled: !calKeys.isEmpty),
            calKeys: calKeys, micOpen: mic?.isOpen == true || options.meFile != nil, silent: silence.warning)
        try await writer.publish(at: snapshot.ts)
    }
    private func requestRebuild(_ reason: SystemAudioRebuild) {
        guard active else { return }
        // What changed says more in the log than the silence it caused.
        if pendingRebuild == nil || pendingRebuild == .stalled { pendingRebuild = reason }
    }
    /// Rebuilds system audio that asked for it, or that went silent under a live call, as often as `rebuildLimit`
    /// allows. A rebuild that fails is retried the same way, and the call goes on hearing the user meanwhile.
    private func recoverSystemAudio(peak: Float, micPeak: Float, outputRunning: Bool, at now: Date) async {
        guard let source else { return }
        if systemAudioWatch.update(peak: peak, micPeak: micPeak, outputRunning: outputRunning, at: now) { requestRebuild(.stalled) }
        guard active, let reason = pendingRebuild, rebuildLimit.allows(at: now) else { return }
        pendingRebuild = nil; rebuildLimit.record(at: now)
        FileHandle.standardError.write(Data("system_audio_rebuild reason=\(reason.rawValue) recent=\(rebuildLimit.recent.count)\n".utf8))
        await source.stop()
        guard active else { return }
        do { try await source.start() } catch {
            requestRebuild(reason)
            FileHandle.standardError.write(Data("system_audio_rebuild_failed reason=\(reason.rawValue) error=\(error)\n".utf8))
            return
        }
        // A hold or stop that landed while it started stopped nothing: stop what this started.
        if !active { await source.stop() }
    }
    /// True while the call is held: the mic and system audio are stopped, the analyzers finish what was heard, and
    /// the call's audio file stays open in case the same call comes back.
    private(set) var suspended = false
    /// Set, for good, by whatever files, fails or forgets the session, before its first await: nothing listens again,
    /// and nothing else files it. A sleep or forget can land while the main loop resumes or files a held call.
    private(set) var stopped = false
    /// Stops the session for good, and says whether this caller is the first to, and so the one that files it.
    func claimStop() -> Bool {
        defer { stopped = true }
        return !stopped
    }
    func suspend() async {
        guard !suspended, !stopped else { return }
        suspended = true
        mic?.stop(); openMic = nil; micQuietSince = nil; micDownSince = nil; micDown = false; micSilence = SilenceGuard(); silence = SilenceGuard()
        systemAudioWatch = SystemAudioWatchdog(); pendingRebuild = nil
        await source?.stop()
        // Finished now, an analyzer that fails on the held part does so while the call is held, and the call files
        // closed. Left open, it failed once the call came back, which filed the whole call as failed.
        endInput()
    }
    /// Ends the analyzers' input once the sources have stopped, after every sample they gave.
    private func endInput() {
        for batch in batches { batch.flush() }
        energy.yield(nil)
    }
    /// Listens again after a hold, into new analyzers once the held part's have finished. Throws if one of those
    /// failed or system audio will not start, leaving the call held with nothing listening; the caller then files it.
    /// Returns without listening if the session stopped meanwhile: what stopped it files it. A mic that will not open
    /// is retried and reported as during any call.
    func resume() async throws {
        guard suspended, !stopped else { return }
        for consumer in consumers { _ = await consumer.result }
        guard !stopped else { return }
        if failure { throw NSError(domain: "hereby.asr.failed", code: 1) }
        startAnalyzers()
        // System audio first: the call goes live, and the mic opens, only once it is back.
        let source = self.source
        do { try await source?.start() } catch {
            await source?.stop(); endInput()
            throw error
        }
        guard !stopped else { await source?.stop(); endInput(); return }
        suspended = false
        await refreshMic()
    }
    func stopSources() async {
        stopped = true
        mic?.dispose(); mic = nil
        let source = self.source; self.source = nil
        await source?.stop()
        for file in files { file.cancel() }
        for file in files { _ = await file.result }
    }
    func finishAnalyzers(discard: Bool) async throws {
        if discard { for consumer in consumers { consumer.cancel() } }
        for batch in batches { batch.flush() }
        energy.finish(); await energyTask?.value
        for continuation in streams.values { continuation.finish() }
        var failed = false
        for consumer in consumers { if case .failure = await consumer.result, !discard { failed = true } }
        // A held call's analyzers failed finishing the held part, after the call stopped: it keeps its transcript.
        if failed && !suspended { throw NSError(domain: "hereby.asr.failed", code: 1) }
    }
    func stop(discard: Bool = false) async throws {
        await stopSources()
        try await finishAnalyzers(discard: discard)
    }
    /// The finished call audio and its first sample's time, for labeling speakers.
    func themAudio() async -> (url: URL, start: Date)? {
        guard let recording, let start = await recording.finish() else { return nil }
        return (recording.url, start)
    }
    /// The held call's audio so far, once its analyzers have written the last of its transcript.
    func heldAudio() async -> (url: URL, start: Date)? {
        for consumer in consumers { _ = await consumer.result }
        guard let recording, let start = await recording.save() else { return nil }
        return (recording.url, start)
    }
    func deleteAudio() async { await recording?.delete() }
}

/// Joins a device's callbacks, about 94 a second, into chunks of `duration` before they leave the audio IO thread.
/// Every chunk wakes the main actor, the writer, the recording and the analyzer in turn, so one per callback cost a
/// call three times the CPU. Every sample goes on, in order: a new run, a rate change or a gap sends what is held
/// first, and `flush` sends the rest once the source has stopped.
final class ChunkBatch: Sendable {
    static let duration = 0.1
    /// How far a chunk's time may sit from the end of the one before it and still join it.
    static let tolerance = 0.02
    private let held = OSAllocatedUnfairLock<AudioChunk?>(initialState: nil)
    private let sink: @Sendable (AudioChunk) -> Void
    init(sink: @escaping @Sendable (AudioChunk) -> Void) { self.sink = sink }
    func add(_ chunk: AudioChunk) {
        held.withLock { held in
            if var batch = held.take() {
                if batch.runID == chunk.runID, batch.sampleRate == chunk.sampleRate,
                   abs(chunk.at.timeIntervalSince(batch.at) - batch.duration) <= Self.tolerance {
                    batch.samples += chunk.samples; held = batch
                } else { sink(batch) }
            }
            let batch = held ?? chunk
            if batch.duration >= Self.duration { held = nil; sink(batch) } else { held = batch }
        }
    }
    func flush() { held.withLock { if let batch = $0.take() { sink(batch) } } }
}

/// Fed from the audio IO thread, so it holds an unfair lock for a few instructions and never blocks on a waiter.
final class PeakMeter: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (peak: Float(0), count: 0))
    func add(_ samples: [Float]) {
        let highest = samples.reduce(Float(0)) { max($0, abs($1)) }
        state.withLock { $0 = (max($0.peak, highest), $0.count + samples.count) }
    }
    func take() -> (Float, Int) {
        state.withLock { current in defer { current = (0, 0) }; return current }
    }
}

/// Why automatic capture is held off. A stop or forget holds until the meeting ends; a failed capture re-arms
/// after a short wait, so one failure costs seconds of a call instead of the rest of it.
enum Suppression: Equatable {
    static let rearmAfterFailure: TimeInterval = 30
    case off, untilMeetingEnds, until(Date)
    func lifts(at now: Date, meetingSignal: Bool) -> Bool {
        switch self {
        case .off: false
        case .untilMeetingEnds: !meetingSignal
        case .until(let at): !meetingSignal || now >= at
        }
    }
}

/// Whether the meeting is still on for a hold: its signal must stay gone 2 minutes, the wait a pause uses, so one
/// flicker (a headset reconnecting) does not end a Stop's hold and restart recording mid-call.
struct MeetingPresence {
    static let endedAfter: TimeInterval = 120
    private var lostAt: Date?
    mutating func isOn(signal: Bool, at now: Date) -> Bool {
        if signal { lostAt = nil; return true }
        let since = lostAt ?? now; lostAt = since
        return now.timeIntervalSince(since) < Self.endedAfter
    }
}

@MainActor final class Listener {
    static let endedPhase: TimeInterval = 1800
    static var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
    }
    let store = RecorderStore()
    private let paths: SessionPaths
    private let options: RunOptions
    private let configURL: URL
    private let config: Config
    private let settings: Settings
    private let monitor = ProcessMonitor()
    private let watch = LoopWatch(limit: 60)
    private let outbox: Outbox
    private let helpers: MeetingHelpers?
    private var detector: Detector
    /// The capture, or the held call while `hold` is set. A new capture, or none, ends the hold.
    var capture: CaptureSession? { didSet { if capture !== oldValue { hold = nil } } }
    /// Set from the moment a detected call's signal goes away until it comes back and records again, or files.
    private var hold: CallHold?
    private var schedule: Schedule?
    private var scheduleStamp: [Int]?
    private let mainWake = WakeSignal()
    private let syncWake = WakeSignal()
    private var pause: PauseStore
    private var control: ControlServer?
    private var manual = false
    private var suppression = Suppression.off
    private var presence = MeetingPresence()
    private var lastPurge: Date?
    private var lockFD: Int32 = -1
    private var stopping = false
    private var signalSources: [DispatchSourceSignal] = []
    private var lastEnded: (sid: String, kind: CaptureKind, at: Date)?
    private var lastForgotten: String?
    private var permissionsCheckedAt: Date?
    private var access = AccessState()
    /// Until then permissions are reread every second: the user just asked for one, and may be in System Settings.
    private var accessWatchUntil: Date?
    static let accessWatch: TimeInterval = 5 * 60
    /// The setup window is open: the panel says so, and permissions are reread every second until it closes.
    nonisolated private let setupOpen = Mutex(false)
    private var labeling: [String: (id: UUID, task: Task<Void, Never>, writer: SessionWriter)] = [:]
    private let labelSpeakers: @Sendable (URL, Date, Int?) async throws -> SpeakerTurns
    private let idleSleep = IdleSleepGuard()
    private var sleepWatcher: SleepWatcher?
    /// A call still on as the lid closes is filed now. Detecting it again before the Mac sleeps would file a second, tiny one.
    private var goingToSleep = false
    init(paths: SessionPaths, options: RunOptions, configURL: URL, settings: Settings,
         labelSpeakers: @escaping @Sendable (URL, Date, Int?) async throws -> SpeakerTurns = { try await SpeakerLabeler.label($0, start: $1, expected: $2) }) {
        self.paths = paths; self.options = options; self.configURL = configURL; self.settings = settings; self.labelSpeakers = labelSpeakers
        config = (try? Config.load(configURL)) ?? Config()
        outbox = Outbox(paths: paths, mini: settings.mini, done: settings.mini == nil ? Self.doneCommand(settings) : nil, onHandoff: Self.announce, interval: config.sync_interval_s)
        helpers = MeetingHelpers.resolve(settings, paths: paths, executable: Self.executable)
        if helpers == nil { FileHandle.standardError.write(Data("helpers_unavailable: no ssh_host, and no agent_command or no mini/ scripts beside this app, so Ask is off\n".utf8)) }
        detector = Detector(ownPID: getpid(), clients: MeetingClients(prefixes: settings.meetingApps, micPrefixes: settings.micApps))
        pause = PauseStore(root: paths.root)
    }
    var actions: ControlActions {
        ControlActions(paths: paths, helpers: helpers, screenContext: settings.screenContext,
                       access: { [weak self] permission in await self?.requestAccess(permission) },
                       setup: { [weak self] open in self?.setupOpen.withLock { $0 = open }; self?.mainWake.signal() })
    }
    private func requestAccess(_ permission: Permission) async {
        accessWatchUntil = Date().addingTimeInterval(Self.accessWatch)
        await CapturePermissions.ask(permission, backend: config.system_audio)
        permissionsCheckedAt = nil
        mainWake.signal()
    }
    private static var executable: URL { Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0]) }
    /// What a finished meeting runs when it stays on this Mac. Nil, with a note, when the setting is unreadable or no handoff script is installed.
    private static func doneCommand(_ settings: Settings) -> DoneCommand? {
        do {
            if let command = try DoneCommand.resolve(settings, executable: executable) { return command }
            FileHandle.standardError.write(Data("handoff_unavailable: no \(DoneCommand.handoffName) found beside this app, so finished meetings wait\n".utf8))
        } catch { FileHandle.standardError.write(Data("handoff_unavailable: \(error)\n".utf8)) }
        return nil
    }
    func run(whenReady: () -> Void = {}) async throws {
        try PrivateFiles.directory(paths.root); try PrivateFiles.directory(paths.sessions)
        lockFD = open(paths.root.appendingPathComponent("run.lock").path, O_CREAT | O_RDWR, 0o600)
        guard lockFD >= 0, flock(lockFD, LOCK_EX | LOCK_NB) == 0 else { throw NSError(domain: "hereby.already_running", code: 1) }
        defer {
            control?.close()
            control = nil
            sleepWatcher?.invalidate(); sleepWatcher = nil; idleSleep.hold(false)
            try? FileManager.default.removeItem(at: paths.root.appendingPathComponent("agent.pid"))
            monitor.stop()
            for source in signalSources { source.cancel() }
            if lockFD >= 0 { flock(lockFD, LOCK_UN); close(lockFD) }
        }
        _ = fcntl(lockFD, F_SETFD, FD_CLOEXEC)
        guard getpgrp() == getpid() || setpgid(0, 0) == 0 else { throw POSIXError(.EPERM) }
        try PrivateFiles.write(AgentIdentity(pid: getpid(), pgid: getpgrp()), to: paths.root.appendingPathComponent("agent.pid"))
        if !options.noControl { control = try ControlServer(root: paths.root, onReadable: { [mainWake] in mainWake.signal() }) }
        for sig in [SIGINT, SIGTERM] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in Task { @MainActor in self?.stopping = true; self?.mainWake.signal(); self?.syncWake.signal() } }
            source.resume(); signalSources.append(source)
        }
        try pause.migrateLegacy(at: Date())
        try await outbox.recover()
        try? FileManager.default.removeItem(at: paths.audio)
        monitor.observe { [weak self, mainWake] state, restart in
            mainWake.signal()
            Task { @MainActor in self?.capture?.refreshMic(state, restart: restart) }
        }
        if !options.test { sleepWatcher = SleepWatcher { [weak self] in await self?.prepareForSleep() } }
        whenReady()
        let syncTask = Task { [outbox, options, store, syncWake, weak self] in
            guard !options.noSync else { return }
            while !Task.isCancelled {
                let heartbeat = Heartbeat(at: Date(), appVersion: Self.appVersion, snapshot: store.snapshot)
                do {
                    let report = try await outbox.tick(at: Date(), heartbeat: heartbeat)
                    if let receipt = report.receipt {
                        store.update { snapshot in
                            snapshot.feedReceivedAt = receipt.at
                            if let feed = receipt.feed { snapshot.feed = feed }
                        }
                    }
                    await self?.handleForgotten(report)
                } catch { FileHandle.standardError.write(Data("outbox_failed\n".utf8)) }
                let delay = await outbox.nextDelay(at: Date(), hasHeartbeat: true)
                try? await syncWake.wait(for: delay)
            }
        }
        defer { syncTask.cancel() }
        let started = Date()
        StallGuard.start(watch, directory: options.root ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Hereby"))
        do {
            if options.test && !pause.isPaused { try await begin(at: started, forced: true, kind: .call) }
            while !stopping {
                let now = Date()
                if let duration = options.duration, now.timeIntervalSince(started) >= duration { break }
                let scheduleURL = paths.root.appendingPathComponent("schedule.json")
                let stamp = Outbox.fileStamp(scheduleURL)
                if stamp != scheduleStamp {
                    scheduleStamp = stamp
                    schedule = stamp != nil ? (try? JSON.read(Schedule.self, from: scheduleURL)) : nil
                }
                watch.enter("controls")
                try await controls()
                watch.enter("detect")
                let state = await monitor.read()
                let snapshot = state.snapshot
                let signal = detector.signal(snapshot, schedule: schedule)
                let meetingOn = presence.isOn(signal: signal, at: snapshot.ts)
                do {
                    if try pause.observe(meetingSignal: signal, at: snapshot.ts) { detector.reset(); suppression = .off }
                } catch { FileHandle.standardError.write(Data("pause_observe_failed \(error)\n".utf8)) }
                do {
                    // A held call is let go once its wait is over, or as soon as a different call starts. So is one
                    // whose analyzers failed finishing the held part, before the call can come back to it, through
                    // end() like the others: it keeps its transcript, so it is closed, not failed.
                    let calKeys = schedule?.current(at: snapshot.ts).map(\.key) ?? []
                    if let hold, let held = capture, held.suspended, held.failure || hold.expired(at: now) || (signal && !hold.continues(
                        apps: detector.clients.callApps(snapshot, ownPID: detector.ownPID, scheduled: !calKeys.isEmpty), calKeys: calKeys)) {
                        watch.enter("file_held")
                        try await end(at: now, discard: false)
                    }
                    if !options.test && !pause.isPaused && !manual && !goingToSleep {
                        if suppression.lifts(at: now, meetingSignal: meetingOn) { suppression = .off }
                        if suppression == .off {
                            let transition = detector.update(snapshot, schedule: schedule)
                            if let transition { watch.enter(String(describing: transition)) }
                            switch transition {
                            case .arm:
                                if let capture, capture.suspended { try await resumeHeld(capture, at: now) }
                                else { try await begin(at: snapshot.ts, forced: false, kind: .call) }
                            case .activate: hold = nil; try await capture?.writer.activate(at: now); syncWake.signal()
                            case .discard:
                                // A held call that came back for under 10 s is held again; its transcript stays.
                                if hold != nil { try await holdCall(at: now) } else { try await end(at: now, discard: true) }
                            case .close(let endedAt): try await holdCall(at: endedAt)
                            default: break
                            }
                        }
                    }
                    watch.enter("capture")
                    if options.test, let after = options.stallAfter, now.timeIntervalSince(started) >= after { sleep(600) }
                    if capture?.suspended != true { try await capture?.tick(state, schedule: schedule) }
                    // A held call's failure files it closed on the next pass, above.
                    if let capture, capture.failure, !capture.suspended { throw NSError(domain: "hereby.capture.failed", code: 1) }
                    if let capture, capture.kind == .inPerson, await capture.writer.silence(at: now) >= config.in_person_silence_s {
                        try await end(at: now, discard: false)
                    }
                } catch { await failCapture(at: now) }
                watch.enter("purge")
                if lastPurge == nil || now.timeIntervalSince(lastPurge!) >= 86400 {
                    // A purge that fails waits a day like one that worked, so it never ends a call or loops launchd.
                    lastPurge = now
                    let days = Retention.days(settings.retentionDays, schedule: schedule)
                    do {
                        for sid in try Retention.expired(in: paths, days: days, now: now) {
                            do { try await outbox.forget(sid, at: now, expired: true) }
                            catch { FileHandle.standardError.write(Data("purge_failed sid=\(sid) \(error)\n".utf8)) }
                        }
                    } catch { FileHandle.standardError.write(Data("purge_failed \(error)\n".utf8)) }
                }
                watch.enter("publish")
                await publish(at: now)
                watch.enter("idle")
                let watchingAccess = Self.watchesAccess(ready: access.ready, until: accessWatchUntil, setupOpen: setupOpen.withLock { $0 }, at: now)
                let endedActive = lastEnded.map { now.timeIntervalSince($0.at) < Self.endedPhase } ?? false
                let active = capture != nil || detector.state != .idle || signal || meetingOn || pause.isPaused || suppression != .off || endedActive || watchingAccess || options.test || options.duration != nil
                try await mainWake.wait(for: Self.idleDelay(active: active))
            }
            watch.enter("shutdown")
            try await end(at: Date(), discard: false)
        } catch {
            watch.enter("shutdown")
            try? await end(at: Date(), discard: detector.state != .active)
            await finishLabeling()
            throw error
        }
        await finishLabeling()
        syncTask.cancel(); await outbox.interrupt(); _ = await syncTask.result
        if !options.noSync { await outbox.flush(within: 5) }
    }
    nonisolated private static func announce(_ handoff: Handoff) {
        FileHandle.standardOutput.write(Data("handoff sid=\(handoff.sid) \(handoff.output)\n".utf8))
    }
    /// Every second while a call can't be recorded, the user just asked for a permission, or the setup window is open.
    static func watchesAccess(ready: Bool, until: Date?, setupOpen: Bool, at now: Date) -> Bool {
        !ready || setupOpen || until.map { now < $0 } == true
    }
    /// Stays at 1 s while anything is active; relaxes to 15 s when truly idle (woken immediately by CoreAudio or control socket).
    static func idleDelay(active: Bool) -> TimeInterval { active ? 1 : 15 }
    private func publish(at now: Date) async {
        // Every second while a call can't be recorded or the user is granting one, so the setup turns done the moment a
        // grant lands; otherwise once a minute, which still catches a permission turned off.
        let watching = Self.watchesAccess(ready: access.ready, until: accessWatchUntil, setupOpen: setupOpen.withLock { $0 }, at: now)
        if permissionsCheckedAt.map({ now.timeIntervalSince($0) >= (watching ? 1 : 60) }) ?? true {
            access = CapturePermissions.state(config.system_audio, screenContext: settings.screenContext)
            permissionsCheckedAt = now
        }
        var next = RecorderSnapshot()
        let live = capture.flatMap { $0.suspended ? nil : $0 }
        if let capture = live {
            next.phase = await capture.writer.isPersisted() ? .recording : .armed
            next.sid = capture.writer.sid; next.kind = capture.kind; next.startedAt = capture.startedAt
            next.lines = await capture.writer.transcriptLines()
            next.markTimes = await capture.writer.marks()
            next.marks = next.markTimes.count
        } else if pause.isPaused {
            next.phase = .paused
        } else if let capture {
            // Held: shown as ended, in case the call comes back. On purpose, the
            // heartbeat then reports idle and meta.json and live.json stop updating (a held capture does not tick), so
            // the mini's live features go quiet until the call comes back.
            next.phase = .ended; next.sid = capture.writer.sid; next.kind = capture.kind; next.heldUntil = hold?.until
        } else if let lastEnded, now.timeIntervalSince(lastEnded.at) < Self.endedPhase {
            next.phase = .ended; next.sid = lastEnded.sid; next.kind = lastEnded.kind
        }
        next.forgottenSid = lastForgotten
        next.access = access
        next.micOK = access.microphone == .granted && live?.micSilent != true && live?.micDown != true
        next.audioOK = access.systemAudio == .granted && !(live?.kind == .call && live?.systemAudioSilent == true)
        store.update { current in
            let feed = current.feed
            next.feed = feed; next.feedReceivedAt = current.feedReceivedAt
            next.match(feed?.next, at: now)
            current = next
        }
    }
    /// With a mini, waits for speaker labeling too: a session closes only after it, and one still open is filed when the
    /// Mac next wakes. Labeling takes about 9 s per hour of call, and macOS sleeps after 30 s whatever this does. One that
    /// needs longer goes on after the wake and keeps its speakers. Without a mini nothing files during sleep, so no wait.
    func prepareForSleep(labelingWithin seconds: Double = 15) async {
        goingToSleep = true; defer { goingToSleep = false }
        let delivery = Task { @MainActor in
            if self.capture != nil { try? await self.end(at: Date(), discard: self.detector.state != .active) }
            if self.settings.mini != nil { await self.waitForLabeling(within: seconds) }
            if !self.options.noSync { await self.handleForgotten(self.outbox.flush(within: 10)) }
        }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await delivery.value }
            group.addTask { try? await Task.sleep(for: .seconds(20)) }
            await group.next(); group.cancelAll()
        }
    }
    /// Drops the finished or failed capture. `resetting: false` is begin()'s failure path, which has no detector or manual
    /// state to undo yet. `suppress` is left alone when nil.
    private func clearCapture(resetting: Bool = true, suppress: Suppression? = nil) {
        capture = nil
        if resetting { detector.reset(); manual = false }
        if let suppress { suppression = suppress }
        idleSleep.hold(false)
    }
    private func failCapture(at now: Date) async {
        if let capture, capture.claimStop() {
            await outbox.cancelSession(capture.writer.sid)
            try? await capture.stop(discard: true)
            await capture.deleteAudio()
            try? await capture.writer.fail(at: now)
            await outbox.resume(capture.writer.sid)
            lastEnded = (capture.writer.sid, capture.kind, now)
            syncWake.signal()
        }
        clearCapture(suppress: .until(now.addingTimeInterval(Suppression.rearmAfterFailure)))
        FileHandle.standardError.write(Data("session_failed\n".utf8))
    }
    private func begin(at now: Date, forced: Bool, kind: CaptureKind) async throws {
        if let capture {
            if forced { detector.forceActive(); try await capture.writer.activate(at: now); syncWake.signal() }
            return
        }
        let config = try Config.load(configURL)
        var sid = SessionPaths.id(at: now)
        while FileManager.default.fileExists(atPath: paths.session(sid).path) { sid = SessionPaths.id(at: now) }
        let writer = SessionWriter(sid: sid, startedAt: now, directory: paths.session(sid), test: options.test, kind: kind,
                                   onLine: { [mainWake] in mainWake.signal() })
        await writer.setSchedule(schedule)
        let session = CaptureSession(writer: writer, startedAt: now, options: options, monitor: monitor, clients: detector.clients, backend: config.system_audio,
                                     audio: paths.audio.appendingPathComponent(sid + ".wav"))
        capture = session
        idleSleep.hold(true)
        do {
            try await session.start()
            if forced { detector.forceActive(); try await writer.activate(at: now); syncWake.signal() }
        } catch {
            try? await session.stop(discard: true); await session.deleteAudio(); try? await writer.fail(at: now)
            clearCapture(resetting: false); throw error
        }
    }
    func end(at now: Date, discard: Bool) async throws {
        guard let capture else { detector.reset(); manual = false; return }
        // A sleep or forget may already be ending it while the main loop files or resumes it: the first one files it.
        guard capture.claimStop() else { return }
        // A held call already has a transcript worth keeping, and it ended when its signal went away, not now.
        let discard = discard && hold == nil
        let now = capture.suspended ? hold?.endedAt ?? now : now
        defer { if self.capture === capture { self.clearCapture() } }
        if discard { await capture.writer.discard() }
        do {
            try await capture.stop(discard: discard)
            let audio = hold?.filing == true ? nil : await capture.themAudio()
            let sid = capture.writer.sid
            if discard || lastForgotten == sid {
                await capture.writer.discard()
                await capture.deleteAudio()
            } else if await capture.writer.shouldDiscardShortSession() {
                await capture.deleteAudio()
                if lastForgotten != sid { try await outbox.forget(sid, at: now); syncWake.signal() }
            } else if hold?.filing == true {
                // The hold filed it, or is filing it, and then the audio goes with that.
                lastEnded = (sid, capture.kind, now)
                if labeling[sid] == nil { await capture.deleteAudio() }
            } else if let audio, await capture.writer.isPersisted() {
                let meta = await capture.writer.metadata()
                guard lastForgotten != sid else {
                    await capture.writer.discard(); await capture.deleteAudio(); return
                }
                file(capture.writer, meta, endedAt: now) { audio }
                lastEnded = (sid, capture.kind, now)
            } else {
                await capture.deleteAudio()
                guard lastForgotten != sid else { await capture.writer.discard(); return }
                try await capture.writer.close(at: now); lastEnded = (sid, capture.kind, now); syncWake.signal()
            }
        } catch {
            await capture.deleteAudio()
            try? await capture.writer.fail(at: now); syncWake.signal()
            throw error
        }
    }
    /// A detected call whose signal stayed gone: stops listening, files the session, and holds it for
    /// `CallHold.window`, so the same call coming back continues it. A call that never recorded, or an in-person one,
    /// ends as before.
    func holdCall(at endedAt: Date) async throws {
        guard let capture, capture.kind == .call, await capture.writer.isPersisted() else { try await end(at: endedAt, discard: false); return }
        let meta = await capture.writer.metadata()
        await capture.suspend()
        // A sleep or forget that landed meanwhile has it now.
        guard self.capture === capture, !capture.stopped else { return }
        hold = CallHold(endedAt: endedAt, apps: meta.apps, calKeys: meta.cal_keys, filing: true)
        detector.reset()
        file(capture.writer, meta, endedAt: endedAt) { await capture.heldAudio() }
    }
    /// The held call came back: listening restarts into the same session, which is filed again when it ends. If the
    /// held part's analyzers failed or capture will not restart, the held call stays as filed, and the next detection
    /// starts a new one.
    func resumeHeld(_ capture: CaptureSession, at now: Date) async throws {
        do {
            try await capture.resume()
            guard self.capture === capture, !capture.stopped else { return }
            hold?.filing = false
            labeling.removeValue(forKey: capture.writer.sid)?.task.cancel()
            try await capture.writer.resume(at: now); syncWake.signal()
        }
        catch {
            FileHandle.standardError.write(Data("resume_failed \(error)\n".utf8))
            // resume() left it held with nothing listening. end() skips it if a sleep or forget is already ending it.
            guard self.capture === capture else { return }
            try await end(at: now, discard: false)
        }
    }
    /// Labels the call's speakers off the main loop, then closes the session, so the mini files it with its speakers. A
    /// session whose labeling fails is closed without them, and a short one is left to `end`, which forgets it. The audio
    /// is deleted, unless the call is held and may come back to it.
    private func file(_ writer: SessionWriter, _ meta: SessionMeta, endedAt: Date, audio: @escaping @MainActor () async -> (url: URL, start: Date)?) {
        let id = UUID(), sid = writer.sid, expected = schedule?.others(keys: meta.cal_keys)
        labeling[sid] = (id, Task { [weak self, labelSpeakers] in
            let audio = await audio()
            if await !writer.shouldDiscardShortSession() {
                do { if let audio { try await writer.saveSpeakers(labelSpeakers(audio.url, audio.start, expected), resumed: meta.resumed) } }
                catch is CancellationError {}
                catch { FileHandle.standardError.write(Data("speakers_failed \(error)\n".utf8)) }
                do { try await writer.close(at: endedAt, resumed: meta.resumed) } catch { FileHandle.standardError.write(Data("close_failed\n".utf8)) }
            }
            // Neither forgotten, which deleted the audio, nor back on the call, which still records it.
            guard let self, self.labeling[sid]?.id == id else { return }
            self.labeling[sid] = nil
            self.syncWake.signal()
            if let audio, self.capture?.writer !== writer { try? FileManager.default.removeItem(at: audio.url) }
        }, writer)
    }
    /// On quit: gives labeling a few seconds, then stops it and closes each session without speakers.
    func finishLabeling(within seconds: Double = 12) async {
        await waitForLabeling(within: seconds)
        let running = labeling.values
        for entry in running { entry.task.cancel() }
        for entry in running { await entry.task.value }
    }
    private func waitForLabeling(within seconds: Double) async {
        let deadline = Date().addingTimeInterval(seconds)
        while !labeling.isEmpty, Date() < deadline { try? await Task.sleep(for: .milliseconds(200)) }
    }
    func forgetSession(_ sid: String, reply: @escaping () throws -> Void) async throws {
        guard SessionID.isValid(sid) else { throw CocoaError(.fileReadInvalidFileName) }
        await forgotEnded(sid)
        guard let session = capture, sid == session.writer.sid else {
            try await outbox.forget(sid, at: Date())
            syncWake.signal()
            try reply(); return
        }
        // An end() that starts from here leaves the call to the forget, which deletes it. If another end() (such as
        // sleep) already claimed the stop, `lastForgotten` and `writer.discard()` keep that path from labeling or
        // closing the deleted session once its stop finishes.
        let claimed = session.claimStop()
        // A pause that cannot be written must not leave the forgotten call recording; the hold below covers it.
        do { try pause.set(reason: .forget, at: Date()) }
        catch { FileHandle.standardError.write(Data("forget_pause_failed\n".utf8)) }
        do {
            try await ActiveForget.perform(
                cancelOutbox: { await self.outbox.cancelSession(sid) },
                stopSources: { if claimed { await session.stopSources() } },
                cancelAnalyzers: { if claimed { try await session.finishAnalyzers(discard: true) } },
                closeWriter: { await session.writer.discard(); await session.deleteAudio() },
                deleteSession: { try await self.outbox.deleteSession(sid) },
                writeTombstone: { try await self.outbox.recordForget(sid, at: Date()); self.syncWake.signal() },
                reply: {
                    self.clearCapture(suppress: .untilMeetingEnds)
                    try reply()
                })
        } catch {
            if capture === session { clearCapture(suppress: .untilMeetingEnds) }
            throw error
        }
    }
    /// Acts on calls the mini said were forgotten, from a regular tick or a flush before sleep.
    private func handleForgotten(_ report: SyncReport) async {
        for sid in report.forgottenActive { await forgetRemotely(sid) }
        // A held call is filed, so the mini can forget it as ended while it may still come back.
        for sid in report.forgottenEnded { if capture?.writer.sid == sid { await forgetRemotely(sid) } else { await forgotEnded(sid) } }
    }
    /// An ended call the mini forgot before its upload finished: the outbox already deleted it, so only the panel's
    /// saved frame and any speaker labeling still running for it are left to drop.
    private func forgotEnded(_ sid: String) async {
        if lastEnded?.sid == sid { lastEnded = nil }
        lastForgotten = sid
        if let entry = labeling.removeValue(forKey: sid) {
            await entry.writer.discard(); entry.task.cancel()
            try? FileManager.default.removeItem(at: paths.audio.appendingPathComponent(sid + ".wav"))
        }
    }
    private func forgetRemotely(_ sid: String) async {
        do { try await forgetSession(sid, reply: {}) }
        catch { FileHandle.standardError.write(Data("remote_forget_failed\n".utf8)) }
    }
    private func controls() async throws {
        while let connection = try await control?.acceptCommand() {
            let command = connection.command
            do {
                switch command.action {
                case .start:
                    guard !pause.isPaused else { try connection.reply("paused"); continue }
                    let kind = command.kind ?? .call
                    // A held call files first; Start always begins a recording that is listening.
                    if capture?.suspended == true { try await end(at: Date(), discard: false) }
                    if let capture, capture.kind != kind { try connection.reply("busy"); continue }
                    suppression = .off; try await begin(at: Date(), forced: true, kind: kind); manual = true
                case .stop:
                    if pause.isPaused { try pause.resume() }
                    try await end(at: Date(), discard: detector.state != .active); suppression = .untilMeetingEnds
                case .pause:
                    try pause.set(reason: .pause, at: Date())
                    try await end(at: Date(), discard: detector.state != .active)
                case .resume:
                    try pause.resume(); suppression = .off
                    if capture == nil { detector.reset() }
                case .mark:
                    guard let capture, !capture.suspended, await capture.writer.isPersisted() else { try connection.reply("not_recording"); continue }
                    _ = try await capture.writer.mark(note: command.note, at: Date())
                case .ping:
                    try connection.reply(ControlCommand.pingReply(pid: getpid()))
                    continue
                case .forget:
                    guard let sid = command.sid else { throw CocoaError(.fileReadInvalidFileName) }
                    try await forgetSession(sid) { try connection.reply("forgotten") }
                    continue
                }
                try connection.reply(command.action.rawValue)
            } catch {
                if [.start, .stop, .pause].contains(command.action) { await failCapture(at: Date()) }
                if [.stop, .pause].contains(command.action) { suppression = .untilMeetingEnds }
                try? connection.reply("failed")
                FileHandle.standardError.write(Data("control_failed\n".utf8))
            }
        }
    }
}
