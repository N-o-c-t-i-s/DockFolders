import AppKit

struct Folder: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    /// Paths of the apps in this folder, in display order.
    var apps: [String]
    /// File name of this folder's stub app inside `DFShared.stubsDirectory`.
    var stubName: String
    /// Set when you turn off Show in Dock, so adding apps doesn't bring the folder back.
    var keepOutOfDock: Bool? = nil
    /// Folders get one of a few reusable stub identifiers ("slots"), so macOS only announces a new
    /// Dock tile extension the first time a slot is ever used, not for every new folder (it keys
    /// them on the identifier, wherever the stub is). Folders made before slots keep their own.
    var slot: Int? = nil

    var appURLs: [URL] { apps.map { URL(fileURLWithPath: $0) } }
    /// App paths that still exist, in display order.
    var availableAppURLs: [URL] {
        appURLs.filter { FileManager.default.fileExists(atPath: $0.path) }
    }
    var stubURL: URL { DFShared.stubsDirectory.appendingPathComponent(stubName, isDirectory: true) }
    var bundleIdentifier: String { DFShared.stubBundleIDPrefix + (slot.map { "slot\($0)" } ?? id) }
    /// Names the folder's tile image; stable per slot, as the Dock may keep a slot's plug-in loaded.
    var tileKey: String { slot.map { "slot\($0)" } ?? id }

}

/// The grid is also the folder's capacity. Older folders may span several pages
/// after the user chooses a smaller grid, but they may only shrink or reorder.
enum FolderCapacity {
    static let sizes = [3, 6, 9, 16]
    static var limit: Int {
        get {
            let size = UserDefaults.standard.integer(forKey: "appsPerPage")
            return sizes.contains(size) ? size : 9
        }
        set { UserDefaults.standard.set(newValue, forKey: "appsPerPage") }
    }

    struct Addition {
        let apps: [URL]
        let available: Int

        init(_ urls: [URL], existing: [String] = [], limit: Int = FolderCapacity.limit) {
            var seen = Set(existing)
            available = max(0, limit - seen.count)
            apps = urls.filter { $0.pathExtension == "app" && seen.insert($0.path).inserted }
        }

        var fits: Bool { apps.count <= available }
        var rejectionLabel: String? {
            if apps.isEmpty { return "Already in Folder" }
            guard !fits else { return nil }
            if available == 0 { return "Folder Full" }
            return available == 1 ? "1 Space Left" : "\(available) Spaces Left"
        }
    }
}

/// Persists folders as JSON in Application Support.
final class FolderStore {
    static let shared = FolderStore()

    private struct FileFormat: Codable {
        var folders: [Folder]
        var shortcuts: [Folder]?
    }

    // A closed app has no live tile to pin. Keep its old slot reserved while
    // the stub acts as a direct launcher until the app runs or the Mac locks.
    private(set) var shortcuts: [Folder] = []

    private(set) var folders: [Folder] = []

    /// Called after any change, with the folder that changed (nil when one was removed).
    var onChange: ((Folder?) -> Void)?

    /// Also posted after any change (Settings listens to it).
    static let didChange = Notification.Name("DockFoldersStoreDidChange")

    private init() { load() }

    func load() {
        guard let data = try? Data(contentsOf: DFShared.storeURL),
              let file = try? JSONDecoder().decode(FileFormat.self, from: data) else { return }
        folders = file.folders
        shortcuts = file.shortcuts ?? []
    }

    private func persist(_ snapshot: [Folder]) throws {
        try FileManager.default.createDirectory(at: DFShared.supportDirectory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(FileFormat(folders: snapshot, shortcuts: shortcuts.isEmpty ? nil : shortcuts))
        try data.write(to: DFShared.storeURL, options: .atomic)
    }

    private func save() { try? persist(folders) }

    /// Publish one durable snapshot. No observer can see an app in both folders or
    /// an intermediate empty source. Removed folders are returned for Dock cleanup.
    func move(_ urls: [URL], to targetID: String) -> (target: Folder, sources: [Folder])? {
        guard let index = folders.firstIndex(where: { $0.id == targetID }) else { return nil }
        let addition = FolderCapacity.Addition(urls, existing: folders[index].apps)
        guard addition.fits, !addition.apps.isEmpty else { return nil }
        let paths = addition.apps.map(\.path)
        let moving = Set(paths)
        var snapshot = folders
        snapshot[index].apps = Self.unique(snapshot[index].apps + paths)
        let target = snapshot[index]
        var sources = [Folder]()
        for i in snapshot.indices where i != index && snapshot[i].apps.contains(where: moving.contains) {
            snapshot[i].apps.removeAll(where: moving.contains)
            sources.append(snapshot[i])
        }
        let emptied = Set(sources.filter { $0.apps.isEmpty }.map(\.id))
        snapshot.removeAll { emptied.contains($0.id) }
        do { try persist(snapshot) } catch { return nil }
        folders = snapshot
        onChange?(target)
        NotificationCenter.default.post(name: Self.didChange, object: nil)
        return (target, sources)
    }

    func folder(id: String) -> Folder? { folders.first { $0.id == id } }

    func folder(stubURL: URL) -> Folder? {
        let path = stubURL.standardizedFileURL.resolvingSymlinksInPath().path
        return folders.first { $0.stubURL.standardizedFileURL.resolvingSymlinksInPath().path == path }
    }

    @discardableResult
    func create(name: String, apps: [URL], shortcut: Bool = false) -> Folder? {
        let paths = Self.unique(apps.map(\.path))
        guard paths.count <= FolderCapacity.limit else { return nil }
        var id = ""
        repeat {
            id = (0..<16).map { _ in String("0123456789abcdef".randomElement()!) }.joined()
        } while folder(id: id) != nil
        let used = Set((folders + shortcuts).compactMap(\.slot))
        let slot = (1...).first { !used.contains($0) }!
        let folder = Folder(id: id, name: name, apps: paths,
                            stubName: uniqueStubName(for: name, excluding: nil), slot: slot)
        if shortcut {
            guard paths.count == 1 else { return nil }
            shortcuts.append(folder)
        } else {
            folders.append(folder)
        }
        save()
        onChange?(folder)
        NotificationCenter.default.post(name: Self.didChange, object: nil)
        return folder
    }

    @discardableResult
    func update(_ id: String, _ mutate: (inout Folder) -> Void) -> Folder? {
        guard let index = folders.firstIndex(where: { $0.id == id }) else { return nil }
        var updated = folders[index]
        mutate(&updated)
        updated.apps = Self.unique(updated.apps)
        guard updated.apps.count <= FolderCapacity.limit ||
              Set(updated.apps).isSubset(of: folders[index].apps) else { return nil }
        folders[index] = updated
        save()
        onChange?(folders[index])
        NotificationCenter.default.post(name: Self.didChange, object: nil)
        return folders[index]
    }

    func convertToShortcut(_ folder: Folder, app: URL, tile: URL) -> Folder? {
        guard let index = folders.firstIndex(where: { $0.id == folder.id }),
              folder.apps.contains(app.path) else { return nil }
        var link = folder
        link.apps = [app.path]
        link.stubName = tile.lastPathComponent
        shortcuts.append(link)
        let previous = folders.remove(at: index)
        do { try persist(folders) } catch {
            folders.insert(previous, at: index)
            shortcuts.removeLast()
            return nil
        }
        onChange?(nil)
        NotificationCenter.default.post(name: Self.didChange, object: nil)
        return link
    }

    func forgetShortcut(_ id: String) {
        shortcuts.removeAll { $0.id == id }
        save()
    }

    func appForTile(_ url: URL) -> URL {
        shortcuts.first { $0.stubURL.path == url.path }?.appURLs.first ?? url
    }

    func delete(_ id: String) {
        folders.removeAll { $0.id == id }
        save()
        onChange?(nil)
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }

    /// A file-system friendly, unique stub bundle name for a folder name.
    func uniqueStubName(for name: String, excluding id: String?) -> String {
        var base = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if base.isEmpty || base.hasPrefix(".") { base = "Folder" + base }
        var candidate = base + ".app"
        var n = 2
        let taken = Set((folders + shortcuts).filter { $0.id != id }.map { $0.stubName.lowercased() })
        while taken.contains(candidate.lowercased()) {
            candidate = "\(base) \(n).app"
            n += 1
        }
        return candidate
    }

    private static func unique(_ paths: [String]) -> [String] {
        var seen = Set<String>()
        return paths.filter { seen.insert($0).inserted }
    }
}
