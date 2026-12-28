import Foundation
import Testing
@testable import ImportCore

private actor FakeTranscriber: AudioTranscriber {
    var calls = 0
    var result: Result<[Utterance], Error>
    init(_ result: Result<[Utterance], Error>) { self.result = result }
    func transcribe(_ plan: AudioPlan) async throws -> [Utterance] { calls += 1; return try result.get() }
    func set(_ result: Result<[Utterance], Error>) { self.result = result }
}

private actor FakeRunner: CommandRunner {
    struct Call: Equatable { var remote: [String]; var stdin: Data }
    var calls: [Call] = []
    var script: [String: [Int32]] = [:]
    var shortAck = false
    func respond(_ command: String, _ statuses: [Int32]) { script[command] = statuses }
    func acknowledgeShort(_ value: Bool) { shortAck = value }
    func run(_ remote: [String], stdin: Data) async throws -> CommandResult {
        calls.append(Call(remote: remote, stdin: stdin))
        let command = remote[0] + (remote.count > 2 && remote[0] == "live-meeting-receive" ? " " + remote[2] : "")
        let status = script[command]?.isEmpty == false ? script[command]!.removeFirst() : 0
        return CommandResult(status: status, stdout: Data(#"{"size": \#(stdin.count - (shortAck ? 1 : 0))}"#.utf8))
    }
}

private struct Failure: Error {}

private let speech = [Utterance(speaker: .me, words: [Word(start: 1, end: 2, text: " Hello.")]),
                      Utterance(speaker: .them, words: [Word(start: 2.5, end: 3, text: " Hi.")])]
private let plan = AudioPlan.tracks(URL(fileURLWithPath: "/dev/null"), [.me, .them])

private func recording(_ id: String = "notes:A", content: Recording.Content = .audio(plan), source: SessionSource = .phone) -> Recording {
    Recording(id: id, source: source, title: "Call", startedAt: epoch, duration: 60, content: content)
}
private func importer(_ root: ImportRoot, _ transcriber: FakeTranscriber, runner: FakeRunner? = nil, now: Date = epoch.addingTimeInterval(7200)) throws -> Importer {
    try Importer(root: root, transcriber: transcriber, pusher: runner.map { Pusher(runner: $0) }, now: now)
}

struct ImporterTests {
    @Test func importsEachRecordingOnceAsAClosedSession() async throws {
        let root = ImportRoot(try temporaryDirectory()), transcriber = FakeTranscriber(.success(speech))
        let first = try await importer(root, transcriber).run(recording())
        #expect(first.outcome == .imported && first.rows == 2)
        let sid = try #require(first.sid)
        let directory = root.session(sid)
        let meta = try JSON.decoder().decode(SessionMeta.self, from: Data(contentsOf: directory.appendingPathComponent("meta.json")))
        #expect(meta.state == .closed && meta.source == .phone && meta.asr == SessionBuilder.speechASR)
        let transcript = try String(contentsOf: directory.appendingPathComponent("transcript.jsonl"), encoding: .utf8)
        #expect(transcript.hasSuffix("\n"))
        #expect(transcript.split(separator: "\n").count == 2)

        let second = try await importer(root, transcriber).run(recording())
        #expect(second.outcome == .skipped && second.sid == sid)
        #expect(await transcriber.calls == 1)
    }

    @Test func prefersApplesTranscript() async throws {
        let root = ImportRoot(try temporaryDirectory()), transcriber = FakeTranscriber(.success([]))
        let outcome = try await importer(root, transcriber).run(recording(content: .transcript(speech)))
        #expect(outcome.outcome == .imported && outcome.rows == 2)
        #expect(await transcriber.calls == 0)
        let meta = try JSON.decoder().decode(SessionMeta.self, from: Data(contentsOf: root.session(outcome.sid!).appendingPathComponent("meta.json")))
        #expect(meta.asr == SessionBuilder.appleASR)
    }

    @Test func waitsForApplesTranscriptThenTranscribesOnDevice() async throws {
        let root = ImportRoot(try temporaryDirectory()), transcriber = FakeTranscriber(.success(speech))
        let early = try await importer(root, transcriber, now: epoch.addingTimeInterval(60 + 60)).run(recording())
        #expect(early.outcome == .pending && early.reason == "waiting for Apple transcript")
        #expect(await transcriber.calls == 0)
        let file = try await importer(root, transcriber, now: epoch.addingTimeInterval(120)).run(recording("file:sha256:x", source: .file))
        #expect(file.outcome == .imported)
        let late = try await importer(root, transcriber).run(recording())
        #expect(late.outcome == .imported)
    }

    @Test func missingAudioStaysPending() async throws {
        let root = ImportRoot(try temporaryDirectory())
        let outcome = try await importer(root, FakeTranscriber(.success(speech))).run(recording(content: .notDownloaded))
        #expect(outcome.outcome == .pending && outcome.reason == "audio not downloaded")
        #expect(!FileManager.default.fileExists(atPath: root.ledger.path))
    }

    @Test func silenceIsRecordedSoItIsNotRetried() async throws {
        let root = ImportRoot(try temporaryDirectory()), transcriber = FakeTranscriber(.success([]))
        let outcome = try await importer(root, transcriber).run(recording())
        #expect(outcome.outcome == .skipped && outcome.reason == "no speech")
        #expect(!FileManager.default.fileExists(atPath: root.sessions.path))
        _ = try await importer(root, transcriber).run(recording())
        #expect(await transcriber.calls == 1)
    }

    @Test func failedTranscriptionIsRetriedNextRun() async throws {
        let root = ImportRoot(try temporaryDirectory()), transcriber = FakeTranscriber(.failure(Failure()))
        #expect(try await importer(root, transcriber).run(recording()).outcome == .failed)
        await transcriber.set(.success(speech))
        #expect(try await importer(root, transcriber).run(recording()).outcome == .imported)
    }

    @Test func pushSendsTranscriptThenMetaThenDoneAndStopsOnceDone() async throws {
        let root = ImportRoot(try temporaryDirectory()), runner = FakeRunner()
        let written = try await importer(root, FakeTranscriber(.success(speech))).run(recording())
        let sid = try #require(written.sid)
        let expectedTranscript = try Data(contentsOf: root.session(sid).appendingPathComponent("transcript.jsonl"))
        let expectedMeta = try Data(contentsOf: root.session(sid).appendingPathComponent("meta.json"))
        let outcome = try await importer(root, FakeTranscriber(.success(speech)), runner: runner).run(recording())
        #expect(outcome.outcome == .done)
        #expect(outcome.sid == sid)
        let calls = await runner.calls
        #expect(calls.map(\.remote) == [
            ["live-meeting-receive", sid, "transcript.jsonl", "0"],
            ["live-meeting-receive", sid, "meta.json", "0"],
            ["live-meeting-done", sid, String(expectedTranscript.count)],
        ])
        #expect(calls[0].stdin == expectedTranscript)
        #expect(calls[1].stdin == expectedMeta)
        #expect(calls[2].stdin.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: root.session(sid).path))
        let again = try await importer(root, FakeTranscriber(.success(speech)), runner: runner).run(recording())
        #expect(again.outcome == .skipped)
        #expect(await runner.calls.count == 3)
    }

    @Test func forgottenSessionIsNeverSignaled() async throws {
        let root = ImportRoot(try temporaryDirectory()), runner = FakeRunner()
        await runner.respond("live-meeting-receive transcript.jsonl", [4])
        let outcome = try await importer(root, FakeTranscriber(.success(speech)), runner: runner).run(recording())
        #expect(outcome.outcome == .skipped && outcome.reason == "forgotten on the mini")
        #expect(await runner.calls.count == 1)
        _ = try await importer(root, FakeTranscriber(.success(speech)), runner: runner).run(recording())
        #expect(await runner.calls.count == 1)
    }

    @Test func staleDoneResendsOnTheNextRun() async throws {
        let root = ImportRoot(try temporaryDirectory()), runner = FakeRunner()
        await runner.respond("live-meeting-done", [3])
        let first = try await importer(root, FakeTranscriber(.success(speech)), runner: runner).run(recording())
        #expect(first.outcome == .failed)
        let second = try await importer(root, FakeTranscriber(.success(speech)), runner: runner).run(recording())
        #expect(second.outcome == .done)
        #expect(await runner.calls.map { $0.remote[0] } == ["live-meeting-receive", "live-meeting-receive", "live-meeting-done",
                                                             "live-meeting-receive", "live-meeting-receive", "live-meeting-done"])
    }

    @Test func pushFailureKeepsTheSessionForTheNextRun() async throws {
        let root = ImportRoot(try temporaryDirectory()), runner = FakeRunner(), transcriber = FakeTranscriber(.success(speech))
        await runner.respond("live-meeting-receive meta.json", [255])
        let first = try await importer(root, transcriber, runner: runner).run(recording())
        #expect(first.outcome == .failed)
        let backlog = try await importer(root, transcriber, runner: runner).pushBacklog(excluding: [])
        #expect(backlog.map(\.outcome) == [.done])
        #expect(await transcriber.calls == 1)
    }

    @Test func shortAcknowledgementIsAFailureAndIsRetried() async throws {
        let root = ImportRoot(try temporaryDirectory()), runner = FakeRunner()
        await runner.acknowledgeShort(true)
        let first = try await importer(root, FakeTranscriber(.success(speech)), runner: runner).run(recording())
        #expect(first.outcome == .failed && first.reason?.contains("acknowledged") == true)
        #expect(await runner.calls.count == 1)
        await runner.acknowledgeShort(false)
        #expect(try await importer(root, FakeTranscriber(.success(speech)), runner: runner).run(recording()).outcome == .done)
    }

    @Test func forgottenAtDoneStopsRetrying() async throws {
        let root = ImportRoot(try temporaryDirectory()), runner = FakeRunner()
        await runner.respond("live-meeting-done", [4])
        let outcome = try await importer(root, FakeTranscriber(.success(speech)), runner: runner).run(recording())
        #expect(outcome.outcome == .skipped && outcome.state == .forgotten)
        _ = try await importer(root, FakeTranscriber(.success(speech)), runner: runner).run(recording())
        #expect(await runner.calls.count == 3)
    }

    @Test func deletedLocalSessionIsRebuiltUnderTheSameID() async throws {
        let root = ImportRoot(try temporaryDirectory()), transcriber = FakeTranscriber(.success(speech))
        let first = try await importer(root, transcriber).run(recording())
        try FileManager.default.removeItem(at: root.session(first.sid!))
        let second = try await importer(root, transcriber).run(recording())
        #expect(second.outcome == .imported && second.sid == first.sid)
        #expect(FileManager.default.fileExists(atPath: root.session(first.sid!).appendingPathComponent("meta.json").path))
        #expect(await transcriber.calls == 2)
    }

    @Test func sessionFilesAreDeletedOnceDoneButTheRecordingStaysSkipped() async throws {
        let root = ImportRoot(try temporaryDirectory()), runner = FakeRunner(), transcriber = FakeTranscriber(.success(speech))
        let outcome = try await importer(root, transcriber, runner: runner).run(recording())
        #expect(outcome.outcome == .done)
        #expect(!FileManager.default.fileExists(atPath: root.session(try #require(outcome.sid)).path))
        let again = try await importer(root, transcriber, runner: runner).run(recording())
        #expect(again.outcome == .skipped && again.state == .done && again.sid == outcome.sid)
        #expect(await transcriber.calls == 1)
        #expect(await runner.calls.count == 3)
    }

    @Test func sessionFilesAreDeletedOnceForgottenButTheRecordingStaysSkipped() async throws {
        let root = ImportRoot(try temporaryDirectory()), runner = FakeRunner(), transcriber = FakeTranscriber(.success(speech))
        await runner.respond("live-meeting-receive transcript.jsonl", [4])
        let outcome = try await importer(root, transcriber, runner: runner).run(recording())
        #expect(outcome.state == .forgotten)
        #expect(!FileManager.default.fileExists(atPath: root.session(try #require(outcome.sid)).path))
        let again = try await importer(root, transcriber, runner: runner).run(recording())
        #expect(again.outcome == .skipped && again.reason == "forgotten on the mini")
        #expect(await transcriber.calls == 1)
        #expect(await runner.calls.count == 1)
    }

    @Test func emptySessionLeavesNoFilesAndIsSkippedNextRun() async throws {
        let root = ImportRoot(try temporaryDirectory()), transcriber = FakeTranscriber(.success([]))
        let outcome = try await importer(root, transcriber).run(recording())
        #expect(outcome.state == .empty)
        let sid = try #require(outcome.sid)
        // A copy left by an older version, or a run stopped before its delete, is cleared by the next run.
        try PrivateFiles.directory(root.session(sid))
        try PrivateFiles.write(Data("{}".utf8), to: root.session(sid).appendingPathComponent("meta.json"))
        let again = try await importer(root, transcriber).run(recording())
        #expect(again.outcome == .skipped && again.reason == "no speech")
        #expect(!FileManager.default.fileExists(atPath: root.session(sid).path))
        #expect(await transcriber.calls == 1)
    }

    @Test func missingSessionFilesWithFailedTranscriptionLeaveNoLedgerEntry() async throws {
        let root = ImportRoot(try temporaryDirectory()), transcriber = FakeTranscriber(.success(speech))
        let first = try await importer(root, transcriber).run(recording("file:sha256:x", source: .file))
        try FileManager.default.removeItem(at: root.session(try #require(first.sid)))
        await transcriber.set(.failure(Failure()))
        let retry = try importer(root, transcriber)
        let second = await retry.run(recording("file:sha256:x", source: .file))
        #expect(second.outcome == .failed && second.state == nil && !second.isImported)
        #expect(await retry.entry("file:sha256:x") == nil)
        await transcriber.set(.success(speech))
        #expect(try await importer(root, transcriber).run(recording("file:sha256:x", source: .file)).outcome == .imported)
    }

    @Test func backlogWithMissingSessionFilesIsPendingWithoutPushing() async throws {
        let root = ImportRoot(try temporaryDirectory()), runner = FakeRunner()
        let first = try await importer(root, FakeTranscriber(.success(speech))).run(recording())
        try FileManager.default.removeItem(at: root.session(try #require(first.sid)))
        let backlog = try await importer(root, FakeTranscriber(.success(speech)), runner: runner).pushBacklog(excluding: [])
        #expect(backlog.map(\.outcome) == [.pending])
        #expect(backlog.first?.reason == "session files missing" && backlog.first?.sid == first.sid)
        #expect(await runner.calls.isEmpty)
    }

    @Test func ledgerAccountsForSilentAndForgottenRecordingsSoInboxFilesMove() async throws {
        let root = ImportRoot(try temporaryDirectory())
        let silent = try await importer(root, FakeTranscriber(.success([]))).run(recording("file:sha256:silent", source: .file))
        #expect(silent.isImported)
        let failed = try await importer(root, FakeTranscriber(.failure(Failure()))).run(recording("file:sha256:broken", source: .file))
        #expect(!failed.isImported)
    }

    @Test func withoutPushNothingIsSent() async throws {
        let root = ImportRoot(try temporaryDirectory())
        let importer = try importer(root, FakeTranscriber(.success(speech)))
        #expect(await importer.run(recording()).outcome == .imported)
        #expect(await importer.pushBacklog(excluding: []).isEmpty)
        #expect(await importer.entry("notes:A")?.state == .written)
    }

    @Test func sshRunnerStreamsLargeInputAndReportsTheExitStatus() async throws {
        let script = try temporaryDirectory().appendingPathComponent("fake-ssh")
        try ("#!/bin/sh\n" + #"n=$(wc -c | tr -d " ")"# + "\n" + #"printf '{"size": %s}' "$n""# + "\nexit 3\n").write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let payload = Data(repeating: 0x61, count: 5_000_000)
        let result = try await SSHRunner(controlPath: URL(fileURLWithPath: "/tmp/unused"), host: "mini", executable: script).run(["live-meeting-receive"], stdin: payload)
        #expect(result.status == 3)
        #expect(String(decoding: result.stdout, as: UTF8.self) == #"{"size": 5000000}"#)
    }

    @Test func sshRunnerGivesUpOnAStalledConnection() async throws {
        let script = try temporaryDirectory().appendingPathComponent("stalled-ssh")
        try "#!/bin/sh\nexec sleep 30\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let started = Date()
        await #expect(throws: PushError.timeout(seconds: 0.5)) {
            try await SSHRunner(controlPath: URL(fileURLWithPath: "/tmp/unused"), host: "mini", executable: script, timeout: 0.5).run(["live-meeting-done"], stdin: Data())
        }
        #expect(Date().timeIntervalSince(started) < 10)
    }

    @Test func sshCarriesTheContractCommandToTheSettingsHost() {
        let arguments = SSHRunner(controlPath: URL(fileURLWithPath: "/tmp/x y/ssh-mini"), host: "studio").arguments(["live-meeting-done", "20260921-141320-abcd", "12"])
        #expect(arguments.suffix(2) == ["studio", "live-meeting-done 20260921-141320-abcd 12"])
        #expect(arguments.contains("BatchMode=yes"))
        #expect(arguments.contains("ControlPath=\"/tmp/x y/ssh-mini\""))
    }

    @Test func aLongHostStillGetsASocketPathThatSshCanOpen() {
        let root = "/Users/a-twenty-letter-name/Library/Application Support/Hereby/imports/"
        let hosts = ["mini", "studio.tail0a1b2c.ts.net", "someone@studio-in-the-office.tail0a1b2c.ts.net", "someone@studio-in-the-office.tail0a1b2d.ts.net"]
        let names = hosts.map { Mini(host: $0).controlName }
        #expect(names.allSatisfy { (root + $0).utf8.count <= 86 })
        #expect(names.first == "ssh-mini" && Set(names).count == hosts.count)
        // A short host that looks like a hash never shares the socket of the host with that hash.
        #expect(Mini(host: "1a2b3c4d").controlName != "ssh-1a2b3c4d")
    }
}
