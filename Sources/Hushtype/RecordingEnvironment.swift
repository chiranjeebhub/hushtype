import AppKit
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

/// Pauses music and videos while the user dictates and resumes them afterwards, with the
/// Play/Pause media key, which goes to whatever is playing (Spotify, Music, a video in the browser).
///
/// The key only goes out when a media app or browser is actually playing, since on a quiet Mac it
/// would start music instead. During a call (Zoom, FaceTime, Teams and the like) nothing is paused.
/// Whatever it paused, it plays again when the dictation ends.
@MainActor
final class MediaPauser {
    private let log = Logger(subsystem: "app.hushtype.Hushtype", category: "audio")
    private var paused = false

    /// Apps whose sound is media the Play/Pause key controls, by bundle ID prefix. Browsers play
    /// through helper processes, which share the browser's prefix (Safari's through WebKit).
    static let mediaApps = [
        "com.spotify.client", "com.apple.Music", "com.apple.TV", "com.apple.podcasts", "com.apple.QuickTimePlayerX",
        "org.videolan.vlc", "com.colliderli.iina", "com.tidal.desktop", "com.amazon.music", "com.deezer.",
        "com.apple.WebKit", "com.apple.Safari", "com.google.Chrome", "company.thebrowser.", "org.mozilla.firefox",
        "com.microsoft.edgemac", "com.brave.Browser", "com.operasoftware.Opera", "com.vivaldi.Vivaldi",
        "app.zen-browser.zen", "net.imput.helium", "ai.perplexity.comet", "com.openai.atlas",
    ]

    /// Apps that play a call; a call is never paused.
    static let callApps = [
        "us.zoom.xos", "com.apple.FaceTime", "com.microsoft.teams", "com.tinyspeck.slackmacgap", "com.hnc.Discord",
        "com.cisco.webexmeetingsapp", "com.webex.", "net.whatsapp.WhatsApp", "ru.keepcoder.Telegram",
        "com.skype.skype", "com.apple.TelephonyUtilities", "com.apple.avconferenced",
    ]

    func pause() {
        guard !paused else { return }
        let playing = Self.playingBundleIDs()
        guard !playing.contains(where: { id in Self.callApps.contains { id.hasPrefix($0) } }),
              playing.contains(where: { id in Self.mediaApps.contains { id.hasPrefix($0) } }) else { return }
        log.info("Pausing media while dictating")
        Self.postPlayPause()
        paused = true
    }

    func resume() {
        guard paused else { return }
        paused = false
        log.info("Resuming media")
        Self.postPlayPause()
    }

    /// The bundle IDs of processes other than Hushtype that are sending sound out right now.
    private static func playingBundleIDs() -> [String] {
        let me = getpid()
        return AudioProcesses.all().compactMap { process in
            guard let pid: pid_t = AudioProcesses.property(of: process, kAudioProcessPropertyPID), pid != me,
                  let running: UInt32 = AudioProcesses.property(of: process, kAudioProcessPropertyIsRunningOutput),
                  running == 1 else { return nil }
            return AudioProcesses.bundleID(of: process)
        }
    }

    /// Presses and releases the Play/Pause media key (NX_KEYTYPE_PLAY).
    private static func postPlayPause() {
        let playKey = 16
        for down in [true, false] {
            let state = down ? 0xA : 0xB
            let event = NSEvent.otherEvent(with: .systemDefined, location: .zero,
                                           modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(state << 8)),
                                           timestamp: 0, windowNumber: 0, context: nil, subtype: 8,
                                           data1: (playKey << 16) | (state << 8), data2: -1)
            event?.cgEvent?.post(tap: .cghidEventTap)
        }
    }
}

/// Core Audio's list of processes using audio.
enum AudioProcesses {
    static func all() -> [AudioObjectID] {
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

    static func property<T>(of object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> T? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<T>.size)
        let value = UnsafeMutablePointer<T>.allocate(capacity: 1)
        defer { value.deallocate() }
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, value) == noErr else { return nil }
        return value.pointee
    }

    static func bundleID(of process: AudioObjectID) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyBundleID,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(process, &address, 0, nil, &size, &value) == noErr, let value else { return nil }
        let id = value.takeRetainedValue() as String
        return id.isEmpty ? nil : id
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
