import AppKit
import SwiftUI

@MainActor
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    private let onClose: (SettingsWindowController) -> Void

    init(controller: AppController, onClose: @escaping (SettingsWindowController) -> Void = { _ in }) {
        self.onClose = onClose
        let view = SettingsView(controller: controller)
        let hostingController = NSHostingController(rootView: view)
        // The window has a fixed size; letting SwiftUI drive its min/ideal/max size makes every
        // update re-measure the whole ScrollView content.
        hostingController.sizingOptions = []
        let window = NSWindow(contentViewController: hostingController)
        window.title = "ResponseAi 設定"
        window.setContentSize(NSSize(width: 640, height: 640))
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    /// A closed window kept alive would still observe the controllers and re-layout on every change.
    func windowWillClose(_ notification: Notification) {
        AppLog.write("settings window closed; releasing view")
        onClose(self)
    }
}
