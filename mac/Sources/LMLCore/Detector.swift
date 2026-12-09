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
}

/// A call whose meeting signal went away. Capture stops, and the session waits `window` before it files, so a call
/// that drops and comes back keeps one transcript instead of being filed in two halves.
public struct CallHold: Equatable, Sendable {
    public static let window: TimeInterval = 300
    /// When the call counted as ended, the time the session files with if it does not come back.
    public let endedAt: Date
    public let apps: Set<String>
    public let calKeys: Set<String>
    public init(endedAt: Date, apps: [String], calKeys: [String]) {
        self.endedAt = endedAt; self.apps = Set(apps); self.calKeys = Set(calKeys)
    }
    /// When the held call files if it does not come back.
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
    public enum Transition: Equatable, Sendable { case arm, activate, discard, close }
    public private(set) var state: State = .idle
    private var lostAt: Date?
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
            if snapshot.ts.timeIntervalSince(since) >= 10 { state = .active; lostAt = nil; return .activate }
        case .active:
            if on { lostAt = nil }
            else {
                if lostAt == nil { lostAt = snapshot.ts }
                if snapshot.ts.timeIntervalSince(lostAt!) >= 120 { state = .closing; return .close }
            }
        case .closing: break
        }
        return nil
    }
    public mutating func forceActive() { state = .active; lostAt = nil }
    public mutating func reset() { state = .idle; lostAt = nil }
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
