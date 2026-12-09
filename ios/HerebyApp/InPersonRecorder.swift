@preconcurrency import AVFoundation
import Foundation
import HerebyCore
@preconcurrency import Speech

enum TranscriptAvailability: Equatable, Sendable {
    case listening
    /// Speech recognition is off for Hereby in Settings.
    case refused
    /// This device cannot transcribe on its own, and Hereby never sends audio to a server to do it.
    case unsupported
}

enum RecorderEvent: Sendable {
    /// The room's loudness, 0 to 1, a few times a second.
    case level(Double)
    /// The line still being spoken. Empty when there is none.
    case partial(String)
    case line(SessionLine)
    case transcript(TranscriptAvailability)
    /// The system took the microphone: a phone call, another app, a changed audio route.
    case interrupted
    /// Writing captured audio to disk failed (for example, storage full).
    case writeFailed(String)
}

enum RecorderFailure: Error, Equatable {
    case microphoneRefused
    case noMicrophone
    case couldNotStart(String)
}

/// What the recording screen drives. The real one records; the demo one plays a script.
protocol RecordingEngine: AnyObject, Sendable {
    func start(writingTo url: URL, onEvent: @escaping @MainActor @Sendable (RecorderEvent) -> Void) async throws
    func pause()
    func resume() throws
    func stop() async
}

/// Records the room to a crash-safe Linear PCM `.caf` file and transcribes it on the device as it goes.
///
/// Audio arrives on the engine's tap thread, recognition results on Speech's queue, and commands from the main actor,
/// so every mutable field sits behind `lock`. Times are counted in audio frames written, which leaves pauses out and
/// lines a transcript up with its audio.
final class InPersonRecorder: RecordingEngine, @unchecked Sendable {
    private let lock = NSLock()
    private let engine = AVAudioEngine()
    private var emit: (@MainActor @Sendable (RecorderEvent) -> Void)?
    private var observers: [NSObjectProtocol] = []

    private var file: AVAudioFile?
    private var converter: AVAudioConverter?
    private var framesWritten: AVAudioFramePosition = 0
    private var lastLevelAt: TimeInterval = 0
    private var running = false

    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    /// Rises with every recognition task, so a late result from an ended task is told apart and dropped.
    private var generation = 0
    private var latest: (text: String, start: TimeInterval, end: TimeInterval)?
    private var taskBegan: TimeInterval = 0
    private var failuresInARow = 0
    private var silence: DispatchWorkItem?
    private var finishTimeout: DispatchWorkItem?
    private var finishWaiter: CheckedContinuation<Void, Never>?
    private let speechQueue = DispatchQueue(label: "sh.hereby.ios.speech")

    /// A pause this long ends a line.
    private static let lineGap: TimeInterval = 1.6
    /// A line that runs this long without a pause is cut, so one never grows without end.
    private static let longestLine: TimeInterval = 40
    /// How long `stop()` waits for on-device speech recognition to finalize buffered audio after `endAudio()`.
    private static let stopFlushTimeout: TimeInterval = 1.5

    func start(writingTo url: URL, onEvent: @escaping @MainActor @Sendable (RecorderEvent) -> Void) async throws {
        guard await AVAudioApplication.requestRecordPermission() else { throw RecorderFailure.microphoneRefused }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothHFP])
            try session.setActive(true)
        } catch {
            throw RecorderFailure.couldNotStart(error.localizedDescription)
        }
        let format = engine.inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw RecorderFailure.noMicrophone }
        do {
            // 16 kHz 16-bit mono Linear PCM in Core Audio Format (.caf): readable and playable even if iOS kills
            // the app abruptly without closing the file (~1.9 MB/min).
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 16_000.0,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
            ]
            let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32,
                                       interleaved: false)
            lock.withLock {
                self.file = file
                emit = onEvent
                running = true
            }
            try startEngine()
        } catch {
            lock.withLock { file = nil; running = false }
            throw RecorderFailure.couldNotStart(error.localizedDescription)
        }
        observeTheSystem()
        // Not awaited: asking for speech recognition can wait on the owner, and the recording's clock starts when this
        // returns, so it must return the moment audio is flowing.
        Task { await self.startTranscribing() }
    }

    func pause() {
        engine.pause()
        speechQueue.async { self.endTask(restart: false) }
    }

    func resume() throws {
        try AVAudioSession.sharedInstance().setActive(true)
        try startEngine()
        lock.withLock { running = true }
        speechQueue.async { self.beginTask() }
    }

    func stop() async {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        await withCheckedContinuation { done in
            speechQueue.async {
                self.flushAndStopTask(done)
            }
        }
        // Drain any `.line` / `.partial` events dispatched on the main queue before `stop()` returns.
        await MainActor.run {}
        lock.withLock {
            running = false
            file?.close()
            file = nil
            recognizer = nil
        }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    // MARK: Audio

    /// Installs the tap at the microphone's current format, which changes when headphones or a car connect.
    private func startEngine() throws {
        let input = engine.inputNode
        input.removeTap(onBus: 0)
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw RecorderFailure.noMicrophone }
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in
            self?.consume(buffer)
        }
        engine.prepare()
        try engine.start()
    }

    private func consume(_ buffer: AVAudioPCMBuffer) {
        enum Outcome {
            case ok(SFSpeechAudioBufferRecognitionRequest?, Double?)
            case writeFailed(String)
            case ignore
        }
        let outcome: Outcome = lock.withLock {
            guard running, let file else { return .ignore }
            if let written = matching(buffer, to: file.processingFormat) {
                do {
                    try file.write(from: written)
                    framesWritten += AVAudioFramePosition(written.frameLength)
                } catch {
                    running = false
                    return .writeFailed(error.localizedDescription)
                }
            }
            let now = ProcessInfo.processInfo.systemUptime
            guard now - lastLevelAt > 0.08 else { return .ok(self.request, nil) }
            lastLevelAt = now
            return .ok(self.request, Self.level(of: buffer))
        }
        switch outcome {
        case .ignore:
            break
        case .writeFailed(let reason):
            pause()
            send(.writeFailed("Audio couldn't be written to storage (\(reason)). Free space and resume or stop."))
        case .ok(let request, let level):
            request?.append(buffer)
            if let level { send(.level(level)) }
        }
    }

    /// The file keeps the format it was opened with. After a route change the microphone may not, so convert.
    private func matching(_ buffer: AVAudioPCMBuffer, to format: AVAudioFormat) -> AVAudioPCMBuffer? {
        if buffer.format == format { return buffer }
        if converter?.inputFormat != buffer.format { converter = AVAudioConverter(from: buffer.format, to: format) }
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * format.sampleRate / buffer.format.sampleRate) + 64
        guard let converter, let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        var fed = false
        var failure: NSError?
        converter.convert(to: out, error: &failure) { _, status in
            if fed {
                status.pointee = .noDataNow
                return nil
            }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        return failure == nil && out.frameLength > 0 ? out : nil
    }

    private static func level(of buffer: AVAudioPCMBuffer) -> Double {
        guard let samples = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return 0 }
        var sum: Float = 0
        for index in 0..<Int(buffer.frameLength) { sum += samples[index] * samples[index] }
        let decibels = 10 * log10(max(sum / Float(buffer.frameLength), 1e-9))
        return Double(min(1, max(0, (decibels + 50) / 40)))
    }

    private var audioTime: TimeInterval {
        lock.withLock {
            guard let file else { return 0 }
            return Double(framesWritten) / file.processingFormat.sampleRate
        }
    }

    private func observeTheSystem() {
        let center = NotificationCenter.default
        let interrupted = center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            if raw.flatMap(AVAudioSession.InterruptionType.init) == .began { self?.systemTookTheMicrophone() }
        }
        let rerouted = center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            self?.systemTookTheMicrophone()
        }
        observers = [interrupted, rerouted]
    }

    private func systemTookTheMicrophone() {
        guard lock.withLock({ running }) else { return }
        pause()
        send(.interrupted)
    }

    // MARK: Transcript

    private func startTranscribing() async {
        let status = await withCheckedContinuation { answer in
            SFSpeechRecognizer.requestAuthorization { answer.resume(returning: $0) }
        }
        guard status == .authorized else { return send(.transcript(.refused)) }
        guard let recognizer = SFSpeechRecognizer(locale: .current) ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US")),
              recognizer.isAvailable, recognizer.supportsOnDeviceRecognition else { return send(.transcript(.unsupported)) }
        lock.withLock { self.recognizer = recognizer }
        send(.transcript(.listening))
        speechQueue.async { self.beginTask() }
    }

    /// Runs on `speechQueue`, as does everything below.
    private func beginTask() {
        guard let recognizer = lock.withLock({ running ? self.recognizer : nil }), engine.isRunning else { return }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = true
        request.addsPunctuation = true
        let offset = audioTime
        generation += 1
        let mine = generation
        taskBegan = ProcessInfo.processInfo.systemUptime
        latest = nil
        lock.withLock { self.request = request }
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let heard = result.map { result in
                let segments = result.bestTranscription.segments
                return (text: result.bestTranscription.formattedString,
                        start: offset + (segments.first?.timestamp ?? 0),
                        end: offset + (segments.last.map { $0.timestamp + $0.duration } ?? 0))
            }
            let failed = error != nil
            let ended = failed || result?.isFinal == true
            guard let self else { return }
            speechQueue.async { self.heard(heard, ended: ended, failed: failed, generation: mine) }
        }
    }

    private func heard(_ result: (text: String, start: TimeInterval, end: TimeInterval)?, ended: Bool, failed: Bool,
                       generation mine: Int) {
        guard mine == generation else { return }
        let stopping = finishWaiter != nil
        if let result, !result.text.isEmpty {
            latest = result
            failuresInARow = 0
            send(.partial(result.text))
            if !stopping {
                silence?.cancel()
                if result.end - result.start > Self.longestLine {
                    return endTask(restart: true)
                }
                let gap = DispatchWorkItem { [weak self] in
                    guard let self, mine == self.generation else { return }
                    self.endTask(restart: true)
                }
                silence = gap
                speechQueue.asyncAfter(deadline: .now() + Self.lineGap, execute: gap)
            }
        }
        guard ended else { return }
        if stopping {
            return completeStopFlush(cancelTask: false)
        }
        // A task that ends after a quiet minute is normal. One that dies the moment it starts is a recognizer that
        // does not work here, and three of those in a row is enough to stop asking.
        if failed, latest == nil, ProcessInfo.processInfo.systemUptime - taskBegan < 1 { failuresInARow += 1 }
        if failuresInARow >= 3 {
            endTask(restart: false)
            lock.withLock { recognizer = nil }
            return send(.transcript(.unsupported))
        }
        endTask(restart: true)
    }

    /// Tells the recognizer no more audio is coming and waits briefly for its final result so Stop never drops the
    /// last sentence buffered in the recognizer.
    private func flushAndStopTask(_ done: CheckedContinuation<Void, Never>) {
        silence?.cancel()
        silence = nil
        let finished = lock.withLock {
            let request = self.request
            self.request = nil
            return request
        }
        finished?.endAudio()
        guard task != nil else {
            finishWaiter = done
            return completeStopFlush(cancelTask: false)
        }
        finishWaiter = done
        let mine = generation
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, mine == self.generation, self.finishWaiter != nil else { return }
            self.completeStopFlush(cancelTask: true)
        }
        finishTimeout = timeout
        speechQueue.asyncAfter(deadline: .now() + Self.stopFlushTimeout, execute: timeout)
    }

    private func completeStopFlush(cancelTask: Bool) {
        finishTimeout?.cancel()
        finishTimeout = nil
        generation += 1
        if cancelTask { task?.cancel() }
        task = nil
        if let latest {
            send(.line(SessionLine(t0: latest.start, t1: max(latest.end, latest.start), text: latest.text)))
            self.latest = nil
        }
        send(.partial(""))
        let waiter = finishWaiter
        finishWaiter = nil
        waiter?.resume()
    }

    /// Closes the current line and, while recording goes on, starts listening for the next.
    private func endTask(restart: Bool) {
        silence?.cancel()
        silence = nil
        generation += 1
        let finished = lock.withLock {
            let request = self.request
            self.request = nil
            return request
        }
        finished?.endAudio()
        task?.cancel()
        task = nil
        if let latest {
            send(.line(SessionLine(t0: latest.start, t1: max(latest.end, latest.start), text: latest.text)))
            self.latest = nil
        }
        send(.partial(""))
        if restart { beginTask() }
    }

    private func send(_ event: RecorderEvent) {
        guard let emit = lock.withLock({ self.emit }) else { return }
        DispatchQueue.main.async { MainActor.assumeIsolated { emit(event) } }
    }
}
