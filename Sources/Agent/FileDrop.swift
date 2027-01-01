import AppKit

enum FileDrop {
    // Read URLs only on release. Leave application bundles to the folder's
    // existing add-app workflow, and never accept part of a mixed selection.
    static func urls(from board: NSPasteboard) -> [URL]? {
        guard let items = board.pasteboardItems else { return nil }
        return urls(from: items)
    }

    static func urls(from items: [NSPasteboardItem]) -> [URL]? {
        guard !items.isEmpty else { return nil }
        var urls: [URL] = []
        for item in items {
            guard let value = item.string(forType: .fileURL),
                  let url = URL(string: value), url.isFileURL,
                  url.pathExtension.lowercased() != "app" else { return nil }
            urls.append(url)
        }
        return urls
    }
}
