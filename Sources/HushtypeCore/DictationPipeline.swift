import Foundation

/// Where the time went between letting go of the key and the text landing.
public struct DictationTimings: Codable, Equatable, Sendable {
    /// Release → final transcript from the on-device transcriber.
    public var transcribe: TimeInterval
    /// Claude request → first word of the reply, when Claude ran (the on-device model has none).
    public var polishFirstToken: TimeInterval?
    /// Polish request → end of the reply, when Claude or the on-device model ran.
    public var polish: TimeInterval?
    /// Release → text ready to paste.
    public var total: TimeInterval

    public init(transcribe: TimeInterval, polishFirstToken: TimeInterval? = nil, polish: TimeInterval? = nil,
                total: TimeInterval) {
        self.transcribe = transcribe
        self.polishFirstToken = polishFirstToken
        self.polish = polish
        self.total = total
    }
}

public struct DictationResult: Identifiable, Equatable, Codable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case dictation
        case command
    }

    public let id: UUID
    public let raw: String
    public let cleaned: String
    public let date: Date
    public let timings: DictationTimings
    public var kind: Kind
    public var appName: String?
    /// Why the polished version wasn't used, when it wasn't ("timed out", an error message).
    public var fallbackReason: String?
    /// The saved recording's file name, while History keeps recordings.
    public var audioFile: String?
    /// Which speech engine heard it ("Parakeet", "Apple"), shown in History.
    public var engineName: String?
    /// The language it was heard in, when one was set ("en", "hi"); nil for automatic.
    public var language: String?
    /// Earlier versions of the text, newest first, kept when it's transcribed again.
    public var earlierTexts: [String]?

    public init(id: UUID = UUID(), raw: String, cleaned: String, date: Date = Date(), timings: DictationTimings,
                kind: Kind = .dictation, appName: String? = nil, fallbackReason: String? = nil,
                audioFile: String? = nil, engineName: String? = nil, language: String? = nil,
                earlierTexts: [String]? = nil) {
        self.id = id
        self.raw = raw
        self.cleaned = cleaned
        self.date = date
        self.timings = timings
        self.kind = kind
        self.appName = appName
        self.fallbackReason = fallbackReason
        self.audioFile = audioFile
        self.engineName = engineName
        self.language = language
        self.earlierTexts = earlierTexts
    }

    /// How many earlier versions are kept after transcribing again.
    public static let earlierTextLimit = 5

    /// This dictation with a new transcript and text, keeping the old text among the earlier versions.
    public func replacingText(raw: String, cleaned: String, engineName: String?, language: String?) -> DictationResult {
        var earlier = [self.cleaned] + (earlierTexts ?? [])
        earlier.removeAll { $0 == cleaned || $0.isEmpty }
        var copy = DictationResult(id: id, raw: raw, cleaned: cleaned, date: date, timings: timings, kind: kind,
                                   appName: appName, fallbackReason: nil, audioFile: audioFile,
                                   engineName: engineName, language: language,
                                   earlierTexts: Array(earlier.prefix(Self.earlierTextLimit)))
        if copy.earlierTexts?.isEmpty == true { copy.earlierTexts = nil }
        return copy
    }

    public var text: String { cleaned }

    /// Seconds from key release to text ready.
    public var duration: TimeInterval { timings.total }
}

/// Transcript in, polished text out. Transcription itself happens live while the key is held.
public struct DictationPipeline: Sendable {
    let cleaner: (any TranscriptPolisher)?
    let vocabulary: [String]
    let context: DictationContext?
    let snippets: [Snippet]
    let level: PolishLevel
    /// At medium, phrases up to this many words with nothing to fix skip polishing.
    let shortPhraseWords: Int
    /// Take "um" and "uh" out when polishing doesn't run. Only for English dictation.
    let removeFillers: Bool
    /// Turn "new line", "new paragraph" and "open quote … close quote" into what they say.
    let spokenFormatting: Bool

    /// - Parameters:
    ///   - shortPhraseWords: raise it for a transcriber that punctuates well on its own.
    ///   - removeFillers: take English hesitations out when polishing doesn't run.
    ///   - spokenFormatting: turn spoken "new line" and quote commands into line breaks and quotes.
    public init(cleaner: (any TranscriptPolisher)?, vocabulary: [String], context: DictationContext? = nil,
                snippets: [Snippet] = [], level: PolishLevel = .medium, shortPhraseWords: Int = 8,
                removeFillers: Bool = false, spokenFormatting: Bool = true) {
        self.cleaner = cleaner
        self.vocabulary = vocabulary
        self.context = context
        self.snippets = snippets
        self.level = level
        self.shortPhraseWords = shortPhraseWords
        self.removeFillers = removeFillers
        self.spokenFormatting = spokenFormatting
    }

    /// - Parameters:
    ///   - releasedAt: when the key was released.
    ///   - transcribedAt: when the final transcript arrived; defaults to now.
    ///   - onCleanupStart: called when polishing begins (skipped for short, clean phrases).
    public func polish(_ transcript: String, releasedAt start: Date, transcribedAt: Date = Date(),
                       onCleanupStart: @Sendable () -> Void = {}) async throws -> DictationResult {
        let raw = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { throw HushtypeError.noSpeech }

        // Saying just a snippet's trigger types its text exactly, with no polishing.
        if let expansion = SnippetExpander.wholeMatch(raw, in: snippets) {
            let timings = DictationTimings(transcribe: transcribedAt.timeIntervalSince(start),
                                           total: Date().timeIntervalSince(start))
            return DictationResult(raw: raw, cleaned: context?.fit(expansion) ?? expansion, timings: timings,
                                   appName: context?.appName)
        }

        var cleaned = raw
        var firstToken: TimeInterval?
        var polishTime: TimeInterval?
        var fallbackReason: String?
        if let cleaner, TranscriptCleaner.needsPolish(raw, level: level, shortPhraseWords: shortPhraseWords) {
            onCleanupStart()
            // A failed or slow cleanup should never lose the dictation; fall back to the raw transcript.
            do {
                if let output = try await cleaner.clean(raw, vocabulary: vocabulary, context: context,
                                                        keepVerbatim: snippets.map(\.trigger), level: level) {
                    cleaned = output.text
                    // The on-device model replies all at once, so it has no separate first word.
                    firstToken = cleaner.engine == .claude ? output.firstToken : nil
                    polishTime = output.total
                }
            } catch is TranscriptCleaner.Timeout {
                fallbackReason = "\(cleaner.engine.serviceName) was slow, so the transcript was inserted as heard."
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                fallbackReason = error.localizedDescription
            }
        }
        if removeFillers, polishTime == nil {
            // Polishing didn't run (off, skipped for this app, or too slow), so nothing took them out.
            cleaned = FillerWords.remove(from: cleaned)
            guard !cleaned.isEmpty else { throw HushtypeError.noSpeech }
        }
        if spokenFormatting {
            // After polishing, which keeps the commands as words and adds the punctuation that
            // marks them as commands rather than part of a sentence.
            cleaned = SpokenFormatting.apply(cleaned)
        }
        cleaned = SnippetExpander.expand(cleaned, with: snippets)
        if let context { cleaned = context.fit(cleaned) }

        let timings = DictationTimings(transcribe: transcribedAt.timeIntervalSince(start),
                                       polishFirstToken: firstToken, polish: polishTime,
                                       total: Date().timeIntervalSince(start))
        return DictationResult(raw: raw, cleaned: cleaned, timings: timings, appName: context?.appName,
                               fallbackReason: fallbackReason)
    }

    /// Runs a spoken command on the selected text (or writes new text when nothing is selected).
    public func command(_ instruction: String, selection: String, releasedAt start: Date,
                        transcribedAt: Date = Date()) async throws -> DictationResult {
        let spoken = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !spoken.isEmpty else { throw HushtypeError.noSpeech }
        guard let cleaner else { throw HushtypeError.missingAPIKey("Anthropic") }
        guard let output = try await cleaner.rewrite(selection: selection, instruction: spoken, context: context) else {
            throw HushtypeError.badResponse("\(cleaner.engine.serviceName) didn't return any text for that command.")
        }
        let timings = DictationTimings(transcribe: transcribedAt.timeIntervalSince(start),
                                       polishFirstToken: cleaner.engine == .claude ? output.firstToken : nil, polish: output.total,
                                       total: Date().timeIntervalSince(start))
        return DictationResult(raw: spoken, cleaned: output.text, timings: timings, kind: .command,
                               appName: context?.appName)
    }

    /// Splits the dictionary text (one entry per line or comma-separated) into terms.
    public static func vocabulary(from text: String) -> [String] {
        text.split(whereSeparator: { $0.isNewline || $0 == "," })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }
}

/// Percentiles over recent dictations, for the speed readout in Settings.
public struct LatencyStats: Equatable, Sendable {
    public let count: Int
    public let median: TimeInterval
    public let p90: TimeInterval

    public init?(_ durations: [TimeInterval]) {
        guard !durations.isEmpty else { return nil }
        let sorted = durations.sorted()
        count = sorted.count
        median = Self.percentile(sorted, 0.5)
        p90 = Self.percentile(sorted, 0.9)
    }

    /// Nearest-rank percentile of already sorted values.
    static func percentile(_ sorted: [TimeInterval], _ p: Double) -> TimeInterval {
        let rank = Int((p * Double(sorted.count)).rounded(.up))
        return sorted[max(0, min(sorted.count - 1, rank - 1))]
    }
}
