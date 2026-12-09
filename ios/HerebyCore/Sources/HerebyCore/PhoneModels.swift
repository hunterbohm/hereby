import Foundation

// What the Mac drops for its iPhones (`feed`, `meeting`, `gone`), what an iPhone asks the Mac during a meeting, and what
// the iPhone keeps of it. Every time on the wire is ISO 8601; epoch seconds are read too.

// MARK: Up next

/// One meeting in the Mac's next 36 hours, with what to bring to it.
public struct UpcomingBrief: Codable, Equatable, Sendable, Identifiable {
    /// The Mac's stable key for the meeting. Live help sends it back so the Mac reads the same brief.
    public var key: String
    public var icalUID: String?
    public var title: String
    public var start: Date
    public var end: Date
    public var meetingURL: String?
    public var people: [String]
    public var brief: [String]
    public var owed: [String]

    public var id: String { key }

    public init(key: String, icalUID: String? = nil, title: String, start: Date, end: Date, meetingURL: String? = nil,
                people: [String] = [], brief: [String] = [], owed: [String] = []) {
        self.key = key; self.icalUID = icalUID; self.title = title; self.start = start; self.end = end
        self.meetingURL = meetingURL; self.people = people; self.brief = brief; self.owed = owed
    }

    enum CodingKeys: String, CodingKey {
        case key, title, start, end, people, brief, owed
        case icalUID = "ical_uid"
        case meetingURL = "meeting_url"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        key = try c.decode(String.self, forKey: .key)
        icalUID = try c.decodeIfPresent(String.self, forKey: .icalUID)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        start = try c.timestamp(.start)
        end = try c.timestampIfPresent(.end) ?? start
        meetingURL = try c.decodeIfPresent(String.self, forKey: .meetingURL)
        people = try c.decodeIfPresent([String].self, forKey: .people) ?? []
        brief = try c.decodeIfPresent([String].self, forKey: .brief) ?? []
        owed = try c.decodeIfPresent([String].self, forKey: .owed) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(key, forKey: .key)
        try c.encodeIfPresent(icalUID, forKey: .icalUID)
        try c.encode(title, forKey: .title)
        try c.encodeTimestamp(start, forKey: .start)
        try c.encodeTimestamp(end, forKey: .end)
        try c.encodeIfPresent(meetingURL, forKey: .meetingURL)
        try c.encode(people, forKey: .people)
        try c.encode(brief, forKey: .brief)
        try c.encode(owed, forKey: .owed)
    }
}

/// The Mac's whole Up next list. A newer feed replaces the older one.
public struct Feed: Codable, Equatable, Sendable {
    public var v: Int
    public var at: Date
    public var upcoming: [UpcomingBrief]

    public init(v: Int = 1, at: Date, upcoming: [UpcomingBrief]) { self.v = v; self.at = at; self.upcoming = upcoming }

    enum CodingKeys: String, CodingKey { case v, at, upcoming }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        v = try c.decodeIfPresent(Int.self, forKey: .v) ?? 1
        at = try c.timestamp(.at)
        upcoming = try c.decodeIfPresent([UpcomingBrief].self, forKey: .upcoming) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(v, forKey: .v)
        try c.encodeTimestamp(at, forKey: .at)
        try c.encode(upcoming, forKey: .upcoming)
    }
}

/// A calendar event on this iPhone, as Up next reads it.
public struct CalendarEvent: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var icalUID: String?
    public var title: String
    public var start: Date
    public var end: Date
    public var attendees: [String]
    public var meetingURL: String?
    public var location: String?

    public init(id: String, icalUID: String? = nil, title: String, start: Date, end: Date, attendees: [String] = [],
                meetingURL: String? = nil, location: String? = nil) {
        self.id = id; self.icalUID = icalUID; self.title = title; self.start = start; self.end = end
        self.attendees = attendees; self.meetingURL = meetingURL; self.location = location
    }
}

/// One Up next card: the iPhone's calendar event, the Mac's brief for it, or both merged.
public struct UpNextCard: Equatable, Sendable, Identifiable, Hashable {
    public var id: String
    /// The Mac's key for this meeting, when the Mac sent a brief for it. Recording from this card carries it.
    public var eventKey: String?
    public var title: String
    public var start: Date
    public var end: Date
    public var meetingURL: String?
    public var location: String?
    public var people: [String]
    public var brief: [String]
    public var owed: [String]
    /// Whether the card came from this iPhone's calendar (false when only the Mac knew about it).
    public var onCalendar: Bool

    public init(id: String, eventKey: String? = nil, title: String, start: Date, end: Date, meetingURL: String? = nil,
                location: String? = nil, people: [String] = [], brief: [String] = [], owed: [String] = [],
                onCalendar: Bool = true) {
        self.id = id; self.eventKey = eventKey; self.title = title; self.start = start; self.end = end
        self.meetingURL = meetingURL; self.location = location; self.people = people; self.brief = brief
        self.owed = owed; self.onCalendar = onCalendar
    }

    public var hasBrief: Bool { eventKey != nil }

    public func isLive(at now: Date) -> Bool { start <= now && now < end }
}

// MARK: Meeting memory

public struct MeetingTask: Codable, Equatable, Sendable, Hashable {
    public var title: String
    public var due: String?
    public var done: Bool

    public init(title: String, due: String? = nil, done: Bool = false) { self.title = title; self.due = due; self.done = done }

    enum CodingKeys: String, CodingKey { case title, due, done }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        title = try c.decode(String.self, forKey: .title)
        due = try c.decodeIfPresent(String.self, forKey: .due)
        done = try c.decodeIfPresent(Bool.self, forKey: .done) ?? false
    }
}

public struct MeetingMoment: Codable, Equatable, Sendable, Hashable {
    public var at: Date
    public var text: String

    public init(at: Date, text: String) { self.at = at; self.text = text }

    enum CodingKeys: String, CodingKey { case at, text }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        at = try c.timestamp(.at)
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeTimestamp(at, forKey: .at)
        try c.encode(text, forKey: .text)
    }
}

public struct MeetingTranscriptLine: Codable, Equatable, Sendable, Hashable {
    public var at: Date
    public var who: String
    public var text: String

    public init(at: Date, who: String, text: String) { self.at = at; self.who = who; self.text = text }

    enum CodingKeys: String, CodingKey { case at, who, text }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        at = try c.timestamp(.at)
        who = try c.decodeIfPresent(String.self, forKey: .who) ?? ""
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeTimestamp(at, forKey: .at)
        try c.encode(who, forKey: .who)
        try c.encode(text, forKey: .text)
    }
}

/// A meeting the Mac filed: what was said, decided and owed. `archivedReview` is this iPhone's own record of the review
/// it approved for the meeting, linked by `reviewId`; it never travels.
public struct MeetingMemory: Codable, Equatable, Sendable, Identifiable {
    public var ref: String
    public var title: String
    public var start: Date
    public var end: Date?
    public var people: [String]
    public var summary: [String]
    public var decisions: [String]
    public var tasks: [MeetingTask]
    public var moments: [MeetingMoment]
    public var transcript: [MeetingTranscriptLine]
    /// The in-person recording this meeting came from, when it came from this iPhone.
    public var sid: String?
    public var phoneId: String?
    public var reviewId: String?
    public var archivedReview: ArchivedReview?

    public var id: String { ref }

    public init(ref: String, title: String, start: Date, end: Date? = nil, people: [String] = [], summary: [String] = [],
                decisions: [String] = [], tasks: [MeetingTask] = [], moments: [MeetingMoment] = [],
                transcript: [MeetingTranscriptLine] = [], sid: String? = nil, phoneId: String? = nil,
                reviewId: String? = nil, archivedReview: ArchivedReview? = nil) {
        self.ref = ref; self.title = title; self.start = start; self.end = end; self.people = people
        self.summary = summary; self.decisions = decisions; self.tasks = tasks; self.moments = moments
        self.transcript = transcript; self.sid = sid; self.phoneId = phoneId; self.reviewId = reviewId
        self.archivedReview = archivedReview
    }

    enum CodingKeys: String, CodingKey {
        case ref, title, start, end, people, summary, decisions, tasks, moments, transcript, sid
        case phoneId = "phone_id"
        case reviewId = "review_id"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ref = try c.decode(String.self, forKey: .ref)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        start = try c.timestamp(.start)
        end = try c.timestampIfPresent(.end)
        people = try c.decodeIfPresent([String].self, forKey: .people) ?? []
        summary = try c.lines(.summary)
        decisions = try c.lines(.decisions)
        tasks = try c.decodeIfPresent([MeetingTask].self, forKey: .tasks) ?? []
        moments = try c.decodeIfPresent([MeetingMoment].self, forKey: .moments) ?? []
        transcript = try c.decodeIfPresent([MeetingTranscriptLine].self, forKey: .transcript) ?? []
        sid = try c.decodeIfPresent(String.self, forKey: .sid)
        phoneId = try c.decodeIfPresent(String.self, forKey: .phoneId)
        reviewId = try c.decodeIfPresent(String.self, forKey: .reviewId)
        archivedReview = nil
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(ref, forKey: .ref)
        try c.encode(title, forKey: .title)
        try c.encodeTimestamp(start, forKey: .start)
        if let end { try c.encodeTimestamp(end, forKey: .end) }
        try c.encode(people, forKey: .people)
        try c.encode(summary, forKey: .summary)
        try c.encode(decisions, forKey: .decisions)
        try c.encode(tasks, forKey: .tasks)
        try c.encode(moments, forKey: .moments)
        try c.encode(transcript, forKey: .transcript)
        try c.encodeIfPresent(sid, forKey: .sid)
        try c.encodeIfPresent(phoneId, forKey: .phoneId)
        try c.encodeIfPresent(reviewId, forKey: .reviewId)
    }
}

/// A review this iPhone approved, kept after Hereby Relay lets it go so it never vanishes from the phone.
public struct ArchivedReview: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var meeting: ReviewMeeting
    public var questions: [ReviewQuestion]
    public var tasks: [ReviewAnswerPayload.TaskAnswer]
    /// Keyed by question id.
    public var answers: [String: String]
    public var notes: String
    public var approvedAt: Date

    public init(id: String, meeting: ReviewMeeting, questions: [ReviewQuestion] = [],
                tasks: [ReviewAnswerPayload.TaskAnswer], answers: [String: String] = [:], notes: String = "",
                approvedAt: Date) {
        self.id = id; self.meeting = meeting; self.questions = questions; self.tasks = tasks; self.answers = answers
        self.notes = notes; self.approvedAt = approvedAt
    }

    public init(review: PendingReview, answer: ReviewAnswerPayload, at: Date) {
        self.init(id: review.id, meeting: review.review.meeting, questions: review.review.questions, tasks: answer.tasks,
                  answers: answer.answers, notes: answer.notes, approvedAt: at)
    }

    /// The tasks the person kept.
    public var kept: [ReviewAnswerPayload.TaskAnswer] { tasks.filter(\.keep) }

    enum CodingKeys: String, CodingKey {
        case id, meeting, questions, tasks, answers, notes
        case approvedAt = "approved_at"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        meeting = try c.decode(ReviewMeeting.self, forKey: .meeting)
        questions = try c.decodeIfPresent([ReviewQuestion].self, forKey: .questions) ?? []
        tasks = try c.decodeIfPresent([ReviewAnswerPayload.TaskAnswer].self, forKey: .tasks) ?? []
        answers = try c.decodeIfPresent([String: String].self, forKey: .answers) ?? [:]
        notes = try c.decodeIfPresent(String.self, forKey: .notes) ?? ""
        approvedAt = try c.timestamp(.approvedAt)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(meeting, forKey: .meeting)
        try c.encode(questions, forKey: .questions)
        try c.encode(tasks, forKey: .tasks)
        try c.encode(answers, forKey: .answers)
        try c.encode(notes, forKey: .notes)
        try c.encodeTimestamp(approvedAt, forKey: .approvedAt)
    }
}

/// One thing the phone remembers, from any source, for lists and search results.
public struct MemoryItem: Equatable, Sendable, Identifiable, Hashable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        /// A meeting the Mac filed (`MeetingMemory.ref`).
        case meeting
        /// A review approved on this iPhone (`ArchivedReview.id`).
        case review
        /// An in-person recording on this iPhone (`LocalRecording.id`).
        case recording
    }

    public var kind: Kind
    public var itemId: String
    public var title: String
    public var date: Date
    public var people: [String]

    public var id: String { "\(kind.rawValue):\(itemId)" }

    public init(kind: Kind, itemId: String, title: String, date: Date, people: [String] = []) {
        self.kind = kind; self.itemId = itemId; self.title = title; self.date = date; self.people = people
    }
}

/// A search result: the item and the words around the match, with the matching words marked.
public struct MemoryHit: Equatable, Sendable, Identifiable, Hashable {
    public struct Part: Equatable, Sendable, Hashable {
        public var text: String
        public var isMatch: Bool

        public init(text: String, isMatch: Bool) { self.text = text; self.isMatch = isMatch }
    }

    public var item: MemoryItem
    public var parts: [Part]
    /// bm25, lower is better.
    public var rank: Double

    public var id: String { item.id }
    /// The excerpt as plain text.
    public var snippet: String { parts.map(\.text).joined() }

    public init(item: MemoryItem, parts: [Part], rank: Double) { self.item = item; self.parts = parts; self.rank = rank }
}

// MARK: Drops

/// What one drop holds once opened. The wire form is flat: `{"type":"feed", "v":1, "at":…, "upcoming":[…]}`,
/// `{"type":"meeting", "ref":…, …}`, `{"type":"gone", "ref":…}`. A nested `{"type":"feed","feed":{…}}` reads the same.
public enum DropPayload: Codable, Equatable, Sendable {
    case feed(Feed)
    case meeting(MeetingMemory)
    /// The meeting under `ref` was removed on the Mac. An empty `ref` means whatever this drop id held.
    case gone(ref: String)

    public struct Unknown: Error, Equatable { public let type: String }

    enum CodingKeys: String, CodingKey { case type, feed, meeting, ref, key }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        switch type {
        case "feed":
            self = .feed(c.contains(.feed) ? try c.decode(Feed.self, forKey: .feed) : try Feed(from: decoder))
        case "meeting":
            self = .meeting(c.contains(.meeting) ? try c.decode(MeetingMemory.self, forKey: .meeting)
                                                 : try MeetingMemory(from: decoder))
        case "gone":
            self = .gone(ref: try c.decodeIfPresent(String.self, forKey: .ref)
                         ?? c.decodeIfPresent(String.self, forKey: .key) ?? "")
        default:
            throw Unknown(type: type)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .feed(let feed):
            try c.encode("feed", forKey: .type)
            try feed.encode(to: encoder)
        case .meeting(let meeting):
            try c.encode("meeting", forKey: .type)
            try meeting.encode(to: encoder)
        case .gone(let ref):
            try c.encode("gone", forKey: .type)
            try c.encode(ref, forKey: .ref)
        }
    }
}

/// One drop as Hereby Relay lists it: still sealed.
public struct DropEnvelope: Codable, Equatable, Sendable {
    public var id: String
    public var seq: Int64
    public var dropBox: SealedBox
    public var updatedAt: Date

    public init(id: String, seq: Int64, dropBox: SealedBox, updatedAt: Date) {
        self.id = id; self.seq = seq; self.dropBox = dropBox; self.updatedAt = updatedAt
    }

    enum CodingKeys: String, CodingKey {
        case id, seq
        case dropBox = "drop_box"
        case updatedAt = "updated_at"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        seq = try c.decode(Int64.self, forKey: .seq)
        dropBox = try c.decode(SealedBox.self, forKey: .dropBox)
        updatedAt = try c.timestampIfPresent(.updatedAt) ?? Date(timeIntervalSince1970: 0)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(seq, forKey: .seq)
        try c.encode(dropBox, forKey: .dropBox)
        try c.encodeTimestamp(updatedAt, forKey: .updatedAt)
    }
}

public struct DropsPage: Codable, Equatable, Sendable {
    public var drops: [DropEnvelope]
    public var more: Bool

    public init(drops: [DropEnvelope], more: Bool) { self.drops = drops; self.more = more }

    enum CodingKeys: String, CodingKey { case drops, more }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        drops = try c.decodeIfPresent([DropEnvelope].self, forKey: .drops) ?? []
        more = try c.decodeIfPresent(Bool.self, forKey: .more) ?? false
    }
}

/// A drop this iPhone opened.
public typealias OpenedDrop = (id: String, seq: Int64, payload: DropPayload)

// MARK: Live help

public enum AskKind: String, Codable, Sendable, CaseIterable {
    /// What to say next.
    case say
    /// What was said so far.
    case recap
    /// The questions the others asked.
    case asked
    /// The numbers said, to check them.
    case check
    /// A free question about this meeting.
    case ask
    /// A question about earlier meetings.
    case past
    /// Asks the Mac to drop everything again.
    case backfill
}

public struct AskLine: Codable, Equatable, Sendable {
    public var at: String
    public var speaker: String
    public var text: String

    public init(at: String, speaker: String, text: String) { self.at = at; self.speaker = speaker; self.text = text }
}

/// What the iPhone asks the Mac, sealed with the sync secret (kind `ask`).
public struct PhoneAsk: Codable, Equatable, Sendable {
    public var v: Int
    public var kind: AskKind
    public var question: String
    /// The recording asking, when one is running.
    public var sid: String?
    /// The Mac's key for the meeting, so the Mac reads its brief.
    public var key: String?
    /// The last lines heard, newest last.
    public var lines: [AskLine]

    public init(v: Int = 1, kind: AskKind, question: String = "", sid: String? = nil, key: String? = nil,
                lines: [AskLine] = []) {
        self.v = v; self.kind = kind; self.question = question; self.sid = sid; self.key = key; self.lines = lines
    }
}

/// One revision of the Mac's answer, sealed with the sync secret (kind `ask-answer`). `text` is the whole answer so far.
public struct AskAnswerPayload: Codable, Equatable, Sendable {
    public var v: Int
    public var text: String
    public var error: String?

    public init(v: Int = 1, text: String, error: String? = nil) { self.v = v; self.text = text; self.error = error }

    enum CodingKeys: String, CodingKey { case v, text, error }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        v = try c.decodeIfPresent(Int.self, forKey: .v) ?? 1
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        error = try c.decodeIfPresent(String.self, forKey: .error)
    }
}

/// One revision as Hereby Relay hands it out: still sealed.
public struct AskAnswerUpdate: Codable, Equatable, Sendable {
    public var rev: Int
    public var answerBox: SealedBox
    public var done: Bool

    public init(rev: Int, answerBox: SealedBox, done: Bool) { self.rev = rev; self.answerBox = answerBox; self.done = done }

    enum CodingKeys: String, CodingKey {
        case rev, done
        case answerBox = "answer_box"
    }
}

// MARK: Times

extension KeyedDecodingContainer {
    func timestamp(_ key: Key) throws -> Date {
        guard let date = try timestampIfPresent(key) else {
            throw DecodingError.keyNotFound(key, .init(codingPath: codingPath, debugDescription: "no time"))
        }
        return date
    }

    func timestampIfPresent(_ key: Key) throws -> Date? {
        guard contains(key), try !decodeNil(forKey: key) else { return nil }
        if let seconds = try? decode(Double.self, forKey: key) { return Date(timeIntervalSince1970: seconds) }
        let text = try decode(String.self, forKey: key)
        guard let date = Timestamp.date(text) ?? Timestamp.local(text) else {
            throw DecodingError.dataCorruptedError(forKey: key, in: self, debugDescription: "not an ISO 8601 time")
        }
        return date
    }

    /// A list of lines, or one paragraph read as one line.
    func lines(_ key: Key) throws -> [String] {
        if let list = try? decodeIfPresent([String].self, forKey: key) { return list }
        if let text = try? decodeIfPresent(String.self, forKey: key), !text.isEmpty { return [text] }
        return []
    }
}

extension Timestamp {
    /// A time with no zone, `2026-12-03T09:00:00`, or a bare day, `2026-12-03`, read in this iPhone's time zone. The
    /// Mac writes these for transcript lines it can't place more exactly.
    static func local(_ text: String) -> Date? {
        let zone = TimeZone.current
        let time = Date.ISO8601FormatStyle(timeZone: zone).year().month().day().dateSeparator(.dash)
            .dateTimeSeparator(.standard).time(includingFractionalSeconds: false)
        if let date = try? time.parse(text) { return date }
        guard text.count == 10 else { return nil }
        return try? Date.ISO8601FormatStyle(timeZone: zone).year().month().day().dateSeparator(.dash).parse(text)
    }
}

extension KeyedEncodingContainer {
    mutating func encodeTimestamp(_ date: Date, forKey key: Key) throws {
        try encode(Timestamp.utc(date), forKey: key)
    }
}
