import Foundation

/// Which model polishes transcripts and runs spoken commands.
public enum CleanupEngine: String, CaseIterable, Codable, Identifiable, Sendable {
    /// Apple's on-device model (Apple Intelligence): free, private and works offline.
    case onDevice
    /// Claude Haiku over the Anthropic API, with the user's own key.
    case claude

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .onDevice: return "On-device"
        case .claude: return "Claude"
        }
    }

    /// What the engine is called in messages ("Claude was slow…").
    public var serviceName: String {
        switch self {
        case .onDevice: return "Apple Intelligence"
        case .claude: return "Claude"
        }
    }

    /// The engine a fresh install starts on: on-device when this device can run it, unless the
    /// user already set up Claude.
    public static func preferred(hasClaudeKey: Bool) -> CleanupEngine {
        if hasClaudeKey { return .claude }
        return OnDeviceCleaner.availability == .available ? .onDevice : .claude
    }
}

/// How much polishing changes what was said. "Off" is `cleanupEnabled == false`, kept apart so
/// older settings and the iPhone app keep working.
public enum PolishLevel: String, CaseIterable, Codable, Identifiable, Sendable {
    /// Fillers and slips out, punctuation in. Word choice and grammar stay as spoken.
    case light
    /// Light, plus obvious grammar and transcription fixes. The default.
    case medium
    /// Medium, plus smoother sentences and tidy formatting, still in the speaker's words.
    case high

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .light: return "Light"
        case .medium: return "Medium"
        case .high: return "High"
        }
    }

    /// One extra line for the polish prompt, or nil for medium, which the base prompt describes.
    var guidance: String? {
        switch self {
        case .light:
            return "Cleanup level: light. Only remove fillers, stumbles and repeated words, apply spoken self-corrections, and fix punctuation and capitalization. Keep every other word and the grammar exactly as spoken."
        case .medium:
            return nil
        case .high:
            return "Cleanup level: high. Also smooth awkward grammar, split run-on sentences, and format clearly intended lists, while keeping the speaker's words, meaning and voice. Never add content."
        }
    }
}

/// Something that cleans dictated transcripts and rewrites selections: Claude or the on-device model.
public protocol TranscriptPolisher: Sendable {
    var engine: CleanupEngine { get }

    /// Gets the engine ready ahead of the request (a TLS handshake, or loading the model with the
    /// instructions the cleanup will use). Called when the key goes down.
    /// - Parameters:
    ///   - level: the polish level the cleanup will run at.
    ///   - keepsVerbatim: whether the cleanup will have phrases to keep word for word (snippets).
    func prewarm(level: PolishLevel, keepsVerbatim: Bool)

    /// Cleans a transcript. Returns nil when the engine declines or returns nothing.
    func clean(_ transcript: String, vocabulary: [String], context: DictationContext?,
               keepVerbatim: [String], level: PolishLevel) async throws -> TranscriptCleaner.Output?

    /// Rewrites `selection` (or writes new text when it's empty) following a spoken instruction.
    func rewrite(selection: String, instruction: String, context: DictationContext?) async throws -> TranscriptCleaner.Output?
}

public extension TranscriptPolisher {
    func prewarm() {
        prewarm(level: .medium, keepsVerbatim: false)
    }

    func clean(_ transcript: String, vocabulary: [String], context: DictationContext?,
               keepVerbatim: [String]) async throws -> TranscriptCleaner.Output? {
        try await clean(transcript, vocabulary: vocabulary, context: context, keepVerbatim: keepVerbatim, level: .medium)
    }

    func clean(_ transcript: String, vocabulary: [String], context: DictationContext? = nil) async throws -> TranscriptCleaner.Output? {
        try await clean(transcript, vocabulary: vocabulary, context: context, keepVerbatim: [])
    }
}

extension TranscriptCleaner: TranscriptPolisher {
    public var engine: CleanupEngine { .claude }
}

/// Runs `work`, throwing `TranscriptCleaner.Timeout` if it takes longer than `limit`.
func withDeadline<T: Sendable>(_ limit: Duration, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await work() }
        group.addTask {
            try await Task.sleep(for: limit)
            throw TranscriptCleaner.Timeout()
        }
        defer { group.cancelAll() }
        return try await group.next()!
    }
}
