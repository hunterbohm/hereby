import Foundation
import Testing
import LMLCore
@testable import LMLPanel
import LMLPanelFakes

private let builtIn = Mic(id: 1, name: "MacBook Pro Microphone", kind: .builtIn)
private let airPods = Mic(id: 2, name: "AirPods Pro", kind: .bluetooth)
private let shure = Mic(id: 3, name: "Shure MV7+", kind: .external)
private let blackHole = Mic(id: 4, name: "BlackHole 2ch", kind: .virtual)

@MainActor
private func picker(settings text: String?, connected: [Mic] = [airPods, blackHole, builtIn, shure]) throws -> (PanelStore, HomeView, URL) {
    let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("hereby-mics-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let file = root.appendingPathComponent("settings.toml")
    if let text { try text.write(to: file, atomically: true, encoding: .utf8) }
    let snapshot = RecorderSnapshot(feed: FeedBuilder.feed(at: at("14:00")))
    let store = PanelStore(snapshot: snapshot, actions: FakeRecorder(snapshot), clock: { at("14:00") },
                           mics: MicSettings(connected: { connected }, settings: { file }), openURL: { _ in })
    guard case .idle(let content) = store.screen else { preconditionFailure("expected idle screen") }
    return (store, HomeView(mode: .idle(content), store: store), file)
}

@MainActor private func listed(_ home: HomeView) -> [MicOrder.Entry] {
    home.rows.compactMap { row in if case .mic(let entry, _) = row { entry } else { nil } }
}

struct MicPickerTests {
    @MainActor @Test func theMicRowOpensToTheConnectedMicsInTheOrderHerebyUses() throws {
        let (store, home, _) = try picker(settings: nil)
        #expect(home.rows.contains(.group(.mic, count: 3)))
        home.activate(.group(.mic, count: 3))
        #expect(home.rows.filter { if case .mic = $0 { true } else { false } }
                == [.mic(.mic(shure), place: 1), .mic(.mic(builtIn), place: 2), .mic(.mic(airPods), place: 3)])
        #expect(store.homeOpened == [.mic])
    }

    @MainActor @Test func choosingAMicPutsItFirstAndSavesTheOrderWithoutTouchingTheRestOfTheFile() throws {
        let (store, home, file) = try picker(settings: "# mine\nretention_days = 7\nmic_order = [\"Yeti\"]\n")
        home.activate(.mic(.mic(builtIn), place: 3))
        #expect(store.mics == [builtIn, shure, airPods])
        #expect(try String(contentsOf: file, encoding: .utf8)
                == "# mine\nretention_days = 7\nmic_order = [\"MacBook Pro Microphone\", \"Yeti\"]\n")
        home.activate(.mic(.mic(airPods), place: 4))
        #expect(store.mics == [airPods, builtIn, shure])
        #expect(try Settings.load(file)?.micOrder == ["AirPods Pro", "MacBook Pro Microphone", "Yeti"])
        #expect(store.micProblem == nil)
    }

    @MainActor @Test func choosingTheMicThatIsFirstOnlyByKindSavesItSoAPluggedInMicCannotTakeItsPlace() throws {
        let (store, home, file) = try picker(settings: nil)
        home.activate(.mic(.mic(shure), place: 1))
        #expect(try Settings.load(file)?.micOrder == ["Shure MV7+"])
        #expect(store.micSaved(shure))
        let saved = try String(contentsOf: file, encoding: .utf8)
        home.activate(.mic(.mic(shure), place: 1))
        #expect(try String(contentsOf: file, encoding: .utf8) == saved, "a second click writes nothing")
    }

    @MainActor @Test func aFirstMicTheFileNamesByAFragmentIsAlreadyKeptSoAClickLeavesTheFileAlone() throws {
        let written = "mic_order = [\"shure\", \"airpods\"]  # by hand\n"
        let (store, home, file) = try picker(settings: written)
        #expect(store.micSaved(shure))
        home.activate(.mic(.mic(shure), place: 1))
        #expect(try String(contentsOf: file, encoding: .utf8) == written)
    }

    @MainActor @Test func aNamedMicThatIsUnpluggedKeepsItsPlaceAndTheNextOneDownIsUsed() throws {
        let (store, home, file) = try picker(settings: "mic_order = [\"Shure MV7+\", \"AirPods\"]\n", connected: [builtIn, airPods])
        #expect(store.mics.first == airPods)
        home.activate(.group(.mic, count: 3))
        #expect(listed(home) == [.absent("Shure MV7+"), .mic(airPods), .mic(builtIn)])
        home.activate(.mic(.absent("Shure MV7+"), place: 1))
        #expect(try Settings.load(file)?.micOrder == ["Shure MV7+", "AirPods"], "a click on a mic that is not connected changes nothing")
    }

    @MainActor @Test func forgettingAnUnpluggedMicDropsOnlyItsNameFromTheFile() throws {
        let (store, home, file) = try picker(settings: "# mine\nmic_order = [\"Yeti\", \"Shure\"]\nretention_days = 7\n")
        store.forgetMic("Yeti")
        #expect(try String(contentsOf: file, encoding: .utf8) == "# mine\nmic_order = [\"Shure\"]\nretention_days = 7\n")
        home.activate(.group(.mic, count: 3))
        #expect(listed(home) == [.mic(shure), .mic(builtIn), .mic(airPods)])
        #expect(store.micProblem == nil)
    }

    @MainActor @Test func oneMicOrNoneIsALineToReadWithNothingToOpen() throws {
        for connected in [[builtIn], [blackHole], []] {
            let (store, home, _) = try picker(settings: nil, connected: connected)
            let row = HomeRow.group(.mic, count: connected == [builtIn] ? 1 : 0)
            #expect(home.rows.contains(row), "the row stays, so a Mac with no mic says so")
            home.activate(row)
            #expect(store.homeOpened == nil)
            #expect(listed(home).isEmpty)
            #expect(store.mics == (connected == [builtIn] ? [builtIn] : []))
        }
    }

    @MainActor @Test func aLoneUnpluggedMicOpensSoItCanBeSeenAndForgotten() throws {
        let (store, home, file) = try picker(settings: "mic_order = [\"Yeti\"]\n", connected: [])
        #expect(store.canOrderMics, "one line, but a mic that is not connected can only be forgotten from the open list")
        home.activate(.group(.mic, count: 1))
        #expect(home.rows.contains(.mic(.absent("Yeti"), place: 1)))
        store.homeSelection = .mic(.absent("Yeti"))
        store.forgetMic("Yeti")
        #expect(store.homeSelection == nil, "the forgotten line is not left selected")
        #expect(store.micEntries.isEmpty)
        #expect(!store.canOrderMics)
        #expect(try Settings.load(file)?.micOrder == [])
    }

    @MainActor @Test func aPanelWithNoMicSettingsHasNoMicRow() throws {
        let snapshot = RecorderSnapshot(feed: FeedBuilder.feed(at: at("14:00")))
        let store = PanelStore(snapshot: snapshot, actions: FakeRecorder(snapshot), clock: { at("14:00") }, openURL: { _ in })
        guard case .idle(let content) = store.screen else { preconditionFailure("expected idle screen") }
        #expect(!HomeView(mode: .idle(content), store: store).rows.contains { if case .group(.mic, _) = $0 { true } else { false } })
    }

    @MainActor @Test func aSettingsFileThatDoesNotParseIsNamedNeverOverwrittenAndOffersNoOrder() throws {
        let broken = "mic_order = [\"Yeti\"\n"
        let (store, home, file) = try picker(settings: broken)
        #expect(store.micProblem == .unreadable(file))
        #expect(PanelCopy.micProblem(.unreadable(file)) == "settings.toml has an error")
        home.activate(.group(.mic, count: 3))
        #expect(listed(home).isEmpty, "hereby-mic keeps the last order it read, which the panel can't show")
        store.preferMic(builtIn)
        #expect(try String(contentsOf: file, encoding: .utf8) == broken)
        #expect(store.micProblem == .unreadable(file))
    }

    @MainActor @Test func anOrderThatCannotBeWrittenSaysSoAndStaysAsItWas() throws {
        let (store, home, file) = try picker(settings: "mic_order = [\"Shure\"]\n")
        let folder = file.deletingLastPathComponent().path
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder) }
        home.activate(.group(.mic, count: 3))
        home.activate(.mic(.mic(airPods), place: 3))
        #expect(store.micProblem == .unsaved)
        #expect(listed(home) == [.mic(shure), .mic(builtIn), .mic(airPods)])
    }

    @Test func onlyABluetoothHeadsetAndAnUnpluggedMicCarryANote() {
        #expect(PanelCopy.micDetail(.mic(airPods)) == "Lowers sound quality")
        #expect(PanelCopy.micDetail(.absent("Yeti")) == "Not connected")
        #expect(PanelCopy.micDetail(.mic(shure)) == nil)
        #expect(PanelCopy.micDetail(.mic(builtIn)) == nil)
    }
}
