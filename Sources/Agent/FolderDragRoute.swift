import Foundation

/// Screen-space destinations for a drag that started inside a folder.
enum FolderDragRoute: Equatable {
    case grid
    case returnToSource
    case folder(String)
    case dock
    case remove

    static func resolve(at point: CGPoint, source: String, body: CGRect, onDock: Bool,
                        tile: String?, preview: (id: String, frame: CGRect)?,
                        orientation: CoreDock.Orientation, iconSize: CGFloat) -> Self {
        if let tile { return tile == source ? .returnToSource : .folder(tile) }
        if onDock { return .dock }
        if let preview, preview.frame.insetBy(dx: -4, dy: -4).contains(point) {
            return .folder(preview.id)
        }
        if body.contains(point) { return .grid }
        // A trip along the Dock, even across an insertion gap or a neighbouring
        // folder, must never turn into removal. Leave room for page turns too.
        let clearance = max(44, iconSize * 0.85)
        guard !body.insetBy(dx: -clearance, dy: -clearance).contains(point) else { return .returnToSource }
        switch orientation {
        case .bottom: if point.y < body.minY + 8 { return .returnToSource }
        case .left: if point.x < body.minX + 8 { return .returnToSource }
        case .right: if point.x > body.maxX - 8 { return .returnToSource }
        }
        return .remove
    }
}
