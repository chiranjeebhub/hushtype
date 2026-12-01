import SwiftUI

/// Two tiles to pick the speech engine, and below them Parakeet's download and status.
struct SpeechEngineSection: View {
    @ObservedObject var settings: SettingsStore
    @ObservedObject private var parakeet = ParakeetModel.shared
    @State private var confirmRemove = false

    private var languageSupported: Bool {
        ParakeetModel.supports(language: settings.transcriptionOptions.language)
    }

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                ForEach(SpeechEngine.allCases) { tile($0) }
            }
            if settings.speechEngine == .parakeet {
                VStack(spacing: 0) {
                    parakeetStatus
                        .padding(16)
                    if !languageSupported {
                        Divider().opacity(0.6).padding(.horizontal, 16)
                        Callout(symbol: "info.circle", tint: .secondary, title: "Parakeet doesn't cover this language",
                                message: "It knows English and 24 other European languages. Apple's engine handles the rest, so dictation keeps working.") {}
                            .padding(16)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .cardSurface()
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: settings.speechEngine)
        .animation(.easeInOut(duration: 0.2), value: parakeet.state)
        .onAppear { parakeet.refresh() }
        .confirmationDialog("Remove Parakeet from this Mac?", isPresented: $confirmRemove) {
            Button("Remove", role: .destructive) {
                settings.speechEngine = .apple
                parakeet.remove()
            }
        } message: {
            Text("Dictation switches back to Apple's engine. You can download Parakeet again any time.")
        }
    }

    // MARK: Tiles

    private func tile(_ engine: SpeechEngine) -> some View {
        let selected = settings.speechEngine == engine
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return Button {
            withAnimation(.easeInOut(duration: 0.2)) { settings.speechEngine = engine }
            if engine == .parakeet, !parakeet.isInstalled { parakeet.install() }
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Glyph(symbol: engine.symbol)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(engine.title).font(.callout.weight(.semibold))
                        Text(engine.tagline)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
                status(engine)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .background(shape.fill(selected ? Color.hushViolet.opacity(0.08) : Color.primary.opacity(0.035)))
            .overlay(shape.strokeBorder(selected ? Color.hushViolet.opacity(0.7) : Color.primary.opacity(0.08),
                                        lineWidth: selected ? 1 : 0.5))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func status(_ engine: SpeechEngine) -> some View {
        let (text, color): (String, Color) = {
            switch engine {
            case .apple:
                return ("Live while you talk", .hushMint)
            case .parakeet:
                switch parakeet.state {
                case .notInstalled: return ("\(Self.megabytes(ParakeetModel.approximateDownloadBytes)) download", .secondary)
                case .downloading(let value): return ("Downloading \(Int(value * 100))%", .hushViolet)
                case .preparing: return ("Getting ready", .hushViolet)
                case .ready: return ("Ready", .hushMint)
                case .failed: return ("Didn't finish", .orange)
                }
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
        .padding(.leading, 2)
    }

    // MARK: Parakeet card

    @ViewBuilder
    private var parakeetStatus: some View {
        switch parakeet.state {
        case .notInstalled:
            HStack(spacing: 12) {
                Glyph(symbol: "arrow.down.circle")
                VStack(alignment: .leading, spacing: 2) {
                    Text("Download Parakeet").fontWeight(.medium)
                    Text("About \(Self.megabytes(ParakeetModel.approximateDownloadBytes)), once. It runs on this Mac's Neural Engine, so audio never leaves it.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                Button("Download") { parakeet.install() }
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
            HStack(spacing: 12) {
                Glyph(symbol: "lock")
                VStack(alignment: .leading, spacing: 2) {
                    Text("Parakeet is on this Mac").fontWeight(.medium)
                    Text("It listens to the whole sentence and writes it out the moment you let go. \(Self.megabytes(parakeet.installedBytes)) on disk.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                StatusPill(text: "Ready")
                Button("Remove…") { confirmRemove = true }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .font(.caption)
            }
        case .failed(let message):
            Callout(symbol: "warn", tint: .orange, title: "Parakeet isn't ready", message: message) {
                Button("Try Again") { parakeet.install() }
            }
        }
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

    static func megabytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
