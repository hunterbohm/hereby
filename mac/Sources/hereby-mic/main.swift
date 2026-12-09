import CoreAudio
import Foundation
import LMLCore

// Moves the system default input to the first mic in Hereby's order when the default input starts recording: the mics
// `mic_order` names, then the rest by kind (MicOrder.ranked). MicKeeper says why it waits for that moment and when it
// stops. The settings file is reread before each decision, so a change from the panel applies at the next call.
// Usage: hereby-mic, hereby-mic --list (connected mics in that order, * on the default input), or hereby-mic --pick.

let system = MicDevices.system

func log(_ message: String) { print("\(ISO8601DateFormatter().string(from: Date())) \(message)") }

/// `mic_order` from the settings file. A file that doesn't parse keeps `fallback` and says why once.
var reported: String?
@MainActor func loadOrder(fallback: [String]) -> [String] {
    do {
        reported = nil
        return try Settings.load(Settings.url())?.micOrder ?? []
    } catch {
        let message = "\(error)"
        if reported != message { FileHandle.standardError.write(Data("hereby-mic: \(message)\n".utf8)) }
        reported = message
        return fallback
    }
}

let arguments = Array(CommandLine.arguments.dropFirst())
if arguments == ["--list"] || arguments == ["--pick"] {
    let ranked = MicOrder.ranked(MicDevices.connected(), order: loadOrder(fallback: []))
    if arguments == ["--pick"] {
        guard let first = ranked.first else { print("none"); exit(1) }
        print(first.name)
        exit(0)
    }
    let current = MicDevices.defaultInput()
    for mic in ranked { print((mic.id == current ? "* " : "  ") + mic.name) }
    exit(0)
}
guard arguments.isEmpty else {
    FileHandle.standardError.write(Data("usage: hereby-mic | --list | --pick\n".utf8))
    exit(2)
}
setvbuf(stdout, nil, _IOLBF, 0)
var keeper = MicKeeper(order: loadOrder(fallback: []))
var watched = Set<AudioObjectID>()

@MainActor func listen(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                       scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) {
    var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    AudioObjectAddPropertyListenerBlock(object, &address, DispatchQueue.main) { _, _ in MainActor.assumeIsolated { check() } }
}

// Recording is read per process, because a device's own running flag is also set by playback on a mic with a speaker.
@MainActor func check() {
    keeper.order = loadOrder(fallback: keeper.order)
    let mics = MicDevices.connected()
    let current = MicDevices.defaultInput()
    let processes = MicDevices.objects(system, kAudioHardwarePropertyProcessObjectList)
    for process in processes where watched.insert(process).inserted {
        listen(process, kAudioProcessPropertyIsRunningInput)
        listen(process, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeInput)
    }
    let recording = processes.contains { process in
        (MicDevices.property(process, kAudioProcessPropertyIsRunningInput, initial: UInt32(0)) ?? 0) != 0
            && MicDevices.objects(process, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeInput).contains(current)
    }
    switch keeper.update(mics: mics, defaultInput: current, recording: recording, now: ProcessInfo.processInfo.systemUptime) {
    case nil: return
    case .stop:
        let name = mics.first { $0.id == current }?.name ?? "another mic"
        log("the default input moved to \(name) right after it was set, so it stays there until a mic connects or disconnects or mic_order changes")
    case .move(let target):
        var id = target.id
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let status = AudioObjectSetPropertyData(system, &address, 0, nil, UInt32(MemoryLayout<AudioDeviceID>.size), &id)
        if status != noErr { keeper.moveFailed() }
        log(status == noErr ? "default input -> \(target.name)" : "could not select \(target.name): \(status)")
    }
}

check()
for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyProcessObjectList] {
    listen(system, selector)
}
dispatchMain()
