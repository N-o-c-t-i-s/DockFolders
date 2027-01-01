import AppKit
import QuartzCore

import SwiftUI

private final class FileDropHost: NSHostingView<FolderPanelView> {
    var fileTarget: ((CGPoint) -> URL?)?
    var didOpenFiles: (() -> Void)?

    private func incomingApp(_ sender: NSDraggingInfo) -> (URL, CGPoint)? {
        let panel = FolderPanelController.shared
        guard let window = sender.draggingDestinationWindow,
              sender.draggingSourceOperationMask.contains(.copy),
              panel.canReceiveFiles || DockDragCollector.shared.fromFinder else { return nil }
        let point = window.convertPoint(toScreen: sender.draggingLocation)
        guard panel.dropBodyContains(point),
              let app = FileDrop.application(from: sender.draggingPasteboard.pasteboardItems ?? []) else { return nil }
        return (app, point)
    }

    private func target(_ sender: NSDraggingInfo) -> URL? {
        guard let window = sender.draggingDestinationWindow, sender.draggingSourceOperationMask.contains(.copy),
              sender.draggingPasteboard.availableType(from: [.fileURL]) != nil else { return nil }
        return fileTarget?(window.convertPoint(toScreen: sender.draggingLocation))
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        draggingUpdated(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        target(sender) != nil || incomingApp(sender) != nil ? .copy : []
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        draggingUpdated(sender) == .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        if let (app, point) = incomingApp(sender) {
            let collector = DockDragCollector.shared
            let panel = FolderPanelController.shared
            if panel.heldForDrop && collector.fromFinder {
                collector.ended(at: CGPoint(x: point.x, y: (NSScreen.screens.first?.frame.height ?? 0) - point.y))
                return true
            }
            guard let id = panel.folderID else { return false }
            if collector.fromFinder { collector.cancel() }
            return FolderActions.add([app], to: id, removeFromDock: true)
        }
        guard let app = target(sender),
              let files = FileDrop.urls(from: sender.draggingPasteboard) else { return false }
        NSWorkspace.shared.open(files, withApplicationAt: app, configuration: .init()) { _, error in
            if let error { DispatchQueue.main.async { NSApp.presentError(error) } }
        }
        didOpenFiles?()
        return true
    }

}

/// A borderless, non-activating panel: clicking it never steals focus from your current app.
final class FolderPanel: NSPanel {
    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isFloatingPanel = true
        // After isFloatingPanel (which resets the level). Must sit above the Dock's window (level 20).
        level = .popUpMenu
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        animationBehavior = .none
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
    }

    // Never actually key (the Dock keeps keyboard focus so it stays on screen), but drawn as if it
    // were: Liquid Glass "recedes" in windows that aren't focused, flattening its edges.
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override var isKeyWindow: Bool { true }
}

/// Shows a folder's popup above its Dock tile and behaves like the Dock's own name label:
/// it rides on the tile as it magnifies, keeps the Dock up while you're in it, and goes away
/// (letting an auto-hiding Dock hide) once you've moved off it for a moment.
final class FolderPanelController: NSObject {
    static let shared = FolderPanelController()

    private struct ScreenConfiguration: Equatable {
        let frames: [CGRect]
        let scales: [CGFloat]

        init(screens: [NSScreen] = NSScreen.screens) {
            frames = screens.map(\.frame)
            scales = screens.map(\.backingScaleFactor)
        }
    }

    private let model = FolderPanelModel()
    private var passive = false
    private var incomingPath: String?
    private lazy var panel: FolderPanel = {
        let panel = FolderPanel()
        let host = FileDropHost(rootView: FolderPanelView(model: model))
        host.sizingOptions = []
        panel.contentView = host
        host.fileTarget = { [weak self] in self?.applicationForDrop(at: $0) }
        host.didOpenFiles = { [weak self] in self?.close() }
        host.registerForDraggedTypes([.fileURL])
        return panel
    }()

    private(set) var folderID: String?
    private var holdingDock = false
    private var hoverCandidate: (path: String, since: CFTimeInterval)?
    private var hoverIdentifier = ""
    private var iconMotion = IconHoverMotion()
    private var iconLimit: CGFloat = 1
    private var lastIconTick: CFTimeInterval?
    private var lastPreferenceCheck: CFTimeInterval = 0
    private var observers: [NSObjectProtocol] = []
    private var runningObserver: NSObjectProtocol?
    private var displayLink: CADisplayLink?
    private var frameCount = 0

    /// The folder's Dock tile and the live frame used for hit-testing and Dock holding.
    private var tileItem: DockItem?
    private var liveTileFrame: CGRect = .zero
    /// The panel follows a filtered frame. Hit testing always uses the live Dock tile.
    private var follower = PopupTileFollower()
    private var lastFrameTime: CFTimeInterval?
    private var liveTileMissingCount = 0
    private var dockPID: pid_t?
    private var openedOrientation = CoreDock.orientation
    private var openedScreens: ScreenConfiguration?
    private var magnificationEnabled = DockGeometry.dockMagnifies
    /// The Dock bar (AX list) frame, in Cocoa coordinates; refreshed a few times a second.
    private var barFrame: CGRect = .zero
    /// Where the popup currently is (Cocoa): glass including its pointer, and the body alone.
    private var popupFrame: CGRect = .zero
    private var bodyFrame: CGRect = .zero

    /// Resting width of one Dock tile (icon + spacing), measured when the popup opens.
    private var dockPitch: CGFloat?
    /// When the pointer left the popup and the folder tile (nil while it's on one of them).
    private var awaySince: Date?
    /// Whether the pointer has been on the popup or the folder tile since it opened. Until then
    /// (e.g. opened without the mouse), it stays open until dismissed.
    private var pointerEngaged = false
    /// Until this time, losing the Dock's focus (e.g. hiding the frontmost app activated another
    /// one) re-holds the Dock instead of closing the popup.
    private var keepOpenUntil = Date.distantPast

    // Swipe paging state.
    private var scrollMonitor: Any?
    private var swiping = false
    private var swipeTranslation: CGFloat = 0
    private var swipeSamples: [(time: TimeInterval, dx: CGFloat)] = []
    private var lastWheelStep = Date.distantPast

    var isOpen: Bool { folderID != nil }

    /// Sprung open by an app dragged from the Dock: stays open until that drag ends.
    var heldForDrop = false
    /// Opened by resting the pointer on its tile (Settings → Open folders on hover): it closes
    /// sooner once the pointer moves on, like the Dock's own hover.
    private var openedByHover = false
    /// Identifies the current presentation so stale close timers cannot order out a newer popup.
    private var presentationGeneration = 0
    /// After an app was dropped in: stays open (and holds the Dock) a moment so you see it land.
    private var showLandedUntil = Date.distantPast

    private override init() {
        super.init()
        model.onOpen = { [weak self] app in self?.launch(app) }
        model.onSelectPage = { [weak self] page in self?.go(toPage: page) }
        model.onDragBegin = { [weak self] app, point in self?.beginDrag(app, at: point) }
        model.onDragEnd = { [weak self] in self?.endDrag() }
        model.onMenu = { [weak self] app, point in
            guard let self, let folderID = self.folderID else { return }
            GlassMenuController.shared.show(AppMenu.entries(for: app, folderID: folderID), at: point)
        }
    }

    // MARK: Showing

    func toggle(folderID: String, item: DockItem?) {
        FolderHover.shared.noteOpened(folderID)
        if self.folderID == folderID {
            // With hover opening, it's usually open already by the time you click: keep it.
            if FolderPrefs.opensOnHover { openedByHover = false } else { close() }
            return
        }
        show(folderID: folderID, item: item)
    }

    static let mergeID = "merge-preview"

    // A proposed folder uses the same panel and incoming slot as a transfer.
    // It has no stored record or Dock stub until the user drops.
    func showMergeTarget(item: DockItem, incoming: URL) {
        guard let tile = item.url else { return }
        let target = FolderStore.shared.appForTile(tile)
        let incoming = FolderStore.shared.appForTile(incoming)
        let preview = Folder(id: Self.mergeID, name: FolderNaming.name(for: [target, incoming]),
                             apps: [target.path], stubName: "")
        show(folderID: preview.id, item: item, incoming: [incoming], preview: preview)
    }

    func showDropTarget(folderID: String, item: DockItem, urls: [URL], alignedTo source: CGRect? = nil) -> Bool {
        guard let folder = FolderStore.shared.folder(id: folderID) else { return false }
        let addition = FolderCapacity.Addition(urls, existing: folder.apps)
        guard addition.rejectionLabel == nil else { return false }
        show(folderID: folderID, item: item, incoming: addition.apps, alignedTo: source)
        return self.folderID == folderID && heldForDrop
    }

    var canReceiveFiles: Bool {
        !passive && !heldForDrop && localDrag == nil && model.dragging == nil && !GlassMenuController.shared.isOpen
    }

    private func applicationForDrop(at point: CGPoint) -> URL? {
        guard canReceiveFiles, dropBodyContains(point), model.isPresented, !model.closing,
              model.isSettled, !swiping else { return nil }
        let m = model.metrics
        let start = model.page * m.perPage
        let count = min(m.perPage, model.apps.count - start)
        guard let slot = m.iconSlot(at: bodyPoint(point), count: count) else { return nil }
        let app = model.apps[start + slot]
        return app.isPreview ? nil : app.url
    }

    func dropBodyContains(_ point: CGPoint) -> Bool {
        isOpen && bodyFrame.contains(point) && !isOverDock(point)
    }

    func show(folderID: String, item: DockItem?, viaHover: Bool = false, fileDrag: Bool = false, incoming: [URL] = [],
              alignedTo source: CGRect? = nil, preview: Folder? = nil) {
        guard let folder = preview ?? FolderStore.shared.folder(id: folderID),
              let item = item ?? DockAX.shared.item(for: FolderActions.dockURL(for: folder)) else { return }
        // A short hop between neighbouring folders is one continuous movement.
        // Keep the visible panel and its velocity instead of replaying the entrance.
        let handoff = viaHover && openedByHover && isOpen && model.isPresented
            && magnificationEnabled && !FolderPopupMotion.reduceMotion
            && openedOrientation == CoreDock.orientation && !heldForDrop && model.dragging == nil
            && hypot(item.frame.midX - liveTileFrame.midX, item.frame.midY - liveTileFrame.midY)
                <= max(item.frame.width, item.frame.height) * 1.65
        // AX enumeration and loading icons can outlast a fast pass over a tile.
        // Prepare first, then validate the latest pointer before replacing the panel.
        let dropping = !incoming.isEmpty
        if !handoff && !dropping && !fileDrag { DockAX.shared.dismissMenus() }
        let pitch = dropping ? (dockPitch ?? FolderPrefs.dockIconSize + 2) :
            (handoff ? dockPitch : DockAX.shared.restingPitch())
        var apps = Self.apps(in: folder)
        for url in incoming {
            apps.append(FolderApp(url: url, name: Self.displayName(of: url),
                                  icon: AppIconResolver.icon(for: url), isRunning: false, isPreview: true))
        }
        var openingFrame = item.frame
        if viaHover {
            openingFrame = AX.frame(item.element)
            guard openingFrame.width > 0, openingFrame.height > 0,
                  cocoa(openingFrame).insetBy(dx: -2, dy: -2).contains(NSEvent.mouseLocation),
                  (fileDrag ? NSEvent.pressedMouseButtons & 1 != 0 : NSEvent.pressedMouseButtons == 0) else { return }
        }
        if handoff {
            clearIconHover()
            releaseDock()
        } else {
            if isOpen { close(animated: false) }
            stopWatching()
        }
        presentationGeneration &+= 1
        self.folderID = folderID
        dockPitch = pitch
        model.metrics = metrics(for: apps.count, folderName: folder.name)
        model.labelWidth = DockLabel.width(for: folder.name)
        model.labelUnderneath = true   // opened from its tile: the Dock is showing its name
        model.apps = apps
        model.page = 0
        model.stripOffset = 0
        resetIconMotion()
        iconLimit = FolderPrefs.magnificationScale
        lastPreferenceCheck = CACurrentMediaTime()
        model.dragging = nil
        heldForDrop = dropping
        model.dropTargeted = dropping
        model.transferPresentation = source != nil
        incomingPath = incoming.first?.path
        showLandedUntil = .distantPast
        awaySince = nil
        pointerEngaged = viaHover || dropping
        openedByHover = viaHover

        tileItem = item
        liveTileFrame = openingFrame
        if !handoff {
            let anchor = PopupTileFollower.transferAnchor(destination: openingFrame, source: source,
                                                           orientation: CoreDock.orientation)
            follower.reset(to: anchor)
            lastFrameTime = nil
        }
        liveTileMissingCount = 0
        dockPID = dockProcessIdentifier()
        openedOrientation = CoreDock.orientation
        openedScreens = ScreenConfiguration()
        magnificationEnabled = DockGeometry.dockMagnifies
        refreshBarFrame()
        // Opened without the pointer on the Dock (e.g. from the stub): hold it right away.
        if !passive, CoreDock.autoHideEnabled, !isOverDock(NSEvent.mouseLocation) { holdDock() }

        position()
        panel.level = .popUpMenu
        if handoff { return }
        model.closing = false
        model.isPresented = false
        panel.ignoresMouseEvents = passive
        panel.alphaValue = 1
        panel.orderFrontRegardless()
        let generation = presentationGeneration
        DispatchQueue.main.async {
            guard self.isOpen, self.presentationGeneration == generation else { return }
            withAnimation(FolderPopupMotion.animation) { self.model.isPresented = true }
        }
        if !passive { startWatching() }
    }

    /// Re-reads the open folder (after apps were added/removed or launched/quit).
    func reload() {
        guard let folderID else { return }
        guard let folder = FolderStore.shared.folder(id: folderID) else { close(); return }
        clearIconHover()
        if localDrag != nil || heldForDrop { return }
        resetIconMotion()
        let cached = Dictionary(model.apps.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let running = Self.runningAppPaths()
        let apps = folder.availableAppURLs.map { url -> FolderApp in
            var app = (incomingPath == nil ? nil : cached[url.path]) ?? FolderApp(url: url, name: Self.displayName(of: url),
                                                      icon: AppIconResolver.icon(for: url), isRunning: false)
            app.isRunning = running.contains(url.standardizedFileURL.path)
            app.isPreview = false
            return app
        }
        let newMetrics = metrics(for: apps.count, folderName: folder.name)
        model.metrics = newMetrics
        withAnimation(FolderPopupMotion.reduceMotion ? nil : .spring(response: 0.23, dampingFraction: 0.9)) {
            model.apps = apps
        }
        if model.page >= newMetrics.pages { model.page = newMetrics.pages - 1 }
        model.stripOffset = -CGFloat(model.page) * newMetrics.bodyWidth
        position()
    }

    // MARK: Closing

    /// Closes the popup if it's showing this folder (e.g. one being deleted).
    func close(ifShowing id: String) {
        if folderID == id { close() }
    }

    func close(animated: Bool = true) {
        guard isOpen else {
            resetFollower()
            return
        }
        presentationGeneration &+= 1
        let generation = presentationGeneration
        heldForDrop = false
        discardLocalDrag()
        clearIconHover()
        resetFollower()
        folderID = nil
        incomingPath = nil
        stopWatching()
        if !passive {
            GlassMenuController.shared.closeAll()
            EventInterceptor.shared.setPanelFrame(nil)
        }
        panel.ignoresMouseEvents = true
        model.closing = true
        if !animated {
            model.isPresented = false
            panel.orderOut(nil)
        } else {
            withAnimation(.easeOut(duration: FolderPopupMotion.animationDuration)) {
                model.isPresented = false
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + FolderPopupMotion.animationDuration) { [weak self] in
                guard let self, !self.isOpen, self.presentationGeneration == generation else { return }
                self.panel.orderOut(nil)
            }
        }
        releaseDock()
    }

    private func resetFollower() {
        follower.reset()
        lastFrameTime = nil
    }

    // MARK: Holding the Dock

    private func holdDock() {
        guard CoreDock.autoHideEnabled, !holdingDock else { return }
        holdingDock = DockAX.shared.holdOpen(selecting: tileItem)
    }

    private func releaseDock() {
        guard holdingDock else { return }
        holdingDock = false
        DockAX.shared.releaseHold()
    }

    /// Call before an action that may change the active app (Hide, Quit) but shouldn't close the folder.
    func stayOpenThroughAppSwitch() {
        keepOpenUntil = Date().addingTimeInterval(1.5)
    }

    private var inGracePeriod: Bool { Date() < keepOpenUntil }

    // MARK: Actions

    private func launch(_ app: FolderApp) {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.openApplication(at: app.url, configuration: config) { _, _ in }
        close()
    }

    // MARK: Every frame: follow the tile, track the pointer

    @objc private func tick(_ link: CADisplayLink) {
        guard isOpen else { return }
        frameCount += 1

        let runningDockPID = dockProcessIdentifier()
        if dockPID != runningDockPID {
            dockPID = runningDockPID
            holdingDock = false
            DockAX.shared.reset()
            resetFollower()
        }
        let orientation = CoreDock.orientation
        if orientation != openedOrientation {
            openedOrientation = orientation
            resetFollower()
        }
        if frameCount % 15 == 0 {
            let screens = ScreenConfiguration()
            if screens != openedScreens {
                openedScreens = screens
                resetFollower()
            }
        }
        if link.targetTimestamp - lastPreferenceCheck >= 0.5 {
            lastPreferenceCheck = link.targetTimestamp
            magnificationEnabled = DockGeometry.dockMagnifies
            iconLimit = FolderPrefs.magnificationScale
        }
        let hasLiveFrame = refreshLiveTileFrame()
        guard isOpen else { return }
        if frameCount % 10 == 0 { refreshBarFrame() }
        let mouse = NSEvent.mouseLocation
        if hasLiveFrame { updateTileFollower(at: mouse, link: link) }
        position()
        let dt = link.targetTimestamp - (lastIconTick ?? link.timestamp)
        lastIconTick = link.targetTimestamp
        trackPointer(at: mouse, elapsed: dt)
    }

    @discardableResult
    private func refreshLiveTileFrame() -> Bool {
        if let tile = tileItem {
            let frame = AX.frame(tile.element)
            if frame.width > 0, frame.height > 0 {
                liveTileFrame = frame
                liveTileMissingCount = 0
                return true
            }
        }

        liveTileMissingCount += 1
        if liveTileMissingCount > 45 {
            resetFollower()
            close(animated: false)
            return false
        }
        // A merge has no saved folder yet. Reacquire the destination app
        // if Dock insertion rebuilt its accessibility element mid-drag.
        if folderID == Self.mergeID {
            guard frameCount % 5 == 0, let url = tileItem?.url,
                  let refreshed = DockAX.shared.item(for: url) else { return false }
            tileItem = refreshed
        } else {
            guard frameCount % 30 == 0,
                  let folder = folderID.flatMap(FolderStore.shared.folder(id:)) else { return false }
            tileItem = DockAX.shared.item(for: FolderActions.dockURL(for: folder))
        }
        guard let tileItem else { return false }
        liveTileFrame = tileItem.frame
        guard liveTileFrame.width > 0, liveTileFrame.height > 0 else { return false }
        liveTileMissingCount = 0
        return true
    }

    private func updateTileFollower(at mouse: CGPoint, link: CADisplayLink) {
        guard magnificationEnabled else {
            resetFollower()
            return
        }
        let now = link.targetTimestamp
        let elapsed = lastFrameTime.map { now - $0 } ?? (now - link.timestamp)
        lastFrameTime = now
        let overDock = isOverDock(mouse)
        let selecting = bodyFrame.contains(mouse) && !overDock
        let holdDrop = heldForDrop && PopupTileFollower.holdDrop(
            merging: folderID == Self.mergeID, onDock: overDock || cocoa(liveTileFrame).contains(mouse),
            selecting: selecting)
        let hold = GlassMenuController.shared.isOpen || model.dragging != nil || holdDrop
            || swiping || (selecting && NSEvent.pressedMouseButtons != 0)
        follower.update(live: liveTileFrame, elapsed: elapsed, hold: hold,
                        orientation: openedOrientation, selecting: selecting,
                        reduceMotion: FolderPopupMotion.reduceMotion)
    }

    private func trackPointer(at mouse: CGPoint, elapsed: TimeInterval) {
        let tile = cocoa(liveTileFrame)
        let menus = GlassMenuController.shared.isOpen
        let inMenu = GlassMenuController.shared.contains(mouse)
        let onTile = tile.insetBy(dx: -2, dy: -2).contains(mouse)
        let overDock = isOverDock(mouse)
        // The approach corridor and padded hit area overlap the Dock by a
        // few points. Neither should retain a popup while crossing other tiles.
        let inPopup = !overDock && popupContains(mouse)
        let overPopupBody = !overDock && bodyFrame.contains(mouse)
        let approach = !overDock && approachZone().contains(mouse)
        let dragging = model.dragging != nil || heldForDrop || Date() < showLandedUntil

        // The Dock draws its name labels in its own window, just below the popup. On the Dock over
        // another app, drop below that window so the app's name shows on top of the popup; anywhere
        // else (in the popup, a menu, or on the folder's own tile) stay above it.
        let level: NSWindow.Level = overDock && !onTile && !inMenu
            ? Self.belowDockLabels
            : .popUpMenu
        if panel.level != level { panel.level = level }

        // The Dock shows the folder's name label while the pointer is on its tile, and keeps it
        // up while an auto-hiding Dock is held open.
        let labelShowing = onTile || holdingDock
        if model.labelUnderneath != labelShowing { model.labelUnderneath = labelShowing }

        if localDrag != nil && !systemDragging {
            if NSEvent.pressedMouseButtons & 1 != 0 {
                sampleDrag(at: mouse)
                checkEdgeDwell()
            } else if let ended = missingUpSince {
                if CACurrentMediaTime() - ended > 0.15 { cancelDrag() }
            } else { missingUpSince = CACurrentMediaTime() }
        }
        let interacting = overPopupBody && !menus && !dragging
        updateIconHover(at: mouse, enabled: interacting && !swiping, elapsed: elapsed)

        // An auto-hiding Dock stays up by itself while the pointer is on it (and keeps
        // magnifying normally). Above it, in or on the way to the popup, hold it up.
        if CoreDock.autoHideEnabled {
            if overDock {
                releaseDock()
            } else if inPopup || approach || inMenu || dragging {
                holdDock()
            }
        }

        // Off the Dock and not headed into the popup, with nothing holding the Dock: it's sliding
        // away right now, so close with it instead of lingering above an empty screen edge.
        if pointerEngaged, CoreDock.autoHideEnabled, !holdingDock, !overDock, !inPopup, !approach, !inMenu, !menus,
           !dragging, !inGracePeriod {
            close()
            return
        }

        // Close once the pointer has been somewhere else for a moment.
        if inPopup || onTile { pointerEngaged = true }
        if inPopup || onTile || approach || inMenu || menus || dragging || !pointerEngaged {
            awaySince = nil
        } else if let since = awaySince {
            let grace = openedByHover
                ? (overDock ? FolderPopupMotion.dockPassGrace : FolderPopupMotion.hoverExitGrace)
                : FolderPopupMotion.exitGrace
            if Date().timeIntervalSince(since) > grace, !inGracePeriod { close(); return }
        } else {
            awaySince = Date()
        }

        // Esc (or anything else) took the Dock's focus while we were holding it.
        if holdingDock, frameCount % 6 == 0, !DockAX.shared.isFocused {
            if inGracePeriod { holdingDock = DockAX.shared.holdOpen(selecting: tileItem); return }
            holdingDock = false
            if !overDock { close() }
        }
    }

    private func resetIconMotion() {
        iconMotion.reset()
        lastIconTick = nil
        if !model.iconScales.isEmpty { model.iconScales = [] }
    }

    /// Resolve the target once per display frame, then drive the image and
    /// name tag from the same scale. Window previews use the stable hit area.
    private func updateIconHover(at mouse: CGPoint, enabled: Bool, elapsed: TimeInterval) {
        let m = model.metrics
        let start = model.page * m.perPage
        let count = max(0, min(m.perPage, model.apps.count - start))
        let interactive = enabled && model.isPresented && model.isSettled && bodyFrame.contains(mouse)
        var target = interactive ? m.iconSlot(at: bodyPoint(mouse), count: count) : nil
        if let slot = target, model.apps[start + slot].isPreview { target = nil }
        let scales = iconMotion.update(target: target, count: count, maximumScale: iconLimit,
                                       elapsed: elapsed, reduceMotion: FolderPopupMotion.reduceMotion)
        if model.iconScales != scales {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { model.iconScales = scales }
        }
        guard let slot = target, NSEvent.pressedMouseButtons == 0 else {
            clearIconHover()
            return
        }
        let app = model.apps[start + slot]
        let now = CACurrentMediaTime()
        if hoverCandidate?.path != app.id {
            clearIconHover()
            hoverCandidate = (app.id, now)
        }
        guard let candidate = hoverCandidate, now - candidate.since >= FolderPopupMotion.iconHoverDelay else { return }
        let artwork = m.iconRect(slot, scale: scales[slot])
        if model.hoverLabel == nil {
            let hit = m.iconRect(slot)
            let icon = CGRect(x: bodyFrame.minX + hit.minX, y: bodyFrame.maxY - hit.maxY,
                              width: hit.width, height: hit.height)
            model.hoverLabel = FolderHoverLabel(name: app.name, icon: artwork)
            publishIconHover(app, icon: icon)
        } else if model.hoverLabel?.icon != artwork {
            model.hoverLabel = FolderHoverLabel(name: app.name, icon: artwork)
        }
    }

    private func clearIconHover() {
        guard hoverCandidate != nil || model.hoverLabel != nil || !hoverIdentifier.isEmpty else { return }
        hoverCandidate = nil
        model.hoverLabel = nil
        setHoverIdentifier("")
    }

    private func publishIconHover(_ app: FolderApp, icon: CGRect) {
        let path = app.url.standardizedFileURL.resolvingSymlinksInPath().path
        guard let target = NSWorkspace.shared.runningApplications.first(where: {
            !$0.isTerminated && $0.bundleURL?.standardizedFileURL.resolvingSymlinksInPath().path == path
        }) else { return }
        let values = [icon.minX, icon.minY, icon.width, icon.height,
                      popupFrame.minX, popupFrame.minY, popupFrame.width, popupFrame.height]
        let geometry = values.map { String(Double($0)) }.joined(separator: "|")
        setHoverIdentifier("DockFoldersHover.v1|\(target.processIdentifier)|\(geometry)")
    }

    /// Only an invalidation signal crosses the notification bus. A preview
    /// service must read the current window through Accessibility itself.
    private func setHoverIdentifier(_ identifier: String) {
        guard hoverIdentifier != identifier else { return }
        hoverIdentifier = identifier
        panel.setAccessibilityIdentifier(identifier)
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name("com.mylesdean.DockFolders.hoverChanged.v1"),
            object: nil, userInfo: nil, deliverImmediately: true)
    }

    private func isOverDock(_ point: CGPoint) -> Bool {
        guard barFrame.width > 0 else { return false }
        switch CoreDock.orientation {
        case .bottom: return point.y <= barFrame.maxY && point.x >= barFrame.minX && point.x <= barFrame.maxX
        case .left: return point.x <= barFrame.maxX && point.y >= barFrame.minY && point.y <= barFrame.maxY
        case .right: return point.x >= barFrame.minX && point.y >= barFrame.minY && point.y <= barFrame.maxY
        }
    }

    /// Just under the Dock's window (which holds its icons and name labels).
    private static let belowDockLabels = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)) - 1)

    private func approachZone() -> CGRect {
        let horizontal = FolderPopupMotion.approachHorizontalPadding
        switch CoreDock.orientation {
        case .bottom:
            return CGRect(x: popupFrame.minX - horizontal, y: barFrame.maxY - 2,
                          width: popupFrame.width + horizontal * 2,
                          height: max(0, popupFrame.minY - barFrame.maxY) + 6)
        case .left:
            return CGRect(x: barFrame.maxX - 2, y: popupFrame.minY - horizontal,
                          width: max(0, popupFrame.minX - barFrame.maxX) + 6,
                          height: popupFrame.height + horizontal * 2)
        case .right:
            return CGRect(x: popupFrame.maxX - 4, y: popupFrame.minY - horizontal,
                          width: max(0, barFrame.minX - popupFrame.maxX) + 6,
                          height: popupFrame.height + horizontal * 2)
        }
    }

    private func refreshBarFrame() {
        if let list = DockAX.shared.list { barFrame = cocoa(AX.frame(list)) }
    }

    // MARK: Rearranging (press and drag an icon)

    private struct LocalDrag {
        let app: FolderApp
        let source: String
        let original: [FolderApp]
        let page: Int
        let grab: CGSize
        let folders: [String: String]
    }

    private var localDrag: LocalDrag?
    private lazy var sprite = FolderDragOverlay()
    private var dragMonitor: Any?
    private var lastDragEvent: NSEvent?
    private var missingUpSince: CFTimeInterval?
    private var route = FolderDragRoute.grid
    private var routeSince: CFTimeInterval = 0
    private var targetItem: DockItem?
    private var targetPreview: FolderPanelController?
    private var systemDragging = false
    private var outsidePoint: CGPoint = .zero
    private var edgeDwellSince: Date?
    private var edgeDwellDirection = 0
    private var lastEdgeFlip = Date.distantPast

    private func bodyPoint(_ screen: CGPoint) -> CGPoint {
        CGPoint(x: screen.x - bodyFrame.minX, y: bodyFrame.maxY - screen.y)
    }

    private func slotCenter(_ path: String) -> CGPoint? {
        guard let index = model.apps.firstIndex(where: { $0.id == path }),
              index / model.metrics.perPage == model.page else { return nil }
        let local = model.metrics.iconCenter(index % model.metrics.perPage)
        return CGPoint(x: bodyFrame.minX + local.x, y: bodyFrame.maxY - local.y)
    }

    private func beginDrag(_ app: FolderApp, at screenPoint: CGPoint) {
        guard let folderID, localDrag == nil, !heldForDrop, !app.isPreview,
              let center = slotCenter(app.id) else { return }
        clearIconHover()
        let grab = CGSize(width: screenPoint.x - center.x, height: screenPoint.y - center.y)
        let folders = Dictionary(FolderStore.shared.folders.map {
            (FolderActions.dockURL(for: $0).standardizedFileURL.resolvingSymlinksInPath().path, $0.id)
        }, uniquingKeysWith: { first, _ in first })
        localDrag = LocalDrag(app: app, source: folderID, original: model.apps, page: model.page,
                              grab: grab, folders: folders)
        let slot = model.metrics.iconSlot(at: bodyPoint(screenPoint), count: model.iconScales.count)
        let liftScale = slot.map { model.iconScales[$0] } ?? 1
        model.dragging = app.id
        resetIconMotion()
        route = .grid
        routeSince = CACurrentMediaTime()
        EventInterceptor.shared.watchDragEscape(true)
        sprite.begin(icon: app.icon, size: model.metrics.iconSize, center: center, initialScale: liftScale)
        dragMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseUp, .keyDown]) {
            [weak self] event in
            guard let self, self.localDrag != nil else { return event }
            if event.type == .keyDown {
                if event.keyCode == 53 { self.cancelDrag() }
            } else if event.type == .leftMouseUp {
                self.endDrag()
            } else {
                self.lastDragEvent = event
            }
            return event
        }
        sampleDrag(at: NSEvent.mouseLocation)
    }

    /// One drag image follows the pointer across window edges. Only a changed
    /// grid slot, hint or target invalidates SwiftUI content.
    private func sampleDrag(at point: CGPoint, releasing: Bool = false) {
        guard let drag = localDrag else { return }
        let now = CACurrentMediaTime()
        let center = CGPoint(x: point.x - drag.grab.width, y: point.y - drag.grab.height)
        var found: DockItem?
        var tile: String?
        let onDock = isOverDock(point)
        let nearBar = barFrame.insetBy(dx: -65, dy: -65).contains(point)
        if onDock || (!bodyFrame.contains(point) && nearBar) {
            let ax = CGPoint(x: point.x, y: primaryHeight - point.y)
            if let item = DockAX.shared.item(at: ax), let url = item.url,
               let id = drag.folders[url.standardizedFileURL.path] ?? drag.folders[url.standardizedFileURL.resolvingSymlinksInPath().path],
               item.frame.insetBy(dx: -1, dy: -1).contains(ax) {
                tile = id
                found = item
            }
        }
        let preview = targetPreview.flatMap { panel in panel.folderID.map { (id: $0, frame: panel.popupFrame) } }
        var next = FolderDragRoute.resolve(at: point, source: drag.source, body: bodyFrame, onDock: onDock,
                                           tile: tile, preview: preview, orientation: openedOrientation,
                                           iconSize: model.metrics.iconSize)
        if let preview, !onDock && tile == nil && bridge(to: preview.frame).contains(point) {
            next = .folder(preview.id)
        }
        // A release with no preceding removal hint is never destructive.
        if releasing && next == .remove && route != .remove { next = .returnToSource }
        if releasing && next == .dock && route != .dock { next = .returnToSource }
        if next != route {
            hideTargetPreview()
            targetItem = nil
            route = next
            routeSince = now
            edgeDwellDirection = 0
            edgeDwellSince = nil
        }
        if let found, targetPreview == nil { targetItem = found }
        var hint: String?
        switch route {
        case .grid:
            if !systemDragging { reorder(drag.app, pointer: bodyPoint(point), location: bodyPoint(center)) }
        case .folder(let id):
            if let target = FolderStore.shared.folder(id: id) {
                let addition = FolderCapacity.Addition([drag.app.url], existing: target.apps)
                if let reason = addition.rejectionLabel {
                    hint = reason
                    hideTargetPreview()
                } else if targetPreview == nil, let item = targetItem {
                    hint = target.name
                    if !releasing && now - routeSince >= 0.085 {
                        let preview = FolderPanelController()
                        preview.passive = true
                        preview.dockPitch = dockPitch
                        if preview.showDropTarget(folderID: id, item: item, urls: [drag.app.url],
                                                  alignedTo: transferSource(for: item)) {
                            targetPreview = preview
                            panel.alphaValue = 0.12
                            hint = nil
                        }
                    }
                }
            }
        case .dock:
            hint = "Move to Dock"
            // Keep ordinary Dock insertion native, but don't hand off while
            // simply crossing the space between two folders.
            if !releasing && !systemDragging && now - routeSince >= 0.14 {
                handOffToSystemDrag(drag, center: center)
            }
        case .remove: hint = "Remove from Folder"
        case .returnToSource: break
        }
        if !systemDragging { sprite.move(center: center, hint: hint, matchSlot: targetPreview != nil) }
    }

    private func transferSource(for item: DockItem) -> CGRect? {
        guard openedOrientation == CoreDock.orientation, let screen = panel.screen else { return nil }
        let target = cocoa(item.frame)
        guard screen.frame.contains(CGPoint(x: target.midX, y: target.midY)) else { return nil }
        return follower.frame ?? liveTileFrame
    }

    private func bridge(to popup: CGRect) -> CGRect {
        switch openedOrientation {
        case .bottom: return CGRect(x: popup.minX, y: barFrame.maxY, width: popup.width,
                                    height: max(0, popup.minY - barFrame.maxY))
        case .left: return CGRect(x: barFrame.maxX, y: popup.minY,
                                  width: max(0, popup.minX - barFrame.maxX), height: popup.height)
        case .right: return CGRect(x: popup.maxX, y: popup.minY,
                                   width: max(0, barFrame.minX - popup.maxX), height: popup.height)
        }
    }

    private func hideTargetPreview() {
        guard let preview = targetPreview else { return }
        preview.close(animated: false)
        targetPreview = nil
        panel.alphaValue = 1
    }

    private func reorder(_ app: FolderApp, pointer: CGPoint, location: CGPoint) {
        let m = model.metrics
        let direction = pointer.x < 4 ? -1 : (pointer.x > m.bodyWidth - 4 ? 1 : 0)
        if direction != edgeDwellDirection {
            edgeDwellDirection = direction
            edgeDwellSince = direction == 0 ? nil : Date()
        }
        guard let from = model.apps.firstIndex(where: { $0.id == app.id }), model.isSettled else { return }
        let pageStart = model.page * m.perPage
        let onThisPage = from >= pageStart && from < pageStart + m.perPage
        let slots = min(m.perPage, model.apps.count - pageStart + (onThisPage ? 0 : 1))
        guard slots > 0 else { return }
        func distance(_ slot: Int) -> CGFloat {
            let c = m.iconCenter(slot)
            return hypot(c.x - location.x, c.y - location.y)
        }
        guard let nearest = (0..<slots).min(by: { distance($0) < distance($1) }),
              distance(nearest) < m.pitch * 0.45 || !onThisPage else { return }
        let to = min(pageStart + nearest, model.apps.count - 1)
        guard to != from else { return }
        var apps = model.apps
        apps.insert(apps.remove(at: from), at: to)
        withAnimation(FolderPopupMotion.reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.89)) {
            model.apps = apps
        }
    }

    private func checkEdgeDwell() {
        guard edgeDwellDirection != 0, let since = edgeDwellSince,
              Date().timeIntervalSince(since) > 0.35, Date().timeIntervalSince(lastEdgeFlip) > 0.75 else { return }
        let target = model.page + edgeDwellDirection
        guard target >= 0, target < model.metrics.pages else { return }
        lastEdgeFlip = Date()
        go(toPage: target)
    }

    private func detachDrag() {
        if localDrag != nil { EventInterceptor.shared.watchDragEscape(false) }
        if let dragMonitor { NSEvent.removeMonitor(dragMonitor) }
        dragMonitor = nil
        lastDragEvent = nil
        missingUpSince = nil
        edgeDwellDirection = 0
        edgeDwellSince = nil
        systemDragging = false
        localDrag = nil
        targetItem = nil
        hideTargetPreview()
    }

    private func discardLocalDrag() {
        guard localDrag != nil || model.dragging != nil else { return }
        detachDrag()
        sprite.hide()
        model.dragging = nil
    }

    func cancelDrag() {
        guard let drag = localDrag else { return }
        let native = systemDragging
        detachDrag()
        model.page = drag.page
        model.stripOffset = -CGFloat(drag.page) * model.metrics.bodyWidth
        withAnimation(FolderPopupMotion.reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.9)) {
            model.apps = drag.original
        }
        if !native, let center = slotCenter(drag.app.id) {
            land(drag.app.id, at: center)
        } else { model.dragging = nil; sprite.hide() }
    }

    private func land(_ path: String, at center: CGPoint) {
        model.dragging = path
        let generation = presentationGeneration
        sprite.land(at: center, size: model.metrics.iconSize) { [weak self] in
            guard let self, generation == self.presentationGeneration,
                  self.localDrag == nil, self.model.dragging == path else { return }
            self.model.dragging = nil
        }
    }

    private func endDrag() {
        guard let drag = localDrag, !systemDragging else { return }
        sampleDrag(at: NSEvent.mouseLocation, releasing: true)
        completeDrag(drag)
    }

    private func completeDrag(_ drag: LocalDrag) {
        switch route {
        case .grid:
            detachDrag()
            saveOrder()
            if let center = slotCenter(drag.app.id) { land(drag.app.id, at: center) }
            else { model.dragging = nil; sprite.hide() }
        case .folder(let id):
            guard let target = FolderStore.shared.folder(id: id), let item = targetItem,
                  FolderCapacity.Addition([drag.app.url], existing: target.apps).rejectionLabel == nil else {
                cancelDrag()
                return
            }
            let alreadyOpen = targetPreview != nil
            let anchor = targetPreview?.follower.frame ?? transferSource(for: item)
            detachDrag()
            model.dragging = nil
            guard showDropTarget(folderID: id, item: item, urls: [drag.app.url], alignedTo: anchor) else {
                sprite.hide()
                reload()
                return
            }
            if alreadyOpen { model.isPresented = true }
            heldForDrop = false
            setDropTargeted(false)
            if FolderActions.transfer(drag.app.url, from: drag.source, to: id) {
                showDropLanded(continuingDrag: true)
            } else { sprite.hide(); reload(); close() }
        case .remove:
            detachDrag()
            model.dragging = nil
            sprite.remove {}
            FolderActions.removeApp(drag.app.url, from: drag.source, deleteIfEmpty: true)
        case .dock:
            detachDrag()
            model.dragging = nil
            sprite.remove {}
            FolderActions.moveAppToDock(drag.app.url, from: drag.source, at: NSEvent.mouseLocation)
        case .returnToSource: cancelDrag()
        }
    }

    // MARK: Native Dock insertion

    private func handOffToSystemDrag(_ drag: LocalDrag, center: CGPoint) {
        guard let event = lastDragEvent, event.type == .leftMouseDragged, let view = panel.contentView else { return }
        if let dragMonitor { NSEvent.removeMonitor(dragMonitor) }
        dragMonitor = nil
        systemDragging = true
        outsidePoint = NSEvent.mouseLocation
        sprite.hide()
        let size = model.metrics.iconSize * 1.1
        let local = view.convert(panel.convertPoint(fromScreen: center), from: nil)
        let item = NSDraggingItem(pasteboardWriter: drag.app.url as NSURL)
        item.setDraggingFrame(CGRect(x: local.x - size / 2, y: local.y - size / 2, width: size, height: size),
                              contents: drag.app.icon)
        let session = view.beginDraggingSession(with: [item], event: event, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = false
        session.draggingFormation = .none
    }

    fileprivate var outsideDragOperations: NSDragOperation {
        systemDragging && isOverDock(outsidePoint) && route == .dock ? .link : []
    }

    fileprivate func finishSystemDrag(at point: CGPoint, operation: NSDragOperation) {
        guard let drag = localDrag else { return }
        outsidePoint = point
        sampleDrag(at: point, releasing: true)
        guard NSEvent.pressedMouseButtons & 1 == 0 else { cancelDrag(); return }
        if case .folder = route, operation.isEmpty {
            systemDragging = false
            completeDrag(drag)
        } else if !operation.isEmpty, route == .dock, isOverDock(point) {
            detachDrag()
            model.dragging = nil
            FolderActions.moveAppToDock(drag.app.url, from: drag.source, at: point, native: true)
        } else {
            cancelDrag()
        }
    }

    // MARK: Drops from the Dock

    #if DFTEST
    func previewDrop(of urls: [URL]) {
        guard isOpen, let folderID, let folder = FolderStore.shared.folder(id: folderID) else { return }
        let addition = FolderCapacity.Addition(urls, existing: folder.apps)
        if let item = tileItem { _ = showDropTarget(folderID: folderID, item: item, urls: addition.apps) }
    }
    #endif

    /// An app was just dropped in: stay open a moment so you see it in its spot.
    func showDropLanded(continuingDrag: Bool = false) {
        pointerEngaged = true
        showLandedUntil = Date().addingTimeInterval(0.32)
        guard let path = incomingPath, let app = model.apps.first(where: { $0.id == path && !$0.isPreview }),
              let destination = slotCenter(path) else {
            if continuingDrag { sprite.hide() }
            return
        }
        incomingPath = nil
        if !continuingDrag || !sprite.isVisible {
            sprite.begin(icon: app.icon, size: model.metrics.iconSize, center: NSEvent.mouseLocation)
        }
        land(path, at: destination)
    }

    /// Whether a point (Cocoa screen coordinates) is on the open popup.
    func popupContains(_ point: CGPoint) -> Bool {
        isOpen && popupFrame.insetBy(
            dx: -FolderPopupMotion.popupHitPadding,
            dy: -FolderPopupMotion.popupHitPadding
        ).contains(point)
    }

    func setDropTargeted(_ targeted: Bool) {
        if model.dropTargeted != targeted { model.dropTargeted = targeted }
    }

    /// Saves the folder's new order (the Dock icon's 2×2 preview follows it).
    private func saveOrder() {
        guard let folderID, let folder = FolderStore.shared.folder(id: folderID) else { return }
        let ordered = model.apps.map(\.url.path).filter { folder.apps.contains($0) }
        let missing = folder.apps.filter { !ordered.contains($0) }   // apps not on disk keep their place at the end
        guard ordered + missing != folder.apps,
              let updated = FolderStore.shared.update(folderID, { $0.apps = ordered + missing }) else { return }
        StubManager.scheduleTileRefresh(updated)
    }

    // MARK: Paging (two-finger swipe follows your fingers, then snaps like iOS)

    private func go(toPage page: Int) {
        let m = model.metrics
        let target = min(max(page, 0), m.pages - 1)
        clearIconHover()
        resetIconMotion()
        withAnimation(.spring(response: 0.38, dampingFraction: 0.86)) {
            model.page = target
            model.stripOffset = -CGFloat(target) * m.bodyWidth
        }
    }

    private func handleScroll(_ event: NSEvent) {
        let m = model.metrics
        guard m.pages > 1, !GlassMenuController.shared.isOpen, localDrag == nil, !heldForDrop else { return }
        let width = m.bodyWidth

        // A classic mouse wheel: one notch, one page.
        if event.phase.isEmpty && event.momentumPhase.isEmpty {
            let delta = abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) ? event.scrollingDeltaX : event.scrollingDeltaY
            guard abs(delta) > 0.1, Date().timeIntervalSince(lastWheelStep) > 0.35 else { return }
            lastWheelStep = Date()
            go(toPage: model.page + (delta < 0 ? 1 : -1))
            return
        }
        // We animate the settle ourselves, so trackpad momentum is ignored.
        guard event.momentumPhase.isEmpty else { return }

        if event.phase.contains(.began) {
            swiping = true
            swipeTranslation = 0
            swipeSamples.removeAll()
        }
        guard swiping else { return }

        if event.phase.contains(.began) || event.phase.contains(.changed) {
            let dx = event.scrollingDeltaX
            swipeTranslation += dx
            swipeSamples.append((event.timestamp, dx))
            if swipeSamples.count > 8 { swipeSamples.removeFirst() }

            // Follow the fingers, with rubber-banding past the first and last pages.
            let raw = -CGFloat(model.page) * width + swipeTranslation
            let lowest = -CGFloat(m.pages - 1) * width
            var offset = raw
            if raw > 0 { offset = raw * 0.3 } else if raw < lowest { offset = lowest + (raw - lowest) * 0.3 }
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { model.stripOffset = offset }
        }

        if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
            swiping = false
            let recent = swipeSamples.filter { event.timestamp - $0.time < 0.1 }
            var velocity: CGFloat = 0
            if let first = recent.first, let last = recent.last, last.time > first.time {
                velocity = recent.map(\.dx).reduce(0, +) / CGFloat(last.time - first.time)
            }
            var target = model.page
            if swipeTranslation < -width * 0.2 || velocity < -300 { target += 1 }
            else if swipeTranslation > width * 0.2 || velocity > 300 { target -= 1 }
            go(toPage: target)
        }
    }

    // MARK: Geometry

    private func metrics(for count: Int, folderName: String) -> FolderMetrics {
        let dockIcon = DockGeometry.tileSize ?? (dockPitch.map { $0 - 4 } ?? 52)
        let dockGap = max((dockPitch ?? dockIcon + 4) - dockIcon, 2)
        // Icons at the size chosen in Settings (the Dock's by default), spaced in proportion.
        let icon = FolderPrefs.customIconSize ?? dockIcon
        let pitch = icon + dockGap * icon / dockIcon
        let names = FolderPrefs.showsNames
        let pageSize = FolderPrefs.appsPerPage
        let probe = FolderMetrics(iconSize: icon, dockPitch: pitch, appCount: count,
                                  minBodyWidth: 0, showsNames: names, pageSize: pageSize)
        // Wide enough that the Dock's name label for this folder hides behind the straight part
        // of the popup's bottom edge.
        let minWidth = DockLabel.width(for: folderName) + probe.cornerRadius * 1.4
        return FolderMetrics(iconSize: icon, dockPitch: pitch, appCount: count,
                             minBodyWidth: minWidth, showsNames: names, pageSize: pageSize)
    }

    private var primaryHeight: CGFloat { NSScreen.screens.first?.frame.height ?? 0 }

    private func cocoa(_ r: CGRect) -> CGRect {
        CGRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height)
    }

    /// Puts the popup's pointer exactly where the Dock would put this tile's name label:
    /// just above the tile, riding up and down with magnification.
    private func position() {
        let anchor = follower.frame ?? liveTileFrame
        guard anchor.width > 0, anchor.height > 0 else { return }
        let m = model.metrics
        let bodyW = m.bodyWidth, bodyH = m.bodyHeight
        let arrow = FolderMetrics.arrowHeight
        let tile = cocoa(anchor)
        let screen = NSScreen.screens.first { $0.frame.contains(CGPoint(x: tile.midX, y: tile.midY)) }
            ?? NSScreen.main ?? NSScreen.screens[0]
        let bounds = screen.frame.insetBy(dx: 8, dy: 8)
        let inset = DockLabel.tipInset

        var glass: CGRect
        switch CoreDock.orientation {
        case .bottom:
            if model.arrowEdge != .bottom { model.arrowEdge = .bottom }
            let tipX = tile.midX, tipY = tile.maxY - inset
            let bodyX = min(max(tipX - bodyW / 2, bounds.minX), bounds.maxX - bodyW)
            setArrowPosition(tipX - bodyX)
            glass = CGRect(x: bodyX, y: tipY, width: bodyW, height: bodyH + arrow)
            bodyFrame = CGRect(x: bodyX, y: tipY + arrow, width: bodyW, height: bodyH)
        case .left:
            if model.arrowEdge != .leading { model.arrowEdge = .leading }
            let tipX = tile.maxX - inset, tipY = tile.midY
            let bodyTop = min(max(tipY + bodyH / 2, bounds.minY + bodyH), bounds.maxY)
            setArrowPosition(bodyTop - tipY)
            glass = CGRect(x: tipX, y: bodyTop - bodyH, width: bodyW + arrow, height: bodyH)
            bodyFrame = CGRect(x: tipX + arrow, y: bodyTop - bodyH, width: bodyW, height: bodyH)
        case .right:
            if model.arrowEdge != .trailing { model.arrowEdge = .trailing }
            let tipX = tile.minX + inset, tipY = tile.midY
            let bodyTop = min(max(tipY + bodyH / 2, bounds.minY + bodyH), bounds.maxY)
            setArrowPosition(bodyTop - tipY)
            glass = CGRect(x: tipX - arrow - bodyW, y: bodyTop - bodyH, width: bodyW + arrow, height: bodyH)
            bodyFrame = CGRect(x: tipX - arrow - bodyW, y: bodyTop - bodyH, width: bodyW, height: bodyH)
        }
        popupFrame = glass

        // Snap to whole pixels so following the tile never makes the glass shimmer.
        let scale = screen.backingScaleFactor
        func snap(_ v: CGFloat) -> CGFloat { (v * scale).rounded() / scale }
        glass.origin = CGPoint(x: snap(glass.minX), y: snap(glass.minY))
        bodyFrame.origin = CGPoint(x: snap(bodyFrame.minX), y: snap(bodyFrame.minY))
        popupFrame = glass
        let content = m.contentSize(arrowOnSide: CoreDock.orientation != .bottom)
        let frame = CGRect(x: glass.minX - FolderMetrics.marginH, y: glass.minY - FolderMetrics.marginBottom,
                           width: content.width, height: content.height)
        if frame != panel.frame { panel.setFrame(frame, display: true) }
        guard isOpen, !passive else { return }
        EventInterceptor.shared.setPanelFrame(CGRect(x: glass.minX, y: primaryHeight - glass.maxY,
                                                     width: glass.width, height: glass.height))
    }

    private func setArrowPosition(_ value: CGFloat) {
        if abs(model.arrowPosition - value) > 0.25 { model.arrowPosition = value }
    }

    private func dockProcessIdentifier() -> pid_t? {
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first?.processIdentifier
    }

    // MARK: Watching for reasons to close

    private func startWatching() {
        stopWatching()
        frameCount = 0
        let link = panel.displayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link

        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self, event.window === self.panel else { return event }
            self.handleScroll(event)
            return nil
        }
        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let self, !self.inGracePeriod else { return }
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            if app?.processIdentifier != ProcessInfo.processInfo.processIdentifier { self.close() }
        })
        observers.append(center.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.close()
        })
        // Apps launching and quitting: keep the running dots right.
        runningObserver = NotificationCenter.default.addObserver(forName: RunningApps.didChange, object: nil, queue: .main) { [weak self] _ in
            self?.refreshRunningState()
        }
    }

    private func stopWatching() {
        displayLink?.invalidate()
        displayLink = nil
        if let scrollMonitor { NSEvent.removeMonitor(scrollMonitor) }
        scrollMonitor = nil
        swiping = false
        observers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        observers.removeAll()
        if let runningObserver { NotificationCenter.default.removeObserver(runningObserver) }
        runningObserver = nil
    }

    private func refreshRunningState() {
        guard isOpen else { return }
        let running = Self.runningAppPaths()
        let updated = model.apps.map { app in
            var app = app
            app.isRunning = running.contains(app.url.standardizedFileURL.path)
            return app
        }
        if updated != model.apps {
            if let candidate = hoverCandidate, let index = updated.firstIndex(where: { $0.id == candidate.path }),
               updated[index].isRunning != model.apps[index].isRunning { clearIconHover() }
            model.apps = updated
        }
    }

    // MARK: Data

    /// Bundle paths of running apps.
    static func runningAppPaths() -> Set<String> {
        Set(NSWorkspace.shared.runningApplications.compactMap { app in
            app.isTerminated ? nil : app.bundleURL?.standardizedFileURL.path
        })
    }

    static func apps(in folder: Folder) -> [FolderApp] {
        let running = runningAppPaths()
        return folder.availableAppURLs.map { url in
            FolderApp(url: url, name: displayName(of: url),
                      icon: AppIconResolver.icon(for: url),
                      isRunning: running.contains(url.standardizedFileURL.path))
        }
    }

    static func displayName(of url: URL) -> String {
        let name = FileManager.default.displayName(atPath: url.path)
        return name.hasSuffix(".app") ? String(name.dropLast(4)) : name
    }
}

extension FolderPanelController: NSDraggingSource {
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? outsideDragOperations : []
    }

    func draggingSession(_ session: NSDraggingSession, movedTo screenPoint: NSPoint) {
        outsidePoint = screenPoint
        if systemDragging { sampleDrag(at: screenPoint) }
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        guard systemDragging else { return }
        finishSystemDrag(at: screenPoint, operation: operation)
    }
}
