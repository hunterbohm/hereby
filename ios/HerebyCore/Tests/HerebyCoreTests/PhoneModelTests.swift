import CryptoKit
import Foundation
import Testing
@testable import HerebyCore

@Suite struct DropIdTests {
    @Test func aDropIdMatchesBoxMjsByteForByte() throws {
        // Node: hkdfSync("sha256", unb64u(secret), Buffer.alloc(32), "hereby/drop-id/v1:" + key, 16), base64url.
        #expect(try HerebyBox.dropId(secret: Vector.sync, key: "feed") == "n4wdBRmy1NVK0c7p9kxEUQ")
        #expect(try HerebyBox.dropId(secret: Vector.sync, key: "meeting:2026-12-03-roadmap-sync") == "DGhf3PniLExcVAjikrb_AA")
        // The golden pair `hereby phone push` tests against.
        #expect(try HerebyBox.dropId(secret: Vector.sync, key: "meeting:2026-12-03-roadmap") == "pYhGam4q1k9PpskWdP0ULw")
    }

    @Test func aDropIdIsStablePerKeyAndDistinctAcrossKeysAndSecrets() throws {
        let one = try HerebyBox.dropId(secret: Vector.sync, key: "meeting:a")
        #expect(one == (try HerebyBox.dropId(secret: Vector.sync, key: "meeting:a")))
        #expect(one != (try HerebyBox.dropId(secret: Vector.sync, key: "meeting:b")))
        #expect(one != (try HerebyBox.dropId(secret: Vector.secret, key: "meeting:a")))
        #expect(one.count == 22)
        #expect(try HerebyBox.unb64u(one).count == 16)
    }

    @Test func aDropIdIsHKDFWithAZeroSaltAndTheKeyInTheInfo() throws {
        let expected = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: try HerebyBox.unb64u(Vector.sync)),
                                              salt: Data(count: 32), info: Data("hereby/drop-id/v1:feed".utf8),
                                              outputByteCount: 16)
        #expect(try HerebyBox.dropId(secret: Vector.sync, key: "feed") == expected.withUnsafeBytes { HerebyBox.b64u(Data($0)) })
    }
}

@Suite struct PhoneModelTests {
    @Test func dropsReadFlatOrNestedAndRoundTrip() throws {
        let flat = #"{"type":"feed","v":1,"at":"2026-12-06T18:00:00Z","upcoming":[{"key":"k1","ical_uid":"UID-1","title":"Design review","start":"2026-12-06T18:12:00Z","end":"2026-12-06T18:42:00.000Z","meeting_url":"https://meet.example/abc","people":["Dana Ruiz"],"brief":["Beta date"],"owed":["Venue"]}]}"#
        let nested = #"{"type":"feed","feed":{"at":1796580000,"upcoming":[]}}"#
        let meeting = #"{"type":"meeting","ref":"m1","title":"Roadmap sync","start":"2026-12-03T15:00:00Z","summary":"One paragraph.","tasks":[{"title":"Send timeline","due":"2026-12-08"}],"moments":[{"at":"2026-12-03T15:05:00Z","text":"Beta moves"}],"transcript":[{"at":"2026-12-03T15:01:00Z","who":"Dana","text":"Hi"}],"review_id":"r1","phone_id":"p1"}"#
        let gone = #"{"type":"gone","ref":"m1"}"#
        let decoder = JSONDecoder()
        guard case .feed(let feed) = try decoder.decode(DropPayload.self, from: Data(flat.utf8)) else { Issue.record("not a feed"); return }
        #expect(feed.upcoming.first?.icalUID == "UID-1" && feed.upcoming.first?.owed == ["Venue"])
        #expect(feed.upcoming.first?.end == Timestamp.date("2026-12-06T18:42:00Z"))
        guard case .feed(let empty) = try decoder.decode(DropPayload.self, from: Data(nested.utf8)) else { Issue.record("not a feed"); return }
        #expect(empty.upcoming.isEmpty && empty.at == Date(timeIntervalSince1970: 1_796_580_000))
        guard case .meeting(let memory) = try decoder.decode(DropPayload.self, from: Data(meeting.utf8)) else { Issue.record("not a meeting"); return }
        #expect(memory.summary == ["One paragraph."] && memory.tasks == [MeetingTask(title: "Send timeline", due: "2026-12-08")])
        #expect(memory.reviewId == "r1" && memory.phoneId == "p1" && memory.decisions.isEmpty)
        #expect(try decoder.decode(DropPayload.self, from: Data(gone.utf8)) == .gone(ref: "m1"))
        for payload in [DropPayload.feed(feed), .meeting(memory), .gone(ref: "m1")] {
            #expect(try decoder.decode(DropPayload.self, from: JSONEncoder().encode(payload)) == payload)
        }
        #expect(throws: DropPayload.Unknown(type: "later")) {
            try decoder.decode(DropPayload.self, from: Data(#"{"type":"later"}"#.utf8))
        }
    }

    @Test func aMeetingInTheMacsOwnShapeReadsIncludingTimesWithoutAZone() throws {
        let json = #"{"type":"meeting","v":1,"ref":"2026-12-03-roadmap","title":"Roadmap sync","start":"2026-12-03T09:00:00-06:00","end":"2026-12-03T09:30:00-06:00","people":["Dana Ruiz"],"summary":["Beta on the 18th"],"decisions":[],"tasks":[{"title":"Send timeline","due":"2026-12-08","done":false}],"moments":[{"at":"2026-12-03T09:05:00-06:00","text":"Beta moves"}],"transcript":[{"at":"2026-12-03T09:01:00","who":"Dana Ruiz","text":"Hi"},{"at":"2026-12-03T00:00:00","who":"","text":"untimed"}],"sid":"s1"}"#
        guard case .meeting(let meeting) = try JSONDecoder().decode(DropPayload.self, from: Data(json.utf8)) else {
            Issue.record("not a meeting"); return
        }
        #expect(meeting.start == Timestamp.date("2026-12-03T15:00:00Z"))
        #expect(meeting.transcript.count == 2 && meeting.transcript[0].who == "Dana Ruiz")
        var local = Calendar(identifier: .gregorian)
        local.timeZone = .current
        #expect(meeting.transcript[0].at == local.date(from: DateComponents(year: 2026, month: 12, day: 3, hour: 9, minute: 1)))
        #expect(Timestamp.local("2026-12-03") == local.date(from: DateComponents(year: 2026, month: 12, day: 3)))
        #expect(Timestamp.local("not a time") == nil)
    }

    @Test func anAskUsesTheWireNames() throws {
        let ask = PhoneAsk(kind: .check, question: "", sid: "s1", key: nil, lines: [AskLine(at: "t", speaker: "room", text: "25%")])
        let json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(ask)) as? NSDictionary)
        #expect(json == ["v": 1, "kind": "check", "question": "", "sid": "s1",
                         "lines": [["at": "t", "speaker": "room", "text": "25%"]]])
        #expect(AskKind.allCases.map(\.rawValue) == ["say", "recap", "asked", "check", "ask", "past", "backfill"])
    }
}

@Suite struct UpNextTests {
    private let now = Date(timeIntervalSince1970: 1_796_580_000)

    private func event(_ id: String, _ title: String, in minutes: Double, uid: String? = nil, length: Double = 30,
                       attendees: [String] = ["Dana Ruiz"]) -> CalendarEvent {
        CalendarEvent(id: id, icalUID: uid, title: title, start: now.addingTimeInterval(minutes * 60),
                      end: now.addingTimeInterval((minutes + length) * 60), attendees: attendees)
    }

    private func brief(_ key: String, _ title: String, in minutes: Double, uid: String? = nil) -> UpcomingBrief {
        UpcomingBrief(key: key, icalUID: uid, title: title, start: now.addingTimeInterval(minutes * 60),
                      end: now.addingTimeInterval((minutes + 30) * 60), meetingURL: "https://meet.example/\(key)",
                      people: ["Dana Ruiz", "Sam Ortiz"], brief: ["Brief for \(key)"], owed: ["Owed for \(key)"])
    }

    @Test func anEventMatchesItsBriefByUIDIgnoringCaseAndSpaces() {
        let cards = upNext(events: [event("e1", "Renamed on phone", in: 12, uid: "ABC-123@example.com")],
                           feed: Feed(at: now, upcoming: [brief("k1", "Design review", in: 40, uid: " abc-123@EXAMPLE.com ")]),
                           now: now)
        #expect(cards.count == 1)
        #expect(cards[0].id == "e1" && cards[0].eventKey == "k1" && cards[0].title == "Renamed on phone")
        #expect(cards[0].brief == ["Brief for k1"] && cards[0].owed == ["Owed for k1"])
        #expect(cards[0].people == ["Dana Ruiz", "Sam Ortiz"] && cards[0].meetingURL == "https://meet.example/k1")
        #expect(cards[0].onCalendar && cards[0].eventKey != nil)
    }

    @Test func eachOccurrenceOfARepeatingMeetingFindsItsOwnBrief() {
        let cards = upNext(events: [event("today", "Standup", in: 10, uid: "S"), event("tomorrow", "Standup", in: 1450, uid: "S")],
                           feed: Feed(at: now, upcoming: [brief("k-tomorrow", "Standup", in: 1450, uid: "S"),
                                                          brief("k-today", "Standup", in: 10, uid: "S")]),
                           now: now)
        #expect(cards.map(\.eventKey) == ["k-today", "k-tomorrow"])
    }

    @Test func aRepeatingMeetingDoesNotBorrowAnotherDaysBriefWhenTodaysIsMissing() {
        let cards = upNext(events: [event("tue", "Standup", in: 10, uid: "U1"), event("wed", "Standup", in: 1450, uid: "U1")],
                           feed: Feed(at: now, upcoming: [brief("k-wed", "Standup", in: 1450, uid: "U1")]),
                           now: now)
        #expect(cards.count == 2)
        #expect(cards[0].id == "tue" && cards[0].eventKey == nil && cards[0].brief.isEmpty)
        #expect(cards[1].id == "wed" && cards[1].eventKey == "k-wed" && cards[1].brief == ["Brief for k-wed"])
    }

    @Test func withoutAUIDTheTitleAndATwoMinuteStartWindowMatch() {
        let cards = upNext(events: [event("e1", "  Customer   KICKOFF ", in: 60), event("e2", "Design review", in: 120)],
                           feed: Feed(at: now, upcoming: [brief("k1", "customer kickoff", in: 61.5),
                                                          brief("k2", "Design review", in: 123)]),
                           now: now)
        #expect(cards.map(\.id) == ["e1", "e2", "mac:k2"])
        #expect(cards[0].eventKey == "k1")
        #expect(cards[1].eventKey == nil && cards[1].brief.isEmpty && cards[1].people == ["Dana Ruiz"])
        #expect(cards[2].eventKey == "k2" && !cards[2].onCalendar)
    }

    @Test func briefsOnlyTheMacKnowsShowWithoutACalendar() {
        let cards = upNext(events: [], feed: Feed(at: now, upcoming: [brief("k2", "Later", in: 300), brief("k1", "Sooner", in: 30)]),
                           now: now)
        #expect(cards.map(\.id) == ["mac:k1", "mac:k2"])
        #expect(cards[0].meetingURL == "https://meet.example/k1" && cards[0].people == ["Dana Ruiz", "Sam Ortiz"])
    }

    @Test func pastAndFarAwayMeetingsAreLeftOutAndOneInProgressStays() {
        let cards = upNext(events: [event("over", "Done", in: -60), event("live", "Live", in: -10),
                                    event("far", "Next week", in: 37 * 60)],
                           feed: Feed(at: now, upcoming: [brief("old", "Old", in: -90)]), now: now)
        #expect(cards.map(\.id) == ["live"])
        #expect(cards[0].start <= now && now < cards[0].end)
        #expect(upNext(events: [], feed: nil, now: now).isEmpty)
    }
}
