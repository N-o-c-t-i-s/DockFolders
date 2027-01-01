import AppKit

/// Dragging an app's tile in the Dock (the Dock does the dragging; this only watches, through the
/// event tap):
///  • Hold it over a folder for a moment and the folder springs open (outlined); let go on the
///    folder or in it, and the app goes in.
///  • Hold it over another app to preview both icons in the same popup.
///
/// Targets are where tiles are right now (the Dock slides them aside as you drag, opening a gap
/// under the pointer; a gap is never a target). A quick pass over a tile doesn't count either, so
/// rearranging the Dock works as usual.
final class DockDragCollector {
    static let shared = DockDragCollector()

    private enum Target: Equatable {
        case folder(String)
        case app(URL)
    }

    private struct Tile {
        let target: Target
        let item: DockItem
        var frame: CGRect
        var liveItem: DockItem {
            DockItem(element: item.element, subrole: item.subrole, title: item.title, url: item.url, frame: frame)
        }
    }

    private var dragged: URL?
    private(set) var fromFinder = false
    private var acquired: Tile?
    private var draggedFolderID: String?
    private var lastPoint: CGPoint?
    private var currentTiles: [Tile] = []
    private var hover: Target?
    private var hoverSince: TimeInterval = 0
    private var openFolderID: String?
    private var awaySince: TimeInterval?
    private var armedApp: URL?
    private var rejectedFolderID: String?
    private var sampling: Timer?
    private var lastIndexTime: TimeInterval = 0
    private var releaseSeen: TimeInterval?
    private var springGuard: Timer?
    private var springNudge: CGFloat = 1

    private static let folderHoldDelay: TimeInterval = 0.10
    private static let createFolderHoldDelay: TimeInterval = 0.5
    private static let crossingGrace: TimeInterval = 0.16

    func began(_ item: DockItem) {
        guard let url = item.url else { return }
        begin(url, finder: false)
    }

    func begin(_ url: URL, finder: Bool) {
        cancel()
        fromFinder = finder
        if !finder { DockPrefs.noteDockEdited() }
        dragged = url
        EventInterceptor.shared.watchDragEscape(true)
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        draggedFolderID = FolderStore.shared.folders.first {
            FolderActions.dockURL(for: $0).standardizedFileURL.resolvingSymlinksInPath().path == path
        }?.id
        rebuildIndex()
        // A stationary mouse also needs fresh frames while the Dock makes room.
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            self?.sample()
        }
        sampling = timer
        RunLoop.main.add(timer, forMode: .common)
        if !finder { startSpringGuard() }
    }

    func moved(to point: CGPoint) {
        guard dragged != nil else { return }
        let first = lastPoint == nil
        lastPoint = point
        if first { sample() }
    }

    private func sample() {
        guard dragged != nil, let point = lastPoint else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard NSEvent.pressedMouseButtons & 1 != 0 else {
            // Let an already queued mouse-up finish first. A missing mouse-up
            // (interrupted tap, switched Space) must never commit a drop.
            if let releaseSeen {
                if now - releaseSeen > 0.15 { cancel() }
            } else { releaseSeen = now }
            return
        }
        releaseSeen = nil
        let panel = FolderPanelController.shared
        // Finder can enter a folder that was already open, bypassing the tile.
        if fromFinder, openFolderID == nil, armedApp == nil, panel.dropBodyContains(cocoa(point)),
           let id = panel.folderID, let tile = currentTiles.first(where: { $0.target == .folder(id) }),
           let proposal = addition(to: id), proposal.rejectionLabel == nil,
           panel.showDropTarget(folderID: id, item: tile.liveItem, urls: proposal.apps) {
            openFolderID = id
        }
        if let open = openFolderID {
            if panel.folderID != open || !panel.heldForDrop {
                openFolderID = nil
                resetHover()
            } else if panel.dropBodyContains(cocoa(point)) {
                awaySince = nil
                resetHover()
                panel.setDropTargeted(true)
                return
            }
        }
        let tile = hit(at: point)
        if let armedApp, panel.folderID == FolderPanelController.mergeID {
            if panel.dropBodyContains(cocoa(point)) || tile?.target == .app(armedApp) {
                awaySince = nil
                return
            }
            if tile == nil {
                guard let awaySince else { self.awaySince = now; return }
                if now - awaySince < Self.crossingGrace { return }
            }
            awaySince = nil
        }
        if let open = openFolderID {
            if tile?.target == .folder(open) {
                awaySince = nil
                resetHover()
                acquired = tile
                panel.setDropTargeted(true)
                return
            }
            // Cross the space between the tile and the panel without
            // collapsing it. An adjacent folder can arm during this grace.
            panel.setDropTargeted(false)
            if let awaySince {
                if now - awaySince >= Self.crossingGrace { dismissDrop() }
            } else { awaySince = now }
        }
        if tile?.target != hover {
            resetHover()
            hover = tile?.target
            acquired = tile
            hoverSince = now
        }
        guard let tile else { return }
        if armedApp != nil { return }
        if rejectedFolderID != nil {
            DockTag.shared.move(toTile: tile.frame)
            return
        }
        switch tile.target {
        case .folder(let id):
            guard now - hoverSince >= Self.folderHoldDelay,
                  let addition = addition(to: id) else { return }
            dismissDrop()
            if let reason = addition.rejectionLabel {
                rejectedFolderID = id
                DockTag.shared.show(reason, forTile: tile.frame)
                return
            }
            guard panel.showDropTarget(folderID: id, item: tile.liveItem, urls: addition.apps) else {
                resetHover()
                return
            }
            openFolderID = id
            awaySince = nil
        case .app(let url):
            guard now - hoverSince >= Self.createFolderHoldDelay, let dragged else { return }
            dismissDrop()
            armedApp = url
            panel.showMergeTarget(item: tile.liveItem, incoming: dragged)
        }
    }

    private func addition(to id: String) -> FolderCapacity.Addition? {
        guard id != draggedFolderID, let folder = FolderStore.shared.folder(id: id) else { return nil }
        if let sourceID = draggedFolderID {
            guard let source = FolderStore.shared.folder(id: sourceID) else { return nil }
            return FolderCapacity.Addition(source.appURLs, existing: folder.apps)
        }
        guard let url = dragged else { return nil }
        return FolderCapacity.Addition([FolderStore.shared.appForTile(url)], existing: folder.apps)
    }

    private func resetHover() {
        if armedApp != nil { FolderPanelController.shared.close(ifShowing: FolderPanelController.mergeID) }
        if rejectedFolderID != nil { DockTag.shared.hide() }
        acquired = nil
        armedApp = nil
        rejectedFolderID = nil
        hover = nil
    }

    private func dismissDrop() {
        guard let open = openFolderID else { return }
        openFolderID = nil
        awaySince = nil
        let panel = FolderPanelController.shared
        guard panel.folderID == open, panel.heldForDrop else { return }
        panel.heldForDrop = false
        panel.setDropTargeted(false)
        panel.close()
    }

    private func finish() {
        if dragged != nil { EventInterceptor.shared.watchDragEscape(false) }
        sampling?.invalidate()
        sampling = nil
        springGuard?.invalidate()
        springGuard = nil
        resetHover()
        dragged = nil
        fromFinder = false
        draggedFolderID = nil
        lastPoint = nil
        releaseSeen = nil
        currentTiles.removeAll(keepingCapacity: true)
        openFolderID = nil
        awaySince = nil
    }

    func cancel() {
        dismissDrop()
        finish()
    }

    // Finder delivers popup drops to AppKit. Only observe releases on the
    // Dock here, so an application cannot be added by both paths.
    func finderReleased(at point: CGPoint) {
        guard fromFinder, !FolderPanelController.shared.dropBodyContains(cocoa(point)) else { return }
        ended(at: point)
    }

    func ended(at point: CGPoint) {
        guard let url = dragged else { cancel(); return }
        if !fromFinder { DockPrefs.noteDockEdited() }
        let panel = FolderPanelController.shared
        if let open = openFolderID, panel.folderID == open, panel.heldForDrop {
            let inPopup = panel.dropBodyContains(cocoa(point))
            guard inPopup || hit(at: point)?.target == .folder(open),
                  let proposal = addition(to: open), proposal.rejectionLabel == nil else { cancel(); return }
            let sourceFolder = draggedFolderID
            let external = fromFinder
            finish()
            panel.heldForDrop = false
            panel.setDropTargeted(false)
            let accepted: Bool
            if let sourceFolder {
                accepted = FolderActions.mergeFolder(sourceFolder, into: open)
            } else if external && inPopup {
                accepted = FolderActions.add([url], to: open, removeFromDock: true)
            } else {
                accepted = FolderActions.dropFromDock(url, into: open, releasedOnDock: !inPopup)
            }
            if accepted { panel.showDropLanded() } else { panel.close(ifShowing: open) }
        } else if let armed = armedApp, panel.folderID == FolderPanelController.mergeID,
                  panel.dropBodyContains(cocoa(point)) || hit(at: point)?.target == .app(armed) {
            cancel()
            FolderActions.combineInDock(dragged: url, onto: armed)
        } else {
            cancel()
        }
    }

    // MARK: Spring-loading

    /// Holding a dragged item on an app's Dock tile for half a second makes the Dock spring-load
    /// it (showing that app's windows to drop into). Other apps can't switch that off for the
    /// Dock alone, so while the drag rests on a folder's or app's tile, nudge the Dock's idea of the
    /// pointer by a point every 0.2 s (sent only to the Dock; the real pointer doesn't move, and
    /// the Dock drops under the real pointer), so it never counts as resting.
    private func startSpringGuard() {
        springGuard?.invalidate()
        springGuard = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            // Only while resting on the tile being held over (a sprung folder, or an app).
            guard let self, self.dragged != nil,
                  let resting = self.openFolderID.map({ Target.folder($0) }) ?? self.hover,
                  let point = self.lastPoint, NSEvent.pressedMouseButtons & 1 != 0,
                  self.hit(at: point)?.target == resting,
                  let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else { return }
            self.springNudge = -self.springNudge
            let p = CGPoint(x: point.x + self.springNudge, y: point.y)
            CGEvent(mouseEventSource: nil, mouseType: .leftMouseDragged, mouseCursorPosition: p, mouseButton: .left)?
                .postToPid(dock.processIdentifier)
        }
    }

    // MARK: Where the tiles are

    private func rebuildIndex() {
        currentTiles = tiles(excluding: dragged)
        lastIndexTime = ProcessInfo.processInfo.systemUptime
    }

    private func hit(at point: CGPoint, retry: Bool = true) -> Tile? {
        let vertical = CoreDock.orientation != .bottom
        var invalid = false
        for index in currentTiles.indices {
            let tile = currentTiles[index]
            guard DockDropGeometry.nearby(point, frame: tile.frame) else { continue }
            let frame = AX.frame(tile.item.element)
            guard frame.width > 0, frame.height > 0 else { invalid = true; continue }
            currentTiles[index].frame = frame
            let tracking = tile.target == hover || openFolderID.map { tile.target == .folder($0) } == true
            if DockDropGeometry.accepts(point, frame: frame, vertical: vertical, tracking: tracking) {
                return currentTiles[index]
            }
        }
        // Native insertion can slide a tile away from a stationary pointer.
        // Retain only a center that was actually entered, never a fresh gap.
        if let acquired, DockDropGeometry.accepts(point, frame: acquired.frame, vertical: vertical, tracking: true) {
            return acquired
        }
        // AX elements sometimes become invalid when Dock rebuilds its list.
        if invalid, retry, ProcessInfo.processInfo.systemUptime - lastIndexTime > 0.18 {
            rebuildIndex()
            return hit(at: point, retry: false)
        }
        return nil
    }

    /// Folders and ordinary apps in the Dock (not Finder, the Apps launcher, or the dragged app).
    private func tiles(excluding draggedURL: URL?) -> [Tile] {
        func path(_ url: URL?) -> String? { url?.standardizedFileURL.resolvingSymlinksInPath().path }
        let folders = Dictionary(FolderStore.shared.folders.compactMap { folder in
            path(FolderActions.dockURL(for: folder)).map { ($0, folder.id) }
        }, uniquingKeysWith: { first, _ in first })
        let skip = path(draggedURL)
        return DockAX.shared.items.compactMap { item in
            guard item.frame.width > 0, let url = item.url, let p = path(url), p != skip else { return nil }
            if let id = folders[p] { return id == draggedFolderID ? nil : Tile(target: .folder(id), item: item, frame: item.frame) }
            guard draggedFolderID == nil, item.subrole == "AXApplicationDockItem", url.pathExtension == "app" else { return nil }
            let bundleID = Bundle(url: url)?.bundleIdentifier
            guard bundleID != "com.apple.finder", bundleID != "com.apple.apps.launcher" else { return nil }
            return Tile(target: .app(url), item: item, frame: item.frame)
        }
    }

    private func cocoa(_ p: CGPoint) -> CGPoint {
        CGPoint(x: p.x, y: (NSScreen.screens.first?.frame.height ?? 0) - p.y)
    }
}
