@preconcurrency import AVFoundation
import AppKit
import Carbon.HIToolbox
import HushtypeCore
import os

/// Recent dictations, saved as JSON in Application Support so they survive a restart.
/// Text and timings only; recordings are kept apart by `RecordingArchive`, and only when the user
/// turns that on.
enum HistoryStore {
    static let limit = 200
    /// Saves and erases run in order here, so an older save can't land after a newer one or
    /// bring back history that was just cleared.
    private static let queue = DispatchQueue(label: "app.hushtype.history", qos: .utility)

    private static var fileURL: URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return nil }
        return base.appendingPathComponent("Hushtype", isDirectory: true).appendingPathComponent("history.json")
    }

    static func load() -> [DictationResult] {
        guard let url = fileURL, let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([DictationResult].self, from: data)) ?? []
    }

    static func save(_ items: [DictationResult]) {
        guard let url = fileURL else { return }
        let items = Array(items.prefix(limit))
        queue.async {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard let data = try? JSONEncoder().encode(items) else { return }
            try? data.write(to: url, options: [.atomic, .completeFileProtection])
        }
    }

    static func erase() {
        guard let url = fileURL else { return }
        queue.async { try? FileManager.default.removeItem(at: url) }
    }
}

/// The audio of one dictation, gathered while it records so it can be saved afterwards.
/// Buffers arrive on the audio thread; nothing touches the disk until `RecordingArchive.save`.
final class RecordingClip: @unchecked Sendable {
    private let lock = NSLock()
    private var buffers: [AVAudioPCMBuffer] = []

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.withLock { buffers.append(buffer) }
    }

    var contents: [AVAudioPCMBuffer] { lock.withLock { buffers } }
}

/// Dictation recordings kept on this Mac for "Transcribe again", as small AAC files in
/// Application Support. Off unless the user picks how long to keep them; older ones are deleted.
enum RecordingArchive {
    /// The choices for how long to keep recordings, in days. 0 keeps none.
    static let keepChoices = [0, 1, 7]
    private static let queue = DispatchQueue(label: "app.hushtype.recordings", qos: .utility)
    private static let log = Logger(subsystem: "app.hushtype.Hushtype", category: "history")

    static var directory: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Hushtype", isDirectory: true)
            .appendingPathComponent("Recordings", isDirectory: true)
    }

    static func url(for name: String) -> URL? {
        directory?.appendingPathComponent(name)
    }

    /// Writes the clip off the main thread. Returns the file name, or nil if it couldn't be saved.
    static func save(_ clip: RecordingClip, id: UUID) async -> String? {
        let buffers = clip.contents
        guard let first = buffers.first, let directory else { return nil }
        let name = "\(id.uuidString).m4a"
        let url = directory.appendingPathComponent(name)
        return await withCheckedContinuation { continuation in
            queue.async {
                do {
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    let settings: [String: Any] = [
                        AVFormatIDKey: kAudioFormatMPEG4AAC,
                        AVSampleRateKey: first.format.sampleRate,
                        AVNumberOfChannelsKey: 1,
                        AVEncoderBitRateKey: 32_000,
                    ]
                    let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32,
                                               interleaved: false)
                    for buffer in buffers where buffer.format == file.processingFormat {
                        try file.write(from: buffer)
                    }
                    continuation.resume(returning: name)
                } catch {
                    log.error("Couldn't save a recording: \(error.localizedDescription, privacy: .public)")
                    try? FileManager.default.removeItem(at: url)
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    /// Reads a saved recording back as 16 kHz mono buffers, the way the mic delivers them.
    static func load(_ name: String) throws -> [AVAudioPCMBuffer] {
        guard let url = url(for: name) else { throw CocoaError(.fileNoSuchFile) }
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        var buffers: [AVAudioPCMBuffer] = []
        let chunk: AVAudioFrameCount = 1_600
        while file.framePosition < file.length {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: chunk) else { break }
            try file.read(into: buffer, frameCount: chunk)
            guard buffer.frameLength > 0 else { break }
            buffers.append(buffer)
        }
        return buffers
    }

    /// Deletes recordings older than `days` (all of them at 0) and any that no dictation points to.
    /// Returns the names that are gone, so History can stop offering them.
    @discardableResult
    static func prune(keepingDays days: Int, referenced: Set<String>) -> Set<String> {
        guard let directory,
              let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.creationDateKey])
        else { return [] }
        let cutoff = Date().addingTimeInterval(-Double(days) * 86_400)
        var removed: Set<String> = []
        for file in files {
            let name = file.lastPathComponent
            let created = (try? file.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
            if days == 0 || created < cutoff || !referenced.contains(name) {
                try? FileManager.default.removeItem(at: file)
                removed.insert(name)
            }
        }
        if days == 0 { try? FileManager.default.removeItem(at: directory) }
        return removed
    }

    static func eraseAll() {
        guard let directory else { return }
        try? FileManager.default.removeItem(at: directory)
    }
}

/// A system-wide keyboard shortcut through Carbon's hot key API, which needs no extra permission
/// and keeps the keystroke from reaching the frontmost app.
final class GlobalShortcut {
    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private let action: () -> Void

    /// - Parameters:
    ///   - keyCode: a virtual key code such as `kVK_ANSI_V`.
    ///   - modifiers: Carbon modifier flags such as `controlKey | cmdKey`.
    init?(keyCode: Int, modifiers: Int, action: @escaping () -> Void) {
        self.action = action
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let installed = InstallEventHandler(GetApplicationEventTarget(), { _, _, userData in
            if let userData { Unmanaged<GlobalShortcut>.fromOpaque(userData).takeUnretainedValue().action() }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard installed == noErr else { return nil }
        let id = EventHotKeyID(signature: OSType(0x4854_5950), id: 1) // "HTYP"
        guard RegisterEventHotKey(UInt32(keyCode), UInt32(modifiers), id, GetApplicationEventTarget(), 0,
                                  &hotKey) == noErr else { return nil }
    }

    deinit {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if let handler { RemoveEventHandler(handler) }
    }
}
