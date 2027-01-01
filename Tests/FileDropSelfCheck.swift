import AppKit

@main struct FileDropSelfCheck {
    static func main() {
        func check(_ values: [String], _ expected: [String]?) {
            let items = values.map { value in
                let item = NSPasteboardItem()
                item.setString(value, forType: .fileURL)
                return item
            }
            precondition(FileDrop.urls(from: items)?.map(\.path) == expected)
        }
        check([], nil)
        check(["file:///tmp/a%20b.txt"], ["/tmp/a b.txt"])
        check(["file:///tmp/dir/", "file:///tmp/main.swift"], ["/tmp/dir", "/tmp/main.swift"])
        check(["https://example.org"], nil)
        check(["file:///tmp/test", "file:///tmp/X.APP/"], nil)
        let item = NSPasteboardItem()
        let app = URL(fileURLWithPath: "/System/Applications/Calculator.app")
        item.setString(app.absoluteString, forType: .fileURL)
        precondition(FileDrop.application(from: [item])?.path == app.path)
        precondition(FileDrop.urls(from: [item]) == nil)
        let file = NSPasteboardItem()
        file.setString("file:///tmp/document.txt", forType: .fileURL)
        precondition(FileDrop.application(from: [item, file]) == nil)
        precondition(FileDrop.application(from: [file]) == nil)
        print("File drop checks passed")
    }
}
