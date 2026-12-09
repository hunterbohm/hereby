import CoreAudio
import Foundation

/// The mics CoreAudio lists, for hereby-mic and the panel.
public enum MicDevices {
    public static let system = AudioObjectID(kAudioObjectSystemObject)

    public static func property<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                                   scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, initial: T) -> T? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    public static func objects(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                               scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    /// Every device with an input stream. Aggregates come and go whenever an app starts or stops audio, so they are
    /// left out of the mics that count.
    public static func connected() -> [Mic] {
        objects(system, kAudioHardwarePropertyDevices).compactMap { id in
            let transport = property(id, kAudioDevicePropertyTransportType, initial: UInt32(0)) ?? kAudioDeviceTransportTypeUnknown
            guard !objects(id, kAudioDevicePropertyStreams, scope: kAudioDevicePropertyScopeInput).isEmpty,
                  transport != kAudioDeviceTransportTypeAggregate, transport != kAudioDeviceTransportTypeAutoAggregate,
                  let name = property(id, kAudioObjectPropertyName, initial: "" as CFString) else { return nil }
            return Mic(id: id, name: name as String, kind: Mic.Kind(transport: transport))
        }
    }

    public static func defaultInput() -> AudioDeviceID {
        property(system, kAudioHardwarePropertyDefaultInputDevice, initial: AudioDeviceID(0)) ?? 0
    }
}
