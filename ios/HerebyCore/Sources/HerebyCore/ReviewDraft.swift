import Foundation

/// A calendar day as the review contract writes it, `YYYY-MM-DD` with a Gregorian year. Of `calendar`, which may be
/// Buddhist or Japanese, only the time zone counts.
public enum DayStamp {
    public static func string(_ date: Date, calendar: Calendar = .current) -> String {
        let day = gregorian(in: calendar.timeZone).dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", day.year ?? 1, day.month ?? 1, day.day ?? 1)
    }

    /// Noon on that day, so no time zone shift moves it to a neighbour. Nil for anything that is not a real date.
    public static func date(_ text: String, calendar: Calendar = .current) -> Date? {
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]), year >= 1 else { return nil }
        let calendar = gregorian(in: calendar.timeZone)
        let wanted = DateComponents(year: year, month: month, day: day, hour: 12)
        guard let date = calendar.date(from: wanted) else { return nil }
        let made = calendar.dateComponents([.year, .month, .day], from: date)
        return made.year == year && made.month == month && made.day == day ? date : nil
    }

    private static func gregorian(in timeZone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }
}

/// The owner's choices on one review while they are still editing. `payload` turns them into the answer the agent
/// reads, already within the limits `hereby-review` enforces, because the relay drops an answer its reader rejects.
public struct ReviewDraft: Equatable, Sendable {
    public struct TaskDraft: Equatable, Sendable, Identifiable {
        public let id: String
        public var keep: Bool
        public var title: String
        public var due: String?
        public var note: String
    }

    /// The longest text field `hereby-review` accepts, counted in code points.
    public static let maxText = 5000

    public var tasks: [TaskDraft]
    /// Answers by question id. An unanswered question has no entry.
    public var answers: [String: String]
    public var notes: String

    public init(review: Review) {
        tasks = review.tasks.map { TaskDraft(id: $0.id, keep: true, title: $0.title, due: $0.due, note: "") }
        answers = [:]
        notes = ""
    }

    public var keptCount: Int { tasks.count { $0.keep } }
    public var droppedCount: Int { tasks.count - keptCount }

    public func payload(for review: Review, now: Date = Date()) -> ReviewAnswerPayload {
        let proposed = Dictionary(review.tasks.map { ($0.id, $0.title) }) { first, _ in first }
        let sent = tasks.map { task in
            let title = Self.clamp(task.title.split(whereSeparator: \.isWhitespace).joined(separator: " "))
            return ReviewAnswerPayload.TaskAnswer(
                id: task.id, keep: task.keep, title: title.isEmpty ? proposed[task.id] ?? "" : title,
                due: task.due.flatMap { DayStamp.date($0) == nil ? nil : $0 },
                note: Self.clamp(task.note.trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        var answered: [String: String] = [:]
        for question in review.questions {
            guard let raw = answers[question.id] else { continue }
            let answer = question.options.isEmpty ? Self.clamp(raw.trimmingCharacters(in: .whitespacesAndNewlines)) : raw
            if answer.isEmpty || (!question.options.isEmpty && !question.options.contains(answer)) { continue }
            answered[question.id] = answer
        }
        return ReviewAnswerPayload(submittedAt: Timestamp.utc(now), tasks: sent, answers: answered,
                                   notes: Self.clamp(notes.trimmingCharacters(in: .whitespacesAndNewlines)))
    }

    private static func clamp(_ text: String) -> String {
        guard text.unicodeScalars.count > maxText else { return text }
        return String(String.UnicodeScalarView(text.unicodeScalars.prefix(maxText)))
    }
}
