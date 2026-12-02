import AppKit
import HushtypeCore
import SwiftUI
import UniformTypeIdentifiers

/// The apps the user picked a style for. Every other app gets Hushtype's own pick.
struct AppStylesCard: View {
    @ObservedObject var settings: SettingsStore

    var body: some View {
        SettingsCard {
            if settings.appStyles.isEmpty {
                HStack(alignment: .top, spacing: 12) {
                    Glyph(symbol: "macwindow")
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Hushtype picks a style for each app").fontWeight(.medium)
                        Text("Casual in chats, formal in Mail and documents, technical in code editors and terminals. Add an app to choose its style yourself, or to turn polishing off there.")
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(16)
            }
            ForEach(settings.appStyles) { app in
                AppStyleRow(app: app, settings: settings)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
            HStack {
                AddAppMenu(settings: settings)
                Spacer()
                if !settings.appStyles.isEmpty {
                    Text("Other apps get Hushtype's pick.")
                        .font(.caption).foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .animation(.easeInOut(duration: 0.2), value: settings.appStyles)
    }
}

private struct AppStyleRow: View {
    let app: AppStyle
    @ObservedObject var settings: SettingsStore

    private var automatic: AppStyleRule {
        AppStyleRule(rawValue: WritingStyle.forApp(bundleID: app.bundleID).rawValue) ?? .neutral
    }

    var body: some View {
        HStack(spacing: 12) {
            AppIcon(bundleID: app.bundleID)
            VStack(alignment: .leading, spacing: 2) {
                Text(app.name).fontWeight(.medium).lineLimit(1)
                Text(app.rule == automatic ? "\(app.rule.detail) Same as Hushtype's pick." : app.rule.detail)
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 12)
            Picker("Style for \(app.name)", selection: Binding(
                get: { app.rule },
                set: { settings.setAppStyle($0, bundleID: app.bundleID, name: app.name) }
            )) {
                ForEach(AppStyleRule.allCases.filter { $0 != .off }) { rule in
                    Text(rule.title).tag(rule)
                }
                Divider()
                Text(AppStyleRule.off.title).tag(AppStyleRule.off)
            }
            .labelsHidden()
            .fixedSize()
            Button {
                settings.removeAppStyle(bundleID: app.bundleID)
            } label: {
                Icon("minus", size: 14)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("Let Hushtype pick for \(app.name)")
            .accessibilityLabel("Remove \(app.name)")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(minHeight: 52)
    }
}

/// "Add App" with the apps open right now, and a way to pick any other one.
private struct AddAppMenu: View {
    @ObservedObject var settings: SettingsStore

    private struct Candidate: Identifiable {
        let bundleID: String
        let name: String
        let icon: NSImage?
        var id: String { bundleID }
    }

    /// Open apps with windows, minus Hushtype and the ones already listed.
    private var running: [Candidate] {
        let listed = Set(settings.appStyles.map(\.bundleID))
        var seen = Set<String>()
        return NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }
            .compactMap { app -> Candidate? in
                guard let id = app.bundleIdentifier, id != Bundle.main.bundleIdentifier,
                      !listed.contains(id), seen.insert(id).inserted else { return nil }
                return Candidate(bundleID: id, name: app.localizedName ?? id, icon: app.icon)
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        Menu {
            let apps = running
            if !apps.isEmpty {
                Section("Open Apps") {
                    ForEach(apps) { app in
                        Button {
                            add(bundleID: app.bundleID, name: app.name)
                        } label: {
                            if let icon = app.icon {
                                Image(nsImage: Self.menuIcon(icon))
                            }
                            Text(app.name)
                        }
                    }
                }
            }
            Divider()
            Button("Choose Another App…", action: chooseApp)
        } label: {
            Label("Add App", systemImage: "plus")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .foregroundStyle(Color.hushViolet)
    }

    /// Starts the new app on the style Hushtype would pick, so adding it changes nothing until the
    /// user picks something else.
    private func add(bundleID: String, name: String) {
        let automatic = AppStyleRule(rawValue: WritingStyle.forApp(bundleID: bundleID).rawValue) ?? .neutral
        settings.setAppStyle(automatic, bundleID: bundleID, name: name)
    }

    private func chooseApp() {
        let panel = NSOpenPanel()
        panel.title = "Choose an App"
        panel.prompt = "Add"
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        NSApp.activate()
        guard panel.runModal() == .OK, let url = panel.url, let bundle = Bundle(url: url),
              let id = bundle.bundleIdentifier, id != Bundle.main.bundleIdentifier,
              settings.appStyle(for: id) == nil else { return }
        let name = FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
        add(bundleID: id, name: name)
    }

    /// Menus draw images at full size, so app icons are scaled down to a menu row.
    private static func menuIcon(_ image: NSImage) -> NSImage {
        let icon = image.copy() as? NSImage ?? image
        icon.size = NSSize(width: 16, height: 16)
        return icon
    }
}

/// An app's own icon, looked up by its bundle identifier.
private struct AppIcon: View {
    let bundleID: String

    var body: some View {
        Group {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
                    .resizable()
            } else {
                Image(systemName: "app.dashed")
                    .resizable()
                    .foregroundStyle(.secondary)
                    .padding(4)
            }
        }
        .frame(width: 28, height: 28)
    }
}
