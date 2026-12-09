import Foundation

public struct Word: Sendable, Equatable {
    public var start: Double
    public var end: Double
    public var text: String
    public init(start: Double, end: Double, text: String) { self.start = start; self.end = end; self.text = text }
}

public struct Utterance: Sendable, Equatable {
    public var speaker: Channel
    public var words: [Word]
    public init(speaker: Channel, words: [Word]) { self.speaker = speaker; self.words = words }
}

public enum AudioPlan: Sendable, Equatable {
    case tracks(URL, [Channel])
    case mixed(URL)
}

public struct Recording: Sendable {
    /// What the importer can turn into rows. Apple's transcript wins over audio, because it needs no transcription.
    public enum Content: Sendable, Equatable {
        case transcript([Utterance])
        case audio(AudioPlan)
        /// The audio file has not arrived from iCloud yet.
        case notDownloaded
    }

    public var id: String
    public var source: SessionSource
    public var title: String?
    public var startedAt: Date
    public var duration: Double
    public var content: Content
    public var startEstimated: Bool
    public init(id: String, source: SessionSource, title: String? = nil, startedAt: Date, duration: Double, content: Content,
                startEstimated: Bool = false) {
        self.id = id; self.source = source; self.title = title; self.startedAt = startedAt
        self.duration = duration; self.content = content; self.startEstimated = startEstimated
    }
}

public protocol AudioTranscriber: Sendable {
    func transcribe(_ plan: AudioPlan) async throws -> [Utterance]
}

public struct Session: Sendable, Equatable {
    public var meta: SessionMeta
    public var rows: [TranscriptRow]
}
