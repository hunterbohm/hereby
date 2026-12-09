@preconcurrency import ActivityKit
import Foundation
import HerebyCore
import Observation

/// One live recording as the recording screen sees it. It owns the clock, writes every change through to disk, and
/// keeps the Lock Screen's Live Activity in step.
@MainActor @Observable
final class RecorderSession: Identifiable {
    enum Phase: Equatable {
        case starting
        case recording
        /// `bySystem` when a call or another app took the microphone.
        case paused(bySystem: Bool)
        /// Audio capture has already stopped and closed its file; waiting only for disk save to succeed.
        case stopped
        case microphoneRefused
        case failed(String)
    }

    /// Live help for this recording, one answer at a time.
    enum LiveHelpState: Equatable {
        case idle
        /// Asked; nothing back yet.
        case asking(AskKind)
        /// The Mac's answer so far.
        case streaming(AskKind, text: String)
        /// `onDevice` when this iPhone answered ("On iPhone") instead of the Mac.
        case answered(AskKind, text: String, onDevice: Bool)
        case failed(AskKind, String)

        var kind: AskKind? {
            switch self {
            case .idle: nil
            case .asking(let kind), .streaming(let kind, _), .answered(let kind, _, _), .failed(let kind, _): kind
            }
        }

        var isBusy: Bool {
            switch self {
            case .asking, .streaming: true
            case .idle, .answered, .failed: false
            }
        }
    }

    nonisolated let id: String
    var recording: LocalRecording
    private(set) var phase: Phase = .starting
    private(set) var level: Double = 0
    private(set) var partial = ""
    /// Nil until the device has said whether it can transcribe.
    private(set) var transcript: TranscriptAvailability?
    /// Seconds into the recording of the newest mark, for the dock's brief confirmation.
    private(set) var lastMark: TimeInterval?
    private(set) var resumeProblem: String?
    private(set) var saveProblem: String?
    private(set) var audioWriteProblem: String?

    /// The name the recording gets if the title is left empty.
    let fallbackTitle: String
    /// Whether stopping sends, or only saves because this iPhone is not paired.
    let sendsOnStop: Bool
    /// The Mac's key for the meeting this recording was started from, sent with every live-help ask.
    let meetingKey: String?
    /// The Mac's brief and what is owed, from the Up next card this recording was started from.
    let brief: [String]
    let owed: [String]

    /// Set by the app store, which answers live help (`AppStore.askLiveHelp`).
    var liveHelpState: LiveHelpState = .idle
    var liveHelpTask: Task<Void, Never>?
    var liveHelpGeneration = 0
    var onAskLiveHelp: (@MainActor (AskKind, String) -> Void)?

    private let engine: any RecordingEngine
    private let audioURL: URL
    private let persist: (LocalRecording) throws -> Void
    private var banked: TimeInterval
    private var runningSince: Date?
    private var hasStoppedEngine = false
    private var activity: Activity<RecordingActivityAttributes>?
    private var pendingSave: Task<Void, Never>?
    private var heartbeat: Task<Void, Never>?

    init(recording: LocalRecording, fallbackTitle: String, sendsOnStop: Bool, engine: any RecordingEngine, audioURL: URL,
         meetingKey: String? = nil, brief: [String] = [], owed: [String] = [],
         persist: @escaping (LocalRecording) throws -> Void) {
        id = recording.id
        self.meetingKey = meetingKey
        self.brief = brief
        self.owed = owed
        self.recording = recording
        self.fallbackTitle = fallbackTitle
        self.sendsOnStop = sendsOnStop
        self.engine = engine
        self.audioURL = audioURL
        self.persist = persist
        banked = recording.duration
    }

    var isRecording: Bool { phase == .recording }

    func elapsed(at now: Date = .now) -> TimeInterval {
        banked + (runningSince.map { now.timeIntervalSince($0) } ?? 0)
    }

    /// Nothing is written until the microphone is really running, so a refused permission leaves no empty recording.
    func begin() async {
        do {
            try await engine.start(writingTo: audioURL) { [weak self] event in self?.handle(event) }
        } catch {
            try? FileManager.default.removeItem(at: audioURL)
            switch error {
            case RecorderFailure.microphoneRefused: phase = .microphoneRefused
            case RecorderFailure.noMicrophone: phase = .failed("No microphone is available right now.")
            case RecorderFailure.couldNotStart(let reason): phase = .failed(reason)
            default: phase = .failed(error.localizedDescription)
            }
            return
        }
        runningSince = .now
        phase = .recording
        save()
        startActivity()
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                self?.save()
            }
        }
    }

    func mark() {
        guard isRecording else { return }
        let now = Date.now
        let seconds = elapsed(at: now)
        recording.marks.append(SessionMark(t: (seconds * 10).rounded() / 10, at: Timestamp.utc(now)))
        lastMark = seconds
        save()
        updateActivity()
    }

    func togglePause() {
        switch phase {
        case .recording:
            engine.pause()
            hold(bySystem: false)
        case .paused:
            do {
                try engine.resume()
                resumeProblem = nil
                audioWriteProblem = nil
                runningSince = .now
                phase = .recording
                updateActivity()
            } catch {
                resumeProblem = "The microphone is busy. Try again in a moment."
            }
        case .starting, .stopped, .microphoneRefused, .failed:
            break
        }
    }

    /// Call when the title or the notes change. Typing saves once it rests for a second.
    func edited() {
        pendingSave?.cancel()
        pendingSave = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            self?.save()
        }
    }

    // MARK: Live help

    /// Asks for live help: what to say, a recap, their questions, the numbers, or a free question. A new ask replaces
    /// the one before.
    func askLiveHelp(kind: AskKind, question: String = "") {
        guard let onAskLiveHelp else {
            liveHelpState = .failed(kind, "Live help isn't available here.")
            return
        }
        onAskLiveHelp(kind, question)
    }

    func dismissLiveHelp() {
        liveHelpGeneration &+= 1
        liveHelpTask?.cancel()
        liveHelpTask = nil
        liveHelpState = .idle
    }

    /// The newest lines heard, oldest first, as live help sends them, with what is being said right now last.
    func recentLines(limit: Int = 40) -> [AskLine] {
        var lines = recording.lines.suffix(limit).map { line in
            AskLine(at: Timestamp.utc(recording.startedAt.addingTimeInterval(line.t0)), speaker: line.speaker, text: line.text)
        }
        let speaking = partial.trimmingCharacters(in: .whitespacesAndNewlines)
        if !speaking.isEmpty { lines.append(AskLine(at: Timestamp.utc(.now), speaker: "room", text: speaking)) }
        return lines
    }

    /// Stops the microphone and returns the finished recording once persisted to disk. Throws if saving fails so the
    /// sheet stays open and notes/transcript are never silently discarded.
    func finish() async throws -> LocalRecording? {
        liveHelpTask?.cancel()
        heartbeat?.cancel()
        pendingSave?.cancel()
        guard phase == .recording || phase == .paused(bySystem: true) || phase == .paused(bySystem: false) || phase == .stopped else {
            return nil
        }
        if !hasStoppedEngine {
            let ended = Date.now
            banked = elapsed(at: ended)
            runningSince = nil
            await engine.stop()
            await activity?.end(nil, dismissalPolicy: .immediate)
            activity = nil
            hasStoppedEngine = true
            recording.duration = banked
            recording.endedAt = ended
            recording.sync = .pendingSync
            phase = .stopped
        }
        if recording.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { recording.title = fallbackTitle }
        do {
            try persist(recording)
            saveProblem = nil
            return recording
        } catch {
            saveProblem = "Couldn't save this recording (\(error.localizedDescription)). Free storage and tap Stop again."
            throw error
        }
    }

    private func handle(_ event: RecorderEvent) {
        switch event {
        case .level(let heard): level = isRecording ? heard : 0
        case .partial(let text): partial = text
        case .line(let line):
            recording.lines.append(line)
            save()
        case .transcript(let availability): transcript = availability
        case .interrupted:
            if isRecording { hold(bySystem: true) }
        case .writeFailed(let reason):
            audioWriteProblem = reason
            if isRecording { hold(bySystem: true) }
        }
    }

    private func hold(bySystem: Bool) {
        banked = elapsed()
        runningSince = nil
        level = 0
        phase = .paused(bySystem: bySystem)
        save()
        updateActivity()
    }

    /// What is on disk always has a name, so a recording a crash cut short still lists under one.
    private func save() {
        guard phase != .starting else { return }
        recording.duration = elapsed()
        var named = recording
        if named.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { named.title = fallbackTitle }
        do {
            try persist(named)
            saveProblem = nil
        } catch {
            saveProblem = "Couldn't save your notes (\(error.localizedDescription))."
        }
    }

    // MARK: Live Activity

    private var activityState: RecordingActivityAttributes.ContentState {
        let seconds = elapsed()
        return .init(timerStart: Date.now.addingTimeInterval(-seconds), pausedAt: isRecording ? nil : seconds,
                     marks: recording.marks.count)
    }

    private func startActivity() {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        let title = recording.title.isEmpty ? fallbackTitle : recording.title
        activity = try? Activity.request(attributes: RecordingActivityAttributes(title: title),
                                         content: .init(state: activityState, staleDate: nil), pushType: nil)
    }

    private func updateActivity() {
        guard let activity else { return }
        let state = activityState
        Task { await activity.update(.init(state: state, staleDate: nil)) }
    }

    /// A Live Activity that outlived its app, after a crash or a force quit, would claim a recording that is not running.
    /// The list is read before anything else starts, so a recording begun right after launch keeps its own.
    static func endStaleActivities() {
        let stale = Activity<RecordingActivityAttributes>.activities
        Task {
            for activity in stale { await activity.end(nil, dismissalPolicy: .immediate) }
        }
    }
}
