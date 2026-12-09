import HerebyCore
import SwiftUI
import UIKit

/// A live in-person recording. It opens already recording. Rough notes sit on top; under them a tray holds the
/// instrument: the tally dot and the clock, the room's sound as it is heard, and pause, mark and stop at the thumb.
/// One row above the tray asks for live help, and its answer lands over the notes until it is put away.
struct RecorderSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var session: RecorderSession

    fileprivate enum Pane: String, CaseIterable { case notes = "Notes", transcript = "Transcript" }

    @State private var pane = Pane.notes
    @State private var isStopping = false
    @State private var wave = LiveWave()
    /// Whether the live-help chips have given way to the field for a typed question.
    @State private var asking = false
    /// The last question typed, to head its answer.
    @State private var asked = ""
    @FocusState private var notesFocused: Bool
    @FocusState private var titleFocused: Bool
    @FocusState private var askFocused: Bool

    var body: some View {
        Group {
            switch session.phase {
            case .microphoneRefused:
                Recovery(title: "Hereby needs the microphone",
                         detail: "Nothing was recorded. Turn the microphone on for Hereby in Settings, then record again.",
                         action: "Open Settings") { UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!) }
            case .failed(let reason):
                Recovery(title: "The recording couldn't start", detail: reason, action: nil) {}
            case .starting, .recording, .paused, .stopped:
                recorder
            }
        }
        .background(Palette.paper.ignoresSafeArea())
        .interactiveDismissDisabled()
    }

    private var recorder: some View {
        VStack(spacing: 0) {
            TextField(session.fallbackTitle, text: $session.recording.title)
                .focused($titleFocused)
                .font(Typo.heading)
                .foregroundStyle(Palette.primary)
                .submitLabel(.done)
                .padding(.horizontal, Space.margin)
                .padding(.top, 16)
                .accessibilityLabel("Title")
            if let notice {
                Text(notice.text)
                    .font(Typo.meta)
                    .foregroundStyle(notice.isError ? Palette.bad : Palette.warn)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Space.margin)
                    .padding(.top, 8)
            }
            if !session.brief.isEmpty || !session.owed.isEmpty {
                BriefPeek(brief: session.brief, owed: session.owed)
                    .padding(.horizontal, Space.margin)
                    .padding(.top, 8)
            }
            PaneTabs(pane: $pane).padding(.top, 8)
            if let help {
                AnswerCard(label: help.label, phase: help.phase, onDevice: help.onDevice, maxTextHeight: 220) {
                    session.dismissLiveHelp()
                }
                .padding(.horizontal, Space.inset)
                .padding(.vertical, 14)
                .surface()
                .padding(.horizontal, Space.margin)
                .padding(.top, 12)
                .gesture(DragGesture(minimumDistance: 16).onEnded { drag in
                    if drag.translation.height < -24 { session.dismissLiveHelp() }
                })
                .transition(reduceMotion ? .opacity : .offset(y: -8).combined(with: .opacity))
                .accessibilityHint("Swipe up to dismiss")
            }
            Group {
                switch pane {
                case .notes: NotesEditor(text: $session.recording.notes, focused: $notesFocused)
                case .transcript: LiveTranscript(session: session)
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 0) {
                    if session.phase != .stopped {
                        LiveHelpBar(session: session, asking: $asking, focused: $askFocused) { asked = $0 }
                    }
                    CaptureTray(session: session, wave: wave, typing: notesFocused || titleFocused || askFocused,
                                isStopping: isStopping, stop: stop)
                }
            }
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.26), value: session.liveHelpState)
        .onChange(of: session.liveHelpState) { _, state in
            if case .answered(_, let text, _) = state, !text.isEmpty {
                AccessibilityNotification.Announcement(text).post()
            }
        }
        .onChange(of: session.recording.title) { session.edited() }
        .onChange(of: session.recording.notes) { session.edited() }
        .onChange(of: session.recording.marks.count) { old, new in
            if new > old { wave.mark() }
        }
        .onAppear {
            if store.isDemo, session.recording.duration > 0 { wave.seedDemo() }
        }
        .task(id: session.isRecording) {
            guard session.isRecording else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(reduceMotion ? 400 : 100))
                guard !Task.isCancelled else { return }
                wave.hear(session.level, demo: store.isDemo)
            }
        }
        .sensoryFeedback(.selection, trigger: session.isRecording)
    }

    private var notice: (text: String, isError: Bool)? {
        if let problem = session.saveProblem { return (problem, true) }
        if let problem = session.audioWriteProblem { return (problem, true) }
        if let problem = session.resumeProblem { return (problem, false) }
        if case .paused(bySystem: true) = session.phase { return ("Paused. Something else took the microphone.", false) }
        return nil
    }

    /// Live help as its card shows it. Once the recording has stopped, an answer still on its way is not coming.
    private var help: (label: String, phase: AnswerCard.Phase, onDevice: Bool)? {
        let state = session.liveHelpState
        guard let kind = state.subject, !(session.phase == .stopped && state.isBusy) else { return nil }
        let label = kind == .ask && !asked.isEmpty ? asked : kind.liveHelpName
        switch state {
        case .idle: return nil
        case .asking: return (label, .asking, false)
        case .streaming(_, let text): return (label, .streaming(text), false)
        case .answered(_, let text, let onDevice): return (label, .answered(text), onDevice)
        case .failed(_, let why): return (label, .failed(why), false)
        }
    }

    private func stop() {
        isStopping = true
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        Task {
            await store.stopRecording()
            isStopping = false
        }
    }
}

/// The last seconds of the room's level, kept while the recording screen is up. The newest is last.
@MainActor @Observable
final class LiveWave {
    private(set) var levels: [Double] = []
    /// Positions in `levels` where a mark was made.
    private(set) var marks: [Int] = []

    private static let capacity = 160
    private var heard = 0

    func hear(_ level: Double, demo: Bool) {
        heard += 1
        // The demo's scripted level holds flat for a whole word, so it borrows the invented shape between words.
        push(demo ? level * (0.45 + 0.55 * Waveform.demoLevel(at: heard * 3)) : level)
    }

    func mark() {
        if levels.isEmpty { push(0) }
        marks.append(levels.count - 1)
    }

    /// `--demo-screen recorder` opens twelve minutes into a conversation, so its strip starts full instead of empty.
    func seedDemo() {
        guard levels.isEmpty else { return }
        levels = (0..<Self.capacity).map(Waveform.demoLevel(at:))
    }

    private func push(_ level: Double) {
        levels.append(min(1, max(0, level)))
        guard levels.count > Self.capacity else { return }
        levels.removeFirst()
        marks = marks.compactMap { $0 > 0 ? $0 - 1 : nil }
    }
}

private extension AskKind {
    /// The four asks that need no typing, in the order the chips show them.
    static let liveChips: [AskKind] = [.say, .recap, .asked, .check]

    var liveHelpName: String {
        switch self {
        case .say: "What to say"
        case .recap: "Recap"
        case .asked: "Questions"
        case .check: "Check"
        case .ask, .past, .backfill: "Ask"
        }
    }

    var liveHelpHint: String {
        switch self {
        case .say: "Suggests what to say next"
        case .recap: "Sums up what was said so far"
        case .asked: "Lists the questions the others asked"
        case .check: "Lists the numbers said, to check them"
        case .ask, .past, .backfill: ""
        }
    }
}

/// The Mac's brief for the meeting this recording was started from, in one line until it is asked for: the start of
/// it, how much is owed, and an arrow that unfolds the rest.
private struct BriefPeek: View {
    let brief: [String]
    let owed: [String]

    @State private var open = false

    private var preview: String { brief.first ?? owed.first ?? "" }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.snappy(duration: 0.26)) { open.toggle() }
            } label: {
                HStack(spacing: 10) {
                    Text("Brief")
                        .font(Typo.metaMedium)
                        .foregroundStyle(Palette.primary)
                    Text(open ? "" : preview)
                        .font(Typo.meta)
                        .foregroundStyle(Palette.tertiary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if !owed.isEmpty { OwedPill(count: owed.count) }
                    Chevron(open: open)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(PressStyle())
            .accessibilityLabel("Brief")
            .accessibilityValue(([preview] + (owed.isEmpty ? [] : ["you owe \(owed.count)"])).joined(separator: ", "))
            .accessibilityHint(open ? "Folds the brief" : "Unfolds the brief")
            if open {
                BriefList(brief: brief, owed: owed)
                    .padding(.bottom, 12)
                    .transition(.opacity)
            }
        }
        .padding(.horizontal, 12)
        .fillField()
    }
}

/// Live help, one row above the tray: four asks that take one tap, and `Ask…`, which turns the row into a field for a
/// typed question.
private struct LiveHelpBar: View {
    let session: RecorderSession
    @Binding var asking: Bool
    var focused: FocusState<Bool>.Binding
    /// Told the question as it is sent, so its answer can be headed with it.
    let sent: (String) -> Void

    @State private var question = ""

    private var typed: String { question.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        Group {
            if asking { field } else { chips }
        }
        .frame(height: 48)
        .background(Palette.paper)
        .sensoryFeedback(.selection, trigger: session.liveHelpState.subject) { _, kind in kind != nil }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Live help")
    }

    private var chips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(AskKind.liveChips, id: \.self) { kind in
                    chip(kind.liveHelpName, hint: kind.liveHelpHint) { session.askLiveHelp(kind: kind) }
                }
                chip("Ask…", hint: "Opens a field for your own question") { asking = true }
                    .accessibilityLabel("Ask a question")
            }
            .padding(.horizontal, Space.margin)
        }
    }

    private func chip(_ title: String, hint: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(Typo.smallMedium)
                .foregroundStyle(Palette.primary)
                .padding(.horizontal, 14)
                .frame(height: 32)
                .background(Palette.fill, in: Capsule())
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(PressStyle())
        .accessibilityHint(hint)
    }

    private var field: some View {
        HStack(spacing: 0) {
            TextField("Ask about this meeting", text: $question)
                .focused(focused)
                .font(Typo.body)
                .foregroundStyle(Palette.primary)
                .submitLabel(.send)
                .onSubmit(send)
                .padding(.horizontal, 14)
                .frame(height: 36)
                .background(Palette.fill, in: Capsule())
                .accessibilityLabel("Question")
            Button(action: send) {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.title2)
                    .foregroundStyle(Palette.accent)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PressStyle())
            .disabled(typed.isEmpty)
            .opacity(typed.isEmpty ? 0.35 : 1)
            .accessibilityLabel("Ask")
            Button(action: close) {
                Image(systemName: "xmark")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Palette.secondary)
                    .frame(width: 40, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PressStyle())
            .accessibilityLabel("Close")
        }
        .padding(.leading, Space.margin)
        .padding(.trailing, 4)
        .onAppear { focused.wrappedValue = true }
        .onChange(of: focused.wrappedValue) { _, isFocused in
            if !isFocused, typed.isEmpty { asking = false }
        }
    }

    private func send() {
        let asked = typed
        guard !asked.isEmpty else { return }
        sent(asked)
        session.askLiveHelp(kind: .ask, question: asked)
        close()
    }

    private func close() {
        question = ""
        asking = false
        focused.wrappedValue = false
    }
}

/// Notes or Transcript: two words and a hairline under the one in view.
private struct PaneTabs: View {
    @Binding var pane: RecorderSheet.Pane
    @Namespace private var underline

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 24) {
                ForEach(RecorderSheet.Pane.allCases, id: \.self) { tab in
                    Button {
                        withAnimation(.snappy(duration: 0.22)) { pane = tab }
                    } label: {
                        Text(tab.rawValue)
                            .font(Typo.metaMedium)
                            .foregroundStyle(pane == tab ? Palette.primary : Palette.tertiary)
                            .frame(minHeight: 40)
                            .overlay(alignment: .bottom) {
                                if pane == tab {
                                    Capsule().fill(Palette.primary).frame(height: 2)
                                        .matchedGeometryEffect(id: "underline", in: underline)
                                }
                            }
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(pane == tab ? .isSelected : [])
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Space.margin)
            Hairline()
        }
        .sensoryFeedback(.selection, trigger: pane)
    }
}

/// Rough notes, saved as typed. A line that starts with a dash carries its dash to the next line.
private struct NotesEditor: View {
    @Binding var text: String
    var focused: FocusState<Bool>.Binding

    var body: some View {
        TextEditor(text: $text)
            .focused(focused)
            .font(Typo.body)
            .lineSpacing(5)
            .foregroundStyle(Palette.primary)
            .scrollContentBackground(.hidden)
            .scrollDismissesKeyboard(.interactively)
            .padding(.horizontal, Space.margin - 5)
            .padding(.top, 8)
            .overlay(alignment: .topLeading) {
                if text.isEmpty {
                    Text("Rough notes. Hereby keeps the transcript.")
                        .font(Typo.body)
                        .foregroundStyle(Palette.tertiary)
                        .padding(.horizontal, Space.margin)
                        .padding(.top, 16)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .onChange(of: focused.wrappedValue) { _, isFocused in
                if isFocused, text.isEmpty { text = "- " }
            }
            .onChange(of: text) { old, new in
                if let continued = Self.continuingBullet(from: old, to: new) { text = continued }
            }
            .accessibilityLabel("Notes")
    }

    /// When Return ends a `- ` line, start the next one with a dash. Return on an empty bullet ends the list instead.
    static func continuingBullet(from old: String, to new: String) -> String? {
        guard new.count == old.count + 1, new.hasSuffix("\n"), new.dropLast() == old[...] else { return nil }
        let lastLine = old.split(separator: "\n", omittingEmptySubsequences: false).last ?? ""
        if lastLine == "- " || lastLine == "-" { return String(old.dropLast(lastLine.count)) }
        return lastLine.hasPrefix("- ") ? new + "- " : nil
    }
}

private struct LiveTranscript: View {
    let session: RecorderSession

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                ForEach(Array(session.recording.lines.enumerated()), id: \.offset) { _, line in
                    TranscriptLine(seconds: line.t0, text: line.text, dim: false)
                }
                if !session.partial.isEmpty {
                    TranscriptLine(seconds: nil, text: session.partial, dim: true)
                }
                if session.recording.lines.isEmpty, session.partial.isEmpty {
                    Text(emptyMessage)
                        .font(Typo.body)
                        .foregroundStyle(Palette.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Space.margin)
            .padding(.vertical, 16)
        }
        .defaultScrollAnchor(.bottom)
    }

    private var emptyMessage: String {
        switch session.transcript {
        case .refused: "Speech recognition is off for Hereby in Settings. The audio is still recording."
        case .unsupported: "No live transcript on this device. The audio is still recording."
        case .listening, nil: "Listening"
        }
    }
}

/// One transcript line with its time hanging in the margin, the way the Mac sets it.
struct TranscriptLine: View {
    let seconds: TimeInterval?
    /// The speaker, where the transcript knows one and it is worth saying.
    var who: String?
    let text: String
    let dim: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(seconds.map(Format.clock) ?? "")
                .font(Typo.stamp)
                .foregroundStyle(Palette.tertiary)
                .frame(width: 44, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                if let who {
                    Text(who).font(Typo.smallSemibold).foregroundStyle(Palette.secondary)
                }
                Text(text)
                    .font(Typo.body)
                    .lineSpacing(4)
                    .foregroundStyle(dim ? Palette.tertiary : Palette.primary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }
}

/// The instrument under the notes: the tally dot and the clock, the room's sound, and pause, mark and stop. While the
/// keyboard is up it folds to one row above the keys, so the notes keep the screen.
private struct CaptureTray: View {
    let session: RecorderSession
    let wave: LiveWave
    let typing: Bool
    let isStopping: Bool
    let stop: () -> Void

    @State private var confirmed: TimeInterval?

    private var canPause: Bool {
        switch session.phase {
        case .recording, .paused: true
        case .starting, .stopped, .microphoneRefused, .failed: false
        }
    }

    private var resumes: Bool { canPause && !session.isRecording }
    private var marksCount: Int { session.recording.marks.count }

    var body: some View {
        Group {
            if typing { row } else { full }
        }
        .tray()
        .animation(.snappy(duration: 0.24), value: typing)
        .sensoryFeedback(.impact(weight: .heavy), trigger: marksCount)
        .task(id: marksCount) {
            guard marksCount > 0, let at = session.lastMark else { return }
            withAnimation(.snappy) { confirmed = at }
            try? await Task.sleep(for: .seconds(2))
            withAnimation(.snappy) { confirmed = nil }
        }
    }

    private var full: some View {
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                TallyDot(status: tally)
                clock(Typo.clock)
                if let word = statusWord {
                    Text(word)
                        .font(Typo.meta)
                        .foregroundStyle(Palette.tertiary)
                        .accessibilityHidden(true)
                }
                Spacer(minLength: 8)
                Button(action: stop) {
                    HStack(spacing: 8) {
                        RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                            .fill(Palette.record)
                            .frame(width: 11, height: 11)
                        Text(stopTitle)
                    }
                    .font(Typo.metaMedium)
                    .foregroundStyle(Palette.primary)
                    .padding(.horizontal, 14)
                    .frame(height: 36)
                    .background(Palette.fill, in: Capsule())
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(PressStyle())
                .disabled(isStopping || session.phase == .starting)
                .opacity(isStopping || session.phase == .starting ? 0.5 : 1)
                .accessibilityLabel(stopSpoken)
            }
            sound.frame(height: 124)
            HStack(spacing: 12) {
                Button { session.togglePause() } label: {
                    HStack(spacing: 8) {
                        Image(systemName: resumes ? "play.fill" : "pause.fill")
                            .font(.subheadline)
                            .contentTransition(.symbolEffect(.replace))
                            .frame(width: 16)
                        Text(resumes ? "Resume" : "Pause")
                    }
                    .font(Typo.bodyMedium)
                    .foregroundStyle(Palette.primary)
                    .frame(width: 132, height: 56)
                    .background(Palette.fill, in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(PressStyle())
                .disabled(!canPause)
                .opacity(canPause ? 1 : 0.35)
                .accessibilityLabel(resumes ? "Resume recording" : "Pause recording")

                Button { session.mark() } label: {
                    HStack(spacing: 8) {
                        Image(systemName: confirmed == nil ? "bookmark.fill" : "checkmark")
                            .font(.subheadline.weight(.semibold))
                            .contentTransition(.symbolEffect(.replace))
                            .frame(width: 16)
                        Text(confirmed.map { "Marked \(Format.clock($0))" } ?? "Mark")
                            .monospacedDigit()
                            .contentTransition(.opacity)
                        if confirmed == nil, marksCount > 0 {
                            Text("\(marksCount)")
                                .monospacedDigit()
                                .opacity(0.6)
                        }
                    }
                    .font(Typo.bodySemibold)
                    .foregroundStyle(Palette.onAccent)
                    .frame(maxWidth: .infinity, minHeight: 56)
                    .background(Palette.accent, in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(PressStyle())
                .disabled(!session.isRecording)
                .opacity(session.isRecording ? 1 : 0.35)
                .accessibilityLabel("Mark this moment")
                .accessibilityValue(marksCount == 0 ? "" : "\(marksCount) marked")
            }
        }
        .padding(.horizontal, Space.margin)
        .padding(.top, 16)
        .padding(.bottom, 8)
    }

    /// The same instrument in one row: what it needs to say, and the two controls used mid-sentence.
    private var row: some View {
        HStack(spacing: 4) {
            TallyDot(status: tally)
            clock(Typo.timer).padding(.leading, 6)
            sound.frame(height: 30).padding(.horizontal, 8)
            Button { session.mark() } label: {
                HStack(spacing: 4) {
                    Image(systemName: confirmed == nil ? "bookmark.fill" : "checkmark")
                        .font(.subheadline.weight(.semibold))
                        .contentTransition(.symbolEffect(.replace))
                    if marksCount > 0 {
                        Text("\(marksCount)").font(Typo.smallSemibold).monospacedDigit()
                    }
                }
                .foregroundStyle(Palette.accent)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(PressStyle())
            .disabled(!session.isRecording)
            .opacity(session.isRecording ? 1 : 0.35)
            .accessibilityLabel("Mark this moment")
            .accessibilityValue(marksCount == 0 ? "" : "\(marksCount) marked")

            Button { session.togglePause() } label: {
                Image(systemName: resumes ? "play.fill" : "pause.fill")
                    .font(.subheadline)
                    .foregroundStyle(Palette.primary)
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PressStyle())
            .disabled(!canPause)
            .opacity(canPause ? 1 : 0.35)
            .accessibilityLabel(resumes ? "Resume recording" : "Pause recording")

            Button {
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            } label: {
                Image(systemName: "keyboard.chevron.compact.down")
                    .font(.subheadline)
                    .foregroundStyle(Palette.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PressStyle())
            .accessibilityLabel("Hide the keyboard")
        }
        .padding(.leading, Space.margin)
        .padding(.trailing, 8)
        .frame(height: 52)
    }

    private var sound: some View { LiveSound(wave: wave, live: session.isRecording) }

    private func clock(_ font: Font) -> some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { context in
            let seconds = session.elapsed(at: context.date)
            Text(Format.clock(seconds))
                .font(font)
                .foregroundStyle(session.isRecording ? Palette.primary : Palette.secondary)
                .accessibilityLabel("\(spokenStatus), \(Format.spokenLength(seconds))")
        }
    }

    /// Shown only when the microphone is not running.
    private var statusWord: String? {
        switch session.phase {
        case .recording, .starting: nil
        case .stopped: "Stopped"
        case .paused, .microphoneRefused, .failed: "Paused"
        }
    }

    private var stopTitle: String {
        if session.phase == .stopped { return "Retry Save" }
        return session.sendsOnStop ? "Stop & Send" : "Stop & Save"
    }

    private var stopSpoken: String {
        if session.phase == .stopped { return "Retry saving this recording" }
        return session.sendsOnStop ? "Stop and send to your Mac" : "Stop and save on this iPhone"
    }

    private var spokenStatus: String {
        switch session.phase {
        case .recording: "Recording"
        case .stopped: "Stopped"
        case .starting: "Starting"
        case .paused, .microphoneRefused, .failed: "Paused"
        }
    }

    private var tally: TallyDot.Status {
        switch session.phase {
        case .recording: .recording
        case .paused: .paused
        case .starting, .stopped, .microphoneRefused, .failed: .idle
        }
    }
}

/// The scrolling strip on its own, so each new level redraws the bars and nothing else in the tray.
private struct LiveSound: View {
    let wave: LiveWave
    let live: Bool

    var body: some View {
        Waveform(levels: wave.levels, marks: wave.marks, scrolls: true, tint: live ? Palette.primary : Palette.tertiary)
    }
}

/// What the recording screen shows when it could not record at all.
private struct Recovery: View {
    @Environment(AppStore.self) private var store
    let title: String
    let detail: String
    let action: String?
    let perform: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Spacer()
            Image(systemName: "mic.slash")
                .font(.title2)
                .foregroundStyle(Palette.tertiary)
                .padding(.bottom, 8)
            Text(title)
                .font(Typo.title)
                .foregroundStyle(Palette.primary)
            Text(detail)
                .font(Typo.body)
                .foregroundStyle(Palette.secondary)
            Spacer()
            if let action {
                Button(action, action: perform).buttonStyle(FilledButtonStyle())
            }
            Button("Close") { Task { await store.stopRecording() } }
                .font(Typo.bodyMedium)
                .foregroundStyle(Palette.secondary)
                .frame(maxWidth: .infinity, minHeight: 48)
        }
        .padding(24)
    }
}
