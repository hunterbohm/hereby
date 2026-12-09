import Foundation

public struct ImportRoot: Sendable {
    public let url: URL
    public init(_ url: URL) { self.url = url }
    public static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Hereby/imports")
    }
    public var sessions: URL { url.appendingPathComponent("sessions") }
    public var ledger: URL { url.appendingPathComponent("ledger.json") }
    public func session(_ sid: String) -> URL { sessions.appendingPathComponent(sid) }
}

public struct LedgerEntry: Codable, Sendable, Equatable {
    public enum State: String, Codable, Sendable {
        case written, pushed, done, forgotten, empty
        /// Only a session still on its way to the mini keeps its files here. Once the mini has it, forgot it, or it held
        /// no speech, the local copy would only be a second copy of the transcript.
        public var keepsFiles: Bool { self == .written || self == .pushed }
    }
    public var sid: String
    public var state: State
    public var title: String?
    public var imported_at: Date
}

public struct Outcome: Encodable, Sendable, Equatable {
    public enum Kind: String, Encodable, Sendable { case imported, pushed, done, pending, skipped, failed }
    public var id: String
    public var outcome: Kind
    public var reason: String?
    public var sid: String?
    public var rows: Int?
    public var duration: Double?
    public var first_ts0: Date?
    /// Ledger state after this run; nil when the recording is not in the ledger.
    public var state: LedgerEntry.State?

    enum CodingKeys: String, CodingKey { case id, outcome, reason, sid, rows, duration, first_ts0 }

    public init(id: String, outcome: Kind, reason: String? = nil, sid: String? = nil, rows: Int? = nil,
                duration: Double? = nil, first_ts0: Date? = nil, state: LedgerEntry.State? = nil) {
        self.id = id; self.outcome = outcome; self.reason = reason; self.sid = sid; self.rows = rows
        self.duration = duration; self.first_ts0 = first_ts0; self.state = state
    }

    /// Inbox files move to Imported/ once the ledger accounts for them, including silent and forgotten ones.
    public var isImported: Bool { state != nil }
}

public actor Importer {
    public static let defaultTranscriptWait: TimeInterval = 30 * 60

    private let root: ImportRoot
    private let transcriber: any AudioTranscriber
    private let pusher: Pusher?
    private let now: Date
    private let transcriptWait: TimeInterval
    private let timeZone: TimeZone
    private var ledger: [String: LedgerEntry]

    public init(root: ImportRoot, transcriber: any AudioTranscriber, pusher: Pusher? = nil, now: Date = Date(),
                transcriptWait: TimeInterval = Importer.defaultTranscriptWait, timeZone: TimeZone = .current) throws {
        self.root = root; self.transcriber = transcriber; self.pusher = pusher; self.now = now
        self.transcriptWait = transcriptWait; self.timeZone = timeZone
        ledger = FileManager.default.fileExists(atPath: root.ledger.path)
            ? try JSON.read([String: LedgerEntry].self, from: root.ledger) : [:]
        // Also clears sessions finished before this cleanup existed, or by a run that stopped between the ledger and the delete.
        for entry in ledger.values where !entry.state.keepsFiles && SessionID.isValid(entry.sid) {
            Self.discardFiles(root.session(entry.sid))
        }
    }

    public func entry(_ id: String) -> LedgerEntry? { ledger[id] }

    public func run(_ recordings: [Recording]) async -> [Outcome] {
        var outcomes: [Outcome] = []
        for recording in recordings { outcomes.append(await run(recording)) }
        return outcomes
    }

    public func run(_ recording: Recording) async -> Outcome {
        if let entry = ledger[recording.id] {
            let base = Outcome(id: recording.id, outcome: .skipped, state: entry.state)
            guard entry.state.keepsFiles else { return skipped(base) }
            if hasSessionFiles(entry.sid) { return pusher == nil ? skipped(base) : await push(recording.id, outcome: base) }
            // The local copy is gone, so the recording imports again. Dropping its entry first means a failed
            // transcription leaves no ledger state, and an inbox file stays in the inbox for the next run.
            do { try forget(recording.id) }
            catch { return Outcome(id: recording.id, outcome: .failed, reason: "ledger not saved: \(Self.describe(error))") }
        }
        let imported: Outcome
        do {
            imported = try await importSession(recording)
        } catch {
            return Outcome(id: recording.id, outcome: .failed, reason: "transcription failed: \(Self.describe(error))")
        }
        return imported.state == .written && pusher != nil ? await push(recording.id, outcome: imported) : imported
    }

    /// Pushes ledger sessions not presented this run, such as inbox files already moved or deleted notes.
    public func pushBacklog(excluding ids: Set<String>) async -> [Outcome] {
        guard pusher != nil else { return [] }
        var outcomes: [Outcome] = []
        for (id, entry) in ledger.sorted(by: { $0.key < $1.key }) where !ids.contains(id) && entry.state.keepsFiles {
            let base = Outcome(id: id, outcome: .skipped, sid: entry.sid, state: entry.state)
            if hasSessionFiles(entry.sid) {
                outcomes.append(await push(id, outcome: base))
            } else {
                var pending = base
                pending.outcome = .pending; pending.reason = "session files missing"
                outcomes.append(pending)
            }
        }
        return outcomes
    }

    private func importSession(_ recording: Recording) async throws -> Outcome {
        var outcome = Outcome(id: recording.id, outcome: .pending)
        let utterances: [Utterance], asr: String
        switch recording.content {
        case .notDownloaded:
            outcome.reason = "audio not downloaded"
            return outcome
        case .transcript(let transcript):
            (utterances, asr) = (transcript, SessionBuilder.appleASR)
        case .audio(let plan):
            if recording.source == .phone, now < recording.startedAt.addingTimeInterval(recording.duration + transcriptWait) {
                outcome.reason = "waiting for Apple transcript"
                return outcome
            }
            (utterances, asr) = (try await transcriber.transcribe(plan), SessionBuilder.speechASR)
        }
        let session = SessionBuilder.build(recording, utterances: utterances, asr: asr, timeZone: timeZone)
        let state: LedgerEntry.State = session.rows.isEmpty ? .empty : .written
        if state == .written { try write(session) }
        try save(recording.id, LedgerEntry(sid: session.meta.sid, state: state, title: recording.title, imported_at: now))
        outcome.outcome = state == .written ? .imported : .skipped
        outcome.reason = state == .written ? nil : Self.reason(state)
        outcome.sid = session.meta.sid; outcome.rows = session.rows.count
        outcome.duration = recording.duration; outcome.first_ts0 = session.rows.first?.ts0
        outcome.state = state
        return outcome
    }

    private func push(_ id: String, outcome: Outcome) async -> Outcome {
        guard let pusher, var entry = ledger[id] else { return outcome }
        var outcome = outcome
        outcome.sid = entry.sid
        let directory = root.session(entry.sid)
        do {
            if entry.state == .written {
                let delivery = try await pusher.send(sid: entry.sid, directory: directory)
                try settle(id, &entry, to: delivery == .forgotten ? .forgotten : .pushed, outcome: &outcome)
                if delivery == .forgotten { return outcome }
            }
            let bytes = try FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent("transcript.jsonl").path)[.size] as? Int ?? 0
            let state: LedgerEntry.State = switch try await pusher.signalDone(sid: entry.sid, transcriptBytes: bytes) {
            case .done: .done
            case .forgotten: .forgotten
            case .stale: .written
            }
            try settle(id, &entry, to: state, outcome: &outcome)
        } catch {
            outcome.outcome = .failed; outcome.reason = "push failed: \(Self.describe(error))"
        }
        return outcome
    }

    /// Saves the state a push reached and reports it. A stale done goes back to `written`, a failure that resends next run.
    private func settle(_ id: String, _ entry: inout LedgerEntry, to state: LedgerEntry.State, outcome: inout Outcome) throws {
        entry.state = state
        try save(id, entry)
        outcome.state = state
        switch state {
        case .written: outcome.outcome = .failed; outcome.reason = "mini transcript size differs; resending next run"
        case .pushed: outcome.outcome = .pushed; outcome.reason = nil
        case .done: outcome.outcome = .done; outcome.reason = nil
        case .forgotten, .empty: outcome.outcome = .skipped; outcome.reason = Self.reason(state)
        }
    }

    private func hasSessionFiles(_ sid: String) -> Bool {
        ["transcript.jsonl", "meta.json"].allSatisfy { FileManager.default.fileExists(atPath: root.session(sid).appendingPathComponent($0).path) }
    }

    private func skipped(_ outcome: Outcome) -> Outcome {
        var outcome = outcome
        outcome.sid = ledger[outcome.id]?.sid
        outcome.reason = outcome.state.map(Self.reason)
        return outcome
    }

    /// Why a recording already in the ledger is skipped.
    private static func reason(_ state: LedgerEntry.State) -> String {
        switch state {
        case .written: "already imported"
        case .pushed: "already pushed"
        case .done: "already done"
        case .forgotten: "forgotten on the mini"
        case .empty: "no speech"
        }
    }

    private func write(_ session: Session) throws {
        let directory = root.session(session.meta.sid)
        try PrivateFiles.directory(directory)
        let encoder = JSON.encoder()
        var transcript = Data()
        for row in session.rows { transcript += try encoder.encode(row) + Data("\n".utf8) }
        try PrivateFiles.write(transcript, to: directory.appendingPathComponent("transcript.jsonl"))
        try PrivateFiles.write(session.meta, to: directory.appendingPathComponent("meta.json"))
    }

    /// Records `entry`, then deletes its session files when its state no longer needs them. The ledger keeps the sid,
    /// so later runs still skip the recording.
    private func save(_ id: String, _ entry: LedgerEntry) throws {
        ledger[id] = entry
        try saveLedger()
        if !entry.state.keepsFiles { Self.discardFiles(root.session(entry.sid)) }
    }

    private func forget(_ id: String) throws {
        ledger[id] = nil
        try saveLedger()
    }

    private func saveLedger() throws {
        try PrivateFiles.directory(root.url)
        try PrivateFiles.write(ledger, to: root.ledger)
    }

    private static func discardFiles(_ directory: URL) {
        if FileManager.default.fileExists(atPath: directory.path) { try? FileManager.default.removeItem(at: directory) }
    }

    static func describe(_ error: Error) -> String {
        switch error {
        case let error as PushError: return error.description
        case let error as ImportError: return error.description
        default:
            let error = error as NSError
            return "\(error.domain) \(error.code)"
        }
    }
}

public enum ImportError: Error, Equatable, CustomStringConvertible {
    case assetsNotInstalled
    case trackCount(expected: Int, found: Int)
    case unsupportedAudioFormat
    case unreadableAudio
    public var description: String {
        switch self {
        case .assetsNotInstalled: return "speech assets not installed"
        case .trackCount(let expected, let found): return "expected \(expected) audio tracks, found \(found)"
        case .unsupportedAudioFormat: return "unsupported analyzer audio format"
        case .unreadableAudio: return "audio could not be read"
        }
    }
}
