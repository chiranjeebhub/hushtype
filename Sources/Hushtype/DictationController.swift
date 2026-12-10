import AppKit
import Carbon.HIToolbox
import HushtypeCore
import os

/// Runs one dictation at a time: hold key → record and transcribe live → polish → paste.
@MainActor
final class DictationController: ObservableObject {
    enum Phase: Equatable {
        case idle
        case recording
        case transcribing
        case cleaning
        case error(String)
        /// A short, non-blocking message after a dictation, like "Claude was slow".
        case notice(String)

        var menuBarSymbol: String {
            switch self {
            case .idle: return "waveform"
            case .recording: return "mic.fill"
            case .transcribing, .cleaning: return "ellipsis.circle"
            case .error: return "exclamationmark.triangle"
            case .notice: return "waveform"
            }
        }
    }

    /// Taps shorter than this are treated as accidental and discarded.
    private static let minimumRecordingSeconds = 0.3
    /// How long the mic stays open after a dictation, so back-to-back ones start instantly.
    private static let warmAfterUse: Duration = .seconds(30)

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var level: Float = 0
    @Published private(set) var history: [DictationResult] = []
    @Published private(set) var hotkeyActive = false
    /// The current recording is a spoken command for the selected text, not dictation.
    @Published private(set) var isCommand = false
    /// A double-tap is keeping the mic open without the key held.
    @Published private(set) var isHandsFree = false
    /// The words heard so far, shown in the pill while the key is held (Parakeet only).
    @Published private(set) var partialText = ""
    /// History items being transcribed again right now.
    @Published private(set) var retranscribing: Set<UUID> = []

    private let settings: SettingsStore
    private let hotkey = HotkeyMonitor()
    private let recorder = AudioRecorder()
    private lazy var overlay = OverlayPanel(controller: self)
    private var pipelineTask: Task<Void, Never>?
    private var transcription: (any LiveTranscription)?
    /// Said once after a dictation when Parakeet was chosen but Apple's engine had to stand in.
    private var engineNotice: String?
    /// Whether "Parakeet is still downloading" was said already; once is enough.
    private var saidParakeetDownloading = false
    /// Which recording the live words belong to, so a late preview can't land on the next one.
    private var partialToken = UUID()
    /// The app and text around the cursor, read in the background when the key goes down.
    private var focusCapture: Task<(context: DictationContext, field: FocusedField?), Never>?
    private var errorDismissTask: Task<Void, Never>?
    private var coolDownTask: Task<Void, Never>?
    /// The mic is always closed while the Mac is asleep or the screen is locked. The two are
    /// tracked apart, since the Mac wakes (and would reopen the mic) before the screen unlocks.
    private var asleep = false
    private var screenLocked = false
    private var micSuspended: Bool { asleep || screenLocked }
    private var systemObservers: [NSObjectProtocol] = []
    /// ⌃⌘V pastes the last dictation again, for when a paste missed.
    private var pasteLastShortcut: GlobalShortcut?
    private let ducker = OutputDucker()
    private let mediaPauser = MediaPauser()
    /// The audio of the dictation in progress, kept in memory so a failed one can be tried again
    /// and, when History keeps recordings, saved.
    private var clip: RecordingClip?
    /// The mic cut out partway through this dictation, and what it heard is being used.
    private var micCutOut = false
    /// Dictations shorter than this that come out empty end quietly; longer ones say so.
    private static let sayNothingHeardAfter = 1.0
    private let awake = AwakeGuard()
    private var duckTask: Task<Void, Never>?
    /// The app in front when the key went down, which the text goes back to.
    private var startApp: NSRunningApplication?
    /// The last paste, so a dictation straight after it (no typing or clicking in between)
    /// continues it with a space and the right capital.
    private var lastPaste: (pid: pid_t, text: String, revision: Int)?

    init(settings: SettingsStore) {
        self.settings = settings
        hotkey.onPress = { [weak self] in Task { @MainActor in self?.beginRecording() } }
        hotkey.onRelease = { [weak self] in Task { @MainActor in self?.finishRecording() } }
        hotkey.onCancel = { [weak self] in Task { @MainActor in self?.cancelRecording() } }
        hotkey.onCommand = { [weak self] in Task { @MainActor in self?.switchToCommand() } }
        hotkey.onLock = { [weak self] in Task { @MainActor in self?.lockHandsFree() } }
        recorder.onLevel = { [weak self] value in Task { @MainActor in self?.level = value } }
        recorder.onNoAudio = { [weak self] seconds in
            MainActor.assumeIsolated { self?.micStoppedResponding(recordedSeconds: seconds) }
        }
        recorder.setInputChoice(settings.microphoneChoice)
        observeSleepAndLock()
        if settings.keepHistory { history = HistoryStore.load() }
        pruneRecordings()
        pasteLastShortcut = GlobalShortcut(keyCode: kVK_ANSI_V, modifiers: controlKey | cmdKey) { [weak self] in
            Task { @MainActor in self?.pasteLast() }
        }
    }

    var statusLine: String {
        if !hotkeyActive { return "Finish setup to turn on the dictation key" }
        switch phase {
        case .idle: return "Hold \(settings.triggerKey.displayName) to dictate"
        case .recording:
            if isHandsFree { return "Listening hands-free. Tap \(settings.triggerKey.displayName) to finish." }
            return isCommand ? "Listening for a command…" : "Listening…"
        case .transcribing: return "Transcribing…"
        case .cleaning: return "Polishing…"
        case .error(let message), .notice(let message): return message
        }
    }

    /// Starts the hotkey listener. Safe to call again after permissions or the trigger key change.
    func start() {
        hotkey.triggerKey = settings.triggerKey
        hotkey.handsFreeEnabled = settings.handsFree
        // The event tap runs on the Accessibility grant. Creating it before that would make macOS ask for
        // Input Monitoring instead, which it refuses without a prompt.
        hotkeyActive = AXIsProcessTrusted() && hotkey.start()
        prepareSpeechModel()
        applyMicMode()
    }

    /// Opens or readies the mic to match the "Always-ready microphone" setting. Call again
    /// whenever that setting or the microphone permission changes.
    func applyMicMode() {
        guard Permission.microphone.isGranted, !micSuspended, phase != .recording else { return }
        if settings.alwaysReadyMic {
            coolDownTask?.cancel()
            try? recorder.warmUp()
        } else if recorder.isWarm {
            scheduleCoolDown()
        } else {
            recorder.prepare()
        }
    }

    private func scheduleCoolDown() {
        coolDownTask?.cancel()
        guard !settings.alwaysReadyMic else { return }
        coolDownTask = Task { [weak self] in
            try? await Task.sleep(for: Self.warmAfterUse)
            guard !Task.isCancelled, let self, self.phase != .recording else { return }
            self.recorder.coolDown()
            self.recorder.prepare()
        }
    }

    private func observeSleepAndLock() {
        let workspace = NSWorkspace.shared.notificationCenter
        let distributed = DistributedNotificationCenter.default()
        func on(_ change: @escaping @Sendable @MainActor (DictationController) -> Void) -> @Sendable (Notification) -> Void {
            { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    let wasSuspended = self.micSuspended
                    change(self)
                    if self.micSuspended != wasSuspended { self.suspendMic(self.micSuspended) }
                }
            }
        }
        systemObservers = [
            workspace.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main,
                                  using: on { $0.asleep = true }),
            workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main,
                                  using: on { $0.asleep = false }),
            distributed.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main,
                                    using: on { $0.screenLocked = true }),
            distributed.addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main,
                                    using: on { $0.screenLocked = false }),
        ]
    }

    private func suspendMic(_ suspended: Bool) {
        if suspended {
            coolDownTask?.cancel()
            if phase == .recording { cancelRecording() }
            recorder.coolDown()
        } else {
            // The old engine can still point at a mic that changed while the Mac slept.
            if phase != .recording { recorder.rebuild() }
            applyMicMode()
        }
    }

    /// Call when the microphone setting changes.
    func applyMicrophoneSetting() {
        recorder.setInputChoice(settings.microphoneChoice)
        applyMicMode()
    }

    /// The mic gave no audio even after the recorder reopened it. If it cut out partway through,
    /// what it heard until then is still transcribed and inserted, rather than thrown away.
    private func micStoppedResponding(recordedSeconds: Double) {
        guard phase == .recording else { return }
        guard recordedSeconds >= Self.sayNothingHeardAfter, !isCommand else {
            cancelRecording()
            show(error: "Hushtype can't hear your microphone. Check the input in System Settings › Sound.")
            return
        }
        micCutOut = true
        hotkey.reset()
        finishRecording()
    }

    /// Downloads the on-device speech model in the background if this language doesn't have it yet.
    /// Apple's model is kept ready even with Parakeet chosen, since it stands in while Parakeet
    /// downloads and for languages Parakeet doesn't know.
    func prepareSpeechModel() {
        let language = settings.transcriptionOptions.language
        Task.detached {
            if await AppleSpeechModel.status(language: language) == .notInstalled {
                try? await AppleSpeechModel.install(language: language)
            }
        }
        guard settings.speechEngine == .parakeet else { return }
        let streaming = usesStreamingModel
        if streaming, StreamingModel.isOnDisk {
            // English goes to the streaming model, so Parakeet v3 only loads when it's needed.
            StreamingModel.shared.warmUp()
        } else if ParakeetModel.isOnDisk {
            ParakeetModel.shared.warmUp()
        } else if settings.hasCompletedOnboarding, ParakeetModel.shared.state == .notInstalled {
            // Parakeet is the default; Apple's engine covers dictation until the download is done.
            ParakeetModel.shared.install()
        }
        if streaming, settings.hasCompletedOnboarding, ParakeetModel.isOnDisk,
           StreamingModel.shared.state == .notInstalled {
            // The streaming model comes second, once v3 is in place to cover English meanwhile.
            StreamingModel.shared.install()
        }
    }

    /// English dictation with Parakeet and "write while I talk" on.
    private var usesStreamingModel: Bool {
        settings.speechEngine == .parakeet && settings.streamEnglish
            && StreamingModel.covers(language: settings.transcriptionOptions.language)
    }

    /// Parakeet when it's chosen, downloaded and knows the language; Apple's engine otherwise.
    /// Languages Parakeet doesn't know (Hindi, Japanese, Chinese) go to Apple's engine quietly.
    private func makeTranscription(nearbyTerms: @escaping @Sendable () async -> [String]) -> any LiveTranscription {
        engineNotice = nil
        partialToken = UUID()
        if usesStreamingModel, let session = StreamingModel.shared.session(terms: settings.vocabulary) {
            let token = partialToken
            return StreamingTranscriber(session: session) { [weak self] text in
                Task { @MainActor in self?.showPartial(text, token: token) }
            }
        }
        if usesStreamingModel, StreamingModel.shared.state == .notInstalled, ParakeetModel.isOnDisk {
            StreamingModel.shared.install()
        }
        if settings.speechEngine == .parakeet, ParakeetModel.supports(language: settings.transcriptionOptions.language) {
            let parakeet = ParakeetModel.shared
            if let manager = parakeet.managerForDictation() {
                let check = parakeet.dictionaryCheck(for: settings.vocabulary)
                let token = partialToken
                return ParakeetTranscriber(manager: manager, dictionaryCheck: { await check?.value }) { [weak self] text in
                    Task { @MainActor in self?.showPartial(text, token: token) }
                }
            }
            switch parakeet.state {
            case .downloading, .preparing:
                if !saidParakeetDownloading {
                    saidParakeetDownloading = true
                    engineNotice = "Parakeet is still downloading, so Apple's engine took this one."
                }
            case .failed:
                engineNotice = "Parakeet couldn't start, so Apple's engine took this one. See Settings › Dictation."
            case .notInstalled, .ready:
                engineNotice = "Parakeet is downloading now. Apple's engine takes over until it's ready."
                parakeet.install()
            }
        }
        return AppleSpeechTranscriber(options: settings.transcriptionOptions, nearbyTerms: nearbyTerms)
    }

    private func showPartial(_ text: String, token: UUID) {
        guard token == partialToken, phase == .recording || phase == .transcribing, !isCommand else { return }
        partialText = text
    }

    func restartHotkey() {
        // Restarting forgets the held key, so its release would never end a recording.
        if phase == .recording { cancelRecording() }
        hotkey.stop()
        start()
    }

    /// Call when the hands-free setting changes. Takes effect without restarting the listener.
    func applyHandsFreeSetting() {
        hotkey.handsFreeEnabled = settings.handsFree
    }

    /// Types the most recent dictation again at the cursor.
    func pasteLast(delay: Double = 0) {
        guard let last = history.first(where: { !$0.text.isEmpty }) else { return NSSound.beep() }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { TextInserter.insert(last.text) }
    }

    func clearHistory() {
        history.removeAll()
        HistoryStore.erase()
        RecordingArchive.eraseAll()
    }

    /// Call when the "keep history" setting changes.
    func applyHistorySetting() {
        if settings.keepHistory { HistoryStore.save(history) } else { HistoryStore.erase() }
    }

    /// Call when "Keep recordings" changes. Deletes recordings past the new limit.
    func applyRecordingsSetting() {
        pruneRecordings()
    }

    /// Deletes recordings older than the setting allows. A dictation that couldn't be transcribed
    /// keeps its recording for at least a day, so it can be tried again.
    private func pruneRecordings() {
        let days = settings.keepRecordingsDays
        let failedCutoff = Date().addingTimeInterval(-86_400)
        var referenced: Set<String> = []
        for item in history {
            guard let file = item.audioFile else { continue }
            let failedRecently = item.text.isEmpty && item.date > failedCutoff
            if failedRecently || (days > 0 && item.date > Date().addingTimeInterval(-Double(days) * 86_400)) {
                referenced.insert(file)
            }
        }
        let removed = RecordingArchive.prune(keepingDays: max(days, referenced.isEmpty ? 0 : 1), referenced: referenced)
        guard !removed.isEmpty else { return }
        var changed = false
        for index in history.indices {
            if let file = history[index].audioFile, removed.contains(file) {
                history[index].audioFile = nil
                changed = true
            }
        }
        // Failed dictations whose recording is gone have nothing left to show.
        let before = history.count
        history.removeAll { $0.text.isEmpty && $0.audioFile == nil }
        if (changed || history.count != before), settings.keepHistory { HistoryStore.save(history) }
    }

    func copyToClipboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    // MARK: - Pipeline

    private func beginRecording() {
        guard phase == .idle || isError || isNotice else { return }
        errorDismissTask?.cancel()
        coolDownTask?.cancel()
        finishWatchingForCorrections()
        let capture = captureFocus()
        let session = makeTranscription {
            await capture?.value.context.nearbyTerms ?? []
        }
        let clip = RecordingClip()
        do {
            try recorder.start { buffer in
                session.append(buffer)
                clip.append(buffer)
            }
            transcription = session
            focusCapture = capture
            self.clip = clip
            micCutOut = false
            settings.makeCleaner()?.prewarm(level: settings.polishLevel, keepsVerbatim: !settings.snippets.isEmpty)
            phase = .recording
            startApp = NSWorkspace.shared.frontmostApplication
            overlay.show()
            if settings.soundsEnabled { Chime.playStart() }
            awake.hold()
            if settings.otherAudio != .keep {
                // Waits out a tap's length, so a quick tap or a double-tap's first press doesn't touch the music.
                let mode = settings.otherAudio
                duckTask = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(HotkeyGesture.tapMaximum))
                    guard !Task.isCancelled, let self, self.phase == .recording else { return }
                    if mode == .pause { self.mediaPauser.pause() } else { self.ducker.lower() }
                }
            }
        } catch {
            session.cancel()
            hotkey.reset()
            show(error: error.localizedDescription)
        }
    }

    private func lockHandsFree() {
        guard phase == .recording else { return }
        isHandsFree = true
    }

    private func cancelRecording() {
        hotkey.reset()
        guard phase == .recording else { return }
        _ = recorder.stop()
        endRecordingEnvironment()
        scheduleCoolDown()
        transcription?.cancel()
        transcription = nil
        focusCapture = nil
        clip = nil
        reset()
    }

    /// Starts reading the frontmost app, its selection, and (when context is on) the text around
    /// its cursor.
    private func captureFocus() -> Task<(context: DictationContext, field: FocusedField?), Never>? {
        let app = FocusReader.frontmostApp()
        // Hushtype's own windows aren't a dictation target worth describing.
        guard app.bundleID != Bundle.main.bundleIdentifier else { return nil }
        let includeText = settings.useContext
        return Task.detached(priority: .userInitiated) {
            FocusReader.capture(appName: app.name, bundleID: app.bundleID, pid: app.pid, includeText: includeText)
        }
    }

    private func switchToCommand() {
        guard phase == .recording, !isCommand else { return }
        isCommand = true
        partialText = ""
        if settings.soundsEnabled { Chime.playStart() }
    }

    private func finishRecording() {
        guard phase == .recording else { return }
        let releasedAt = Date()
        // The mic delivers audio in buffers, and the one holding the last syllable is still
        // filling when the key comes up. Keep listening for one buffer's worth before closing.
        // The phase moves on now, so a new press during the wait is ignored.
        phase = .transcribing
        let tail = recorder.tailSeconds
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(tail))
            self?.completeRecording(releasedAt: releasedAt)
        }
    }

    private func endRecordingEnvironment() {
        duckTask?.cancel()
        duckTask = nil
        ducker.restore()
        mediaPauser.resume()
        awake.release()
    }

    private func completeRecording(releasedAt: Date) {
        guard phase == .transcribing, transcription != nil else { return }
        let seconds = recorder.stop()
        endRecordingEnvironment()
        scheduleCoolDown()
        if settings.soundsEnabled { Chime.playStop() }
        guard let session = transcription else { return reset() }
        transcription = nil
        let capture = focusCapture
        focusCapture = nil
        let clip = self.clip
        self.clip = nil
        let cutOut = micCutOut
        micCutOut = false
        guard seconds >= Self.minimumRecordingSeconds else {
            session.cancel()
            reset()
            return
        }

        if isCommand { return runCommand(session, capture: capture, releasedAt: releasedAt) }
        let cleaner = settings.makeCleaner()
        let vocabulary = settings.vocabulary
        let useContext = settings.useContext
        let snippets = settings.snippets
        let level = settings.polishLevel
        let appStyles = settings.appStyles
        // Parakeet punctuates and capitalizes well, so a clean sentence of a few more words can skip polishing.
        let shortPhraseWords = session is ParakeetTranscriber || session is StreamingTranscriber ? 16 : 8
        let removeFillers = session is StreamingTranscriber || settings.transcriptionOptions.language == "en"
        let engineName = Self.engineName(of: session)
        let language = session is AppleSpeechTranscriber ? settings.transcriptionOptions.language : nil
        // The controller lives for the whole app session, so capturing it strongly is fine.
        pipelineTask = Task {
            do {
                let transcript = try await session.finish()
                let transcribedAt = Date()
                let captured = await capture?.value
                var context = useContext ? captured?.context : nil
                let rule = captured?.context.bundleID.flatMap { id in appStyles.first { $0.bundleID == id } }?.rule
                if let style = rule?.style {
                    // The user's pick for this app goes to the polisher even with context off;
                    // without context, only the style is sent, not the app or its text.
                    if context == nil { context = DictationContext() }
                    context?.styleOverride = style
                }
                let pipeline = DictationPipeline(cleaner: rule == .off ? nil : cleaner, vocabulary: vocabulary,
                                                 context: context, snippets: snippets, level: level,
                                                 shortPhraseWords: shortPhraseWords, removeFillers: removeFillers)
                var result = try await pipeline.polish(transcript, releasedAt: releasedAt,
                                                       transcribedAt: transcribedAt) {
                    // Only while still waiting: a fast reply can land before this hop runs, and
                    // must not leave the menu bar stuck on "Polishing…".
                    Task { @MainActor in if self.phase == .transcribing { self.phase = .cleaning } }
                }
                result.engineName = engineName
                result.language = language
                if cutOut, result.fallbackReason == nil {
                    result.fallbackReason = "Your mic cut out, so Hushtype stopped there and inserted what it heard."
                }
                deliver(result, into: captured)
                if settings.keepRecordingsDays > 0, let clip { saveRecording(clip, for: result.id) }
            } catch HushtypeError.noSpeech {
                if seconds >= Self.sayNothingHeardAfter {
                    show(notice: cutOut ? "Your mic cut out before Hushtype heard any words."
                                        : "Hushtype didn't catch any words.")
                } else {
                    reset()
                }
            } catch is CancellationError {
                reset()
            } catch {
                // Keep the recording so the dictation isn't lost: History can transcribe it again.
                let message = error.localizedDescription
                if let clip {
                    let appName = await capture?.value.context.appName
                    keepFailedDictation(clip, reason: message, engineName: engineName, language: language,
                                        appName: appName)
                    show(error: "\(message) Your recording is in History, where you can try it again.")
                } else {
                    show(error: message)
                }
            }
        }
    }

    private static func engineName(of session: any LiveTranscription) -> String {
        session is AppleSpeechTranscriber ? SpeechEngine.apple.title : SpeechEngine.parakeet.title
    }

    // MARK: - Recordings

    private func saveRecording(_ clip: RecordingClip, for id: UUID) {
        Task {
            guard let name = await RecordingArchive.save(clip, id: id) else { return }
            guard let index = history.firstIndex(where: { $0.id == id }) else {
                // The dictation left History meanwhile (cleared), so its recording goes too.
                pruneRecordings()
                return
            }
            history[index].audioFile = name
            if settings.keepHistory { HistoryStore.save(history) }
        }
    }

    /// Puts a dictation that couldn't be transcribed into History with its recording, so it can
    /// be tried again from there.
    private func keepFailedDictation(_ clip: RecordingClip, reason: String, engineName: String, language: String?,
                                     appName: String?) {
        let item = DictationResult(raw: "", cleaned: "", timings: DictationTimings(transcribe: 0, total: 0),
                                   appName: appName, fallbackReason: reason, engineName: engineName, language: language)
        history.insert(item, at: 0)
        if history.count > HistoryStore.limit { history.removeLast(history.count - HistoryStore.limit) }
        saveRecording(clip, for: item.id)
    }

    /// Transcribes a kept recording again, with `engine` and (for Apple's engine) `language`, and
    /// polishes it the way a dictation is polished, without the app's context. The new text
    /// replaces the old, which is kept among the earlier versions.
    func transcribeAgain(_ id: UUID, engine: SpeechEngine, language: String?) {
        guard let item = history.first(where: { $0.id == id }), let file = item.audioFile,
              !retranscribing.contains(id) else { return }
        retranscribing.insert(id)
        let session: any LiveTranscription
        let usedEngine: SpeechEngine
        if engine == .parakeet, let manager = ParakeetModel.shared.managerForDictation() {
            let check = ParakeetModel.shared.dictionaryCheck(for: settings.vocabulary)
            session = ParakeetTranscriber(manager: manager, dictionaryCheck: { await check?.value })
            usedEngine = .parakeet
        } else {
            session = AppleSpeechTranscriber(options: TranscriptionOptions(language: language,
                                                                           vocabulary: settings.vocabulary))
            usedEngine = .apple
        }
        let pipeline = DictationPipeline(cleaner: settings.makeCleaner(), vocabulary: settings.vocabulary,
                                         snippets: settings.snippets, level: settings.polishLevel,
                                         shortPhraseWords: usedEngine == .parakeet ? 16 : 8,
                                         removeFillers: usedEngine == .parakeet || language == "en")
        Task {
            defer { retranscribing.remove(id) }
            do {
                let buffers = try await Task.detached(priority: .userInitiated) { try RecordingArchive.load(file) }.value
                buffers.forEach(session.append)
                let transcript = try await session.finish()
                let result = try await pipeline.polish(transcript, releasedAt: Date())
                guard let index = history.firstIndex(where: { $0.id == id }) else { return }
                history[index] = history[index].replacingText(raw: result.raw, cleaned: result.cleaned,
                                                              engineName: usedEngine.title,
                                                              language: usedEngine == .apple ? language : nil)
                if settings.keepHistory { HistoryStore.save(history) }
            } catch HushtypeError.noSpeech {
                show(notice: "Hushtype didn't catch any words in that recording.")
            } catch {
                session.cancel()
                show(error: error.localizedDescription)
            }
        }
    }

    /// Command mode: the speech is an instruction for the selected text, or for new text at the
    /// cursor when nothing is selected. The result replaces the selection.
    private func runCommand(_ session: any LiveTranscription,
                            capture: Task<(context: DictationContext, field: FocusedField?), Never>?,
                            releasedAt: Date) {
        guard let assistant = settings.makeAssistant() else {
            session.cancel()
            return show(error: "Add your Anthropic key in Settings to use commands, or switch polishing to on-device.")
        }
        let vocabulary = settings.vocabulary
        pipelineTask = Task {
            do {
                let instruction = try await session.finish()
                let transcribedAt = Date()
                let captured = await capture?.value
                var context = captured?.context ?? DictationContext()
                if !context.hasSelection, let copied = await TextInserter.copySelection() {
                    // Apps that don't expose their selection to Accessibility still copy it.
                    context.selectedText = copied
                }
                phase = .cleaning
                let pipeline = DictationPipeline(cleaner: assistant, vocabulary: vocabulary, context: context)
                var result = try await pipeline.command(instruction, selection: context.selectedText,
                                                        releasedAt: releasedAt, transcribedAt: transcribedAt)
                if !context.hasSelection {
                    result = DictationResult(id: result.id, raw: result.raw, cleaned: context.fit(result.cleaned),
                                             date: result.date, timings: result.timings, kind: .command,
                                             appName: result.appName)
                }
                deliver(result, into: captured)
            } catch HushtypeError.noSpeech {
                reset()
            } catch {
                show(error: error.localizedDescription)
            }
        }
    }

    private func deliver(_ result: DictationResult, into target: (context: DictationContext, field: FocusedField?)?) {
        history.insert(result, at: 0)
        if history.count > HistoryStore.limit { history.removeLast(history.count - HistoryStore.limit) }
        if settings.keepHistory { HistoryStore.save(history) }
        reset()
        let app = startApp
        startApp = nil
        var text = result.text
        if result.kind == .dictation, let last = lastPaste, last.pid == app?.processIdentifier,
           last.revision == hotkey.inputRevision, target?.context.textBefore.isEmpty ?? true,
           !(target?.context.hasSelection ?? false) {
            // Nothing was typed or clicked since the last dictation went in, so this one carries
            // on from it. The app didn't show its text, so go by what Hushtype pasted.
            text = DictationContext(textBefore: last.text).fit(text)
        }
        let notice = result.fallbackReason ?? engineNotice
        engineNotice = nil
        Task {
            guard await bringBack(app) else {
                lastPaste = nil
                show(notice: "You switched apps, so nothing was pasted. Press ⌃⌘V to paste it.")
                return
            }
            TextInserter.insert(text)
            lastPaste = app.map { (pid: $0.processIdentifier, text: text, revision: self.hotkey.inputRevision) }
            if let notice { show(notice: notice) }
            if let field = target?.field, let location = target?.context.selectionLocation {
                watchForCorrections(PendingCorrection(field: field, location: location, inserted: text))
            } else if settings.learnFromCorrections {
                learningLog.info("No text field to watch for corrections in \(target?.context.appName ?? "this app", privacy: .public)")
            }
        }
    }

    /// Brings the app the dictation started in back to the front, when something else came up
    /// while the user was talking (a notification, a window that popped up). False when it's gone
    /// or didn't come back within half a second; then nothing should be pasted.
    private func bringBack(_ app: NSRunningApplication?) async -> Bool {
        guard settings.pasteIntoStartApp, let app, app.bundleIdentifier != Bundle.main.bundleIdentifier,
              NSWorkspace.shared.frontmostApplication?.processIdentifier != app.processIdentifier else { return true }
        guard !app.isTerminated, app.activate() else { return false }
        for _ in 0..<50 {
            try? await Task.sleep(for: .milliseconds(10))
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier {
                // A moment for its window to take keyboard focus before the paste.
                try? await Task.sleep(for: .milliseconds(50))
                return true
            }
        }
        return false
    }

    // MARK: - Learning from corrections

    struct PendingCorrection: Sendable {
        let id = UUID()
        let field: FocusedField
        let location: Int
        let inserted: String
    }

    /// How long after a paste Hushtype keeps an eye on the field.
    private static let correctionWatchSeconds = 90.0
    private let learningLog = Logger(subsystem: "app.hushtype.Hushtype", category: "learning")
    private let returnKeyTap = ReturnKeyTap()
    private var pendingCorrection: PendingCorrection?
    private var correctionTask: Task<Void, Never>?
    /// Fixes in the latest settled read of the field, learned when the watch ends.
    private var correctionCandidate: [CorrectionLearner.Correction] = []
    /// The previous poll, so a read only counts once the field has held still for a second.
    private var lastCorrectionRead: String?
    private var failedCorrectionReads = 0

    /// Follows the field after pasting, so a word the user respells joins the dictionary. It reads
    /// the field every second, and right as Return goes down: chat apps send and clear the text on
    /// Return, often a moment after the fix. The fixes are learned once the text is gone, when the
    /// next dictation starts, or after a minute and a half.
    private func watchForCorrections(_ pending: PendingCorrection) {
        stopWatchingForCorrections()
        guard settings.learnFromCorrections else { return }
        pendingCorrection = pending
        correctionCandidate = []
        lastCorrectionRead = nil
        failedCorrectionReads = 0
        learningLog.info("Watching \(pending.inserted.count) characters at \(pending.location) for corrections")

        returnKeyTap.start(read: { Self.readCorrectionWindow(pending) }) { [weak self] window in
            Task { @MainActor in self?.considerCorrectionRead(window, of: pending, settled: true, source: "Return") }
        }
        correctionTask = Task { [weak self] in
            let deadline = Date().addingTimeInterval(Self.correctionWatchSeconds)
            while Date() < deadline {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                let window = await Task.detached(priority: .utility) { Self.readCorrectionWindow(pending) }.value
                guard !Task.isCancelled, let self else { return }
                if !self.considerCorrectionRead(window, of: pending, settled: false, source: "poll") {
                    // The text is gone. A Return read may still be on its way to the main actor.
                    try? await Task.sleep(for: .milliseconds(300))
                    guard !Task.isCancelled else { return }
                    break
                }
            }
            self?.finishWatchingForCorrections(readAgain: false)
        }
    }

    /// Reads the stretch of the field around the dictation. Runs off the main thread.
    nonisolated private static func readCorrectionWindow(_ pending: PendingCorrection) -> String? {
        let length = (pending.inserted as NSString).length
        let start = max(0, pending.location - 60)
        var range = NSRange(location: start, length: pending.location - start + length + 120)
        if let count = pending.field.characterCount {
            // Asking past the end fails in most apps.
            range.length = max(0, min(range.length, count - start))
        }
        return pending.field.text(in: range)
    }

    /// Takes in one read of the field. Returns false once the dictation is no longer there.
    @discardableResult
    private func considerCorrectionRead(_ window: String?, of pending: PendingCorrection,
                                        settled: Bool, source: String) -> Bool {
        guard pendingCorrection?.id == pending.id else { return false }
        guard let window else {
            failedCorrectionReads += 1
            learningLog.info("Couldn't read the field (\(source, privacy: .public))")
            // The field went away, like a chat box replaced after sending.
            return failedCorrectionReads < 3
        }
        failedCorrectionReads = 0
        let analysis = CorrectionLearner.analyze(inserted: pending.inserted, edited: window)
        guard analysis.isPresent else {
            learningLog.info("Dictation no longer in the field (\(source, privacy: .public))")
            return false
        }
        // A poll mid-word could catch half a fix, so it only counts once the field held still.
        let counts = settled || window == lastCorrectionRead
        if counts { correctionCandidate = analysis.corrections }
        lastCorrectionRead = window
        if !analysis.corrections.isEmpty {
            learningLog.info("Read \(analysis.corrections.count) fix(es) (\(source, privacy: .public), counted: \(counts))")
        }
        return true
    }

    private func stopWatchingForCorrections() {
        correctionTask?.cancel()
        correctionTask = nil
        returnKeyTap.stop()
        pendingCorrection = nil
    }

    /// Learns what the watch found and stops watching. Called when the next dictation starts
    /// (after one last look, off the main thread) and when the watch runs out or the text is gone.
    private func finishWatchingForCorrections(readAgain: Bool = true) {
        guard let pending = pendingCorrection else { return stopWatchingForCorrections() }
        correctionTask?.cancel()
        correctionTask = nil
        returnKeyTap.stop()
        guard readAgain else { return concludeWatch(pending) }
        Task { [weak self] in
            let window = await Task.detached(priority: .utility) { Self.readCorrectionWindow(pending) }.value
            self?.considerCorrectionRead(window, of: pending, settled: true, source: "final")
            self?.concludeWatch(pending)
        }
    }

    private func concludeWatch(_ pending: PendingCorrection) {
        guard pendingCorrection?.id == pending.id else { return }
        let corrections = correctionCandidate
        pendingCorrection = nil
        correctionCandidate = []
        lastCorrectionRead = nil
        learn(from: corrections)
    }

    private func learn(from corrections: [CorrectionLearner.Correction]) {
        let known = Set(settings.vocabulary.map { $0.lowercased() })
        let learned = corrections.filter { Self.worthLearning($0, known: known) }.map(\.to)
        learningLog.info("Watch ended: \(corrections.count) fix(es), \(learned.count) worth learning")
        guard !learned.isEmpty else { return }
        learningLog.info("Learned \(learned.joined(separator: ", "), privacy: .private)")
        settings.addToDictionary(learned)
        if phase == .idle || isNotice {
            let names = learned.map { "“\($0)”" }.joined(separator: ", ")
            show(notice: "Learned \(names). It's in your dictionary now.")
        }
    }

    /// Respellings to remember: names and jargon, not everyday word swaps.
    static func worthLearning(_ correction: CorrectionLearner.Correction, known: Set<String>) -> Bool {
        let word = correction.to
        guard word.count >= 2, !known.contains(word.lowercased()) else { return false }
        if correction.caseOnly {
            // "jen" → "Jen" names someone; "the" → "The" at a sentence start doesn't.
            return !correction.atSentenceStart && word.first?.isUppercase == true
        }
        let mixedCase = word.dropFirst().contains(where: \.isUppercase) && word.contains(where: \.isLowercase)
        if mixedCase || word.contains(where: \.isNumber) { return true }
        // Ordinary dictionary words ("their" → "there") are grammar fixes, not vocabulary.
        let misspelled = NSSpellChecker.shared.checkSpelling(of: word, startingAt: 0)
        return misspelled.location != NSNotFound || (word.first?.isUppercase == true && !correction.atSentenceStart)
    }

    /// Release-to-paste percentiles over recent dictations.
    var latency: LatencyStats? {
        LatencyStats(history.filter { $0.kind == .dictation && !$0.text.isEmpty }.map(\.duration))
    }

    private func reset() {
        phase = .idle
        isCommand = false
        isHandsFree = false
        level = 0
        partialText = ""
        overlay.hide()
    }

    private var isError: Bool {
        if case .error = phase { return true }
        return false
    }

    private var isNotice: Bool {
        if case .notice = phase { return true }
        return false
    }

    private func show(notice message: String) {
        // A message still waiting to be dismissed would otherwise clear this one, or a recording
        // started after it.
        errorDismissTask?.cancel()
        phase = .notice(message)
        overlay.show()
        errorDismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled, let self, self.isNotice else { return }
            self.reset()
        }
    }

    private func show(error message: String) {
        errorDismissTask?.cancel()
        phase = .error(message)
        overlay.show()
        errorDismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, let self, self.isError else { return }
            self.reset()
        }
    }
}
