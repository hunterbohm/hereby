import Foundation

/// The apps whose calls are recorded, by bundle id prefix, from the `meeting_apps` setting, and the apps that count
/// only while they hold the microphone, from `mic_apps`.
public struct MeetingClients: Sendable {
    public let prefixes: [String]
    public let micPrefixes: [String]
    public init(prefixes: [String] = Settings.defaultMeetingApps, micPrefixes: [String] = Settings.defaultMicApps) {
        self.prefixes = prefixes; self.micPrefixes = micPrefixes
    }
    public func allowed(_ bundle: String) -> Bool { prefixes.contains { bundle.hasPrefix($0) } }
    public func micOnly(_ bundle: String) -> Bool { micPrefixes.contains { bundle.hasPrefix($0) } }
    /// The apps in `snapshot` a call is on, other than `ownPID`: the meeting apps using the mic. With none, a call
    /// counts only while a calendar meeting is on (`scheduled`), and is on the meeting apps playing audio. An app that
    /// only plays sound beside a call on the mic (a browser tab) is not on it, so a later call in that app is a new
    /// call, not the held one coming back. Empty when there is no call signal.
    public func callApps(_ snapshot: ProcessSnapshot, ownPID: Int32, scheduled: Bool) -> [String] {
        let external = snapshot.procs.filter { $0.pid != ownPID }
        let mic = external.filter { $0.input && (allowed($0.bundle) || micOnly($0.bundle)) }
        guard mic.isEmpty, scheduled else { return mic.map(\.bundle) }
        return external.filter { $0.output && allowed($0.bundle) }.map(\.bundle)
    }
    /// Whether any meeting app uses audio, in or out. A call whose app lets go of the mic while muted still plays.
    public func useAudio(_ snapshot: ProcessSnapshot, ownPID: Int32) -> Bool {
        snapshot.procs.contains { $0.pid != ownPID && ($0.input || $0.output) && (allowed($0.bundle) || micOnly($0.bundle)) }
    }
}

/// A call whose meeting signal went away. Capture stops and the session files at once, but for `window` the same call
/// coming back reopens it and files it again when it ends, so a call that drops keeps one transcript and one note.
public struct CallHold: Equatable, Sendable {
    public static let window: TimeInterval = 420
    /// When the call counted as ended, the time the session files with.
    public let endedAt: Date
    /// The session is being filed, or was. False again once the call comes back.
    public var filing = false
    public let apps: Set<String>
    public let calKeys: Set<String>
    public init(endedAt: Date, apps: [String], calKeys: [String], filing: Bool = false) {
        self.endedAt = endedAt; self.apps = Set(apps); self.calKeys = Set(calKeys); self.filing = filing
    }
    /// Until then the call can come back.
    public var until: Date { endedAt.addingTimeInterval(Self.window) }
    public func expired(at now: Date) -> Bool { now >= until }
    /// The returning call is the held one: a meeting app the held call used, and no calendar meeting it did not
    /// have. A meeting that starts on the calendar in the meantime is a new call, even in the same app.
    public func continues(apps: [String], calKeys: [String]) -> Bool {
        !self.apps.isDisjoint(with: apps) && Set(calKeys).isSubset(of: self.calKeys)
    }
}

public struct Detector: Sendable {
    public enum State: Equatable, Sendable { case idle, arming(Date), active, closing }
    /// `close` carries when the call ended.
    public enum Transition: Equatable, Sendable { case arm, activate, discard, close(Date) }
    /// A call is over once no meeting app has used audio for this long,
    public static let quiet: TimeInterval = 15
    /// or once its signal has been gone for this long while one still plays something, such as a tab beside it.
    public static let lost: TimeInterval = 120
    public private(set) var state: State = .idle
    private var lostAt: Date?
    private var quietAt: Date?
    public let ownPID: Int32
    public let clients: MeetingClients
    public init(ownPID: Int32, clients: MeetingClients) { self.ownPID = ownPID; self.clients = clients }
    public func signal(_ snapshot: ProcessSnapshot, schedule: Schedule?) -> Bool {
        !clients.callApps(snapshot, ownPID: ownPID, scheduled: !(schedule?.current(at: snapshot.ts).isEmpty ?? true)).isEmpty
    }
    public mutating func update(_ snapshot: ProcessSnapshot, schedule: Schedule?) -> Transition? {
        let on = signal(snapshot, schedule: schedule)
        switch state {
        case .idle:
            guard on else { return nil }
            state = .arming(snapshot.ts); return .arm
        case .arming(let since):
            guard on else { state = .idle; return .discard }
            if snapshot.ts.timeIntervalSince(since) >= 10 { forceActive(); return .activate }
        case .active:
            guard !on else { lostAt = nil; quietAt = nil; return nil }
            let lost = lostAt ?? snapshot.ts; lostAt = lost
            quietAt = clients.useAudio(snapshot, ownPID: ownPID) ? nil : quietAt ?? snapshot.ts
            if let quietAt, snapshot.ts.timeIntervalSince(quietAt) >= Self.quiet { state = .closing; return .close(quietAt) }
            if snapshot.ts.timeIntervalSince(lost) >= Self.lost { state = .closing; return .close(quietAt ?? snapshot.ts) }
        case .closing: break
        }
        return nil
    }
    public mutating func forceActive() { state = .active; lostAt = nil; quietAt = nil }
    public mutating func reset() { state = .idle; lostAt = nil; quietAt = nil }
}

/// Warns after a minute with no audio while it should be arriving. A blocked tap delivers only zeros, and so does a
/// call nobody speaks in (a waiting room). Before the first sound, zeros warn. After it, access is proven, and only
/// silence the user speaks into warns: the call's other side stopped arriving mid-call, which a quiet room never does.
public struct SilenceGuard: Sendable {
    public static let after: TimeInterval = 60
    private var zeroSince: Date?
    private var heard = false
    private var spoke = false
    public private(set) var warning = false
    public init() {}
    /// `speaking`: the user spoke since the last update. Once heard, no samples at all count as silence too.
    public mutating func update(peak: Float, sampleCount: Int, outputRunning: Bool, speaking: Bool = false, at now: Date) {
        if peak > 0 { heard = true }
        guard outputRunning && peak == 0 && (heard || sampleCount > 0) else { zeroSince = nil; spoke = false; warning = false; return }
        let since = zeroSince ?? now; zeroSince = since
        spoke = spoke || speaking
        warning = now.timeIntervalSince(since) >= Self.after && (!heard || spoke)
    }
}
