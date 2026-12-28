import AppKit

/// A disposable background app with the same reopen and activation callbacks
/// as the folder stub. It never contacts Dock Folders or changes Dock tiles.
private final class ProbeDelegate: NSObject, NSApplicationDelegate {
    private func record(_ name: String) {
        let url = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent(name)
        try! Data().write(to: url)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        record("launched")
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { NSApp.terminate(nil) }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        record("reopened")
        return false
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        record("activated")
    }
}

@main
private enum IndicatorLauncherSelfCheck {
    static func main() {
        if CommandLine.arguments.contains("--indicator") {
            let delegate = ProbeDelegate()
            let app = NSApplication.shared
            app.delegate = delegate
            withExtendedLifetime(delegate) { app.run() }
            return
        }

        let url = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let id = Bundle(url: url)!.bundleIdentifier!
        precondition(id.hasPrefix("local.indicator-test."))
        func recorded(_ name: String) -> Bool {
            FileManager.default.fileExists(atPath: url.deletingLastPathComponent().appendingPathComponent(name).path)
        }
        func waitFor(_ condition: () -> Bool) {
            let deadline = Date().addingTimeInterval(4)
            while !condition() && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
            precondition(condition(), "Timed out waiting for indicator")
        }

        let config = IndicatorLauncher.configuration()
        precondition(!config.activates && !config.addsToRecentItems && !config.createsNewApplicationInstance)
        precondition(config.arguments == ["--indicator"])
        precondition(config.appleEvent?.eventClass == kCoreEventClass && config.appleEvent?.eventID == kAEOpenApplication)
        var replies = [NSRunningApplication]()
        func collect(_ app: NSRunningApplication?, _ error: Error?) {
            precondition(Thread.isMainThread && error == nil && app?.bundleIdentifier == id)
            replies.append(app!)
        }
        defer { replies.first?.terminate() }
        for _ in 0..<24 {
            IndicatorLauncher.ensureRunning(at: url, bundleID: id, completion: collect)
        }
        waitFor { replies.count == 24 && recorded("launched") }
        for _ in 0..<24 {
            IndicatorLauncher.ensureRunning(at: url, bundleID: id, completion: collect)
        }
        // Force the OS to receive maintenance requests even if the process
        // lookup missed. No 'rapp' should reach a running indicator.
        for _ in 0..<6 {
            NSWorkspace.shared.openApplication(at: url, configuration: IndicatorLauncher.configuration()) { app, error in
                DispatchQueue.main.async { collect(app, error) }
            }
        }
        waitFor { replies.count == 54 }
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        precondition(Set(replies.map(\.processIdentifier)).count == 1)
        precondition(!recorded("reopened") && !recorded("activated"), "Maintenance opened the panel")

        // A normal user open must still reach the original reopen delegate.
        let user = NSWorkspace.OpenConfiguration()
        user.activates = false
        user.addsToRecentItems = false
        NSWorkspace.shared.openApplication(at: url, configuration: user) { _, _ in }
        waitFor { recorded("reopened") }
        print("Indicator: 54 maintenance requests, one process, no activations or reopens. User reopen delivered.")
    }
}
