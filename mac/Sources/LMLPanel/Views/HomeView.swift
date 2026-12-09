import CoreAudio
import SwiftUI
import LMLCore

/// Ready and before a call: the next call and Join on top, and nothing else at rest. Under it one quiet list, like a
/// macOS menu: the ask field, then "Later today", "Recent" and "Mic for calls", each closed behind one row that opens it. ↑ and ↓ move
/// the selection, Return opens it; with nothing selected Return joins the next call, and with text typed it asks about
/// any meeting. Opened from a call, the call takes the next call's place on top, and Escape or Return goes back to it.
struct HomeView: View {
    enum Mode: Equatable {
        case idle(IdleContent)
        case before(BeforeContent)
    }

    let mode: Mode
    @Bindable var store: PanelStore
    @FocusState private var fieldFocused: Bool

    var body: some View {
        let rows = self.rows
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                ProblemBanner(store: store).padding(.bottom, store.health.isOK ? 0 : 14)
                if store.snapshot.phase == .armed { ArmedLine().padding(.bottom, 12) }
                if let live = store.live {
                    BackToCall(content: live.content, paused: live.paused, store: store)
                    if let target = store.hermesTarget(for: live.content), store.hermes(target).isOn {
                        HermesCard(target: target, store: store).padding(.top, 12)
                    }
                } else if connecting {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Connecting to the mini…").foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                } else if let meeting = heroMeeting {
                    NextCallHero(meeting: meeting, owed: owed, owedLabel: owedLabel, imminent: isBefore, store: store)
                } else {
                    Text("No calls coming up").font(Fonts.title).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 18)
            .padding(.bottom, 16)
            Hairline().padding(.horizontal, 16)
            VStack(alignment: .leading, spacing: 0) {
                askField(rows)
                if let entry = store.anyAsk {
                    AskBubble(entry: entry) { Task { await store.submitAnyAsk(entry.question) } }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                }
                HomeList(rows: rows, open: open, recent: recent, selection: $store.homeSelection, store: store) { activate($0) }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 6)
            ActionFooter(store: store)
                .padding(.horizontal, 16)
                .padding(.bottom, store.action == .idle ? 0 : 10)
            UpdateRow(store: store)
            Hairline()
            HomeFooter(store: store, record: rows.contains(.recordInPerson)
                ? (store.homeSelection == .recordInPerson, { activate(.recordInPerson) }) : nil)
        }
        // Any change to what the list holds clears selection, and collapsing a group clears selection if its row hid.
        // Toggling a group header keeps selection on that header because its identity stays in `rows`.
        .onChange(of: allRows.map(\.withoutHermes)) { store.homeSelection = nil }
        .onChange(of: rows.map(\.selection)) { _, visible in
            if let selected = store.homeSelection, !visible.contains(selected) {
                store.homeSelection = nil
            }
        }
    }

    // MARK: Content

    private var connecting: Bool {
        if case .idle(let content) = mode { return content.connecting }
        return false
    }

    private var isBefore: Bool { if case .before = mode { true } else { false } }

    private var heroMeeting: PanelMeeting? {
        guard !store.hasLiveCall else { return nil }
        switch mode {
        case .idle(let content): return content.next
        case .before(let content): return content.meeting
        }
    }

    private var owed: [String] {
        if case .before(let content) = mode { return content.owed }
        return []
    }

    private var owedLabel: String {
        if case .before(let content) = mode { return content.owedLabel }
        return ""
    }

    /// A call with no link that is about to start: Record in person takes Join's place on top, and Return presses it.
    private var heroRecords: Bool {
        guard isBefore, let meeting = heroMeeting else { return false }
        return meeting.meetingURL.flatMap(PanelLinks.url) == nil
    }

    /// The lists the user opened. Until they open or close one by hand, "All recent" opens Recent and nothing else is open.
    private var open: Set<HomeGroup> { store.homeOpened ?? (store.focus == .list ? [.recent] : []) }

    private var later: [PanelAgendaItem] {
        let today: [PanelAgendaItem]
        switch mode {
        case .idle(let content): today = content.today
        case .before(let content): today = content.today
        }
        // A row is known by its start and title (`HomeSelection.event`): the call on top is left out, and if two
        // calendars list the same meeting, keep the entry carrying a join link (or Hermes key).
        let heroKey = heroMeeting.map { HomeSelection.event(start: $0.start, title: $0.title) }
        var byKey: [HomeSelection: Int] = [:]
        var out: [PanelAgendaItem] = []
        for item in today {
            let key = HomeSelection.event(start: item.start, title: item.title)
            guard key != heroKey else { continue }
            if let existing = byKey[key] {
                let current = out[existing]
                let gainsLink = current.meetingURL == nil && item.meetingURL != nil
                let gainsKey = current.key == nil && item.key != nil && (current.meetingURL == nil || item.meetingURL != nil)
                if gainsLink || gainsKey { out[existing] = item }
            } else {
                byKey[key] = out.count
                out.append(item)
            }
        }
        return out
    }

    private var recent: [AfterContent] {
        if case .idle(let content) = mode { return content.recent }
        return []
    }

    /// Every row the list can show, with both groups open.
    private var allRows: [HomeRow] { rows(open: [.later, .recent, .mic]) }
    var rows: [HomeRow] { rows(open: open) }

    private func rows(open: Set<HomeGroup>) -> [HomeRow] {
        var out: [HomeRow] = []
        let later = self.later
        if !later.isEmpty {
            out.append(.group(.later, count: later.count))
            if open.contains(.later) {
                out += later.map(HomeRow.event)
            }
        }
        switch mode {
        case .idle(let content):
            if !content.recent.isEmpty {
                out.append(.group(.recent, count: content.recent.count))
                if open.contains(.recent) { out += content.recent.map(HomeRow.recent) }
            }
        case .before(let content):
            // One call is not worth a row to open it.
            if let last = content.lastCall { out.append(.recent(last)) }
        }
        if store.listsMics {
            out.append(.group(.mic, count: store.micEntries.count))
            if open.contains(.mic), store.canOrderMics {
                out += store.micEntries.enumerated().map { HomeRow.mic($0.element, place: $0.offset + 1) }
            }
        }
        // Hereby takes one recording at a time, and the hero already offers it for a call with no link.
        if !store.hasLiveCall, !heroRecords { out.append(.recordInPerson) }
        return out
    }

    func activate(_ row: HomeRow) {
        if case .group(let group, _) = row {
            // One mic, or none, is a line to read: there is no order to open.
            if group == .mic, !store.canOrderMics { return }
            var next = open
            if !next.insert(group).inserted { next.remove(group) }
            withAnimation(.snappy(duration: 0.2)) { store.homeOpened = next }
            if let selected = store.homeSelection, !rows(open: next).map(\.selection).contains(selected) {
                store.homeSelection = nil
            }
        } else {
            row.activate(store)
        }
    }

    // MARK: Keyboard

    /// The ask field is a row of the list, not a boxed well: it has the keyboard from the moment the panel opens.
    private func askField(_ rows: [HomeRow]) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .frame(width: 16)
                .accessibilityHidden(true)
            TextField("", text: $store.anyDraft)
                .textFieldStyle(.plain)
                .font(Fonts.body)
                .focused($fieldFocused)
                .background(alignment: .leading) {
                    if store.anyDraft.isEmpty {
                        Text("Ask about any meeting").foregroundStyle(.tertiary).allowsHitTesting(false)
                    }
                }
                .onSubmit { submit(rows) }
                .onKeyPress(.downArrow) { move(1, in: rows); return .handled }
                .onKeyPress(.upArrow) { move(-1, in: rows); return .handled }
                .onKeyPress(.delete) {
                    guard store.anyDraft.isEmpty, case .mic(.absent(let fragment)) = store.homeSelection else { return .ignored }
                    store.forgetMic(fragment)
                    return .handled
                }
                .onKeyPress(.escape) {
                    if store.homeSelection != nil { store.homeSelection = nil; return .handled }
                    guard store.hasLiveCall, store.action == .idle else { return .ignored }
                    store.navigate(.auto)
                    return .handled
                }
                .accessibilityLabel("Ask about any meeting")
                .accessibilityHint("Arrow keys move through the list below")
            if store.isAskingAny {
                ProgressView().controlSize(.mini)
            } else if !store.anyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ShortcutHint(keys: "↩")
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 30)
        .disabled(store.isAskingAny)
        .onAppear {
            fieldFocused = true
            store.homeSelection = nil
        }
    }

    func move(_ step: Int, in rows: [HomeRow]) {
        guard !rows.isEmpty else { store.homeSelection = nil; return }
        if let selected = store.homeSelection, let index = rows.firstIndex(where: { $0.selection == selected }) {
            let next = index + step
            store.homeSelection = next < 0 ? nil : rows[min(next, rows.count - 1)].selection
        } else if step > 0 {
            store.homeSelection = rows[0].selection
        }
    }

    func submit(_ rows: [HomeRow]) {
        if !store.anyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            Task { await store.submitAnyAsk() }
        } else if let selected = store.homeSelection, let row = rows.first(where: { $0.selection == selected }) {
            activate(row)
        } else if store.hasLiveCall {
            store.navigate(.auto)
        } else if let url = heroMeeting?.meetingURL.flatMap(PanelLinks.url) {
            store.open(url)
        } else if heroRecords, !store.isBusy {
            Task { await store.perform(.startInPerson) }
        }
    }
}

/// The call that is recording, on top of the list opened from it, and the way back to it.
struct BackToCall: View {
    let content: LiveContent
    let paused: Bool
    let store: PanelStore

    var body: some View {
        Button { store.navigate(.auto) } label: {
            HStack(spacing: 8) {
                Image(systemName: "chevron.left").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                TallyLight(status: paused ? .paused : .recording)
                Text(content.title).font(Fonts.titleSmall).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 8)
                Elapsed(startedAt: content.startedAt, stoppedAt: content.stoppedAt, paused: paused, store: store)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(store.action == .idle ? .cancelAction : nil)
        .accessibilityLabel("Back to the call, \(content.title)")
    }
}

// MARK: Hero

/// The next call, alone on top: how long until it, its title, the brief, and Join.
struct NextCallHero: View {
    let meeting: PanelMeeting
    let owed: [String]
    let owedLabel: String
    /// Inside the call's Before window: with no link, Record in person takes Join's place.
    let imminent: Bool
    let store: PanelStore

    var body: some View {
        let url = meeting.meetingURL.flatMap(PanelLinks.url)
        let platform = url.flatMap(PanelLinks.platform)
        let countdown = PanelText.countdown(to: meeting.start, end: meeting.end, now: store.now, in: store.timeZone,
                                            locale: store.locale)
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Countdown(value: countdown.value, unit: countdown.unit)
                Spacer(minLength: 0)
                // Once it has started the countdown itself says when.
                if meeting.start > store.now {
                    Text(PanelText.clock(meeting.start, in: store.timeZone, locale: store.locale))
                        .font(Fonts.sub)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }
            }
            .accessibilityElement(children: .combine)
            Text(meeting.title)
                .font(Fonts.title)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 3)
            // Before a call the owed tasks are listed one by one, so the brief's own "You owe …" line would repeat them.
            let brief = Array(meeting.brief.filter { owed.isEmpty || !$0.hasPrefix(owedLabel) }.prefix(2))
            if !brief.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(brief.enumerated()), id: \.offset) { _, line in
                        Text(line).lineLimit(2)
                    }
                }
                .font(Fonts.sub)
                .foregroundStyle(.secondary)
                .padding(.top, 6)
            }
            if !owed.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(owedLabel).font(Fonts.label).foregroundStyle(.secondary).padding(.bottom, 1)
                    ForEach(Array(owed.enumerated()), id: \.offset) { _, task in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Image(systemName: "square").font(.system(size: 11)).foregroundStyle(.tertiary).frame(width: 14)
                            Text(task).fixedSize(horizontal: false, vertical: true)
                        }
                        .font(Fonts.sub)
                    }
                }
                .padding(.top, 12)
                .accessibilityElement(children: .combine)
            }
            if let url {
                let hermes = store.hermesTarget(for: meeting)
                HStack(spacing: 8) {
                    Button { store.open(url) } label: {
                        HStack(spacing: 7) {
                            Image(systemName: "video.fill").font(.system(size: 11))
                            Text("Join \(platform ?? "call")")
                            Spacer(minLength: 8)
                            ShortcutHint(keys: "↩")
                        }
                    }
                    .buttonStyle(JoinButtonStyle())
                    .accessibilityLabel("Join \(platform ?? "call")")
                    if let hermes, store.hermes(hermes).phase == .off {
                        SendHermesButton(target: hermes, store: store)
                    }
                }
                .padding(.top, 16)
                if let hermes {
                    let state = store.hermes(hermes)
                    if state.phase != .off { HermesCard(target: hermes, store: store).padding(.top, 8) }
                }
            } else if imminent {
                Button { Task { await store.perform(.startInPerson) } } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "mic.fill").font(.system(size: 11))
                        Text("Record in person")
                        Spacer(minLength: 8)
                        ShortcutHint(keys: "↩")
                    }
                }
                .buttonStyle(JoinButtonStyle())
                .disabled(store.isBusy)
                .padding(.top, 16)
            } else {
                Text("No call link. Record in person when it starts.")
                    .font(Fonts.sub)
                    .foregroundStyle(.secondary)
                    .padding(.top, 6)
            }
        }
    }
}

/// The time left, set like a clock face: the figures large and light, their units small beside them.
private struct Countdown: View {
    let value: String
    let unit: String

    var body: some View {
        text
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .accessibilityLabel("Next call, " + [value, unit].filter { !$0.isEmpty }.joined(separator: " "))
    }

    private var text: Text {
        let figure = Font.system(size: 34, weight: .light).monospacedDigit()
        func small(_ words: some StringProtocol) -> Text {
            Text(" " + words).font(.system(size: 15)).foregroundStyle(.secondary)
        }
        let lead = Text(value).font(figure)
        // A clock time in the unit ("started 3:00 PM") is not a figure; the minutes after an hour ("h 20 min") are.
        guard Int(value) != nil else { return unit.isEmpty ? lead : Text("\(lead) \(small(unit))") }
        return unit.split(separator: " ").reduce(lead) { out, word in
            Int(word) == nil ? Text("\(out)\(small(word))") : Text("\(out)  \(Text(word).font(figure))")
        }
    }
}

// MARK: List

/// A Home row by what it shows, never by its position, so opening a group above it keeps it the same row.
public enum HomeSelection: Hashable, Sendable {
    case group(HomeGroup)
    case event(start: Date, title: String)
    case recent(String)
    case mic(MicOrder.Entry)
    case recordInPerson

    /// By hand because `MicOrder.Entry` is only Equatable; a mic hashes by name, which equal mics share.
    public func hash(into hasher: inout Hasher) {
        switch self {
        case .group(let group): hasher.combine(0); hasher.combine(group)
        case .event(let start, let title): hasher.combine(1); hasher.combine(start); hasher.combine(title)
        case .recent(let sid): hasher.combine(2); hasher.combine(sid)
        case .mic(.mic(let mic)): hasher.combine(3); hasher.combine(mic.name)
        case .mic(.absent(let fragment)): hasher.combine(4); hasher.combine(fragment)
        case .recordInPerson: hasher.combine(5)
        }
    }
}

enum HomeRow: Equatable {
    /// The one row a closed list shows: its name and how many it holds.
    case group(HomeGroup, count: Int)
    case event(PanelAgendaItem)
    case recent(AfterContent)
    /// A line of the mic order and its place in it, counted from 1.
    case mic(MicOrder.Entry, place: Int)
    case recordInPerson

    var selection: HomeSelection {
        switch self {
        case .group(let group, _): .group(group)
        case .event(let item): .event(start: item.start, title: item.title)
        case .recent(let row): .recent(row.sid)
        case .mic(let entry, _): .mic(entry)
        case .recordInPerson: .recordInPerson
        }
    }

    @MainActor func activate(_ store: PanelStore) {
        switch self {
        case .group:
            break   // Opening a list is the view's own state; see `HomeView.activate`.
        case .event(let item):
            if let url = item.meetingURL.flatMap(PanelLinks.url) { store.open(url) }
        case .recent(let row):
            store.navigate(.call(row.sid, fromList: true))
        case .mic(let entry, _):
            // A mic that is not connected stays where it is; only its Forget button changes it.
            if let mic = entry.mic { store.preferMic(mic) }
        case .recordInPerson:
            Task { await store.perform(.startInPerson) }
        }
    }
}

extension HomeRow {
    /// The row as the keyboard selection sees it: Hermes changing on a row is not a change to the list.
    var withoutHermes: HomeRow {
        guard case .event(var item) = self else { return self }
        item.hermes = nil
        return .event(item)
    }
}

/// The rows under the ask field. Record in person is a row for the keyboard, but it is drawn in the footer.
struct HomeList: View {
    let rows: [HomeRow]
    let open: Set<HomeGroup>
    let recent: [AfterContent]
    @Binding var selection: HomeSelection?
    let store: PanelStore
    let activate: (HomeRow) -> Void

    var body: some View {
        let lastMic = rows.last { if case .mic = $0 { true } else { false } }
        VStack(alignment: .leading, spacing: 0) {
            ForEach(rows, id: \.selection) { row in
                if row != .recordInPerson {
                    HomeRowView(row: row, selected: selection == row.selection, open: open, hint: hint(row), store: store) { activate(row) }
                        .onHover { inside in
                            if inside { selection = row.selection }
                            else if selection == row.selection { selection = nil }
                        }
                }
                if row == lastMic { MicNote() }
            }
        }
        .disabled(store.isBusy)
    }

    /// What a closed Recent still owes the user, so closing it hides nothing that needs them, and a mic order that
    /// can't be read or saved.
    private func hint(_ row: HomeRow) -> (text: String, alert: Bool)? {
        if case .group(.mic, _) = row { return store.micProblem.map { (PanelCopy.micProblem($0), true) } }
        guard case .group(.recent, _) = row, !open.contains(.recent) else { return nil }
        if recent.contains(where: { $0.state == .failed }) { return (PanelText.filing(.failed), true) }
        let tasks = recent.reduce(0) { sum, call in
            guard call.state == .filed, let review = call.review, review.sent, !review.answered else { return sum }
            return sum + review.tasks
        }
        return tasks > 0 ? ("\(PanelText.count(tasks, "task")) to approve", false) : nil
    }
}

private struct HomeRowView: View {
    let row: HomeRow
    let selected: Bool
    let open: Set<HomeGroup>
    let hint: (text: String, alert: Bool)?
    let store: PanelStore
    let activate: () -> Void

    private var isActionable: Bool {
        switch row {
        case .event(let item): item.meetingURL != nil
        case .group(.mic, _): store.canOrderMics
        case .mic(let entry, _): entry.mic.map { !store.micSaved($0) } ?? false
        default: true
        }
    }

    /// A mic `mic_order` names that is not connected: it is drawn dim.
    private var absent: String? {
        if case .mic(.absent(let fragment), _) = row { fragment } else { nil }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        HStack(spacing: 8) {
            Button(action: activate) {
                HStack(spacing: 10) {
                    icon.frame(width: 16)
                    HStack(spacing: 6) {
                        Text(title).lineLimit(1).truncationMode(.tail).foregroundStyle(absent == nil ? .primary : .secondary)
                        if let detail {
                            Text(detail)
                                .font(Fonts.sub)
                                .foregroundStyle(failed ? AnyShapeStyle(Palette.record) : AnyShapeStyle(absent == nil ? .secondary : .tertiary))
                                .lineLimit(1)
                        }
                    }
                    .layoutPriority(1)
                    Spacer(minLength: 8)
                    if let trailing {
                        Text(trailing)
                            .font(underWay ? Fonts.label : Fonts.stamp)
                            .foregroundStyle(underWay ? Color.primary : (hint?.alert == true ? Palette.record : Color.secondary))
                            .fixedSize()
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel([title, detail, trailing].compactMap { $0 }.joined(separator: ", "))
            .accessibilityValue(value)
            // VoiceOver reaches Forget from the line's Actions menu (VO-Cmd-Space); the button below is for the pointer.
            .accessibilityActions { if let absent { Button("Forget") { store.forgetMic(absent) } } }
            .help(help)
            if let hermes {
                HermesRowSwitch(target: hermes, store: store)
            }
            if let absent, selected {
                Button("Forget") { store.forgetMic(absent) }
                    .buttonStyle(QuietButtonStyle())
                    .focusable(false)
                    .padding(.trailing, -6)
                    .help("Stop keeping a place for this mic")
                    .accessibilityLabel("Forget \(absent)")
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 30)
        .background(selected && isActionable ? Palette.surfaceHover : Color.clear, in: shape)
        .contentShape(shape)
    }

    @ViewBuilder private var icon: some View {
        if case .group(let group, _) = row, isActionable {
            Image(systemName: "chevron.right")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.secondary)
                .rotationEffect(.degrees(open.contains(group) ? 90 : 0))
        } else if case .mic(_, let place) = row {
            // The list is an order, so each line carries its place in it.
            Text("\(place)").font(Fonts.stamp).foregroundStyle(absent == nil ? .secondary : .tertiary)
        } else {
            Image(systemName: symbol).font(.system(size: 12)).foregroundStyle(.tertiary)
        }
    }

    private var value: String {
        if case .mic(_, let place) = row { return "Number \(place)" }
        guard case .group(let group, _) = row, isActionable else { return "" }
        return open.contains(group) ? "Open" : "Closed"
    }

    private var help: String {
        switch row {
        case .group(.mic, _): store.micProblem.map(PanelCopy.micProblemHelp) ?? PanelCopy.micNote
        case .mic(.mic(let mic), _) where mic.kind == .bluetooth: PanelCopy.micBluetoothHelp
        default: ""
        }
    }

    /// Meet calls the mini sent a key for, unless Hermes already took notes in them.
    private var hermes: HermesTarget? {
        guard case .event(let item) = row, let target = store.hermesTarget(for: item), store.hermes(target).phase != .done else { return nil }
        return target
    }

    private var symbol: String {
        switch row {
        case .event(let item): item.meetingURL == nil ? "calendar" : "video"
        case .recent: "doc.text"
        case .group, .mic, .recordInPerson: "mic"
        }
    }

    private var title: String {
        switch row {
        case .group(.later, _): "Later today"
        case .group(.recent, _): "Recent"
        case .group(.mic, _): PanelCopy.micTitle
        case .event(let item): item.title
        case .mic(.mic(let mic), _): mic.name
        case .mic(.absent(let fragment), _): fragment
        case .recent(let row): row.title
        case .recordInPerson: "Record in person"
        }
    }

    private var detail: String? {
        switch row {
        case .group(.mic, _): micInUse
        case .group(_, let count): "\(count)"
        case .event: nil
        case .mic(let entry, _): PanelCopy.micDetail(entry)
        case .recent(let row): PanelText.recentDetail(row)
        case .recordInPerson: nil
        }
    }

    /// The mic the next call gets, on the closed row. An open list shows it as its first connected line, and a
    /// settings file that doesn't parse leaves it unknown.
    private var micInUse: String? {
        if case .unreadable = store.micProblem { return nil }
        if open.contains(.mic), store.canOrderMics { return nil }
        return store.mics.first?.name ?? PanelCopy.micNone
    }

    /// An event that has started: its "Now" is the one time in the list that is not a clock time.
    private var underWay: Bool {
        if case .event(let item) = row { return item.start <= store.now }
        return false
    }

    private var failed: Bool {
        if case .recent(let row) = row { return row.state == .failed }
        return false
    }

    private var trailing: String? {
        switch row {
        case .group:
            hint?.text
        case .mic(_, let place):
            selected && isActionable ? (place == 1 ? "Keep first" : "Use first") : nil
        case .event(let item):
            item.start <= store.now ? "Now" : PanelText.clock(item.start, in: store.timeZone, locale: store.locale)
        case .recent(let row):
            (row.startedAt ?? row.endedAt).map { PanelText.past($0, now: store.now, in: store.timeZone, locale: store.locale) }
        case .recordInPerson:
            nil
        }
    }
}

/// What the order under "Mic for calls" does, as the last line of the open list.
private struct MicNote: View {
    var body: some View {
        Text(PanelCopy.micNote)
            .font(Fonts.tag)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.leading, 36)
            .padding(.trailing, 10)
            .padding(.top, 3)
            .padding(.bottom, 7)
    }
}

private struct JoinButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Face(configuration: configuration) }

    private struct Face: View {
        let configuration: ButtonStyleConfiguration
        @Environment(\.isEnabled) private var isEnabled
        @State private var hovering = false

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: Radius.field, style: .continuous)
            configuration.label
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .frame(height: 32)
                .background(Color.accentColor.opacity(hovering ? 0.9 : 1), in: shape)
                .contentShape(shape)
                .opacity(isEnabled ? (configuration.isPressed ? 0.8 : 1) : 0.5)
                .onHover { hovering = $0 }
        }
    }
}

/// Hereby's status on the left, and the one thing to start by hand on the right.
struct HomeFooter: View {
    let store: PanelStore
    /// Record in person: whether the keyboard selection is on it, and what pressing it does. Nil during a call.
    let record: (selected: Bool, action: () -> Void)?

    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 7) {
                TallyLight(status: status.light)
                Text(status.text).foregroundStyle(.secondary)
                if let version = PanelCopy.appVersion() {
                    Text(version).foregroundStyle(.tertiary)
                }
            }
            .font(Fonts.tag)
            .lineLimit(1)
            .accessibilityElement(children: .combine)
            Spacer(minLength: 8)
            if let record {
                Button(action: record.action) {
                    HStack(spacing: 5) {
                        Image(systemName: "mic").font(.system(size: 11))
                        Text("Record in person")
                    }
                }
                .buttonStyle(QuietButtonStyle(selected: record.selected))
                .disabled(store.isBusy)
                .help("Start a mic-only recording")
                .accessibilityLabel("Record in person")
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .frame(height: 38)
    }

    private var status: (text: String, light: TallyLight.Status) {
        switch store.snapshot.phase {
        case .recording: return ("Recording", .recording)
        case .paused: return ("Paused", .paused)
        case .idle, .armed, .ended: break
        }
        if store.snapshot.phase == .armed { return ("Call detected", .armed) }
        return store.health.isOK ? ("Ready", .ready) : ("Needs attention", .attention)
    }
}
