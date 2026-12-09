import AVFoundation
import CoreAudio
import ScreenCaptureKit
import CoreMedia
import LMLCore
import Synchronization
import os

struct AudioChunk: Sendable {
    let samples: [Float]
    let sampleRate: Double
    let at: Date
    var runID: UUID? = nil
    var duration: Double { Double(samples.count) / sampleRate }
}
enum CaptureEvent: Sendable { case chunk(AudioChunk), endRun, context([String]) }

struct CaptureClock: Sendable {
    let wall = Date()
    let host = AudioGetCurrentHostTime()
    func date(hostTime: UInt64, fallbackDuration: Double) -> Date {
        guard hostTime > 0 else { return Date().addingTimeInterval(-fallbackDuration) }
        let seconds = Double(AudioConvertHostTimeToNanos(hostTime)) / 1e9 - Double(AudioConvertHostTimeToNanos(host)) / 1e9
        return wall.addingTimeInterval(seconds)
    }
}
func checkAudio(_ status: OSStatus) throws {
    guard status == noErr else { throw NSError(domain: "hereby.audio", code: Int(status)) }
}
func processBundle(_ object: AudioObjectID) -> String {
    var address = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyBundleID, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var value: Unmanaged<CFString>?; var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else { return "" }
    return value?.takeRetainedValue() as String? ?? ""
}

struct AudioState: Sendable {
    var snapshot: ProcessSnapshot
    var defaultInput: AudioDeviceID
    /// The Mac's own microphone, the fallback when the chosen mic will not start.
    var builtInInput: AudioDeviceID? = nil
}

/// Where capture reads the audio processes and devices: `ProcessMonitor`, or a fake in tests.
protocol AudioStateReader: Sendable {
    func read() async -> AudioState
}

/// Reads the audio processes and watches them for changes, all on its own queue so a slow coreaudiod never
/// blocks the main actor. A burst of change notifications becomes one read per `RefreshGate.interval`.
final class ProcessMonitor: AudioStateReader, @unchecked Sendable {
    private let queue = DispatchQueue(label: "hereby.process-monitor")
    // Everything below is confined to `queue`.
    private var listeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private var watched: Set<AudioObjectID> = []
    private var handler: (@Sendable (AudioState, Bool) -> Void)?
    private var gate = RefreshGate(interval: 0.25)
    /// The last read, reused while no listener has reported a change, so the once-a-second detection loop
    /// doesn't query every audio process in coreaudiod when nothing happened. Re-read anyway every 30 s.
    private var cached: AudioState?
    private var stale = true
    private var cachedAt = 0.0
    private static let maxCacheAge = 30.0
    private static func uptime() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

    func read() async -> AudioState {
        await withCheckedContinuation { continuation in queue.async { continuation.resume(returning: self.readOrReuse()) } }
    }
    /// Calls `handler` with fresh state, and whether the mic should restart, after the audio processes or devices change.
    func observe(_ handler: @escaping @Sendable (AudioState, Bool) -> Void) {
        queue.async { self.handler = handler; _ = self.readNow() }
    }
    func stop() {
        queue.async { self.handler = nil; self.removeListeners() }
    }
    private func readOrReuse() -> AudioState {
        guard handler != nil, !listeners.isEmpty, !stale, var state = cached, Self.uptime() - cachedAt < Self.maxCacheAge else { return readNow() }
        state.snapshot.ts = Date()
        return state
    }
    private func readNow() -> AudioState {
        stale = false   // a change reported while this read runs marks it stale again
        defer { gate.finishedRead(at: Self.uptime()) }
        let objects = MicDevices.objects(MicDevices.system, kAudioHardwarePropertyProcessObjectList)
        if handler != nil, Set(objects) != watched { installListeners(objects) }
        let rows = objects.map { object in
            ProcessRow(bundle: processBundle(object),
                input: (MicDevices.property(object, kAudioProcessPropertyIsRunningInput, initial: UInt32(0)) ?? 0) != 0,
                output: (MicDevices.property(object, kAudioProcessPropertyIsRunningOutput, initial: UInt32(0)) ?? 0) != 0,
                pid: MicDevices.property(object, kAudioProcessPropertyPID, initial: pid_t(-1)) ?? -1,
                inputDevices: MicDevices.objects(object, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeInput))
        }
        let defaultInput = MicDevices.defaultInput()
        let builtIn = MicDevices.connected().first { $0.kind == .builtIn }?.id
        let state = AudioState(snapshot: ProcessSnapshot(procs: rows, ts: Date()), defaultInput: defaultInput, builtInInput: builtIn)
        cached = state; cachedAt = Self.uptime()
        return state
    }
    private func installListeners(_ objects: [AudioObjectID]) {
        removeListeners(); watched = Set(objects)
        for object in objects {
            listen(object, kAudioProcessPropertyIsRunningInput)
            listen(object, kAudioProcessPropertyIsRunningOutput)
            listen(object, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeInput)
        }
        listen(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList)
        listen(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice)
        listen(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices, restartMic: true)
    }
    private func listen(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, restartMic: Bool = false) {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        let callback: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.stale = true
            self?.changed(restart: restartMic)
        }
        if AudioObjectAddPropertyListenerBlock(object, &address, queue, callback) == noErr { listeners.append((object, address, callback)) }
    }
    private func changed(restart: Bool) {
        guard handler != nil, let delay = gate.request(restart: restart, now: Self.uptime()) else { return }
        queue.asyncAfter(deadline: .now() + delay) {
            let restart = self.gate.begin()
            guard let handler = self.handler else { return }
            handler(self.readNow(), restart)
        }
    }
    private func removeListeners() {
        for (object, var address, callback) in listeners { AudioObjectRemovePropertyListenerBlock(object, &address, queue, callback) }
        listeners.removeAll(); watched.removeAll(); stale = true
    }
}

@MainActor protocol SystemAudioSource: AnyObject {
    /// Called when capture must stop and start again to keep hearing the call: the route it was built for changed,
    /// or its IO stopped on its own.
    var onRebuild: ((SystemAudioRebuild) -> Void)? { get set }
    func start() async throws
    func stop() async
}

/// Hears the call's other side through one global process tap, a private aggregate device and an IOProc, all built
/// for the output route at start. A real change to that route, or IO that CoreAudio stopped, goes to `onRebuild`, and
/// a stop and start builds all three again for the new route.
@MainActor final class TapSource: SystemAudioSource {
    /// Adds a property listener on the main queue and returns what removes it, or nil when CoreAudio refused it.
    typealias Listen = @MainActor (AudioObjectID, AudioObjectPropertyAddress, @escaping AudioObjectPropertyListenerBlock) -> (@MainActor () -> Void)?
    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var aggregate = AudioObjectID(kAudioObjectUnknown)
    private var io: AudioDeviceIOProcID?
    private var listeners: [@MainActor () -> Void] = []
    /// The route the running tap was built for, and the last route a change was reported for.
    private var route: SystemAudioRoute?
    private var reported: SystemAudioRoute?
    private var checking = false
    private let sink: @Sendable (AudioChunk) -> Void
    private let clock: CaptureClock
    /// How the route is read again and watched: CoreAudio, or fakes in tests.
    private let readRoute: @MainActor (AudioObjectID) -> SystemAudioRoute
    private let listen: Listen
    var onRebuild: ((SystemAudioRebuild) -> Void)?
    init(clock: CaptureClock, sink: @escaping @Sendable (AudioChunk) -> Void,
         readRoute: @escaping @MainActor (AudioObjectID) -> SystemAudioRoute = { TapSource.route(tap: TapSource.tapFormat($0)) },
         listen: @escaping Listen = TapSource.listen) {
        self.clock = clock; self.sink = sink; self.readRoute = readRoute; self.listen = listen
    }
    func start() async throws { try open() }
    func stop() async { close() }
    /// Builds the tap, aggregate and IOProc, closing any already open, without a suspension point: nothing else on
    /// the main actor sees a half-built tap.
    private func open() throws {
        close()
        var own = AudioObjectID(kAudioObjectUnknown); var pid = getpid()
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        _ = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &own)
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: own == kAudioObjectUnknown ? [] : [own])
        description.uuid = UUID(); description.isPrivate = true; description.muteBehavior = .unmuted
        // The output the tap is built for, read before the tap exists: one that switches while it is built differs.
        var built = Self.route(tap: AudioStreamBasicDescription())
        do {
            try checkAudio(AudioHardwareCreateProcessTap(description, &tap))
            guard let format = Self.tapFormat(tap), format.mFormatID == kAudioFormatLinearPCM,
                  format.mFormatFlags & kAudioFormatFlagIsFloat != 0, format.mBitsPerChannel == 32 else {
                throw NSError(domain: "hereby.tap.format", code: 1)
            }
            built.tap = SystemAudioRoute.Format(format)
            let config: [String: Any] = [kAudioAggregateDeviceNameKey: "Hereby", kAudioAggregateDeviceUIDKey: "hereby-\(UUID().uuidString)",
                kAudioAggregateDeviceIsPrivateKey: true, kAudioAggregateDeviceTapAutoStartKey: true,
                kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString, kAudioSubTapDriftCompensationKey: true]]]
            try checkAudio(AudioHardwareCreateAggregateDevice(config as CFDictionary, &aggregate))
            let sink = sink, clock = clock, sampleRate = format.mSampleRate, runID = UUID()
            try checkAudio(AudioDeviceCreateIOProcIDWithBlock(&io, aggregate, nil) { @Sendable _, data, timestamp, _, _ in
                let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: data))
                guard let first = buffers.first, first.mNumberChannels > 0 else { return }
                let count = Int(first.mDataByteSize) / (4 * Int(first.mNumberChannels))
                guard count > 0 else { return }
                var mono = [Float](repeating: 0, count: count); var channels = 0
                for buffer in buffers {
                    guard let bytes = buffer.mData else { continue }
                    let channelCount = Int(buffer.mNumberChannels)
                    guard channelCount > 0, Int(buffer.mDataByteSize) >= count * channelCount * 4 else { continue }
                    let samples = bytes.assumingMemoryBound(to: Float.self)
                    for frame in 0..<count { for channel in 0..<channelCount { mono[frame] += samples[frame * channelCount + channel] } }
                    channels += channelCount
                }
                guard channels > 0 else { return }
                for index in mono.indices { mono[index] /= Float(channels) }
                let start = clock.date(hostTime: timestamp.pointee.mHostTime, fallbackDuration: Double(count) / sampleRate)
                sink(AudioChunk(samples: mono, sampleRate: sampleRate, at: start, runID: runID))
            })
            try checkAudio(AudioDeviceStart(aggregate, io))
            track(built: built)
        } catch { close(); throw error }
    }
    private func close() {
        for remove in listeners { remove() }
        listeners = []; route = nil; reported = nil
        if let io { AudioDeviceStop(aggregate, io); AudioDeviceDestroyIOProcID(aggregate, io) }
        io = nil
        if aggregate != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggregate); aggregate = AudioObjectID(kAudioObjectUnknown) }
        if tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap); tap = AudioObjectID(kAudioObjectUnknown) }
    }
    /// Watches what the running tap was built for. A switch before the listeners were in sends them nothing, so the
    /// route is checked once now, as if one had.
    func track(built: SystemAudioRoute) {
        route = built
        watch(MicDevices.system, kAudioHardwarePropertyDefaultOutputDevice)
        watch(built.output, kAudioDevicePropertyNominalSampleRate)
        watch(built.output, kAudioDevicePropertyStreamConfiguration, scope: kAudioObjectPropertyScopeOutput)
        watch(tap, kAudioTapPropertyFormat)
        watch(aggregate, kAudioDevicePropertyIOStoppedAbnormally, stopped: true)
        changed(stopped: false)
    }
    private func watch(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, stopped: Bool = false) {
        let address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in Task { @MainActor in self?.changed(stopped: stopped) } }
        if let remove = listen(object, address, block) { listeners.append(remove) }
    }
    private static func listen(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress, _ block: @escaping AudioObjectPropertyListenerBlock) -> (@MainActor () -> Void)? {
        var added = address
        guard AudioObjectAddPropertyListenerBlock(object, &added, DispatchQueue.main, block) == noErr else { return nil }
        return { var address = address; AudioObjectRemovePropertyListenerBlock(object, &address, DispatchQueue.main, block) }
    }
    /// A notification alone is not a change: a burst settles for half a second, then the route is read again and
    /// compared with the one the tap was built for. IO that stopped needs no comparison.
    private func changed(stopped: Bool) {
        guard route != nil else { return }
        if stopped {
            FileHandle.standardError.write(Data("system_audio_io_stopped\n".utf8))
            onRebuild?(.ioStopped); return
        }
        guard !checking else { return }
        checking = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            self?.checkRoute()
        }
    }
    private func checkRoute() {
        checking = false
        guard let route else { return }
        let current = readRoute(tap)
        guard current != reported, let reason = current.change(from: route) else { return }
        reported = current
        FileHandle.standardError.write(Data("system_audio_route_changed reason=\(reason.rawValue) from=\(route) to=\(current)\n".utf8))
        onRebuild?(reason)
    }
    private static func tapFormat(_ tap: AudioObjectID) -> AudioStreamBasicDescription? {
        MicDevices.property(tap, kAudioTapPropertyFormat, initial: AudioStreamBasicDescription())
    }
    /// The default output device as it plays now, with the tap's `format`.
    private static func route(tap format: AudioStreamBasicDescription?) -> SystemAudioRoute {
        let output = MicDevices.property(MicDevices.system, kAudioHardwarePropertyDefaultOutputDevice, initial: AudioDeviceID(0)) ?? 0
        return SystemAudioRoute(output: output, outputRate: MicDevices.property(output, kAudioDevicePropertyNominalSampleRate, initial: Float64(0)) ?? 0,
                                outputStreams: outputStreams(output), tap: format ?? AudioStreamBasicDescription())
    }
    /// The channels in each of `device`'s output streams, in order.
    private static func outputStreams(_ device: AudioDeviceID) -> [UInt32] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration, mScope: kAudioObjectPropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, raw) == noErr else { return [] }
        return UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self)).map(\.mNumberChannels)
    }
}

@MainActor protocol MicrophoneSource: AnyObject {
    var isOpen: Bool { get }
    /// A count that grows while the device delivers audio. Capture restarts a mic whose count stops growing.
    var delivered: Int { get }
    func start(on device: AudioDeviceID, restart: Bool) throws
    func stop()
    func dispose()
}

/// Reads the chosen input device through its own IOProc, in the format the device reports. AVAudioEngine's input
/// node kept a sample rate from another device after a switch (AirPods), so its tap could never be installed.
@MainActor final class MicSource: MicrophoneSource {
    private let clock: CaptureClock
    private let sink: @Sendable (AudioChunk) -> Void
    private var device = AudioDeviceID(kAudioObjectUnknown)
    private var io: AudioDeviceIOProcID?
    private var listeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private var runState = MicCaptureState()
    private let frames = OSAllocatedUnfairLock(initialState: 0)
    var onConfigurationChange: (() -> Void)?
    var onRunEnd: (() -> Void)?
    init(clock: CaptureClock, sink: @escaping @Sendable (AudioChunk) -> Void) {
        self.clock = clock; self.sink = sink
    }
    var isOpen: Bool { io != nil }
    var delivered: Int { frames.withLock { $0 } }
    func start(on device: AudioDeviceID, restart: Bool = false) throws {
        var next = runState
        guard next.update(device: device, restart: restart) else { return }
        stop()
        do { try open(device, run: next) } catch { stop(); throw error }
    }
    private func open(_ device: AudioDeviceID, run next: MicCaptureState) throws {
        let streams = MicDevices.objects(device, kAudioDevicePropertyStreams, scope: kAudioDevicePropertyScopeInput)
        guard !streams.isEmpty else { throw NSError(domain: "hereby.mic.format", code: 1) }
        self.device = device
        watch(device, kAudioDevicePropertyNominalSampleRate)
        watch(device, kAudioDevicePropertyStreamConfiguration, scope: kAudioDevicePropertyScopeInput)
        watch(device, kAudioDevicePropertyDeviceIsAlive)
        watch(device, kAudioDevicePropertyIOStoppedAbnormally)
        for stream in streams { watch(stream, kAudioStreamPropertyVirtualFormat) }
        // Every input buffer is read as Float32 at one rate, so every input stream must deliver that.
        let formats = streams.map { MicDevices.property($0, kAudioStreamPropertyVirtualFormat, initial: AudioStreamBasicDescription()) }
        guard let format = formats.first ?? nil else { throw NSError(domain: "hereby.mic.format", code: 1) }
        for candidate in formats {
            guard let candidate, candidate.mFormatID == kAudioFormatLinearPCM, candidate.mFormatFlags & kAudioFormatFlagIsFloat != 0,
                  candidate.mBitsPerChannel == 32, candidate.mSampleRate > 0, candidate.mSampleRate == format.mSampleRate else {
                throw NSError(domain: "hereby.mic.format", code: 3, userInfo: [NSLocalizedDescriptionKey: "\(formats)"])
            }
        }
        let sink = sink, clock = clock, frames = frames, sampleRate = format.mSampleRate, runID = next.runID
        try checkAudio(AudioDeviceCreateIOProcIDWithBlock(&io, device, nil) { @Sendable _, input, inputTime, output, _ in
            for buffer in UnsafeMutableAudioBufferListPointer(output) { if let bytes = buffer.mData { memset(bytes, 0, Int(buffer.mDataByteSize)) } }
            let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            guard let first = buffers.first, first.mNumberChannels > 0 else { return }
            let count = Int(first.mDataByteSize) / (4 * Int(first.mNumberChannels))
            guard count > 0 else { return }
            frames.withLock { $0 &+= count }
            var mono = [Float](repeating: 0, count: count); var channels = 0
            for buffer in buffers {
                guard let bytes = buffer.mData else { continue }
                let channelCount = Int(buffer.mNumberChannels)
                guard channelCount > 0, Int(buffer.mDataByteSize) >= count * channelCount * 4 else { continue }
                let samples = bytes.assumingMemoryBound(to: Float.self)
                for frame in 0..<count { for channel in 0..<channelCount { mono[frame] += samples[frame * channelCount + channel] } }
                channels += channelCount
            }
            guard channels > 0 else { return }
            for index in mono.indices { mono[index] /= Float(channels) }
            let host = inputTime.pointee.mFlags.contains(.hostTimeValid) ? inputTime.pointee.mHostTime : 0
            sink(AudioChunk(samples: mono, sampleRate: sampleRate, at: clock.date(hostTime: host, fallbackDuration: Double(count) / sampleRate), runID: runID))
        })
        runState = next
        try checkAudio(AudioDeviceStart(device, io))
    }
    /// A rate or format change (AirPods moving to their call profile), or IO the device stopped, restarts the mic.
    private func watch(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in Task { @MainActor in self?.onConfigurationChange?() } }
        if AudioObjectAddPropertyListenerBlock(object, &address, DispatchQueue.main, block) == noErr { listeners.append((object, address, block)) }
    }
    func stop() {
        for (object, address, block) in listeners {
            var address = address
            AudioObjectRemovePropertyListenerBlock(object, &address, DispatchQueue.main, block)
        }
        listeners = []
        if let io {
            AudioDeviceStop(device, io); AudioDeviceDestroyIOProcID(device, io)
            self.io = nil; onRunEnd?()
        }
        device = AudioDeviceID(kAudioObjectUnknown)
        runState.update(device: nil)
    }
    func dispose() { stop() }
}

/// The part of a ScreenCaptureKit stream `SCKSource` starts and stops: an `SCStream`, or a fake in tests.
protocol CaptureStream: AnyObject, Sendable {
    func startCapture() async throws
    func stopCapture() async throws
}
extension SCStream: CaptureStream {}

/// Hears the call's other side through ScreenCaptureKit, which follows output device changes itself. A stream it
/// stops on its own goes to `onRebuild`.
@MainActor final class SCKSource: NSObject, SystemAudioSource, SCStreamOutput, SCStreamDelegate {
    private var stream: (any CaptureStream)?
    /// Moves on with every start and stop. A start that finds it moved on after an await was overtaken by a newer start
    /// or stop, which owns the source now.
    private var generation = 0
    var onRebuild: ((SystemAudioRebuild) -> Void)?
    nonisolated private let clock: CaptureClock
    nonisolated private let sink: @Sendable (AudioChunk) -> Void
    nonisolated private let runState = Mutex(UUID())
    private let makeStream: @MainActor (SCKSource) async throws -> any CaptureStream
    init(clock: CaptureClock, sink: @escaping @Sendable (AudioChunk) -> Void,
         makeStream: @escaping @MainActor (SCKSource) async throws -> any CaptureStream = SCKSource.screenStream) {
        self.clock = clock; self.sink = sink; self.makeStream = makeStream
    }
    /// Starts a new stream, stopping any still running first, as the tap does.
    func start() async throws {
        generation += 1; let mine = generation
        if let old = stream { stream = nil; try? await old.stopCapture() }
        guard generation == mine else { return }
        runState.withLock { $0 = UUID() }
        let made = try await makeStream(self)
        guard generation == mine else { return }
        stream = made
        do { try await made.startCapture() } catch {
            guard generation == mine else { return }   // what overtook it stopped this stream
            await stop(); throw error
        }
    }
    /// Lets go of the stream before waiting on ScreenCaptureKit, so a stop still waiting when a hold and resume start
    /// a new stream never clears that one.
    func stop() async {
        generation += 1
        guard let stream else { return }
        self.stream = nil
        try? await stream.stopCapture()
    }
    /// A stream of the main display's audio, its samples sent to `source`.
    private static func screenStream(for source: SCKSource) async throws -> any CaptureStream {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) else { throw NSError(domain: "hereby.sck.display", code: 1) }
        let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
        let config = SCStreamConfiguration()
        config.width = 2; config.height = 2; config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        config.capturesAudio = true; config.excludesCurrentProcessAudio = true; config.sampleRate = 48000; config.channelCount = 2
        let stream = SCStream(filter: filter, configuration: config, delegate: source)
        try stream.addStreamOutput(source, type: .screen, sampleHandlerQueue: .global(qos: .utility))
        try stream.addStreamOutput(source, type: .audio, sampleHandlerQueue: .global(qos: .userInitiated))
        return stream
    }
    nonisolated func stream(_ stream: SCStream, didStopWithError error: any Error) {
        FileHandle.standardError.write(Data("system_audio_io_stopped error=\(error)\n".utf8))
        let stopped = ObjectIdentifier(stream)
        Task { @MainActor in if let current = self.stream, ObjectIdentifier(current) == stopped { self.onRebuild?(.ioStopped) } }
    }
    nonisolated func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, buffer.isValid, let description = CMSampleBufferGetFormatDescription(buffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
              asbd.mBitsPerChannel == 32, asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0 else { return }
        let capacity = MemoryLayout<AudioBufferList>.size + max(0, Int(asbd.mChannelsPerFrame) - 1) * MemoryLayout<AudioBuffer>.size
        let list = UnsafeMutablePointer<AudioBufferList>.allocate(capacity: capacity / MemoryLayout<AudioBufferList>.size + 1)
        defer { list.deallocate() }
        var block: CMBlockBuffer?
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(buffer, bufferListSizeNeededOut: nil, bufferListOut: list, bufferListSize: capacity, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: UInt32(kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment), blockBufferOut: &block) == noErr else { return }
        let count = CMSampleBufferGetNumSamples(buffer); var mono = [Float](repeating: 0, count: count); var channels = 0
        for audio in UnsafeMutableAudioBufferListPointer(list) {
            guard let bytes = audio.mData else { continue }
            let n = Int(audio.mNumberChannels), samples = bytes.assumingMemoryBound(to: Float.self)
            guard Int(audio.mDataByteSize) >= count * n * 4 else { continue }
            for frame in 0..<count { for channel in 0..<n { mono[frame] += samples[frame * n + channel] } }; channels += n
        }
        guard channels > 0 else { return }
        for index in mono.indices { mono[index] /= Float(channels) }
        let pts = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
        let host = pts.isFinite && pts > 0 ? AudioConvertNanosToHostTime(UInt64(pts * 1e9)) : 0
        sink(AudioChunk(samples: mono, sampleRate: asbd.mSampleRate, at: clock.date(hostTime: host, fallbackDuration: Double(count) / asbd.mSampleRate), runID: runState.withLock { $0 }))
    }
}
