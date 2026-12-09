import AppKit
import SwiftUI

enum Palette {
    static let record = dynamic(light: 0xE5484D, dark: 0xF2555A)
    /// Record red as ink on the overlay's dark glass, where the fill red is too dim to read.
    static let recordInk = dynamic(light: 0xFF8F8C, dark: 0xFF8F8C)
    static let ok = dynamic(light: 0x2B9A57, dark: 0x3FBF72)
    static let warn = dynamic(light: 0xC47A06, dark: 0xE8A23A)
    static let accent = Color.accentColor
    static let line = Color.primary.opacity(0.13)
    static let surface = Color.primary.opacity(0.045)
    static let surfaceHover = Color.primary.opacity(0.08)
    static let primaryFill = dynamic(light: 0x1D1D1F, dark: 0xECECF1)
    static let primaryText = dynamic(light: 0xFFFFFF, dark: 0x161618)
    static let field = dynamic(light: 0xFFFFFF, dark: 0x161618)

    private static func dynamic(light: UInt32, dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        })
    }
}

enum Fonts {
    static let body = Font.system(size: 13)
    static let sub = Font.system(size: 12)
    static let tag = Font.system(size: 11)
    static let label = Font.system(size: 11, weight: .medium)
    static let title = Font.system(size: 15, weight: .semibold)
    static let titleSmall = Font.system(size: 13, weight: .semibold)
    static let timer = Font.system(size: 13, weight: .medium).monospacedDigit()
    static let stamp = Font.system(size: 11).monospacedDigit()
}

/// One radius per level: controls sit inside cards, cards inside the panel.
enum Radius {
    static let key: CGFloat = 4
    static let control: CGFloat = 7
    static let field: CGFloat = 8
    static let card: CGFloat = 10
}

/// Hereby's status as a studio tally light, the same mark in the panel, its footer, and the overlay: a red lamp while
/// recording, an open red ring once a call is detected, an open grey ring when ready.
struct TallyLight: View {
    enum Status { case recording, paused, armed, ready, attention }

    let status: Status

    var body: some View {
        ZStack {
            switch status {
            case .recording:
                Circle().fill(Palette.record.opacity(0.24)).frame(width: 14, height: 14)
                Circle().fill(Palette.record).frame(width: 8, height: 8)
            case .paused:
                Image(systemName: "pause.fill").font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary)
            case .armed:
                Circle().strokeBorder(Palette.record, lineWidth: 1.5).frame(width: 8, height: 8)
            case .ready:
                Circle().strokeBorder(Color.primary.opacity(0.32), lineWidth: 1.5).frame(width: 8, height: 8)
            case .attention:
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 9)).foregroundStyle(Palette.warn)
            }
        }
        .frame(width: 10, height: 10)
        .accessibilityHidden(true)
    }
}

/// The panel's one divider: a single pixel on a Retina screen.
struct Hairline: View {
    var body: some View {
        Rectangle().fill(Palette.line).frame(height: 0.5).accessibilityHidden(true)
    }
}

extension View {
    /// A quiet block inside the panel: Hermes, an answer, a confirmation. Only a tinted one carries an edge.
    func card(tint: Color? = nil) -> some View {
        let shape = RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
        return background(tint?.opacity(0.09) ?? Palette.surface, in: shape)
            .overlay(shape.strokeBorder(tint?.opacity(0.24) ?? Color.clear, lineWidth: 0.5))
    }

    /// A text field's well: a hairline that darkens while the field has the keyboard.
    func fieldWell(focused: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: Radius.field, style: .continuous)
        return background(Palette.field.opacity(focused ? 1 : 0.6), in: shape)
            .overlay(shape.strokeBorder(Color.primary.opacity(focused ? 0.3 : 0.13), lineWidth: focused ? 1 : 0.5))
    }
}

struct PanelLayout<Header: View, Content: View, Footer: View>: View {
    @ViewBuilder var header: Header
    @ViewBuilder var content: Content
    @ViewBuilder var footer: Footer

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, 16)
                .padding(.top, 16)
                .padding(.bottom, 14)
            Hairline().padding(.horizontal, 16)
            VStack(alignment: .leading, spacing: 0) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 16)
            if Footer.self != EmptyView.self {
                Hairline()
                footer
                    .padding(.leading, 16)
                    .padding(.trailing, 10)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

struct SectionLabel: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(Fonts.label)
            .foregroundStyle(.secondary)
            .padding(.bottom, 8)
            .accessibilityAddTraits(.isHeader)
    }
}

struct Pill: View {
    enum Tone { case neutral, record, accent, ok, warn }

    let text: String
    var symbol: String?
    var tone: Tone = .neutral
    var spinning = false

    var body: some View {
        HStack(spacing: 6) {
            if spinning {
                ProgressView().controlSize(.mini)
            } else if let symbol {
                Image(systemName: symbol).font(.system(size: 10, weight: .semibold))
            }
            Text(text)
        }
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(color)
        .fixedSize()
    }

    private var tint: Color {
        switch tone {
        case .neutral: .primary
        case .record: Palette.record
        case .accent: Palette.accent
        case .ok: Palette.ok
        case .warn: Palette.warn
        }
    }

    /// Status reads as text: only recording and warnings carry color.
    private var color: Color { tone == .record || tone == .warn ? tint : .primary }
}

struct HealthLine: View {
    let micOK: Bool
    let audioOK: Bool

    var body: some View {
        HStack(spacing: 10) {
            Text("Mic \(state(micOK))")
            Text("Call audio \(state(audioOK))")
        }
        .font(Fonts.sub)
        .foregroundStyle(.secondary)
        .fixedSize()
        .accessibilityElement(children: .combine)
    }

    private func state(_ on: Bool) -> Text {
        Text(on ? "on" : "off").fontWeight(.medium).foregroundStyle(on ? Color.secondary : Palette.record)
    }
}

struct PanelButtonStyle: ButtonStyle {
    enum Kind { case primary, secondary }

    var kind: Kind = .secondary
    var small = false
    var flashed = false

    func makeBody(configuration: Configuration) -> some View {
        PanelButtonBody(configuration: configuration, style: self)
    }
}

private struct PanelButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let style: PanelButtonStyle
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    private var filled: Bool { style.kind == .primary || style.flashed }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
        configuration.label
            .font(.system(size: style.small ? 12 : 13, weight: .medium))
            .lineLimit(1)
            .foregroundStyle(foreground)
            .padding(.horizontal, style.small ? 10 : 12)
            .frame(height: style.small ? 26 : 30)
            .background(background, in: shape)
            .overlay(shape.strokeBorder(filled ? Color.clear : Color.primary.opacity(0.16), lineWidth: 0.5))
            .contentShape(shape)
            .opacity(opacity)
            .onHover { hovering = $0 }
            .fixedSize()
    }

    private var opacity: Double {
        guard isEnabled else { return 0.4 }
        if configuration.isPressed { return 0.78 }
        if hovering && filled { return 0.9 }
        return 1
    }

    private var foreground: Color {
        if style.flashed { return .white }
        return style.kind == .primary ? Palette.primaryText : .primary
    }

    private var background: Color {
        if style.flashed { return Palette.ok }
        if style.kind == .primary { return Palette.primaryFill }
        return hovering ? Palette.surfaceHover : Color.clear
    }
}

/// A text action with no box until the pointer is over it: Forget, All recent, Record in person.
struct QuietButtonStyle: ButtonStyle {
    var selected = false

    func makeBody(configuration: Configuration) -> some View { Face(configuration: configuration, selected: selected) }

    private struct Face: View {
        let configuration: ButtonStyleConfiguration
        let selected: Bool
        @Environment(\.isEnabled) private var isEnabled
        @State private var hovering = false

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
            let lit = hovering || selected
            configuration.label
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)
                .foregroundStyle(lit ? Color.primary : Color.secondary)
                .padding(.horizontal, 8)
                .frame(height: 26)
                .background(configuration.isPressed ? Palette.surfaceHover : (lit ? Palette.surface : Color.clear), in: shape)
                .contentShape(shape)
                .opacity(isEnabled ? 1 : 0.4)
                .onHover { hovering = $0 }
                .fixedSize()
        }
    }
}

/// A bare glyph in a header, like a toolbar item: no box until the pointer is over it.
struct ToolbarIconStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Face(configuration: configuration) }

    private struct Face: View {
        let configuration: ButtonStyleConfiguration
        @Environment(\.isEnabled) private var isEnabled
        @State private var hovering = false

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
            configuration.label
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(hovering ? Color.primary : Color.secondary)
                .frame(width: 26, height: 26)
                .background(configuration.isPressed ? Palette.surfaceHover : (hovering ? Palette.surface : Color.clear), in: shape)
                .contentShape(shape)
                .opacity(isEnabled ? 1 : 0.4)
                .onHover { hovering = $0 }
        }
    }
}

struct QuickChipButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { QuickChipBody(configuration: configuration) }

    private struct QuickChipBody: View {
        let configuration: ButtonStyleConfiguration
        @Environment(\.isEnabled) private var isEnabled
        @State private var hovering = false

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
            configuration.label
                .font(.system(size: 12))
                .lineLimit(1)
                .foregroundStyle(hovering ? Color.primary : Color.primary.opacity(0.8))
                .padding(.horizontal, 10)
                .frame(height: 24)
                .background(hovering ? Palette.surfaceHover : Color.clear, in: shape)
                .overlay(shape.strokeBorder(Color.primary.opacity(0.16), lineWidth: 0.5))
                .contentShape(shape)
                .opacity(isEnabled ? (configuration.isPressed ? 0.7 : 1) : 0.4)
                .onHover { hovering = $0 }
                .fixedSize()
        }
    }
}

struct LinkButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { LinkButtonBody(configuration: configuration) }
}

private struct LinkButtonBody: View {
    let configuration: ButtonStyleConfiguration
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    var body: some View {
        configuration.label
            .font(Fonts.sub)
            .underline(true, color: Color.primary.opacity(hovering ? 0.45 : 0.2))
            .foregroundStyle(hovering ? Color.primary : Color.secondary)
            .opacity(isEnabled ? (configuration.isPressed ? 0.6 : 1) : 0.4)
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .fixedSize()
    }
}

/// A shortcut as faint bare glyphs beside its action, in whatever ink its surroundings use.
struct ShortcutHint: View {
    let keys: String

    var body: some View {
        Text(keys)
            .font(.system(size: 11))
            .foregroundStyle(.foreground.opacity(0.5))
            .fixedSize()
            .accessibilityHidden(true)
    }
}

/// Opens and closes the quick questions above an ask field.
struct QuickToggle: View {
    let store: PanelStore

    var body: some View {
        Button { withAnimation(.snappy(duration: 0.2)) { store.quickOpen.toggle() } } label: {
            HStack(spacing: 4) {
                Text("Quick").font(.system(size: 11, weight: .medium))
                Image(systemName: "chevron.up")
                    .font(.system(size: 8, weight: .bold))
                    .rotationEffect(.degrees(store.quickOpen ? 180 : 0))
            }
            .padding(.horizontal, 6)
            .frame(height: 22)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.foreground.opacity(store.quickOpen ? 0.9 : 0.5))
        .help(store.quickOpen ? "Hide quick questions" : "Quick questions")
        .accessibilityLabel("Quick questions")
        .accessibilityValue(store.quickOpen ? "Shown" : "Hidden")
    }
}

struct AskBar<Leading: View, Accessory: View>: View {
    let placeholder: String
    @Binding var text: String
    let waiting: Bool
    let submit: () -> Void
    @ViewBuilder var leading: Leading
    /// Sits inside the field, before the send button.
    @ViewBuilder var accessory: Accessory
    @FocusState private var focused: Bool

    private var canSubmit: Bool {
        !waiting && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        HStack(spacing: 8) {
            leading
            HStack(spacing: 6) {
                TextField("", text: $text)
                    .textFieldStyle(.plain)
                    .font(Fonts.body)
                    .focused($focused)
                    .onSubmit { if canSubmit { submit() } }
                    .background(alignment: .leading) {
                        if text.isEmpty {
                            Text(placeholder).font(Fonts.body).foregroundStyle(.tertiary).allowsHitTesting(false)
                        }
                    }
                    .accessibilityLabel(placeholder)
                accessory
                // The send button shows once there is something to send; Return sends too.
                if canSubmit {
                    Button(action: submit) {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(Palette.primaryText)
                            .frame(width: 20, height: 20)
                            .background(Palette.primaryFill, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Ask")
                } else if waiting {
                    ProgressView().controlSize(.mini).frame(width: 20, height: 20)
                        .accessibilityLabel("Waiting for the last answer")
                }
            }
            .padding(.leading, 10)
            .padding(.trailing, 5)
            .frame(height: 30)
            .fieldWell(focused: focused)
        }
    }
}

struct AskBubble: View {
    let entry: AskEntry
    let retry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(entry.question)
                .font(Fonts.sub)
                .foregroundStyle(.secondary)
                .accessibilityLabel("You asked: \(entry.question)")
            switch entry.status {
            case .waiting:
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("Thinking…").foregroundStyle(.secondary)
                }
            case .streaming(let partial):
                Text(partial + " ▍").textSelection(.enabled)
            case .answered(let answer):
                Text(answer).textSelection(.enabled)
            case .failed:
                HStack(spacing: 8) {
                    Text("Couldn't get an answer.").foregroundStyle(Palette.record)
                    Button("Try again", action: retry).buttonStyle(LinkButtonStyle())
                }
            }
        }
        .font(Fonts.body)
        .lineSpacing(2)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .card()
        .accessibilityElement(children: .combine)
    }
}
