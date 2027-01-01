import AppKit

/// Builds the small per-folder apps that live in the Dock, and keeps their tile images current.
enum StubManager {
    private static let classPlaceholder = "DFTile_ZZZZZZZZZZZZZZZZ"
    private static var pendingTiles: [String: DispatchWorkItem] = [:]
    private static var allTilesRefreshGeneration = 0
    private static var allTilesRefreshDelay: DispatchWorkItem?

    static var templateURL: URL {
        Bundle.main.resourceURL!.appendingPathComponent("FolderStub.app", isDirectory: true)
    }

    static var isDarkMode: Bool {
        CFPreferencesAppSynchronize(kCFPreferencesAnyApplication)
        let style = CFPreferencesCopyAppValue("AppleInterfaceStyle" as CFString, kCFPreferencesAnyApplication) as? String
        return style?.lowercased() == "dark"
    }

    private static let preparation = DispatchQueue(label: "DockFolders.Artwork", qos: .userInitiated)

    /// Creates (or rebuilds) the stub app for a folder at `folder.stubURL`.
    static func install(_ folder: Folder) throws {
        stopIndicator(folder)
        try buildStub(folder)
        refreshTile(folder)
        registerWithSystem(folder.stubURL)
    }

    // New live pins launch in indicator mode, which also registers the plug-in.
    // Keep image encoding, signing and registration off the drag run loop.
    static func prepare(_ folder: Folder, shortcut: Bool = false, then completion: @escaping (Error?) -> Void) {
        preparation.async {
            do {
                try buildStub(folder)
                try writeTile(folder, shortcut: shortcut)
                DispatchQueue.main.async { completion(nil) }
            } catch {
                DispatchQueue.main.async { completion(error) }
            }
        }
    }

    private static func buildStub(_ folder: Folder) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: DFShared.stubsDirectory, withIntermediateDirectories: true)
        try fm.createDirectory(at: DFShared.tilesDirectory, withIntermediateDirectories: true)

        let staging = DFShared.stubsDirectory.appendingPathComponent(".\(folder.id)-staging.app", isDirectory: true)
        try? fm.removeItem(at: staging)
        try fm.copyItem(at: templateURL, to: staging)

        let contents = staging.appendingPathComponent("Contents")
        let plugin = contents.appendingPathComponent("PlugIns/FolderTile.docktileplugin")
        // Unique among the plug-ins the Dock loads, and the same for a slot whoever uses it.
        let className = "DFTile_" + (folder.slot.map { String(format: "slot%012d", $0) } ?? folder.id)

        try editPlist(contents.appendingPathComponent("Info.plist")) { info in
            info["CFBundleIdentifier"] = folder.bundleIdentifier
            info["CFBundleName"] = folder.name
            info["CFBundleDisplayName"] = folder.name
            info[DFShared.folderIDInfoKey] = folder.id
            info[DFShared.tileKeyInfoKey] = folder.tileKey
        }
        try editPlist(plugin.appendingPathComponent("Contents/Info.plist")) { info in
            info["CFBundleIdentifier"] = folder.bundleIdentifier + ".tile"
            info["NSPrincipalClass"] = className
            info[DFShared.folderIDInfoKey] = folder.id
            info[DFShared.tileKeyInfoKey] = folder.tileKey
        }

        // Give this copy of the plug-in a unique Objective-C class name (same length as the placeholder).
        let binary = plugin.appendingPathComponent("Contents/MacOS/FolderTile")
        var data = try Data(contentsOf: binary)
        let from = Data(classPlaceholder.utf8), to = Data(className.utf8)
        precondition(from.count == to.count)
        var searchStart = data.startIndex
        while let range = data.range(of: from, in: searchStart..<data.endIndex) {
            data.replaceSubrange(range, with: to)
            searchStart = range.upperBound
        }
        try data.write(to: binary)

        TileRenderer.writeICNS(
            apps: folder.availableAppURLs,
            dark: isDarkMode,
            displayMode: FolderPrefs.dockIconDisplayMode,
            preferredColumns: FolderPrefs.folderGridColumns,
            preferredRows: FolderPrefs.folderGridRows,
            to: contents.appendingPathComponent("Resources/AppIcon.icns")
        )

        // Ad-hoc sign the inner plug-in, then the app.
        try codesign(plugin)
        try codesign(staging)

        let destination = folder.stubURL
        if fm.fileExists(atPath: destination.path) {
            _ = try fm.replaceItemAt(destination, withItemAt: staging)
        } else {
            try fm.moveItem(at: staging, to: destination)
        }
        LSRegisterURL(destination as CFURL, true)
    }

    /// Launches the stub once, invisibly. Until an app has been launched, macOS doesn't trust it
    /// "for binding" and the Dock refuses to load its tile plug-in.
    private static func registerWithSystem(_ stubURL: URL) {
        let path = stubURL.standardizedFileURL.resolvingSymlinksInPath().path
        registering.insert(path)
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.addsToRecentItems = false
        config.createsNewApplicationInstance = true
        config.arguments = ["--register"]
        NSWorkspace.shared.openApplication(at: stubURL, configuration: config) { app, _ in
            DispatchQueue.main.async { waitUntilQuit(app, path: path, deadline: Date().addingTimeInterval(5)) }
        }
    }

    /// Stubs on their one-time registration run (they quit straight away). Launching one again
    /// before it's gone would just hand back that quitting instance.
    static var registering = Set<String>()

    private static func waitUntilQuit(_ app: NSRunningApplication?, path: String, deadline: Date) {
        guard let app, !app.isTerminated, Date() < deadline else { registering.remove(path); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { waitUntilQuit(app, path: path, deadline: deadline) }
    }

    static func remove(_ folder: Folder) {
        pendingTiles.removeValue(forKey: folder.id)?.cancel()
        // Dock removal finishes asynchronously. A new folder can already own
        // the released slot or stub name by the time this callback runs.
        let others = (FolderStore.shared.folders + FolderStore.shared.shortcuts).filter { $0.id != folder.id }
        if !others.contains(where: { $0.tileKey == folder.tileKey }) {
            stopIndicator(folder)
            try? FileManager.default.removeItem(at: DFShared.tileImageURL(for: folder.tileKey))
        }
        if !others.contains(where: { $0.stubName.caseInsensitiveCompare(folder.stubName) == .orderedSame }) {
            LSRegisterURL(folder.stubURL as CFURL, false)
            try? FileManager.default.removeItem(at: folder.stubURL)
        }
    }

    /// Coalesce repeated edits and keep PNG encoding out of the landing animation.
    /// Resolve by ID at execution time: another folder may already own the same tile slot.
    static func scheduleTileRefresh(_ folder: Folder) {
        let id = folder.id
        pendingTiles.removeValue(forKey: id)?.cancel()
        let work = DispatchWorkItem {
            pendingTiles.removeValue(forKey: id)
            guard let current = FolderStore.shared.folder(id: id) else { return }
            refreshTile(current)
        }
        pendingTiles[id] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.20, execute: work)
    }

    static func refreshTile(_ folder: Folder) {
        pendingTiles.removeValue(forKey: folder.id)?.cancel()
        try? writeTile(folder, shortcut: false)
        notify(folder)
    }

    static func showShortcut(_ folder: Folder) {
        pendingTiles.removeValue(forKey: folder.id)?.cancel()
        preparation.async {
            guard (try? writeTile(folder, shortcut: true)) != nil else { return }
            DispatchQueue.main.async { notify(folder) }
        }
    }

    private static func writeTile(_ folder: Folder, shortcut: Bool) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: DFShared.tilesDirectory, withIntermediateDirectories: true)
        let png: Data?
        if shortcut, let url = folder.appURLs.first {
            let icon = AppIconResolver.icon(for: url)
            var rect = CGRect(x: 0, y: 0, width: 512, height: 512)
            guard let cg = icon.cgImage(forProposedRect: &rect, context: nil, hints: nil) else { return }
            png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])
        } else {
            png = TileRenderer.pngData(apps: folder.availableAppURLs, pixelSize: 1024, dark: isDarkMode,
                                      displayMode: FolderPrefs.dockIconDisplayMode,
                                      preferredColumns: FolderPrefs.folderGridColumns, preferredRows: FolderPrefs.folderGridRows)
        }
        try png?.write(to: DFShared.tileImageURL(for: folder.tileKey), options: .atomic)
    }

    private static func notify(_ folder: Folder) {
        DistributedNotificationCenter.default().postNotificationName(
            DFShared.tileChangedNotification, object: folder.tileKey, userInfo: nil, deliverImmediately: true)
    }

    /// Refreshes every folder after a setting that changes the miniature grid. Picker changes can
    /// arrive in quick succession, so debounce them and render one tile per run-loop turn.
    static func refreshAllTiles() {
        allTilesRefreshGeneration += 1
        allTilesRefreshDelay?.cancel()
        let generation = allTilesRefreshGeneration
        let work = DispatchWorkItem {
            refreshAllTiles(generation: generation, index: 0)
        }
        allTilesRefreshDelay = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    private static func refreshAllTiles(generation: Int, index: Int) {
        guard generation == allTilesRefreshGeneration else { return }
        let folders = FolderStore.shared.folders
        guard folders.indices.contains(index) else {
            allTilesRefreshDelay = nil
            return
        }
        refreshTile(folders[index])
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) {
            refreshAllTiles(generation: generation, index: index + 1)
        }
    }

    /// Whether any app in the folder is running.
    static func hasRunningApp(_ folder: Folder, running: Set<String> = FolderPanelController.runningAppPaths()) -> Bool {
        folder.availableAppURLs.contains { running.contains($0.standardizedFileURL.path) }
    }

    /// The Dock only draws its running dot for running apps, so while any app in the folder is
    /// running, the folder's own stub runs too (--indicator) and the Dock shows the real dot.
    /// Folders whose stub is running to change the Dock (pinning or unpinning its tile).
    static var busy = Set<String>()

    static func syncIndicator(_ folder: Folder, running: Bool) {
        guard !busy.contains(folder.id) else { return }
        let instances = NSRunningApplication.runningApplications(withBundleIdentifier: folder.bundleIdentifier)
        // Only for folders that are in the Dock: otherwise the stub would show up as a loose app.
        if running, instances.isEmpty, FileManager.default.fileExists(atPath: folder.stubURL.path),
           DockPrefs.containsTile(for: folder.stubURL) {
            IndicatorLauncher.ensureRunning(at: folder.stubURL, bundleID: folder.bundleIdentifier)
        } else if !running || !DockPrefs.containsTile(for: folder.stubURL) {
            instances.forEach { $0.terminate() }
        }
    }

    static func stopIndicator(_ folder: Folder) {
        NSRunningApplication.runningApplications(withBundleIdentifier: folder.bundleIdentifier).forEach { $0.terminate() }
    }

    /// Quits the folder's stub and calls back once it's gone (forcing it near the end of `wait`).
    /// A stub still running when the Dock restarts comes back as a running tile.
    static func quit(_ folder: Folder, wait: TimeInterval = 2, then done: @escaping () -> Void) {
        let deadline = Date().addingTimeInterval(wait)
        func check() {
            let running = NSRunningApplication.runningApplications(withBundleIdentifier: folder.bundleIdentifier)
                .filter { !$0.isTerminated }
            guard !running.isEmpty, Date() < deadline else { done(); return }
            let force = deadline.timeIntervalSinceNow < 0.7
            running.forEach { _ = force ? $0.forceTerminate() : $0.terminate() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: check)
        }
        check()
    }

    // MARK: - Helpers

    private static func editPlist(_ url: URL, _ edit: (inout [String: Any]) -> Void) throws {
        let data = try Data(contentsOf: url)
        guard var dict = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw CocoaError(.propertyListReadCorrupt)
        }
        edit(&dict)
        let out = try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
        try out.write(to: url)
    }

    private static func codesign(_ url: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        process.arguments = ["--force", "--sign", "-", "--timestamp=none", url.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            throw NSError(domain: "DockFolders", code: Int(process.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: "codesign failed for \(url.lastPathComponent)"])
        }
    }
}
