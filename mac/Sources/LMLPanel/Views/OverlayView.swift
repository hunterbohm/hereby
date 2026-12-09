import SwiftUI
import LMLCore

/// The three overlay shapes; the user switches between them from the overlay's header.
public enum OverlayStyle: String, CaseIterable, Sendable {
    case strip, card, pill

    public var label: String {
        switch self {
        case .strip: "Side strip"
        case .card: "Floating card"
        case .pill: "Top pill"
        }
    }

    var symbol: String {
        switch self {
        case .strip: "sidebar.right"
        case .card: "rectangle.inset.topright.filled"
        case .pill: "capsule"
        }
    }

    var radius: CGFloat { 14 }
}

public enum OverlayRules {
    public static let stripWidth: CGFloat = 320
    /// The strip's gap from the screen's edges.
    public static let stripMargin: CGFloat = 8
    public static let cardWidth: CGFloat = 340
    public static let pillOpenWidth: CGFloat = 460
    public static let cardLines = 2
    static let buttons: [QuickAsk] = [.say, .recap, .asked, .check, .screen]
}

/// The live call over every other window: transcript, nudges, and fast answers, in the user's chosen style.
public struct OverlayView: View {
    let store: PanelStore

    public init(store: PanelStore) { self.store = store }

    public var body: some View {
        Group {
            if let live = store.live {
                switch store.overlayStyle {
                case .strip: StripOverlay(content: live.content, paused: live.paused, store: store)
                case .card: CardOverlay(content: live.content, paused: live.paused, store: store)
                case .pill: PillOverlay(content: live.content, paused: live.paused, store: store)
                }
            }
        }
        .font(Fonts.body)
        .environment(\.colorScheme, .dark)
        // Glass with a dark wash, so the words hold over a white document as well as over a dark call window, and a rim
        // that is lit from above.
        .background {
            ZStack {
                OverlayMaterial()
                Color.black.opacity(0.28)
            }
            .clipShape(shape)
        }
        .overlay(shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.2), .white.opacity(0.06)],
                                                   startPoint: .top, endPoint: .bottom), lineWidth: 0.5))
    }

    /// The closed pill is a capsule; every other shape shares one corner.
    private var shape: RoundedRectangle {
        let closedPill = store.overlayStyle == .pill && !store.pillOpen
        return RoundedRectangle(cornerRadius: closedPill ? 17 : store.overlayStyle.radius, style: .continuous)
    }
}

/// The whole call down the screen's edge: one bar on top, the transcript, one dock at the bottom.
private struct StripOverlay: View {
    let content: LiveContent
    let paused: Bool
    let store: PanelStore

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            OverlayTopBar(content: content, paused: paused, store: store)
            NudgeBanner(content: content)
            OverlayTranscript(content: content, paused: paused, store: store, limit: nil)
                .frame(maxHeight: .infinity)
            LatestAnswer(content: content, store: store)
            OverlayDock(store: store, paused: paused)
        }
        .padding(12)
        .frame(width: OverlayRules.stripWidth)
        .frame(maxHeight: .infinity)
    }
}

private struct CardOverlay: View {
    let content: LiveContent
    let paused: Bool
    let store: PanelStore

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            OverlayTopBar(content: content, paused: paused, store: store)
            NudgeBanner(content: content)
            LatestAnswer(content: content, store: store)
            OverlayTranscript(content: content, paused: paused, store: store, limit: OverlayRules.cardLines)
            OverlayDock(store: store, paused: paused)
        }
        .padding(12)
        .frame(width: OverlayRules.cardWidth)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// Closed: the lamp, the newest line, and a chevron. Open: the card's bar, nudge, answer, and dock under it.
private struct PillOverlay: View {
    let content: LiveContent
    let paused: Bool
    @Bindable var store: PanelStore

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                TallyLight(status: paused ? .paused : .recording)
                if let line = content.lines.last {
                    Text("\(Text(PanelText.speaker(line.speaker, them: content.themName)).fontWeight(.semibold).foregroundStyle(.white))  \(line.text)")
                        .font(Fonts.sub)
                        .foregroundStyle(Color.white.opacity(0.7))
                        .lineLimit(1)
                        .truncationMode(.head)
                        .frame(maxWidth: store.pillOpen ? .infinity : 300, alignment: .leading)
                } else {
                    Text(paused ? "Paused" : "Listening…").font(Fonts.sub).foregroundStyle(.secondary)
                        .frame(maxWidth: store.pillOpen ? .infinity : nil, alignment: .leading)
                }
                if content.latestWarning != nil, !store.pillOpen {
                    Circle().fill(Palette.warn).frame(width: 6, height: 6).accessibilityLabel("Nudge")
                }
                Button { withAnimation(.snappy(duration: 0.25)) { store.pillOpen.toggle() } } label: {
                    Image(systemName: store.pillOpen ? "chevron.up" : "chevron.down")
                }
                .buttonStyle(OverlayIconStyle(small: true))
                .accessibilityLabel(store.pillOpen ? "Close" : "Open")
            }
            if store.pillOpen {
                OverlayRule().padding(.horizontal, -14)
                OverlayTopBar(content: content, paused: paused, store: store, lamp: false)
                NudgeBanner(content: content)
                LatestAnswer(content: content, store: store)
                OverlayDock(store: store, paused: paused)
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, store.pillOpen ? 14 : 6)
        .padding(.top, 6)
        .padding(.bottom, store.pillOpen ? 12 : 6)
        .frame(width: store.pillOpen ? OverlayRules.pillOpenWidth : nil)
        .fixedSize(horizontal: !store.pillOpen, vertical: true)
    }
}

private struct OverlayRule: View {
    var body: some View { Rectangle().fill(.white.opacity(0.12)).frame(height: 0.5).accessibilityHidden(true) }
}

/// One line: the lamp, the title, the timer, then the three things done to the overlay itself as bare glyphs. Mark and
/// the questions live in the dock, where the hand already is.
private struct OverlayTopBar: View {
    let content: LiveContent
    let paused: Bool
    let store: PanelStore
    /// The open pill shows the lamp on its own line above.
    var lamp = true

    var body: some View {
        HStack(spacing: 8) {
            if lamp { TallyLight(status: paused ? .paused : .recording) }
            Text(content.title)
                .font(Fonts.titleSmall)
                .lineLimit(1)
                .truncationMode(.tail)
                .accessibilityLabel((paused ? "Paused, " : "Recording, ") + content.title)
            Spacer(minLength: 4)
            Elapsed(startedAt: content.startedAt, stoppedAt: content.stoppedAt, paused: paused, store: store,
                    font: Fonts.sub.monospacedDigit())
                .opacity(0.7)
            HStack(spacing: 0) {
                Menu {
                    ForEach(OverlayStyle.allCases, id: \.self) { style in
                        Button { store.overlayStyle = style } label: {
                            Label(style.label, systemImage: style == store.overlayStyle ? "checkmark" : style.symbol)
                        }
                    }
                } label: {
                    Image(systemName: store.overlayStyle.symbol)
                }
                .menuStyle(.button)
                .buttonStyle(OverlayIconStyle())
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Overlay style")
                .accessibilityLabel("Overlay style")
                Button { store.toggleOverlay() } label: { Image(systemName: "eye.slash") }
                    .buttonStyle(OverlayIconStyle())
                    .help(store.overlayToggleHint.map { "Hide until the next call (\($0) shows it again)" } ?? "Hide until the next call")
                    .accessibilityLabel("Hide overlay")
                Button { Task { await store.perform(.stop) } } label: { Image(systemName: "stop.fill") }
                    .buttonStyle(OverlayIconStyle(destructive: true))
                    .disabled(store.isBusy)
                    .help("Stop recording; the call still files")
                    .accessibilityLabel("Stop recording")
            }
            .padding(.trailing, -4)
        }
    }
}

/// The overlay's one bar of actions: Mark, the ask field, and a chevron that opens the quick questions above it.
private struct OverlayDock: View {
    @Bindable var store: PanelStore
    let paused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if store.quickOpen, !paused { QuickButtons(store: store).transition(.opacity) }
            HStack(spacing: 6) {
                mark
                field
            }
        }
    }

    /// Mark is the one thing to reach for mid-call, so it alone carries a label and a filled face.
    private var mark: some View {
        let marked = store.activeFlash == .marked
        return Button { Task { await store.markMoment() } } label: {
            HStack(spacing: 5) {
                Image(systemName: marked ? "checkmark" : "flag.fill").font(.system(size: 10, weight: .semibold))
                Text(marked ? "Marked" : "Mark")
            }
        }
        .buttonStyle(OverlayButtonStyle(tone: marked ? .done : .prominent))
        .disabled(paused)
        .help(store.shortcutAvailable ? "Mark this moment (⌥M)" : "Mark this moment")
        .accessibilityLabel("Mark moment")
    }

    private var field: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return HStack(spacing: 4) {
            TextField("", text: $store.askDraft, prompt: Text("Ask about this call").foregroundStyle(.white.opacity(0.4)))
                .textFieldStyle(.plain)
                .font(Fonts.body)
                .onSubmit { Task { await store.submitAsk() } }
                .accessibilityLabel("Ask about this call")
            if store.isAsking { ProgressView().controlSize(.mini) }
            QuickToggle(store: store).foregroundStyle(.white)
        }
        .padding(.leading, 10)
        .padding(.trailing, 4)
        .frame(height: 28)
        .background(.black.opacity(0.2), in: shape)
        .overlay(shape.strokeBorder(.white.opacity(0.12), lineWidth: 0.5))
        .disabled(paused)
        .opacity(paused ? 0.5 : 1)
    }
}

/// A bare glyph on the overlay's glass: no face until the pointer is over it. Stop is the one in red ink.
private struct OverlayIconStyle: ButtonStyle {
    var small = false
    var destructive = false

    func makeBody(configuration: Configuration) -> some View { Face(configuration: configuration, small: small, destructive: destructive) }

    private struct Face: View {
        let configuration: ButtonStyleConfiguration
        let small: Bool
        let destructive: Bool
        @Environment(\.isEnabled) private var isEnabled
        @State private var hovering = false

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
            let ink = destructive ? Palette.recordInk : Color.white
            configuration.label
                .font(.system(size: small || destructive ? 10 : 12, weight: small ? .semibold : .medium))
                .foregroundStyle(ink.opacity(hovering || destructive ? 0.95 : 0.55))
                .frame(width: 24, height: 24)
                .background((destructive ? Palette.record : Color.white).opacity(configuration.isPressed ? 0.24 : (hovering ? 0.14 : 0.0001)), in: shape)
                .contentShape(shape)
                .opacity(isEnabled ? 1 : 0.4)
                .onHover { hovering = $0 }
        }
    }
}

/// A labeled button on the overlay's glass.
private struct OverlayButtonStyle: ButtonStyle {
    enum Tone { case quiet, prominent, done }

    var tone: Tone = .quiet

    func makeBody(configuration: Configuration) -> some View { Face(configuration: configuration, tone: tone) }

    private struct Face: View {
        let configuration: ButtonStyleConfiguration
        let tone: Tone
        @Environment(\.isEnabled) private var isEnabled
        @State private var hovering = false

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: tone == .quiet ? Radius.control : 8, style: .continuous)
            configuration.label
                .font(.system(size: 12, weight: tone == .quiet ? .regular : .medium))
                .lineLimit(1)
                .foregroundStyle(Color.white.opacity(tone == .quiet ? 0.84 : 1))
                .padding(.horizontal, 10)
                .frame(height: tone == .quiet ? 24 : 28)
                .background(fill.opacity(configuration.isPressed ? 0.7 : 1), in: shape)
                .overlay(shape.strokeBorder(.white.opacity(tone == .quiet ? 0.16 : 0), lineWidth: 0.5))
                .contentShape(shape)
                .opacity(isEnabled ? 1 : 0.4)
                .onHover { hovering = $0 }
                .fixedSize()
        }

        private var fill: Color {
            switch tone {
            case .quiet: .white.opacity(hovering ? 0.12 : 0.0001)
            case .prominent: .white.opacity(hovering ? 0.24 : 0.16)
            case .done: Palette.ok
            }
        }
    }
}

/// The newest nudge, set off by an amber rule down its edge rather than a box.
private struct NudgeBanner: View {
    let content: LiveContent

    var body: some View {
        if let warning = content.latestWarning {
            VStack(alignment: .leading, spacing: 3) {
                Text(warning.text).font(.system(size: 13, weight: .medium)).fixedSize(horizontal: false, vertical: true)
                Text("Nudge \(warning.n) of 3 · also texted to your phone").font(Fonts.tag).foregroundStyle(Palette.warn.opacity(0.9))
            }
            .lineSpacing(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 11)
            .overlay(alignment: .leading) {
                RoundedRectangle(cornerRadius: 1, style: .continuous).fill(Palette.warn).frame(width: 2)
            }
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
        }
    }
}

private struct LatestAnswer: View {
    let content: LiveContent
    let store: PanelStore

    var body: some View {
        if let entry = content.latestAsk {
            AskBubble(entry: entry) { Task { await store.retryAsk(entry.id) } }
        }
    }
}

/// The one-tap questions, shown while the dock's chevron has them open.
private struct QuickButtons: View {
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
                .buttonStyle(OverlayButtonStyle())
                .accessibilityLabel(PanelCopy.quickLabel(kind))
            }
        }
        .disabled(store.isAsking)
    }
}

private struct OverlayTranscript: View {
    let content: LiveContent
    let paused: Bool
    let store: PanelStore
    /// The newest lines to show without scrolling; nil shows the whole call in a scroll view.
    let limit: Int?

    var body: some View {
        if let limit {
            lines(Array(content.transcript.suffix(limit)))
        } else {
            ScrollView {
                lines(content.transcript)
                    .padding(.top, 24)
                    .padding(.bottom, 2)
            }
            .defaultScrollAnchor(.bottom)
            .scrollIndicators(.never)
            .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.1)],
                                 startPoint: .top, endPoint: .bottom))
        }
    }

    private func lines(_ items: [ConversationItem]) -> some View {
        let newest = items.last?.id
        return LazyVStack(alignment: .leading, spacing: 8) {
            if items.isEmpty {
                Text(paused ? "Nothing is recorded until you resume." : "Listening…").font(Fonts.sub).foregroundStyle(.secondary)
            }
            ForEach(items) { item in
                switch item {
                case .line(let line):
                    let me = line.speaker == "me"
                    Text("\(Text(PanelText.speaker(line.speaker, them: content.themName)).fontWeight(.semibold).foregroundStyle(.white.opacity(me ? 0.55 : 1)))  \(line.text)")
                        .font(Fonts.sub)
                        .foregroundStyle(.white.opacity(item.id == newest ? 0.95 : 0.6))
                        .lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                case .mark(let at):
                    HStack(spacing: 6) {
                        Image(systemName: "flag.fill").font(.system(size: 9))
                        Text("Marked \(PanelText.stamp(at, since: content.startedAt, in: store.timeZone, locale: store.locale))")
                            .font(Fonts.tag.weight(.medium))
                            .fixedSize()
                        Rectangle().fill(Palette.recordInk.opacity(0.3)).frame(height: 0.5)
                    }
                    .foregroundStyle(Palette.recordInk)
                case .warning, .ask:
                    EmptyView()
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .opacity(paused ? 0.55 : 1)
    }
}

/// Lays its children out in rows, wrapping to the next row when one would overflow.
struct FlowRow: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, row: CGFloat = 0, widest: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width { y += row + spacing; x = 0; row = 0 }
            x += size.width + spacing
            row = max(row, size.height)
            widest = max(widest, x - spacing)
        }
        return CGSize(width: proposal.width ?? widest, height: y + row)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, row: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX { y += row + spacing; x = bounds.minX; row = 0 }
            subview.place(at: CGPoint(x: x, y: y), proposal: .unspecified)
            x += size.width + spacing
            row = max(row, size.height)
        }
    }
}

struct OverlayMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

extension LiveContent {
    var lines: [TranscriptLine] { items.compactMap { if case .line(let line) = $0 { line } else { nil } } }
    /// Lines and marks only; the overlay shows nudges and answers in their own places.
    var transcript: [ConversationItem] {
        items.filter { if case .line = $0 { true } else if case .mark = $0 { true } else { false } }
    }
    var latestWarning: PanelWarning? { items.compactMap { if case .warning(let w) = $0 { w } else { nil } }.max { $0.n < $1.n } }
    var latestAsk: AskEntry? { items.compactMap { if case .ask(let entry) = $0 { entry } else { nil } }.last }
}
