import Foundation
import Testing
@testable import HerebyCore

@Suite struct RelayClientTests {
    private let app = URL(string: "https://app.example")!
    private let relay = URL(string: "https://relay.example")!
    private let box = SealedBox(iv: "aXZpdml2aXZpdml2", ct: "Y2lwaGVydGV4dC1hbmQtdGFn")

    @Test func claimingACodeReturnsTheDeviceToken() async throws {
        let transport = FakeTransport(.json(201, #"{"device_id":"dev_9","token":"tok","scope":"iphone"}"#))
        let claim = try await HTTPRelayClient(transport: transport).claim(appURL: app, code: "K7Q2", label: "iPhone")
        #expect(claim == DeviceClaim(deviceId: "dev_9", token: "tok", scope: "iphone"))
        let sent = try #require(transport.sent.first)
        #expect(sent.method == "POST" && sent.url == "https://app.example/v1/devices/claim" && sent.bearer == nil)
        #expect(try sent.json() == ["code": "K7Q2", "label": "iPhone"])
    }

    @Test func theInboxIsReadWithTheDeviceToken() async throws {
        let body = #"{"reviews":[{"id":"\#(Vector.id)","review_box":{"iv":"a","ct":"b"},"key_box":{"iv":"c","ct":"d"},"created_at":"2026-12-06T18:04:09.000Z"}]}"#
        let transport = FakeTransport(.json(200, body))
        let items = try await HTTPRelayClient(transport: transport).inbox(relayURL: relay, deviceToken: "tok")
        #expect(items.map(\.id) == [Vector.id])
        #expect(items[0].reviewBox == SealedBox(iv: "a", ct: "b"))
        #expect(transport.sent == [Sent(method: "GET", url: "https://relay.example/v1/inbox", bearer: "Bearer tok", body: nil)])
    }

    @Test func anAnswerIsTheBareBoxUnderTheReviewsAccessToken() async throws {
        let transport = FakeTransport()
        try await HTTPRelayClient(transport: transport).answer(relayURL: relay, reviewId: Vector.id, access: Vector.access, box: box)
        let sent = try #require(transport.sent.first)
        #expect(sent.method == "POST" && sent.url == "https://relay.example/v1/reviews/\(Vector.id)/answer")
        #expect(sent.bearer == "Bearer \(Vector.access)")
        #expect(try sent.json() == ["iv": box.iv, "ct": box.ct])
    }

    @Test func aSessionIsItsIdAndItsBox() async throws {
        let transport = FakeTransport(.json(201, "{}"))
        try await HTTPRelayClient(transport: transport).uploadSession(relayURL: relay, deviceToken: "tok", id: Vector.id, box: box)
        let sent = try #require(transport.sent.first)
        #expect(sent.method == "POST" && sent.url == "https://relay.example/v1/sessions" && sent.bearer == "Bearer tok")
        #expect(try sent.json() == ["id": Vector.id, "session_box": ["iv": box.iv, "ct": box.ct]])
    }

    @Test func thePushTokenIsSetAndCleared() async throws {
        let transport = FakeTransport(.json(200, "{}"), .json(204, ""))
        let client = HTTPRelayClient(transport: transport)
        try await client.registerPush(relayURL: relay, deviceToken: "tok", apnsToken: "0a1b", environment: .sandbox)
        try await client.unregisterPush(relayURL: relay, deviceToken: "tok")
        #expect(transport.sent.map(\.method) == ["PUT", "DELETE"])
        #expect(transport.sent.map(\.url) == Array(repeating: "https://relay.example/v1/apns-token", count: 2))
        #expect(try transport.sent[0].json() == ["token": "0a1b", "environment": "sandbox"])
        #expect(transport.sent[1].body == nil && transport.sent[1].bearer == "Bearer tok")
    }

    @Test func aRefusalCarriesItsStatusAndCode() async {
        let transport = FakeTransport(.json(404, #"{"error":"not_found"}"#), .json(502, "<html>"))
        let client = HTTPRelayClient(transport: transport)
        await #expect(throws: RelayFailure.refused(status: 404, code: "not_found")) {
            try await client.inbox(relayURL: relay, deviceToken: "tok")
        }
        await #expect(throws: RelayFailure.refused(status: 502, code: "error")) {
            try await client.inbox(relayURL: relay, deviceToken: "tok")
        }
    }

    @Test func noConnectionIsUnreachableAndAnAnswerThatIsNotJSONIsABadResponse() async {
        let client = HTTPRelayClient(transport: FakeTransport(.offline, .json(200, "not json")))
        await #expect { try await client.inbox(relayURL: relay, deviceToken: "tok") } throws: { failure in
            if case RelayFailure.unreachable = failure { true } else { false }
        }
        await #expect(throws: RelayFailure.badResponse) { try await client.inbox(relayURL: relay, deviceToken: "tok") }
    }

    @Test func onlyRefusalsThatWaitingCannotFixArePermanent() {
        #expect(RelayFailure.refused(status: 404, code: "not_found").isPermanent)
        #expect(RelayFailure.refused(status: 413, code: "too_large").isPermanent)
        for status in [401, 403, 408, 429, 500, 503] {
            #expect(!RelayFailure.refused(status: status, code: "x").isPermanent)
        }
        #expect(!RelayFailure.unreachable("offline").isPermanent)
    }
}

/// A relay that keeps what it is sent, for the tests of what the iPhone seals.
private final class FakeRelay: RelayClient, @unchecked Sendable {
    private let lock = NSLock()
    private var state = State()

    struct State {
        var inbox: [InboxItem] = []
        var answers: [(id: String, access: String, box: SealedBox)] = []
        var sessions: [(id: String, token: String, box: SealedBox)] = []
        var refusal: RelayFailure?
        var dropPages: [DropsPage] = []
        var dropAfters: [Int64] = []
        var asks: [(id: String, token: String, box: SealedBox)] = []
        /// Replies to `askAnswer`, in order; `nil` is a 204. Each is built from the ask's id once it is known.
        var answerReplies: [(String) throws -> AskAnswerUpdate?] = []
        var answerAfters: [Int] = []
        var postAskDelay: Duration?
        var askAnswerDelay: Duration?
    }

    var snapshot: State { lock.withLock { state } }
    func set(_ change: (inout State) -> Void) { lock.withLock { change(&state) } }

    private func refuse() throws { if let refusal = snapshot.refusal { throw refusal } }

    func claim(appURL: URL, code: String, label: String) async throws -> DeviceClaim {
        try refuse()
        return DeviceClaim(deviceId: "dev_1", token: "device-token", scope: "iphone")
    }

    func inbox(relayURL: URL, deviceToken: String) async throws -> [InboxItem] {
        try refuse()
        return snapshot.inbox
    }

    func answer(relayURL: URL, reviewId: String, access: String, box: SealedBox) async throws {
        set { $0.answers.append((reviewId, access, box)) }
        try refuse()
    }

    func uploadSession(relayURL: URL, deviceToken: String, id: String, box: SealedBox) async throws {
        set { $0.sessions.append((id, deviceToken, box)) }
        try refuse()
    }

    func registerPush(relayURL: URL, deviceToken: String, apnsToken: String, environment: APNsEnvironment) async throws {}
    func unregisterPush(relayURL: URL, deviceToken: String) async throws {}

    func drops(relayURL: URL, deviceToken: String, after: Int64) async throws -> DropsPage {
        try refuse()
        return lock.withLock {
            state.dropAfters.append(after)
            return state.dropPages.isEmpty ? DropsPage(drops: [], more: false) : state.dropPages.removeFirst()
        }
    }

    func postAsk(relayURL: URL, deviceToken: String, id: String, box: SealedBox) async throws {
        if let delay = snapshot.postAskDelay { try await Task.sleep(for: delay) }
        set { $0.asks.append((id, deviceToken, box)) }
        try refuse()
    }

    func askAnswer(relayURL: URL, deviceToken: String, id: String, after: Int, wait: Int) async throws -> AskAnswerUpdate? {
        if let delay = snapshot.askAnswerDelay { try await Task.sleep(for: delay) }
        let reply: ((String) throws -> AskAnswerUpdate?)? = lock.withLock {
            state.answerAfters.append(after)
            return state.answerReplies.isEmpty ? nil : state.answerReplies.removeFirst()
        }
        guard let reply else {
            try await Task.sleep(for: .milliseconds(5))
            return nil
        }
        return try reply(id)
    }
}

@Suite struct HerebySyncTests {
    private let relay = FakeRelay()
    private var sync: HerebySync { HerebySync(relay: relay) }
    private let pending = PendingReview(id: Vector.id, secret: Vector.secret, review: Vector.review, createdAt: .now)

    @Test func pairingKeepsTheLinksSecretAndTheClaimedToken() async throws {
        let link = try PairingLink("hereby://pair?app=https://app.example&relay=https://relay.example&code=abc#\(Vector.sync)")
        #expect(try await sync.pair(link, label: "iPhone") == Vector.pairing)
    }

    @Test func theInboxOpensWithTheSyncSecretNewestFirstAndSkipsWhatItCannotOpen() async throws {
        let old = Date(timeIntervalSince1970: 1_000)
        let newer = Date(timeIntervalSince1970: 2_000)
        let otherId = HerebyBox.newId()
        let otherKey = try HerebyBox.seal(secret: Vector.sync, kind: "review-key", id: otherId, value: WrappedReviewKey(secret: Vector.secret))
        let otherReview = try HerebyBox.seal(secret: Vector.secret, kind: "review", id: otherId, value: Vector.review)
        let foreign = try HerebyBox.seal(secret: HerebyBox.newSecret(), kind: "review-key", id: Vector.id,
                                         value: WrappedReviewKey(secret: Vector.secret))
        relay.set {
            $0.inbox = [
                InboxItem(id: "unopenable", reviewBox: Vector.reviewBox, keyBox: foreign, createdAt: old),
                InboxItem(id: Vector.id, reviewBox: Vector.reviewBox, keyBox: Vector.keyBox, createdAt: old),
                InboxItem(id: otherId, reviewBox: otherReview, keyBox: otherKey, createdAt: newer)
            ]
        }
        let reviews = try await sync.pendingReviews(Vector.pairing)
        #expect(reviews == [PendingReview(id: otherId, secret: Vector.secret, review: Vector.review, createdAt: newer),
                            PendingReview(id: Vector.id, secret: Vector.secret, review: Vector.review, createdAt: old)])
    }

    @Test func anAnswerIsSealedForItsReviewAndSentUnderItsAccessToken() async throws {
        let answer = ReviewDraft(review: Vector.review).payload(for: Vector.review)
        try await sync.send(answer, for: pending, pairing: Vector.pairing)
        let sent = try #require(relay.snapshot.answers.first)
        #expect(sent.id == Vector.id && sent.access == Vector.access)
        #expect(try HerebyBox.open(secret: Vector.secret, kind: "answer", id: Vector.id, box: sent.box,
                                   as: ReviewAnswerPayload.self) == answer)
    }

    @Test func aSessionIsSealedWithTheSyncSecretUnderItsOwnId() async throws {
        let recording = LocalRecording(title: "Coffee with Dana", startedAt: .now, duration: 60, notes: "- deposit", sync: .pendingSync)
        try await sync.upload(recording, pairing: Vector.pairing)
        let sent = try #require(relay.snapshot.sessions.first)
        #expect(sent.id == recording.id && sent.token == "device-token")
        #expect(try HerebyBox.open(secret: Vector.sync, kind: "session", id: recording.id, box: sent.box,
                                   as: InPersonSessionPayload.self) == recording.payload)
    }

    @Test func duplicateSessionUploadCountsAsDeliveredWhileAlreadyAnsweredReviewPropagates() async throws {
        relay.set { $0.refusal = .refused(status: 409, code: "already_answered") }
        await #expect(throws: RelayFailure.refused(status: 409, code: "already_answered")) {
            try await sync.send(ReviewDraft(review: Vector.review).payload(for: Vector.review), for: pending, pairing: Vector.pairing)
        }
        relay.set { $0.refusal = .refused(status: 409, code: "exists") }
        try await sync.upload(LocalRecording(title: "Twice", startedAt: .now, sync: .pendingSync), pairing: Vector.pairing)
    }

    @Test func anyOtherRefusalReachesTheCaller() async {
        relay.set { $0.refusal = .refused(status: 404, code: "not_found") }
        await #expect(throws: RelayFailure.refused(status: 404, code: "not_found")) {
            try await sync.send(ReviewDraft(review: Vector.review).payload(for: Vector.review), for: pending, pairing: Vector.pairing)
        }
    }
}

@Suite struct PhoneRelayTests {
    private let relay = URL(string: "https://relay.example")!
    private let box = SealedBox(iv: "aXZpdml2aXZpdml2", ct: "Y2lwaGVydGV4dC1hbmQtdGFn")

    @Test func dropsArePagedAfterTheCursorWithTheDeviceToken() async throws {
        let body = #"{"drops":[{"id":"AAMGCQwPEhUYGx4hJCcqLQ","seq":42,"drop_box":{"iv":"a","ct":"b"},"updated_at":"2026-12-06T18:04:09.123Z"}],"more":true}"#
        let transport = FakeTransport(.json(200, body))
        let page = try await HTTPRelayClient(transport: transport).drops(relayURL: relay, deviceToken: "tok", after: 41)
        #expect(page.more)
        #expect(page.drops == [DropEnvelope(id: Vector.id, seq: 42, dropBox: SealedBox(iv: "a", ct: "b"),
                                            updatedAt: try #require(Timestamp.date("2026-12-06T18:04:09.123Z")))])
        #expect(transport.sent == [Sent(method: "GET", url: "https://relay.example/v1/drops?after=41", bearer: "Bearer tok", body: nil)])
    }

    @Test func anAskIsItsIdAndItsBox() async throws {
        let transport = FakeTransport(.json(201, "{}"))
        try await HTTPRelayClient(transport: transport).postAsk(relayURL: relay, deviceToken: "tok", id: Vector.id, box: box)
        let sent = try #require(transport.sent.first)
        #expect(sent.method == "POST" && sent.url == "https://relay.example/v1/asks" && sent.bearer == "Bearer tok")
        #expect(try sent.json() == ["id": Vector.id, "ask_box": ["iv": box.iv, "ct": box.ct]])
    }

    @Test func anAnswerLongPollReturnsTheRevisionOrNilOn204() async throws {
        let transport = FakeTransport(.json(200, #"{"rev":3,"answer_box":{"iv":"a","ct":"b"},"done":true}"#), .json(204, ""))
        let client = HTTPRelayClient(transport: transport)
        let update = try await client.askAnswer(relayURL: relay, deviceToken: "tok", id: Vector.id, after: 2, wait: 15)
        #expect(update == AskAnswerUpdate(rev: 3, answerBox: SealedBox(iv: "a", ct: "b"), done: true))
        #expect(try await client.askAnswer(relayURL: relay, deviceToken: "tok", id: Vector.id, after: 3, wait: 15) == nil)
        #expect(transport.sent.map(\.url) == ["https://relay.example/v1/asks/\(Vector.id)?after=2&wait=15",
                                              "https://relay.example/v1/asks/\(Vector.id)?after=3&wait=15"])
    }

    @Test func anAskForAnotherDeviceIsARefusal() async {
        let client = HTTPRelayClient(transport: FakeTransport(.json(404, #"{"error":"not_found"}"#)))
        await #expect(throws: RelayFailure.refused(status: 404, code: "not_found")) {
            try await client.askAnswer(relayURL: relay, deviceToken: "tok", id: Vector.id, after: 0, wait: 1)
        }
    }
}

@Suite struct PhoneSyncTests {
    private let relay = FakeRelay()
    private var sync: HerebySync { HerebySync(relay: relay) }
    private let start = Date(timeIntervalSince1970: 1_796_000_000)

    private func drop(_ key: String, seq: Int64, _ payload: DropPayload, secret: String = Vector.sync) throws -> DropEnvelope {
        let id = try HerebyBox.dropId(secret: Vector.sync, key: key)
        return DropEnvelope(id: id, seq: seq, dropBox: try HerebyBox.seal(secret: secret, kind: "drop", id: id, value: payload),
                            updatedAt: start)
    }

    private func answer(rev: Int, _ text: String, done: Bool = false, error: String? = nil) -> (String) throws -> AskAnswerUpdate? {
        { id in
            AskAnswerUpdate(rev: rev, answerBox: try HerebyBox.seal(secret: Vector.sync, kind: "ask-answer", id: id,
                                                                    value: AskAnswerPayload(text: text, error: error)),
                            done: done)
        }
    }

    @Test func pullingDropsWalksEveryPageOpensEachAndSkipsWhatItCannotOpen() async throws {
        let feed = DropPayload.feed(Feed(at: start, upcoming: [UpcomingBrief(key: "k1", title: "Design review", start: start,
                                                                            end: start.addingTimeInterval(1800))]))
        let meeting = DropPayload.meeting(MeetingMemory(ref: "m1", title: "Roadmap sync", start: start, summary: ["Beta on the 18th."]))
        relay.set {
            $0.dropPages = [
                DropsPage(drops: [try! drop("feed", seq: 5, feed),
                                  try! drop("foreign", seq: 6, .gone(ref: "x"), secret: HerebyBox.newSecret())], more: true),
                DropsPage(drops: [try! drop("meeting:m1", seq: 9, meeting)], more: false),
            ]
        }
        let pulled = try await sync.pullDrops(pairing: Vector.pairing, after: 4)
        #expect(pulled.nextCursor == 9)
        #expect(pulled.items.map(\.seq) == [5, 9])
        #expect(pulled.items.map(\.payload) == [feed, meeting])
        #expect(pulled.items[0].id == (try HerebyBox.dropId(secret: Vector.sync, key: "feed")))
        #expect(relay.snapshot.dropAfters == [4, 6])
    }

    @Test func aPageThatSaysMoreButMovesNothingStopsThePull() async throws {
        relay.set { $0.dropPages = [DropsPage(drops: [], more: true), DropsPage(drops: [], more: true)] }
        let pulled = try await sync.pullDrops(pairing: Vector.pairing, after: 7)
        #expect(pulled.nextCursor == 7 && pulled.items.isEmpty)
        #expect(relay.snapshot.dropAfters == [7])
    }

    @Test func anAskIsSealedForTheMacAndStreamsEachRevisionUntilDone() async throws {
        relay.set {
            $0.answerReplies = [{ _ in nil }, answer(rev: 1, "Ask Dana"), answer(rev: 2, "Ask Dana about the beta date."),
                                answer(rev: 3, "Ask Dana about the beta date. You owe Sam the venue.", done: true)]
        }
        let request = PhoneAsk(kind: .say, question: "", sid: "s1", key: "k1",
                               lines: [AskLine(at: "2026-12-06T18:00:00Z", speaker: "room", text: "Where are we on the beta?")])
        var seen: [String] = []
        for try await text in sync.ask(request, pairing: Vector.pairing, firstTokenTimeout: .seconds(5), pollGap: .milliseconds(1)) {
            seen.append(text)
        }
        #expect(seen == ["Ask Dana", "Ask Dana about the beta date.", "Ask Dana about the beta date. You owe Sam the venue."])
        let posted = try #require(relay.snapshot.asks.first)
        #expect(posted.token == "device-token")
        #expect(try HerebyBox.open(secret: Vector.sync, kind: "ask", id: posted.id, box: posted.box, as: PhoneAsk.self) == request)
        #expect(relay.snapshot.answerAfters == [0, 0, 1, 2])
    }

    @Test func anAskWithNoAnswerBeforeTheDeadlineThrowsNoAnswer() async throws {
        await #expect(throws: HerebySync.AskFailure.noAnswer) {
            for try await _ in sync.ask(PhoneAsk(kind: .recap), pairing: Vector.pairing, firstTokenTimeout: .milliseconds(80),
                                        pollGap: .milliseconds(5)) {}
        }
    }

    @Test func aStalledPostAskOrPollStillTripsTheFirstTokenDeadlinePromptly() async throws {
        let clock = ContinuousClock()
        relay.set { $0.postAskDelay = .seconds(30) }
        let t0 = clock.now
        await #expect(throws: HerebySync.AskFailure.noAnswer) {
            for try await _ in sync.ask(PhoneAsk(kind: .say), pairing: Vector.pairing, firstTokenTimeout: .milliseconds(100)) {}
        }
        #expect(t0.duration(to: clock.now) < .seconds(1))

        relay.set {
            $0.postAskDelay = nil
            $0.askAnswerDelay = .seconds(30)
        }
        let t1 = clock.now
        await #expect(throws: HerebySync.AskFailure.noAnswer) {
            for try await _ in sync.ask(PhoneAsk(kind: .say), pairing: Vector.pairing, firstTokenTimeout: .milliseconds(100)) {}
        }
        #expect(t1.duration(to: clock.now) < .seconds(1))
    }

    @Test func theMacsErrorReachesTheAsker() async throws {
        relay.set { $0.answerReplies = [answer(rev: 1, "", done: true, error: "no meeting running")] }
        await #expect(throws: HerebySync.AskFailure.failed("no meeting running")) {
            for try await _ in sync.ask(PhoneAsk(kind: .asked), pairing: Vector.pairing) {}
        }
    }

    @Test func aRefusedAskReachesTheAsker() async throws {
        relay.set { $0.refusal = .refused(status: 403, code: "no_plan") }
        await #expect(throws: RelayFailure.refused(status: 403, code: "no_plan")) {
            for try await _ in sync.ask(PhoneAsk(kind: .ask, question: "When is the beta?"), pairing: Vector.pairing) {}
        }
    }

    @Test func aBackfillIsAnAskOfItsOwnKind() async throws {
        try await sync.requestBackfill(pairing: Vector.pairing)
        let posted = try #require(relay.snapshot.asks.first)
        #expect(try HerebyBox.open(secret: Vector.sync, kind: "ask", id: posted.id, box: posted.box, as: PhoneAsk.self)
                == PhoneAsk(kind: .backfill, question: ""))
    }
}
