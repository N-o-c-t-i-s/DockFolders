import AppKit
import UniformTypeIdentifiers

/// Everything that creates, edits or removes folders (and the matching Dock tiles).
enum FolderActions {
    private static var store: FolderStore { .shared }

    // MARK: Creating

    /// New folders are named after their apps' categories (see FolderNaming), or "Folder" when
    /// the apps don't say; you can rename them in Settings.
    static let folderName = "Folder"

    /// Keep the target's position even when the pointer leaves the Dock.
    static func combineInDock(dragged: URL, onto target: URL) {
        let apps = [target, dragged].map(store.appForTile)
        guard apps[0].path != apps[1].path,
              let folder = store.create(name: FolderNaming.name(for: apps), apps: apps) else { return }
        FolderPanelController.shared.close()
        let anchor = DockPrefs.containsTile(for: target) ? target : nil
        LivePlacement.install(folder, before: anchor) { ok in
            guard store.folder(id: folder.id) != nil else { return }
            guard ok else {
                // Do not remove either original if the replacement was interrupted.
                store.delete(folder.id)
                LivePlacement.unpin(folder.stubURL) { removed in
                    if removed { StubManager.remove(folder) }
                }
                return
            }
            takeFromOtherFolders(apps, except: folder.id)
            for url in [dragged, target] {
                if let link = store.shortcuts.first(where: { $0.stubURL.path == url.path }) {
                    LivePlacement.retire(link)
                } else {
                    DockPrefs.noteLiveRemoval(url)
                    LivePlacement.unpin(url) { removed in
                        if !removed { DockPrefs.forgetLive(url) }
                    }
                }
            }
            EventInterceptor.shared.update(folders: store.folders)
            NotificationCenter.default.post(name: FolderStore.didChange, object: nil)
        }
    }

    /// Creates a folder and adds its tile to the end of the Dock's apps.
    static func createFolder(apps: [URL]) {
        let addition = FolderCapacity.Addition(apps)
        guard addition.fits else {
            reportCapacity("Maximum \(FolderCapacity.limit) Apps per Folder")
            return
        }
        let apps = addition.apps
        guard let folder = store.create(name: FolderNaming.name(for: apps), apps: apps) else { return }
        do {
            try StubManager.install(folder)
        } catch {
            store.delete(folder.id)
            stubFailed("Couldn’t create the folder.", error)
            return
        }
        takeFromOtherFolders(apps, except: folder.id)
        EventInterceptor.shared.update(folders: store.folders)
        if !folder.apps.isEmpty { showInDock(folder) }
    }

    /// Re-adds folders whose tiles were dragged out of the Dock (their contents were kept).
    static func putBackInDock(_ folderIDs: [String]) {
        // Only folders with something in them belong in the Dock.
        let folders = folderIDs.compactMap(store.folder(id:))
            .filter { !$0.apps.isEmpty && !DockPrefs.containsTile(for: dockURL(for: $0)) }
        func next(_ rest: ArraySlice<Folder>) {
            guard let folder = rest.first else { return }
            showInDock(folder) { _ in next(rest.dropFirst()) }
        }
        next(folders[...])
    }

    // MARK: The Dock, live

    /// Puts a folder's tile in the Dock with no restart and no sound (see DockLive), checking the
    /// Dock really kept it and trying once more if not. Never restarts the Dock: if it still won't,
    /// the folder stays out of it (Settings shows Show in Dock off).
    private static func showInDock(_ folder: Folder, attempts: Int = 2, completion: @escaping (Bool) -> Void = { _ in }) {
        if !FileManager.default.fileExists(atPath: folder.stubURL.path) { try? StubManager.install(folder) }
        DockPrefs.noteLivePin(folder.stubURL, tile: DockPrefs.folderTile(folder))
        NotificationCenter.default.post(name: FolderStore.didChange, object: nil)
        DockLive.pinFolder(folder) { kept in
            if !kept, attempts > 1 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { showInDock(folder, attempts: attempts - 1, completion: completion) }
                return
            }
            if !kept { DockPrefs.forgetLive(folder.stubURL) }
            StubManager.syncIndicator(folder, running: StubManager.hasRunningApp(folder))
            EventInterceptor.shared.update(folders: store.folders)
            NotificationCenter.default.post(name: FolderStore.didChange, object: nil)
            completion(kept)
        }
    }

    /// Takes a folder's tile out of the Dock with no restart and no poof (see DockLive).
    private static func hideFromDock(_ folder: Folder, completion: @escaping () -> Void = {}) {
        let tileURL = dockURL(for: folder)
        // The tile is going, so a name still waiting to reach it doesn't matter any more.
        let oldStub = pendingRenames.removeValue(forKey: folder.id)
        FolderPanelController.shared.close(ifShowing: folder.id)
        DockPrefs.noteLiveRemoval(tileURL)
        DockSettle.forget(folder.id)
        NotificationCenter.default.post(name: FolderStore.didChange, object: nil)
        DockLive.unpinFolder(folder, tileURL: tileURL) { ok in
            if !ok { DockSettle.restartLater() }
            if let oldStub, oldStub.path != folder.stubURL.path { removeStub(at: oldStub) }
            EventInterceptor.shared.update(folders: store.folders)
            NotificationCenter.default.post(name: FolderStore.didChange, object: nil)
            completion()
        }
    }

    /// An app dragged from the Dock onto a folder: it goes into the folder, and its tile leaves the
    /// Dock as quickly as possible.
    @discardableResult
    static func dropFromDock(_ url: URL, into folderID: String, releasedOnDock: Bool) -> Bool {
        let app = store.appForTile(url)
        guard add([app], to: folderID, removeFromDock: false) else { return false }
        if app.path != url.path { return true }
        DockPrefs.noteLiveRemoval(url)
        if releasedOnDock {
            // Let go on the Dock itself: the Dock has just set the tile down beside the folder. Take
            // it out the moment its menu answers (a running app just stops being kept).
            removeWhenSettled(url, in: folderID, delay: 0.25)
        } else {
            // Let go above the Dock: the Dock removes the tile itself, as for any app dragged off.
            // If it was let go too close and the Dock kept it, take it out.
            let running = NSWorkspace.shared.runningApplications.contains {
                $0.bundleURL?.standardizedFileURL.path == url.standardizedFileURL.path
            }
            if running {
                // A running tile can remain visible after it was unpinned.
                // Only retry if the Dock actually saved a pin after the drop.
                DockPrefs.whenDockSaved {
                    if DockPrefs.savedContains(url) {
                        removeWhenSettled(url, in: folderID, delay: 0)
                    }
                }
            } else {
                removeWhenSettled(url, in: folderID, delay: 0.5)
            }
        }
        return true
    }

    private static func removeWhenSettled(_ url: URL, in folderID: String, delay: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            // The user can drag the app back out while the Dock settles.
            guard store.folder(id: folderID)?.apps.contains(url.path) == true else { return }
            LivePlacement.unpin(url) { ok in
                if !ok { DockPrefs.forgetLive(url) }
            }
        }
    }

    /// Keep the original slot clickable while returning apps to the Dock.
    /// An actual drag has already pinned its source at the requested location.
    static func emptyFolder(_ folderID: String, moved: URL? = nil, native: Bool = false, before: URL? = nil) {
        guard let folder = store.folder(id: folderID) else { return }
        let apps = folder.availableAppURLs
        guard let remaining = apps.first(where: { $0.path != moved?.path }) else {
            delete(folderID)
            return
        }
        let tile = dockURL(for: folder)
        if !DockPrefs.containsTile(for: tile) {
            delete(folderID)
            for app in apps { LivePlacement.restore(app, before: nil) }
            return
        }
        FolderPanelController.shared.close(ifShowing: folderID)
        guard let link = store.convertToShortcut(folder, app: remaining, tile: tile) else { return }
        pendingRenames.removeValue(forKey: folderID)
        DockSettle.forget(folderID)
        if tile.path != folder.stubURL.path { removeStub(at: folder.stubURL) }
        StubManager.showShortcut(link)
        StubManager.stopIndicator(folder)
        for app in apps where app.path != remaining.path {
            if native && moved?.path == app.path {
                DockPrefs.noteLivePin(app, tile: DockPrefs.appTile(for: app))
            } else {
                LivePlacement.restore(app, before: before)
            }
        }
        LivePlacement.promoteRunning(FolderPanelController.runningAppPaths())
    }

    /// A folder dragged onto another: all its apps move in (after the others), and the dragged
    /// folder, left empty, goes (its tile leaving the Dock).
    @discardableResult
    static func mergeFolder(_ sourceID: String, into targetID: String) -> Bool {
        guard sourceID != targetID, let source = store.folder(id: sourceID) else { return false }
        // Only a successful addition may remove apps from the source. The normal
        // move path deletes it if all its apps were transferred.
        return add(source.appURLs, to: targetID, removeFromDock: false)
    }

    /// Takes apps' tiles out of the Dock (each with the Dock's poof, unless the app is running:
    /// then it just stops being kept). Never restarts the Dock.
    private static func takeOutOfDock(_ urls: [URL], completion: @escaping () -> Void = {}) {
        guard !urls.isEmpty else { completion(); return }
        let group = DispatchGroup()
        for url in urls {
            group.enter()
            DockPrefs.noteLiveRemoval(url)
            LivePlacement.unpin(url) { ok in
                if !ok { DockPrefs.forgetLive(url) }
                group.leave()
            }
        }
        group.notify(queue: .main, execute: completion)
    }

    // MARK: Adding / removing apps

    // Only collapse a visible source after a removal. Keep new and hidden
    // folders editable, and use the normal Empty Folder path for placement.
    private static func collapseSingle(_ folder: Folder) -> Bool {
        guard folder.apps.count == 1, folder.availableAppURLs.count == 1,
              folder.keepOutOfDock != true, DockPrefs.containsTile(for: dockURL(for: folder)) else { return false }
        emptyFolder(folder.id)
        return true
    }

    /// An app lives in one folder at a time: putting it in a folder moves it there, out of any
    /// other. A folder left empty by that goes, as when you take out its last app yourself.
    private static func takeFromOtherFolders(_ urls: [URL], except folderID: String?) {
        let paths = Set(urls.map(\.path))
        for other in store.folders where other.id != folderID && other.apps.contains(where: paths.contains) {
            guard let updated = store.update(other.id, { $0.apps.removeAll(where: paths.contains) }) else { continue }
            if updated.apps.isEmpty { delete(other.id) } else if !collapseSingle(updated) { StubManager.scheduleTileRefresh(updated) }
        }
    }

    /// Revalidate the source at release, not just when the pointer entered the target.
    @discardableResult
    static func transfer(_ url: URL, from sourceID: String, to targetID: String) -> Bool {
        guard sourceID != targetID, store.folder(id: sourceID)?.apps.contains(url.path) == true,
              FileManager.default.fileExists(atPath: url.path) else { return false }
        return add([url], to: targetID, removeFromDock: false)
    }

    @discardableResult
    static func add(_ appURLs: [URL], to folderID: String, removeFromDock: Bool) -> Bool {
        guard let before = store.folder(id: folderID) else { return false }
        let addition = FolderCapacity.Addition(appURLs, existing: before.apps)
        guard !addition.apps.isEmpty else { return false }
        if let reason = addition.rejectionLabel {
            reportCapacity(reason, folder: before)
            return false
        }
        let apps = addition.apps
        guard let change = store.move(apps, to: folderID) else { return false }
        let folder = change.target
        for link in store.shortcuts where apps.contains(where: { link.apps.contains($0.path) }) {
            LivePlacement.retire(link)
        }
        for source in change.sources {
            if source.apps.isEmpty { finishDeletion(source) } else if !collapseSingle(source) { StubManager.scheduleTileRefresh(source) }
        }
        StubManager.scheduleTileRefresh(folder)
        FolderPanelController.shared.reload()

        // A folder joins the Dock once it has its first app (unless you turned Show in Dock off).
        let joinDock = before.apps.isEmpty && !folder.apps.isEmpty && folder.keepOutOfDock != true
            && !DockPrefs.containsTile(for: dockURL(for: folder))
        let leavingDock = removeFromDock ? apps.filter(DockPrefs.containsTile(for:)) : []
        guard joinDock || !leavingDock.isEmpty else { return true }
        FolderPanelController.shared.close()
        takeOutOfDock(leavingDock) {
            if joinDock { showInDock(folder) }
        }
        return true
    }

    private static let capacityTag = DockTag()
    private static var capacityNotice: DispatchWorkItem?

    /// Show a short, nonactivating label near the target or the picker.
    private static func reportCapacity(_ message: String, folder: Folder? = nil) {
        let mouse = NSEvent.mouseLocation
        let height = NSScreen.screens.first?.frame.height ?? 0
        let pointer = CGRect(x: mouse.x, y: height - mouse.y, width: 1, height: 1)
        let tile = folder.flatMap { DockAX.shared.item(for: dockURL(for: $0)) }
        let atPicker = SettingsController.shared.settingsWindow?.isKeyWindow == true
        capacityNotice?.cancel()
        capacityTag.show(message, forTile: atPicker ? pointer : tile?.frame ?? pointer)
        let hide = DispatchWorkItem { capacityTag.hide() }
        capacityNotice = hide
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6, execute: hide)
    }

    static func chooseApps(for folderID: String) {
        guard let folder = store.folder(id: folderID) else { return }
        let available = FolderCapacity.limit - Set(folder.apps).count
        guard available > 0 else {
            reportCapacity("Folder Full", folder: folder)
            return
        }
        let previous = NSWorkspace.shared.frontmostApplication
        NSApp.activate()
        let panel = NSOpenPanel()
        panel.title = "Add Apps to “\(folder.name)”"
        panel.prompt = "Add"
        panel.allowsMultipleSelection = available > 1
        panel.message = available == 1 ? "Choose one app." : "Choose up to \(available) apps."
        panel.canChooseDirectories = false
        panel.treatsFilePackagesAsDirectories = false
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        // Its own identity, so it remembers the view you last used in it (e.g. Gallery) apart from
        // other open panels. (macOS doesn't let apps pick the view themselves.)
        panel.identifier = NSUserInterfaceItemIdentifier("DockFoldersAddApps")
        if let window = SettingsController.shared.settingsWindow, window.isVisible {
            panel.beginSheetModal(for: window) { response in
                if response == .OK { add(panel.urls, to: folderID, removeFromDock: false) }
            }
            return
        }
        let response = panel.runModal()
        previous?.activate()
        if response == .OK { add(panel.urls, to: folderID, removeFromDock: false) }
    }

    /// `deleteIfEmpty`: from the folder itself, taking out its last app deletes the folder (like
    /// iOS). From Settings it's kept, empty and out of the Dock, until apps are added again.
    static func removeApp(_ url: URL, from folderID: String, deleteIfEmpty: Bool = false) {
        guard store.folder(id: folderID)?.apps.contains(url.path) == true,
              let folder = store.update(folderID, { $0.apps.removeAll { $0 == url.path } }) else { return }
        if collapseSingle(folder) { return }
        StubManager.scheduleTileRefresh(folder)
        FolderPanelController.shared.reload()
        guard folder.apps.isEmpty else { return }
        if deleteIfEmpty { delete(folderID) } else { removeFromDock(folderID) }
    }

    static func moveAppToDock(_ url: URL, from folderID: String, at point: CGPoint? = nil, native: Bool = false) {
        if let folder = store.folder(id: folderID), folder.apps.count == 2, folder.apps.contains(url.path),
           folder.availableAppURLs.count == 2,
           DockPrefs.containsTile(for: dockURL(for: folder)) {
            let before = native ? nil : point.flatMap { DockPrefs.dropAnchor(for: url, at: $0, native: false) }
            emptyFolder(folderID, moved: url, native: native, before: before)
            return
        }
        if native { DockPrefs.noteLivePin(url, tile: DockPrefs.appTile(for: url)) }
        guard store.folder(id: folderID)?.apps.contains(url.path) == true,
              let folder = store.update(folderID, { $0.apps.removeAll { $0 == url.path } }) else { return }
        StubManager.scheduleTileRefresh(folder)
        FolderPanelController.shared.close()
        if !DockPrefs.containsTile(for: url) {
            let running = NSWorkspace.shared.runningApplications.contains {
                $0.bundleURL?.standardizedFileURL.path == url.standardizedFileURL.path
            }
            if running {
                // Its tile is already showing; just keep it (silent).
                DockPrefs.noteLivePin(url, tile: DockPrefs.appTile(for: url))
                // Wait for the animation, or for the Dock to restore a hidden running tile.
                let delay = OpenAppsInFolders.isActive ? 0.6 : 0.22
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                    guard !store.folders.contains(where: { $0.apps.contains(url.path) }) else { return }
                    if !DockLive.pinRunningApp(at: url) { DockSettle.addApp(url, near: folderID) }
                }
            } else {
                // Only a restart can add a tile for an app that isn't open: save it for a quiet moment.
                DockSettle.addApp(url, near: folderID)
            }
        }
        // Its last app: the folder goes (like iOS).
        if folder.apps.isEmpty { delete(folderID) }
    }

    /// Empty folders have nothing to show, so they're kept out of the Dock.
    static func removeEmptyFoldersFromDock() {
        let empty = store.folders.filter { $0.apps.isEmpty && DockPrefs.containsTile(for: dockURL(for: $0)) }
        func next(_ rest: ArraySlice<Folder>) {
            guard let folder = rest.first else { return }
            hideFromDock(folder) { next(rest.dropFirst()) }
        }
        next(empty[...])
    }

    /// Removes stored app paths that no longer exist and refreshes every affected folder.
    @discardableResult
    static func removeMissingApps() -> Bool {
        precondition(Thread.isMainThread, "removeMissingApps must run on the main thread")

        var changed = false
        var affectedFolders: [Folder] = []
        for folder in store.folders {
            let missingPaths = Set(folder.apps.filter {
                !FileManager.default.fileExists(atPath: $0)
            })
            guard !missingPaths.isEmpty,
                  let updated = store.update(folder.id, {
                      $0.apps.removeAll { missingPaths.contains($0) }
                  }) else { continue }
            changed = true
            affectedFolders.append(updated)
        }

        if changed {
            affectedFolders.forEach(StubManager.refreshTile)
            StubManager.refreshAllTiles()
            FolderPanelController.shared.reload()
        }
        removeEmptyFoldersFromDock()
        return changed
    }

    // MARK: Folder-level

    // MARK: Renaming (from Settings)

    /// Renames waiting to reach the Dock: folder id → the stub its Dock tile still points at.
    /// The Dock only reads names when it starts, so they go out with the next unseen restart
    /// (see DockSettle), or straight away with Update Now.
    private static var pendingRenames: [String: URL] = [:]

    static func hasPendingRename(_ folderID: String) -> Bool { pendingRenames[folderID] != nil }
    static var hasPendingRenames: Bool { !pendingRenames.isEmpty }

    /// Hands the waiting renames to DockSettle, which writes them into the Dock.
    static func takePendingRenames() -> [String: URL] {
        defer { pendingRenames.removeAll() }
        return pendingRenames
    }

    /// After a rename reached the Dock: the old stubs can go.
    static func finishRenames(_ renames: [String: URL]) {
        let currentStubs = Set(store.folders.map { $0.stubURL.path })
        for old in renames.values where !currentStubs.contains(old.path) { removeStub(at: old) }
    }

    /// The stub the folder's Dock tile currently points at.
    /// Making a folder's app failed: usually because App Management is off, which the setup
    /// window explains (and lets you turn on); anything else, say so.
    static func stubFailed(_ title: String, _ error: Error) {
        if !Permissions.checkAppManagement() {
            OnboardingController.shared.show()
        } else {
            Prompt.error(title, error)
        }
    }

    static func dockURL(for folder: Folder) -> URL { pendingRenames[folder.id] ?? folder.stubURL }

    static func rename(_ folderID: String, to newName: String) {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let folder = store.folder(id: folderID), name != folder.name else { return }
        let tileURL = dockURL(for: folder)
        let inDock = DockPrefs.containsTile(for: tileURL)
        let previousStub = folder.stubURL
        let stubName = store.uniqueStubName(for: name, excluding: folderID)
        // Record which stub the Dock tile still uses *before* the store announces the change,
        // so anything refreshing right then (Settings) still sees the folder as in the Dock.
        let newStubPath = DFShared.stubsDirectory.appendingPathComponent(stubName, isDirectory: true).path
        if inDock, tileURL.path != newStubPath {
            pendingRenames[folderID] = tileURL
        } else {
            pendingRenames.removeValue(forKey: folderID)   // back to the name the Dock already shows
        }
        guard let renamed = store.update(folderID, { $0.name = name; $0.stubName = stubName }) else { return }
        do {
            try StubManager.install(renamed)
        } catch {
            stubFailed("Couldn’t rename the folder.", error)
            return
        }
        // A stub from an earlier rename that never reached the Dock can go right away.
        if previousStub.path != tileURL.path, previousStub.path != renamed.stubURL.path {
            removeStub(at: previousStub)
        }
        if !inDock, tileURL.path != renamed.stubURL.path {
            removeStub(at: tileURL)
        }
        EventInterceptor.shared.update(folders: store.folders)
        FolderPanelController.shared.close()
        NotificationCenter.default.post(name: FolderStore.didChange, object: nil)
        DockSettle.changed()
    }

    /// Picks up renames that hadn't reached the Dock when Dock Folders last quit: the tile still
    /// points at the folder's old stub. They go out with the next unseen restart.
    static func recoverPendingRenames() {
        for folder in store.folders where pendingRenames[folder.id] == nil {
            guard !DockPrefs.containsTile(for: folder.stubURL),
                  let tileURL = DockPrefs.tileURL(bundleID: folder.bundleIdentifier),
                  tileURL.deletingLastPathComponent().resolvingSymlinksInPath().path
                    == DFShared.stubsDirectory.resolvingSymlinksInPath().path else { continue }
            pendingRenames[folder.id] = tileURL
        }
        guard !pendingRenames.isEmpty else { return }
        EventInterceptor.shared.update(folders: store.folders)
        DockSettle.changed()
    }

    private static func removeStub(at url: URL) {
        LSRegisterURL(url as CFURL, false)
        try? FileManager.default.removeItem(at: url)
    }

    /// Takes a folder's tile out of the Dock but keeps the folder (it can be put back from Settings).
    static func removeFromDock(_ folderID: String) {
        guard let folder = store.folder(id: folderID), DockPrefs.containsTile(for: dockURL(for: folder)) else { return }
        hideFromDock(folder)
    }

    /// Deletes a folder entirely (its apps stay installed). It's gone from Settings at once; its
    /// tile slides out of the Dock a moment later.
    static func delete(_ folderID: String) {
        guard let folder = store.folder(id: folderID) else { return }
        store.delete(folderID)
        finishDeletion(folder)
    }

    private static func finishDeletion(_ folder: Folder) {
        let folderID = folder.id
        FolderPanelController.shared.close(ifShowing: folderID)
        let inDock = DockPrefs.containsTile(for: dockURL(for: folder))
        EventInterceptor.shared.update(folders: store.folders)
        if inDock {
            hideFromDock(folder) { StubManager.remove(folder) }
        } else {
            if let old = pendingRenames.removeValue(forKey: folderID), old.path != folder.stubURL.path { removeStub(at: old) }
            DockSettle.forget(folderID)
            StubManager.remove(folder)
        }
    }

    /// Sets a folder's app order (from Settings); the Dock icon's 2×2 preview follows.
    static func setAppOrder(_ folderID: String, _ urls: [URL]) {
        guard let folder = store.folder(id: folderID) else { return }
        let ordered = urls.map(\.path).filter { folder.apps.contains($0) }
        let rest = folder.apps.filter { !ordered.contains($0) }
        guard ordered + rest != folder.apps,
              let updated = store.update(folderID, { $0.apps = ordered + rest }) else { return }
        StubManager.refreshTile(updated)
        FolderPanelController.shared.reload()
    }

    /// Reorders a folder's apps (from Settings); the Dock icon's 2×2 preview follows.
    static func moveApps(in folderID: String, from offsets: IndexSet, to destination: Int) {
        guard let folder = store.update(folderID, { folder in
            var apps = folder.apps
            let moving = offsets.map { apps[$0] }
            for index in offsets.sorted(by: >) { apps.remove(at: index) }
            let insertAt = destination - offsets.filter { $0 < destination }.count
            apps.insert(contentsOf: moving, at: max(0, min(insertAt, apps.count)))
            folder.apps = apps
        }) else { return }
        StubManager.refreshTile(folder)
        FolderPanelController.shared.reload()
    }

    /// An empty new folder. It joins the Dock (at the end of its apps) once it has an app.
    @discardableResult
    static func newEmptyFolder() -> String? {
        guard let folder = store.create(name: folderName, apps: []) else { return nil }
        do {
            try StubManager.install(folder)
        } catch {
            store.delete(folder.id)
            stubFailed("Couldn’t create the folder.", error)
            return nil
        }
        EventInterceptor.shared.update(folders: store.folders)
        return folder.id
    }

    // MARK: Helpers

}

// MARK: - Small modal prompts

enum Prompt {
    static func text(title: String, message: String?, defaultValue: String, confirm: String, icon: NSImage?) -> String? {
        let previous = NSWorkspace.shared.frontmostApplication
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = title
        if let message { alert.informativeText = message }
        if let icon { alert.icon = icon }
        alert.addButton(withTitle: confirm)
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(string: defaultValue)
        field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        let response = alert.runModal()
        previous?.activate()
        guard response == .alertFirstButtonReturn else { return nil }
        let value = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    static func confirm(title: String, message: String, confirm: String, icon: NSImage?) -> Bool {
        let previous = NSWorkspace.shared.frontmostApplication
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        if let icon { alert.icon = icon }
        alert.addButton(withTitle: confirm)
        alert.addButton(withTitle: "Cancel")
        let response = alert.runModal()
        previous?.activate()
        return response == .alertFirstButtonReturn
    }

    static func error(_ title: String, _ error: Error) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = error.localizedDescription
        NSApp.activate()
        alert.runModal()
    }
}
