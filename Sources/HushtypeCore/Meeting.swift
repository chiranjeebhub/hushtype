import Foundation

/// Who said a line in a meeting. Hushtype records two tracks: the microphone (you) and the
/// Mac's sound output (everyone on the call), so the speaker comes from the track.
public enum MeetingSpeaker: String, Codable, Sendable, CaseIterable {
    case me
    case them

    public var label: String {
        switch self {
        case .me: return "Me"
        case .them: return "Them"
        }
    }
}

/// One stretch of speech in a meeting, with its time from the start of the recording.
public struct MeetingSegment: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var speaker: MeetingSpeaker
    /// Seconds from the start of the meeting.
    public var start: Double
    public var end: Double
    public var text: String
    /// How loud this line was compared with its track's usual speaking level, in dB (0 is usual,
    /// negative is quieter). Tells the original from a copy when both tracks heard the same words.
    public var level: Float?

    public init(id: UUID = UUID(), speaker: MeetingSpeaker, start: Double, end: Double, text: String,
                level: Float? = nil) {
        self.id = id
        self.speaker = speaker
        self.start = start
        self.end = end
        self.text = text
        self.level = level
    }
}

/// A recorded meeting: its audio files on disk and the transcript made from them.
public struct Meeting: Codable, Identifiable, Hashable, Sendable {
    public enum Status: String, Codable, Sendable {
        /// Still recording. A meeting found in this state at launch was cut short by a quit or crash.
        case recording
        /// Recording ended; the last stretches are being written out.
        case transcribing
        case ready
        /// The transcript couldn't be made. The audio, if kept, can be tried again.
        case failed
    }

    public var id: UUID
    public var title: String
    public var startedAt: Date
    /// Length of the recording in seconds.
    public var duration: Double
    public var status: Status
    public var segments: [MeetingSegment]
    /// "Parakeet" or "Apple".
    public var engineName: String?
    /// Apple's engine's language when it was picked by hand, nil for automatic.
    public var language: String?
    /// File names inside the meeting's folder, nil once deleted or never recorded.
    public var micFile: String?
    public var systemFile: String?
    /// Why the transcript failed, or a note such as the system audio being blocked.
    public var note: String?

    public init(id: UUID = UUID(), title: String, startedAt: Date = Date(), duration: Double = 0,
                status: Status = .recording, segments: [MeetingSegment] = [], engineName: String? = nil,
                language: String? = nil, micFile: String? = nil, systemFile: String? = nil, note: String? = nil) {
        self.id = id
        self.title = title
        self.startedAt = startedAt
        self.duration = duration
        self.status = status
        self.segments = segments
        self.engineName = engineName
        self.language = language
        self.micFile = micFile
        self.systemFile = systemFile
        self.note = note
    }

    public var hasAudio: Bool { micFile != nil || systemFile != nil }

    /// "Meeting, Tuesday 15 Dec at 10:30"
    public static func defaultTitle(for date: Date) -> String {
        "Meeting, " + date.formatted(.dateTime.weekday(.wide).day().month(.abbreviated)) + " at "
            + date.formatted(date: .omitted, time: .shortened)
    }

    public var wordCount: Int {
        segments.reduce(0) { $0 + $1.text.split(whereSeparator: \.isWhitespace).count }
    }
}

// MARK: - Finding speech

/// Splits a stream of 16 kHz mono audio into stretches of speech, cut at pauses, so each one can be
/// transcribed on its own while the meeting is still going. Works on loudness alone, which is all
/// it needs for this: a cut in a pause never splits a word, and a stretch that turns out to hold
/// no words just comes back empty from the speech model.
///
/// Feed it samples in any amount with `consume`; it returns the stretches that have ended, as
/// ranges of sample indices counted from the first sample it was given. `flush` ends the last one.
public struct SpeechRegionFinder: Sendable {
    public static let sampleRate = 16_000
    /// 30 ms frames.
    static let frameLength = 480
    // Like Hex: stretches of several seconds give the model the context it needs to hear words
    // right, so a short pause only ends a stretch once it has some length.
    /// A pause this long ends a stretch however short: the person has stopped talking.
    static let endPauseSeconds = 1.0
    /// Past `minimumSeconds`, a pause of `pauseSeconds` ends a stretch.
    static let minimumSeconds = 3.0
    static let pauseSeconds = 0.5
    /// Past this length, a short breath is enough.
    static let preferredMaxSeconds = 8.0
    static let shortPauseSeconds = 0.25
    /// Without any pause, a stretch is cut at its quietest moment in the last few seconds before
    /// this length, so the model never gets too much at once and a word is rarely split.
    static let hardMaxSeconds = 20.0
    static let cutSearchSeconds = 4.0

    /// How long stretches may get. `live` keeps them short so words show up during the meeting;
    /// `final`, for the pass over the whole recording after Stop, gives the model much more
    /// context, as Hex's whole-file transcription does.
    public struct Config: Sendable {
        var endPauseSeconds: Double
        var minimumSeconds: Double
        var pauseSeconds: Double
        var preferredMaxSeconds: Double
        var shortPauseSeconds: Double
        var hardMaxSeconds: Double

        public static let live = Config(endPauseSeconds: SpeechRegionFinder.endPauseSeconds,
                                        minimumSeconds: SpeechRegionFinder.minimumSeconds,
                                        pauseSeconds: SpeechRegionFinder.pauseSeconds,
                                        preferredMaxSeconds: SpeechRegionFinder.preferredMaxSeconds,
                                        shortPauseSeconds: SpeechRegionFinder.shortPauseSeconds,
                                        hardMaxSeconds: SpeechRegionFinder.hardMaxSeconds)
        public static let final = Config(endPauseSeconds: 2.5, minimumSeconds: 12, pauseSeconds: 0.6,
                                         preferredMaxSeconds: 20, shortPauseSeconds: 0.3, hardMaxSeconds: 28)
    }

    let config: Config
    /// Stretches with less speech than this are dropped (a cough, a click).
    static let minimumSpeechSeconds = 0.3
    /// Kept before and after the speech, so soft starts and endings aren't clipped.
    static let leadSeconds = 0.25
    static let trailSeconds = 0.3

    private var pending: [Float] = []
    /// Index (from the very first sample) of the first sample in `pending`.
    private var position = 0
    private var inSpeech = false
    private var regionStart = 0
    private var lastSpeechEnd = 0
    private var speechFrames = 0
    private var silentFrames = 0
    /// Loudness of each frame since the stretch began, to find where to cut a long one.
    private var levels: [Float] = []
    /// A running estimate of the background noise level, so a noisy room doesn't count as speech.
    private var noiseFloor: Float = 0.002

    public init(config: Config = .live) {
        self.config = config
    }

    /// Total samples consumed so far.
    public var consumed: Int { position + pending.count }

    /// The oldest sample a future stretch can still include. Anything before it can be let go.
    public var earliestNeeded: Int {
        let lead = Int(Self.leadSeconds * Double(Self.sampleRate))
        return max(0, (inSpeech ? regionStart : position) - lead)
    }

    public mutating func consume(_ samples: [Float]) -> [Range<Int>] {
        pending.append(contentsOf: samples)
        var regions: [Range<Int>] = []
        let frame = Self.frameLength
        var offset = 0
        while pending.count - offset >= frame {
            var sum: Float = 0
            for index in offset..<(offset + frame) { sum += pending[index] * pending[index] }
            let rms = (sum / Float(frame)).squareRoot()
            if let region = step(rms: rms, frameStart: position + offset) { regions.append(region) }
            offset += frame
        }
        pending.removeFirst(offset)
        position += offset
        return regions
    }

    /// Ends the stretch in progress, if there is one with enough speech in it.
    public mutating func flush() -> [Range<Int>] {
        defer {
            inSpeech = false
            speechFrames = 0
            silentFrames = 0
        }
        guard inSpeech else { return [] }
        return close(end: consumed).map { [$0] } ?? []
    }

    private mutating func step(rms: Float, frameStart: Int) -> Range<Int>? {
        let frame = Self.frameLength
        // The floor follows quiet frames closely and loud ones only very slowly.
        // It's capped low: a missed quiet voice loses words, while noise taken for speech only
        // costs a pass of the model that comes back empty.
        if rms < noiseFloor {
            noiseFloor = max(0.0005, noiseFloor * 0.9 + rms * 0.1)
        } else {
            noiseFloor = min(0.01, noiseFloor * 0.9995 + rms * 0.0005)
        }
        let threshold = max(0.005, noiseFloor * 2.5)
        let speaking = rms > threshold

        if !inSpeech {
            guard speaking else { return nil }
            inSpeech = true
            regionStart = frameStart
            lastSpeechEnd = frameStart + frame
            speechFrames = 1
            silentFrames = 0
            levels = [rms]
            return nil
        }

        levels.append(rms)
        if speaking {
            speechFrames += 1
            silentFrames = 0
            lastSpeechEnd = frameStart + frame
        } else {
            silentFrames += 1
        }
        let rate = Double(Self.sampleRate)
        let length = Double(frameStart + frame - regionStart) / rate
        let silence = Double(silentFrames * frame) / rate
        let ends = silence >= config.endPauseSeconds
            || (length >= config.minimumSeconds && silence >= config.pauseSeconds)
            || (length >= config.preferredMaxSeconds && silence >= config.shortPauseSeconds)
        if ends {
            inSpeech = false
            return close(end: lastSpeechEnd)
        }
        if length >= config.hardMaxSeconds {
            // Cut at the quietest frame in the last few seconds and go straight on from there.
            let window = min(levels.count - 1, Int(Self.cutSearchSeconds * rate) / frame)
            let searchFrom = levels.count - window
            var cut = levels.count - 1
            for index in searchFrom..<levels.count where levels[index] < levels[cut] { cut = index }
            let cutSample = regionStart + cut * frame
            let region = close(end: cutSample, trail: false)
            let rest = Array(levels[cut...])
            regionStart = cutSample
            levels = rest
            speechFrames = rest.filter { $0 > threshold }.count
            silentFrames = rest.reversed().prefix { $0 <= threshold }.count
            return region
        }
        return nil
    }

    private func close(end: Int, trail: Bool = true) -> Range<Int>? {
        let rate = Double(Self.sampleRate)
        guard Double(speechFrames * Self.frameLength) / rate >= Self.minimumSpeechSeconds else { return nil }
        let lower = max(0, regionStart - Int(Self.leadSeconds * rate))
        let upper = min(consumed, end + (trail ? Int(Self.trailSeconds * rate) : 0))
        return lower < upper ? lower..<upper : nil
    }
}

// MARK: - The transcript

public enum MeetingTranscript {
    /// Both tracks in time order, with each sentence heard by both tracks kept once.
    ///
    /// The same words land on both tracks when the Mac's speakers play into its mic (no
    /// headphones), or when the other person sits in the same room: your mic hears them through
    /// the air, and their mic hears you and sends you back over the call. The copy is the quieter
    /// one for its track, so when both lines know their loudness, the quieter goes. Otherwise the
    /// call's line stays: the tap is the clean source of the other person's voice.
    /// How far below a track's usual speaking level (dB) a single sentence is left out.
    public static let quietSentenceDB: Float = -12

    public static func merged(_ segments: [MeetingSegment]) -> [MeetingSegment] {
        let me = segments.filter { $0.speaker == .me }
        let them = segments.filter { $0.speaker == .them }
        let kept = segments.filter { segment in
            switch segment.speaker {
            case .me: return !isEcho(segment, of: them)
            case .them: return !isEcho(segment, of: me)
            }
        }
        return kept
            // A sentence far quieter than that track's usual speech is someone in the room, not the speaker.
            .filter { ($0.level ?? 0) > quietSentenceDB }
            // Apple's engine sometimes writes just "." or "?" for a cough or room noise.
            .filter { $0.text.unicodeScalars.contains(where: CharacterSet.alphanumerics.contains) }
            .sorted { $0.start == $1.start ? $0.speaker == .them : $0.start < $1.start }
    }

    /// Whether `line` mostly repeats what the other track said at the same moment, and is the copy.
    static func isEcho(_ line: MeetingSegment, of others: [MeetingSegment]) -> Bool {
        let words = Self.words(line.text)
        guard !words.isEmpty else { return false }
        let nearby = others.filter { $0.end + 1.5 >= line.start && $0.start - 1.5 <= line.end }
        guard !nearby.isEmpty else { return false }
        let heard = Set(nearby.flatMap { Self.words($0.text) })
        let repeated = words.filter(heard.contains).count
        let share = Double(repeated) / Double(words.count)
        // A garbled copy shares fewer words, so a lower share counts when there are enough of them.
        guard share >= 0.6 || (share >= 0.45 && repeated >= 5) else { return false }
        let closest = nearby.max { overlap($0, line) < overlap($1, line) }
        if let mine = line.level, let theirs = closest?.level, abs(mine - theirs) >= 4 {
            return mine < theirs
        }
        return line.speaker == .me
    }

    private static func overlap(_ a: MeetingSegment, _ b: MeetingSegment) -> Double {
        min(a.end, b.end) - max(a.start, b.start)
    }

    /// Splits a long stretch's text into sentences. The pass after Stop transcribes up to half a
    /// minute at once; as sentences, its lines can be checked for copies one by one, so a repeated
    /// sentence goes without taking real ones with it.
    ///
    /// `tokens` are the model's word pieces with their times in the stretch, when it gives them
    /// (Parakeet does); each sentence then gets its real time. Otherwise it gets its share of the
    /// stretch's time by length of text.
    public static func sentences(_ text: String, start: Double, end: Double, speaker: MeetingSpeaker,
                                 tokens: [(text: String, start: Double, end: Double)] = []) -> [MeetingSegment] {
        let pieces = sentencePieces(text)
        guard pieces.count > 1 else {
            return [MeetingSegment(speaker: speaker, start: start, end: end, text: text)]
        }
        // Sentences by the model's own pieces, which end where a piece ends in . ? or !
        var spans: [(start: Double, end: Double)] = []
        var spanStart: Double?
        for token in tokens {
            if spanStart == nil { spanStart = token.start }
            let trimmed = token.text.trimmingCharacters(in: .whitespaces)
            if let last = trimmed.last, ".?!".contains(last) {
                spans.append((spanStart ?? token.start, token.end))
                spanStart = nil
            }
        }
        if let spanStart, let last = tokens.last { spans.append((spanStart, last.end)) }
        if spans.count == pieces.count {
            return zip(pieces, spans).map { piece, span in
                MeetingSegment(speaker: speaker, start: start + span.start, end: min(end, start + span.end), text: piece)
            }
        }
        let total = Double(pieces.reduce(0) { $0 + $1.count })
        var segments: [MeetingSegment] = []
        var cursor = start
        for piece in pieces {
            let length = (end - start) * Double(piece.count) / total
            segments.append(MeetingSegment(speaker: speaker, start: cursor, end: cursor + length, text: piece))
            cursor += length
        }
        return segments
    }

    static func sentencePieces(_ text: String) -> [String] {
        var pieces: [String] = []
        var current = ""
        let characters = Array(text)
        for (index, character) in characters.enumerated() {
            current.append(character)
            let next = index + 1 < characters.count ? characters[index + 1] : " "
            if ".?!".contains(character), next.isWhitespace {
                pieces.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            }
        }
        let rest = current.trimmingCharacters(in: .whitespaces)
        if !rest.isEmpty { pieces.append(rest) }
        return pieces
    }

    static func words(_ text: String) -> [String] {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }

    /// "4:05" or "1:02:09"
    public static func timestamp(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let hours = total / 3600, minutes = (total % 3600) / 60, secs = total % 60
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, secs)
                         : String(format: "%d:%02d", minutes, secs)
    }

    /// Lines in reading order, with lines from the same person close together joined into one.
    public static func turns(_ segments: [MeetingSegment], joinWithin gap: Double = 2.0) -> [MeetingSegment] {
        var turns: [MeetingSegment] = []
        for segment in segments {
            if var last = turns.last, last.speaker == segment.speaker, segment.start - last.end <= gap {
                last.text = last.text.trimmingCharacters(in: .whitespaces) + " "
                    + segment.text.trimmingCharacters(in: .whitespaces)
                last.end = max(last.end, segment.end)
                turns[turns.count - 1] = last
            } else {
                turns.append(segment)
            }
        }
        return turns
    }

    /// The transcript as plain text: "[4:05] Me: …" per line.
    public static func plainText(_ meeting: Meeting) -> String {
        turns(meeting.segments)
            .map { "[\(timestamp($0.start))] \($0.speaker.label): \($0.text.trimmingCharacters(in: .whitespaces))" }
            .joined(separator: "\n")
    }

    /// A Markdown document with the title, date and length, then the transcript.
    public static func markdown(_ meeting: Meeting) -> String {
        var lines = ["# \(meeting.title)", ""]
        lines.append("- Date: \(meeting.startedAt.formatted(date: .complete, time: .shortened))")
        lines.append("- Length: \(timestamp(meeting.duration))")
        if let engine = meeting.engineName { lines.append("- Transcribed by: \(engine), on this Mac") }
        lines.append("")
        lines.append("## Transcript")
        lines.append("")
        for turn in turns(meeting.segments) {
            lines.append("**\(turn.speaker.label)** \u{00B7} \(timestamp(turn.start))  ")
            lines.append(turn.text.trimmingCharacters(in: .whitespaces))
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    /// The transcript wrapped in instructions, ready to paste into Claude or another assistant.
    public static func assistantPrompt(_ meeting: Meeting) -> String {
        """
        Below is the transcript of a meeting I recorded ("\(meeting.title)", \
        \(meeting.startedAt.formatted(date: .abbreviated, time: .shortened)), \(timestamp(meeting.duration)) long). \
        "Me" is me; "Them" is everyone else on the call. The transcript was made by speech recognition, \
        so expect some misheard words.

        Please give me:
        1. A short summary (3–5 sentences).
        2. Decisions that were made.
        3. Action items, with who owns each one if it's clear.
        4. Open questions.

        <transcript>
        \(plainText(meeting))
        </transcript>
        """
    }
}

/// `SpeechRegionFinder` plus the audio it needs: keeps just enough of the stream to hand back each
/// stretch of speech as samples, and lets go of the rest.
public struct SpeechRegionCutter: Sendable {
    public struct Region: Sendable {
        /// Index of the region's first sample in the whole stream.
        public var start: Int
        public var samples: [Float]

        public var startSeconds: Double { Double(start) / Double(SpeechRegionFinder.sampleRate) }
        public var endSeconds: Double { Double(start + samples.count) / Double(SpeechRegionFinder.sampleRate) }
    }

    private var finder: SpeechRegionFinder
    private var retained: [Float] = []
    /// Stream index of `retained[0]`.
    private var base = 0

    public init(config: SpeechRegionFinder.Config = .live) {
        finder = SpeechRegionFinder(config: config)
    }

    public var consumed: Int { finder.consumed }

    public mutating func push(_ samples: [Float]) -> [Region] {
        retained.append(contentsOf: samples)
        let regions = finder.consume(samples).map(extract)
        trim()
        return regions
    }

    public mutating func flush() -> [Region] {
        let regions = finder.flush().map(extract)
        retained.removeAll()
        base = finder.consumed
        return regions
    }

    private func extract(_ range: Range<Int>) -> Region {
        let lower = max(range.lowerBound, base) - base
        let upper = min(range.upperBound - base, retained.count)
        return Region(start: base + lower, samples: lower < upper ? Array(retained[lower..<upper]) : [])
    }

    private mutating func trim() {
        let drop = min(retained.count, finder.earliestNeeded - base)
        guard drop > 0 else { return }
        retained.removeFirst(drop)
        base += drop
    }
}

// MARK: - Loudness

/// Lets through only stretches of speech that are about as loud as the rest of that track.
///
/// The person on a track is the loudest voice on it: you, close to your mic; them, sent by the
/// call. Someone talking across the room, or your own voice leaking into the call from a mic
/// beside you, arrives far quieter, so a stretch well below the track's usual speaking level is
/// left out. The first few stretches always pass, to learn that level.
public struct SpeechLevelGate: Sendable {
    /// A stretch this many dB below the track's usual level is left out.
    public static let marginDB: Float = 18
    static let learnCount = 3

    private var accepted: [Float] = []

    public init() {}

    /// The speaking level of `samples` in dBFS: the RMS of their louder half, so pauses inside a
    /// stretch don't pull it down.
    public static func level(_ samples: [Float]) -> Float {
        let frame = 480
        var levels: [Float] = []
        var index = 0
        while index + frame <= samples.count {
            var sum: Float = 0
            for i in index..<(index + frame) { sum += samples[i] * samples[i] }
            levels.append(sum / Float(frame))
            index += frame
        }
        guard !levels.isEmpty else { return -120 }
        let loud = levels.sorted(by: >).prefix(max(1, levels.count / 2))
        let power = loud.reduce(0, +) / Float(loud.count)
        return 10 * log10(max(power, 1e-12))
    }

    /// The usual speaking level so far: the 75th percentile of the stretches let through.
    public var typicalLevel: Float? {
        guard accepted.count >= Self.learnCount else { return nil }
        let sorted = accepted.sorted()
        return sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.75))]
    }

    /// A track's usual speaking level in dBFS, from the loudness of its 30 ms frames: the 80th
    /// percentile, which sits in the main speaker's voice rather than in pauses or quiet asides.
    public static func typicalLevel(ofFrames levels: [Float]) -> Float? {
        guard levels.count >= 10 else { return nil }
        let sorted = levels.sorted()
        return sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.8))]
    }

    /// The loudness of each 30 ms frame of `samples`, in dBFS.
    public static func frameLevels(_ samples: [Float]) -> [Float] {
        let frame = 480
        var levels: [Float] = []
        levels.reserveCapacity(samples.count / frame)
        var index = 0
        while index + frame <= samples.count {
            var sum: Float = 0
            for i in index..<(index + frame) { sum += samples[i] * samples[i] }
            levels.append(10 * log10(max(sum / Float(frame), 1e-12)))
            index += frame
        }
        return levels
    }

    /// For a whole recording at once: the level below which a stretch is left out, from the
    /// levels of all its stretches. Nil when there are too few to tell.
    public static func threshold(for levels: [Float]) -> Float? {
        guard levels.count >= learnCount else { return nil }
        let sorted = levels.sorted()
        return sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.75))] - marginDB
    }

    /// Whether to transcribe a stretch at this level. Stretches let through teach the gate.
    public mutating func admit(level: Float) -> Bool {
        if let typical = typicalLevel, level < typical - Self.marginDB { return false }
        accepted.append(level)
        if accepted.count > 200 { accepted.removeFirst() }
        return true
    }
}
