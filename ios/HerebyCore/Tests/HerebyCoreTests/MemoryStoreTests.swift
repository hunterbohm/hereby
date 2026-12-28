import Foundation
import Testing
@testable import HerebyCore

@Suite struct MemoryStoreTests {
    private let folder = temporaryDirectory()
    private let now = Date(timeIntervalSince1970: 1_796_580_000)

    private func meeting(_ ref: String, _ title: String, daysAgo: Double, summary: [String], people: [String] = ["Dana Ruiz"],
                         reviewId: String? = nil, transcript: [String] = []) -> MeetingMemory {
        let start = now.addingTimeInterval(-daysAgo * 86400)
        return MeetingMemory(ref: ref, title: title, start: start, end: start.addingTimeInterval(1800), people: people,
                             summary: summary, decisions: ["Ship it"], tasks: [MeetingTask(title: "Send the deck")],
                             moments: [MeetingMoment(at: start, text: "Big moment")],
                             transcript: transcript.map { MeetingTranscriptLine(at: start, who: "Dana", text: $0) },
                             reviewId: reviewId)
    }

    private var feed: Feed {
        Feed(at: now, upcoming: [UpcomingBrief(key: "k1", title: "Design review", start: now, end: now.addingTimeInterval(1800))])
    }

    private var pending: PendingReview {
        PendingReview(id: "r1", secret: Vector.secret,
                      review: Review(meeting: ReviewMeeting(title: "Pricing check-in", date: "2026-12-05", people: ["Alex Chen"],
                                                            summary: "Kept the middle plan as the default."),
                                     tasks: [ReviewTask(id: "t1", title: "Send the comparison table"),
                                             ReviewTask(id: "t2", title: "Ask billing about discounts")],
                                     questions: [ReviewQuestion(id: "q1", text: "Anything for Friday?")]),
                      createdAt: now)
    }

    private var answer: ReviewAnswerPayload {
        ReviewAnswerPayload(submittedAt: "2026-12-06T18:00:00Z",
                            tasks: [.init(id: "t1", keep: true, title: "Send the comparison table"),
                                    .init(id: "t2", keep: false, title: "Ask billing about discounts")],
                            answers: ["q1": "The annual pricing sheet"], notes: "Quarterly invoicing")
    }

    @Test func dropsApplyInOneGoAndAdvanceTheCursor() async throws {
        let store = try MemoryStore(directory: folder)
        #expect(await store.cursor() == 0)
        #expect(await store.cachedFeed() == nil)
        try await store.apply(drops: [("d-feed", 3, .feed(feed)),
                                      ("d-m1", 4, .meeting(meeting("m1", "Roadmap sync", daysAgo: 3, summary: ["Beta moves"]))),
                                      ("d-m2", 5, .meeting(meeting("m2", "Venue walk", daysAgo: 1, summary: ["Loading dock"])))],
                              maxSeq: 7, now: now)
        #expect(await store.cursor() == 7)
        #expect(await store.cachedFeed() == feed)
        #expect(await store.lastDropSyncAt() == now)
        #expect(await store.recentMeetings(limit: 10).map(\.ref) == ["m2", "m1"])
        #expect(await store.recentMeetings(limit: 1).map(\.ref) == ["m2"])

        try await store.apply(drops: [("d-m1", 8, .gone(ref: "m1"))], maxSeq: 8, now: now)
        #expect(await store.recentMeetings(limit: 10).map(\.ref) == ["m2"])
        #expect(await store.meeting(ref: "m1") == nil)
        #expect(await store.search("Beta").isEmpty)
        // A tombstone without a ref removes whatever its drop id held, and the cursor never moves back.
        try await store.apply(drops: [("d-m2", 9, .gone(ref: ""))], maxSeq: 2, now: now)
        #expect(await store.recentMeetings(limit: 10).isEmpty)
        #expect(await store.cursor() == 9)
    }

    @Test func aMeetingDroppedAgainReplacesItself() async throws {
        let store = try MemoryStore(directory: folder)
        try await store.apply(drops: [("d1", 1, .meeting(meeting("m1", "Roadmap", daysAgo: 1, summary: ["first draft"])))],
                              maxSeq: 1, now: now)
        try await store.apply(drops: [("d1", 2, .meeting(meeting("m1", "Roadmap sync", daysAgo: 1, summary: ["final notes"])))],
                              maxSeq: 2, now: now)
        #expect(await store.recentMeetings().map(\.title) == ["Roadmap sync"])
        #expect(await store.search("draft").isEmpty)
        #expect(await store.search("final").map(\.item.itemId) == ["m1"])
    }

    @Test func eachMeetingIsFoundOnceHoweverItsDropsArrive() async throws {
        let store = try MemoryStore(directory: folder)
        let roadmap = DropPayload.meeting(meeting("m1", "Roadmap", daysAgo: 1, summary: ["beta"]))
        try await store.apply(drops: [("d1", 1, roadmap)], maxSeq: 1, now: now)
        // Sent again unchanged, then under another drop id, then that drop id moves to another meeting.
        try await store.apply(drops: [("d1", 2, roadmap)], maxSeq: 2, now: now)
        #expect(await store.cursor() == 2)
        #expect(await store.search("beta").map(\.item.itemId) == ["m1"])
        try await store.apply(drops: [("d2", 3, roadmap)], maxSeq: 3, now: now)
        #expect(await store.search("beta").map(\.item.itemId) == ["m1"])
        try await store.apply(drops: [("d2", 4, .meeting(meeting("m2", "Venue", daysAgo: 1, summary: ["dock"])))], maxSeq: 4, now: now)
        #expect(await store.recentMeetings().map(\.ref) == ["m2"])
        #expect(await store.search("beta").isEmpty)
        #expect(await store.search("dock").map(\.item.itemId) == ["m2"])
    }

    @Test func anApprovedReviewIsKeptLinkedAndSearchable() async throws {
        let store = try MemoryStore(directory: folder)
        try await store.archive(ArchivedReview(review: pending, answer: answer, at: now))
        let archived = try #require(await store.archivedReviews().first)
        #expect(archived.id == "r1" && archived.kept.map(\.id) == ["t1"] && archived.approvedAt == now)
        #expect(archived.answers == ["q1": "The annual pricing sheet"] && archived.questions.map(\.id) == ["q1"])
        #expect(await store.search("annual").map(\.item) == [MemoryItem(kind: .review, itemId: "r1", title: "Pricing check-in",
                                                                          date: now, people: ["Alex Chen"])])
        #expect(await store.search("discounts").isEmpty, "a dropped task is not what was decided")
        #expect(await store.recentItems().map(\.id) == ["review:r1"])

        try await store.apply(drops: [("d1", 1, .meeting(meeting("m1", "Pricing check-in", daysAgo: 1, summary: ["Plans"], reviewId: "r1")))],
                              maxSeq: 1, now: now)
        #expect(await store.meeting(ref: "m1")?.archivedReview == archived)
        #expect(await store.recentMeetings().first?.archivedReview?.id == "r1")
        #expect(await store.recentItems().map(\.id) == ["meeting:m1"], "the filed meeting covers its review")
    }

    @Test func syncingRecordingsAgainIndexesOnlyWhatChanged() async throws {
        let store = try MemoryStore(directory: folder)
        func recording(_ id: String, _ title: String, _ notes: String) -> LocalRecording {
            LocalRecording(id: id, title: title, startedAt: now, notes: notes)
        }
        try await store.syncRecordings([recording("rec1", "Coffee", "deposit"), recording("rec2", "Walk", "loading dock")])
        try await store.syncRecordings([recording("rec1", "Coffee", "deposit"), recording("rec2", "Walk", "back entrance")])
        #expect(await store.search("deposit").map(\.item.itemId) == ["rec1"])
        #expect(await store.search("dock").isEmpty)
        #expect(await store.search("entrance").map(\.item.itemId) == ["rec2"])
        try await store.syncRecordings([recording("rec1", "Lunch", "deposit"), recording("rec2", "Walk", "back entrance")])
        #expect(await store.search("lunch").map(\.item.title) == ["Lunch"])
        #expect(await store.search("coffee").isEmpty)
        #expect(await store.recentItems().count == 2)
    }

    @Test func recordingsAreIndexedAndRemoved() async throws {
        let store = try MemoryStore(directory: folder)
        let coffee = LocalRecording(id: "rec1", title: "Coffee with Dana", startedAt: now, notes: "- deposit is 25% up front",
                                    lines: [SessionLine(t0: 0, t1: 2, text: "We re-quote if the scope changes.")])
        try await store.index(recording: coffee)
        #expect(await store.search("re-quote").map(\.item.kind) == [.recording])
        #expect(await store.search("25%").map(\.item.itemId) == ["rec1"])
        try await store.syncRecordings([LocalRecording(id: "rec2", title: "Site walkthrough", startedAt: now, notes: "loading dock")])
        #expect(await store.search("deposit").isEmpty)
        #expect(await store.search("dock").map(\.item.itemId) == ["rec2"])
        try await store.removeRecording(id: "rec2")
        #expect(await store.search("dock").isEmpty)
        #expect(await store.recentItems().isEmpty)
    }

    @Test func theListShowsEachItemWithItsOwnPeople() async throws {
        let store = try MemoryStore(directory: folder)
        try await store.archive(ArchivedReview(review: pending, answer: answer, at: now))
        try await store.index(recording: LocalRecording(id: "rec1", title: "Coffee", startedAt: now.addingTimeInterval(-3600)))
        try await store.apply(drops: [
            ("d1", 1, .meeting(meeting("m1", "Roadmap", daysAgo: 1, summary: [], people: ["Dana Ruiz", "Sam O'Brien"]))),
            ("d2", 2, .meeting(meeting("m2", "Venue walk", daysAgo: 2, summary: [], people: []))),
        ], maxSeq: 2, now: now)
        #expect(await store.recentItems().map(\.people) == [["Alex Chen"], [], ["Dana Ruiz", "Sam O'Brien"], []])
        #expect(await store.recentItems(limit: 1).map(\.people) == [["Alex Chen"]])
    }

    @Test func searchIsSafeForAnyTextMatchesPrefixesAndRanksTitlesFirst() async throws {
        let store = try MemoryStore(directory: folder)
        try await store.apply(drops: [
            ("d1", 1, .meeting(meeting("m1", "Budget review", daysAgo: 2, summary: ["Numbers for the quarter"]))),
            ("d2", 2, .meeting(meeting("m2", "Hiring sync", daysAgo: 1, summary: ["The budget came up once"],
                                       people: ["Sam O'Brien"], transcript: ["We need C++ skills", "Growth is 25% this year"]))),
        ], maxSeq: 2, now: now)
        for weird in ["", "   ", "\"", "'", "C++", "O'Brien", "25%", "AND", "OR NOT", "NEAR(", "*", "-", "^title", "\"unclosed", "😀"] {
            _ = await store.search(weird)
        }
        #expect(await store.search("budget").map(\.item.itemId) == ["m1", "m2"], "a title match outranks a body match")
        #expect(await store.search("bud").map(\.item.itemId).sorted() == ["m1", "m2"], "as-you-type prefix")
        #expect(await store.search("O'Brien").map(\.item.itemId) == ["m2"])
        #expect(await store.search("C++").map(\.item.itemId).contains("m2"))
        #expect(await store.search("25%").map(\.item.itemId) == ["m2"])
        #expect(await store.search("hiring budget").map(\.item.itemId) == ["m2"], "every word must match")
        #expect(await store.search("").isEmpty)
        #expect(await store.search("\"").isEmpty)
        let hit = try #require(await store.search("quarter").first)
        #expect(hit.parts.contains(MemoryHit.Part(text: "quarter", isMatch: true)))
        #expect(hit.snippet.contains("Numbers for the quarter") && hit.item.date == now.addingTimeInterval(-2 * 86400))
        #expect(hit.item.people == ["Dana Ruiz"])
    }

    @Test func questionSearchDropsFillerWordsAndMatchesOfflineFacts() async throws {
        let store = try MemoryStore(directory: folder)
        try await store.apply(drops: [
            ("d1", 1, .meeting(meeting("m1", "Coffee with Dana", daysAgo: 1, summary: ["Deposit is 25% up front."]))),
            ("d2", 2, .meeting(meeting("m2", "Hiring sync", daysAgo: 2, summary: ["Opened two frontend roles."]))),
        ], maxSeq: 2, now: now)
        #expect(await store.search("What was the deposit?").isEmpty, "strict search still requires every word")
        #expect(await store.searchQuestion("What was the deposit?").map(\.item.itemId) == ["m1"])
        #expect(await store.searchQuestion("Did we agree on a deposit percentage?").map(\.item.itemId) == ["m1"])
        #expect(await store.searchQuestion("???").isEmpty)
    }

    @Test func unicodePrependAndCombiningMarksNeverBreakFTSQueries() async throws {
        let store = try MemoryStore(directory: folder)
        try await store.apply(drops: [
            ("d1", 1, .meeting(meeting("m1", "Café sync with Kim", daysAgo: 1, summary: ["Met Kim \u{0D4E} at the café."]))),
        ], maxSeq: 1, now: now)
        // Malayalam dot reph (Prepend) + quote, and Arabic number sign (Prepend) before ASCII letter.
        #expect(MemoryStore.ftsQuery("kim \u{0D4E}\"") == "\"kim\"* \"\u{0D4E}\"*")
        #expect(await store.search("kim \u{0D4E}\"").map(\.item.itemId) == ["m1"])
        #expect(await store.search("\u{0600}kim").map(\.item.itemId) == ["m1"])
        #expect(await store.search("cafe\u{0301}").map(\.item.itemId) == ["m1"])
        #expect(await store.search("café").map(\.item.itemId) == ["m1"])
    }

    @Test func everythingSurvivesReopening() async throws {
        do {
            let store = try MemoryStore(directory: folder)
            try await store.apply(drops: [("d-feed", 1, .feed(feed)), ("d1", 2, .meeting(meeting("m1", "Roadmap", daysAgo: 1, summary: ["Beta"])))],
                                  maxSeq: 2, now: now)
            try await store.archive(ArchivedReview(review: pending, answer: answer, at: now))
        }
        let reopened = try MemoryStore(directory: folder)
        #expect(await reopened.cursor() == 2)
        #expect(await reopened.cachedFeed() == feed)
        #expect(await reopened.recentMeetings().map(\.ref) == ["m1"])
        #expect(await reopened.archivedReviews().map(\.id) == ["r1"])
        #expect(await reopened.search("beta").map(\.item.itemId) == ["m1"])
    }

    @Test func unpairingForgetsWhatThePairingBroughtButKeepsLocalRecordings() async throws {
        let store = try MemoryStore(directory: folder)
        try await store.apply(drops: [("d-feed", 1, .feed(feed)), ("d1", 2, .meeting(meeting("m1", "Roadmap", daysAgo: 1, summary: ["Beta"])))],
                              maxSeq: 2, now: now)
        try await store.archive(ArchivedReview(review: pending, answer: answer, at: now))
        try await store.index(recording: LocalRecording(id: "rec1", title: "Coffee", startedAt: now, notes: "beta notes"))
        try await store.wipeAll()
        #expect(await store.cursor() == 0)
        #expect(await store.cachedFeed() == nil)
        #expect(await store.lastDropSyncAt() == nil)
        #expect(await store.recentMeetings().isEmpty)
        #expect(await store.archivedReviews().isEmpty)
        #expect(await store.search("beta").map(\.item.id) == ["recording:rec1"])
        #expect(await store.needsBackfill(now: now))
    }

    @Test func backfillIsNeededOnAFreshPairingAfterLongGapsAndUntilARequestLands() async throws {
        let store = try MemoryStore(directory: folder)
        #expect(await store.needsBackfill(now: now), "never synced")
        try await store.apply(drops: [], maxSeq: 0, now: now)
        #expect(await !store.needsBackfill(now: now.addingTimeInterval(24 * 86400)))
        #expect(await store.needsBackfill(now: now.addingTimeInterval(26 * 86400)))
        await store.setNeedsBackfill(true)
        #expect(await store.needsBackfill(now: now))
        await store.setNeedsBackfill(false)
        #expect(await !store.needsBackfill(now: now))
    }

    @Test func theQueryBuilderQuotesEveryWord() {
        #expect(MemoryStore.ftsQuery("C++ O'Brien 25%") == #""C"* "O"* "Brien"* "25"*"#)
        #expect(MemoryStore.ftsQuery("  \"  ") == nil)
        #expect(MemoryStore.parts("a \u{2}b\u{3} c", open: "\u{2}", close: "\u{3}")
                == [.init(text: "a ", isMatch: false), .init(text: "b", isMatch: true), .init(text: " c", isMatch: false)])
    }
}
