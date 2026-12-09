import CoreAudio
import Foundation
import Testing
@testable import LMLCore

private let epoch = Date(timeIntervalSince1970: 1_800_000_000)
private let selector = MicDeviceSelector(ownPID: 100, clients: MeetingClients())
private func meeting(_ devices: [UInt32]?, input: Bool = true, pid: Int32 = 4) -> ProcessRow {
    ProcessRow(bundle: "net.imput.helium.helper", input: input, pid: pid, inputDevices: devices)
}
private func granola(_ devices: [UInt32]) -> ProcessRow {
    ProcessRow(bundle: "com.granola.app.helper", input: true, pid: 5, inputDevices: devices)
}
private func snapshot(_ rows: [ProcessRow]) -> ProcessSnapshot { ProcessSnapshot(procs: rows, ts: epoch) }

struct MicDeviceTests {
    @Test func meetingOnSevenNeverSelectsDefaultThree() {
        let device = selector.eligible(snapshot([meeting([7]), granola([3])]), defaultInput: 3)
        #expect(device == 7)
        #expect(device != 3)
    }
    @Test func meetingOnDefaultSelectsDefault() {
        #expect(selector.eligible(snapshot([meeting([7, 3])]), defaultInput: 3) == 3)
    }
    @Test func granolaAloneSelectsItsDevice() {
        #expect(selector.eligible(snapshot([granola([7])]), defaultInput: 3) == 7)
        #expect(selector.eligible(snapshot([granola([7, 3])]), defaultInput: 3) == 3)
        #expect(selector.eligible(snapshot([granola([7, 3])]), defaultInput: 9) == 3)
    }
    @Test func ownPIDCannotOpenGateOrContributeDefaultDevice() {
        #expect(selector.eligible(snapshot([meeting([3], pid: 100)]), defaultInput: 3) == nil)
        #expect(selector.eligible(snapshot([meeting([3], pid: 100), meeting([7])]), defaultInput: 3) == 7)
        var ownGranola = granola([3]); ownGranola.pid = 100
        #expect(selector.eligible(snapshot([ownGranola]), defaultInput: 3) == nil)
    }
    @Test func defaultChangeKeepsMeetingDeviceAndRun() throws {
        let processes = snapshot([meeting([7])])
        var capture = MicCaptureState()
        #expect(capture.update(device: selector.eligible(processes, defaultInput: 7)) == true)
        let run = try #require(capture.runID)
        #expect(capture.update(device: selector.eligible(processes, defaultInput: 3)) == false)
        #expect(capture.device == 7)
        #expect(capture.runID == run)
    }
    @Test func lowestDeviceWinsRegardlessOfProcessAndDeviceOrder() {
        let rows = [meeting([9, 7]), meeting([5, 8], pid: 6), granola([3])]
        #expect(selector.eligible(snapshot(rows), defaultInput: 3) == 5)
        #expect(selector.eligible(snapshot(Array(rows.reversed())), defaultInput: 3) == 5)
    }
    @Test func defaultWinsOnlyWithinMeetingCandidates() {
        #expect(selector.eligible(snapshot([meeting([9, 7]), meeting([5], pid: 6), granola([3])]), defaultInput: 7) == 7)
    }
    @Test func noEligibleInputClosesGate() {
        for rows in [[], [meeting([7], input: false)], [meeting(nil)], [meeting([])], [meeting([0])],
                     [ProcessRow(bundle: "com.apple.CoreSpeech", input: true, pid: 8, inputDevices: [3])]] {
            #expect(selector.eligible(snapshot(rows), defaultInput: 3) == nil)
        }
        #expect(selector.eligible(snapshot([meeting([7])]), defaultInput: 0) == 7)
        #expect(selector.eligible(snapshot([meeting([]), granola([7])]), defaultInput: 3) == 7)
    }
    @Test func meetingMovesFromSevenToThreeStartsNewRunWithTrueTime() async throws {
        var capture = MicCaptureState()
        var segmenter = RunSegmenter()
        let writer = SessionWriter(sid: "20261013-190012-a3f1", startedAt: epoch, directory: nil)
        #expect(capture.update(device: selector.eligible(snapshot([meeting([7])]), defaultInput: 3)) == true)
        let first = try #require(capture.runID)
        #expect(segmenter.accept(at: epoch, duration: 1, source: first) == true)
        await writer.beginRun(at: epoch, channel: .me)
        let before = try #require(await writer.receive(Recognition(ch: .me, start: 0, end: 1,
            words: [Word(start: 0, end: 1, text: "before")], final: true, anchor: epoch)))
        await writer.endRun(channel: .me)
        #expect(capture.update(device: selector.eligible(snapshot([meeting([3])]), defaultInput: 3)) == true)
        let second = try #require(capture.runID)
        #expect(capture.device == 3)
        #expect(second != first)
        let nextTime = epoch.addingTimeInterval(1)
        #expect(segmenter.accept(at: nextTime, duration: 1, source: second) == true)
        #expect(segmenter.anchor == nextTime)
        await writer.beginRun(at: nextTime, channel: .me)
        let after = try #require(await writer.receive(Recognition(ch: .me, start: 0, end: 1,
            words: [Word(start: 0, end: 1, text: "after")], final: true, anchor: segmenter.anchor)))
        #expect(before.ts0 == epoch)
        #expect(after.ts0 == nextTime)
        #expect(after.seq == 2)
        #expect(await writer.snapshot(at: epoch.addingTimeInterval(2)).finals.map(\.text) == ["before", "after"])
    }
    @Test func configurationAndDeviceListChangesRestartSameDevice() throws {
        var capture = MicCaptureState()
        let processes = snapshot([meeting([7])])
        capture.update(device: selector.eligible(processes, defaultInput: 3))
        let first = try #require(capture.runID)
        #expect(capture.update(device: selector.eligible(processes, defaultInput: 3), restart: true) == true)
        let second = try #require(capture.runID)
        #expect(second != first)
        #expect(capture.device == 7)
        #expect(capture.update(device: selector.eligible(processes, defaultInput: 3), restart: true) == true)
        #expect(capture.runID != second)
        #expect(capture.device == 7)
    }
    @Test func lastClientReleaseClosesImmediatelyAndReopenStartsNewRun() throws {
        var capture = MicCaptureState()
        capture.update(device: selector.eligible(snapshot([meeting([7])]), defaultInput: 3))
        let first = try #require(capture.runID)
        #expect(capture.update(device: selector.eligible(snapshot([]), defaultInput: 3)) == true)
        #expect(capture.device == nil)
        #expect(capture.runID == nil)
        #expect(capture.update(device: nil, restart: true) == false)
        #expect(capture.update(device: selector.eligible(snapshot([meeting([7])]), defaultInput: 3)) == true)
        #expect(capture.runID != first)
    }

}

private let builtIn = Mic(id: 1, name: "MacBook Pro Microphone", kind: .builtIn)
private let airPods = Mic(id: 2, name: "Ari's AirPods Pro", kind: .bluetooth)
private let shure = Mic(id: 3, name: "Shure MV7+", kind: .external)
private let blackHole = Mic(id: 5, name: "BlackHole 2ch", kind: .virtual)
private let iPhone = Mic(id: 6, name: "Ari's iPhone Microphone", kind: .other)
private let all = [builtIn, airPods, shure]

struct MicOrderTests {
    @Test func withNoOrderAPluggedInMicComesFirstThenTheMacsOwnAndABluetoothHeadsetLast() {
        #expect(MicOrder.ranked([airPods, blackHole, iPhone, builtIn, shure], order: []) == [shure, builtIn, iPhone, airPods])
    }
    @Test func theOrderComesFirstAndTheRestFollowByKind() {
        let mics = [builtIn, airPods, blackHole, shure]
        #expect(MicOrder.ranked(mics, order: ["airpods"]) == [airPods, shure, builtIn])
        #expect(MicOrder.ranked(mics, order: ["Yeti", "MacBook", "BlackHole"]) == [builtIn, blackHole, shure, airPods])
        #expect(MicOrder.ranked(mics, order: ["Pro", "Shure"]) == [builtIn, airPods, shure], "one fragment can name two mics")
    }
    @Test func aNamedMicThatIsNotConnectedKeepsItsPlaceInTheList() {
        #expect(MicOrder.entries([builtIn, airPods], order: ["Shure MV7+", "airpods"])
                == [.absent("Shure MV7+"), .mic(airPods), .mic(builtIn)])
        #expect(MicOrder.entries([shure, builtIn], order: ["Yeti", "Shure", "Yeti", "Shure MV7+"])
                == [.absent("Yeti"), .mic(shure), .mic(builtIn)], "a name is listed once, and a fragment whose mic is listed is not missing")
        #expect(MicOrder.entries([], order: []) == [])
    }
    @Test func preferringAMicPutsItFirstAndDropsFragmentsThatNamedIt() {
        #expect(MicOrder.preferring("Shure MV7+", in: []) == ["Shure MV7+"])
        #expect(MicOrder.preferring("Shure MV7+", in: ["MacBook Pro Microphone", "shure", "Yeti"])
                == ["Shure MV7+", "MacBook Pro Microphone", "Yeti"])
        #expect(MicOrder.ranked(all, order: MicOrder.preferring(airPods.name, in: [])) == [airPods, shure, builtIn])
    }
    @Test func transportsMapToKinds() {
        #expect(Mic.Kind(transport: kAudioDeviceTransportTypeUSB) == .external)
        #expect(Mic.Kind(transport: kAudioDeviceTransportTypeBuiltIn) == .builtIn)
        #expect(Mic.Kind(transport: kAudioDeviceTransportTypeBluetoothLE) == .bluetooth)
        #expect(Mic.Kind(transport: kAudioDeviceTransportTypeVirtual) == .virtual)
        #expect(Mic.Kind(transport: kAudioDeviceTransportTypeContinuityCaptureWireless) == .other)
    }
}

struct MicKeeperTests {
    var keeper = MicKeeper(order: ["Shure", "AirPods", "MacBook Pro Microphone"], settle: 30)

    mutating func update(_ defaultInput: Mic, recording: Bool = false, at now: Double,
                         mics: [Mic] = all) -> MicKeeper.Action? {
        keeper.update(mics: mics, defaultInput: defaultInput.id, recording: recording, now: now)
    }

    @Test mutating func macOSTakingTheDefaultWhileNothingRecordsIsLeftAlone() {
        for second in 0..<100 {
            #expect(update(airPods, at: Double(second) * 60) == nil)
            #expect(update(shure, at: Double(second) * 60 + 1) == nil)
        }
    }

    @Test mutating func aMicPickedByHandStaysUntilTheDefaultRecords() {
        #expect(update(builtIn, at: 0) == nil)
        #expect(update(builtIn, at: 10, mics: all + [Mic(id: 4, name: "USB Headset", kind: .external)]) == nil)
        #expect(update(builtIn, recording: true, at: 20) == .move(to: shure))
    }

    @Test mutating func itMovesTheDefaultOncePerRecording() {
        #expect(update(airPods, recording: true, at: 0) == .move(to: shure))
        #expect(update(shure, at: 1) == nil)
        #expect(update(shure, recording: true, at: 2) == nil, "the meeting app followed the default")
        #expect(update(shure, at: 600) == nil)
        #expect(update(airPods, at: 700) == nil, "macOS took the default while nothing recorded")
        #expect(update(airPods, recording: true, at: 900) == .move(to: shure), "the next meeting is a new moment")
    }

    @Test mutating func itLeavesAnAppThatKeepsRecordingFromTheOldMic() {
        #expect(update(airPods, recording: true, at: 0) == .move(to: shure))
        #expect(update(shure, at: 1) == nil)
        #expect(update(shure, at: 2) == nil)
    }

    @Test mutating func whenMacOSTakesTheDefaultRightBackItStopsUntilAMicConnectsOrDisconnects() {
        #expect(update(airPods, recording: true, at: 0) == .move(to: shure))
        #expect(update(shure, at: 0.1) == nil)
        #expect(update(airPods, at: 1) == .stop)
        for second in 2..<100 {
            #expect(update(airPods, recording: second.isMultiple(of: 2), at: Double(second)) == nil)
        }
        #expect(update(airPods, at: 200, mics: [airPods, shure]) == nil, "the built-in mic went away")
        #expect(update(airPods, recording: true, at: 201, mics: [airPods, shure]) == .move(to: shure))
    }

    @Test mutating func unpluggingTheMicItMovedToRightAfterTheMoveDoesNotStopIt() {
        #expect(update(airPods, recording: true, at: 0) == .move(to: shure))
        #expect(update(airPods, at: 5, mics: [builtIn, airPods]) == nil)
        #expect(update(airPods, at: 6, mics: all) == nil)
        #expect(update(airPods, recording: true, at: 7, mics: all) == .move(to: shure))
    }

    @Test mutating func aMoveThatFailedDoesNotStopLaterMoves() {
        #expect(update(airPods, recording: true, at: 0) == .move(to: shure))
        keeper.moveFailed()
        #expect(update(airPods, at: 1) == nil, "the default never left AirPods, so this is not macOS taking it back")
        #expect(update(airPods, recording: true, at: 2) == .move(to: shure))
    }

    @Test mutating func aRetakeLongAfterTheMoveIsANewMoment() {
        #expect(update(airPods, recording: true, at: 0) == .move(to: shure))
        #expect(update(shure, recording: true, at: 1) == nil)
        #expect(update(airPods, recording: true, at: 31) == .move(to: shure))
    }

    @Test mutating func withNoMicInTheOrderConnectedItFallsBackToTheKindOrder() {
        #expect(update(iPhone, recording: true, at: 0, mics: [iPhone]) == nil, "the one mic connected is already the default")
        var unordered = MicKeeper(order: ["Yeti"])
        #expect(unordered.update(mics: [builtIn, airPods], defaultInput: airPods.id, recording: true, now: 0) == .move(to: builtIn))
    }

    @Test func withNoMicOrderItMovesABluetoothHeadsetsMicToTheMacsOwn() {
        var keeper = MicKeeper(order: [])
        #expect(keeper.update(mics: [builtIn, airPods], defaultInput: airPods.id, recording: true, now: 0) == .move(to: builtIn))
    }

    @Test mutating func aNewOrderAppliesAtTheNextRecordingEvenAfterItStopped() {
        #expect(update(airPods, recording: true, at: 0) == .move(to: shure))
        #expect(update(airPods, at: 1) == .stop)
        #expect(update(airPods, recording: true, at: 2) == nil)
        keeper.order = ["MacBook"]
        #expect(update(airPods, at: 3) == nil)
        #expect(update(airPods, recording: true, at: 4) == .move(to: builtIn))
    }
}
