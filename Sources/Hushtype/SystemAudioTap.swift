@preconcurrency import AVFoundation
import AudioToolbox
import CoreAudio
import Darwin
import os

/// Records what the Mac is playing (the other people on a call) with a Core Audio process tap:
/// one tap on every app's output except Hushtype's own, read through a private aggregate device.
/// Nothing is muted or rerouted; the user keeps hearing the call as before.
///
/// Needs macOS's "System Audio Recording" permission (Privacy & Security › Screen & System Audio
/// Recording), which macOS asks for the first time the tap starts.
///
/// Buffers arrive on a private queue in the tap's own format (usually 48 kHz stereo float), and
/// are only valid during `onBuffer`.
final class SystemAudioTap: @unchecked Sendable {
    enum TapError: LocalizedError {
        case failed(String, OSStatus)

        var errorDescription: String? {
            switch self {
            case .failed(let step, let status): return "Couldn't record the Mac's sound (\(step), \(status))."
            }
        }
    }

    /// Called on the tap's queue with each buffer, which is only valid during the call.
    var onBuffer: (AVAudioPCMBuffer) -> Void = { _ in }

    private let log = Logger(subsystem: "app.hushtype.Hushtype", category: "meetings")
    private let queue = DispatchQueue(label: "app.hushtype.meeting.tap", qos: .userInitiated)
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var format: AVAudioFormat?
    private var outputListener: AudioObjectPropertyListenerBlock?
    private var running = false

    deinit {
        stop()
    }

    /// Starts the tap. Throws when Core Audio refuses; a missing permission doesn't throw, it
    /// just delivers silence.
    func start() throws {
        guard !running else { return }
        do {
            try build()
            running = true
            watchOutputDevice()
        } catch {
            teardown()
            throw error
        }
    }

    func stop() {
        guard running else { return }
        running = false
        if let outputListener {
            var address = Self.address(kAudioHardwarePropertyDefaultSystemOutputDevice)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, outputListener)
            self.outputListener = nil
        }
        teardown()
    }

    private func build() throws {
        let excluded = Self.ownProcessObject().map { [$0] } ?? []
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: excluded)
        description.uuid = UUID()
        description.name = "Hushtype meeting"
        description.isPrivate = true
        description.muteBehavior = .unmuted

        var tap = AudioObjectID(kAudioObjectUnknown)
        var status = AudioHardwareCreateProcessTap(description, &tap)
        guard status == noErr else { throw TapError.failed("tap", status) }
        tapID = tap

        var address = Self.address(kAudioTapPropertyFormat)
        var stream = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        status = AudioObjectGetPropertyData(tap, &address, 0, nil, &size, &stream)
        guard status == noErr, let format = AVAudioFormat(streamDescription: &stream) else {
            throw TapError.failed("format", status)
        }
        self.format = format

        let outputUID = try Self.defaultOutputUID()
        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Hushtype Meeting",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapDriftCompensationKey: true,
                kAudioSubTapUIDKey: description.uuid.uuidString,
            ]],
        ]
        var device = AudioObjectID(kAudioObjectUnknown)
        status = AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &device)
        guard status == noErr else { throw TapError.failed("aggregate device", status) }
        aggregateID = device

        // The tap reports its own format, but the aggregate runs at the output device's rate and
        // hands over samples at that rate: on a Mac whose speakers run at 96 kHz the tap still says
        // 48 kHz, and trusting it made the system track twice as long as the meeting.
        var rateAddress = Self.address(kAudioDevicePropertyNominalSampleRate)
        var rate = Float64(0)
        var rateSize = UInt32(MemoryLayout<Float64>.size)
        if AudioObjectGetPropertyData(device, &rateAddress, 0, nil, &rateSize, &rate) == noErr,
           rate > 0, rate != stream.mSampleRate {
            log.info("Tap reports \(stream.mSampleRate, format: .fixed(precision: 0)) Hz; the meeting device runs at \(rate, format: .fixed(precision: 0)) Hz")
            stream.mSampleRate = rate
            guard let corrected = AVAudioFormat(streamDescription: &stream) else { throw TapError.failed("format", 0) }
            self.format = corrected
        }

        var proc: AudioDeviceIOProcID?
        status = AudioDeviceCreateIOProcIDWithBlock(&proc, device, queue) { [weak self] _, input, _, _, _ in
            guard let self, let format = self.format,
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: input, deallocator: nil),
                  buffer.frameLength > 0 else { return }
            self.onBuffer(buffer)
        }
        guard status == noErr, let proc else { throw TapError.failed("io proc", status) }
        procID = proc

        status = AudioDeviceStart(device, proc)
        guard status == noErr else { throw TapError.failed("start", status) }
        log.info("System audio tap started: \(self.format?.sampleRate ?? 0, format: .fixed(precision: 0)) Hz, \(format.channelCount) ch")
    }

    private func teardown() {
        if aggregateID != kAudioObjectUnknown {
            if let procID {
                AudioDeviceStop(aggregateID, procID)
                AudioDeviceDestroyIOProcID(aggregateID, procID)
            }
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
        }
        procID = nil
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        tapID = AudioObjectID(kAudioObjectUnknown)
        format = nil
    }

    /// The aggregate device is clocked by the output device it was made with, so when the user
    /// switches output (AirPods connect, say) the tap is built again on the new one.
    private func watchOutputDevice() {
        var address = Self.address(kAudioHardwarePropertyDefaultSystemOutputDevice)
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, self.running else { return }
            self.log.info("Output device changed; rebuilding the system audio tap")
            self.teardown()
            do {
                try self.build()
            } catch {
                self.log.error("Rebuilding the tap failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        outputListener = listener
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, listener)
    }

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    /// Hushtype's own Core Audio process object, so its sounds stay out of the recording.
    private static func ownProcessObject() -> AudioObjectID? {
        var address = address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var pid = getpid()
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                                UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object)
        return status == noErr && object != kAudioObjectUnknown ? object : nil
    }

    private static func defaultOutputUID() throws -> String {
        var address = address(kAudioHardwarePropertyDefaultSystemOutputDevice)
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
        guard status == noErr else { throw TapError.failed("output device", status) }
        address = Self.address(kAudioDevicePropertyDeviceUID)
        var uid: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &uid)
        guard status == noErr, let uid else { throw TapError.failed("output device id", status) }
        return uid.takeRetainedValue() as String
    }
}

/// macOS's "System Audio Recording" permission. There's no public call to read or request it, so
/// this uses the TCC calls macOS itself uses, the same as other apps that record system audio. If
/// they're ever unavailable it reports `.unknown`, and starting the tap still brings up the prompt.
enum SystemAudioPermission {
    enum Status {
        case granted
        case denied
        case unknown
    }

    private typealias Preflight = @convention(c) (CFString, CFDictionary?) -> Int
    private typealias Request = @convention(c) (CFString, CFDictionary?, @escaping @convention(block) (Bool) -> Void) -> Void
    private static let service = "kTCCServiceAudioCapture" as CFString
    private static let library = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW)

    static var status: Status {
        guard let library, let symbol = dlsym(library, "TCCAccessPreflight") else { return .unknown }
        let preflight = unsafeBitCast(symbol, to: Preflight.self)
        switch preflight(service, nil) {
        case 0: return .granted
        case 1: return .denied
        default: return .unknown
        }
    }

    /// Shows the prompt when macOS hasn't asked yet. Calls back on the main thread.
    static func request(_ done: @escaping @MainActor (Bool) -> Void) {
        guard let library, let symbol = dlsym(library, "TCCAccessRequest") else {
            Task { @MainActor in done(false) }
            return
        }
        let request = unsafeBitCast(symbol, to: Request.self)
        request(service, nil) { granted in
            Task { @MainActor in done(granted) }
        }
    }

    /// Privacy & Security › Screen & System Audio Recording.
    static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture")!
}
