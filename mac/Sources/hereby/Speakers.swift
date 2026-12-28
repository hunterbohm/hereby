import AVFoundation
import FluidAudio
import LMLCore

/// The other side of a call at 16 kHz, kept on disk only until its speakers are labeled. A gap in the tap is
/// written as silence so a second into the file stays a second after `start`. A WAV written by hand, because one made by
/// AVAudioFile can only be read once closed, and then takes no more: a held call is labeled, and may still come back.
actor ThemRecording {
    static let rate = 16_000.0
    let url: URL
    private(set) var start: Date?
    private var file: FileHandle?
    private var converter: AVAudioConverter?
    private var inputRate = 0.0
    private var frames = 0
    private var failed = false
    private let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: rate, channels: 1, interleaved: true)!
    init(url: URL) { self.url = url }

    func append(_ chunk: AudioChunk) {
        guard !failed, !chunk.samples.isEmpty, chunk.sampleRate > 0 else { return }
        do {
            if file == nil {
                try PrivateFiles.directory(url.deletingLastPathComponent())
                try PrivateFiles.write(header(), to: url)
                file = try FileHandle(forWritingTo: url)
                try file?.seekToEnd()
                start = chunk.at
            }
            // What the old converter still holds came before any gap, so it goes in before the silence.
            if chunk.sampleRate != inputRate, let converter { self.converter = nil; try write(converter.next(nil)) }
            let gap = chunk.at.timeIntervalSince(start!) - Double(frames) / Self.rate
            if gap > 0.5 { try silence(Int(gap * Self.rate)) }
            try write(convert(chunk))
        } catch {
            failed = true; file = nil
            FileHandle.standardError.write(Data("them_audio_failed\n".utf8))
        }
    }
    /// Makes what was heard so far a whole audio file, which more can still be added to, and returns its first sample's
    /// time, or nil when nothing usable was written.
    func save() -> Date? {
        guard !failed, let file else { return nil }
        do {
            if let converter { try write(converter.next(nil)) }
            converter = nil; inputRate = 0
            try file.seek(toOffset: 0); try file.write(contentsOf: header()); try file.seekToEnd()
        } catch { return nil }
        return frames > 0 ? start : nil
    }
    /// `save`, and closes the file, or deletes it when nothing usable was written.
    func finish() -> Date? {
        let start = save()
        try? file?.close(); file = nil
        if start == nil { delete() }
        return start
    }
    func delete() {
        try? file?.close(); file = nil; failed = true
        try? FileManager.default.removeItem(at: url)
    }

    private func convert(_ chunk: AudioChunk) throws -> AVAudioPCMBuffer {
        if chunk.sampleRate != inputRate {
            inputRate = chunk.sampleRate
            converter = AVAudioConverter(from: AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: inputRate, channels: 1, interleaved: false)!, to: format)
        }
        guard let converter, let input = AVAudioPCMBuffer(pcmFormat: converter.inputFormat, frameCapacity: AVAudioFrameCount(chunk.samples.count)) else {
            throw NSError(domain: "hereby.speakers.convert", code: 1)
        }
        input.frameLength = input.frameCapacity
        chunk.samples.withUnsafeBufferPointer { input.floatChannelData![0].update(from: $0.baseAddress!, count: $0.count) }
        return try converter.next(input)
    }
    private func silence(_ count: Int) throws {
        var left = count
        while left > 0 {
            let size = min(left, Int(Self.rate) * 10)
            try write(Data(count: size * 2)); left -= size
        }
    }
    private func write(_ buffer: AVAudioPCMBuffer) throws {
        guard buffer.frameLength > 0 else { return }
        try write(Data(bytes: buffer.int16ChannelData![0], count: Int(buffer.frameLength) * 2))
    }
    private func write(_ samples: Data) throws {
        try file?.write(contentsOf: samples)
        frames += samples.count / 2
    }
    /// A WAV header for the `frames` written so far: 16-bit mono at `rate`.
    private func header() -> Data {
        var data = Data()
        func add(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        func add(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        let size = UInt32(clamping: frames * 2), rate = UInt32(Self.rate)
        data += Data("RIFF".utf8); add(size + 36); data += Data("WAVEfmt ".utf8); add(UInt32(16)); add(UInt16(1)); add(UInt16(1))
        add(rate); add(rate * 2); add(UInt16(2)); add(UInt16(16)); data += Data("data".utf8); add(size)
        return data
    }
}

enum SpeakerLabeler {
    /// Splits the recording into speaker turns. `expected`, the calendar's count of other attendees, is passed as the
    /// speaker count: without it the clustering merges similar voices. An invitee who never speaks makes it split one
    /// voice in two, so groups that sound alike are merged after.
    static func label(_ url: URL, start: Date, expected: Int?) async throws -> SpeakerTurns {
        var config = OfflineDiarizerConfig()
        if let expected, expected >= 1 { config.clustering.numSpeakers = expected }
        let manager = OfflineDiarizerManager(config: config)
        try await manager.prepareModels()
        let result = try await manager.process(url)
        let same = SpeakerTurns.merged(result.speakerDatabase ?? [:])
        return SpeakerTurns(start: start, expected: expected, segments: result.segments.map {
            (speaker: same[$0.speakerId] ?? $0.speakerId, from: Double($0.startTimeSeconds), to: Double($0.endTimeSeconds))
        })
    }
}
