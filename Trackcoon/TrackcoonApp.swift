import SwiftUI
import AppKit

private final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

@main struct TrackcoonApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Window("Trackcoon", id: "main") {
            ContentView()
                .background(SidebarToolbarFilter())
        }
    }
}

// SwiftUI can restore the standard sidebar item when switching toolbar IDs.
private struct SidebarToolbarFilter: NSViewRepresentable {
    final class Host: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self, name: NSToolbar.willAddItemNotification, object: nil)
            guard window != nil else { return }
            center.addObserver(
                self, selector: #selector(toolbarWillChange(_:)),
                name: NSToolbar.willAddItemNotification, object: nil)
            scheduleRemoval()
        }

        @objc private func toolbarWillChange(_ notification: Notification) {
            guard let toolbar = notification.object as? NSToolbar,
                toolbar === window?.toolbar
            else { return }
            scheduleRemoval()
        }

        func scheduleRemoval() {
            // Wait until AppKit finishes inserting the new toolbar items.
            DispatchQueue.main.async { [weak self] in
                guard let toolbar = self?.window?.toolbar else { return }
                for (index, item) in toolbar.items.enumerated().reversed()
                where item.itemIdentifier == .toggleSidebar
                    || item.itemIdentifier.rawValue.lowercased().contains("togglesidebar")
                    || item.itemIdentifier.rawValue.lowercased().contains("sidebartoggle")
                    || item.action == #selector(NSSplitViewController.toggleSidebar(_:)) || item.label == "Hide Sidebar"
                    || item.label == "Show Sidebar"
                {
                    toolbar.removeItem(at: index)
                }
            }
        }
    }

    func makeNSView(context: Context) -> Host { Host() }
    func updateNSView(_ view: Host, context: Context) { view.scheduleRemoval() }
}
