@preconcurrency import EventKit
import Foundation
import HerebyCore

/// This iPhone's calendar, read for Up next. It only reads: Hereby never adds, changes or removes an event.
@MainActor
final class CalendarSource {
    private let store = EKEventStore()
    /// Fixed events for `--demo`, which needs no permission.
    private let demoEvents: [CalendarEvent]?

    init(demoEvents: [CalendarEvent]? = nil) {
        self.demoEvents = demoEvents
    }

    var authorizationStatus: EKAuthorizationStatus {
        demoEvents == nil ? EKEventStore.authorizationStatus(for: .event) : .fullAccess
    }

    var canRead: Bool { authorizationStatus == .fullAccess }

    /// Asks once. Returns whether events can be read now. Denied, restricted or a failed request all read as false.
    func requestAccess() async -> Bool {
        guard demoEvents == nil else { return true }
        switch authorizationStatus {
        case .fullAccess: return true
        case .notDetermined:
            let granted = (try? await store.requestFullAccessToEvents()) ?? false
            if granted { store.reset() }
            return granted
        default: return false
        }
    }

    /// Timed events (all-day ones left out) between the two dates, soonest first. Empty without access, or on a
    /// Simulator with no calendars.
    func upcomingEvents(from start: Date, to end: Date) -> [CalendarEvent] {
        if let demoEvents { return demoEvents.filter { $0.end > start && $0.start <= end } }
        guard canRead, end > start else { return [] }
        let predicate = store.predicateForEvents(withStart: start, end: end, calendars: nil)
        return store.events(matching: predicate)
            .filter { !$0.isAllDay && $0.status != .canceled }
            .map(Self.event)
            .sorted { $0.start < $1.start }
    }

    /// Posted when the calendar database changes, such as an event added on another device.
    var changes: NotificationCenter.Notifications {
        NotificationCenter.default.notifications(named: .EKEventStoreChanged)
    }

    private static func event(_ event: EKEvent) -> CalendarEvent {
        let start = event.startDate ?? .now
        let attendees = (event.attendees ?? [])
            .filter { !$0.isCurrentUser && $0.participantType != .room && $0.participantType != .resource }
            .compactMap { participant -> String? in
                if let name = participant.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty,
                   !name.contains("@") { return name }
                let address = participant.url.absoluteString.replacingOccurrences(of: "mailto:", with: "")
                return address.isEmpty ? nil : address
            }
        // A repeating event shares one identifier across occurrences, so its start keeps each card distinct.
        let base = event.eventIdentifier ?? event.calendarItemIdentifier
        return CalendarEvent(id: "\(base)@\(Int(start.timeIntervalSince1970))", icalUID: event.calendarItemExternalIdentifier,
                             title: event.title ?? "", start: start, end: event.endDate ?? start, attendees: attendees,
                             meetingURL: meetingLink(event), location: event.location)
    }

    private static let meetingHosts = ["zoom.us", "meet.google.com", "teams.microsoft.com", "teams.live.com", "webex.com",
                                       "whereby.com", "around.co", "meet.jit.si", "chime.aws", "gotomeeting.com", "facetime.apple.com"]

    /// The video link, from the event's URL or else the first known meeting link in its location or notes.
    static func meetingLink(_ event: EKEvent) -> String? {
        if let url = event.url, isMeeting(url) { return url.absoluteString }
        let text = [event.location, event.notes].compactMap { $0 }.joined(separator: "\n")
        guard !text.isEmpty, let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else {
            return event.url?.absoluteString
        }
        let links = detector.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap(\.url)
        return (links.first(where: isMeeting) ?? event.url)?.absoluteString
    }

    private static func isMeeting(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased(), url.scheme?.lowercased() == "https" else { return false }
        return meetingHosts.contains { host == $0 || host.hasSuffix(".\($0)") }
    }
}
