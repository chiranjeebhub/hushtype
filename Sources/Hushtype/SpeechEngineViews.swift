import SwiftUI

/// Parakeet's card: its download, its state and what it's doing for you, with Apple's engine
/// offered underneath as the alternative rather than as an equal choice.
struct SpeechEngineSection: View {
    @ObservedObject var settings: SettingsStore
    @ObservedObject private var parakeet = ParakeetModel.shared
    @ObservedObject private var streaming = StreamingModel.shared
    @State private var confirmRemove = false

    private var usingParakeet: Bool { settings.speechEngine == .parakeet }

    private var languageSupported: Bool {
        ParakeetModel.supports(language: settings.transcriptionOptions.language)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
                .padding(16)
            Divider().opacity(0.6).padding(.horizontal, 16)
            parakeetStatus
                .padding(16)
                .opacity(usingParakeet ? 1 : 0.6)
            if usingParakeet && StreamingModel.covers(language: settings.transcriptionOptions.language) {
                Divider().opacity(0.6).padding(.horizontal, 16)
                ToggleRow(title: "Write while I talk",
                          subtitle: streamingSubtitle,
                          symbol: "text.cursor",
                          info: "A second Parakeet model, made for English, turns your words into text as you say them instead of after. When you let go, only the last moment is left to write, so the text lands almost at once. It also scores better on English than the main model. Other languages keep using the main model.",
                          isOn: Binding(get: { settings.streamEnglish }, set: { on in
                              settings.streamEnglish = on
                              if on, streaming.state != .ready { streaming.install() }
                          }))
                    .padding(.vertical, 4)
                    .transition(.opacity)
            }
            if usingParakeet && !languageSupported {
                Divider().opacity(0.6).padding(.horizontal, 16)
                Callout(symbol: "info.circle", tint: .secondary, title: "Apple's engine takes this language",
                        message: "Parakeet knows English and 24 other European languages. Dictation in \(languageName) goes to Apple's engine by itself.") {}
                    .padding(16)
                    .transition(.opacity)
            }
            Divider().opacity(0.6).padding(.horizontal, 16)
            ToggleRow(title: "Use Apple's engine instead",
                      subtitle: "Built into macOS, nothing to download. Hushtype already uses it for Hindi, Japanese and Chinese, and while Parakeet downloads.",
                      symbol: "macwindow",
                      isOn: Binding(get: { !usingParakeet }, set: { useApple in
                          settings.speechEngine = useApple ? .apple : .parakeet
                          if !useApple, !parakeet.isInstalled { parakeet.install() }
                      }))
                .padding(.vertical, 4)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface()
        .animation(.easeInOut(duration: 0.2), value: settings.speechEngine)
        .animation(.easeInOut(duration: 0.2), value: parakeet.state)
        .animation(.easeInOut(duration: 0.2), value: parakeet.isLoaded)
        .animation(.easeInOut(duration: 0.2), value: streaming.state)
        .onAppear {
            parakeet.refresh()
            streaming.refresh()
        }
        .confirmationDialog("Remove Parakeet from this Mac?", isPresented: $confirmRemove) {
            Button("Remove", role: .destructive) {
                settings.speechEngine = .apple
                parakeet.remove()
                streaming.remove()
            }
        } message: {
            Text("Dictation switches to Apple's engine. You can download Parakeet again any time.")
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 12) {
            Glyph(symbol: "wand.and.stars", brand: true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("Parakeet").fontWeight(.semibold)
                    Text("Recommended")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Color.hushViolet)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(Capsule().fill(Color.hushViolet.opacity(0.12)))
                }
                Text("NVIDIA's speech model on this Mac's Neural Engine. Shows your words as you talk, and your voice never leaves the Mac.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            badge
        }
    }

    private var badge: some View {
        let (text, color): (String, Color) = {
            if !usingParakeet { return ("Not in use", .secondary) }
            switch parakeet.state {
            case .notInstalled: return ("Not downloaded", .secondary)
            case .downloading(let value): return ("\(Int(value * 100))%", .hushViolet)
            case .preparing: return ("Getting ready", .hushViolet)
            case .ready: return ("In use", .hushMint)
            case .failed: return ("Needs attention", .orange)
            }
        }()
        return HStack(spacing: 6) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(text)
                .font(.caption.weight(.medium))
                .monospacedDigit()
                .foregroundStyle(color == .secondary ? Color.secondary : color)
                .contentTransition(.numericText())
        }
        .fixedSize()
    }

    // MARK: Status

    @ViewBuilder
    private var parakeetStatus: some View {
        switch parakeet.state {
        case .notInstalled:
            HStack(spacing: 12) {
                Glyph(symbol: "arrow.down.circle")
                VStack(alignment: .leading, spacing: 2) {
                    Text("Download Parakeet").fontWeight(.medium)
                    Text("About \(Self.megabytes(ParakeetModel.approximateDownloadBytes)), once. Apple's engine covers you until it's done.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                Button("Download") {
                    settings.speechEngine = .parakeet
                    parakeet.install()
                }
                .buttonStyle(.borderedProminent)
                .tint(.hushViolet)
            }
        case .downloading(let value):
            progressRow(title: "Downloading Parakeet",
                        detail: "\(Self.megabytes(Int64(value * Double(ParakeetModel.approximateDownloadBytes)))) of about \(Self.megabytes(ParakeetModel.approximateDownloadBytes)). Apple's engine covers you until it's done.",
                        value: value)
        case .preparing:
            progressRow(title: "Getting Parakeet ready",
                        detail: "Tuning it for this Mac's Neural Engine. The first time takes up to a minute.",
                        value: nil)
        case .ready:
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    fact("character.book.closed", "Dictionary",
                         settings.vocabulary.isEmpty ? "Add words to check"
                             : parakeet.dictionaryReady ? "Checks \(settings.vocabulary.count) words" : "Loads with Parakeet")
                    fact("mic", "Memory", parakeet.isLoaded ? "Loaded, frees itself when idle" : "Loads when you talk")
                    fact("arrow.down.circle", "On this Mac", Self.megabytes(parakeet.installedBytes))
                }
                HStack {
                    Text("Unused for 10 minutes, Parakeet lets go of its memory and loads again while you start talking.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 12)
                    Button("Remove…") { confirmRemove = true }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                        .font(.caption)
                }
            }
        case .failed(let message):
            Callout(symbol: "warn", tint: .orange, title: "Parakeet isn't ready", message: message) {
                Button("Try Again") { parakeet.install() }
            }
        }
    }

    private func fact(_ symbol: String, _ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Icon(symbol, size: 15).foregroundStyle(Color.hushViolet)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.caption.weight(.medium))
                Text(value)
                    .font(.caption).foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .contentTransition(.numericText())
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.035)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5))
    }

    private func progressRow(title: String, detail: String, value: Double?) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Glyph(symbol: "arrow.down.circle")
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    Text(title).fontWeight(.medium)
                    Spacer()
                    if let value {
                        Text("\(Int(value * 100))%")
                            .font(.callout.weight(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(Color.hushViolet)
                            .contentTransition(.numericText())
                    }
                }
                Group {
                    if let value {
                        ProgressView(value: value)
                    } else {
                        ProgressView()
                    }
                }
                .progressViewStyle(.linear)
                .tint(.hushViolet)
                Text(detail)
                    .font(.caption).foregroundStyle(.secondary)
                    .monospacedDigit()
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var streamingSubtitle: String {
        guard settings.streamEnglish else {
            return "Off: English is written after you let go, like other languages."
        }
        switch streaming.state {
        case .notInstalled:
            return "English appears as you speak and is ready the moment you let go. A one-time download of about \(Self.megabytes(StreamingModel.approximateDownloadBytes)), after Parakeet."
        case .downloading(let value):
            return "Downloading, \(Int(value * 100))%. Parakeet covers English until it's done."
        case .preparing:
            return "Getting it ready for this Mac's Neural Engine. The first time takes up to a minute."
        case .ready:
            return "On: English is written as you speak, so it's ready the moment you let go."
        case .failed(let message):
            return "\(message) Parakeet covers English meanwhile. Turn this off and on to try again."
        }
    }

    private var languageName: String {
        let code = settings.transcriptionOptions.language ?? Locale.current.language.languageCode?.identifier ?? "en"
        return Locale.current.localizedString(forLanguageCode: code)?.capitalized ?? code
    }

    static func megabytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
