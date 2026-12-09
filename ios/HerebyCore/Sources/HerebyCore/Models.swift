import Foundation

public struct SealedBox: Codable, Equatable, Sendable {
    public let iv: String
    public let ct: String

    public init(iv: String, ct: String) { self.iv = iv; self.ct = ct }
}

/// A review's own secret, sealed with the sync secret (kind `review-key`, id the review's id), so a paired iPhone opens
/// reviews without the link that carried the secret to the browser.
public struct WrappedReviewKey: Codable, Equatable, Sendable {
    public let secret: String

    public init(secret: String) { self.secret = secret }
}

// MARK: Review

public struct ReviewMeeting: Codable, Equatable, Sendable {
    public var title: String
    public var date: String
    public var people: [String]
    public var project: String?
    public var summary: String

    public init(title: String, date: String, people: [String] = [], project: String? = nil, summary: String = "") {
        self.title = title; self.date = date; self.people = people; self.project = project; self.summary = summary
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        title = try c.decode(String.self, forKey: .title)
        date = try c.decode(String.self, forKey: .date)
        people = try c.decodeIfPresent([String].self, forKey: .people) ?? []
        project = try c.decodeIfPresent(String.self, forKey: .project)
        summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
    }
}

public struct ReviewTask: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var title: String
    public var detail: String?
    public var due: String?
    public var project: String?

    public init(id: String, title: String, detail: String? = nil, due: String? = nil, project: String? = nil) {
        self.id = id; self.title = title; self.detail = detail; self.due = due; self.project = project
    }
}

public struct ReviewQuestion: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var text: String
    /// Empty for a question answered in free text.
    public var options: [String]

    public init(id: String, text: String, options: [String] = []) {
        self.id = id; self.text = text; self.options = options
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        text = try c.decode(String.self, forKey: .text)
        options = try c.decodeIfPresent([String].self, forKey: .options) ?? []
    }
}

public struct Review: Codable, Equatable, Sendable {
    public var meeting: ReviewMeeting
    public var tasks: [ReviewTask]
    public var questions: [ReviewQuestion]

    public init(meeting: ReviewMeeting, tasks: [ReviewTask], questions: [ReviewQuestion] = []) {
        self.meeting = meeting; self.tasks = tasks; self.questions = questions
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        meeting = try c.decode(ReviewMeeting.self, forKey: .meeting)
        tasks = try c.decode([ReviewTask].self, forKey: .tasks)
        questions = try c.decodeIfPresent([ReviewQuestion].self, forKey: .questions) ?? []
    }
}

/// The decisions as data, the shape `hereby-review/src/relay.ts:openAnswer` accepts beside the web form's fields.
public struct ReviewAnswerPayload: Codable, Equatable, Sendable {
    public struct TaskAnswer: Codable, Equatable, Sendable {
        public var id: String
        public var keep: Bool
        public var title: String
        public var due: String?
        public var note: String

        public init(id: String, keep: Bool, title: String, due: String? = nil, note: String = "") {
            self.id = id; self.keep = keep; self.title = title; self.due = due; self.note = note
        }
    }

    public var submittedAt: String
    public var tasks: [TaskAnswer]
    public var answers: [String: String]
    public var notes: String

    public init(submittedAt: String, tasks: [TaskAnswer], answers: [String: String], notes: String) {
        self.submittedAt = submittedAt; self.tasks = tasks; self.answers = answers; self.notes = notes
    }

    enum CodingKeys: String, CodingKey {
        case submittedAt = "submitted_at"
        case tasks, answers, notes
    }
}

// MARK: In-person session

public struct SessionMark: Codable, Equatable, Sendable {
    /// Seconds into the recording.
    public var t: Double
    public var at: String
    public var note: String

    public init(t: Double, at: String, note: String = "") { self.t = t; self.at = at; self.note = note }
}

public struct SessionLine: Codable, Equatable, Sendable {
    public var t0: Double
    public var t1: Double
    public var speaker: String
    public var text: String

    public init(t0: Double, t1: Double, speaker: String = "room", text: String) {
        self.t0 = t0; self.t1 = t1; self.speaker = speaker; self.text = text
    }
}

/// What the iPhone sends the Mac for one in-person recording, sealed with the sync secret (kind `session`, id `sid`).
public struct InPersonSessionPayload: Codable, Equatable, Sendable {
    public var v: Int
    public var sid: String
    public var title: String
    public var startedAt: String
    public var endedAt: String
    public var durationS: Double
    public var source: String
    public var notes: String
    public var marks: [SessionMark]
    public var lines: [SessionLine]

    public init(sid: String, title: String, startedAt: String, endedAt: String, durationS: Double, notes: String,
                marks: [SessionMark], lines: [SessionLine]) {
        v = 1; source = "iphone"
        self.sid = sid; self.title = title; self.startedAt = startedAt; self.endedAt = endedAt
        self.durationS = durationS; self.notes = notes; self.marks = marks; self.lines = lines
    }

    enum CodingKeys: String, CodingKey {
        case v, sid, title, source, notes, marks, lines
        case startedAt = "started_at"
        case endedAt = "ended_at"
        case durationS = "duration_s"
    }
}

// MARK: Pairing

/// `hereby://pair?app=<URL>&relay=<URL>&code=<CLAIM_CODE>#<SYNC_SECRET>`. The fragment never reaches a server.
public struct PairingLink: Equatable, Sendable {
    public enum Failure: Error, Equatable {
        case notAPairingLink
        case missing(String)
        case insecureURL(String)
        case badSecret
    }

    public let appURL: URL
    public let relayURL: URL
    public let code: String
    public let syncSecret: String

    public init(_ text: String) throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parts = URLComponents(string: trimmed), parts.scheme?.lowercased() == "hereby",
              parts.host?.lowercased() == "pair" else { throw Failure.notAPairingLink }
        func value(_ name: String) throws -> String {
            guard let found = parts.queryItems?.first(where: { $0.name == name })?.value, !found.isEmpty else {
                throw Failure.missing(name)
            }
            return found
        }
        appURL = try Self.endpoint(try value("app"), name: "app")
        relayURL = try Self.endpoint(try value("relay"), name: "relay")
        code = try value("code")
        guard let secret = parts.fragment, secret.count == 43, (try? HerebyBox.unb64u(secret))?.count == 32 else {
            throw Failure.badSecret
        }
        syncSecret = secret
    }

    /// HTTPS anywhere, or plain HTTP on this machine for local testing. A trailing slash is dropped so paths join cleanly.
    private static func endpoint(_ text: String, name: String) throws -> URL {
        guard var parts = URLComponents(string: text), let scheme = parts.scheme?.lowercased(),
              let host = parts.host?.lowercased(), !host.isEmpty else { throw Failure.insecureURL(name) }
        let loopback = scheme == "http" && (host == "127.0.0.1" || host == "localhost")
        guard scheme == "https" || loopback, parts.user == nil, parts.query == nil, parts.fragment == nil else {
            throw Failure.insecureURL(name)
        }
        while parts.path.hasSuffix("/") { parts.path.removeLast() }
        guard let url = parts.url else { throw Failure.insecureURL(name) }
        return url
    }
}

/// What this iPhone keeps after it claims a pairing code. It lives in the Keychain and nowhere else.
public struct Pairing: Codable, Equatable, Sendable {
    public let appURL: URL
    public let relayURL: URL
    public let deviceId: String
    public let deviceToken: String
    public let syncSecret: String
    public let scope: String

    public init(appURL: URL, relayURL: URL, deviceId: String, deviceToken: String, syncSecret: String, scope: String) {
        self.appURL = appURL; self.relayURL = relayURL; self.deviceId = deviceId
        self.deviceToken = deviceToken; self.syncSecret = syncSecret; self.scope = scope
    }
}

// MARK: Inbox

public struct InboxItem: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let reviewBox: SealedBox
    public let keyBox: SealedBox
    public let createdAt: Date

    public init(id: String, reviewBox: SealedBox, keyBox: SealedBox, createdAt: Date) {
        self.id = id; self.reviewBox = reviewBox; self.keyBox = keyBox; self.createdAt = createdAt
    }

    enum CodingKeys: String, CodingKey {
        case id
        case reviewBox = "review_box"
        case keyBox = "key_box"
        case createdAt = "created_at"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        reviewBox = try c.decode(SealedBox.self, forKey: .reviewBox)
        keyBox = try c.decode(SealedBox.self, forKey: .keyBox)
        let text = try c.decode(String.self, forKey: .createdAt)
        guard let date = Timestamp.date(text) else {
            throw DecodingError.dataCorruptedError(forKey: .createdAt, in: c, debugDescription: "not an ISO 8601 time")
        }
        createdAt = date
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(reviewBox, forKey: .reviewBox)
        try c.encode(keyBox, forKey: .keyBox)
        try c.encode(Timestamp.utc(createdAt), forKey: .createdAt)
    }
}

/// A review this iPhone opened, with the secret that seals its answer.
public struct PendingReview: Equatable, Sendable, Identifiable {
    public let id: String
    public let secret: String
    public let review: Review
    public let createdAt: Date

    public init(id: String, secret: String, review: Review, createdAt: Date) {
        self.id = id; self.secret = secret; self.review = review; self.createdAt = createdAt
    }
}

// MARK: Time on the wire

public enum Timestamp {
    /// ISO 8601 in UTC with whole seconds, `2026-12-06T18:04:09Z`, the form `submitted_at` takes.
    public static func utc(_ date: Date) -> String {
        date.formatted(Date.ISO8601FormatStyle(timeZone: .gmt))
    }

    /// Reads ISO 8601 with or without fractional seconds. A server's JSON dates carry milliseconds.
    public static func date(_ text: String) -> Date? {
        (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text))
            ?? (try? Date.ISO8601FormatStyle().parse(text))
    }
}
