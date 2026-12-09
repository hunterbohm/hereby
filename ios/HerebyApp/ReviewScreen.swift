import HerebyCore
import SwiftUI

/// The tasks a meeting produced, for the owner to approve or drop. The order and the answer follow Hereby's phone
/// approval form, so a review answered here reads the same to the agent as one answered in a browser.
struct ReviewScreen: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let id: String

    private enum Phase: Equatable {
        case editing, sending, sent
        case alreadyAnswered
        case gone
        case failed(String)
    }

    @State private var phase = Phase.editing
    /// The one task unfolded to show why it was proposed and to edit it.
    @State private var openTask: String?

    var body: some View {
        Group {
            switch phase {
            case .sent:
                Confirmation(kind: .sent) { dismiss() }
            case .alreadyAnswered:
                Confirmation(kind: .alreadyAnswered) { dismiss() }
            case .gone:
                Confirmation(kind: .gone) { dismiss() }
            case .editing, .sending, .failed:
                if let pending = store.review(id) {
                    form(pending)
                } else {
                    Confirmation(kind: .gone) { dismiss() }
                }
            }
        }
        .background(Palette.paper.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
    }

    private func draft(_ pending: PendingReview) -> Binding<ReviewDraft> {
        Binding { store.draft(for: pending) } set: { store.drafts[pending.id] = $0 }
    }

    private func form(_ pending: PendingReview) -> some View {
        let review = pending.review
        let draft = draft(pending)
        return ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                header(review.meeting)
                if !review.meeting.summary.isEmpty { FoldingSummary(text: review.meeting.summary).padding(.top, 16) }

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
                    VStack(spacing: 0) {
                        ForEach(draft.tasks) { $task in
                            if task.id != draft.wrappedValue.tasks.first?.id {
                                Hairline().padding(.leading, TaskRow.textInset)
                            }
                            TaskRow(task: $task, proposed: review.tasks.first { $0.id == task.id },
                                    meetingProject: review.meeting.project, isOpen: openTask == task.id) {
                                withAnimation(.snappy(duration: 0.26)) { openTask = openTask == task.id ? nil : task.id }
                            }
                        }
                    }
                    .surface()
                    .clipShape(RoundedRectangle(cornerRadius: Radius.surface, style: .continuous))
                }

                if !review.questions.isEmpty {
                    SectionLabel("Questions").padding(.top, 28).padding(.leading, 4).padding(.bottom, 8)
                    VStack(spacing: 12) {
                        ForEach(review.questions) { question in
                            QuestionCard(question: question, answer: Binding {
                                draft.wrappedValue.answers[question.id] ?? ""
                            } set: {
                                draft.wrappedValue.answers[question.id] = $0.isEmpty ? nil : $0
                            })
                        }
                    }
                }

                SectionLabel("Anything else").padding(.top, 28).padding(.leading, 4).padding(.bottom, 8)
                TextField("Note for your agent", text: draft.notes, axis: .vertical)
                    .font(Typo.body)
                    .lineLimit(1...8)
                    .padding(Space.inset)
                    .surface()
            }
            .padding(.horizontal, Space.margin)
            .padding(.bottom, 24)
        }
        .scrollDismissesKeyboard(.interactively)
        .topFade()
        .safeAreaInset(edge: .bottom, spacing: 0) {
            SendBar(kept: draft.wrappedValue.keptCount, total: draft.wrappedValue.tasks.count, phase: barPhase) {
                Task { await send(pending) }
            }
        }
    }

    private var barPhase: SendBar.Phase {
        switch phase {
        case .sending: .sending
        case .failed(let why): .failed(why)
        case .editing, .sent, .alreadyAnswered, .gone: .ready
        }
    }

    private func header(_ meeting: ReviewMeeting) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(meeting.title)
                .font(Typo.title)
                .foregroundStyle(Palette.primary)
                .accessibilityAddTraits(.isHeader)
            Text(([Format.day(stamp: meeting.date), Format.people(meeting.people)] + [meeting.project]).compactMap { $0 }.joined(separator: " · "))
                .font(Typo.meta)
                .foregroundStyle(Palette.secondary)
                .padding(.top, 4)
        }
        .padding(.top, 4)
        .padding(.horizontal, 4)
    }

    private func send(_ pending: PendingReview) async {
        guard phase != .sending else { return }
        phase = .sending
        switch await store.send(pending) {
        case .sent: withAnimation(.snappy) { phase = .sent }
        case .alreadyAnswered: withAnimation(.snappy) { phase = .alreadyAnswered }
        case .gone: withAnimation(.snappy) { phase = .gone }
        case .failed(let why): phase = .failed(why)
        }
    }
}

/// One proposed task, one line tall until it is asked for. The circle on the left is the decision: filled means
/// approved, hollow means dropped. Tapping the rest unfolds why it was proposed, and its title, note and due date.
private struct TaskRow: View {
    @Binding var task: ReviewDraft.TaskDraft
    let proposed: ReviewTask?
    let meetingProject: String?
    let isOpen: Bool
    let toggle: () -> Void

    /// Where a task's text starts, so the dividers and every line under the title share the circle's column.
    static let textInset: CGFloat = 52

    @State private var pickingDate = false

    /// A dropped task stays folded.
    private var open: Bool { isOpen && task.keep }
    private var hasNote: Bool { !task.note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var shownTitle: String {
        task.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? proposed?.title ?? "Task" : task.title
    }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            Button {
                withAnimation(.snappy(duration: 0.22)) { task.keep.toggle() }
                if !task.keep, isOpen { toggle() }
            } label: {
                CheckCircle(on: task.keep)
                    .frame(width: Self.textInset, height: 48)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .sensoryFeedback(.selection, trigger: task.keep)
            .accessibilityLabel(task.keep ? "Approved. Drop this task" : "Dropped. Approve this task")

            if open { unfolded } else { folded }
        }
        .sheet(isPresented: $pickingDate) { DueDateSheet(due: $task.due) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Task: \(shownTitle). \(task.keep ? "Approved" : "Dropped")")
    }

    private var folded: some View {
        Button(action: toggle) {
            HStack(spacing: 8) {
                Text(shownTitle)
                    .font(Typo.body)
                    .foregroundStyle(task.keep ? Palette.primary : Palette.tertiary)
                    .strikethrough(!task.keep, color: Palette.tertiary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if task.keep {
                    if hasNote {
                        Image(systemName: "text.alignleft").font(.caption).foregroundStyle(Palette.tertiary)
                    }
                    if let due = task.due { DueBadge(due: due) }
                    Chevron(open: false)
                }
            }
            .padding(.vertical, 13)
            .padding(.trailing, Space.inset)
            .frame(minHeight: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressStyle())
        .disabled(!task.keep)
        .accessibilityLabel(([shownTitle] + (task.due.map { ["due \(Format.day(stamp: $0))"] } ?? []) + (hasNote ? ["has a note"] : []))
            .joined(separator: ", "))
        .accessibilityHint(task.keep ? "Shows why, and its note and due date" : "")
    }

    private var unfolded: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 0) {
                TextField(proposed?.title ?? "Task", text: $task.title, axis: .vertical)
                    .font(Typo.body)
                    .foregroundStyle(Palette.primary)
                    .padding(.top, 13)
                    .accessibilityLabel("Task title")
                Button(action: toggle) {
                    Chevron(open: true)
                        .frame(width: 44, height: 48)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressStyle())
                .accessibilityLabel("Hide details")
            }
            VStack(alignment: .leading, spacing: 10) {
                if let detail = proposed?.detail, !detail.isEmpty {
                    Text(detail)
                        .font(Typo.meta)
                        .foregroundStyle(Palette.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                TextField("Note for your agent", text: $task.note, axis: .vertical)
                    .font(Typo.meta)
                    .lineLimit(1...6)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .fillField()
                HStack(spacing: 12) {
                    Chip(icon: "calendar", text: task.due.map(Format.day(stamp:)) ?? "Due date", isSet: task.due != nil,
                         label: task.due.map { "Due \(Format.day(stamp: $0)). Change" } ?? "Set a due date") {
                        pickingDate = true
                    }
                    if let project = proposed?.project, !project.isEmpty, project != meetingProject {
                        Text(project)
                            .font(Typo.small)
                            .foregroundStyle(Palette.tertiary)
                            .lineLimit(1)
                            .accessibilityLabel("Project, \(project)")
                    }
                    Spacer(minLength: 0)
                }
            }
            .padding(.top, 2)
            .padding(.trailing, Space.inset)
            .padding(.bottom, 8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .transition(.opacity)
    }
}

/// The due date under an unfolded task: its day when set, an invitation when not.
private struct Chip: View {
    let icon: String
    let text: String
    let isSet: Bool
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon).font(.caption)
                Text(text).font(Typo.smallMedium).monospacedDigit()
            }
            .foregroundStyle(isSet ? Palette.primary : Palette.secondary)
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(Palette.fill, in: Capsule())
            .frame(minHeight: 40)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressStyle())
        .accessibilityLabel(label)
    }
}

private struct DueDateSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var due: String?
    @State private var picked = Date.now

    var body: some View {
        NavigationStack {
            DatePicker("Due date", selection: $picked, displayedComponents: .date)
                .datePickerStyle(.graphical)
                .padding(.horizontal, 12)
                .frame(maxHeight: .infinity, alignment: .top)
                .navigationTitle("Due date")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Clear") {
                            due = nil
                            dismiss()
                        }
                        .disabled(due == nil)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") {
                            due = DayStamp.string(picked)
                            dismiss()
                        }
                    }
                }
        }
        .presentationDetents([.medium, .large])
        .onAppear { picked = due.flatMap { DayStamp.date($0) } ?? .now }
    }
}

private struct QuestionCard: View {
    let question: ReviewQuestion
    @Binding var answer: String

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(question.text)
                .font(Typo.body)
                .foregroundStyle(Palette.primary)
                .padding(.horizontal, Space.inset)
                .padding(.top, 14)
                .padding(.bottom, 12)
            if question.options.isEmpty {
                TextField("Your answer", text: $answer, axis: .vertical)
                    .font(Typo.body)
                    .lineLimit(2...8)
                    .padding(12)
                    .fillField()
                    .padding(.horizontal, Space.inset)
                    .padding(.bottom, Space.inset)
            } else {
                ForEach(question.options, id: \.self) { option in
                    Hairline().padding(.leading, TaskRow.textInset)
                    Button {
                        answer = answer == option ? "" : option
                    } label: {
                        HStack(spacing: 0) {
                            Circle()
                                .strokeBorder(answer == option ? Palette.accent : Palette.tertiary.opacity(0.7),
                                              lineWidth: answer == option ? 6.5 : 1.5)
                                .frame(width: 22, height: 22)
                                .frame(width: TaskRow.textInset)
                            Text(option)
                                .font(Typo.body)
                                .foregroundStyle(Palette.primary)
                                .multilineTextAlignment(.leading)
                            Spacer(minLength: Space.inset)
                        }
                        .frame(minHeight: 48)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(PressStyle())
                    .accessibilityAddTraits(answer == option ? .isSelected : [])
                }
            }
        }
        .surface()
        .sensoryFeedback(.selection, trigger: answer) { _, _ in !question.options.isEmpty }
        .animation(.snappy(duration: 0.2), value: answer)
    }
}

/// The one action, on its own opaque shelf. The page fades out above it, so no task ever sits behind the button.
private struct SendBar: View {
    enum Phase: Equatable {
        case ready, sending
        case failed(String)
    }

    let kept: Int
    let total: Int
    let phase: Phase
    let send: () -> Void

    /// Says exactly what the tap does.
    private var title: String {
        if total == 0 || kept == 0 { return "Send" }
        if kept == total { return "Approve \(Format.tasks(kept))" }
        return "Approve \(kept) of \(total)"
    }

    var body: some View {
        VStack(spacing: 8) {
            if case .failed(let why) = phase {
                Text("Couldn't send. Your choices are kept. \(why)")
                    .font(Typo.small)
                    .foregroundStyle(Palette.bad)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button(action: send) {
                ZStack {
                    Text(title)
                        .monospacedDigit()
                        .contentTransition(.numericText())
                        .opacity(phase == .sending ? 0 : 1)
                    if phase == .sending { ProgressView().tint(Palette.onAccent) }
                }
            }
            .buttonStyle(FilledButtonStyle())
            .disabled(phase == .sending)
            .accessibilityLabel(total == 0 ? "Send" : "\(title). \(kept) approved, \(total - kept) dropped")
        }
        .padding(.horizontal, Space.margin)
        .padding(.top, 8)
        .padding(.bottom, 8)
        .background(alignment: .top) {
            VStack(spacing: 0) {
                LinearGradient(colors: [Palette.paper.opacity(0), Palette.paper], startPoint: .top, endPoint: .bottom)
                    .frame(height: 28)
                Palette.paper
            }
            .padding(.top, -28)
            .ignoresSafeArea(edges: .bottom)
            .allowsHitTesting(false)
        }
        .animation(.snappy, value: phase)
        .animation(.snappy, value: kept)
    }
}

private struct Confirmation: View {
    enum Kind { case sent, alreadyAnswered, gone }

    let kind: Kind
    let done: () -> Void

    @State private var shown = false

    private var isWarning: Bool { kind != .sent }
    private var icon: String {
        switch kind {
        case .sent: "checkmark"
        case .alreadyAnswered: "exclamationmark"
        case .gone: "tray"
        }
    }
    private var tint: Color {
        switch kind {
        case .sent: Palette.ok
        case .alreadyAnswered: Palette.warn
        case .gone: Palette.secondary
        }
    }
    private var heading: String {
        switch kind {
        case .sent: "Sent"
        case .alreadyAnswered: "Already answered"
        case .gone: "Already handled"
        }
    }
    private var message: String {
        switch kind {
        case .sent: "Your agent will file what you approved."
        case .alreadyAnswered: "This review was already submitted elsewhere, so your changes here were not sent."
        case .gone: "This review was already picked up or removed."
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Spacer()
            Image(systemName: icon)
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 56, height: 56)
                .background(tint.opacity(0.12), in: Circle())
                .scaleEffect(shown ? 1 : 0.7)
                .opacity(shown ? 1 : 0)
                .accessibilityHidden(true)
            Text(heading)
                .font(Typo.title)
                .foregroundStyle(Palette.primary)
                .padding(.top, 20)
            Text(message)
                .font(Typo.body)
                .foregroundStyle(Palette.secondary)
                .multilineTextAlignment(.center)
                .padding(.top, 8)
            Spacer()
            Button("Done", action: done)
                .buttonStyle(FilledButtonStyle(fill: Palette.fill, text: Palette.primary))
        }
        .padding(.horizontal, Space.margin)
        .padding(.vertical, 8)
        .sensoryFeedback(isWarning ? .warning : .success, trigger: shown)
        .onAppear { withAnimation(.snappy(duration: 0.3)) { shown = true } }
    }
}
