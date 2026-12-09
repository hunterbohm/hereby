import Foundation
import Observation
import Synchronization
import SwiftUI
import LMLCore

public enum PanelAction: Equatable, Sendable {
    case pause, resume, stop, startInPerson
    case notAMeeting(sid: String)
    case forget(sid: String)
    /// A change to Hermes for one calendar event. `PanelStore.setHermes` shows it at once and undoes it on failure.
    case hermes(key: String, change: HermesChange)

    public var needsConfirmation: Bool {
        switch self {
        case .notAMeeting, .forget: true
        case .pause, .resume, .stop, .startInPerson, .hermes: false
        }
    }
}

/// The quiet update row on the Home screen. Nil shows nothing.
public enum UpdateNotice: Equatable, Sendable {
    case available(ReleaseVersion)
    case refused(ReleaseVersion, UpdateRefusal)
    case updating(ReleaseVersion)
    case failed(ReleaseVersion, log: String)

    public var version: ReleaseVersion {
        switch self {
        case .available(let version), .refused(let version, _), .updating(let version), .failed(let version, _): version
        }
    }
}

/// Where the panel reads the connected mics and saves `mic_order` (STATES.md, Mic for calls).
public struct MicSettings: Sendable {
    public var connected: @Sendable () -> [Mic]
    public var settings: @Sendable () -> URL
    public init(connected: @escaping @Sendable () -> [Mic], settings: @escaping @Sendable () -> URL) {
        self.connected = connected; self.settings = settings
    }
}

/// Why the panel can't show or change the mic order.
public enum MicProblem: Equatable, Sendable {
    /// The settings file doesn't parse. hereby-mic keeps the last order it read, which the panel can't know.
    case unreadable(URL)
    /// The file is fine, but the new order could not be written.
    case unsaved
}

public enum ActionPhase: Equatable, Sendable {
    case idle
    case confirming(PanelAction)
    case running(PanelAction)
    case failed(PanelAction)
}

@MainActor @Observable
public final class PanelStore {
    public private(set) var snapshot: RecorderSnapshot
    public private(set) var now: Date
    public private(set) var action: ActionPhase = .idle
    public private(set) var memory: SessionMemory?
    public private(set) var anyAsk: AskEntry?
    public var askDraft = ""
    public var anyDraft = ""
    public private(set) var focus: PanelFocus = .auto
    public private(set) var forgotten: Set<String> = []
    public private(set) var flash: FlashState?
    public var shortcutAvailable = true
    /// The overlay's shortcuts as the Mac prints them, nil when off or taken by another app.
    public var overlayToggleHint: String? = "⌥\\"
    public var overlaySayHint: String? = "⌥↩"
    public var overlayStyle: OverlayStyle = .strip
    /// The user hid the overlay for this session; a new session shows it again.
    public private(set) var overlayHidden = false
    /// The top pill is opened into its full card.
    public var pillOpen = false
    /// The quick questions are open above the ask field, in the panel and the overlay. A new call closes them.
    public var quickOpen = false
    /// Home's lists the user opened or closed by hand. Nil until then: the way the list was opened decides.
    public var homeOpened: Set<HomeGroup>?
    /// The row keyboard or hover currently points to on Home, keyed by identity so closing a group or popover can
    /// never shift selection onto another row.
    public var homeSelection: HomeSelection?
    public var timeZone: TimeZone = .autoupdatingCurrent
    public var locale: Locale = .autoupdatingCurrent
    /// What the user just asked of Hermes, per event key, until a newer feed from the mini says the same.
    public private(set) var hermesOverrides: [String: HermesOverride] = [:]
    /// Event keys with a Hermes command on its way to the mini; their controls wait.
    public private(set) var hermesPending: Set<String> = []
    /// A newer release of the app and where updating to it stands.
    public private(set) var update: UpdateNotice?
    /// The setup window is up: it opens itself when a permission a call needs is missing (see Setup in STATES.md).
    public private(set) var setupShown = false
    /// Permissions whose macOS prompt is up, from Allow until the prompt is answered.
    public private(set) var asking: Set<Permission> = []
    public private(set) var restarting = false
    private var micList: MicList = .disabled

    @ObservationIgnored private var graceStart: Date
    @ObservationIgnored public let hasMini: Bool
    @ObservationIgnored private let actions: any RecorderActions
    @ObservationIgnored private let clock: @MainActor () -> Date
    @ObservationIgnored private let openURL: @MainActor (URL) -> Void
    @ObservationIgnored private let actionTimeout: Duration
    @ObservationIgnored private var actionToken: UUID?
    @ObservationIgnored private let updates: (any UpdateActions)?
    @ObservationIgnored private let updatePoll: Duration
    /// `auto_update`: a release the updater may install unattended starts with no click once no call is on.
    @ObservationIgnored private let autoUpdate: Bool
    /// Releases that failed this session. They wait for Try again, even when the feed drops one and offers it again.
    @ObservationIgnored private var failedReleases: Set<ReleaseVersion> = []
    /// A permission went missing during a call: the setup waits for the call to end.
    @ObservationIgnored private var setupPending = false
    @ObservationIgnored private let micSettings: MicSettings?

    public init(snapshot: RecorderSnapshot, actions: any RecorderActions,
                clock: @escaping @MainActor () -> Date = { Date() },
                actionTimeout: Duration = PanelRules.actionTimeout,
                hasMini: Bool = true,
                updates: (any UpdateActions)? = nil,
                updatePoll: Duration = .seconds(5),
                autoUpdate: Bool = false,
                mics: MicSettings? = nil,
                openURL: @escaping @MainActor (URL) -> Void) {
        self.snapshot = snapshot
        self.hasMini = hasMini
        self.actions = actions
        self.clock = clock
        self.actionTimeout = actionTimeout
        self.openURL = openURL
        self.updates = updates
        self.updatePoll = updatePoll
        self.autoUpdate = autoUpdate
        micSettings = mics
        let start = clock()
        now = start
        graceStart = start
        remember(previous: snapshot, next: snapshot)
        if !snapshot.access.ready { wantSetup() }
        refreshMics()
    }

    /// Rereads the connected mics and `mic_order`. The panel calls it each time it opens.
    public func refreshMics() {
        guard let micSettings else { return }
        let url = micSettings.settings()
        guard let order = try? Settings.load(url)?.micOrder ?? [] else { micList = .unreadable(url); return }
        micList = .loaded(order: order, entries: MicOrder.entries(micSettings.connected(), order: order), unsaved: false)
    }

    /// The panel has mics to show; false in a panel made without `MicSettings`.
    public var listsMics: Bool { if case .disabled = micList { false } else { true } }

    /// The mic order as the panel lists it: connected mics most wanted first, and the ones `mic_order` names that
    /// are not connected, each in its place. Empty when the settings file doesn't parse.
    public var micEntries: [MicOrder.Entry] {
        if case .loaded(_, let entries, _) = micList { entries } else { [] }
    }

    /// `mic_order` as last read.
    public var micOrder: [String] {
        if case .loaded(let order, _, _) = micList { order } else { [] }
    }

    public var micProblem: MicProblem? {
        switch micList {
        case .unreadable(let url): .unreadable(url)
        case .loaded(_, _, unsaved: true): .unsaved
        case .disabled, .loaded: nil
        }
    }

    /// The connected mics, most wanted first: hereby-mic moves to the first when a call starts.
    public var mics: [Mic] { micEntries.compactMap(\.mic) }

    /// There is an order to open: more than one line, or a mic that is not connected, which only the open list can
    /// forget. Never from a file that doesn't parse, which leaves `micEntries` empty.
    public var canOrderMics: Bool {
        micEntries.count > 1 || micEntries.contains { $0.mic == nil }
    }

    /// `mic` heads the list because `mic_order` names it, not only by kind: a mic plugged in later can't take its place.
    public func micSaved(_ mic: Mic) -> Bool {
        micEntries.first == .mic(mic) && micOrder.contains { MicOrder.names($0, mic) }
    }

    /// Puts `mic` first in `mic_order` and saves it to the settings file.
    public func preferMic(_ mic: Mic) {
        guard !micSaved(mic) else { return }
        saveMicOrder { MicOrder.preferring(mic.name, in: $0) }
    }

    /// Drops `fragment`, a name `mic_order` holds for a mic that is not connected, from the settings file.
    public func forgetMic(_ fragment: String) {
        if homeSelection == .mic(.absent(fragment)) { homeSelection = nil }
        saveMicOrder { $0.filter { $0 != fragment } }
    }

    private func saveMicOrder(_ change: ([String]) -> [String]) {
        guard let micSettings else { return }
        let url = micSettings.settings()
        do {
            try Settings.save(micOrder: change(try Settings.load(url)?.micOrder ?? []), to: url)
            refreshMics()
        } catch {
            refreshMics()
            if case .loaded(let order, let entries, _) = micList { micList = .loaded(order: order, entries: entries, unsaved: true) }
        }
    }

    public var health: Health { Health.resolve(snapshot, now: now, graceStart: graceStart, hasMini: hasMini) }
    public var activeFlash: Flash? { flash?.active(at: now) }
    public var icon: StatusIcon { StatusIcon.resolve(snapshot, health: health, flash: activeFlash) }
    public var screen: PanelScreen {
        PanelScreen.resolve(snapshot, now: now, focus: focus, forgotten: forgotten, memory: memory, hasMini: hasMini)
    }
    public var isBusy: Bool { action != .idle && !isFailed }
    private var isFailed: Bool { if case .failed = action { true } else { false } }

    public func tick() {
        let subject = screen.subject
        now = clock()
        dropStaleHermes()
        settle(after: subject)
    }

    public func resetGrace() {
        graceStart = clock()
        tick()
    }

    public func update(_ next: RecorderSnapshot) {
        let previous = snapshot
        let wasInCall = inCall
        let subject = screen.subject
        if let sid = next.forgottenSid, !forgotten.contains(sid) {
            forgotten.insert(sid)
            if memory?.sid == sid { memory = nil }
        }
        snapshot = next
        now = clock()
        dropStaleHermes()
        remember(previous: previous, next: next)
        // A recording that starts, or a held call that comes back, takes the panel even if the list was open.
        if next.phase == .recording, previous.phase != .recording || previous.sid != next.sid { focus = .auto }
        if case .call(let sid, _) = focus, !AfterContent.known(next, forgotten: forgotten).contains(where: { $0.sid == sid }) {
            focus = focus.back
        }
        settle(after: subject)
        if previous.access.ready, !next.access.ready {
            wantSetup()
        } else if setupPending, !inCall {
            setupPending = false
            if !next.access.ready { showSetup() }
        }
        if wasInCall, !inCall { Task { await installUnattended() } }
        if previous.access.microphone != next.access.microphone { asking.remove(.microphone) }
        if previous.access.systemAudio != next.access.systemAudio { asking.remove(.systemAudio) }
        if previous.access.screen != next.access.screen { asking.remove(.screen) }
        if let before = previous.feed {
            let filedBefore = Set(before.recent.filter { $0.state == .filed }.map(\.sid))
            if next.feed?.recent.contains(where: { $0.state == .filed && !filedBefore.contains($0.sid) }) == true {
                show(.filed, for: PanelRules.filedFlash)
            }
        }
    }

    public func perform(_ requested: PanelAction) async {
        guard !isBusy else { return }
        if requested.needsConfirmation {
            action = .confirming(requested)
            return
        }
        await run(requested)
    }

    public func confirm() async {
        guard case .confirming(let pending) = action else { return }
        await run(pending)
    }

    public func cancel() {
        if case .confirming = action { action = .idle }
    }

    public func markMoment() async {
        guard snapshot.phase == .recording else {
            show(.markMissed, for: PanelRules.markFlash)
            return
        }
        do {
            try await actions.markMoment(note: nil)
            show(.marked, for: PanelRules.markFlash)
            AccessibilityNotification.Announcement("Moment marked").post()
        } catch {
            show(.markMissed, for: PanelRules.markFlash)
            AccessibilityNotification.Announcement("Moment not marked").post()
        }
    }

    public var isAsking: Bool { memory?.asks.contains { $0.status.isPending } ?? false }
    public var isAskingAny: Bool { anyAsk?.status == .waiting }
    public var overlayVisible: Bool { liveSid != nil && !overlayHidden }

    public func toggleOverlay() { overlayHidden.toggle() }

    /// One of the overlay's buttons: the mini supplies the question, the label is what the user sees.
    public func quickAsk(_ kind: QuickAsk) async {
        quickOpen = false
        await submitAsk(PanelCopy.quickQuestion(kind), kind: kind)
    }

    /// Asks the mini's fast model first and shows the answer as it arrives. When that fails before any text, the
    /// slower Hermes answer is the fallback.
    public func submitAsk(_ question: String? = nil, kind: QuickAsk = .ask) async {
        let text = (question ?? askDraft).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isAsking, let sid = liveSid else { return }
        if question == nil { askDraft = "" }
        if memory?.sid != sid { memory = SessionMemory(sid: sid) }
        let entry = AskEntry(question: text, kind: kind, at: clock())
        memory?.asks.append(entry)
        pillOpen = true
        let request = LiveAskRequest(kind: kind, question: text, sid: sid, lines: Array(snapshot.lines.suffix(ControlActions.liveLines)))
        let status: AskEntry.Status
        let arrived = Mutex("")
        do {
            let full = try await actions.askLive(request) { partial in
                arrived.withLock { $0 = partial }
                Task { @MainActor [weak self] in self?.stream(partial, into: entry.id) }
            }.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !full.isEmpty else { throw RecorderError(reply: "empty") }
            AccessibilityNotification.Announcement("Answer ready").post()
            status = .answered(full)
        } catch {
            let partial = arrived.withLock { $0 }.trimmingCharacters(in: .whitespacesAndNewlines)
            if !partial.isEmpty {
                status = .answered(partial + " …")
            } else if (error as? RecorderError)?.reply == "no_screen" {
                status = .answered(PanelCopy.noScreen)
            } else if kind == .screen {
                // Hermes can't see the screen, so its answer would be a guess.
                status = .failed
            } else {
                status = await answer { try await self.actions.ask(text) }
            }
        }
        guard let index = memory?.asks.firstIndex(where: { $0.id == entry.id }) else { return }
        memory?.asks[index].status = status
    }

    public func retryAsk(_ id: UUID) async {
        guard !isAsking, liveSid != nil, let index = memory?.asks.firstIndex(where: { $0.id == id }),
              let entry = memory?.asks[index], entry.status == .failed else { return }
        memory?.asks.remove(at: index)
        await submitAsk(entry.question, kind: entry.kind)
    }

    /// Partial answers hop to the main actor one task each, so a late one must not replace a longer or final answer.
    private func stream(_ partial: String, into id: UUID) {
        guard let index = memory?.asks.firstIndex(where: { $0.id == id }), let current = memory?.asks[index].status else { return }
        switch current {
        case .waiting: memory?.asks[index].status = .streaming(partial)
        case .streaming(let shown) where partial.count > shown.count: memory?.asks[index].status = .streaming(partial)
        case .streaming, .answered, .failed: break
        }
    }

    public func submitAnyAsk(_ question: String? = nil) async {
        let text = (question ?? anyDraft).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isAskingAny else { return }
        if question == nil { anyDraft = "" }
        let entry = AskEntry(question: text, at: clock())
        anyAsk = entry
        let status = await answer { try await self.actions.askAnyMeeting(text) }
        guard anyAsk?.id == entry.id else { return }
        anyAsk?.status = status
    }

    // MARK: Hermes

    /// Hermes controls need the mini, which holds the bot, and an event key to send back to it.
    public func hermesTarget(for meeting: PanelMeeting) -> HermesTarget? {
        guard hasMini, PanelLinks.hermesCanJoin(meeting.meetingURL) else { return nil }
        return HermesTarget(meeting)
    }

    public func hermesTarget(for item: PanelAgendaItem) -> HermesTarget? {
        guard hasMini, PanelLinks.hermesCanJoin(item.meetingURL) else { return nil }
        return HermesTarget(item)
    }

    /// The live or paused call's event, whichever screen the panel shows.
    public var liveHermes: HermesTarget? { live.flatMap { hermesTarget(for: $0.content) } }

    public func hermesTarget(for content: LiveContent) -> HermesTarget? { hasMini ? content.hermes : nil }

    /// The state to show: what the user just asked for, else what the feed says.
    public func hermes(_ target: HermesTarget) -> PanelHermes { hermesOverrides[target.key]?.state ?? target.feed }

    public func isHermesPending(_ key: String) -> Bool { hermesPending.contains(key) }

    /// Shows the change at once, sends it to the mini, and puts the old state back with the panel's failure line if
    /// the mini refuses or can't be reached. Controls for the same event wait while it runs.
    public func setHermes(_ target: HermesTarget, _ change: HermesChange) async {
        let key = target.key
        guard hasMini, !hermesPending.contains(key), !isBusy else { return }
        let previous = hermesOverrides[key]
        let shown = hermes(target).applying(change)
        guard shown != hermes(target) else { return }
        if isFailed { action = .idle }
        hermesOverrides[key] = HermesOverride(state: shown, confirmedAt: nil)
        hermesPending.insert(key)
        let subject = screen.subject
        do {
            try await callHermes(key: key, change: change)
            hermesPending.remove(key)
            hermesOverrides[key]?.confirmedAt = clock()
        } catch {
            hermesPending.remove(key)
            hermesOverrides[key] = previous
            let failed = PanelAction.hermes(key: key, change: change)
            if screen.subject == subject, action == .idle || isFailed {
                action = .failed(failed)
                AccessibilityNotification.Announcement(PanelCopy.failure(failed)).post()
            }
        }
    }

    private func callHermes(key: String, change: HermesChange) async throws {
        switch change {
        case .join: try await actions.hermesOptIn(key: key)
        case .leave: try await actions.hermesOptOut(key: key)
        case .chat(let on): try await actions.hermesChat(key: key, on: on)
        }
    }

    /// An answer the mini has had time to reflect stands in for what the user asked: the first feed built after the
    /// command returned replaces it, and so does three minutes without one.
    private func dropStaleHermes() {
        guard !hermesOverrides.isEmpty else { return }
        let built = snapshot.feed?.at
        hermesOverrides = hermesOverrides.filter { _, override in
            guard let confirmed = override.confirmedAt else { return true }
            if let built, built > confirmed { return false }
            return now.timeIntervalSince(confirmed) < PanelRules.hermesHold
        }
    }

    // MARK: Update

    /// Where a failed update's log is, for the Show log link.
    public var updateLog: String? { updates?.logPath }

    /// Shows the Update row when there is a newer release, and with `auto_update` on starts it when it may run
    /// unattended. The updaters ask at most every few hours, so this is cheap to call often.
    public func checkForUpdate() async {
        guard let updates, !isUpdating else { return }
        let newer = await updates.newerRelease(now: clock())
        guard !isUpdating else { return }
        if let newer, update?.version == newer { return await installUnattended() }
        update = newer.map(UpdateNotice.available)
        await installUnattended()
    }

    /// Starts an offered update with no click. A call defers it: `update(_:)` calls this again when the call ends. It
    /// never retries a failure, which keeps the Failed row and its Try again.
    private func installUnattended() async {
        guard autoUpdate, let updates, case .available(let version)? = update, !failedReleases.contains(version), !inCall, !isBusy else { return }
        guard await updates.mayInstallUnattended(version) else { return }
        guard update == .available(version), !inCall, !isBusy else { return }
        await startUpdate()
    }

    /// Starts the update job, or shows why it can't run now. The job rebuilds and restarts the app, so success ends
    /// this process; the panel only ever sees a failure.
    public func startUpdate() async {
        guard let updates, let version = update?.version, !isUpdating, !isBusy else { return }
        update = .updating(version)
        do {
            try await updates.startUpdate(to: version, inCall: inCall)
        } catch let refusal as UpdateRefusal {
            update = .refused(version, refusal)
            AccessibilityNotification.Announcement(PanelCopy.updateRefusal(refusal)).post()
            return
        } catch {
            failUpdate(version)
            return
        }
        while true {
            try? await Task.sleep(for: updatePoll)
            switch await updates.updateProgress() {
            case .running: continue
            case .succeeded: update = nil
            case .failed: failUpdate(version)
            }
            return
        }
    }

    private var isUpdating: Bool { if case .updating = update { true } else { false } }

    /// Updating restarts Hereby, so it waits for any call: one detected, recording, paused, or held after its
    /// signal went away.
    private var inCall: Bool {
        switch snapshot.phase {
        case .armed, .recording, .paused: true
        case .idle, .ended: snapshot.heldUntil != nil
        }
    }

    private func failUpdate(_ version: ReleaseVersion) {
        failedReleases.insert(version)
        update = .failed(version, log: updates?.logPath ?? "")
        AccessibilityNotification.Announcement("Update failed").post()
    }

    public func open(_ url: URL) { openURL(url) }

    // MARK: Setup

    public func showSetup() { setSetup(shown: true) }

    public func dismissSetup() {
        setSetup(shown: false)
        setupPending = false
    }

    private func wantSetup() {
        if inCall { setupPending = true } else { showSetup() }
    }

    /// Hereby rereads permissions every second while the window is up, so it hears of every open and close.
    private func setSetup(shown: Bool) {
        guard setupShown != shown else { return }
        setupShown = shown
        actions.setupWindow(open: shown)
    }

    /// The one action a setup row offers: ask macOS when it never asked (the app is listed in System Settings from
    /// then on), open the right System Settings pane once it was turned down, restart once it's allowed but not live.
    public func fixAccess(_ permission: Permission) async {
        switch snapshot.access[permission] {
        case .notAsked?:
            guard asking.insert(permission).inserted else { return }
            await actions.requestAccess(permission)
            asking.remove(permission)
        case .denied?:
            open(PanelCopy.settingsURL(permission))
            await actions.requestAccess(permission)
        case .restart?:
            guard !inCall, !restarting else { return }
            restarting = true
            do { try await actions.restart() } catch { restarting = false }
        case .granted?, nil:
            break
        }
    }

    /// Restarting stops Hereby, so it waits for any call, as an update does.
    public var canRestart: Bool { !inCall }

    public func navigate(_ next: PanelFocus) {
        if next == .list { homeOpened = nil }
        homeSelection = nil
        focus = next
        cancel()
    }

    public func back() { navigate(focus.back) }

    public func panelClosed() {
        focus = .auto
        homeOpened = nil
        homeSelection = nil
        cancel()
        if isFailed { action = .idle }
        if !isAskingAny { anyAsk = nil }
        if case .refused(let version, _) = update { update = .available(version) }
    }

    /// The live or paused call, if any, whichever screen the panel shows: the overlay keeps it while the panel shows
    /// earlier meetings.
    public var live: (content: LiveContent, paused: Bool)? {
        guard hasLiveCall else { return nil }
        return switch liveScreen {
        case .recording(let content): (content, false)
        case .paused(let content): (content, true)
        case .idle, .before, .after, .access: nil
        }
    }

    /// Whether `live` is set, without building the call's conversation.
    var hasLiveCall: Bool { snapshot.phase == .recording || snapshot.phase == .paused }

    private var liveScreen: PanelScreen {
        PanelScreen.resolve(snapshot, now: now, focus: .auto, forgotten: forgotten, memory: memory, hasMini: hasMini)
    }

    /// The live or paused call's sid, as `live` would give it, read straight from the snapshot: the overlay asks on
    /// every tick and every new line, and building the whole conversation to get one string would be waste.
    /// Keep it in step with the `.recording` and `.paused` cases of `PanelScreen.resolve`.
    private var liveSid: String? {
        switch snapshot.phase {
        case .recording: snapshot.sid
        case .paused:
            if snapshot.sid == nil, let memory, let frame = memory.pausedFrom, !forgotten.contains(memory.sid) {
                frame.sid
            } else {
                snapshot.sid
            }
        case .idle, .armed, .ended: nil
        }
    }

    private func answer(_ ask: @escaping () async throws -> String) async -> AskEntry.Status {
        let reply = try? await ask()
        if let text = reply?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            AccessibilityNotification.Announcement("Answer ready").post()
            return .answered(text)
        }
        AccessibilityNotification.Announcement("No answer").post()
        return .failed
    }

    /// Keeps the session's asks and warnings across snapshots, and keeps a paused session on screen: Hereby ends
    /// the capture on pause, so the paused snapshot has no session of its own.
    private func remember(previous: RecorderSnapshot, next: RecorderSnapshot) {
        switch next.phase {
        case .recording:
            guard let sid = next.sid else { break }
            if memory?.sid != sid { begin(sid) }
            if memory?.pausedFrom != nil {
                memory?.pausedFrom = nil
                memory?.pausedAt = nil
            }
        case .paused:
            if let sid = next.sid, memory?.sid != sid {
                begin(sid)
            } else if next.sid == nil, previous.phase == .recording, let sid = previous.sid, memory?.sid == sid {
                memory?.pausedFrom = previous
                memory?.pausedAt = now
            }
        case .ended where next.heldUntil != nil && next.sid == memory?.sid:
            break   // A call Hereby holds after its signal went away keeps its questions in case it comes back.
        case .idle, .armed, .ended:
            if memory != nil { begin(nil) }
        }
        if let live = next.feed?.live, live.sid == memory?.sid {
            for warning in live.warnings where memory?.warnings[warning.n] == nil { memory?.warnings[warning.n] = warning }
        }
    }

    private func begin(_ sid: String?) {
        memory = sid.map { SessionMemory(sid: $0) }
        overlayHidden = false
        pillOpen = false
        quickOpen = false
        if !askDraft.isEmpty { askDraft = "" }
    }

    private func settle(after subject: String) {
        guard screen.subject != subject else { return }
        switch action {
        case .confirming, .failed: action = .idle
        case .idle, .running: break
        }
    }

    private func run(_ pending: PanelAction) async {
        let token = UUID()
        actionToken = token
        let subject = screen.subject
        action = .running(pending)
        let timeout = actionTimeout
        Task { [weak self] in
            try? await Task.sleep(for: timeout)
            self?.finish(token, pending, succeeded: false, subject: nil)
        }
        let succeeded: Bool
        do {
            switch pending {
            case .pause: try await actions.pause()
            case .resume: try await actions.resume()
            case .stop: try await actions.stop()
            case .startInPerson: try await actions.startInPerson()
            case .notAMeeting(let sid), .forget(let sid): try await actions.forget(sid: sid)
            case .hermes(let key, let change): try await callHermes(key: key, change: change)
            }
            succeeded = true
        } catch {
            succeeded = false
        }
        finish(token, pending, succeeded: succeeded, subject: subject)
    }

    private func finish(_ token: UUID, _ pending: PanelAction, succeeded: Bool, subject: String?) {
        guard actionToken == token else { return }
        actionToken = nil
        if succeeded {
            action = .idle
            switch pending {
            case .forget(let sid), .notAMeeting(let sid):
                forgotten.insert(sid)
                if memory?.sid == sid { memory = nil }
            case .pause, .resume, .stop, .startInPerson, .hermes:
                break
            }
            if case .call(let sid, _) = focus, forgotten.contains(sid) { focus = focus.back }
        } else if let subject, screen.subject != subject {
            action = .idle
        } else {
            action = .failed(pending)
            AccessibilityNotification.Announcement(PanelCopy.failure(pending)).post()
        }
    }

    private func show(_ kind: Flash, for seconds: TimeInterval) {
        now = clock()
        flash = FlashState(kind: kind, until: now.addingTimeInterval(seconds))
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            self?.tick()
        }
    }
}

/// The mic order as last read, or why there is none: a file that doesn't parse holds no order or lines.
private enum MicList {
    /// A panel made without `MicSettings`.
    case disabled
    case unreadable(URL)
    /// `unsaved`: the last change could not be written, so the file and this list are as they were.
    case loaded(order: [String], entries: [MicOrder.Entry], unsaved: Bool)
}

/// Home's two lists, each closed behind one row until asked for.
public enum HomeGroup: Hashable, Sendable { case later, recent, mic }

/// An optimistic Hermes state. `confirmedAt` is when the mini accepted the command; before that it is only a request.
public struct HermesOverride: Equatable, Sendable {
    public var state: PanelHermes
    public var confirmedAt: Date?
}
