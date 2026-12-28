import Foundation

@main
enum DragRouteSelfCheck {
    static func main() {
        var checks = 0
        let body = CGRect(x: 300, y: 80, width: 166, height: 166)
        let preview = CGRect(x: 375, y: 80, width: 166, height: 166)
        func check(_ expected: FolderDragRoute, _ x: CGFloat, _ y: CGFloat,
                   onDock: Bool = false, tile: String? = nil, target: Bool = false,
                   orientation: CoreDock.Orientation = .bottom) {
            let actual = FolderDragRoute.resolve(at: CGPoint(x: x, y: y), source: "A", body: body,
                onDock: onDock, tile: tile, preview: target ? ("B", preview) : nil,
                orientation: orientation, iconSize: 45)
            precondition(actual == expected, "Unexpected drag route: \(actual), expected \(expected)")
            checks += 1
        }
        check(.grid, 345, 105)
        check(.returnToSource, 345, 259)
        check(.remove, 345, 298)
        check(.remove, 234, 180)
        check(.dock, 665, 40, onDock: true)
        check(.returnToSource, 350, 40, onDock: true, tile: "A")
        check(.folder("B"), 430, 40, onDock: true, tile: "B")
        check(.folder("B"), 430, 130, target: true)
        check(.folder("C"), 430, 40, onDock: true, tile: "C", target: true)
        check(.returnToSource, 140, 180, orientation: .left)
        check(.returnToSource, 530, 180, orientation: .right)
        check(.remove, 550, 180, orientation: .left)
        check(.remove, 230, 180, orientation: .right)
        for x in stride(from: 0, to: 1600, by: 5) {
            check(.returnToSource, CGFloat(x), 66)
        }
        print("Drag destination checks passed: \(checks)")
    }
}
