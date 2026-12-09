import Foundation
import Testing
import LMLCore
@testable import LMLPanel
import LMLPanelFakes

struct HomeTests {
    let zone = TimeZone(identifier: "America/Chicago")!
    let locale = Locale(identifier: "en_US")

    func countdown(_ start: String, now: String, end: String? = nil) -> String {
        let c = PanelText.countdown(to: at(start), end: end.map(at), now: at(now), in: zone, locale: locale)
        return [c.value, c.unit].filter { !$0.isEmpty }.joined(separator: " ")
    }

    @Test func countdownReadsInMinutesThenHoursThenNow() {
        #expect(countdown("15:00", now: "14:05") == "55 min")
        #expect(countdown("15:00", now: "13:40") == "1 h 20 min")
        #expect(countdown("15:00", now: "12:00") == "3 h")
        #expect(countdown("15:00", now: "15:02", end: "15:30").replacingOccurrences(of: "\u{202F}", with: " ") == "Now started 3:00 PM")
        #expect(countdown("15:00", now: "15:31", end: "15:30") == "Ended")
    }

    @Test func aFiledRecentCallNamesOnlyWhatIsLeft() {
        let snapshot = RecorderSnapshot(feed: FeedBuilder.feed(at: at("15:00"), recent: [
            FeedBuilder.recent("20261026-110000-1a2b", "Client check-in", endedAt: at("11:30"), state: .filed, review: (true, 3)),
            FeedBuilder.recent("20261026-120000-1a2c", "Standup", endedAt: at("12:30"), state: .filed),
            FeedBuilder.recent("20261026-130000-1a2d", "Review", endedAt: at("13:30"), state: .failed),
        ]))
        guard case .idle(let content) = PanelScreen.resolve(snapshot, now: at("15:00"), focus: .list) else {
            Issue.record("expected the list"); return
        }
        #expect(content.recent.map(PanelText.recentDetail).sorted() == ["3 tasks to approve", "Filed", "Filing failed"].sorted())
    }

    @MainActor
    private func homeHarness() -> (Harness, HomeView, URL) {
        let nextURL = URL(string: "https://meet.google.com/aaa-bbbb-ccc")!
        let next = FeedBuilder.meeting("Sync with Dana", start: at("15:00"), end: at("15:30"), url: nextURL.absoluteString)
        let today = [
            FeedBuilder.agenda("Design review", start: at("16:00"), end: at("16:30"), url: "https://meet.google.com/ddd-eeee-fff"),
            FeedBuilder.agenda("Launch prep", start: at("17:00"), end: at("17:30"), url: "https://meet.google.com/ggg-hhhh-iii"),
        ]
        let recent = [FeedBuilder.recent("20261026-110000-1a2b", "Client check-in", endedAt: at("11:30"), state: .filed)]
        let snapshot = RecorderSnapshot(feed: FeedBuilder.feed(at: at("14:00"), next: next, today: today, recent: recent))
        let h = Harness(snapshot, now: at("14:00"))
        guard case .idle(let content) = h.store.screen else { preconditionFailure("expected idle screen") }
        return (h, HomeView(mode: .idle(content), store: h.store), nextURL)
    }

    @MainActor @Test func closingPopoverClearsExpandedSelectionSoReturnJoinsNextCall() async {
        let (h, home, nextURL) = homeHarness()
        home.move(1, in: home.rows)                   // Later today header
        home.submit(home.rows)                        // Expand Later today
        #expect(h.store.homeOpened == [.later])
        #expect(h.store.homeSelection == .group(.later))
        home.move(1, in: home.rows)                   // First event
        home.move(1, in: home.rows)                   // Second event (index 2)
        #expect(h.store.homeSelection == .event(1))

        h.store.panelClosed()                         // Collapses groups; index 2 is now Record in person
        #expect(h.store.homeOpened == nil)
        #expect(h.store.homeSelection == nil)

        home.submit(home.rows)
        await Task.yield()
        #expect(h.opened == [nextURL])
        #expect(h.recorder.calls.isEmpty)
    }

    @MainActor @Test func collapsingGroupClearsChildSelectionSoReturnDoesNotStartRecording() async {
        let (h, home, nextURL) = homeHarness()
        h.store.homeOpened = [.later]
        h.store.homeSelection = .event(1)

        home.activate(.group(.later, count: 2))       // Collapse Later today directly
        #expect(h.store.homeOpened == [])
        #expect(h.store.homeSelection == nil)

        home.submit(home.rows)
        await Task.yield()
        #expect(h.opened == [nextURL])
        #expect(h.recorder.calls.isEmpty)
    }
}
