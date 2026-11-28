import AppKit
import SwiftUI

@MainActor
enum WindowPresentation {
    enum Scene: String { case logs, test, settings, echoMuseParameters }

    private static let windows = NSMapTable<NSString, NSWindow>.strongToWeakObjects()
    private static var pending: Scene?

    static func open(_ scene: Scene, using open: @escaping () -> Void) {
        // Let the native status-item menu dismiss before asking macOS for focus.
        DispatchQueue.main.async {
            pending = scene
            NSApp.activate()
            open()
            DispatchQueue.main.async { frontIfRequested(scene) }
        }
    }

    static func bringForward(_ window: NSWindow) {
        NSApp.activate()
        if window.isMiniaturized { window.deminiaturize(nil) }
        // The activation request may still be pending when the window is ordered.
        window.orderFrontRegardless()
        window.makeKeyAndOrderFront(nil)
    }

    private static func frontIfRequested(_ scene: Scene) {
        guard pending == scene, let window = windows.object(forKey: scene.rawValue as NSString),
              window.isVisible || window.isMiniaturized else { return }
        pending = nil
        bringForward(window)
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
                windows.setObject(window, forKey: scene.rawValue as NSString)
                DispatchQueue.main.async { [scene] in frontIfRequested(scene) }
            }
        }
    }
}
