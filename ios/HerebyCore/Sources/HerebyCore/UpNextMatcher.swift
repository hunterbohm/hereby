import Foundation

/// How far ahead Up next looks.
public let upNextHorizon: TimeInterval = 36 * 3600
/// How far apart a calendar event and a Mac brief may start and still be the same meeting, when only the title matches.
public let upNextStartTolerance: TimeInterval = 120
/// How far apart a calendar event and a Mac brief with the same iCalendar UID may start and still be the same occurrence
/// (so a repeating series never lends tomorrow's brief to today's occurrence).
public let upNextUIDTolerance: TimeInterval = 4 * 3600

/// Merges this iPhone's calendar with the Mac's briefs into Up next, soonest first.
///
/// An event and a brief are the same meeting when their iCalendar UIDs match within `upNextUIDTolerance` (the closest
/// start wins, so each occurrence of a repeating meeting finds its own brief), or else when they start within two
/// minutes of each other under the same title. Events the Mac has no brief for still show, and so do briefs for
/// meetings only the Mac's calendar has, such as a work calendar, or when this iPhone may not read its calendar.
public func upNext(events: [CalendarEvent], feed: Feed?, now: Date) -> [UpNextCard] {
    let horizon = now.addingTimeInterval(upNextHorizon)
    func inWindow(_ start: Date, _ end: Date) -> Bool { end > now && start <= horizon }

    let events = events.filter { inWindow($0.start, $0.end) }
        .sorted { ($0.start, $0.title, $0.id) < ($1.start, $1.title, $1.id) }
    var briefs = (feed?.upcoming ?? []).filter { inWindow($0.start, max($0.end, $0.start.addingTimeInterval(60))) }
    var matched: [Int: UpcomingBrief] = [:]

    for (index, event) in events.enumerated() {
        guard let uid = normalizedUID(event.icalUID) else { continue }
        let candidates = briefs.indices.filter {
            normalizedUID(briefs[$0].icalUID) == uid
                && abs(briefs[$0].start.timeIntervalSince(event.start)) <= upNextUIDTolerance
        }
        guard let best = candidates.min(by: {
            abs(briefs[$0].start.timeIntervalSince(event.start)) < abs(briefs[$1].start.timeIntervalSince(event.start))
        }) else { continue }
        matched[index] = briefs.remove(at: best)
    }
    for (index, event) in events.enumerated() where matched[index] == nil {
        let title = normalizedTitle(event.title)
        guard !title.isEmpty else { continue }
        let candidates = briefs.indices.filter {
            normalizedTitle(briefs[$0].title) == title
                && abs(briefs[$0].start.timeIntervalSince(event.start)) <= upNextStartTolerance
        }
        guard let best = candidates.min(by: {
            abs(briefs[$0].start.timeIntervalSince(event.start)) < abs(briefs[$1].start.timeIntervalSince(event.start))
        }) else { continue }
        matched[index] = briefs.remove(at: best)
    }

    var cards = events.enumerated().map { index, event in
        let brief = matched[index]
        let people = brief.map(\.people).flatMap { $0.isEmpty ? nil : $0 } ?? event.attendees
        return UpNextCard(id: event.id, eventKey: brief?.key, title: event.title.isEmpty ? (brief?.title ?? "") : event.title,
                          start: event.start, end: event.end, meetingURL: event.meetingURL ?? brief?.meetingURL,
                          location: event.location, people: people, brief: brief?.brief ?? [], owed: brief?.owed ?? [],
                          onCalendar: true)
    }
    cards += briefs.map { brief in
        UpNextCard(id: "mac:\(brief.key)", eventKey: brief.key, title: brief.title, start: brief.start,
                   end: max(brief.end, brief.start), meetingURL: brief.meetingURL, people: brief.people,
                   brief: brief.brief, owed: brief.owed, onCalendar: false)
    }
    return cards.sorted { ($0.start, $0.title, $0.id) < ($1.start, $1.title, $1.id) }
}

func normalizedUID(_ uid: String?) -> String? {
    guard let trimmed = uid?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !trimmed.isEmpty else {
        return nil
    }
    return trimmed
}

func normalizedTitle(_ title: String) -> String {
    title.lowercased().split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
}
