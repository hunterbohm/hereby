import CoreAudio
import Foundation

public struct MicDeviceSelector: Sendable {
    public let ownPID: Int32
    public let clients: MeetingClients
    public init(ownPID: Int32, clients: MeetingClients) { self.ownPID = ownPID; self.clients = clients }
    public func eligible(_ snapshot: ProcessSnapshot, defaultInput: AudioDeviceID) -> AudioDeviceID? {
        let external = snapshot.procs.filter { $0.pid != ownPID && $0.input }
        let meeting = external.filter { clients.allowed($0.bundle) }
            .flatMap { $0.inputDevices ?? [] }.filter { $0 != kAudioObjectUnknown }
        let micOnly = external.filter { clients.micOnly($0.bundle) }
            .flatMap { $0.inputDevices ?? [] }.filter { $0 != kAudioObjectUnknown }
        let candidates = meeting.isEmpty ? micOnly : meeting
        if candidates.contains(defaultInput) { return defaultInput }
        return candidates.min()
    }
}

public struct MicCaptureState: Sendable {
    public private(set) var device: AudioDeviceID?
    public private(set) var runID: UUID?
    public init() {}
    @discardableResult public mutating func update(device: AudioDeviceID?, restart: Bool = false) -> Bool {
        guard self.device != device || (restart && device != nil) else { return false }
        self.device = device
        runID = device.map { _ in UUID() }
        return true
    }
}

/// A connected input device, as hereby-mic and the panel see it.
public struct Mic: Equatable, Sendable {
    /// What kind of device it is, in the order Hereby wants a mic with no `mic_order`.
    public enum Kind: Int, Comparable, Sendable {
        /// USB, Thunderbolt, FireWire, PCI, AVB, HDMI or DisplayPort: a mic someone plugged in on purpose.
        case external
        /// The Mac's own mic, or a headset in its jack.
        case builtIn
        /// Continuity (an iPhone nearby), AirPlay, or a transport macOS doesn't name.
        case other
        /// Recording from a Bluetooth headset switches it from music to call audio for as long as it records.
        case bluetooth
        /// Loopback devices like BlackHole or a meeting app's own driver: they carry no voice of their own.
        case virtual

        public init(transport: UInt32) {
            switch transport {
            case kAudioDeviceTransportTypeUSB, kAudioDeviceTransportTypeThunderbolt, kAudioDeviceTransportTypeFireWire,
                 kAudioDeviceTransportTypePCI, kAudioDeviceTransportTypeAVB, kAudioDeviceTransportTypeHDMI,
                 kAudioDeviceTransportTypeDisplayPort: self = .external
            case kAudioDeviceTransportTypeBuiltIn: self = .builtIn
            case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: self = .bluetooth
            case kAudioDeviceTransportTypeVirtual, kAudioDeviceTransportTypeAggregate, kAudioDeviceTransportTypeAutoAggregate: self = .virtual
            default: self = .other
            }
        }

        public static func < (a: Kind, b: Kind) -> Bool { a.rawValue < b.rawValue }
    }

    public let id: AudioDeviceID
    public let name: String
    public let kind: Kind
    public init(id: AudioDeviceID, name: String, kind: Kind) { self.id = id; self.name = name; self.kind = kind }
}

/// The `mic_order` setting: microphone name fragments, most wanted first, matched without case.
public enum MicOrder {
    /// One line of the order as the panel lists it.
    public enum Entry: Equatable, Sendable {
        case mic(Mic)
        /// A `mic_order` fragment that names no connected mic. It keeps its place for when that mic connects.
        case absent(String)

        public var mic: Mic? { if case .mic(let mic) = self { mic } else { nil } }
    }

    /// The whole order, most wanted first: what `order` names, in its order, then the rest of `mics` by kind. Virtual
    /// devices come only when `order` names them.
    public static func entries(_ mics: [Mic], order: [String]) -> [Entry] {
        var named: [Entry] = []
        for fragment in order {
            let matches = mics.filter { names(fragment, $0) }
            if matches.isEmpty, !fragment.isEmpty, !named.contains(.absent(fragment)) { named.append(.absent(fragment)) }
            named += matches.map(Entry.mic).filter { !named.contains($0) }
        }
        let rest = mics.enumerated().filter { !named.contains(.mic($0.element)) && $0.element.kind != .virtual }
            .sorted { ($0.element.kind, $0.offset) < ($1.element.kind, $1.offset) }.map { Entry.mic($0.element) }
        return named + rest
    }

    /// The connected mics of `entries`: the first is the one hereby-mic moves to.
    public static func ranked(_ mics: [Mic], order: [String]) -> [Mic] {
        entries(mics, order: order).compactMap(\.mic)
    }

    public static func names(_ fragment: String, _ mic: Mic) -> Bool { mic.name.localizedCaseInsensitiveContains(fragment) }

    /// `order` with `name` first. Fragments that already match `name` go, so the list never repeats a mic.
    public static func preferring(_ name: String, in order: [String]) -> [String] {
        [name] + order.filter { !name.localizedCaseInsensitiveContains($0) }
    }
}

/// Decides when hereby-mic moves the system default input to the first mic `MicOrder.ranked` gives. While a Bluetooth headset
/// is the output, macOS makes its mic the default input each time an app starts playing to it, and each move of the
/// default on or off that mic switches the headset between music and call audio, which drops out for seconds. A move made
/// while nothing records only sets up the next of those. So hereby-mic moves the default only when the default input starts
/// recording, the moment a meeting app takes the mic, and a mic picked by hand stays picked until then. If the default
/// leaves the mic it moved to within `settle` seconds, hereby-mic stops moving it until a mic connects or disconnects or `mic_order` changes.
public struct MicKeeper: Sendable {
    public enum Action: Equatable, Sendable {
        case move(to: Mic)
        /// The default left the mic moved to within `settle` seconds, so moves stop until the connected mics or `order` change.
        case stop
    }

    /// `mic_order`, which hereby-mic rereads before each decision.
    public var order: [String]
    public let settle: Double
    private var seen: (mics: Set<AudioDeviceID>, order: [String])?
    private var recording: AudioDeviceID?
    private var moved: (id: AudioDeviceID, at: Double)?
    private var stopped = false

    public init(order: [String], settle: Double = 30) {
        self.order = order
        self.settle = settle
    }

    /// What to do at `now`, in seconds on a steady clock, given the connected mics, the default input, and whether the
    /// default input is recording. Nil leaves the default alone.
    public mutating func update(mics: [Mic], defaultInput: AudioDeviceID, recording: Bool, now: Double) -> Action? {
        let ids = Set(mics.map(\.id))
        if ids != seen?.mics || order != seen?.order {
            seen = (ids, order)
            moved = nil
            stopped = false
        }
        let live = recording ? defaultInput : nil
        defer { self.recording = live }
        if let moved, moved.id != defaultInput {
            self.moved = nil
            if now - moved.at < settle, !stopped {
                stopped = true
                return .stop
            }
        }
        guard !stopped, let live, live != self.recording,
              let target = MicOrder.ranked(mics, order: order).first, target.id != live else { return nil }
        moved = (target.id, now)
        return .move(to: target)
    }

    /// The last `.move` did not take, so the default leaving its target is not macOS taking the default back.
    public mutating func moveFailed() { moved = nil }
}
