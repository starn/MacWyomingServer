import AppKit
import SwiftUI

@MainActor
enum WindowPresentation {
    enum Scene: String, CaseIterable {
        case logs, test, settings, echoMuseParameters, timersAndAlarms
    }

    private static func configure(_ window: NSWindow) {
        window.level = .floating
        window.hidesOnDeactivate = false
        window.collectionBehavior = window.collectionBehavior.subtracting(.canJoinAllSpaces).union(.moveToActiveSpace)
    }

    private static let windows = NSMapTable<NSString, NSWindow>.strongToWeakObjects()
    private static var presentation: Task<Void, Never>?

    static func open(_ scene: Scene, using open: @escaping () -> Void) {
        presentation?.cancel()
        presentation = Task { @MainActor in
            // A native status-item menu can still be closing when its action runs.
            try? await Task.sleep(for: .milliseconds(40))
            guard !Task.isCancelled else { return }
            NSApp.activate()
            open()

            // SwiftUI can publish the NSWindow before ordering it, and AppKit can
            // activate after the first order request. Wait for both to settle.
            var raisedWindow: NSWindow?
            for delay in [0, 60, 120, 240, 480] {
                try? await Task.sleep(for: .milliseconds(delay))
                guard !Task.isCancelled else { return }
                guard let window = windows.object(forKey: scene.rawValue as NSString),
                      window.isVisible || window.isMiniaturized else {
                    if raisedWindow != nil { return }
                    continue
                }
                if window === raisedWindow, NSApp.isActive, window.isKeyWindow, window.isOnActiveSpace { return }
                configure(window)
                bringForward(window)
                raisedWindow = window
            }
        }
    }

    static func bringForward(_ window: NSWindow) {
        NSApp.activate()
        if window.isMiniaturized { window.deminiaturize(nil) }
        // The activation request may still be pending when the window is ordered.
        window.orderFrontRegardless()
        window.makeKeyAndOrderFront(nil)
    }

    struct WindowReader: NSViewRepresentable {
        let scene: Scene

        func makeNSView(context: Context) -> ReaderView {
            ReaderView(scene: scene)
        }

        func updateNSView(_ view: ReaderView, context: Context) {}

        final class ReaderView: NSView {
            private let scene: Scene

            init(scene: Scene) {
                self.scene = scene
                super.init(frame: .zero)
            }

            required init?(coder: NSCoder) { nil }

            override func viewDidMoveToWindow() {
                super.viewDidMoveToWindow()
                guard let window else { return }
                configure(window)
                windows.setObject(window, forKey: scene.rawValue as NSString)
            }
        }
    }
}
