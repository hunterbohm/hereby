import Foundation
import Testing
@testable import HerebyCore

@Suite struct PairingLinkTests {
    private let secret = Vector.sync

    @Test func aPairingLinkGivesBothAddressesTheCodeAndTheSecret() throws {
        let link = try PairingLink("  hereby://pair?app=https%3A%2F%2Fhereby.sh%2Fapp%2F&relay=https://relay.hereby.sh&code=K7Q2-M9XD#\(secret)\n")
        #expect(link.appURL.absoluteString == "https://hereby.sh/app")
        #expect(link.relayURL.absoluteString == "https://relay.hereby.sh")
        #expect(link.code == "K7Q2-M9XD")
        #expect(link.syncSecret == secret)
    }

    @Test(arguments: ["http://127.0.0.1:8787", "http://localhost:8787"])
    func plainHTTPIsAllowedOnlyOnThisMachine(local: String) throws {
        let link = try PairingLink("hereby://pair?app=\(local)&relay=\(local)&code=abc#\(secret)")
        #expect(link.relayURL.absoluteString == local)
    }

    @Test(arguments: ["http://relay.example", "ftp://relay.example", "relay.example", "https://user@relay.example",
                      "http://127.0.0.1.evil.example"])
    func anyOtherAddressIsRefused(address: String) {
        #expect(throws: PairingLink.Failure.insecureURL("relay")) {
            try PairingLink("hereby://pair?app=https://app.example&relay=\(address)&code=abc#\(secret)")
        }
    }

    @Test func whatIsNotAPairingLinkSaysSo() {
        for text in ["", "https://hereby.sh/pair?code=abc", "hereby://review?code=abc", "K7Q2-M9XD"] {
            #expect(throws: PairingLink.Failure.notAPairingLink) { try PairingLink(text) }
        }
    }

    @Test func eachMissingPartIsNamed() {
        #expect(throws: PairingLink.Failure.missing("code")) {
            try PairingLink("hereby://pair?app=https://a.example&relay=https://r.example&code=#\(secret)")
        }
        #expect(throws: PairingLink.Failure.missing("app")) {
            try PairingLink("hereby://pair?relay=https://r.example&code=abc#\(secret)")
        }
        #expect(throws: PairingLink.Failure.missing("relay")) {
            try PairingLink("hereby://pair?app=https://a.example&code=abc#\(secret)")
        }
    }

    @Test(arguments: ["", "short", String(repeating: "A", count: 44), String(repeating: "+", count: 43)])
    func theSecretMustBe32BytesOfBase64url(fragment: String) {
        #expect(throws: PairingLink.Failure.badSecret) {
            try PairingLink("hereby://pair?app=https://a.example&relay=https://r.example&code=abc#\(fragment)")
        }
    }
}

@Suite struct WireShapeTests {
    private func object<T: Encodable>(_ value: T) throws -> NSDictionary {
        try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? NSDictionary)
    }

    @Test func aReviewReadsWithOrWithoutItsOptionalFields() throws {
        let bare = #"{"meeting":{"title":"Standup","date":"2026-12-01","people":[],"summary":"","project":null},"tasks":[{"id":"a","title":"Ship","detail":"","project":null,"due":null}]}"#
        let review = try JSONDecoder().decode(Review.self, from: Data(bare.utf8))
        #expect(review.questions.isEmpty)
        #expect(review.tasks[0].due == nil && review.meeting.project == nil)
        let open = #"{"meeting":{"title":"Standup","date":"2026-12-01","summary":"s"},"tasks":[],"questions":[{"id":"q","text":"Why?"}]}"#
        #expect(try JSONDecoder().decode(Review.self, from: Data(open.utf8)).questions[0].options.isEmpty)
    }

    @Test func anAnswerHasTheFieldsTheAgentReads() throws {
        var draft = ReviewDraft(review: Vector.review)
        draft.tasks[0].note = "  after lunch "
        draft.answers["q1"] = "Next week"
        draft.notes = "Thanks"
        let sent = try object(draft.payload(for: Vector.review, now: Date(timeIntervalSince1970: 1_796_000_000)))
        #expect(sent == [
            "submitted_at": "2026-11-30T00:53:20Z",
            "tasks": [["id": "t1", "keep": true, "title": "Send the proposal", "due": "2026-12-12", "note": "after lunch"]],
            "answers": ["q1": "Next week"],
            "notes": "Thanks"
        ] as NSDictionary)
    }

    @Test func aTaskWithNoDueDateLeavesTheFieldOut() throws {
        var draft = ReviewDraft(review: Vector.review)
        draft.tasks[0].due = nil
        draft.tasks[0].keep = false
        let task = try #require((try object(draft.payload(for: Vector.review))["tasks"] as? [NSDictionary])?.first)
        #expect(task["due"] == nil)
        #expect(task["keep"] as? Bool == false)
    }

    @Test func aSessionHasTheFieldsTheMacReads() throws {
        let start = Date(timeIntervalSince1970: 1_796_000_000)
        let recording = LocalRecording(id: Vector.id, title: "Coffee with Dana", startedAt: start,
                                       endedAt: start.addingTimeInterval(95), duration: 90.4, notes: "- deposit",
                                       marks: [SessionMark(t: 12.5, at: "2026-11-30T00:53:32Z", note: "")],
                                       lines: [SessionLine(t0: 1, t1: 4.5, text: "The deposit is 25 percent.")],
                                       sync: .pendingSync)
        #expect(try object(recording.payload) == [
            "v": 1, "sid": Vector.id, "title": "Coffee with Dana", "started_at": "2026-11-30T00:53:20Z",
            "ended_at": "2026-11-30T00:54:55Z", "duration_s": 90, "source": "iphone", "notes": "- deposit",
            "marks": [["t": 12.5, "at": "2026-11-30T00:53:32Z", "note": ""]],
            "lines": [["t0": 1, "t1": 4.5, "speaker": "room", "text": "The deposit is 25 percent."]]
        ] as NSDictionary)
    }

    @Test func anInboxItemReadsTheServersTimestamp() throws {
        let json = #"{"id":"\#(Vector.id)","review_box":{"iv":"a","ct":"b"},"key_box":{"iv":"c","ct":"d"},"created_at":"2026-12-06T18:04:09.250Z"}"#
        let item = try JSONDecoder().decode(InboxItem.self, from: Data(json.utf8))
        #expect(item.keyBox == SealedBox(iv: "c", ct: "d"))
        #expect(abs(item.createdAt.timeIntervalSince1970 - 1_796_580_249.25) < 0.01)
        #expect(Timestamp.date("2026-12-06T18:04:09Z") != nil)
        #expect(Timestamp.date("yesterday") == nil)
    }
}

@Suite struct ReviewDraftTests {
    private let review = Review(
        meeting: ReviewMeeting(title: "Kickoff", date: "2026-12-01"),
        tasks: [ReviewTask(id: "a", title: "Draft the brief"), ReviewTask(id: "b", title: "Book the room", due: "2026-12-09")],
        questions: [ReviewQuestion(id: "pick", text: "Which?", options: ["Red", "Blue"]), ReviewQuestion(id: "free", text: "Why?")])

    @Test func everyTaskStartsKeptWithItsProposedTitleAndDate() {
        let draft = ReviewDraft(review: review)
        #expect(draft.keptCount == 2 && draft.droppedCount == 0)
        #expect(draft.tasks.map(\.title) == ["Draft the brief", "Book the room"])
        #expect(draft.tasks.map(\.due) == [nil, "2026-12-09"])
    }

    @Test func aClearedTitleFallsBackAndSpacesCollapse() {
        var draft = ReviewDraft(review: review)
        draft.tasks[0].title = "   "
        draft.tasks[1].title = " Book   the\nbig room "
        draft.tasks[1].keep = false
        let sent = draft.payload(for: review)
        #expect(sent.tasks.map(\.title) == ["Draft the brief", "Book the big room"])
        #expect(draft.keptCount == 1 && draft.droppedCount == 1)
    }

    @Test func onlyRealAnswersAndRealDatesAreSent() {
        var draft = ReviewDraft(review: review)
        draft.answers = ["pick": "Green", "free": "   ", "ghost": "x"]
        draft.tasks[1].due = "2026-02-30"
        var sent = draft.payload(for: review)
        #expect(sent.answers.isEmpty)
        #expect(sent.tasks[1].due == nil)
        draft.answers = ["pick": "Blue", "free": " because "]
        sent = draft.payload(for: review)
        #expect(sent.answers == ["pick": "Blue", "free": "because"])
    }

    @Test func longTextIsCutToWhatTheReaderAccepts() {
        var draft = ReviewDraft(review: review)
        draft.notes = String(repeating: "é", count: ReviewDraft.maxText + 10)
        draft.tasks[0].note = String(repeating: "n", count: ReviewDraft.maxText + 1)
        let sent = draft.payload(for: review)
        #expect(sent.notes.unicodeScalars.count == ReviewDraft.maxText)
        #expect(sent.tasks[0].note.count == ReviewDraft.maxText)
    }

    @Test func aDayStampRoundTripsAndRefusesDatesThatDoNotExist() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Pacific/Auckland"))
        let date = try #require(DayStamp.date("2026-12-09", calendar: calendar))
        #expect(DayStamp.string(date, calendar: calendar) == "2026-12-09")
        for bad in ["2026-13-01", "2026-02-30", "26-1-1", "tomorrow", ""] {
            #expect(DayStamp.date(bad, calendar: calendar) == nil)
        }
    }

    @Test(arguments: [Calendar.Identifier.gregorian, .buddhist, .japanese, .islamicUmmAlQura])
    func aDayStampIsGregorianWhicheverCalendarTheIPhoneShows(_ identifier: Calendar.Identifier) throws {
        var calendar = Calendar(identifier: identifier)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Chicago"))
        // Noon on 12 December 2026 in Chicago.
        let picked = Date(timeIntervalSince1970: 1_797_098_400)
        #expect(DayStamp.string(picked, calendar: calendar) == "2026-12-12")
        #expect(DayStamp.date("2026-12-12", calendar: calendar) == picked)
    }
}
