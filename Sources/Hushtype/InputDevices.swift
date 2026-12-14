import CoreAudio
import Foundation

/// The microphones on this Mac, and which one a dictation should use.
///
/// By default ("Automatic") Hushtype records from the system's input, except when that's a
/// Bluetooth headset such as AirPods and the Mac has its own microphone. Recording from a Bluetooth
/// mic switches the headset into its call mode, which turns music into low-quality mono and takes
/// a moment to start, so the Mac's microphone is used instead and the headset keeps playing as it
/// was.
enum InputDevices {
    struct Device: Identifiable, Equatable {
        let id: AudioDeviceID
        /// Stable across reconnects and restarts, so it's what Settings stores.
        let uid: String
        let name: String
        let transport: UInt32

        var isBluetooth: Bool {
            transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
        }

        var isBuiltIn: Bool { transport == kAudioDeviceTransportTypeBuiltIn }
    }

    /// What Settings stores for the microphone choice.
    enum Choice: Equatable {
        /// The system input, but the Mac's own mic instead of a Bluetooth headset.
        case automatic
        /// Always the system input, as chosen in System Settings › Sound.
        case system
        /// A particular microphone, by UID. Falls back to automatic while it's unplugged.
        case device(String)

        init(stored: String) {
            switch stored {
            case "", "auto": self = .automatic
            case "system": self = .system
            default: self = .device(stored)
            }
        }

        var stored: String {
            switch self {
            case .automatic: return "auto"
            case .system: return "system"
            case .device(let uid): return uid
            }
        }
    }

    /// Every device that can record, in the order Core Audio lists them.
    static func all() -> [Device] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr,
              size > 0 else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr
        else { return [] }
        return ids.compactMap { id in
            guard hasInput(id), let uid = string(of: id, kAudioDevicePropertyDeviceUID) else { return nil }
            let name = string(of: id, kAudioObjectPropertyName) ?? "Microphone"
            // Hidden aggregate devices that apps make for themselves aren't microphones to pick.
            if uid.hasPrefix("CADefaultDeviceAggregate") { return nil }
            let transport: UInt32 = property(of: id, kAudioDevicePropertyTransportType) ?? 0
            return Device(id: id, uid: uid, name: name, transport: transport)
        }
    }

    static func systemDefault() -> AudioDeviceID? {
        let device: AudioDeviceID? = property(of: AudioObjectID(kAudioObjectSystemObject),
                                              kAudioHardwarePropertyDefaultInputDevice)
        return device.flatMap { $0 == kAudioObjectUnknown ? nil : $0 }
    }

    /// The device to record from for `choice`, or nil to follow the system input without
    /// binding to a device (the most robust path, used whenever nothing calls for another mic).
    static func resolve(_ choice: Choice) -> Device? {
        switch choice {
        case .system:
            return nil
        case .device(let uid):
            let devices = all()
            if let match = devices.first(where: { $0.uid == uid }) {
                return match.id == systemDefault() ? nil : match
            }
            return resolveAutomatic(devices)
        case .automatic:
            return resolveAutomatic(all())
        }
    }

    private static func resolveAutomatic(_ devices: [Device]) -> Device? {
        guard let current = systemDefault(), let input = devices.first(where: { $0.id == current }),
              input.isBluetooth else { return nil }
        return devices.first(where: \.isBuiltIn)
    }

    /// One line for Settings about what Automatic is doing right now.
    static func automaticSummary() -> String {
        let devices = all()
        guard let current = systemDefault(), let input = devices.first(where: { $0.id == current }) else {
            return "Uses your Mac's input."
        }
        if input.isBluetooth, let builtIn = devices.first(where: \.isBuiltIn) {
            return "Using \(builtIn.name) so \(input.name) keep playing in full quality."
        }
        return "Using \(input.name). With AirPods or another headset connected, it uses your Mac's mic instead."
    }

    // MARK: Core Audio

    private static func hasInput(_ device: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
                                                 mScope: kAudioDevicePropertyScopeInput,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr, size > 0 else { return false }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, raw) == noErr else { return false }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.contains { $0.mNumberChannels > 0 }
    }

    private static func string(of object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    private static func property<T>(of object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> T? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<T>.size)
        let value = UnsafeMutablePointer<T>.allocate(capacity: 1)
        defer { value.deallocate() }
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, value) == noErr else { return nil }
        return value.pointee
    }
}
