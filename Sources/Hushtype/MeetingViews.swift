import AppKit
import HushtypeCore
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Floating recorder

/// The small floating recorder shown while a meeting records: a pulsing dot, the time, a meter
/// for each side, mute and stop. It never takes focus from the call, and can be dragged anywhere;
/// it remembers where.
@MainActor
final class MeetingPanel {
    private let panel: NSPanel
    nonisolated private static let originKey = "meetingPanelOrigin"

    init(controller: MeetingController) {
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 380, height: 64),
                        styleMask: [.nonactivatingPanel, .borderless],
                        backing: .buffered, defer: true)
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        let host = NSHostingView(rootView: MeetingPill(controller: controller))
        host.sizingOptions = []
        panel.contentView = host
        NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification, object: panel, queue: .main) { [weak panel] _ in
            guard let origin = panel?.frame.origin else { return }
            UserDefaults.standard.set(NSStringFromPoint(origin), forKey: Self.originKey)
        }
    }

    func show() {
        if !panel.isVisible {
            if let saved = UserDefaults.standard.string(forKey: Self.originKey),
               NSScreen.screens.contains(where: { $0.visibleFrame.contains(NSPointFromString(saved)) }) {
                panel.setFrameOrigin(NSPointFromString(saved))
            } else if let frame = NSScreen.main?.visibleFrame {
                // Top right, under the menu bar, clear of notifications.
                panel.setFrameOrigin(NSPoint(x: frame.maxX - panel.frame.width - 16, y: frame.maxY - panel.frame.height - 12))
            }
        }
        panel.orderFrontRegardless()
    }

    func hide() {
        panel.orderOut(nil)
    }
}

private struct MeetingPill: View {
    @ObservedObject var controller: MeetingController
    @State private var pulse = false

    var body: some View {
        HStack(spacing: 12) {
            content
        }
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(.white)
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .frame(height: 44)
        .background(Capsule().fill(Color.black.opacity(0.84)))
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.1), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
        .fixedSize()
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
        .padding(.trailing, 4)
        .animation(.spring(response: 0.35, dampingFraction: 0.86), value: phaseKey)
    }

    private var phaseKey: String {
        switch controller.phase {
        case .idle: return "idle"
        case .recording: return "recording"
        case .finishing: return "finishing"
        case .done: return "done"
        case .failed: return "failed"
        }
    }

    @ViewBuilder private var content: some View {
        switch controller.phase {
        case .recording(_, let startedAt):
            Circle()
                .fill(Color.red)
                .frame(width: 9, height: 9)
                .shadow(color: .red.opacity(0.8), radius: pulse ? 6 : 2)
                .opacity(pulse ? 1 : 0.55)
                .onAppear {
                    withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { pulse = true }
                }
            TimelineView(.periodic(from: startedAt, by: 1)) { context in
                Text(MeetingTranscript.timestamp(context.date.timeIntervalSince(startedAt)))
                    .font(.system(size: 13, weight: .semibold).monospacedDigit())
                    .frame(minWidth: 38, alignment: .leading)
            }
            HStack(spacing: 10) {
                SideMeter(symbol: controller.micMuted ? "mic.slash.fill" : "mic.fill", level: controller.micLevel,
                          tint: .hushViolet, help: "You")
                SideMeter(symbol: "speaker.wave.2.fill", level: controller.systemLevel, tint: .hushMint,
                          help: "The call")
            }
            HStack(spacing: 4) {
                PillButton(symbol: controller.micMuted ? "mic.slash.fill" : "mic.fill",
                           help: controller.micMuted ? "Unmute my mic in the recording" : "Mute my mic in the recording",
                           active: controller.micMuted) { controller.micMuted.toggle() }
                Button { controller.stop() } label: {
                    HStack(spacing: 5) {
                        RoundedRectangle(cornerRadius: 2).frame(width: 8, height: 8)
                        Text("Stop")
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .padding(.horizontal, 11)
                    .frame(height: 28)
                    .background(Capsule().fill(Color.red.opacity(0.9)))
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help("Stop and finish the transcript")
                .contextMenu {
                    Button("Stop and Discard Recording", role: .destructive) { controller.discard() }
                }
            }
        case .finishing(_, let progress):
            ProgressView(value: max(0.02, progress))
                .progressViewStyle(.circular)
                .controlSize(.small)
                .tint(.white)
            VStack(alignment: .leading, spacing: 1) {
                Text("Polishing the transcript…")
                Text("\(Int(progress * 100))%")
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.6))
            }
            .padding(.trailing, 8)
        case .done(let id):
            Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.hushMint)
            VStack(alignment: .leading, spacing: 1) {
                Text("Transcript ready")
                if let meeting = controller.meeting(id) {
                    Text("\(MeetingTranscript.timestamp(meeting.duration)) · \(meeting.wordCount) words")
                        .font(.system(size: 10.5).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.6))
                }
            }
            Button { controller.open(id) } label: {
                Text("Open")
                    .font(.system(size: 12, weight: .semibold))
                    .padding(.horizontal, 12)
                    .frame(height: 28)
                    .background(Capsule().fill(Color.white.opacity(0.16)))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            PillButton(symbol: "xmark", help: "Close") { controller.dismissPill() }
        case .failed(let message):
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
            Text(message).lineLimit(2).frame(maxWidth: 280, alignment: .leading)
            PillButton(symbol: "xmark", help: "Close") { controller.dismissPill() }
        case .idle:
            EmptyView()
        }
    }
}

/// A tiny live meter: a symbol and five bars.
private struct SideMeter: View {
    let symbol: String
    let level: Float
    let tint: Color
    let help: String
    private let weights: [Float] = [0.55, 0.85, 1.0, 0.75, 0.5]

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 13)
            HStack(spacing: 2) {
                ForEach(weights.indices, id: \.self) { index in
                    Capsule()
                        .fill(tint.opacity(level > 0.02 ? 1 : 0.35))
                        .frame(width: 2.5, height: CGFloat(3 + 13 * min(1, level * weights[index] * 1.5)))
                }
            }
            .frame(height: 16)
            .animation(.easeOut(duration: 0.1), value: level)
        }
        .help(help)
        .accessibilityLabel("\(help) level")
    }
}

private struct PillButton: View {
    let symbol: String
    let help: String
    var active = false
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(active ? Color.yellow : .white.opacity(0.85))
                .frame(width: 28, height: 28)
                .background(Circle().fill(Color.white.opacity(hovering ? 0.16 : 0.08)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
    }
}

// MARK: - Meetings page

struct MeetingsPane: View {
    @ObservedObject var settings: SettingsStore
    @ObservedObject var meetings: MeetingController
    @State private var selected: UUID?
    @State private var search = ""

    var body: some View {
        Group {
            if let selected, meetings.meeting(selected) != nil {
                MeetingDetail(id: selected, meetings: meetings) { self.selected = nil }
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            } else {
                list.transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.2), value: selected)
        .onAppear {
            meetings.refreshPermission()
            openRequested()
        }
        .onChange(of: meetings.requestedMeeting) { openRequested() }
    }

    private func openRequested() {
        guard let id = meetings.requestedMeeting else { return }
        selected = id
        meetings.requestedMeeting = nil
    }

    private var items: [Meeting] {
        guard !search.isEmpty else { return meetings.meetings }
        return meetings.meetings.filter { meeting in
            meeting.title.localizedCaseInsensitiveContains(search)
                || meeting.segments.contains { $0.text.localizedCaseInsensitiveContains(search) }
        }
    }

    private var days: [(title: String, items: [Meeting])] {
        let calendar = Calendar.current
        var groups: [(title: String, items: [Meeting])] = []
        for item in items {
            let title: String
            if calendar.isDateInToday(item.startedAt) {
                title = "Today"
            } else if calendar.isDateInYesterday(item.startedAt) {
                title = "Yesterday"
            } else {
                title = item.startedAt.formatted(.dateTime.weekday(.wide).month().day())
            }
            if groups.last?.title == title {
                groups[groups.count - 1].items.append(item)
            } else {
                groups.append((title, [item]))
            }
        }
        return groups
    }

    private var languageSubtitle: String {
        let language = settings.meetingTranscriptionOptions.language
        if settings.speechEngine == .parakeet && ParakeetModel.supports(language: language) {
            return "Transcribed by Parakeet."
        }
        return "Transcribed by Apple's engine."
    }

    private var list: some View {
        SettingsPage(pane: .meetings) {
            RecordHero(meetings: meetings) { selected = $0 }

            if meetings.systemAudioStatus == .denied {
                Callout(symbol: "speaker.wave.2", tint: .orange, title: "Allow System Audio Recording",
                        message: "Without it, Hushtype records only your microphone, not the other people on the call. Switch on Hushtype under Screen & System Audio Recording.") {
                    Button("Open Settings") { NSWorkspace.shared.open(SystemAudioPermission.settingsURL) }
                }
                .padding(.top, 14)
            }

            if !meetings.meetings.isEmpty {
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass").font(.system(size: 12)).foregroundStyle(.tertiary)
                    TextField("Search meetings and transcripts", text: $search).textFieldStyle(.plain)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.06)))
                .padding(.top, 22)
            }

            if items.isEmpty && !search.isEmpty {
                Text("No meetings match “\(search)”.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 36)
            } else {
                ForEach(days, id: \.title) { day in
                    SectionLabel(day.title)
                    SettingsCard {
                        ForEach(day.items) { meeting in
                            MeetingRow(meeting: meeting, meetings: meetings) { selected = meeting.id }
                        }
                    }
                }
            }

            SectionLabel("Settings")
            SettingsCard {
                SettingsRow(title: "Meeting language",
                            subtitle: languageSubtitle,
                            symbol: "globe",
                            info: "Parakeet hears English in any accent, Indian and American included, plus 24 other European languages, and works out which one by itself. It's the most accurate choice for English. Hindi goes to Apple's engine.") {
                    Picker("Meeting language", selection: $settings.meetingLanguage) {
                        Text("Same as dictation").tag("dictation")
                        Text("English").tag("en")
                        Text("English (India)").tag("en-IN")
                        Text("Hindi").tag("hi")
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                SettingsRow(title: "Keep meeting audio",
                            subtitle: settings.meetingAudioDays == 0
                                ? "Deleted once the transcript is written. Transcripts stay until you delete them."
                                : "So you can transcribe a meeting again or listen back. Transcripts stay until you delete them.",
                            symbol: "waveform",
                            info: "Meeting audio is kept at full quality, about 230 MB an hour for each side, and stays on this Mac. Nothing is uploaded: the transcript is made on this Mac too.") {
                    Picker("Keep meeting audio", selection: $settings.meetingAudioDays) {
                        Text("Don't keep").tag(0)
                        Text("7 days").tag(7)
                        Text("30 days").tag(30)
                        Text("Always").tag(-1)
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                SettingsRow(title: "System Audio Recording",
                            subtitle: "Lets Hushtype hear the other people on the call, from any app.",
                            symbol: "speaker.wave.2") {
                    switch meetings.systemAudioStatus {
                    case .granted: StatusPill(text: "Allowed")
                    case .denied:
                        Button("Open Settings") { NSWorkspace.shared.open(SystemAudioPermission.settingsURL) }
                    case .unknown:
                        Button("Allow…") {
                            SystemAudioPermission.request { _ in meetings.refreshPermission() }
                        }
                    }
                }
            }
        }
        .onChange(of: settings.meetingAudioDays) { meetings.pruneAudio() }
    }
}

/// The top of the Meetings page: start a recording, or follow the one in progress.
private struct RecordHero: View {
    @ObservedObject var meetings: MeetingController
    let open: (UUID) -> Void
    @State private var pulse = false

    var body: some View {
        HStack(spacing: 16) {
            ZStack {
                Circle().fill(Color.white.opacity(0.14)).frame(width: 52, height: 52)
                if meetings.isRecording {
                    Circle().fill(Color.red).frame(width: 18, height: 18)
                        .shadow(color: .red.opacity(0.9), radius: pulse ? 10 : 3)
                        .onAppear {
                            withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { pulse = true }
                        }
                } else {
                    Image(systemName: "person.2.wave.2.fill")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(Color.hushMint)
                }
            }
            VStack(alignment: .leading, spacing: 3) {
                if case .recording(let id, let startedAt) = meetings.phase {
                    TimelineView(.periodic(from: startedAt, by: 1)) { context in
                        Text("Recording · \(MeetingTranscript.timestamp(context.date.timeIntervalSince(startedAt)))")
                            .font(.system(size: 17, weight: .semibold).monospacedDigit())
                    }
                    Button("Show the live transcript") { open(id) }
                        .buttonStyle(.plain)
                        .font(.callout)
                        .foregroundStyle(.white.opacity(0.8))
                        .underline()
                } else if case .finishing = meetings.phase {
                    Text("Finishing the transcript…").font(.system(size: 17, weight: .semibold))
                    Text("Going over the whole recording once more for the best accuracy.").font(.callout).foregroundStyle(.white.opacity(0.75))
                } else {
                    Text("Record a meeting").font(.system(size: 17, weight: .semibold))
                    Text("Your mic and the call's sound, from any app. Transcribed on this Mac as you go, so it's ready when you stop.")
                        .font(.callout)
                        .foregroundStyle(.white.opacity(0.78))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            Button { meetings.toggle() } label: {
                HStack(spacing: 7) {
                    if meetings.isRecording {
                        RoundedRectangle(cornerRadius: 2.5).frame(width: 10, height: 10)
                        Text("Stop")
                    } else {
                        Circle().fill(Color.red).frame(width: 10, height: 10)
                        Text("Start Recording")
                    }
                }
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(meetings.isRecording ? Color.white : Color.black.opacity(0.85))
                .padding(.horizontal, 16)
                .frame(height: 34)
                .background(Capsule().fill(meetings.isRecording ? Color.red.opacity(0.92) : Color.white))
                .shadow(color: .black.opacity(0.2), radius: 6, y: 2)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(isFinishing)
            .opacity(isFinishing ? 0.5 : 1)
        }
        .foregroundStyle(.white)
        .padding(18)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(.hushBrand))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5))
        .shadow(color: Color.hushViolet.opacity(0.3), radius: 14, y: 6)
    }

    private var isFinishing: Bool {
        if case .finishing = meetings.phase { return true }
        return false
    }
}

private struct MeetingRow: View {
    let meeting: Meeting
    @ObservedObject var meetings: MeetingController
    let open: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: open) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.hushBrand)
                    Image(systemName: "person.2.wave.2.fill").font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.hushMint)
                }
                .frame(width: 28, height: 28)
                VStack(alignment: .leading, spacing: 3) {
                    Text(meeting.title).fontWeight(.medium).lineLimit(1)
                    Text(caption).font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 8)
                status
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .opacity(hovering ? 1 : 0.5)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
            .background(Color.primary.opacity(hovering ? 0.03 : 0))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .contextMenu {
            Button("Copy Transcript") { meetings.copy(MeetingTranscript.plainText(meeting)) }
                .disabled(meeting.segments.isEmpty)
            Button("Copy for an AI Assistant") { meetings.copy(MeetingTranscript.assistantPrompt(meeting)) }
                .disabled(meeting.segments.isEmpty)
            Divider()
            Button("Delete Meeting", role: .destructive) { meetings.delete(meeting.id) }
        }
    }

    private var caption: String {
        var parts = [meeting.startedAt.formatted(date: .omitted, time: .shortened)]
        if meeting.duration > 0 { parts.append(MeetingTranscript.durationText(meeting.duration)) }
        if meeting.wordCount > 0 { parts.append("\(meeting.wordCount.formatted()) words") }
        if let first = MeetingTranscript.turns(meeting.segments).first {
            parts.append(first.text)
        }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private var status: some View {
        if meetings.currentID == meeting.id {
            if meetings.isRecording {
                StatusPill(text: "Recording", color: .red, symbol: "record.circle")
            } else {
                StatusPill(text: "Finishing", color: .hushViolet, symbol: "ellipsis")
            }
        } else if let progress = meetings.retranscribing[meeting.id] {
            StatusPill(text: "Transcribing \(Int(progress * 100))%", color: .hushViolet, symbol: "waveform")
        } else if meeting.status == .failed {
            StatusPill(text: "Needs attention", color: .orange, symbol: "exclamationmark.triangle")
        }
    }
}

extension MeetingTranscript {
    /// "42 min", "1 h 5 min", "35 s"
    static func durationText(_ seconds: Double) -> String {
        if seconds < 60 { return "\(Int(seconds)) s" }
        let minutes = Int((seconds / 60).rounded())
        return minutes < 60 ? "\(minutes) min" : "\(minutes / 60) h \(minutes % 60) min"
    }
}

// MARK: - One meeting

private struct MeetingDetail: View {
    let id: UUID
    @ObservedObject var meetings: MeetingController
    let back: () -> Void
    @State private var title = ""
    @State private var search = ""
    @State private var copied: String?
    @State private var confirmDelete = false
    @FocusState private var titleFocused: Bool

    /// Languages offered for Apple's engine when transcribing again. Nil is the system language.
    private static let appleLanguages: [(code: String?, name: String)] = [
        (nil, "System language"), ("en", "English"), ("hi", "Hindi"), ("es", "Spanish"), ("fr", "French"),
        ("de", "German"), ("pt", "Portuguese"), ("ja", "Japanese"), ("zh", "Chinese"),
    ]

    private var meeting: Meeting? { meetings.meeting(id) }
    private var live: Bool { meetings.currentID == id }

    private var turns: [MeetingSegment] {
        let all = MeetingTranscript.turns(meeting?.segments ?? [])
        guard !search.isEmpty else { return all }
        return all.filter { $0.text.localizedCaseInsensitiveContains(search) }
    }

    var body: some View {
        if let meeting {
            VStack(alignment: .leading, spacing: 0) {
                header(meeting)
                    .padding(.horizontal, 28)
                    .padding(.top, 34)
                    .padding(.bottom, 14)
                Divider().opacity(0.6)
                transcript(meeting)
            }
            .onAppear { title = meeting.title }
            .confirmationDialog("Delete “\(meeting.title)”?", isPresented: $confirmDelete) {
                Button("Delete Meeting", role: .destructive) {
                    back()
                    meetings.delete(id)
                }
            } message: {
                Text("The transcript and the recording are deleted from this Mac.")
            }
        }
    }

    private func header(_ meeting: Meeting) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Button(action: back) {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left").font(.system(size: 11, weight: .semibold))
                    Text("Meetings")
                }
                .font(.callout)
                .foregroundStyle(Color.hushViolet)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)

            TextField("Title", text: $title)
                .textFieldStyle(.plain)
                .font(.system(size: 22, weight: .semibold))
                .focused($titleFocused)
                .onSubmit { meetings.rename(id, to: title) }
                .onChange(of: titleFocused) { if !titleFocused { meetings.rename(id, to: title) } }

            HStack(spacing: 6) {
                Text(subtitle(meeting)).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                if live && meetings.isRecording {
                    StatusPill(text: "Recording", color: .red, symbol: "record.circle")
                }
                if let progress = meetings.retranscribing[id] {
                    StatusPill(text: "Transcribing \(Int(progress * 100))%", color: .hushViolet, symbol: "waveform")
                }
            }

            if let note = meeting.note {
                Label(note, systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                actionButton(copied == "text" ? "Copied" : "Copy", symbol: "doc.on.doc") {
                    flash("text") { meetings.copy(MeetingTranscript.plainText(meeting)) }
                }
                actionButton(copied == "ai" ? "Copied" : "Copy for AI", symbol: "sparkles") {
                    flash("ai") { meetings.copy(MeetingTranscript.assistantPrompt(meeting)) }
                }
                .help("Copies the transcript with a request for a summary, decisions and action items, to paste into Claude or another assistant.")
                actionButton("Export…", symbol: "square.and.arrow.up") { export(meeting) }
                Spacer(minLength: 8)
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundStyle(.tertiary)
                    TextField("Find", text: $search).textFieldStyle(.plain).frame(width: 110)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.primary.opacity(0.06)))
                moreMenu(meeting)
            }
        }
    }

    private func actionButton(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol).labelStyle(.titleAndIcon)
        }
        .disabled(meeting?.segments.isEmpty ?? true)
    }

    private func moreMenu(_ meeting: Meeting) -> some View {
        Menu {
            if meeting.hasAudio && !live {
                Section("Transcribe again") {
                    if ParakeetModel.isOnDisk {
                        Button("With Parakeet") { meetings.transcribeAgain(id, engine: .parakeet, language: nil) }
                    }
                    Menu("With Apple's engine") {
                        ForEach(Self.appleLanguages, id: \.name) { language in
                            Button(language.name) { meetings.transcribeAgain(id, engine: .apple, language: language.code) }
                        }
                    }
                }
                .disabled(meetings.retranscribing[id] != nil)
                Button("Show Recording in Finder") { meetings.revealAudio(id) }
                Button("Delete Recording, Keep Transcript") { meetings.removeAudio(id) }
                Divider()
            }
            Button("Delete Meeting…", role: .destructive) { confirmDelete = true }
                .disabled(live)
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 12, weight: .semibold))
                .frame(width: 26, height: 24)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("More")
    }

    private func subtitle(_ meeting: Meeting) -> String {
        var parts = [meeting.startedAt.formatted(date: .abbreviated, time: .shortened)]
        if !live, meeting.duration > 0 { parts.append(MeetingTranscript.durationText(meeting.duration)) }
        parts.append("\(meeting.wordCount.formatted()) words")
        if let engine = meeting.engineName { parts.append(engine) }
        return parts.joined(separator: " · ")
    }

    private func transcript(_ meeting: Meeting) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if turns.isEmpty {
                        empty(meeting)
                    }
                    ForEach(Array(turns.enumerated()), id: \.element.id) { index, turn in
                        TurnRow(turn: turn, showsSpeaker: index == 0 || turns[index - 1].speaker != turn.speaker,
                                highlight: search)
                    }
                    if live && meetings.isRecording {
                        ListeningRow(meetings: meetings)
                    }
                    Color.clear.frame(height: 1).id("end")
                }
                .padding(.horizontal, 28)
                .padding(.vertical, 18)
            }
            .onChange(of: meeting.segments.count) {
                // Follow along while recording, unless the user is searching.
                if live && search.isEmpty {
                    withAnimation(.easeOut(duration: 0.25)) { proxy.scrollTo("end", anchor: .bottom) }
                }
            }
            .onAppear { if live { proxy.scrollTo("end", anchor: .bottom) } }
        }
    }

    @ViewBuilder private func empty(_ meeting: Meeting) -> some View {
        VStack(spacing: 10) {
            Glyph(symbol: search.isEmpty ? "waveform" : "magnifyingglass")
            Text(!search.isEmpty ? "Nothing in this meeting matches “\(search)”."
                 : live ? "Words show up here a moment after they're said."
                 : meeting.status == .failed ? "There's no transcript for this meeting."
                 : "No words were heard in this meeting.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
    }

    private func flash(_ key: String, _ action: () -> Void) {
        action()
        copied = key
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { if copied == key { copied = nil } }
    }

    private func export(_ meeting: Meeting) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText, .plainText]
        panel.nameFieldStringValue = meeting.title.replacingOccurrences(of: "/", with: "-") + ".md"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let text = url.pathExtension.lowercased() == "txt" ? MeetingTranscript.plainText(meeting)
                                                            : MeetingTranscript.markdown(meeting)
        try? text.write(to: url, atomically: true, encoding: .utf8)
    }
}

private struct TurnRow: View {
    let turn: MeetingSegment
    let showsSpeaker: Bool
    let highlight: String

    private var tint: Color { turn.speaker == .me ? .hushViolet : .hushMint }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text(MeetingTranscript.timestamp(turn.start))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.tertiary)
                .frame(width: 48, alignment: .trailing)
            VStack(alignment: .leading, spacing: 4) {
                if showsSpeaker {
                    Text(turn.speaker.label)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(tint)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(tint.opacity(0.14)))
                }
                Text(attributed)
                    .font(.system(size: 13.5))
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.top, showsSpeaker ? 14 : 6)
    }

    private var attributed: AttributedString {
        var text = AttributedString(turn.text)
        guard !highlight.isEmpty else { return text }
        var searchStart = text.startIndex
        while let range = text[searchStart...].range(of: highlight, options: .caseInsensitive) {
            text[range].backgroundColor = Color.hushViolet.opacity(0.35)
            searchStart = range.upperBound
        }
        return text
    }
}

/// The last row of a meeting that's still recording.
private struct ListeningRow: View {
    @ObservedObject var meetings: MeetingController

    var body: some View {
        HStack(spacing: 14) {
            Color.clear.frame(width: 48, height: 1)
            HStack(spacing: 8) {
                ProgressView().controlSize(.mini)
                Text("Listening…").font(.callout).foregroundStyle(.secondary)
            }
        }
        .padding(.top, 16)
    }
}
