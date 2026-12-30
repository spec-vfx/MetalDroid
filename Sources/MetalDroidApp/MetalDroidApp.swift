import MetalDroidCore
import SwiftUI

@main
struct MetalDroidApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @ViewState private var model = AppModel.shared

    private var scheme: ColorScheme? {
        switch model.settings.appearance { case "light": .light; case "dark": .dark; default: nil }
    }

    var body: some Scene {
        Window("MetalDroid", id: "library") {
            LibraryView().environment(model).preferredColorScheme(scheme).tint(.ink)
        }
        .defaultSize(width: 860, height: 680)
        .windowStyle(.hiddenTitleBar)
        .windowBackgroundDragBehavior(.enabled)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(replacing: .saveItem) { Button("Close") { NSApp.keyWindow?.performClose(nil) }.keyboardShortcut("w") }
            CommandMenu("Device") { DeviceMenu(id: model.frontDevice, shortcuts: true) }
        }

        Settings { SettingsView().environment(model).preferredColorScheme(scheme).tint(.ink) }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ n: Notification) {
        // `swift run` starts a bare executable, which macOS treats as a background process.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
    }
    func applicationShouldTerminate(_ app: NSApplication) -> NSApplication.TerminateReply {
        let active = AppModel.shared.activeSessions
        guard !active.isEmpty else { return .terminateNow }
        let a = NSAlert()
        a.messageText = active.count == 1 ? "\(active[0].profile.name) is still on" : "\(active.count) devices are still on"
        a.informativeText = "Quitting cuts the power. Android may lose unsaved data."
        a.addButton(withTitle: "Cancel"); a.addButton(withTitle: "Quit Anyway")
        guard a.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        active.forEach { $0.terminateForQuit() }
        return .terminateNow
    }
}
