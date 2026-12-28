import SwiftUI
import LMLCore

struct LiveView: View {
    let content: LiveContent
    let paused: Bool
    @Bindable var store: PanelStore

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.leading, 16)
                .padding(.trailing, 12)
                .padding(.top, 14)
                .padding(.bottom, 10)
            Hairline()
            ProblemBanner(store: store)
                .padding(.horizontal, 16)
                .padding(.top, store.health.isOK ? 0 : 12)
            if let target = store.hermesTarget(for: content), store.hermes(target).isOn {
                HermesCard(target: target, store: store)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                Hairline()
            }
            ConversationView(items: content.items, startedAt: content.startedAt, themName: content.themName, paused: paused,
                             zone: store.timeZone, locale: store.locale) { id in Task { await store.retryAsk(id) } }
                .equatable()
            Hairline()
            VStack(alignment: .leading, spacing: 10) {
                status
                if quickShown { LiveQuickButtons(store: store).transition(.opacity) }
                AskBar(placeholder: "Ask about this call", text: $store.askDraft, waiting: store.isAsking) {
                    Task { await store.submitAsk() }
                } leading: {
                    MarkButton(store: store, paused: paused)
                } accessory: {
                    if quickAvailable { QuickToggle(store: store) }
                }
                .disabled(content.sid == nil)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 12)
        }
    }

    /// The one-tap questions need a session to ask about, and a call that is being heard.
    private var quickAvailable: Bool { content.sid != nil && !paused }
    private var quickShown: Bool { quickAvailable && store.quickOpen }

    /// One line for the call, one for its controls: the title is never cut short to make room for a button.
    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                TallyLight(status: paused ? .paused : .recording)
                Text(content.title)
                    .font(Fonts.titleSmall)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .accessibilityLabel((paused ? "Paused, " : "Recording, ") + content.title)
                Spacer(minLength: 8)
                Elapsed(startedAt: content.startedAt, stoppedAt: content.stoppedAt, paused: paused, store: store)
                    .padding(.trailing, 4)
            }
            HStack(spacing: 0) {
                Text(PanelText.liveDetail(content))
                    .font(Fonts.sub)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.leading, 18)
                Spacer(minLength: 6)
                if content.sid != nil {
                    Button { store.toggleOverlay() } label: {
                        Image(systemName: store.overlayVisible ? "sidebar.right" : "sidebar.squares.right")
                    }
                    .buttonStyle(ToolbarIconStyle())
                    .help(overlayHelp)
                    .accessibilityLabel(store.overlayVisible ? "Hide the overlay" : "Show the overlay")
                }
                Button { store.navigate(.list) } label: { Image(systemName: "list.bullet") }
                    .buttonStyle(ToolbarIconStyle())
                    .help("Earlier meetings, and ask about any of them")
                    .accessibilityLabel("All recent meetings")
                Menu {
                    if !paused { Button("Pause") { Task { await store.perform(.pause) } } }
                    if let sid = content.sid {
                        Button("Not a meeting, delete it") { Task { await store.perform(.notAMeeting(sid: sid)) } }
                    }
                    Divider()
                    Picker("Overlay style", selection: $store.overlayStyle) {
                        ForEach(OverlayStyle.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 12, weight: .medium))
                        .frame(width: 26, height: 26)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("More")
                if paused {
                    Button("Resume") { Task { await store.perform(.resume) } }
                        .buttonStyle(PanelButtonStyle(kind: .primary, small: true))
                        .padding(.leading, 6)
                }
                Button { Task { await store.perform(.stop) } } label: {
                    HStack(spacing: 6) {
                        RoundedRectangle(cornerRadius: 2, style: .continuous).fill(Palette.record).frame(width: 8, height: 8)
                        Text("Stop")
                    }
                }
                .buttonStyle(PanelButtonStyle(small: true))
                .padding(.leading, 6)
                .accessibilityLabel("Stop")
            }
            .disabled(store.isBusy)
        }
    }

    private var overlayHelp: String {
        let action = store.overlayVisible ? "Hide the overlay" : "Show the overlay"
        return store.overlayToggleHint.map { "\(action) (\($0))" } ?? action
    }

    @ViewBuilder private var status: some View {
        let missed = store.activeFlash == .markMissed
        if store.action != .idle || missed {
            VStack(alignment: .leading, spacing: 8) {
                if missed {
                    Label(paused ? "Paused, so nothing was marked" : "Moment not marked", systemImage: "flag.slash")
                        .font(Fonts.sub)
                        .foregroundStyle(Palette.record)
                }
                ActionFooter(store: store)
            }
            .padding(.horizontal, 4)
        }
    }
}

struct Elapsed: View {
    let startedAt: Date?
    let stoppedAt: Date?
    let paused: Bool
    let store: PanelStore
    var font = Fonts.timer

    var body: some View {
        if let startedAt, !paused || stoppedAt != nil {
            let seconds = (stoppedAt ?? store.now).timeIntervalSince(startedAt)
            Text(PanelText.elapsed(seconds))
                .font(font)
                .foregroundStyle(paused ? .secondary : .primary)
                .fixedSize()
                .accessibilityLabel((paused ? "Paused at " : "Recording for ") + PanelText.duration(seconds))
        }
    }
}

private struct MarkButton: View {
    let store: PanelStore
    let paused: Bool

    var body: some View {
        let marked = store.activeFlash == .marked
        Button { Task { await store.markMoment() } } label: {
            HStack(spacing: 6) {
                Image(systemName: marked ? "checkmark" : "flag.fill").font(.system(size: 10, weight: .semibold))
                Text(marked ? "Marked" : "Mark")
                if store.shortcutAvailable, !marked { ShortcutHint(keys: "⌥M") }
            }
        }
        .buttonStyle(PanelButtonStyle(kind: .primary, flashed: marked))
        .disabled(paused || store.isBusy)
        .help(store.shortcutAvailable ? "Mark this moment (⌥M from any app)" : "Mark this moment")
        .accessibilityLabel("Mark moment")
        .accessibilityHint(store.shortcutAvailable ? "Shortcut Option M, works from any app" : "")
    }
}

struct ConversationView: View, Equatable {
    let items: [ConversationItem]
    let startedAt: Date?
    let themName: String?
    let paused: Bool
    let zone: TimeZone
    let locale: Locale
    let retry: (UUID) -> Void
    @State private var atBottom = true

    nonisolated static func == (a: ConversationView, b: ConversationView) -> Bool {
        a.items == b.items && a.startedAt == b.startedAt && a.themName == b.themName && a.paused == b.paused && a.zone == b.zone && a.locale == b.locale
    }

    var body: some View {
        VStack(spacing: 0) {
            if paused {
                Text("Paused · nothing is being captured")
                    .font(.system(size: 12, weight: .medium))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(Palette.warn.opacity(0.1))
                Hairline()
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 9) {
                        if items.isEmpty {
                            Text(paused ? "Nothing is being recorded until you resume." : "Listening…").foregroundStyle(.secondary)
                        }
                        ForEach(items) { item in
                            row(item)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                    .id(Self.end)
                }
                .defaultScrollAnchor(.bottom)
                .defaultScrollAnchor(.top, for: .alignment)
                .onScrollGeometryChange(for: Bool.self) { geometry in
                    geometry.contentOffset.y + geometry.containerSize.height >= geometry.contentSize.height - 40
                } action: { _, bottom in
                    atBottom = bottom
                }
                .onChange(of: items) {
                    if atBottom { proxy.scrollTo(Self.end, anchor: .bottom) }
                }
            }
        }
        .frame(height: PanelRules.conversationHeight)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Conversation")
    }

    private static let end = "conversation"
    /// The time column: as wide as "12:04", so every line's words start on one edge.
    private static let gutter: CGFloat = 32
    private static let gutterGap: CGFloat = 8

    @ViewBuilder private func row(_ item: ConversationItem) -> some View {
        switch item {
        case .line(let line):
            let me = line.speaker == "me"
            HStack(alignment: .firstTextBaseline, spacing: Self.gutterGap) {
                Text(stamp(line.at))
                    .font(Fonts.stamp)
                    .foregroundStyle(.tertiary)
                    .frame(minWidth: Self.gutter, alignment: .leading)
                    .fixedSize()
                Text("\(Text(PanelText.speaker(line.speaker, them: themName)).fontWeight(.semibold).foregroundStyle(me ? .secondary : .primary))  \(line.text)")
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            .opacity(paused ? 0.5 : 1)
        case .mark(let at):
            HStack(spacing: Self.gutterGap) {
                Image(systemName: "flag.fill").font(.system(size: 10)).frame(width: Self.gutter, alignment: .leading)
                Text("Marked \(stamp(at))").font(.system(size: 12, weight: .medium)).fixedSize()
                Rectangle().fill(Palette.record.opacity(0.3)).frame(height: 0.5)
            }
            .foregroundStyle(Palette.record)
            .padding(.vertical, 2)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Marked at \(stamp(at))")
        case .warning(let warning):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "exclamationmark.bubble").font(.system(size: 12)).foregroundStyle(Palette.warn).frame(width: 14)
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(Text("Heads up").fontWeight(.medium))\(Text(" · \(warning.n) of 3").foregroundStyle(.secondary))")
                        .font(Fonts.sub)
                    Text(warning.text).fixedSize(horizontal: false, vertical: true)
                }
                .lineSpacing(2)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .card(tint: Palette.warn)
            .padding(.vertical, 2)
            .accessibilityElement(children: .combine)
        case .ask(let entry):
            AskBubble(entry: entry) { retry(entry.id) }
        }
    }

    private func stamp(_ at: Date) -> String { PanelText.stamp(at, since: startedAt, in: zone, locale: locale) }
}

/// The overlay's one-tap questions, here too so they work with the overlay hidden. Closed until the ask field's
/// chevron opens them, and closed again once one is asked.
private struct LiveQuickButtons: View {
    let store: PanelStore

    var body: some View {
        FlowRow(spacing: 6) {
            ForEach(OverlayRules.buttons, id: \.self) { kind in
                Button { Task { await store.quickAsk(kind) } } label: {
                    HStack(spacing: 5) {
                        Text(PanelCopy.quickLabel(kind))
                        if kind == .say, let hint = store.overlaySayHint { ShortcutHint(keys: hint) }
                    }
                }
                .buttonStyle(QuickChipButtonStyle())
                .accessibilityLabel(PanelCopy.quickLabel(kind))
            }
        }
        .disabled(store.isAsking)
    }
}
