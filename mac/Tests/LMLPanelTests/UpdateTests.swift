import Foundation
import Testing
import LMLCore
import LMLPanel
import LMLPanelFakes

private let newer = ReleaseVersion(2, 14, 0)

@MainActor
private func store(_ snapshot: RecorderSnapshot = RecorderSnapshot(), updates: FakeUpdates? = FakeUpdates(),
                   autoUpdate: Bool = false) -> PanelStore {
    PanelStore(snapshot: snapshot, actions: FakeRecorder(snapshot), clock: { at("13:00") }, updates: updates,
               updatePoll: .zero, autoUpdate: autoUpdate, openURL: { _ in })
}

@MainActor
struct UpdatePanelTests {
    @Test func aNewerReleaseShowsTheQuietRow() async {
        let store = store()
        #expect(store.update == nil)
        await store.checkForUpdate()
        #expect(store.update == .available(newer))
    }

    @Test func noNewerReleaseOrNoCloneShowsNothing() async {
        let none = store(updates: FakeUpdates(newer: nil))
        await none.checkForUpdate()
        #expect(none.update == nil)
        let unstamped = store(updates: nil)
        await unstamped.checkForUpdate()
        await unstamped.startUpdate()
        #expect(unstamped.update == nil)
    }

    @Test func aCallRefusesWithTheReasonAndClosingThePanelClearsIt() async {
        for snapshot in [RecorderSnapshot(phase: .recording, sid: "20261026-150000-440d"), RecorderSnapshot(phase: .paused),
                         RecorderSnapshot(phase: .armed)] {
            let updates = FakeUpdates()
            let store = store(snapshot, updates: updates)
            await store.checkForUpdate()
            await store.startUpdate()
            #expect(store.update == .refused(newer, .inCall))
            #expect(updates.starts.map(\.inCall) == [true])
            store.panelClosed()
            #expect(store.update == .available(newer))
        }
    }

    @Test func aHeldCallCountsAsACall() async {
        var held = RecorderSnapshot(phase: .ended, sid: "20261026-150000-440d")
        held.heldUntil = at("13:05")
        let updates = FakeUpdates()
        let store = store(held, updates: updates)
        await store.checkForUpdate()
        await store.startUpdate()
        #expect(store.update == .refused(newer, .inCall))
    }

    @Test func theCloneRefusalsShowTheirOwnLine() async {
        for refusal in [UpdateRefusal.uncommitted, .notOnTag, .noCheckout, .running] {
            let updates = FakeUpdates()
            updates.refuse(refusal)
            let store = store(updates: updates)
            await store.checkForUpdate()
            await store.startUpdate()
            #expect(store.update == .refused(newer, refusal))
            #expect(updates.starts.map(\.inCall) == [false])
            #expect(!PanelCopy.updateRefusal(refusal).isEmpty)
        }
    }

    @Test func aFailedJobShowsTheLogPath() async {
        let updates = FakeUpdates()
        updates.progress(.running, .running, .failed)
        let store = store(updates: updates)
        await store.checkForUpdate()
        await store.startUpdate()
        #expect(store.update == .failed(newer, log: updates.logPath))
        // A later check for the same release keeps the failure on screen.
        await store.checkForUpdate()
        #expect(store.update == .failed(newer, log: updates.logPath))
    }

    @Test func aJobThatCouldNotStartShowsTheLogPath() async {
        let updates = FakeUpdates()
        updates.failStart()
        let store = store(updates: updates)
        await store.checkForUpdate()
        await store.startUpdate()
        #expect(store.update == .failed(newer, log: updates.logPath))
    }

    @Test func whileUpdatingTheRowShowsProgressAndChecksWait() async {
        let updates = FakeUpdates()
        let store = store(updates: updates)
        await store.checkForUpdate()
        let running = Task { await store.startUpdate() }
        while store.update != .updating(newer) { await Task.yield() }
        updates.set(newer: nil)
        await store.checkForUpdate()
        #expect(store.update == .updating(newer))
        updates.progress(.succeeded)
        await running.value
        #expect(store.update == nil)
    }
}

@MainActor
struct UnattendedUpdateTests {
    private let call = RecorderSnapshot(phase: .recording, sid: "20261026-150000-440d")

    @Test func anIdleMacInstallsWithNoClick() async {
        let updates = FakeUpdates()
        updates.progress(.running, .succeeded)
        let store = store(updates: updates, autoUpdate: true)
        await store.checkForUpdate()
        #expect(updates.starts.map(\.version) == [newer])
        #expect(updates.starts.map(\.inCall) == [false])
        #expect(store.update == nil)
    }

    @Test func aCallDefersTheInstallUntilItEnds() async {
        for during in [call, RecorderSnapshot(phase: .paused), RecorderSnapshot(phase: .armed), held()] {
            let updates = FakeUpdates()
            updates.progress(.succeeded)
            let store = store(during, updates: updates, autoUpdate: true)
            await store.checkForUpdate()
            #expect(store.update == .available(newer))
            // The hourly check during the call waits too, and so does a call that changes phase.
            await store.checkForUpdate()
            store.update(call)
            #expect(updates.starts.isEmpty)
            store.update(RecorderSnapshot(phase: .ended, sid: call.sid))
            for _ in 0..<200 where store.update != nil { await Task.yield() }
            #expect(store.update == nil)
            #expect(updates.starts.map(\.inCall) == [false])
        }
    }

    @Test func theOffSwitchLeavesTheLink() async {
        let updates = FakeUpdates()
        let store = store(call, updates: updates, autoUpdate: false)
        await store.checkForUpdate()
        store.update(RecorderSnapshot())
        await store.checkForUpdate()
        for _ in 0..<20 { await Task.yield() }
        #expect(store.update == .available(newer))
        #expect(updates.starts.isEmpty)
    }

    @Test func aSourceBuildStaysManual() async {
        let updates = FakeUpdates()
        updates.allowUnattended(false)
        let store = store(updates: updates, autoUpdate: true)
        await store.checkForUpdate()
        #expect(store.update == .available(newer))
        #expect(updates.starts.isEmpty)
    }

    @Test func aFailedInstallFallsBackToTheManualRow() async {
        let updates = FakeUpdates()
        updates.progress(.running, .failed)
        let store = store(updates: updates, autoUpdate: true)
        await store.checkForUpdate()
        #expect(store.update == .failed(newer, log: updates.logPath))
        // Neither the next check nor a call ending tries it again by itself.
        await store.checkForUpdate()
        store.update(call)
        store.update(RecorderSnapshot())
        for _ in 0..<20 { await Task.yield() }
        #expect(store.update == .failed(newer, log: updates.logPath))
        #expect(updates.starts.count == 1)
        // Try again is still a click away.
        updates.progress(.succeeded)
        await store.startUpdate()
        #expect(updates.starts.count == 2)
        #expect(store.update == nil)
    }

    @Test func aFailureIsNotRetriedWhenTheFeedDropsAndReoffersIt() async {
        let updates = FakeUpdates()
        updates.failStart()
        let store = store(updates: updates, autoUpdate: true)
        await store.checkForUpdate()
        #expect(store.update == .failed(newer, log: updates.logPath))
        updates.set(newer: nil)
        await store.checkForUpdate()
        updates.set(newer: newer)
        await store.checkForUpdate()
        #expect(store.update == .available(newer))
        #expect(updates.starts.count == 1)
    }

    @Test func afterAFailedJobRestartsTheAppTheLinkWaitsForAClick() async {
        // The updater recorded the attempt, so the next launch may not start it unattended.
        let updates = FakeUpdates()
        updates.allowUnattended(false)
        let relaunched = store(updates: updates, autoUpdate: true)
        await relaunched.checkForUpdate()
        #expect(relaunched.update == .available(newer))
        #expect(updates.starts.isEmpty)
    }

    @Test func aJobThatCouldNotStartShowsTheFailedRow() async {
        let updates = FakeUpdates()
        updates.failStart()
        let store = store(updates: updates, autoUpdate: true)
        await store.checkForUpdate()
        #expect(store.update == .failed(newer, log: updates.logPath))
    }

    private func held() -> RecorderSnapshot {
        var held = RecorderSnapshot(phase: .ended, sid: "20261026-150000-440d")
        held.heldUntil = at("13:05")
        return held
    }
}
