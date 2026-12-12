import AppKit
import Sparkle

/// One updater for the lifetime of the primary app, independent of its windows.
@MainActor
final class AppUpdates: NSObject, SPUUpdaterDelegate {
    private var controller: SPUStandardUpdaterController!
    var canRelaunch: () -> Bool = { true }
    private(set) var relaunching = false

    override init() {
        super.init()
        controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: nil)
    }

    var canCheck: Bool { controller.updater.canCheckForUpdates }

    var automatic: Bool {
        get { controller.updater.automaticallyChecksForUpdates }
        set { controller.updater.automaticallyChecksForUpdates = newValue }
    }

    @objc func check() {
        guard canCheck else { return }
        NSApp.unhide(nil)
        NSApp.activate(ignoringOtherApps: true)
        controller.checkForUpdates(nil)
    }

    @objc func toggleAutomatic(_ sender: NSMenuItem) {
        automatic.toggle()
        sender.state = automatic ? .on : .off
    }

    func updaterShouldRelaunchApplication(_ updater: SPUUpdater) -> Bool { canRelaunch() }

    func updaterWillRelaunchApplication(_ updater: SPUUpdater) { relaunching = true }

    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) { relaunching = false }
}
