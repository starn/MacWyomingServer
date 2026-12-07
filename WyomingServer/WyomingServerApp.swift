import AppKit
import SwiftUI

@main
struct WyomingServerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model: AppModel

    init() {
        let model = AppModel()
        _model = State(initialValue: model)
        AppDelegate.model = model
    }

    var body: some Scene {
        MenuBarExtra {
            MenuBarContentView()
                .environment(model)
        } label: {
            // Template images (Assets): filled bubble when running, outline when stopped.
            Image(model.serverState.isRunning ? "MenuBarIcon" : "MenuBarIconStopped")
                .renderingMode(.template)
                .accessibilityLabel(Text(model.serverState.isRunning ? "Wyoming Server, running" : "Wyoming Server, stopped"))
        }
        .menuBarExtraStyle(.window)

        Window("Logs", id: WindowPresentation.Scene.logs.rawValue) {
            LogsView()
                .environment(model)
                .background(WindowPresentation.WindowReader(scene: .logs))
        }
        .defaultSize(width: 720, height: 440)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)

        Window("Test", id: WindowPresentation.Scene.test.rawValue) {
            TestView()
                .environment(model)
                .background(WindowPresentation.WindowReader(scene: .test))
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)

        Window("All Echo Dots Parameters", id: WindowPresentation.Scene.echoMuseParameters.rawValue) {
            EchoMuseParametersView()
                .environment(model)
                .background(WindowPresentation.WindowReader(scene: .echoMuseParameters))
        }
        .defaultSize(width: 530, height: 650)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)

        Window("Timers & Alarms", id: WindowPresentation.Scene.timersAndAlarms.rawValue) {
            TimersAndAlarmsView()
                .environment(model)
                .background(WindowPresentation.WindowReader(scene: .timersAndAlarms))
        }
        .defaultSize(width: 650, height: 480)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)

        Settings {
            SettingsView()
                .environment(model)
                .background(WindowPresentation.WindowReader(scene: .settings))
        }
    }
}

/// Starts the model at launch and shuts the server down cleanly before quitting.
final class AppDelegate: NSObject, NSApplicationDelegate {
    @MainActor static var model: AppModel?

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { @MainActor in
            await AppDelegate.model?.bootstrap()
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Task { @MainActor in
            await AppDelegate.model?.stopServer()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
