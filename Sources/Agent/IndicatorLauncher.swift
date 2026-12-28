import AppKit

/// Background maintenance must not look like a user reopening a folder.
/// All callers and completions run on the main queue.
enum IndicatorLauncher {
    typealias Completion = (NSRunningApplication?, Error?) -> Void
    private static var pending: [String: [Completion]] = [:]

    static func configuration() -> NSWorkspace.OpenConfiguration {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.addsToRecentItems = false
        config.arguments = ["--indicator"]
        // With a nil event Launch Services sends 'rapp' to an existing process,
        // even with activates=false. Explicit 'oapp' also covers a race between
        // checking for a process and the system actually launching it.
        config.appleEvent = NSAppleEventDescriptor(
            eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEOpenApplication),
            targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID))
        return config
    }

    static func ensureRunning(at url: URL, bundleID: String, completion: @escaping Completion = { _, _ in }) {
        dispatchPrecondition(condition: .onQueue(.main))
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        if pending[path] != nil {
            pending[path]?.append(completion)
            return
        }
        // The bundle-ID lookup can briefly miss a running stub during app churn.
        if let app = NSWorkspace.shared.runningApplications.first(where: {
            !$0.isTerminated && $0.bundleIdentifier == bundleID &&
            $0.bundleURL?.standardizedFileURL.resolvingSymlinksInPath().path == path
        }) {
            completion(app, nil)
            return
        }
        pending[path] = [completion]
        NSWorkspace.shared.openApplication(at: url, configuration: configuration()) { app, error in
            DispatchQueue.main.async {
                let callbacks = pending.removeValue(forKey: path) ?? []
                callbacks.forEach { $0(app, error) }
            }
        }
    }
}
