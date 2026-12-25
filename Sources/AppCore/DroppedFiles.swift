import Foundation

/// Files dropped anywhere on a chat are added to its draft as plain paths, the same text
/// the editor inserts when a file lands on it directly.
public enum DroppedFiles {
    /// Images the composer shows as chips; their paths go in brackets (`[/path/shot.png]`) so each stays one chip
    /// whatever is typed next to it.
    public static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "heic", "tiff", "tif", "bmp", "webp"]

    /// Appends the paths of local files, one per line, after any existing text; image paths in brackets.
    public static func appending(_ urls: [URL], to draft: String) -> String {
        let paths = urls.filter(\.isFileURL).filter { !$0.path.isEmpty }
            .map { imageExtensions.contains($0.pathExtension.lowercased()) ? "[" + $0.path + "]" : $0.path }
        guard !paths.isEmpty else { return draft }
        let joined = paths.joined(separator: "\n")
        guard let last = draft.last else { return joined }
        return draft + (last.isWhitespace ? "" : " ") + joined
    }

    /// Where copies of dropped temporary files are kept, inside the app's own home.
    public static var directory: URL { Locations.root.appendingPathComponent("dropped-files", isDirectory: true) }

    /// App-owned attachment stores read by both providers. This excludes the app data root and provider homes.
    public static var attachmentDirectories: [URL] {
        [directory, Locations.root.appendingPathComponent("mobile-photos", isDirectory: true)]
    }

    /// A screenshot thumbnail hands over a file in a temporary folder (`…/T/TemporaryItems/NSIRD_screencaptureui_…`)
    /// and removes it once the drop ends, so its path would point at nothing by the time the agent reads it.
    /// A drop that SwiftUI resolves itself (a file promise, e.g. a screenshot's floating thumbnail) arrives as a copy in
    /// `~/Library/Caches/com.apple.SwiftUI.Drag-<UUID>/`: outside every agent boundary and cleaned up by the system.
    public static func isTemporary(_ url: URL, temporaryDirectory: URL = FileManager.default.temporaryDirectory,
                                   cachesDirectory: URL? = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first) -> Bool {
        guard url.isFileURL else { return false }
        if let cachesDirectory {
            let caches = cachesDirectory.standardizedFileURL.resolvingSymlinksInPath().pathComponents
            let components = url.standardizedFileURL.resolvingSymlinksInPath().pathComponents
            if components.count > caches.count + 1, Array(components.prefix(caches.count)) == caches,
               components[caches.count].hasPrefix("com.apple.SwiftUI.Drag-") { return true }
        }
        // Foundation spells /var and /tmp with or without /private depending on the call, so compare without it.
        func normalized(_ url: URL) -> String {
            let path = url.standardizedFileURL.resolvingSymlinksInPath().path
            let bare = path.hasPrefix("/private/") ? String(path.dropFirst("/private".count)) : path
            return bare.hasSuffix("/") ? bare : bare + "/"
        }
        let path = normalized(url)
        let roots = [temporaryDirectory, URL(fileURLWithPath: "/var/folders"), URL(fileURLWithPath: "/tmp")].map(normalized)
        return roots.contains { path.hasPrefix($0) && path != $0 }
    }

    /// Pasted plain text above this UTF-8 size becomes an attached file instead of draft text.
    public static let largePasteThresholdBytes = 15 * 1024

    /// Saves image data pasted from the clipboard (a screenshot taken with Control) as a PNG in its own folder under
    /// `directory`, named like a macOS screenshot, and returns the file.
    public static func savePasted(png: Data, in directory: URL, date: Date = Date(), fileManager: FileManager = .default) throws -> URL {
        try savePasted(png, prefix: "Pasted image", extension: "png", in: directory, date: date, fileManager: fileManager)
    }

    /// Saves a large pasted text the same way, as UTF-8.
    public static func savePasted(text: String, in directory: URL, date: Date = Date(), fileManager: FileManager = .default) throws -> URL {
        try savePasted(Data(text.utf8), prefix: "Pasted text", extension: "txt", in: directory, date: date, fileManager: fileManager)
    }

    private static func savePasted(_ data: Data, prefix: String, extension ext: String, in directory: URL, date: Date,
                                   fileManager: FileManager) throws -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let folder = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let file = folder.appendingPathComponent("\(prefix) \(formatter.string(from: date)).\(ext)")
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        try data.write(to: file)
        return file
    }

    /// Copies temporary files into `directory` (each into its own folder, keeping the file name) and returns
    /// the paths to use. Other files, and any file that cannot be copied, keep their original path.
    public static func preserving(_ urls: [URL], in directory: URL, temporaryDirectory: URL = FileManager.default.temporaryDirectory,
                                  cachesDirectory: URL? = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first,
                                  fileManager: FileManager = .default) -> [URL] {
        urls.map { url in
            guard isTemporary(url, temporaryDirectory: temporaryDirectory, cachesDirectory: cachesDirectory) else { return url }
            let folder = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            let copy = folder.appendingPathComponent(url.lastPathComponent)
            do {
                try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
                try fileManager.copyItem(at: url, to: copy)
                return copy
            } catch {
                try? fileManager.removeItem(at: folder)
                return url
            }
        }
    }

    /// Removes UUID-named subdirectories under `root` whose contents are older than `retention` (default 30 days).
    /// Symlinks and non-UUID entries are left untouched.
    @discardableResult
    public static func sweep(root: URL = DroppedFiles.directory, retention: TimeInterval = 30 * 86_400,
                             now: Date = Date(), fileManager: FileManager = .default) -> Int {
        guard let entries = try? fileManager.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var removed = 0
        for entry in entries {
            guard UUID(uuidString: entry.lastPathComponent) != nil,
                  let values = try? entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]),
                  values.isSymbolicLink != true, values.isDirectory == true else { continue }
            var newest = values.contentModificationDate ?? .distantPast
            if let children = try? fileManager.contentsOfDirectory(at: entry, includingPropertiesForKeys: [.contentModificationDateKey]) {
                for child in children {
                    if let modified = (try? child.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                       modified > newest {
                        newest = modified
                    }
                }
            }
            guard now.timeIntervalSince(newest) >= retention else { continue }
            if (try? fileManager.removeItem(at: entry)) != nil { removed += 1 }
        }
        return removed
    }
}
