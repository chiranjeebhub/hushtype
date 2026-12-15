import AppKit
import Combine
import SwiftUI

@main
struct HushtypeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra {
            MenuContent(controller: appDelegate.controller,
                        permissions: appDelegate.permissions,
                        openSettings: appDelegate.showSettings,
                        openSetup: appDelegate.showOnboarding,
                        openHistory: appDelegate.showHistory,
                        meetings: appDelegate.meetings,
                        updater: appDelegate.updater)
                // Menus drop item icons unless asked to show them.
                .labelStyle(.titleAndIcon)
        } label: {
            MenuBarIcon(controller: appDelegate.controller, meetings: appDelegate.meetings)
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let settings = SettingsStore()
    let updater = Updater()
    lazy var controller = DictationController(settings: settings)
    /// Meeting recordings and their transcripts.
    lazy var meetings = MeetingController(settings: settings)
    /// Live permission state for the menu, so "Finish Setting Up" disappears once everything is
    /// granted instead of reflecting whatever was true when the menu last redrew.
    let permissions = PermissionMonitor()
    private var permissionWatch: AnyCancellable?
    private var windowObservers: [NSObjectProtocol] = []
    private lazy var cloudSync = CloudSync(settings: settings, controller: controller)
    /// Dictionary and snippets with the person's iPhone, Android and other Macs.
    lazy var deviceSync = DeviceSync(settings: settings)
    private lazy var onboardingWindow = OnboardingWindowController(settings: settings, controller: controller)
    private lazy var settingsWindow = SettingsWindowController(settings: settings, controller: controller,
                                                                updater: updater, deviceSync: deviceSync,
                                                                meetings: meetings) { [weak self] in
        self?.showOnboarding()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        _ = cloudSync
        _ = deviceSync
        meetings.showMeetings = { [weak self] in self?.settingsWindow.show(tab: "Meetings") }
        watchWindowsForDockIcon()
        controller.start()
        permissions.start(every: 2)
        // Once Accessibility is granted, try the dictation key again without waiting for Settings.
        permissionWatch = permissions.$granted.sink { [weak self] granted in
            MainActor.assumeIsolated {
                guard let self, granted.contains(.accessibility), !self.controller.hotkeyActive else { return }
                self.controller.restartHotkey()
            }
        }
        // `open Hushtype.app --args -HushtypeRecordMeetingSeconds 30` records a meeting for that long
        // at launch, to try meeting recording from the command line.
        let testSeconds = UserDefaults.standard.integer(forKey: "HushtypeRecordMeetingSeconds")
        if testSeconds > 0 {
            meetings.start()
            Task { [weak self] in
                // Count from when recording actually begins: the first run waits on the
                // System Audio Recording prompt, which can take longer than the test itself.
                let deadline = Date().addingTimeInterval(600)
                while let self, !self.meetings.isRecording {
                    if Date() > deadline { return }
                    try? await Task.sleep(for: .milliseconds(250))
                }
                try? await Task.sleep(for: .seconds(testSeconds))
                self?.meetings.stop()
            }
        }
        // `open Hushtype.app --args -HushtypeTranscribeLatestMeeting YES` transcribes the newest meeting
        // again from its audio, to compare passes from the command line.
        if UserDefaults.standard.bool(forKey: "HushtypeTranscribeLatestMeeting"),
           let latest = meetings.meetings.first(where: \.hasAudio) {
            meetings.transcribeAgain(latest.id, engine: settings.speechEngine, language: nil)
        }
        // `open Hushtype.app --args -HushtypeOpenSettings Claude` jumps straight to a Settings tab.
        if let tab = UserDefaults.standard.string(forKey: "HushtypeOpenSettings") {
            settingsWindow.show(tab: tab)
        } else if !settings.hasCompletedOnboarding || !Permissions.allGranted {
            showOnboarding()
        }
    }

    /// Hushtype lives in the menu bar, but while setup or Settings is open it also shows a Dock icon, so
    /// the window can be found again with the Dock or ⌘Tab.
    private func watchWindowsForDockIcon() {
        let center = NotificationCenter.default
        let names: [Notification.Name] = [NSWindow.didBecomeKeyNotification, NSWindow.willCloseNotification,
                                          NSWindow.didMiniaturizeNotification]
        windowObservers = names.map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                // A closing window is still visible during willClose, so look once it has gone.
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.updateDockIcon() } }
            }
        }
    }

    private func updateDockIcon() {
        let windowOpen = NSApp.windows.contains { window in
            !(window is NSPanel) && window.styleMask.contains(.titled) && (window.isVisible || window.isMiniaturized)
        }
        let policy: NSApplication.ActivationPolicy = windowOpen ? .regular : .accessory
        guard NSApp.activationPolicy() != policy else { return }
        NSApp.setActivationPolicy(policy)
        if windowOpen { NSApp.activate(ignoringOtherApps: true) }
    }

    func showSettings() {
        settingsWindow.show()
    }

    func showHistory() {
        settingsWindow.show(tab: "History")
    }

    func showOnboarding() {
        onboardingWindow.show()
    }
}

private struct MenuBarIcon: View {
    @ObservedObject var controller: DictationController
    @ObservedObject var meetings: MeetingController

    var body: some View {
        if meetings.isRecording && controller.phase == .idle {
            Image(systemName: "record.circle")
        } else {
            Image(systemName: controller.phase.menuBarSymbol)
        }
    }
}

private struct MenuContent: View {
    @ObservedObject var controller: DictationController
    @ObservedObject var permissions: PermissionMonitor
    let openSettings: @MainActor () -> Void
    let openSetup: @MainActor () -> Void
    let openHistory: @MainActor () -> Void
    @ObservedObject var meetings: MeetingController
    let updater: Updater

    var body: some View {
        Text(controller.statusLine)
        if permissions.granted.count < Permission.allCases.count {
            Button("Finish Setting Up Hushtype…", systemImage: "checklist") { openSetup() }
        } else if !controller.hotkeyActive {
            // Everything is granted, but macOS hasn't let the dictation key start in this process.
            Button("Restart to Turn On the Dictation Key", systemImage: "arrow.clockwise") { Permissions.relaunch() }
        }

        if let last = controller.history.first(where: { !$0.text.isEmpty }) {
            Text("Last one took \(last.duration.seconds)")
        }

        if !controller.history.isEmpty {
            Divider()
            Button("Paste Last Dictation", systemImage: "doc.on.clipboard") { controller.pasteLast(delay: 0.2) }
                .keyboardShortcut("v", modifiers: [.control, .command])
            Menu("Recent", systemImage: "clock.arrow.circlepath") {
                Text("Click to copy")
                ForEach(controller.history.filter { !$0.text.isEmpty }.prefix(10)) { item in
                    Button(item.text.truncated(to: 60)) { controller.copyToClipboard(item.text) }
                }
                Divider()
                Button("Show All…", systemImage: "list.bullet") { openHistory() }
            }
        }

        Divider()
        if meetings.isRecording {
            Button("Stop Recording Meeting", systemImage: "stop.circle") { meetings.stop() }
        } else {
            Button("Record Meeting", systemImage: "record.circle") { meetings.start() }
                .disabled(meetings.currentID != nil)
        }
        Button("Meetings…", systemImage: "person.2.wave.2") { meetings.showMeetings() }

        Divider()
        Button("Settings…", systemImage: "gearshape") { openSettings() }
            .keyboardShortcut(",")
        if updater.isAvailable {
            Button("Check for Updates…", systemImage: "arrow.down.circle") { updater.checkForUpdates() }
        }
        Button("Quit Hushtype", systemImage: "power") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}

extension TimeInterval {
    /// "0.62 s"
    var seconds: String { String(format: "%.2f s", self) }
}

extension String {
    func truncated(to length: Int) -> String {
        count > length ? String(prefix(length - 1)) + "…" : self
    }
}
