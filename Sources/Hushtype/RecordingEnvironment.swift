import CoreAudio
import Foundation
import IOKit.pwr_mgt
import os

/// Turns down whatever else is playing (music, a video) while the user dictates, and brings it
/// back afterwards.
///
/// It only steps in when another app is actually playing sound, so a quiet Mac never has its
/// volume touched and Hushtype's own chimes play as usual. The volume eases down over 120 ms and
/// back up over a second. If the user changes the volume while it's lowered, their choice stands
/// and nothing is restored.
@MainActor
final class OutputDucker {
    /// Share of the original volume kept while dictating.
    static let loweredFraction: Float32 = 0.2
    private static let lowerDuration = 0.12
    private static let restoreDuration = 1.0
    private static let step = 1.0 / 60

    private struct Channel {
        let element: AudioObjectPropertyElement
        /// The user's volume before Hushtype lowered it.
        let original: Float32
        /// What Hushtype last set, to notice the user changing it.
        var current: Float32
        /// Where the ramp in progress started.
        var rampStart: Float32 = 0
    }

    private let log = Logger(subsystem: "app.hushtype.Hushtype", category: "audio")
    private var device: AudioDeviceID?
    private var channels: [Channel] = []
    private var ramp: Task<Void, Never>?

    /// Lowers the output if another app is playing. Safe to call while a restore is still easing
    /// back up: it picks up from where the volume is now.
    func lower() {
        if channels.isEmpty {
            guard Self.otherAppIsPlaying(), let output = Self.defaultOutputDevice() else { return }
            let found = Self.volumeElements(of: output).compactMap { element -> Channel? in
                guard let volume = Self.volume(of: output, element: element), volume > 0.01 else { return nil }
                return Channel(element: element, original: volume, current: volume)
            }
            guard !found.isEmpty else { return }
            device = output
            channels = found
            log.info("Lowering other audio while dictating")
        }
        rampTo(fraction: Self.loweredFraction, over: Self.lowerDuration, then: nil)
    }

    /// Brings the volume back to where the user had it.
    func restore() {
        guard !channels.isEmpty else { return }
        rampTo(fraction: 1, over: Self.restoreDuration) { [weak self] in
            self?.channels = []
            self?.device = nil
        }
    }

    private func rampTo(fraction: Float32, over seconds: Double, then done: (() -> Void)?) {
        ramp?.cancel()
        guard let device else { return }
        for i in channels.indices { channels[i].rampStart = channels[i].current }
        let steps = max(1, Int(seconds / Self.step))
        ramp = Task { [weak self] in
            for index in 1...steps {
                guard let self, !Task.isCancelled else { return }
                // Ease in-out, so the change is smooth at both ends.
                let t = Float32(index) / Float32(steps)
                let eased = t * t * (3 - 2 * t)
                for i in self.channels.indices.reversed() {
                    let channel = self.channels[i]
                    if let now = Self.volume(of: device, element: channel.element), abs(now - channel.current) > 0.02 {
                        // The user moved the volume themselves; leave this channel alone from now on.
                        self.channels.remove(at: i)
                        continue
                    }
                    let target = channel.original * fraction
                    let value = channel.rampStart + (target - channel.rampStart) * eased
                    Self.setVolume(value, of: device, element: channel.element)
                    self.channels[i].current = value
                }
                if self.channels.isEmpty { break }
                try? await Task.sleep(for: .seconds(Self.step))
            }
            guard !Task.isCancelled else { return }
            done?()
        }
    }

    // MARK: Core Audio

    /// Whether a process other than Hushtype is sending sound to an output right now.
    private static func otherAppIsPlaying() -> Bool {
        let me = getpid()
        return processObjects().contains { process in
            guard let pid: pid_t = property(of: process, kAudioProcessPropertyPID), pid != me else { return false }
            let running: UInt32? = property(of: process, kAudioProcessPropertyIsRunningOutput)
            return running == 1
        }
    }

    private static func processObjects() -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr,
              size > 0 else { return [] }
        var objects = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &objects) == noErr
        else { return [] }
        return objects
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

    private static func defaultOutputDevice() -> AudioDeviceID? {
        let device: AudioDeviceID? = property(of: AudioObjectID(kAudioObjectSystemObject),
                                              kAudioHardwarePropertyDefaultOutputDevice)
        return device.flatMap { $0 == kAudioObjectUnknown ? nil : $0 }
    }

    /// The main volume when the device has one that can be set, otherwise each channel's.
    private static func volumeElements(of device: AudioDeviceID) -> [AudioObjectPropertyElement] {
        if isSettable(device, element: kAudioObjectPropertyElementMain) { return [kAudioObjectPropertyElementMain] }
        return [1, 2].filter { isSettable(device, element: $0) }
    }

    private static func volumeAddress(_ element: AudioObjectPropertyElement) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar,
                                   mScope: kAudioDevicePropertyScopeOutput, mElement: element)
    }

    private static func isSettable(_ device: AudioDeviceID, element: AudioObjectPropertyElement) -> Bool {
        var address = volumeAddress(element)
        guard AudioObjectHasProperty(device, &address) else { return false }
        var settable: DarwinBoolean = false
        return AudioObjectIsPropertySettable(device, &address, &settable) == noErr && settable.boolValue
    }

    private static func volume(of device: AudioDeviceID, element: AudioObjectPropertyElement) -> Float32? {
        var address = volumeAddress(element)
        var value: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        return AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func setVolume(_ value: Float32, of device: AudioDeviceID, element: AudioObjectPropertyElement) {
        var address = volumeAddress(element)
        var value = min(1, max(0, value))
        AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<Float32>.size), &value)
    }
}

/// Keeps the Mac from idle-sleeping while a dictation is recording, so a long hands-free
/// dictation isn't cut off by the energy settings.
@MainActor
final class AwakeGuard {
    private var assertion: IOPMAssertionID = 0
    private var held = false

    func hold() {
        guard !held else { return }
        held = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                                           IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                           "Hushtype is recording a dictation" as CFString,
                                           &assertion) == kIOReturnSuccess
    }

    func release() {
        guard held else { return }
        IOPMAssertionRelease(assertion)
        held = false
    }
}
