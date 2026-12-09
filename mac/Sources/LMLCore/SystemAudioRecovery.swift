import CoreAudio
import Foundation

/// Why system audio capture was torn down and built again, as the log line names it.
public enum SystemAudioRebuild: String, Sendable {
    case outputDevice = "output_device", sampleRate = "sample_rate", format
    /// CoreAudio stopped the tap's IO, or ScreenCaptureKit stopped its stream.
    case ioStopped = "io_stopped"
    /// Only zeros arrived while the meeting app played audio and the user spoke.
    case stalled
}

/// What a process tap depends on: the default output device, the rate it plays at and how its streams lay out their
/// channels, and the format the tap delivers. A tap built for one route can keep calling back on time with only zeros,
/// or at a stale rate, once the route changes (AirPods moving to their call profile when a mic opens changes the format
/// but not the device).
public struct SystemAudioRoute: Equatable, Sendable {
    /// What the tap's IOProc reads every buffer as. Its ID, flags or sample size changing garbles the samples as surely
    /// as its rate changing.
    public struct Format: Equatable, Sendable {
        public var id: UInt32
        public var flags: UInt32
        public var bits: UInt32
        public var rate: Double
        public var channels: UInt32
        public init(_ format: AudioStreamBasicDescription) {
            id = format.mFormatID; flags = format.mFormatFlags; bits = format.mBitsPerChannel
            rate = format.mSampleRate; channels = format.mChannelsPerFrame
        }
    }
    public var output: UInt32
    public var outputRate: Double
    /// The channels in each of the output device's streams, in order: [2] and [1, 1] hold two channels laid out apart.
    public var outputStreams: [UInt32]
    public var tap: Format
    public init(output: UInt32, outputRate: Double, outputStreams: [UInt32], tap: AudioStreamBasicDescription) {
        self.output = output; self.outputRate = outputRate; self.outputStreams = outputStreams; self.tap = Format(tap)
    }
    /// Why a tap built for `old` must be rebuilt for this route, or nil when nothing it depends on changed.
    public func change(from old: SystemAudioRoute) -> SystemAudioRebuild? {
        if output != old.output { return .outputDevice }
        if outputRate != old.outputRate || tap.rate != old.tap.rate { return .sampleRate }
        // Anything else: the channels, how the output's streams lay them out, or the tap's sample type.
        return self == old ? nil : .format
    }
}

extension SystemAudioRoute: CustomStringConvertible {
    public var description: String {
        let streams = outputStreams.map(String.init).joined(separator: "+")
        return "\(output):\(Int(outputRate))Hz/\(streams)ch,tap:\(Int(tap.rate))Hz/\(tap.channels)ch/\(tap.bits)bit/id=\(tap.id)/flags=\(tap.flags)"
    }
}

/// Spaces system audio rebuilds at least `spacing` apart and allows `cap` in any `window`. Rebuilding on every
/// CoreAudio notification can wedge coreaudiod; a change the limit holds back waits for it, it is not dropped.
public struct RebuildLimiter: Sendable, Equatable {
    public static let spacing: TimeInterval = 3
    public static let cap = 5
    public static let window: TimeInterval = 60
    /// The rebuilds inside the last `window`, oldest first.
    public private(set) var recent: [Date] = []
    public init() {}
    public func allows(at now: Date) -> Bool {
        let recent = recent.filter { now.timeIntervalSince($0) < Self.window }
        guard let last = recent.last else { return true }
        return now.timeIntervalSince(last) >= Self.spacing && recent.count < Self.cap
    }
    public mutating func record(at now: Date) {
        recent = recent.filter { now.timeIntervalSince($0) < Self.window } + [now]
    }
}

/// Spots system audio that went silent under a live call: only zeros for `after` seconds while the meeting app plays
/// audio and the user speaks. A quiet waiting room has no speech, so it never counts. It asks for one rebuild per
/// silent stretch; one that brings no sound back waits for the call to be heard again before it asks again.
public struct SystemAudioWatchdog: Sendable, Equatable {
    public static let after: TimeInterval = 3
    /// A mic peak at −34 dBFS: someone speaking, not the mic's noise floor.
    public static let voice: Float = 0.02
    private var zeroSince: Date?
    private var spoke = false
    private var asked = false
    public init() {}
    /// Whether to rebuild now. `peak` is system audio's loudest sample since the last update, 0 when none arrived.
    public mutating func update(peak: Float, micPeak: Float, outputRunning: Bool, at now: Date) -> Bool {
        if peak > 0 { self = Self(); return false }
        guard outputRunning else { zeroSince = nil; spoke = false; return false }
        guard !asked else { return false }
        let since = zeroSince ?? now; zeroSince = since
        spoke = spoke || micPeak >= Self.voice
        guard spoke, now.timeIntervalSince(since) >= Self.after else { return false }
        asked = true
        return true
    }
}
