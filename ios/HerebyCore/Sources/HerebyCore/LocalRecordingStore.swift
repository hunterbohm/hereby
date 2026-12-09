import Foundation

/// One in-person recording as this iPhone keeps it. The audio sits beside it as `<id>.caf` (Linear PCM, readable even
/// after an abrupt exit without finalization).
public struct LocalRecording: Codable, Equatable, Sendable, Identifiable {
    public enum SyncState: Equatable, Sendable {
        case recording
        /// Finished and waiting for a pairing or a connection.
        case pendingSync
        case syncing
        case synced
        case failed(String)
    }

    public let id: String
    public var title: String
    public var startedAt: Date
    public var endedAt: Date?
    /// Seconds recorded, pauses left out.
    public var duration: TimeInterval
    public var notes: String
    public var marks: [SessionMark]
    public var lines: [SessionLine]
    public var sync: SyncState

    public init(id: String = HerebyBox.newId(), title: String, startedAt: Date, endedAt: Date? = nil,
                duration: TimeInterval = 0, notes: String = "", marks: [SessionMark] = [], lines: [SessionLine] = [],
                sync: SyncState = .recording) {
        self.id = id; self.title = title; self.startedAt = startedAt; self.endedAt = endedAt; self.duration = duration
        self.notes = notes; self.marks = marks; self.lines = lines; self.sync = sync
    }

    public var payload: InPersonSessionPayload {
        InPersonSessionPayload(sid: id, title: title, startedAt: Timestamp.utc(startedAt),
                               endedAt: Timestamp.utc(endedAt ?? startedAt.addingTimeInterval(duration)),
                               durationS: duration.rounded(), notes: notes, marks: marks, lines: lines)
    }
}

extension LocalRecording.SyncState: Codable {
    private enum Keys: String, CodingKey { case state, reason }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        switch try c.decode(String.self, forKey: .state) {
        case "recording": self = .recording
        case "syncing": self = .syncing
        case "synced": self = .synced
        case "failed": self = .failed(try c.decodeIfPresent(String.self, forKey: .reason) ?? "")
        default: self = .pendingSync
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        switch self {
        case .recording: try c.encode("recording", forKey: .state)
        case .pendingSync: try c.encode("pending", forKey: .state)
        case .syncing: try c.encode("syncing", forKey: .state)
        case .synced: try c.encode("synced", forKey: .state)
        case .failed(let reason):
            try c.encode("failed", forKey: .state)
            try c.encode(reason, forKey: .reason)
        }
    }
}

/// Recordings on disk: one JSON file and one audio file each. Every change is written at once and atomically, so a
/// recording outlives a crash, a dead battery, and any number of failed uploads.
public final class LocalRecordingStore {
    public let directory: URL
    /// Newest first.
    public private(set) var recordings: [LocalRecording] = []

    private let files = FileManager.default

    /// Opening the store settles what a crash left behind: a recording that never stopped is closed at its last saved
    /// length, and an upload that never answered goes back in the queue.
    public init(directory: URL) throws {
        self.directory = directory
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let found = try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
            .compactMap { try? decoder.decode(LocalRecording.self, from: Data(contentsOf: $0)) }
        recordings = found.sorted { $0.startedAt > $1.startedAt }
        for interrupted in recordings where interrupted.sync == .recording || interrupted.sync == .syncing {
            var settled = interrupted
            settled.endedAt = settled.endedAt ?? settled.startedAt.addingTimeInterval(settled.duration)
            settled.sync = .pendingSync
            try save(settled)
        }
    }

    public func audioURL(for id: String) -> URL { directory.appendingPathComponent("\(id).caf") }

    private func legacyAudioURL(for id: String) -> URL { directory.appendingPathComponent("\(id).m4a") }

    /// Returns the recording's audio file if present (`.caf`, or legacy `.m4a`).
    public func existingAudioURL(for id: String) -> URL? {
        [audioURL(for: id), legacyAudioURL(for: id)].first { files.fileExists(atPath: $0.path) }
    }

    public func hasAudio(_ id: String) -> Bool { existingAudioURL(for: id) != nil }

    public func recording(_ id: String) -> LocalRecording? { recordings.first { $0.id == id } }

    @discardableResult
    public func begin(title: String, startedAt: Date) throws -> LocalRecording {
        let fresh = LocalRecording(title: title, startedAt: startedAt)
        try save(fresh)
        return fresh
    }

    public func save(_ recording: LocalRecording) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(recording).write(to: file(recording.id), options: .atomic)
        if let index = recordings.firstIndex(where: { $0.id == recording.id }) {
            recordings[index] = recording
        } else {
            recordings.append(recording)
            recordings.sort { $0.startedAt > $1.startedAt }
        }
    }

    public func update(_ id: String, _ change: (inout LocalRecording) -> Void) throws {
        guard var recording = recording(id) else { return }
        change(&recording)
        try save(recording)
    }

    /// Removing twice is the same as removing once.
    public func delete(_ id: String) throws {
        for url in [file(id), audioURL(for: id), legacyAudioURL(for: id)] where files.fileExists(atPath: url.path) {
            try files.removeItem(at: url)
        }
        recordings.removeAll { $0.id == id }
    }

    /// What still owes the Mac an upload, oldest first.
    public func retryQueue() -> [LocalRecording] {
        recordings.reversed().filter {
            switch $0.sync {
            case .pendingSync, .failed: true
            case .recording, .syncing, .synced: false
            }
        }
    }

    private func file(_ id: String) -> URL { directory.appendingPathComponent("\(id).json") }
}
