import Foundation

/// Isolate the real store implementation from the user's folders.
enum DFShared {
    static let supportDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    static let storeURL = supportDirectory.appendingPathComponent("folders.json")
    static let stubsDirectory = supportDirectory.appendingPathComponent("Folders")
    static let stubBundleIDPrefix = "test."
}

@main
private enum FolderCapacitySelfCheck {
    static func main() throws {
        defer { try? FileManager.default.removeItem(at: DFShared.supportDirectory) }
        var checks = 0
        func expect(_ condition: Bool, _ message: String) {
            if !condition { fatalError(message) }
            checks += 1
        }
        func select(_ size: Int) {
            UserDefaults.standard.setVolatileDomain(["appsPerPage": size], forName: UserDefaults.argumentDomain)
        }
        let store = FolderStore.shared
        let urls = (0...16).map { URL(fileURLWithPath: "/Test/\($0).app") }
        for size in FolderCapacity.sizes {
            select(size)
            expect(FolderCapacity.limit == size, "Grid preference was ignored")
            let existing = urls.prefix(size - 1).map(\.path)
            let last = urls[size - 1]
            let extra = urls[size]
            let accepted = FolderCapacity.Addition([urls[0], last, last, URL(fileURLWithPath: "/Test/Readme")], existing: existing)
            expect(accepted.apps == [last] && accepted.rejectionLabel == nil, "Duplicates should not fill extra slots")
            let overflow = FolderCapacity.Addition([last, extra], existing: existing)
            expect(!overflow.fits && overflow.rejectionLabel == "1 Space Left", "A batch cannot be partially added")
            expect(store.create(name: "Oversized", apps: Array(urls.prefix(size + 1))) == nil, "Oversized creation succeeded")
            let folder = store.create(name: "Full", apps: Array(urls.prefix(size)) + [last])!
            expect(folder.apps.count == size, "Wrong creation size")
            expect(FolderCapacity.Addition([extra], existing: folder.apps).rejectionLabel == "Folder Full", "Full folders accept drops")
            expect(FolderCapacity.Addition([last], existing: folder.apps).apps.isEmpty, "A duplicate would move twice")
            let before = try Data(contentsOf: DFShared.storeURL)
            var changed = false
            store.onChange = { _ in changed = true }
            let rejected = store.update(folder.id) { $0.apps.append(extra.path); $0.name = "Invalid" }
            expect(rejected == nil && !changed && store.folder(id: folder.id) == folder, "Rejected mutation leaked into memory")
            expect(try Data(contentsOf: DFShared.storeURL) == before, "Rejected mutation was saved")
            store.onChange = nil
        }
        select(3)
        store.load()
        let large = store.folders.last!
        expect(large.apps.count == 16, "A smaller grid removed existing apps")
        expect(store.update(large.id) { $0.apps.reverse() }?.apps.first == large.apps.last, "Cannot reorder existing apps")
        expect(store.update(large.id) { $0.apps.removeLast() }?.apps.count == 15, "Cannot remove an app")
        expect(store.update(large.id) { $0.apps[0] = urls.last!.path } == nil, "Oversized folder accepted a new app")
        let files = ["Alpha", "Beta", "Gamma", "Delta"].map { DFShared.supportDirectory.appendingPathComponent($0 + ".app") }
        let source = store.create(name: "Source", apps: Array(files.prefix(2)))!
        let target = store.create(name: "Target", apps: [files[2]])!
        let other = store.create(name: "Other", apps: [files[3]])!
        let empty = store.create(name: "Empty", apps: [])!
        var published = [[Folder]]()
        store.onChange = { _ in published.append(store.folders) }
        let initial = store.folders
        expect(store.move(files, to: target.id) == nil, "An over-capacity merge was allowed")
        expect(store.move([files[0]], to: "gone") == nil, "A removed target accepted an app")
        expect(store.move([files[2]], to: target.id) == nil, "A duplicate move was published")
        expect(store.folders == initial && published.isEmpty, "A rejected move leaked changes")
        store.load()
        expect(store.folders == initial, "A rejected move was persisted")

        let moved = store.move([files[0], files[0], files[3]], to: target.id)
        expect(moved?.target.apps == [files[2].path, files[0].path, files[3].path], "Moved apps lost their stable order")
        expect(moved?.sources.map { $0.id } == [source.id, other.id], "Source tiles are missing from the update")
        expect(store.folder(id: source.id)?.apps == [files[1].path], "A partial transfer removed the source")
        expect(store.folder(id: other.id) == nil && store.folder(id: empty.id) == empty,
               "Only sources emptied by this move should disappear")
        expect(published == [store.folders], "Observers saw an intermediate transfer state")
        store.load()
        expect(published == [store.folders], "Reloading lost a committed move")
        expect(store.move([files[1]], to: target.id) == nil, "A full folder accepted another app")
        expect(store.folder(id: source.id)?.apps == [files[1].path], "Rejecting a drop emptied its source")

        let pair = store.create(name: "Split", apps: [urls[1],urls[2]])!
        let link = store.convertToShortcut(pair, app: urls[1], tile: pair.stubURL)!
        store.load()
        expect(store.folder(id: pair.id) == nil, "Shortcut still appears as a folder")
        expect(store.appForTile(link.stubURL) == urls[1], "Lost a direct launcher on reload")
        let another = store.create(name: "Split", apps: [urls[3]])!
        expect(another.slot != link.slot && another.stubName != link.stubName, "Reused a live shortcut slot")
        store.forgetShortcut(link.id)
        store.load()
        expect(store.shortcuts.isEmpty && store.appForTile(link.stubURL) == link.stubURL, "Stale launcher after promotion")
        store.delete(another.id)
        published = [store.folders]

        // A directory in place of the store file guarantees an atomic write failure.
        let backup = DFShared.supportDirectory.appendingPathComponent("backup.json")
        try FileManager.default.moveItem(at: DFShared.storeURL, to: backup)
        try FileManager.default.createDirectory(at: DFShared.storeURL, withIntermediateDirectories: false)
        expect(store.move([files[1]], to: empty.id) == nil, "A failed write reported success")
        expect(published == [store.folders], "A failed write lost data or notified observers")
        store.onChange = nil
        select(10)
        expect(FolderCapacity.limit == 9, "Invalid grid should use the default")
        print("Folder capacity self-check passed for \(checks) cases.")
    }
}
