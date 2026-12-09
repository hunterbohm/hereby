import HerebyCore
import SwiftUI
import UIKit

/// One neutral ramp, one accent, and three colors that only ever carry meaning: red while recording, green for
/// done, amber for a warning.
enum Palette {
    static let paper = dynamic(light: 0xF4F4F5, dark: 0x0A0A0B)
    static let surface = dynamic(light: 0xFFFFFF, dark: 0x17171A)

    // The three text roles.
    static let primary = dynamic(light: 0x121214, dark: 0xF2F2F4)
    static let secondary = dynamic(light: 0x5E5F66, dark: 0xA2A3AB)
    static let tertiary = dynamic(light: 0x8C8D94, dark: 0x6C6D75)

    static let accent = dynamic(light: 0x2563EB, dark: 0x6AA1FF)
    static let onAccent = dynamic(light: 0xFFFFFF, dark: 0x08090C)

    static let record = dynamic(light: 0xE5484D, dark: 0xF2555A)
    static let ok = dynamic(light: 0x1A8245, dark: 0x4CC38A)
    static let bad = dynamic(light: 0xC5302A, dark: 0xFF8078)
    static let warn = dynamic(light: 0xA86400, dark: 0xE8A23A)

    static let separator = Color.primary.opacity(0.08)
    /// A quiet step below a surface: chips, fields, the scrubber's track.
    static let fill = Color.primary.opacity(0.06)

    private static func dynamic(light: UInt32, dark: UInt32) -> Color {
        Color(uiColor: UIColor { traits in
            let hex = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        })
    }
}

/// SF Pro and nothing else, in three weights. Every size follows Dynamic Type. Timers and timestamps take
/// `.monospacedDigit()` so their digits hold still in the same typeface.
enum Typo {
    /// 28: the app's name on Home.
    static let wordmark = Font.title.weight(.semibold)
    /// 24: the one title at the top of a screen. Read at render time, so it follows the text size in use.
    static var title: Font { scaled(24, .semibold, relativeTo: .title2) }
    /// 20: a title the owner types.
    static let heading = Font.title3.weight(.semibold)
    /// 17
    static let body = Font.body
    static let bodyMedium = Font.body.weight(.medium)
    static let bodySemibold = Font.body.weight(.semibold)
    /// 15: metadata under a title, supporting text.
    static let meta = Font.subheadline
    static let metaMedium = Font.subheadline.weight(.medium)
    /// 13: section labels, chips, footnotes.
    static let small = Font.footnote
    static let smallMedium = Font.footnote.weight(.medium)
    static let smallSemibold = Font.footnote.weight(.semibold)

    /// 34: the running clock on the recording screen.
    static var clock: Font { scaled(34, .medium, relativeTo: .largeTitle).monospacedDigit() }
    static let timer = Font.body.weight(.medium).monospacedDigit()
    static let stamp = Font.footnote.monospacedDigit()

    private static func scaled(_ size: CGFloat, _ weight: UIFont.Weight, relativeTo style: UIFont.TextStyle) -> Font {
        Font(UIFontMetrics(forTextStyle: style).scaledFont(for: .systemFont(ofSize: size, weight: weight)))
    }
}

/// Everything sits on a 4 pt grid.
enum Space {
    /// The screen's side margin.
    static let margin: CGFloat = 20
    /// Padding inside a grouped surface.
    static let inset: CGFloat = 16
}

enum Radius {
    static let surface: CGFloat = 26
    static let field: CGFloat = 12
}

struct Hairline: View {
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        Rectangle().fill(Palette.separator).frame(height: 1 / displayScale).accessibilityHidden(true)
    }
}

/// A quiet sentence-case label above a group, with an optional count.
struct SectionLabel: View {
    let text: String
    var count: Int?

    init(_ text: String, count: Int? = nil) {
        self.text = text
        self.count = count
    }

    var body: some View {
        HStack(spacing: 6) {
            Text(text).foregroundStyle(Palette.secondary)
            if let count {
                Text("\(count)").monospacedDigit().foregroundStyle(Palette.tertiary)
            }
        }
        .font(Typo.smallMedium)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(count.map { "\(text), \($0)" } ?? text)
        .accessibilityAddTraits(.isHeader)
    }
}

/// Hereby's tally light: a red dot while recording that breathes once a second, hollow when it is not.
struct TallyDot: View {
    enum Status { case recording, paused, idle }

    let status: Status

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dim = false

    var body: some View {
        Group {
            switch status {
            case .recording:
                Circle().fill(Palette.record)
                    .opacity(dim ? 0.45 : 1)
                    .onAppear {
                        guard !reduceMotion else { return }
                        withAnimation(.easeInOut(duration: 1).repeatForever(autoreverses: true)) { dim = true }
                    }
                    .onDisappear { dim = false }
            case .paused:
                Circle().fill(Palette.tertiary)
            case .idle:
                Circle().strokeBorder(Palette.tertiary, lineWidth: 1.5)
            }
        }
        .frame(width: 8, height: 8)
        .accessibilityHidden(true)
    }
}

/// Sound as a row of rounded bars. The recording screen scrolls it as the room is heard; a recording's player fits
/// the whole of it to the width and tints what has played. A mark stands as an accent bar with a pin above it.
struct Waveform: View {
    /// Loudness from 0 to 1, oldest first.
    let levels: [Double]
    /// Marks, as positions in `levels`.
    var marks: [Int] = []
    /// How much has played, from 0 to 1. Bars before it take `tint`, the rest `rest`. Nil tints every bar.
    var played: Double?
    /// Keeps one bar per level with the newest at the trailing edge, instead of fitting them all to the width.
    var scrolls = false
    var tint: Color = Palette.primary
    var rest: Color = Palette.tertiary.opacity(0.5)

    private static let bar: CGFloat = 3
    private static let pitch: CGFloat = 5
    /// Room above the bars for a mark's pin.
    private static let pin: CGFloat = 8

    var body: some View {
        Canvas { context, size in
            let count = max(1, Int((size.width + Self.pitch - Self.bar) / Self.pitch))
            let room = max(Self.bar, size.height - Self.pin)
            let used = CGFloat(count) * Self.pitch - (Self.pitch - Self.bar)
            let origin = scrolls ? size.width - used : (size.width - used) / 2
            let pinned = Set(marks.compactMap { slot(of: $0, in: count) })
            let playedBars = played.map { Int(round(min(1, max(0, $0)) * Double(count))) }
            for index in 0..<count {
                let level = level(at: index, of: count)
                let height = Self.bar + (room - Self.bar) * min(1, max(0, level ?? 0))
                let x = origin + CGFloat(index) * Self.pitch
                let isPinned = pinned.contains(index)
                let isTinted = level != nil && (playedBars.map { index < $0 } ?? true)
                let color = isPinned ? Palette.accent : isTinted ? tint : rest
                context.fill(Path(roundedRect: CGRect(x: x, y: Self.pin + (room - height) / 2, width: Self.bar, height: height),
                                  cornerRadius: Self.bar / 2), with: .color(color))
                if isPinned {
                    context.fill(Path(ellipseIn: CGRect(x: x + Self.bar / 2 - 2.5, y: 0, width: 5, height: 5)),
                                 with: .color(Palette.accent))
                }
            }
        }
        .accessibilityHidden(true)
    }

    /// The level bar `index` of `count` draws. Nil where nothing has been heard yet.
    private func level(at index: Int, of count: Int) -> Double? {
        if scrolls {
            let position = levels.count - count + index
            return position >= 0 ? levels[position] : nil
        }
        guard !levels.isEmpty else { return nil }
        let from = index * levels.count / count
        let to = max(from + 1, (index + 1) * levels.count / count)
        return levels[from..<min(to, levels.count)].max()
    }

    private func slot(of position: Int, in count: Int) -> Int? {
        guard levels.indices.contains(position) else { return nil }
        let slot = scrolls ? position - (levels.count - count) : position * count / levels.count
        return (0..<count).contains(slot) ? slot : nil
    }

    /// Invented loudness for `--demo` only, shaped like two people talking: phrases, syllables and pauses.
    static func demoLevel(at index: Int) -> Double {
        let t = Double(index)
        let phrase = min(1, max(0, 0.75 * sin(t / 4.3) + 0.45 * sin(t / 10.7 + 1.1) + 0.25))
        let syllable = 0.5 + 0.5 * abs(sin(t * 1.9 + 2.4 * sin(t * 0.37)))
        return 0.04 + 0.96 * phrase * (0.35 + 0.65 * syllable)
    }
}

/// The small arrow on a row that unfolds in place.
struct Chevron: View {
    let open: Bool

    var body: some View {
        Image(systemName: "chevron.down")
            .font(.caption.weight(.semibold))
            .foregroundStyle(Palette.tertiary)
            .rotationEffect(.degrees(open ? 180 : 0))
            .accessibilityHidden(true)
    }
}

/// A 22 pt circle: filled with a check when on, a hollow ring when off. The accent says approved; green says done.
struct CheckCircle: View {
    let on: Bool
    var tint: Color = Palette.accent

    var body: some View {
        ZStack {
            Circle().strokeBorder(Palette.tertiary.opacity(0.7), lineWidth: 1.5).opacity(on ? 0 : 1)
            Circle().fill(tint).scaleEffect(on ? 1 : 0.4).opacity(on ? 1 : 0)
            Image(systemName: "checkmark")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(Palette.onAccent)
                .scaleEffect(on ? 1 : 0.4)
                .opacity(on ? 1 : 0)
        }
        .frame(width: 22, height: 22)
        .accessibilityHidden(true)
    }
}

/// A due date at the end of a task's row.
struct DueBadge: View {
    let due: String

    var body: some View {
        Text(Format.day(stamp: due))
            .font(Typo.smallMedium)
            .monospacedDigit()
            .foregroundStyle(Palette.secondary)
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(Palette.fill, in: Capsule())
    }
}

/// How many things the owner promised the people in a meeting and has not sent yet.
struct OwedPill: View {
    let count: Int

    var body: some View {
        Text("\(count) owed")
            .font(Typo.smallSemibold)
            .monospacedDigit()
            .foregroundStyle(Palette.warn)
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(Palette.warn.opacity(0.16), in: Capsule())
            .accessibilityLabel("You owe \(count)")
    }
}

/// A review the owner already said yes to.
struct ApprovedMark: View {
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "checkmark").font(.caption2.weight(.bold)).foregroundStyle(Palette.ok)
            Text("Approved").font(Typo.smallMedium).foregroundStyle(Palette.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Approved")
    }
}

/// The Mac's brief for a meeting: what to know going in, then what the owner owes. Folded, it is the first two
/// lines, one line each.
struct BriefList: View {
    let brief: [String]
    let owed: [String]
    var folded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array((folded ? Array(brief.prefix(2)) : brief).enumerated()), id: \.offset) { _, line in
                Text(line)
                    .font(Typo.meta)
                    .foregroundStyle(Palette.secondary)
                    .lineLimit(folded ? 1 : nil)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: !folded)
            }
            if !folded, !owed.isEmpty {
                Text("You owe")
                    .font(Typo.smallMedium)
                    .foregroundStyle(Palette.warn)
                    .padding(.top, brief.isEmpty ? 0 : 4)
                    .accessibilityAddTraits(.isHeader)
                ForEach(Array(owed.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(Typo.meta)
                        .foregroundStyle(Palette.primary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// One line until it is asked for: the word, the start of the summary, and an arrow that unfolds the rest.
struct FoldingSummary: View {
    let text: String

    @State private var open = false

    var body: some View {
        Button {
            withAnimation(.snappy(duration: 0.26)) { open.toggle() }
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Text("Summary")
                        .font(Typo.metaMedium)
                        .foregroundStyle(Palette.primary)
                    Text(open ? "" : text)
                        .font(Typo.meta)
                        .foregroundStyle(Palette.tertiary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Chevron(open: open)
                }
                if open {
                    Text(text)
                        .font(Typo.meta)
                        .lineSpacing(3)
                        .foregroundStyle(Palette.secondary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .transition(.opacity)
                }
            }
            .padding(.horizontal, Space.inset)
            .padding(.vertical, 13)
            .frame(minHeight: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressStyle())
        .surface()
        .clipShape(RoundedRectangle(cornerRadius: Radius.surface, style: .continuous))
        .accessibilityLabel("Summary")
        .accessibilityValue(text)
        .accessibilityHint(open ? "Folds the summary" : "Unfolds the summary")
    }
}

/// One answer, from the Mac or from this iPhone when the Mac can't be reached: what was asked, the answer as it
/// arrives, and a way to put it away. It has no surface of its own, so a list row or a card can hold it.
struct AnswerCard: View {
    enum Phase: Equatable {
        case asking
        case streaming(String)
        case answered(String)
        case failed(String)
    }

    /// What was asked: the chip's name, or the question as typed.
    let label: String
    let phase: Phase
    var onDevice = false
    /// Where the card shares a screen with something else, an answer taller than this scrolls inside it.
    var maxTextHeight: CGFloat?
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(label)
                    .font(Typo.smallSemibold)
                    .foregroundStyle(Palette.secondary)
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                if onDevice {
                    Text("On iPhone")
                        .font(Typo.small)
                        .foregroundStyle(Palette.tertiary)
                        .padding(.horizontal, 8)
                        .frame(height: 22)
                        .background(Palette.fill, in: Capsule())
                        .fixedSize()
                        .accessibilityLabel("Answered on this iPhone")
                }
                Spacer(minLength: 0)
                Button(action: dismiss) {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(Palette.tertiary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressStyle())
                .padding(.vertical, -11)
                .padding(.trailing, -14)
                .accessibilityLabel("Dismiss")
            }
            switch phase {
            case .asking:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.mini)
                    Text("Thinking").font(Typo.meta).foregroundStyle(Palette.tertiary)
                }
                .frame(minHeight: 22)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Thinking")
            case .streaming(let text):
                answer(text, color: Palette.secondary)
            case .answered(let text):
                answer(text.isEmpty ? "No answer this time. Ask again in a moment." : text,
                       color: text.isEmpty ? Palette.secondary : Palette.primary)
            case .failed(let why):
                Text(why)
                    .font(Typo.meta)
                    .foregroundStyle(Palette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityAction(.escape, dismiss)
    }

    @ViewBuilder
    private func answer(_ text: String, color: Color) -> some View {
        let words = Text(text)
            .font(Typo.body)
            .lineSpacing(3)
            .foregroundStyle(color)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        if let maxTextHeight, text.count > 280 {
            ScrollView { words }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: maxTextHeight)
        } else {
            words
        }
    }
}

extension View {
    /// The one grouped surface every list and card shares: a quiet step up from the page, no border.
    func surface(radius: CGFloat = Radius.surface) -> some View {
        background(Palette.surface, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
    }

    /// The tray grounded at the bottom of a screen that holds its capture controls: the shared surface, rounded at
    /// the top and run down past the home indicator.
    func tray() -> some View {
        frame(maxWidth: .infinity)
            .background {
                UnevenRoundedRectangle(topLeadingRadius: Radius.surface, topTrailingRadius: Radius.surface, style: .continuous)
                    .fill(Palette.surface)
                    .ignoresSafeArea(.container, edges: .bottom)
            }
    }

    /// Fades scrolling content into the page before it reaches the status bar and the back button, so text never
    /// runs behind either.
    func topFade() -> some View {
        overlay(alignment: .top) {
            GeometryReader { proxy in
                LinearGradient(stops: [.init(color: Palette.paper, location: 0), .init(color: Palette.paper, location: 0.7),
                                       .init(color: Palette.paper.opacity(0), location: 1)],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: proxy.safeAreaInsets.top + 8)
                    .ignoresSafeArea(edges: .top)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    /// A `SectionLabel` as a system list's section header, in sentence case and on the label column.
    func sectionHeader() -> some View {
        textCase(nil)
            .listRowInsets(EdgeInsets(top: 0, leading: 4, bottom: 8, trailing: 4))
    }

    /// A row of a grouped list: the shared surface, a quiet divider, and even padding on the 4 pt grid.
    func groupedRow() -> some View {
        listRowBackground(Palette.surface)
            .listRowSeparatorTint(Palette.separator)
            .listRowInsets(EdgeInsets(top: 14, leading: Space.inset, bottom: 14, trailing: Space.inset))
    }

    func fillField() -> some View {
        background(Palette.fill, in: RoundedRectangle(cornerRadius: Radius.field, style: .continuous))
    }
}

/// A press dims and settles the control a little, the way a physical key gives.
struct PressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.6 : 1)
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// The one filled action on a screen.
struct FilledButtonStyle: ButtonStyle {
    var fill: Color = Palette.accent
    var text: Color = Palette.onAccent

    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Typo.bodySemibold)
            .foregroundStyle(text)
            .frame(maxWidth: .infinity, minHeight: 52)
            .background(fill, in: Capsule())
            .opacity(isEnabled ? (configuration.isPressed ? 0.8 : 1) : 0.4)
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

enum Format {
    /// `12:04`, or `1:02:04` past the hour.
    static func clock(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        let (h, m, s) = (total / 3600, total % 3600 / 60, total % 60)
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    static func length(_ seconds: TimeInterval) -> String {
        if seconds < 60 { return "\(max(1, Int(round(seconds)))) sec" }
        let minutes = Int(round(seconds / 60))
        return minutes < 60 ? "\(minutes) min" : "\(minutes / 60) h \(minutes % 60) min"
    }

    static func spokenLength(_ seconds: TimeInterval) -> String {
        Duration.seconds(round(seconds)).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide))
    }

    /// `Today`, `Yesterday`, a weekday inside a week, else `Dec 2`.
    static func day(_ date: Date, now: Date = .now) -> String {
        let calendar = Calendar.current
        if calendar.isDate(date, inSameDayAs: now) { return "Today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
            return "Yesterday"
        }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now), calendar.isDate(date, inSameDayAs: tomorrow) {
            return "Tomorrow"
        }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? 7
        if (0..<7).contains(days) { return date.formatted(.dateTime.weekday(.wide)) }
        let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
        return date.formatted(sameYear ? .dateTime.month(.abbreviated).day() : .dateTime.month(.abbreviated).day().year())
    }

    static func time(_ date: Date) -> String { date.formatted(date: .omitted, time: .shortened) }

    /// A review's `YYYY-MM-DD` as `Dec 3`. Text that is not a date is shown as it came.
    static func day(stamp: String) -> String {
        DayStamp.date(stamp).map { day($0) } ?? stamp
    }

    static func people(_ names: [String]) -> String? {
        switch names.count {
        case 0: nil
        case 1...3: names.joined(separator: ", ")
        default: "\(names.prefix(2).joined(separator: ", ")) and \(names.count - 2) more"
        }
    }

    /// First names only, for a line with little room: `Dana, Sam`, or `Dana, Sam +2`.
    static func firstNames(_ names: [String]) -> String? {
        let short = names.compactMap { $0.split(whereSeparator: { $0 == " " || $0 == "@" }).first.map(String.init) }
        switch short.count {
        case 0: return nil
        case 1...3: return short.joined(separator: ", ")
        default: return "\(short.prefix(2).joined(separator: ", ")) +\(short.count - 2)"
        }
    }

    /// When a meeting starts, as Up next says it: `Now`, `in 12 min` inside the hour, `2:30 PM` later today, else
    /// `Tomorrow 9:00 AM`.
    static func startsIn(_ start: Date, now: Date = .now) -> String {
        let seconds = start.timeIntervalSince(now)
        if seconds <= 0 { return "Now" }
        if seconds < 3600 { return "in \(max(1, Int(ceil(seconds / 60)))) min" }
        return Calendar.current.isDate(start, inSameDayAs: now) ? time(start) : "\(day(start, now: now)) \(time(start))"
    }

    static func tasks(_ count: Int) -> String { count == 1 ? "1 task" : "\(count) tasks" }
}
