import EventKit
import HerebyCore
import SwiftUI
import UIKit
import UserNotifications

/// Pairing while this iPhone is unpaired; the connection, alerts and plan once it is. Paired, the sheet is only as
/// tall as what it holds.
struct SettingsSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    /// What the paired pane measures itself to be, so the sheet can hug it.
    @State private var pairedHeight: CGFloat = 388

    var body: some View {
        Group {
            if store.pairing == nil {
                VStack(spacing: 0) {
                    bar(title: nil)
                    PairingPane()
                }
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        bar(title: "Settings")
                        PairedPane()
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { pairedHeight = $0 }
                }
                .scrollBounceBehavior(.basedOnSize)
            }
        }
        .presentationDetents(store.pairing == nil ? [.large] : [.height(pairedHeight), .large])
        .presentationBackground(Palette.paper)
        .task {
            await store.refreshNotifications()
            store.refreshCalendar()
        }
        .confirmationDialog(
            store.pairing == nil ? "Pair with your Mac?" : "Replace your Mac pairing?",
            isPresented: Binding(
                get: { store.pendingReplaceLink != nil },
                set: { if !$0 { store.cancelReplacePairing() } }
            ),
            titleVisibility: .visible
        ) {
            if store.pairing == nil {
                Button("Pair this iPhone") { Task { await store.confirmReplacePairing() } }
            } else {
                Button("Replace pairing", role: .destructive) { Task { await store.confirmReplacePairing() } }
            }
            Button("Cancel", role: .cancel) { store.cancelReplacePairing() }
        } message: {
            let host = store.pendingReplaceLink?.relayURL.host() ?? store.pendingReplaceLink?.relayURL.absoluteString
            if store.pairing == nil {
                if let host {
                    Text("Connecting to \(host) will upload any queued notes and transcripts using the key in this link.")
                } else {
                    Text("Connecting will upload any queued notes and transcripts using the key in this link.")
                }
            } else if let host {
                Text("This iPhone is already paired. Connecting to \(host) will send queued notes and transcripts to the new pairing instead.")
            } else {
                Text("This iPhone is already paired. Replacing it will send queued notes and transcripts to the new pairing instead.")
            }
        }
    }

    private func bar(title: String?) -> some View {
        HStack {
            if let title {
                Text(title)
                    .font(Typo.heading)
                    .foregroundStyle(Palette.primary)
                    .accessibilityAddTraits(.isHeader)
            }
            Spacer()
            Button("Done") { dismiss() }
                .font(Typo.bodySemibold)
                .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                .contentShape(Rectangle())
        }
        .padding(.horizontal, Space.margin + 4)
        .padding(.top, 16)
        .padding(.bottom, 4)
    }
}

private struct PairingPane: View {
    @Environment(AppStore.self) private var store

    @State private var camera: QRScannerView.Availability?
    @State private var link = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Pair with your Mac")
                        .font(Typo.title)
                        .foregroundStyle(Palette.primary)
                        .accessibilityAddTraits(.isHeader)
                    Text("Scan the code Hereby shows on your Mac. Everything this iPhone sends is end-to-end encrypted.")
                        .font(Typo.meta)
                        .lineSpacing(3)
                        .foregroundStyle(Palette.secondary)
                }
                .padding(.horizontal, 4)

                scanner.padding(.top, 24)

                SectionLabel(camera == .ready ? "Or paste the pairing link" : "Pairing link")
                    .padding(.top, 28).padding(.leading, 4).padding(.bottom, 8)
                TextField("hereby://pair?…", text: $link, axis: .vertical)
                    .lineLimit(1...3)
                    .font(Typo.body)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .padding(Space.inset)
                    .surface()
                    .accessibilityLabel("Pairing link")
                if let problem = store.pairingProblem {
                    Text(problem)
                        .font(Typo.small)
                        .foregroundStyle(Palette.bad)
                        .padding(.top, 8)
                        .padding(.horizontal, 4)
                }
                Button {
                    Task { await store.pair(with: link) }
                } label: {
                    if store.isPairing { ProgressView().tint(Palette.onAccent) } else { Text("Connect") }
                }
                .buttonStyle(FilledButtonStyle())
                .disabled(link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || store.isPairing)
                .padding(.top, 16)

                Text("You can record before you pair.")
                    .font(Typo.small)
                    .foregroundStyle(Palette.tertiary)
                    .padding(.top, 16)
                    .padding(.horizontal, 4)
            }
            .padding(.horizontal, Space.margin)
            .padding(.bottom, 32)
        }
        .scrollDismissesKeyboard(.interactively)
        .task { camera = await QRScannerView.availability() }
        .sensoryFeedback(.error, trigger: store.pairingProblem) { _, problem in problem != nil }
    }

    @ViewBuilder
    private var scanner: some View {
        let shape = RoundedRectangle(cornerRadius: Radius.surface, style: .continuous)
        switch camera {
        case .ready:
            QRScannerView { code in Task { await store.pair(with: code) } }
                .frame(height: 260)
                .clipShape(shape)
                .overlay(alignment: .bottom) {
                    Text(store.isPairing ? "Pairing" : "Point the camera at the code")
                        .font(Typo.smallMedium)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .frame(height: 28)
                        .background(.black.opacity(0.5), in: Capsule())
                        .padding(12)
                }
                .accessibilityLabel("Camera, scanning for a pairing code")
        case .noCamera, .refused:
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "qrcode.viewfinder").font(.title3).foregroundStyle(Palette.tertiary).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 8) {
                    Text(camera == .refused ? "The camera is off for Hereby. Paste the link below."
                                            : "No camera here. Paste the link below.")
                        .font(Typo.meta)
                        .foregroundStyle(Palette.secondary)
                    if camera == .refused {
                        Button("Open Settings") { UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!) }
                            .font(Typo.metaMedium)
                            .frame(minHeight: 32)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Space.inset)
            .surface()
        case nil:
            shape.fill(Palette.fill).frame(height: 260)
        }
    }
}

private struct PairedPane: View {
    @Environment(AppStore.self) private var store
    @Environment(\.openURL) private var openURL

    @State private var confirmingUnpair = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionLabel("Hereby Relay").padding(.leading, 4).padding(.bottom, 8)
            HStack(spacing: 12) {
                Circle().fill(relayIsWarning ? Palette.warn : Palette.ok).frame(width: 8, height: 8).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(relayTitle).font(Typo.body).foregroundStyle(Palette.primary)
                    if let detail = relayDetail {
                        Text(detail)
                            .font(Typo.small)
                            .foregroundStyle(relayIsWarning ? Palette.warn : Palette.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .accessibilityElement(children: .combine)
                Spacer(minLength: 0)
                if store.status == .syncing {
                    ProgressView().controlSize(.small).frame(minWidth: 44, minHeight: 44)
                } else {
                    Button("Sync now") { Task { await store.syncNow() } }
                        .font(Typo.metaMedium)
                        .frame(minHeight: 44)
                }
            }
            .row()
            .surface()
            VStack(alignment: .leading, spacing: 4) {
                if let problem = store.pairingProblem {
                    Text(problem).foregroundStyle(Palette.bad).fixedSize(horizontal: false, vertical: true)
                }
                Label("End-to-end encrypted", systemImage: "lock.fill")
                    .labelStyle(.titleAndIcon)
                    .foregroundStyle(Palette.tertiary)
            }
            .font(Typo.small)
            .padding(.top, 8)
            .padding(.horizontal, 4)

            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Text("Review alerts").foregroundStyle(Palette.primary)
                    Spacer(minLength: 0)
                    switch store.notifications {
                    case .authorized, .provisional, .ephemeral:
                        Text("On").foregroundStyle(Palette.secondary)
                    case .denied:
                        Button("Open Settings") { UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!) }
                            .font(Typo.metaMedium)
                            .frame(minHeight: 44)
                    default:
                        Button("Turn on") { Task { await store.enableNotifications() } }
                            .font(Typo.metaMedium)
                            .frame(minHeight: 44)
                    }
                }
                .row()
                Hairline().padding(.leading, Space.inset)
                HStack(spacing: 12) {
                    Text("Calendar").foregroundStyle(Palette.primary)
                    Spacer(minLength: 0)
                    switch store.calendarAccess {
                    case .fullAccess:
                        Text("On").foregroundStyle(Palette.secondary)
                    case .denied, .restricted:
                        Button("Open Settings") { UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!) }
                            .font(Typo.metaMedium)
                            .frame(minHeight: 44)
                    default:
                        Button("Allow") { Task { await store.requestCalendarAccess() } }
                            .font(Typo.metaMedium)
                            .frame(minHeight: 44)
                    }
                }
                .row()
                Hairline().padding(.leading, Space.inset)
                Button { openURL(URL(string: "https://hereby.sh/app")!) } label: {
                    HStack(spacing: 8) {
                        Text("Plan & billing").foregroundStyle(Palette.primary)
                        Spacer(minLength: 0)
                        Text("hereby.sh").font(Typo.meta).foregroundStyle(Palette.tertiary)
                        Image(systemName: "arrow.up.right").font(.footnote.weight(.semibold)).foregroundStyle(Palette.tertiary)
                    }
                    .row()
                    .contentShape(Rectangle())
                }
                .buttonStyle(PressStyle())
                .accessibilityLabel("Plan and billing, on hereby.sh")
            }
            .surface()
            .padding(.top, 20)

            Button(role: .destructive) { confirmingUnpair = true } label: {
                Text("Unpair this iPhone")
                    .foregroundStyle(Palette.bad)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .row()
                    .contentShape(Rectangle())
            }
            .buttonStyle(PressStyle())
            .surface()
            .padding(.top, 20)
        }
        .font(Typo.body)
        .padding(.horizontal, Space.margin)
        .padding(.top, 12)
        .padding(.bottom, 12)
        .confirmationDialog("Unpair this iPhone?", isPresented: $confirmingUnpair, titleVisibility: .visible) {
            Button("Unpair", role: .destructive) { Task { await store.unpair() } }
        } message: {
            Text("Recordings stay here. Reviews and task alerts stop until you pair again.")
        }
    }

    private var relayIsWarning: Bool {
        switch store.status {
        case .offline, .refused: true
        case .paired, .syncing, .notPaired: false
        }
    }

    private var relayTitle: String {
        switch store.status {
        case .offline: "Offline"
        case .refused: "Needs attention"
        case .syncing, .paired, .notPaired: "Paired with your Mac"
        }
    }

    private var relayDetail: String? {
        switch store.status {
        case .syncing: "Syncing"
        case .offline: "Sends when you're back online"
        case .refused(let why): why
        case .paired, .notPaired:
            store.lastSync.map {
                Calendar.current.isDateInToday($0) ? "Synced \(Format.time($0))"
                                                   : "Synced \(Format.day($0).lowercased()), \(Format.time($0))"
            }
        }
    }
}

private extension View {
    /// One row of a settings group: even padding and a full-size target.
    func row() -> some View {
        padding(.horizontal, Space.inset)
            .padding(.vertical, 4)
            .frame(minHeight: 52)
    }
}
