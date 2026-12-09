import AVFoundation
import Foundation
import Testing
@testable import HerebyCore

@Suite struct LocalRecordingStoreTests {
    private let directory = temporaryDirectory()
    private let start = Date(timeIntervalSince1970: 1_796_000_000)

    @Test func aRecordingSurvivesReopeningTheStore() throws {
        let store = try LocalRecordingStore(directory: directory)
        var recording = try begin(store, title: "Coffee with Dana", startedAt: start)
        recording.notes = "- deposit is 25%"
        recording.marks = [SessionMark(t: 12, at: Timestamp.utc(start.addingTimeInterval(12)), note: "")]
        recording.lines = [SessionLine(t0: 1, t1: 3, text: "Hello.")]
        recording.duration = 95
        recording.endedAt = start.addingTimeInterval(100)
        recording.sync = .synced
        try store.save(recording)
        #expect(try LocalRecordingStore(directory: directory).recordings == [recording])
    }

    @Test func recordingsListNewestFirst() throws {
        let store = try LocalRecordingStore(directory: directory)
        let older = try begin(store, title: "Older", startedAt: start)
        let newer = try begin(store, title: "Newer", startedAt: start.addingTimeInterval(3600))
        #expect(store.recordings.map(\.id) == [newer.id, older.id])
        #expect(try LocalRecordingStore(directory: directory).recordings.map(\.title) == ["Newer", "Older"])
    }

    @Test func aCrashMidRecordingKeepsWhatWasSavedAndQueuesIt() throws {
        let crashed = try LocalRecordingStore(directory: directory)
        let id = try begin(crashed, title: "Cut short", startedAt: start).id
        try crashed.update(id) { $0.duration = 42; $0.notes = "- half a thought" }
        let reopened = try LocalRecordingStore(directory: directory)
        let recovered = try #require(reopened.recording(id))
        #expect(recovered.sync == .pendingSync)
        #expect(recovered.endedAt == start.addingTimeInterval(42))
        #expect(recovered.notes == "- half a thought")
        #expect(reopened.retryQueue().map(\.id) == [id])
    }

    @Test func aFullDiskAfterACrashStillOpensTheStoreAndSettlesInMemory() throws {
        let crashed = try LocalRecordingStore(directory: directory)
        let id = try begin(crashed, title: "Cut short", startedAt: start).id
        try crashed.update(id) { $0.duration = 42 }
        let files = FileManager.default
        try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
        defer { try? files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path) }
        let reopened = try LocalRecordingStore(directory: directory)
        #expect(reopened.recording(id)?.sync == .pendingSync)
        #expect(reopened.recording(id)?.endedAt == start.addingTimeInterval(42))
        #expect(reopened.retryQueue().map(\.id) == [id])
    }

    @Test func unclosedLinearPCMCafAudioRemainsReadableAfterAbruptExit() throws {
        let store = try LocalRecordingStore(directory: directory)
        let id = try begin(store, title: "Killed mid-call", startedAt: start).id
        let liveURL = store.audioURL(for: id)
        #expect(liveURL.pathExtension == "caf")
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16_000.0,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096))
        buffer.frameLength = 4096
        let writer = try AVAudioFile(forWriting: liveURL, settings: settings, commonFormat: format.commonFormat, interleaved: false)
        for _ in 0..<8 { try writer.write(from: buffer) }
        // Snapshot the unclosed file exactly as an abrupt kill leaves it on disk.
        let crashedCopy = directory.appendingPathComponent("crashed.caf")
        try FileManager.default.copyItem(at: liveURL, to: crashedCopy)
        writer.close()
        let reader = try AVAudioFile(forReading: crashedCopy)
        #expect(reader.length == 4096 * 8)
    }

    @Test func anUploadThatNeverAnsweredGoesBackInTheQueue() throws {
        let store = try LocalRecordingStore(directory: directory)
        let id = try begin(store, title: "Mid upload", startedAt: start).id
        try store.update(id) { $0.sync = .syncing; $0.endedAt = start.addingTimeInterval(10) }
        #expect(store.retryQueue().isEmpty)
        #expect(try LocalRecordingStore(directory: directory).retryQueue().map(\.id) == [id])
    }

    @Test func theRetryQueueIsWhatStillOwesAnUploadOldestFirst() throws {
        let store = try LocalRecordingStore(directory: directory)
        let states: [LocalRecording.SyncState] = [.failed("offline"), .synced, .pendingSync, .recording, .syncing]
        let ids = try states.enumerated().map { index, state in
            let id = try begin(store, title: "r\(index)", startedAt: start.addingTimeInterval(Double(index))).id
            try store.update(id) { $0.sync = state }
            return id
        }
        #expect(store.retryQueue().map(\.id) == [ids[0], ids[2]])
        #expect(store.retryQueue().map(\.sync) == [.failed("offline"), .pendingSync])
    }

    @Test func aFailedUploadKeepsItsReasonAndCanSucceedLater() throws {
        let store = try LocalRecordingStore(directory: directory)
        let id = try begin(store, title: "Flaky", startedAt: start).id
        try store.update(id) { $0.sync = .failed("No connection") }
        let reopened = try LocalRecordingStore(directory: directory)
        #expect(reopened.recording(id)?.sync == .failed("No connection"))
        try reopened.update(id) { $0.sync = .synced }
        #expect(try LocalRecordingStore(directory: directory).retryQueue().isEmpty)
    }

    @Test func deletingRemovesTheRecordingAndItsAudioAndCanRepeat() throws {
        let store = try LocalRecordingStore(directory: directory)
        let id = try begin(store, title: "Gone", startedAt: start).id
        try Data("audio".utf8).write(to: store.audioURL(for: id))
        #expect(store.existingAudioURL(for: id) == store.audioURL(for: id))
        try store.delete(id)
        try store.delete(id)
        #expect(store.existingAudioURL(for: id) == nil && store.recordings.isEmpty)
        #expect(try LocalRecordingStore(directory: directory).recordings.isEmpty)
    }

    @Test func aFileThatIsNotARecordingIsLeftAloneAndTheRestStillLoad() throws {
        let store = try LocalRecordingStore(directory: directory)
        try begin(store, title: "Good", startedAt: start)
        let stray = directory.appendingPathComponent("stray.json")
        try Data("{".utf8).write(to: stray)
        #expect(try LocalRecordingStore(directory: directory).recordings.map(\.title) == ["Good"])
        #expect(FileManager.default.fileExists(atPath: stray.path))
    }
}

/// A new recording, saved as `RecorderSession` saves one when the microphone starts.
@discardableResult
private func begin(_ store: LocalRecordingStore, title: String, startedAt: Date) throws -> LocalRecording {
    let fresh = LocalRecording(title: title, startedAt: startedAt)
    try store.save(fresh)
    return fresh
}

@Suite struct KeychainStoreTests {
    @Test func aPairingIsSavedReadAndForgotten() throws {
        let keychain = InMemoryKeychainStore()
        #expect(try Pairing.load(from: keychain) == nil)
        try Vector.pairing.save(to: keychain)
        #expect(try Pairing.load(from: keychain) == Vector.pairing)
        try Pairing.forget(in: keychain)
        try Pairing.forget(in: keychain)
        #expect(try Pairing.load(from: keychain) == nil)
    }

    @Test func aPairingThatNoLongerReadsCountsAsUnpaired() throws {
        let keychain = InMemoryKeychainStore()
        try keychain.write(Data("old format".utf8), for: "pairing")
        #expect(try Pairing.load(from: keychain) == nil)
    }
}
