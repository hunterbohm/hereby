import Foundation
import Synchronization
import Testing
@testable import LMLCore

@Suite struct LazyIdleTests {
    @Test func wakeSignalRemembersSignalBeforeWaitAndWakesParkedWaiterImmediately() async throws {
        let wake = WakeSignal()
        wake.signal()
        let start1 = Date()
        try await wake.wait(for: 10)
        #expect(Date().timeIntervalSince(start1) < 0.5)

        let start2 = Date()
        let signaler = Task {
            try? await Task.sleep(for: .milliseconds(40))
            wake.signal()
        }
        try await wake.wait(for: 10)
        await signaler.value
        #expect(Date().timeIntervalSince(start2) < 1.0)
    }

    @Test func wakeSignalExpiresNormallyAndPropagatesCancellation() async throws {
        let wake = WakeSignal()
        let start = Date()
        try await wake.wait(for: 0.05)
        #expect(Date().timeIntervalSince(start) >= 0.03)

        let task = Task {
            try await wake.wait(for: 10)
        }
        try await Task.sleep(for: .milliseconds(30))
        task.cancel()
        await #expect(throws: CancellationError.self) {
            try await task.value
        }
    }

    @Test func controlServerWakesOnConnectAndRearmsForNextConnection() async throws {
        let root = URL(fileURLWithPath: "/tmp/lml-cw-\(UUID().uuidString.prefix(8))")
        try PrivateFiles.directory(root)
        defer { try? FileManager.default.removeItem(at: root) }

        let wake = WakeSignal()
        let fires = Mutex(0)
        let server = try ControlServer(root: root) {
            fires.withLock { $0 += 1 }
            wake.signal()
        }

        for expected in 1...2 {
            let client = Task { try await ControlClient.request(ControlCommand(action: .ping), root: root, timeout: 3) }
            try await wake.wait(for: 3)
            let conn = try await server.acceptCommand()
            #expect(conn?.command.action == .ping)
            try conn?.reply("pong \(expected)")
            // Draining to nil re-arms the read source for the next connection.
            #expect(try await server.acceptCommand() == nil)
            #expect(try await client.value == "pong \(expected)")
        }
        #expect(fires.withLock { $0 } >= 2)
    }

    @Test func delayedDeinitOfOldControlServerNeverUnlinksReplacementSocket() async throws {
        let root = URL(fileURLWithPath: "/tmp/lml-cr-\(UUID().uuidString.prefix(8))")
        try PrivateFiles.directory(root)
        defer { try? FileManager.default.removeItem(at: root) }

        let entered = WakeSignal()
        let release = DispatchSemaphore(value: 0)
        var old: ControlServer? = try ControlServer(root: root) {
            entered.signal()
            release.wait()
        }
        // Trigger readability so the utility-queue handler retains `old` past release.
        let trigger = Task { try? await ControlClient.request(ControlCommand(action: .ping), root: root, timeout: 0.2) }
        try await entered.wait(for: 2)

        // Close old server (as Runtime defer does) and drop reference while callback still holds `self`.
        old?.close()
        old = nil

        // Replacement server binds the same socket path.
        let replacement = try ControlServer(root: root)
        defer { replacement.close() }

        // Release old callback so old server's deinit runs AFTER replacement is bound.
        release.signal()
        _ = await trigger.value
        try await Task.sleep(for: .milliseconds(50))

        // Replacement socket must still exist and answer pings.
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("control.sock").path))
        let ping = Task { try await ControlClient.request(ControlCommand(action: .ping), root: root, timeout: 2) }
        try await Task.sleep(for: .milliseconds(30))
        let conn = try await replacement.acceptCommand()
        #expect(conn?.command.action == .ping)
        try conn?.reply("pong 42")
        #expect(try await ping.value == "pong 42")

        // Also verify inode guard protects a replacement even if an old server wasn't explicitly closed before deinit.
        let entered2 = WakeSignal()
        let release2 = DispatchSemaphore(value: 0)
        var unclosed: ControlServer? = try ControlServer(root: root) {
            entered2.signal()
            release2.wait()
        }
        let trigger2 = Task { try? await ControlClient.request(ControlCommand(action: .ping), root: root, timeout: 0.2) }
        try await entered2.wait(for: 2)
        #expect(unclosed != nil)
        unclosed = nil
        let replacement2 = try ControlServer(root: root)
        defer { replacement2.close() }
        release2.signal()
        _ = await trigger2.value
        try await Task.sleep(for: .milliseconds(50))
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("control.sock").path))
    }

    @Test func outboxNextDelaySleepsUntilHeartbeatWhenIdleAndWakesForPendingWork() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lml-outbox-delay-\(UUID().uuidString)")
        let paths = SessionPaths(root: root, test: true)
        try PrivateFiles.directory(paths.root)
        try PrivateFiles.directory(paths.sessions)
        defer { try? FileManager.default.removeItem(at: root) }

        final class OkRunner: ProcessRunner, Sendable {
            func run(_ command: ProcessCommand) async throws -> ProcessOutput {
                ProcessOutput(status: 0, stdout: Data("{}".utf8))
            }
            func cancel() async {}
        }

        let mini = Mini(host: "mini-test", root: "/tmp/lml-mini")
        let outbox = Outbox(paths: paths, mini: mini, runner: OkRunner(), interval: 30)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        // Before first heartbeat, heartbeat is immediately due (clamped to >= 1 s).
        #expect(await outbox.nextDelay(at: t0, hasHeartbeat: true) == 1)

        // After a successful heartbeat with no sessions, nextDelay relaxes to full 60 s heartbeat interval.
        _ = try await outbox.tick(at: t0, heartbeat: Heartbeat(at: t0, appVersion: "test", snapshot: RecorderSnapshot()))
        #expect(await outbox.nextDelay(at: t0, hasHeartbeat: true) == Outbox.heartbeatInterval)
        #expect(await outbox.nextDelay(at: t0.addingTimeInterval(25), hasHeartbeat: true) == 35)

        // A newly closed session shortens nextDelay back to 1 s immediately.
        let sid = "20261206-000001-abcd"
        let dir = paths.session(sid)
        try PrivateFiles.directory(dir)
        var meta = SessionMeta(sid: sid, started_at: t0, test: true, kind: .call)
        meta.state = .closed
        meta.ended_at = t0
        try PrivateFiles.write(meta, to: dir.appendingPathComponent("meta.json"))
        #expect(await outbox.nextDelay(at: t0.addingTimeInterval(5), hasHeartbeat: true) == 1)
    }

    @Test func fileStampDetectsMissingAndModifiedFiles() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lml-stamp-\(UUID().uuidString)")
        try PrivateFiles.directory(dir)
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appendingPathComponent("schedule.json")
        #expect(Outbox.fileStamp(url) == nil)
        try PrivateFiles.write(["a": 1], to: url)
        let first = Outbox.fileStamp(url)
        #expect(first != nil)
        #expect(Outbox.fileStamp(url) == first)
        try PrivateFiles.write(["a": 2, "b": 3], to: url)
        let second = Outbox.fileStamp(url)
        #expect(second != nil)
        #expect(second != first)
    }
}
