import AppKit

/// How folders look and behave, from Settings → General.
enum FolderPrefs {
    private static var defaults: UserDefaults { .standard }

    /// Under each app in a folder: its name (like Launchpad), or the Dock's running indicator.
    static var showsNames: Bool {
        get { defaults.bool(forKey: "showNames") }
        set { defaults.set(newValue, forKey: "showNames") }
    }

    /// Folders open when the pointer rests on them in the Dock, not only when clicked. Off by default.
    static var opensOnHover: Bool {
        get { defaults.bool(forKey: "openOnHover") }
        set { defaults.set(newValue, forKey: "openOnHover"); FolderHover.shared.update() }
    }

    /// The app limit per folder, also used to page through older oversized folders.
    static let pageSizes = FolderCapacity.sizes
    static var appsPerPage: Int {
        get { FolderCapacity.limit }
        set { FolderCapacity.limit = newValue }
    }

    private static let dockIconDisplayModeKey = "dockIconDisplayMode"

    /// How apps are arranged on a folder's closed Dock tile.
    static var dockIconDisplayMode: DockIconDisplayMode {
        get {
            let rawValue = defaults.string(forKey: dockIconDisplayModeKey)
            return rawValue.flatMap(DockIconDisplayMode.init(rawValue:)) ?? .cappedGrid
        }
        set { defaults.set(newValue.rawValue, forKey: dockIconDisplayModeKey) }
    }

    /// The open folder's column count, also used by its closed Dock icon.
    static var folderGridColumns: Int {
        FolderMetrics.grid(forPageSize: appsPerPage).columns
    }

    /// The open folder's row count, also used by its closed Dock icon.
    static var folderGridRows: Int {
        FolderMetrics.grid(forPageSize: appsPerPage).rows
    }

    /// Icon size inside folders, in points. Unset: the same size as the Dock's icons.
    static var customIconSize: CGFloat? {
        get { (defaults.object(forKey: "iconSize") as? NSNumber).map { CGFloat($0.doubleValue) } }
        set {
            if let newValue { defaults.set(Double(newValue), forKey: "iconSize") } else { defaults.removeObject(forKey: "iconSize") }
        }
    }

    static var dockIconSize: CGFloat { DockGeometry.tileSize ?? 52 }
    static var iconSize: CGFloat { customIconSize ?? dockIconSize }
    static let iconSizeRange: ClosedRange<CGFloat> = 32...128

    /// Following the Dock leaves the user's previous manual switch and slider intact.
    static var followsDockMagnification: Bool {
        get { (defaults.object(forKey: "followsDockMagnification") as? NSNumber)?.boolValue ?? true }
        set { defaults.set(newValue, forKey: "followsDockMagnification") }
    }

    static var magnifies: Bool {
        get { (defaults.object(forKey: "magnify") as? NSNumber)?.boolValue ?? true }
        set { defaults.set(newValue, forKey: "magnify") }
    }

    static let magnificationRange: ClosedRange<CGFloat> = 0.05...0.5

    /// Manual growth as a fraction of the resting icon size.
    static var magnification: CGFloat {
        get {
            guard let value = defaults.object(forKey: "magnification") as? NSNumber,
                  value.doubleValue.isFinite else { return 0.2 }
            return min(magnificationRange.upperBound, max(magnificationRange.lowerBound, CGFloat(value.doubleValue)))
        }
        set { defaults.set(Double(newValue), forKey: "magnification") }
    }

    static var magnificationScale: CGFloat {
        if followsDockMagnification { return DockGeometry.folderScale }
        return magnifies ? 1 + magnification : 1
    }
}
