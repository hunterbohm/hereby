import HerebyCore
import SwiftUI

/// The next meeting first, then the reviews waiting for an answer and what came before, over a tray that holds the
/// one control that records. The magnifying glass turns the page into search over everything this iPhone remembers.
struct HomeScreen: View {
    @Environment(AppStore.self) private var store

    @State private var deleting: LocalRecording?
    @State private var searching = false
    /// Set when search opens, so the field takes the keyboard then and not again on the way back from a result.
    @State private var searchWantsFocus = false
    @State private var showsAllEarlier = false
    /// The Up next meeting the owner picked to look at, when it is not the soonest.
    @State private var pickedCard: String?
    @State private var showsAllUpNext = false
    @FocusState private var searchFocused: Bool

    /// How many rows `Earlier` shows before `See all`.
    private static let earlierFold = 5

    var body: some View {
        @Bindable var store = store
        NavigationStack(path: $store.path) {
            List {
                header
                if searching {
                    searchResults
                } else {
                    if store.pairing == nil { pairPrompt }
                    upNext
                    if !store.waiting.isEmpty { reviews }
                    earlier(folds: true)
                }
            }
            .listStyle(.insetGrouped)
            .listSectionSpacing(28)
            .contentMargins(.horizontal, Space.margin, for: .scrollContent)
            .contentMargins(.top, 4, for: .scrollContent)
            .contentMargins(.bottom, 24, for: .scrollContent)
            .scrollContentBackground(.hidden)
            .scrollDismissesKeyboard(.immediately)
            .background(Palette.paper.ignoresSafeArea())
            .refreshable { await store.syncNow() }
            .topFade()
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if !searching { recordTray }
            }
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: Route.self) { route in
                switch route {
                case .review(let id): ReviewScreen(id: id)
                case .recording(let id): RecordingDetailScreen(id: id)
                case .meeting(let ref): MeetingDetailScreen(ref: ref)
                case .archivedReview(let id): ArchivedReviewScreen(id: id)
                }
            }
            .confirmationDialog("Delete this recording?", isPresented: Binding { deleting != nil } set: { if !$0 { deleting = nil } },
                                titleVisibility: .visible, presenting: deleting) { recording in
                Button("Delete from this iPhone", role: .destructive) { store.deleteRecording(recording.id) }
            } message: { recording in
                Text(recording.sync == .synced ? "The copy on your Mac stays." : "It hasn't reached your Mac, so this removes the only copy.")
            }
        }
        .sheet(isPresented: $store.showsSettings) { SettingsSheet() }
        .fullScreenCover(item: $store.recorder) { RecorderSheet(session: $0) }
    }

    // MARK: Header and search

    private var header: some View {
        Section {
            Group {
                if searching {
                    SearchField(focused: $searchFocused, wantsFocus: $searchWantsFocus, cancel: endSearch)
                } else {
                    HStack(alignment: .center, spacing: 0) {
                        Text("Hereby")
                            .font(Typo.wordmark)
                            .foregroundStyle(Palette.primary)
                            .accessibilityAddTraits(.isHeader)
                        Spacer()
                        Button {
                            searchWantsFocus = true
                            withAnimation(.snappy(duration: 0.24)) { searching = true }
                        } label: {
                            Image(systemName: "magnifyingglass")
                                .font(.body)
                                .foregroundStyle(Palette.secondary)
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(PressStyle())
                        .accessibilityLabel("Search")
                        .accessibilityHint("Searches and asks past meetings")
                        StatusControl(status: store.status) { store.showsSettings = true }
                    }
                }
            }
            .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 0, trailing: 0))
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
        }
        .listSectionSpacing(12)
    }

    private func endSearch() {
        searchFocused = false
        store.searchQuery = ""
        store.clearPastAsk()
        withAnimation(.snappy(duration: 0.24)) { searching = false }
    }

    /// The answer when one was asked for, the way to ask, and what matches as it is typed. With nothing typed it is
    /// everything remembered, so search starts from the whole list.
    @ViewBuilder
    private var searchResults: some View {
        let query = store.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let answer = pastAnswer
        let canAsk = !query.isEmpty && answer?.question != query
        if answer != nil || canAsk {
            Section {
                if let answer {
                    AnswerCard(label: answer.question, phase: answer.phase, onDevice: answer.onDevice) {
                        withAnimation(.snappy(duration: 0.24)) { store.clearPastAsk() }
                    }
                    .groupedRow()
                }
                if canAsk {
                    Button {
                        searchFocused = false
                        withAnimation(.snappy(duration: 0.24)) { store.askPastMeetings(query) }
                    } label: {
                        HStack(spacing: 12) {
                            Text("Ask past meetings")
                                .font(Typo.bodyMedium)
                                .foregroundStyle(Palette.primary)
                            Spacer(minLength: 0)
                            Image(systemName: "arrow.up.circle.fill")
                                .font(.title3)
                                .foregroundStyle(Palette.accent)
                                .accessibilityHidden(true)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(PressStyle())
                    .groupedRow()
                    .accessibilityHint("Asks about \(query)")
                }
            }
        }
        if query.isEmpty {
            if !earlierItems.isEmpty { earlier(folds: false) }
        } else if !store.searchHits.isEmpty {
            Section {
                ForEach(store.searchHits) { hit in
                    Button { store.open(hit.item) } label: { HitRow(hit: hit) }
                        .buttonStyle(PressStyle())
                        .groupedRow()
                }
            } header: {
                SectionLabel("Matches", count: store.searchHits.count).sectionHeader()
            }
        }
    }

    private var pastAnswer: (question: String, phase: AnswerCard.Phase, onDevice: Bool)? {
        switch store.pastAskState {
        case .idle, .failed: nil
        case .asking(let question): (question, .asking, false)
        case .streaming(let question, let text): (question, .streaming(text), false)
        case .answered(let question, let text, let onDevice): (question, .answered(text), onDevice)
        }
    }

    // MARK: Pairing and Up next

    private var pairPrompt: some View {
        Section {
            Button { store.showsSettings = true } label: {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Pair with your Mac")
                            .font(Typo.bodyMedium)
                            .foregroundStyle(Palette.primary)
                        Text("Recordings sync, reviews arrive")
                            .font(Typo.meta)
                            .foregroundStyle(Palette.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    Text("Pair")
                        .font(Typo.metaMedium)
                        .foregroundStyle(Palette.accent)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(PressStyle())
            .groupedRow()
        }
    }

    /// The soonest meeting as a card, or the one picked from the rows under it. Until this iPhone has been asked, one
    /// line offers the calendar; once refused, nothing asks again.
    @ViewBuilder
    private var upNext: some View {
        let cards = store.upNext
        if let card = cards.first(where: { $0.id == pickedCard }) ?? cards.first {
            let later = cards.filter { $0.id != card.id }
            Section {
                UpNextCardView(card: card)
                    .id(card.id)
                    .groupedRow()
                ForEach(showsAllUpNext ? later : Array(later.prefix(1))) { other in
                    let hidden = showsAllUpNext ? 0 : later.count - 1
                    Button {
                        withAnimation(.snappy(duration: 0.26)) {
                            if hidden > 0 { showsAllUpNext = true } else { pickedCard = other.id }
                        }
                    } label: {
                        LaterRow(card: other, hidden: hidden)
                    }
                    .buttonStyle(PressStyle())
                    .groupedRow()
                }
                if store.calendarAccess == .notDetermined {
                    calendarAccessRow
                }
            } header: {
                SectionLabel("Up next").sectionHeader()
            }
        } else if store.calendarAccess == .notDetermined {
            Section {
                calendarAccessRow
            }
        }
    }

    private var calendarAccessRow: some View {
        Button {
            Task { await store.requestCalendarAccess() }
        } label: {
            HStack(spacing: 12) {
                Text("Show upcoming meetings from Calendar")
                    .font(Typo.meta)
                    .foregroundStyle(Palette.secondary)
                    .multilineTextAlignment(.leading)
                    .lineLimit(2)
                Spacer(minLength: 0)
                Text("Allow")
                    .font(Typo.metaMedium)
                    .foregroundStyle(Palette.accent)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(PressStyle())
        .groupedRow()
    }

    // MARK: Reviews and Earlier

    private var reviews: some View {
        Section {
            ForEach(store.waiting) { pending in
                Button { store.path.append(.review(pending.id)) } label: { ReviewRow(pending: pending) }
                    .buttonStyle(PressStyle())
                    .groupedRow()
            }
        } header: {
            SectionLabel("Reviews", count: store.waiting.count).sectionHeader()
        }
    }

    /// Everything remembered, newest first: meetings the Mac filed, reviews approved here, and recordings. A recording
    /// the Mac has filed as a meeting shows once, as that meeting. Recordings come from the recording store itself, so
    /// one made a moment ago is here before the search index hears of it.
    private var earlierItems: [MemoryItem] {
        let filed = Set(store.recentMeetings.compactMap(\.sid))
        let remembered = store.memoryItems.filter { $0.kind != .recording }
        let recorded = store.recordings.filter { !filed.contains($0.id) }
            .map { MemoryItem(kind: .recording, itemId: $0.id, title: $0.title, date: $0.startedAt) }
        return (remembered + recorded).sorted { $0.date > $1.date }
    }

    private func earlier(folds: Bool) -> some View {
        let items = earlierItems
        let folded = folds && !showsAllEarlier && items.count > Self.earlierFold
        return Section {
            if items.isEmpty {
                Text("Nothing recorded yet. The red button starts one.")
                    .font(Typo.meta)
                    .foregroundStyle(Palette.secondary)
                    .groupedRow()
            }
            ForEach(folded ? Array(items.prefix(Self.earlierFold)) : items) { item in
                memoryRow(item)
                    .groupedRow()
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        if item.kind == .recording, let recording = store.recording(item.itemId), recording.sync != .recording {
                            Button { deleting = recording } label: { Label("Delete", systemImage: "trash") }
                                .tint(Palette.bad)
                        }
                    }
            }
            if folds, items.count > Self.earlierFold {
                Button {
                    withAnimation(.snappy(duration: 0.26)) { showsAllEarlier.toggle() }
                } label: {
                    HStack(spacing: 6) {
                        Text(showsAllEarlier ? "Show fewer" : "See all")
                            .font(Typo.metaMedium)
                            .foregroundStyle(Palette.secondary)
                        if !showsAllEarlier {
                            Text("\(items.count)").font(Typo.meta).monospacedDigit().foregroundStyle(Palette.tertiary)
                        }
                        Spacer(minLength: 0)
                        Chevron(open: showsAllEarlier)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(PressStyle())
                .groupedRow()
                .accessibilityLabel(showsAllEarlier ? "Show fewer" : "See all \(items.count)")
            }
        } header: {
            SectionLabel("Earlier").sectionHeader()
        } footer: {
            // The status dot already speaks for a sync that failed outright.
            if let problem = store.memoryProblem, store.status == .paired {
                Text("Meetings from your Mac didn't arrive. \(problem)")
                    .font(Typo.small)
                    .foregroundStyle(Palette.warn)
                    .textCase(nil)
            }
        }
    }

    @ViewBuilder
    private func memoryRow(_ item: MemoryItem) -> some View {
        if item.kind == .recording, let recording = store.recording(item.itemId) {
            RecordingRow(recording: recording) { store.open(item) }
        } else {
            Button { store.open(item) } label: {
                MemoryLabel(item: item, meeting: item.kind == .meeting ? store.meeting(item.itemId) : nil)
            }
            .buttonStyle(PressStyle())
        }
    }

    /// A red button in a ring, the way a recorder's has always looked, in a tray that grounds the page.
    private var recordTray: some View {
        Button { store.startRecording() } label: {
            VStack(spacing: 6) {
                Circle()
                    .fill(Palette.record)
                    .padding(7)
                    .overlay { Circle().strokeBorder(Palette.primary.opacity(0.24), lineWidth: 3) }
                    .frame(width: 72, height: 72)
                Text("Record")
                    .font(Typo.smallMedium)
                    .foregroundStyle(Palette.secondary)
            }
            .padding(.horizontal, 32)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressStyle())
        .sensoryFeedback(.impact(weight: .medium), trigger: store.recorder?.id)
        .padding(.top, 16)
        .padding(.bottom, 8)
        .tray()
        .accessibilityLabel("Record")
        .accessibilityHint("Starts recording at once")
    }
}

/// Home's header while searching: one field for both jobs. Typing searches; Return asks.
private struct SearchField: View {
    @Environment(AppStore.self) private var store
    var focused: FocusState<Bool>.Binding
    @Binding var wantsFocus: Bool
    let cancel: () -> Void

    var body: some View {
        @Bindable var store = store
        HStack(spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.subheadline)
                    .foregroundStyle(Palette.tertiary)
                    .accessibilityHidden(true)
                TextField("Search or ask", text: $store.searchQuery)
                    .focused(focused)
                    .font(Typo.body)
                    .foregroundStyle(Palette.primary)
                    .submitLabel(.send)
                    .autocorrectionDisabled()
                    .onSubmit { store.askPastMeetings(store.searchQuery) }
                    .accessibilityLabel("Search or ask past meetings")
                    .accessibilityHint("Return asks")
                if !store.searchQuery.isEmpty {
                    Button { store.searchQuery = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.subheadline)
                            .foregroundStyle(Palette.tertiary)
                            .frame(width: 36, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(PressStyle())
                    .accessibilityLabel("Clear")
                }
            }
            .padding(.leading, 12)
            .padding(.trailing, store.searchQuery.isEmpty ? 12 : 0)
            .frame(height: 44)
            .background(Palette.surface, in: RoundedRectangle(cornerRadius: Radius.field, style: .continuous))
            Button("Cancel", action: cancel)
                .font(Typo.metaMedium)
                .foregroundStyle(Palette.secondary)
                .padding(.leading, 12)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
                .buttonStyle(PressStyle())
        }
        .onAppear {
            guard wantsFocus else { return }
            wantsFocus = false
            focused.wrappedValue = true
        }
    }
}

/// One search result: the item, what it is and when, and the words around the match with the match itself lit.
private struct HitRow: View {
    let hit: MemoryHit

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(hit.item.title)
                    .font(Typo.bodyMedium)
                    .foregroundStyle(Palette.primary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Text(context)
                    .font(Typo.small)
                    .foregroundStyle(Palette.tertiary)
                    .fixedSize()
            }
            if hit.snippet != hit.item.title {
                Text(excerpt)
                    .font(Typo.meta)
                    .foregroundStyle(Palette.secondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var context: String {
        let kind = switch hit.item.kind {
        case .meeting: "Meeting"
        case .review: "Review"
        case .recording: "Recording"
        }
        return hit.item.date.timeIntervalSince1970 > 0 ? "\(kind) · \(Format.day(hit.item.date))" : kind
    }

    private var excerpt: AttributedString {
        var whole = AttributedString()
        for part in hit.parts {
            var piece = AttributedString(part.text.replacingOccurrences(of: "\n", with: " "))
            if part.isMatch {
                piece.swiftUI.foregroundColor = Palette.primary
                piece.swiftUI.font = Typo.metaMedium
            }
            whole += piece
        }
        return whole
    }
}

/// The meeting to walk into: when, who and where, what the Mac says to bring, and the one way in. A meeting with a
/// link is joined; one in a room is recorded.
private struct UpNextCardView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.openURL) private var openURL
    let card: UpNextCard

    @State private var open = false

    private var unfolds: Bool { !card.brief.isEmpty || !card.owed.isEmpty }
    private var title: String { card.title.isEmpty ? "Meeting" : card.title }
    private var joinURL: URL? {
        guard let url = card.meetingURL.flatMap({ URL(string: $0) }), ["http", "https"].contains(url.scheme?.lowercased()) else {
            return nil
        }
        return url
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button {
                withAnimation(.snappy(duration: 0.26)) { open.toggle() }
            } label: {
                summary
            }
            .buttonStyle(PressStyle())
            .disabled(!unfolds)
            .accessibilityHint(unfolds ? (open ? "Folds the brief" : "Unfolds the brief") : "")

            HStack(spacing: 8) {
                if let joinURL {
                    Button { openURL(joinURL) } label: {
                        Text("Join")
                            .font(Typo.metaMedium)
                            .foregroundStyle(Palette.onAccent)
                            .padding(.horizontal, 20)
                            .frame(height: 36)
                            .background(Palette.accent, in: Capsule())
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(PressStyle())
                    .accessibilityLabel("Join \(title)")
                    record("Record", spoken: "Record \(title)")
                } else {
                    record("Start", spoken: "Start recording \(title)")
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, -4)
        }
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 4) {
            TimelineView(.everyMinute) { context in
                let now = context.date
                let starts = Format.startsIn(card.start, now: now)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(title)
                            .font(Typo.bodySemibold)
                            .foregroundStyle(Palette.primary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        Spacer(minLength: 0)
                        Text(starts)
                            .font(Typo.smallSemibold)
                            .monospacedDigit()
                            .foregroundStyle(card.start <= now ? Palette.primary : Palette.secondary)
                            .fixedSize()
                    }
                    HStack(spacing: 8) {
                        Text(meta(showsClock: card.start.timeIntervalSince(now) < 3600))
                            .font(Typo.meta)
                            .monospacedDigit()
                            .foregroundStyle(Palette.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        if !card.owed.isEmpty { OwedPill(count: card.owed.count) }
                        if unfolds { Chevron(open: open) }
                    }
                }
            }
            if unfolds, open || !card.brief.isEmpty {
                BriefList(brief: card.brief, owed: card.owed, folded: !open).padding(.top, 4)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    /// The clock time while the label above counts down, then who and where.
    private func meta(showsClock: Bool) -> String {
        ([showsClock ? Format.time(card.start) : nil, Format.firstNames(card.people), card.location?.isEmpty == false ? card.location : nil] as [String?])
            .compactMap { $0 }
            .joined(separator: " · ")
    }

    /// The Record button's red dot, small: this starts a recording named for the meeting, with its brief.
    private func record(_ word: String, spoken: String) -> some View {
        Button { store.startRecording(for: card) } label: {
            HStack(spacing: 8) {
                Circle().fill(Palette.record).frame(width: 10, height: 10)
                Text(word)
            }
            .font(Typo.metaMedium)
            .foregroundStyle(Palette.primary)
            .padding(.horizontal, 16)
            .frame(height: 36)
            .background(Palette.fill, in: Capsule())
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressStyle())
        .accessibilityLabel(spoken)
        .accessibilityHint("Starts recording at once")
    }
}

/// A meeting after the one on the card, in one line. Tapping it brings its brief up into the card.
private struct LaterRow: View {
    let card: UpNextCard
    /// How many more meetings this row stands for while the rest are folded away.
    let hidden: Int

    var body: some View {
        HStack(spacing: 10) {
            TimelineView(.everyMinute) { context in
                Text(Format.startsIn(card.start, now: context.date))
                    .font(Typo.meta)
                    .monospacedDigit()
                    .foregroundStyle(Palette.tertiary)
                    .fixedSize()
            }
            Text(card.title.isEmpty ? "Meeting" : card.title)
                .font(Typo.meta)
                .foregroundStyle(Palette.secondary)
                .lineLimit(1)
            Spacer(minLength: 0)
            if hidden > 0 {
                Text("+\(hidden)").font(Typo.small).monospacedDigit().foregroundStyle(Palette.tertiary)
                Chevron(open: false)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityHint(hidden > 0 ? "Shows \(hidden) more" : "Shows its brief")
    }
}

/// Whether this iPhone is paired and in step with Hereby Relay: a dot when all is well, a word when it is not. It
/// opens pairing and settings.
private struct StatusControl: View {
    let status: AppStore.RelayStatus
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: 8) {
                if let word {
                    Text(word).font(Typo.metaMedium).foregroundStyle(Palette.secondary)
                }
                switch status {
                case .syncing: ProgressView().controlSize(.mini)
                case .paired: Circle().fill(Palette.ok).frame(width: 6, height: 6)
                case .notPaired: Circle().strokeBorder(Palette.tertiary, lineWidth: 1.5).frame(width: 7, height: 7)
                case .offline, .refused: Circle().fill(Palette.warn).frame(width: 6, height: 6)
                }
                Image(systemName: "gearshape")
                    .font(.body)
                    .foregroundStyle(Palette.secondary)
            }
            .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressStyle())
        .accessibilityLabel("Hereby Relay, \(spoken)")
        .accessibilityHint("Opens pairing and settings")
    }

    /// Shown only when something needs saying.
    private var word: String? {
        switch status {
        case .paired, .syncing: nil
        case .notPaired: "Not paired"
        case .offline: "Offline"
        case .refused: "Needs attention"
        }
    }

    private var spoken: String {
        switch status {
        case .paired: "paired"
        case .syncing: "syncing"
        case .notPaired: "not paired"
        case .offline: "offline"
        case .refused: "needs attention"
        }
    }
}

private struct ReviewRow: View {
    let pending: PendingReview

    var body: some View {
        let meeting = pending.review.meeting
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(meeting.title)
                    .font(Typo.bodySemibold)
                    .foregroundStyle(Palette.primary)
                    .multilineTextAlignment(.leading)
                Text([Format.day(stamp: meeting.date), Format.people(meeting.people)].compactMap { $0 }.joined(separator: " · "))
                    .font(Typo.meta)
                    .foregroundStyle(Palette.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            Text(Format.tasks(pending.review.tasks.count))
                .font(Typo.smallSemibold)
                .monospacedDigit()
                .foregroundStyle(Palette.accent)
                .padding(.horizontal, 10)
                .frame(height: 26)
                .background(Palette.accent.opacity(0.14), in: Capsule())
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Palette.tertiary)
                .accessibilityHidden(true)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// A meeting the Mac filed, or a review approved here: its name, when, how long and who, and a mark once approved.
private struct MemoryLabel: View {
    let item: MemoryItem
    /// The filed meeting behind a meeting row, for its length and whether its review was approved here.
    let meeting: MeetingMemory?

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title.isEmpty ? "Meeting" : item.title)
                    .font(Typo.bodyMedium)
                    .foregroundStyle(Palette.primary)
                    .lineLimit(1)
                Text(meta)
                    .font(Typo.meta)
                    .foregroundStyle(Palette.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if item.kind == .review || meeting?.archivedReview != nil { ApprovedMark() }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var meta: String {
        let length = meeting.flatMap { meeting in meeting.end.map { $0.timeIntervalSince(meeting.start) } }
        return ([Format.day(item.date), length.flatMap { $0 >= 60 ? Format.length($0) : nil }, Format.firstNames(item.people)] as [String?])
            .compactMap { $0 }
            .joined(separator: " · ")
    }
}

private struct RecordingRow: View {
    @Environment(AppStore.self) private var store
    let recording: LocalRecording
    let open: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button(action: open) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(recording.title)
                        .font(Typo.bodyMedium)
                        .foregroundStyle(Palette.primary)
                        .lineLimit(1)
                    Text("\(Format.day(recording.startedAt)) · \(Format.length(recording.duration))")
                        .font(Typo.meta)
                        .foregroundStyle(Palette.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(PressStyle())
            SyncBadge(state: recording.sync, paired: store.pairing != nil) {
                Task { await store.upload(recording.id) }
            }
        }
    }
}

/// Where a recording stands with the Mac, as a glyph. Only a failed one is a button. `words` spells out the states
/// that are still on their way, for a recording's own screen.
struct SyncBadge: View {
    let state: LocalRecording.SyncState
    let paired: Bool
    var words = false
    let retry: () -> Void

    var body: some View {
        switch state {
        case .failed where paired:
            Button(action: retry) {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.clockwise").font(.caption2.weight(.bold))
                    Text("Retry")
                }
                .font(Typo.smallSemibold)
                .foregroundStyle(Palette.warn)
                .padding(.horizontal, 10)
                .frame(height: 28)
                .background(Palette.warn.opacity(0.16), in: Capsule())
                .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                .contentShape(Rectangle())
            }
            .buttonStyle(PressStyle())
            .accessibilityLabel("Not sent. Retry")
        case .syncing:
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                if words { Text("Syncing") }
            }
            .status("Syncing")
        case .synced:
            Image(systemName: "checkmark.circle.fill")
                .font(words ? .footnote : .body)
                .status("Sent to Mac")
        case .recording:
            HStack(spacing: 6) {
                Circle().fill(Palette.record).frame(width: 8, height: 8)
                if words { Text("Recording") }
            }
            .status("Recording")
        case .pendingSync, .failed:
            let label = paired ? "Waiting to send" : "On this iPhone"
            HStack(spacing: 6) {
                Image(systemName: paired ? "arrow.up.circle" : "iphone").font(words ? .footnote : .body)
                if words { Text(label) }
            }
            .status(label)
        }
    }
}

private extension View {
    /// A quiet status glyph that VoiceOver reads as one phrase.
    func status(_ spoken: String) -> some View {
        font(Typo.small)
            .foregroundStyle(Palette.tertiary)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(spoken)
    }
}
