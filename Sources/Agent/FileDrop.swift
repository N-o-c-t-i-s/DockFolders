import AppKit

enum FileDrop {
    // A single application can also be the source of a Dock folder drag.
    static func application(from items: [NSPasteboardItem]) -> URL? {
        guard items.count == 1, let value = items.first?.string(forType: .fileURL),
              let url = URL(string: value), url.isFileURL, url.pathExtension.lowercased() == "app",
              let bundle = Bundle(url: url), bundle.executableURL != nil,
              bundle.object(forInfoDictionaryKey: "DFFolderID") == nil else { return nil }
        return url.standardizedFileURL.resolvingSymlinksInPath()
    }

    // Ordinary files are opened only on release. Never split a mixed selection.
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
