import HerebyCore
import SwiftUI

/// A meeting the Mac filed: what came of it, or what was said, one at a time.
struct MeetingDetailScreen: View {
    @Environment(AppStore.self) private var store
    let ref: String

    fileprivate enum Pane: String, CaseIterable { case summary = "Summary", transcript = "Transcript" }

    /// A meeting older than the store keeps at hand, such as a search result.
    @State private var fetched: MeetingMemory?
    @State private var looked = false
    /// Nil until the owner picks: the summary when there is one, else the transcript.
    @State private var picked: Pane?

    var body: some View {
        Group {
            if let meeting = store.meeting(ref) ?? fetched {
                detail(meeting)
            } else if looked {
                Missing(text: "This meeting is no longer on this iPhone.")
            } else {
                Color.clear
            }
        }
        .background(Palette.paper.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .task(id: ref) {
            fetched = await store.loadMeeting(ref)
            looked = true
        }
    }

    private func detail(_ meeting: MeetingMemory) -> some View {
        let hasSummary = !(meeting.summary.isEmpty && meeting.decisions.isEmpty && meeting.tasks.isEmpty && meeting.moments.isEmpty)
        let hasTranscript = !meeting.transcript.isEmpty
        let pane: Pane = hasSummary && hasTranscript ? picked ?? .summary : hasTranscript ? .transcript : .summary
        return ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    header(meeting)
                    if hasSummary, hasTranscript {
                        Picker("Show", selection: Binding { pane } set: { picked = $0 }) {
                            ForEach(Pane.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        .padding(.top, 20)
                        .sensoryFeedback(.selection, trigger: pane)
                    } else if hasTranscript {
                        SectionLabel("Transcript").padding(.top, 28).padding(.leading, 4)
                    }
                    switch pane {
                    case .summary:
                        if hasSummary {
                            summary(meeting) { moment in
                                guard let line = Self.line(nearest: moment, in: meeting) else { return }
                                picked = .transcript
                                Task {
                                    try? await Task.sleep(for: .milliseconds(60))
                                    withAnimation(.snappy) { proxy.scrollTo(line, anchor: .top) }
                                }
                            }
                        } else {
                            Text("Your Mac hasn't filed notes for this meeting yet.")
                                .font(Typo.body)
                                .foregroundStyle(Palette.secondary)
                                .padding(.horizontal, 4)
                                .padding(.top, 24)
                        }
                    case .transcript:
                        transcript(meeting)
                    }
                }
                .padding(.horizontal, Space.margin)
                .padding(.bottom, 32)
            }
            .topFade()
        }
    }

    /// The title, when and who, and the ways on from here: the review approved for it or still waiting, and the
    /// recording it came from when that is on this iPhone.
    private func header(_ meeting: MeetingMemory) -> some View {
        let length = meeting.end.map { $0.timeIntervalSince(meeting.start) }.flatMap { $0 >= 60 ? Format.length($0) : nil }
        let recording = meeting.sid.flatMap { store.recording($0) }
        let waiting = meeting.archivedReview == nil ? store.waiting.first { $0.id == meeting.reviewId } : nil
        return VStack(alignment: .leading, spacing: 0) {
            Text(meeting.title.isEmpty ? "Meeting" : meeting.title)
                .font(Typo.title)
                .foregroundStyle(Palette.primary)
                .accessibilityAddTraits(.isHeader)
            Text((["\(Format.day(meeting.start)) at \(Format.time(meeting.start))", length, Format.people(meeting.people)] as [String?])
                .compactMap { $0 }.joined(separator: " · "))
                .font(Typo.meta)
                .foregroundStyle(Palette.secondary)
                .padding(.top, 4)
            if meeting.archivedReview != nil || waiting != nil || recording != nil {
                HStack(spacing: 8) {
                    if let review = meeting.archivedReview {
                        LinkChip(spoken: "Approved. Shows what you approved") { store.path.append(.archivedReview(review.id)) } label: {
                            ApprovedMark()
                        }
                    } else if let waiting {
                        LinkChip(spoken: "\(Format.tasks(waiting.review.tasks.count)) to review") { store.path.append(.review(waiting.id)) } label: {
                            Text("\(Format.tasks(waiting.review.tasks.count)) to review").monospacedDigit().foregroundStyle(Palette.accent)
                        }
                    }
                    if let recording {
                        LinkChip(spoken: "Recording, \(Format.spokenLength(recording.duration))") { store.path.append(.recording(recording.id)) } label: {
                            Image(systemName: "play.fill").font(.caption2).foregroundStyle(Palette.secondary)
                            Text("Recording").foregroundStyle(Palette.primary)
                        }
                    }
                }
                .padding(.top, 6)
            }
        }
        .padding(.top, 4)
        .padding(.horizontal, 4)
    }

    private func summary(_ meeting: MeetingMemory, open: @escaping (MeetingMoment) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if !meeting.summary.isEmpty {
                Bullets(lines: meeting.summary).padding(.top, 20)
            }
            if !meeting.decisions.isEmpty {
                SectionLabel("Decisions").padding(.top, 24).padding(.leading, 4).padding(.bottom, 10)
                Bullets(lines: meeting.decisions)
            }
            if !meeting.tasks.isEmpty {
                SectionLabel("Tasks", count: meeting.tasks.count).padding(.top, 24).padding(.leading, 4).padding(.bottom, 8)
                Rows(items: meeting.tasks, inset: taskInset) { task in
                    HStack(spacing: 0) {
                        CheckCircle(on: task.done, tint: Palette.ok).frame(width: taskInset)
                        Text(task.title)
                            .font(Typo.body)
                            .foregroundStyle(task.done ? Palette.secondary : Palette.primary)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if let due = task.due, !due.isEmpty, !task.done { DueBadge(due: due).padding(.leading, 8) }
                    }
                    .padding(.vertical, 13)
                    .padding(.trailing, Space.inset)
                    .frame(minHeight: 48)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(([task.title, task.done ? "done" : "not done"] + (task.due.map { ["due \(Format.day(stamp: $0))"] } ?? []))
                        .joined(separator: ", "))
                }
            }
            if !meeting.moments.isEmpty {
                SectionLabel("Moments").padding(.top, 24).padding(.leading, 4).padding(.bottom, 8)
                Rows(items: meeting.moments, inset: Space.inset) { moment in
                    Button { open(moment) } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Image(systemName: "bookmark.fill").font(.caption2).foregroundStyle(Palette.accent)
                            Text(Self.stamp(moment.at, in: meeting) ?? Format.time(moment.at))
                                .font(Typo.stamp)
                                .foregroundStyle(Palette.tertiary)
                            Text(moment.text)
                                .font(Typo.body)
                                .foregroundStyle(Palette.primary)
                                .multilineTextAlignment(.leading)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.vertical, 13)
                        .padding(.horizontal, Space.inset)
                        .frame(minHeight: 48)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(PressStyle())
                    .disabled(meeting.transcript.isEmpty)
                    .accessibilityHint(meeting.transcript.isEmpty ? "" : "Shows it in the transcript")
                }
            }
        }
    }

    /// Each line with its time into the meeting hanging in the margin, and the speaker's name where it changes.
    private func transcript(_ meeting: MeetingMemory) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            ForEach(Array(meeting.transcript.enumerated()), id: \.offset) { index, line in
                let sameSpeaker = index > 0 && meeting.transcript[index - 1].who == line.who
                TranscriptLine(seconds: Self.seconds(line.at, in: meeting), who: sameSpeaker || line.who.isEmpty ? nil : line.who,
                               text: line.text, dim: false)
                    .id(index)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 4)
        .padding(.top, 16)
        .textSelection(.enabled)
    }

    /// Seconds into the meeting, or nil for a time the Mac could not place inside it.
    private static func seconds(_ at: Date, in meeting: MeetingMemory) -> TimeInterval? {
        let seconds = at.timeIntervalSince(meeting.start)
        return (0...86_400).contains(seconds) ? seconds : nil
    }

    private static func stamp(_ at: Date, in meeting: MeetingMemory) -> String? {
        seconds(at, in: meeting).map(Format.clock)
    }

    /// The last line said by the time of a moment, as its place in the transcript.
    private static func line(nearest moment: MeetingMoment, in meeting: MeetingMemory) -> Int? {
        guard !meeting.transcript.isEmpty else { return nil }
        return meeting.transcript.lastIndex { $0.at <= moment.at.addingTimeInterval(1) } ?? 0
    }
}

/// A review approved on this iPhone, as it was sent: what was kept, what was dropped, and what was answered.
struct ArchivedReviewScreen: View {
    @Environment(AppStore.self) private var store
    let id: String

    var body: some View {
        Group {
            if let review = store.archivedReview(id) {
                record(review)
            } else {
                Missing(text: "This review is no longer on this iPhone.")
            }
        }
        .background(Palette.paper.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
    }

    private func record(_ review: ArchivedReview) -> some View {
        let meeting = review.meeting
        let answered = review.questions.filter { !(review.answers[$0.id] ?? "").isEmpty }
        let notes = review.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        return ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(meeting.title)
                        .font(Typo.title)
                        .foregroundStyle(Palette.primary)
                        .accessibilityAddTraits(.isHeader)
                    Text(([Format.day(stamp: meeting.date), Format.people(meeting.people)] + [meeting.project]).compactMap { $0 }.joined(separator: " · "))
                        .font(Typo.meta)
                        .foregroundStyle(Palette.secondary)
                        .padding(.top, 4)
                    HStack(spacing: 8) {
                        ApprovedMark()
                        Text("\(Format.day(review.approvedAt)) at \(Format.time(review.approvedAt))")
                            .font(Typo.small)
                            .monospacedDigit()
                            .foregroundStyle(Palette.tertiary)
                    }
                    .padding(.top, 10)
                    .accessibilityElement(children: .combine)
                }
                .padding(.top, 4)
                .padding(.horizontal, 4)

                if !meeting.summary.isEmpty { FoldingSummary(text: meeting.summary).padding(.top, 16) }

                SectionLabel("Tasks", count: review.tasks.isEmpty ? nil : review.tasks.count)
                    .padding(.top, 24).padding(.leading, 4).padding(.bottom, 8)
                if review.tasks.isEmpty {
                    Text("No tasks came out of this meeting.")
                        .font(Typo.body)
                        .foregroundStyle(Palette.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(Space.inset)
                        .surface()
                } else {
                    Rows(items: review.tasks, inset: taskInset) { task in
                        let note = task.note.trimmingCharacters(in: .whitespacesAndNewlines)
                        HStack(alignment: .top, spacing: 0) {
                            CheckCircle(on: task.keep).frame(width: taskInset, height: 48)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(task.title)
                                    .font(Typo.body)
                                    .foregroundStyle(task.keep ? Palette.primary : Palette.tertiary)
                                    .strikethrough(!task.keep, color: Palette.tertiary)
                                    .multilineTextAlignment(.leading)
                                if task.keep, !note.isEmpty {
                                    Text(note)
                                        .font(Typo.meta)
                                        .foregroundStyle(Palette.secondary)
                                        .multilineTextAlignment(.leading)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 13)
                            if task.keep, let due = task.due {
                                DueBadge(due: due).padding(.top, 12).padding(.leading, 8)
                            }
                        }
                        .padding(.trailing, Space.inset)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(([task.title, task.keep ? "approved" : "dropped"]
                            + (task.keep ? task.due.map { ["due \(Format.day(stamp: $0))"] } ?? [] : [])
                            + (task.keep && !note.isEmpty ? [note] : [])).joined(separator: ", "))
                    }
                }

                if !answered.isEmpty {
                    SectionLabel("Questions").padding(.top, 28).padding(.leading, 4).padding(.bottom, 8)
                    Rows(items: answered, inset: Space.inset) { question in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(question.text)
                                .font(Typo.meta)
                                .foregroundStyle(Palette.secondary)
                                .multilineTextAlignment(.leading)
                            Text(review.answers[question.id] ?? "")
                                .font(Typo.body)
                                .foregroundStyle(Palette.primary)
                                .multilineTextAlignment(.leading)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 13)
                        .padding(.horizontal, Space.inset)
                        .accessibilityElement(children: .combine)
                    }
                }

                if !notes.isEmpty {
                    SectionLabel("Anything else").padding(.top, 28).padding(.leading, 4).padding(.bottom, 8)
                    Text(notes)
                        .font(Typo.body)
                        .foregroundStyle(Palette.primary)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(Space.inset)
                        .surface()
                }
            }
            .padding(.horizontal, Space.margin)
            .padding(.bottom, 32)
        }
        .topFade()
    }
}

/// Where a task's text starts, so the dividers share the circle's column, as on a review.
private let taskInset: CGFloat = 52

/// Rows on the shared surface, with a hairline between them that starts where their text does.
private struct Rows<Item, Row: View>: View {
    let items: [Item]
    let inset: CGFloat
    @ViewBuilder let row: (Item) -> Row

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                if index > 0 { Hairline().padding(.leading, inset) }
                row(item)
            }
        }
        .surface()
        .clipShape(RoundedRectangle(cornerRadius: Radius.surface, style: .continuous))
    }
}

/// Summary and decision lines, flat on the page, each behind a hanging dot.
private struct Bullets: View {
    let lines: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text("•").font(Typo.body).foregroundStyle(Palette.tertiary).accessibilityHidden(true)
                    Text(line)
                        .font(Typo.body)
                        .lineSpacing(4)
                        .foregroundStyle(Palette.primary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(.horizontal, 4)
        .textSelection(.enabled)
    }
}

/// A small way on from a meeting to something filed with it.
private struct LinkChip<Content: View>: View {
    let spoken: String
    let action: () -> Void
    @ViewBuilder let label: Content

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                label
                Image(systemName: "chevron.right").font(.caption2.weight(.bold)).foregroundStyle(Palette.tertiary)
            }
            .font(Typo.smallMedium)
            .padding(.horizontal, 12)
            .frame(height: 32)
            .background(Palette.fill, in: Capsule())
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressStyle())
        .accessibilityLabel(spoken)
    }
}

/// What a meeting's or a review's screen shows once the phone no longer holds it.
private struct Missing: View {
    let text: String

    var body: some View {
        Text(text)
            .font(Typo.body)
            .foregroundStyle(Palette.secondary)
            .multilineTextAlignment(.center)
            .padding(Space.margin)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
