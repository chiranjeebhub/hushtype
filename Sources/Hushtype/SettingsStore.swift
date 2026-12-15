import Foundation
import HushtypeCore

enum TriggerKey: String, CaseIterable, Identifiable {
    case fn
    case rightOption
    case rightCommand

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .fn: return "Fn / 🌐"
        case .rightOption: return "Right Option (⌥)"
        case .rightCommand: return "Right Command (⌘)"
        }
    }
}

/// What Hushtype does in one app, picked by the user. Apps without one get Hushtype's own pick.
enum AppStyleRule: String, CaseIterable, Codable, Identifiable {
    case casual, formal, technical, neutral
    /// Type exactly what was heard in this app, like a terminal.
    case off

    var id: String { rawValue }

    var title: String { style?.title ?? "Don't polish" }

    var style: WritingStyle? { WritingStyle(rawValue: rawValue) }

    var detail: String {
        switch self {
        case .casual: return "Relaxed, like a chat. No sign-offs."
        case .formal: return "Full sentences and careful punctuation."
        case .technical: return "Code, commands and names kept exactly."
        case .neutral: return "Standard written style."
        case .off: return "Typed exactly as heard."
        }
    }
}

/// What happens to music and videos while the user dictates.
enum OtherAudioMode: String, CaseIterable, Identifiable {
    case keep
    case lower
    case pause

    var id: String { rawValue }

    var title: String {
        switch self {
        case .keep: return "Keep playing"
        case .lower: return "Lower"
        case .pause: return "Pause"
        }
    }
}

struct AppStyle: Codable, Identifiable, Equatable {
    var bundleID: String
    var name: String
    var rule: AppStyleRule

    var id: String { bundleID }
}

/// User preferences in UserDefaults; API keys live in the Keychain.
@MainActor
final class SettingsStore: ObservableObject {
    private let defaults = UserDefaults.standard

    @Published var triggerKey: TriggerKey { didSet { defaults.set(triggerKey.rawValue, forKey: "triggerKey") } }
    @Published var language: String { didSet { defaults.set(language, forKey: "language") } }
    @Published var cleanupEnabled: Bool { didSet { defaults.set(cleanupEnabled, forKey: "cleanupEnabled") } }
    /// How much polishing changes, when it's on.
    @Published var polishLevel: PolishLevel { didSet { defaults.set(polishLevel.rawValue, forKey: "polishLevel") } }
    /// Styles the user picked for particular apps.
    @Published var appStyles: [AppStyle] {
        didSet { defaults.set(try? JSONEncoder().encode(appStyles), forKey: "appStyles") }
    }
    /// Polish on this Mac with Apple Intelligence, or with Claude. Kept per Mac, since whether
    /// Apple Intelligence can run depends on the Mac.
    @Published var cleanupEngine: CleanupEngine { didSet { defaults.set(cleanupEngine.rawValue, forKey: "cleanupEngine") } }
    /// Which model turns speech into text. Kept per Mac, since Parakeet is a download on each one.
    @Published var speechEngine: SpeechEngine { didSet { defaults.set(speechEngine.rawValue, forKey: "speechEngine") } }
    @Published var dictionaryText: String { didSet { defaults.set(dictionaryText, forKey: "dictionary") } }
    @Published var soundsEnabled: Bool { didSet { defaults.set(soundsEnabled, forKey: "soundsEnabled") } }
    /// Keep the mic open all the time so dictation starts instantly and catches the first word.
    @Published var alwaysReadyMic: Bool { didSet { defaults.set(alwaysReadyMic, forKey: "alwaysReadyMic") } }
    /// Send the app name and the text around the cursor to Claude, so it matches tone and spelling.
    @Published var useContext: Bool { didSet { defaults.set(useContext, forKey: "useContext") } }
    /// Add a word to the dictionary when the user respells it after Hushtype typed it.
    @Published var learnFromCorrections: Bool { didSet { defaults.set(learnFromCorrections, forKey: "learnFromCorrections") } }
    /// Spoken shortcuts that expand to saved text.
    @Published var snippets: [Snippet] {
        didSet { defaults.set(try? JSONEncoder().encode(snippets), forKey: "snippets") }
    }
    /// Save recent dictations on disk so they're there after a restart.
    @Published var keepHistory: Bool { didSet { defaults.set(keepHistory, forKey: "keepHistory") } }
    /// Double-tap the dictation key to keep listening without holding it.
    @Published var handsFree: Bool { didSet { defaults.set(handsFree, forKey: "handsFree") } }
    /// Lower or pause music and videos while dictating.
    @Published var otherAudio: OtherAudioMode { didSet { defaults.set(otherAudio.rawValue, forKey: "otherAudio") } }
    /// Which microphone to record from: "auto", "system", or a device UID.
    @Published var microphone: String { didSet { defaults.set(microphone, forKey: "microphone") } }
    /// How many days History keeps each dictation's recording, for "Transcribe again". 0 keeps none.
    @Published var keepRecordingsDays: Int { didSet { defaults.set(keepRecordingsDays, forKey: "keepRecordingsDays") } }
    /// How many days meetings keep their audio, for "Transcribe again". 0 deletes it once the
    /// transcript is written; -1 keeps it until the meeting is deleted.
    @Published var meetingAudioDays: Int { didSet { defaults.set(meetingAudioDays, forKey: "meetingAudioDays") } }
    /// The language meetings are in: "dictation" follows the dictation language, or a code such as
    /// "en", "en-IN" or "hi". Parakeet takes the languages it knows; Apple's engine the rest,
    /// including English as spoken in India.
    @Published var meetingLanguage: String { didSet { defaults.set(meetingLanguage, forKey: "meetingLanguage") } }
    /// Paste into the app the dictation started in, even if another one came to the front.
    @Published var pasteIntoStartApp: Bool { didSet { defaults.set(pasteIntoStartApp, forKey: "pasteIntoStartApp") } }
    /// For English, use Parakeet's streaming model, which writes while you talk.
    @Published var streamEnglish: Bool { didSet { defaults.set(streamEnglish, forKey: "streamEnglish") } }
    /// Mirror the dictionary, snippets and style settings to iCloud. Kept per Mac.
    @Published var iCloudSync: Bool { didSet { defaults.set(iCloudSync, forKey: "iCloudSync") } }
    /// Keep the Anthropic key in iCloud Keychain. Change it with `setKeySyncing(_:)`.
    @Published private(set) var syncAPIKey: Bool { didSet { defaults.set(syncAPIKey, forKey: "syncAPIKey") } }
    @Published var hasCompletedOnboarding: Bool { didSet { defaults.set(hasCompletedOnboarding, forKey: "hasCompletedOnboarding") } }
    /// Where setup resumes after Hushtype relaunches itself mid-onboarding.
    @Published var onboardingStep: Int { didSet { defaults.set(onboardingStep, forKey: "onboardingStep") } }

    init() {
        triggerKey = TriggerKey(rawValue: defaults.string(forKey: "triggerKey") ?? "") ?? .rightOption
        language = defaults.string(forKey: "language") ?? "auto"
        cleanupEnabled = defaults.object(forKey: "cleanupEnabled") as? Bool ?? true
        polishLevel = PolishLevel(rawValue: defaults.string(forKey: "polishLevel") ?? "") ?? .medium
        appStyles = (defaults.data(forKey: "appStyles")).flatMap { try? JSONDecoder().decode([AppStyle].self, from: $0) } ?? []
        cleanupEngine = CleanupEngine(rawValue: defaults.string(forKey: "cleanupEngine") ?? "") ?? .claude
        speechEngine = SpeechEngine(rawValue: defaults.string(forKey: "speechEngine") ?? "") ?? SpeechEngine.preferred
        dictionaryText = defaults.string(forKey: "dictionary") ?? ""
        soundsEnabled = defaults.object(forKey: "soundsEnabled") as? Bool ?? true
        alwaysReadyMic = defaults.bool(forKey: "alwaysReadyMic")
        useContext = defaults.object(forKey: "useContext") as? Bool ?? true
        learnFromCorrections = defaults.object(forKey: "learnFromCorrections") as? Bool ?? true
        snippets = (defaults.data(forKey: "snippets")).flatMap { try? JSONDecoder().decode([Snippet].self, from: $0) } ?? []
        keepHistory = defaults.object(forKey: "keepHistory") as? Bool ?? true
        handsFree = defaults.object(forKey: "handsFree") as? Bool ?? true
        // Earlier versions had an on/off switch for lowering other audio.
        let lowered = defaults.object(forKey: "lowerAudioWhileDictating") as? Bool ?? true
        otherAudio = OtherAudioMode(rawValue: defaults.string(forKey: "otherAudio") ?? "") ?? (lowered ? .lower : .keep)
        microphone = defaults.string(forKey: "microphone") ?? "auto"
        keepRecordingsDays = defaults.integer(forKey: "keepRecordingsDays")
        meetingLanguage = defaults.string(forKey: "meetingLanguage") ?? "dictation"
        meetingAudioDays = defaults.object(forKey: "meetingAudioDays") as? Int ?? 30
        pasteIntoStartApp = defaults.object(forKey: "pasteIntoStartApp") as? Bool ?? true
        streamEnglish = defaults.object(forKey: "streamEnglish") as? Bool ?? true
        iCloudSync = defaults.bool(forKey: "iCloudSync")
        syncAPIKey = defaults.bool(forKey: "syncAPIKey")
        hasCompletedOnboarding = defaults.bool(forKey: "hasCompletedOnboarding")
        onboardingStep = defaults.integer(forKey: "onboardingStep")
        if !defaults.bool(forKey: "migratedToAutoLanguage") {
            // Parakeet picks out 25 languages on its own, so choosing one of them adds nothing.
            // Hindi, Japanese and Chinese stay, since those go to Apple's engine.
            if speechEngine == .parakeet, language != "auto", ParakeetModel.languages.contains(language) {
                language = "auto"
                // didSet doesn't run during init.
                defaults.set(language, forKey: "language")
            }
            defaults.set(true, forKey: "migratedToAutoLanguage")
        }
        if defaults.string(forKey: "cleanupEngine") == nil {
            // First run of a version with the choice: people who already use Claude keep it,
            // everyone else starts on-device when this Mac supports it.
            cleanupEngine = .preferred(hasClaudeKey: !apiKey(.anthropic).isEmpty)
        }
    }

    var vocabulary: [String] { DictationPipeline.vocabulary(from: dictionaryText) }

    var microphoneChoice: InputDevices.Choice { InputDevices.Choice(stored: microphone) }

    /// The rule for an app, or nil when Hushtype picks.
    func appStyle(for bundleID: String) -> AppStyle? {
        appStyles.first { $0.bundleID == bundleID }
    }

    func setAppStyle(_ rule: AppStyleRule, bundleID: String, name: String) {
        if let index = appStyles.firstIndex(where: { $0.bundleID == bundleID }) {
            appStyles[index].rule = rule
        } else {
            appStyles.append(AppStyle(bundleID: bundleID, name: name, rule: rule))
        }
    }

    func removeAppStyle(bundleID: String) {
        appStyles.removeAll { $0.bundleID == bundleID }
    }

    /// Appends terms that aren't in the dictionary yet, one per line.
    func addToDictionary(_ terms: [String]) {
        var known = Set(vocabulary.map { $0.lowercased() })
        var text = dictionaryText
        for term in terms where known.insert(term.lowercased()).inserted {
            if !text.isEmpty && !text.hasSuffix("\n") { text += "\n" }
            text += term
        }
        dictionaryText = text
    }

    var transcriptionOptions: TranscriptionOptions {
        TranscriptionOptions(language: language == "auto" ? nil : language, vocabulary: vocabulary)
    }

    var meetingTranscriptionOptions: TranscriptionOptions {
        guard meetingLanguage != "dictation" else { return transcriptionOptions }
        return TranscriptionOptions(language: meetingLanguage, vocabulary: vocabulary)
    }

    /// Whether API keys go to iCloud Keychain right now.
    private var keysSynced: Bool { iCloudSync && syncAPIKey }

    func apiKey(_ service: APIService) -> String {
        Keychain.read(account: service.rawValue, synced: keysSynced) ?? ""
    }

    func setAPIKey(_ value: String, for service: APIService) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            Keychain.delete(account: service.rawValue, synced: keysSynced)
        } else if !Keychain.write(trimmed, account: service.rawValue, synced: keysSynced) {
            Keychain.write(trimmed, account: service.rawValue)
        }
        objectWillChange.send()
    }

    /// Moves the saved keys into or out of iCloud Keychain. Returns false, leaving everything as it
    /// was, when iCloud Keychain isn't available to this build.
    @discardableResult
    func setKeySyncing(_ on: Bool) -> Bool {
        let wasSynced = keysSynced
        for service in APIService.allCases {
            let key = Keychain.read(account: service.rawValue, synced: wasSynced) ?? ""
            guard !key.isEmpty else { continue }
            if !Keychain.write(key, account: service.rawValue, synced: on && iCloudSync) { return false }
        }
        syncAPIKey = on
        return true
    }

    /// Command mode uses the chosen engine even with polishing turned off. Nil when Claude is
    /// chosen and there's no key.
    func makeAssistant() -> (any TranscriptPolisher)? {
        switch cleanupEngine {
        case .onDevice:
            return OnDeviceCleaner()
        case .claude:
            let key = apiKey(.anthropic)
            return key.isEmpty ? nil : TranscriptCleaner(apiKey: key)
        }
    }

    /// The polisher for dictations, or nil when polishing is off or Claude has no key. On-device
    /// polishing is returned even when Apple Intelligence is off, so the notice after a dictation
    /// says how to turn it on.
    func makeCleaner() -> (any TranscriptPolisher)? {
        guard cleanupEnabled else { return nil }
        return makeAssistant()
    }

    /// Whether polishing will actually run with the current choice.
    var polishReady: Bool {
        switch cleanupEngine {
        case .onDevice: return OnDeviceCleaner.availability == .available
        case .claude: return !apiKey(.anthropic).isEmpty
        }
    }
}
