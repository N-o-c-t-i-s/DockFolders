import AppKit

@main enum DockPlacementSelfCheck {
    static func main() {
        let folder = Folder(id: "pair", name: "Pair", apps: [], stubName: "Pair.app")
        func app(_ c: Character) -> URL {
            c == "F" ? folder.stubURL : URL(fileURLWithPath: "/Applications/Fixture-" + String(c) + ".app")
        }
        var checks = 0
        // Reproduce the Dock's single-step moves for every source/target
        // combination. Inserting before the target must preserve its neighbors.
        for count in [5, 9, 24, 42] {
            for source in 0..<count {
                for target in 0..<count where source != target {
                    var live = Array(0..<count)
                    var position = source
                    while true {
                        let anchor = live.firstIndex(of: target)!
                        let delta = DockPrefs.steps(from: position, before: anchor)
                        if delta == 0 { break }
                        let next = position + max(-6, min(6, delta))
                        live.insert(live.remove(at: position), at: next)
                        position = next
                    }
                    precondition(live[position + 1] == target)
                    live.remove(at: position + 1)
                    let expected = (0..<count).filter { $0 != source }.map { $0 == target ? source : $0 }
                    precondition(live == expected)
                    checks += 1
                }
            }
        }
        let pins = Set("AFCE".map { app($0).path })
        func anchor(_ layout: String, _ point: CGFloat, _ native: Bool, _ expected: Character?) {
            let live = layout.enumerated().map { (app($0.element), CGFloat(10 + 20 * $0.offset)) }
            let value = DockPrefs.dropAnchor(for: app("D"), position: point, native: native, live: live, pinned: pins)
            precondition(value == expected.map(app), "Wrong insertion anchor for \(layout)")
            checks += 1
        }
        anchor("AFCDER", 0, true, "E")
        anchor("AFCE", 39, true, "C")
        anchor("AFCERD", 20, true, "F")
        anchor("AFCE", 2, false, "A")
        anchor("AFCER", 80, false, nil)
        anchor("DAFCE", 70, true, "A")
        print("Dock placement checks passed: \(checks)")
    }
}
