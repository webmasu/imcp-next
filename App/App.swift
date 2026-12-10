import SwiftUI

/// Starts iMCP.
///
/// In Debug builds, `--screenshots <directory>` runs ``ScreenshotMode`` instead.
/// The argument is checked here, before ``App`` exists,
/// because creating `App` creates the server controller, which starts the server.
@main
enum Main {
    @MainActor static func main() {
        #if DEBUG
            if let options = ScreenshotMode.Options(arguments: CommandLine.arguments) {
                ScreenshotMode.run(options)
            }
        #endif
        App.main()
    }
}

struct App: SwiftUI.App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.openSettings) private var openSettings
    @StateObject private var serverController = ServerController()
    @AppStorage("isEnabled") private var isEnabled = true
    @AppStorage("showMenuBarExtra") private var showMenuBarExtra = true
    @AppStorage("hasCompletedOnboarding") private var hasCompletedOnboarding = false
    @State private var onboardingWizardController = OnboardingWizardWindowController()
    // Held here, because ContentView is rebuilt on every state change,
    // and each rebuild would make a new About window.
    @State private var aboutWindowController = AboutWindowController()

    var body: some Scene {
        @Bindable var appDelegate = appDelegate

        // The binding lets removal hide the item without terminating the server.
        MenuBarExtra(
            "iMCP",
            image: #"MenuIcon-\#(isEnabled ? "On" : "Off")"#,
            isInserted: $appDelegate.isMenuBarExtraInserted
        ) {
            ContentView(
                serverManager: serverController,
                isEnabled: $isEnabled,
                aboutWindowController: aboutWindowController,
                onboardingWizardController: onboardingWizardController,
                hasCompletedOnboarding: $hasCompletedOnboarding
            )
        }
        .menuBarExtraStyle(.window)
        .onChange(of: showMenuBarExtra) { _, showMenuBarExtra in
            appDelegate.isMenuBarExtraInserted = showMenuBarExtra
        }
        .onChange(of: appDelegate.shouldOpenSettings, initial: true) { _, shouldOpenSettings in
            guard shouldOpenSettings else { return }
            appDelegate.shouldOpenSettings = false
            NSApp.activate(ignoringOtherApps: true)
            openSettings()
        }
        .onChange(of: appDelegate.shouldOpenOnboarding, initial: true) { _, shouldOpenOnboarding in
            guard shouldOpenOnboarding else { return }
            appDelegate.shouldOpenOnboarding = false
            // Open only at first launch. A prior setup counts as seen.
            let shouldOpen = OnboardingGate.shouldOpenAutomatically(
                hasSeenOnboarding: hasCompletedOnboarding,
                hasTrustedClient: serverController.hasTrustedClient,
                hasConnectedBefore: serverController.hasConnected,
                hasServiceOnBeyondDefaults: serverController.hasServiceOnBeyondDefaults
            )
            guard shouldOpen else {
                hasCompletedOnboarding = true
                return
            }
            showOnboarding()
        }

        Settings {
            SettingsView(
                model: serverController,
                isMenuBarExtraInserted: appDelegate.isMenuBarExtraInserted
            )
        }

        .commands {
            CommandGroup(replacing: .appTermination) {
                Button("Quit") {
                    NSApplication.shared.terminate(nil)
                }
                .keyboardShortcut("q", modifiers: .command)
            }
        }
    }

    private func showOnboarding() {
        onboardingWizardController.show(
            serverController: serverController,
            isEnabled: $isEnabled,
            onSeen: { hasCompletedOnboarding = true }
        )
    }
}

@Observable
final class AppDelegate: NSObject, NSApplicationDelegate {
    var shouldOpenSettings = false
    var shouldOpenOnboarding = false
    // System removal must not overwrite the user's saved preference.
    var isMenuBarExtraInserted =
        UserDefaults.standard.object(forKey: "showMenuBarExtra") as? Bool ?? true

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { await MailSchedule.shared.run() }
        BusyContactImport.prune()
        // An unset preference defaults to showing the menu bar item.
        if UserDefaults.standard.object(forKey: "showMenuBarExtra") as? Bool == false {
            shouldOpenSettings = true
        }
        // Show the setup wizard until the person finishes it.
        if UserDefaults.standard.object(forKey: "hasCompletedOnboarding") as? Bool != true {
            shouldOpenOnboarding = true
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        // iMCP Helper's Open iMCP button opens imcp-next://pair, which only opens the pairing window.
        guard urls.contains(where: HomeHelperPairing.isPairingURL) else { return }
        Task { await HomeService.shared.pairFromURL() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        // Reopening the app must work even when the menu bar item is absent.
        shouldOpenSettings = true
        return false
    }
}
