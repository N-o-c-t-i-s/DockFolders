import AppKit

/// All menu and ordering operations are serialized, off the drag run loop.
/// Only address the Dock PID, and verify selection before each small batch.
enum LivePlacement {
    private static let queue = DispatchQueue(label: "DockFolders.LivePlacement", qos: .userInitiated)
    private static let ax = DockAX.shared
    private static var promoting = Set<String>()

    private static func perform(_ job: @escaping () -> Bool, then done: @escaping (Bool) -> Void) {
        // A full-screen Space can hide the Dock while a drop is settling.
        // Avoid showing menus over full-screen playback. Never restart it.
        if !CoreDock.autoHideEnabled && DockPrefs.isDockHidden {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { perform(job, then: done) }
            return
        }
        queue.async {
            let ok = job()
            DispatchQueue.main.async {
                if !ok && !CoreDock.autoHideEnabled && DockPrefs.isDockHidden {
                    perform(job, then: done)
                } else { done(ok) }
            }
        }
    }

    private static func position(_ url: URL, before anchor: URL) -> Bool {
        guard let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first,
              !ax.isFocused, NSEvent.pressedMouseButtons == 0,
              let tile = ax.item(for: url), ax.holdOpen(selecting: tile) else { return false }
        defer { if !dock.isTerminated { ax.releaseHold() } }
        for step in 0...10 {
            Thread.sleep(forTimeInterval: step == 0 ? 0.025 : 0.035)
            guard !dock.isTerminated, NSEvent.pressedMouseButtons == 0 else { return false }
            let items = ax.items
            guard let source = items.firstIndex(where: { $0.url?.path == url.path }),
                  let target = items.firstIndex(where: { $0.url?.path == anchor.path }) else { return false }
            let distance = DockPrefs.steps(from: source, before: target)
            if distance == 0 { return true }
            guard step < 10, ax.isFocused,
                  (AX.value(items[source].element, "AXSelected") as Bool?) == true else { return false }
            let key: CGKeyCode = CoreDock.orientation == .bottom ? (distance > 0 ? 124 : 123) : (distance > 0 ? 125 : 126)
            for _ in 0..<min(6, abs(distance)) {
                for down in [true, false] {
                    let event = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down)
                    event?.flags = [.maskAlternate, .maskNumericPad, .maskSecondaryFn]
                    event?.postToPid(dock.processIdentifier)
                }
            }
        }
        return false
    }

    private static func pin(_ url: URL, before anchor: URL?) -> Bool {
        var attempts = 0
        for attempt in 0..<14 {
            if attempt != 0 { Thread.sleep(forTimeInterval: 0.08) }
            guard NSEvent.pressedMouseButtons == 0, let tile = ax.item(for: url),
                  (AX.value(tile.element, "AXIsApplicationRunning") as Bool?) == true else { continue }
            attempts += 1
            guard attempts <= 3 else { return false }
            guard DockLive.setKept(true, tile: tile) else { continue }
            guard let anchor else { return true }
            for _ in 0..<4 {
                Thread.sleep(forTimeInterval: 0.09)
                if position(url, before: anchor) { return true }
            }
            return false
        }
        return false
    }

    private static func removePin(_ url: URL) -> Bool {
        Thread.sleep(forTimeInterval: 0.14)
        for _ in 0..<3 {
            ax.reset()
            if ax.item(for: url) == nil { return true }
            if NSEvent.pressedMouseButtons == 0 && DockLive.unpinApp(at: url) {
                Thread.sleep(forTimeInterval: 0.13)
                return true
            }
            Thread.sleep(forTimeInterval: 0.10)
        }
        return false
    }

    static func unpin(_ url: URL, then completion: @escaping (Bool) -> Void) {
        perform({ removePin(url) }, then: completion)
    }

    static func install(_ folder: Folder, before anchor: URL?, shortcut: Bool = false,
                        completion: @escaping (Bool) -> Void) {
        StubManager.busy.insert(folder.id)
        func finish(_ ok: Bool) {
            StubManager.busy.remove(folder.id)
            if ok { DockPrefs.noteLivePin(folder.stubURL, tile: DockPrefs.folderTile(folder)) }
            if shortcut { StubManager.stopIndicator(folder) }
            else if let current = FolderStore.shared.folder(id: folder.id) {
                StubManager.syncIndicator(current, running: StubManager.hasRunningApp(current))
            }
            completion(ok)
        }
        StubManager.prepare(folder, shortcut: shortcut) { error in
            if let error {
                finish(false)
                FolderActions.stubFailed("Couldn’t create the folder.", error)
                return
            }
            let store = FolderStore.shared
            guard store.folder(id: folder.id) != nil || store.shortcuts.contains(folder) else {
                StubManager.remove(folder)
                finish(false)
                return
            }
            IndicatorLauncher.ensureRunning(at: folder.stubURL, bundleID: folder.bundleIdentifier) { app, error in
                guard app != nil, error == nil else { finish(false); return }
                perform({ pin(folder.stubURL, before: anchor) }, then: finish)
            }
        }
    }

    static func forget(_ link: Folder) {
        let store = FolderStore.shared
        guard store.shortcuts.contains(link) else { return }
        store.forgetShortcut(link.id)
        StubManager.remove(link)
        DockSettle.changed()
    }

    static func retire(_ link: Folder) {
        guard !promoting.contains(link.id) else { return }
        promoting.insert(link.id)
        unpin(link.stubURL) { ok in
            promoting.remove(link.id)
            if ok {
                DockPrefs.noteLiveRemoval(link.stubURL)
                forget(link)
            }
        }
    }

    /// A closed application cannot be pinned through its running menu.
    /// Its old tile launches it directly until a native tile becomes available.
    static func promoteRunning(_ running: Set<String>) {
        let store = FolderStore.shared
        for link in store.shortcuts {
            guard let app = link.appURLs.first, running.contains(app.path),
                  !StubManager.busy.contains(link.id), promoting.insert(link.id).inserted else { continue }
            perform({
                ax.item(for: link.stubURL) != nil && pin(app, before: link.stubURL) && removePin(link.stubURL)
            }) { ok in
                promoting.remove(link.id)
                if ok {
                    DockPrefs.noteLivePin(app, tile: DockPrefs.appTile(for: app))
                    DockPrefs.noteLiveRemoval(link.stubURL)
                    forget(link)
                }
            }
        }
    }

    static func restore(_ app: URL, before anchor: URL?) {
        if DockPrefs.containsTile(for: app) { return }
        if FolderPanelController.runningAppPaths().contains(app.path) {
            perform({ pin(app, before: anchor) }) { ok in
                if ok { DockPrefs.noteLivePin(app, tile: DockPrefs.appTile(for: app)) }
                else { DockSettle.addApp(app, near: "") }
            }
        } else if let link = FolderStore.shared.create(name: FolderPanelController.displayName(of: app),
                                                       apps: [app], shortcut: true) {
            install(link, before: anchor, shortcut: true) { ok in
                if !ok {
                    forget(link)
                    DockSettle.addApp(app, near: "")
                }
                DockSettle.changed()
            }
        }
    }
}
