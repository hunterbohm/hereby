import SwiftUI
import LMLCore

struct AccessView: View {
    let content: AccessContent
    let store: PanelStore

    var body: some View {
        let copy = PanelCopy.access(content, now: store.now, in: store.timeZone, locale: store.locale)
        PanelLayout {
            // What is wrong first, then one quiet line for which source is off.
            VStack(alignment: .leading, spacing: 4) {
                Text(copy.title).font(Fonts.title).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    Pill(text: "Needs access", symbol: "exclamationmark.triangle.fill", tone: .warn)
                    Text("·").font(Fonts.sub).foregroundStyle(.secondary).accessibilityHidden(true)
                    HealthLine(micOK: content.micOK, audioOK: content.audioOK)
                }
            }
            .accessibilityElement(children: .combine)
        } content: {
            VStack(alignment: .leading, spacing: 0) {
                ProblemBanner(store: store, includeCapture: false).padding(.bottom, store.health.miniReachable ? 0 : 12)
                Text(copy.detail)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let next = copy.next {
                    Text(next)
                        .font(Fonts.sub)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 8)
                }
            }
            .accessibilityElement(children: .combine)
        } footer: {
            HStack(spacing: 2) {
                if !store.snapshot.access.ready {
                    Button("Set up access") { store.showSetup() }
                        .buttonStyle(PanelButtonStyle(kind: .primary))
                        .keyboardShortcut(.defaultAction)
                } else if let url = copy.settingsURL {
                    Button("Open System Settings") { store.open(url) }
                        .buttonStyle(PanelButtonStyle(kind: .primary))
                        .keyboardShortcut(.defaultAction)
                }
                Spacer(minLength: 0)
                Button("All recent") { store.navigate(.list) }
                    .buttonStyle(QuietButtonStyle())
                    .accessibilityLabel("All recent meetings")
            }
        }
    }
}
