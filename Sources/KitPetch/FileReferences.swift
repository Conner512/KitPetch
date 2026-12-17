import AppKit
import UniformTypeIdentifiers

/// A Finder selection is one ordered group of file URLs. A history entry never
/// owns the files themselves. Parsing and rendering don't open them or resolve
/// bookmarks, aliases, symbolic links or cloud placeholders.
enum FileReferences {
    static let maxCount = 1_024
    static let maxBytes = 2 * 1_024 * 1_024

    private static let videoExtensions: Set<String> = [
        "mov", "mp4", "m4v", "mkv", "avi", "webm", "flv", "f4v", "wmv", "asf",
        "mpeg", "mpg", "mpe", "m1v", "m2v", "3gp", "3g2", "3gpp", "3gpp2",
        "mts", "m2ts", "m2t", "vob", "ogv", "qt", "rm", "rmvb", "dv", "mxf"
    ]

    /// Treat a selection as one item. Never probe a file or volume to
    /// classify it. Finder marks directory references with a trailing slash.
    static func isVideo(_ urls: [URL]) -> Bool {
        !urls.isEmpty && urls.allSatisfy {
            $0.isFileURL && !$0.hasDirectoryPath && videoExtensions.contains($0.pathExtension.lowercased())
        }
    }

    static func parse(_ raw: String) -> URL? {
        guard raw.utf8.count <= maxBytes, raw.lowercased().hasPrefix("file:/"),
              let url = URL(string: raw, encodingInvalidCharacters: false), url.isFileURL,
              url.user == nil, url.password == nil, url.port == nil,
              url.query == nil, url.fragment == nil,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              ["", "localhost"].contains((components.host ?? "").lowercased()),
              !components.percentEncodedPath.lowercased().contains("%2f"),
              let path = components.percentEncodedPath.removingPercentEncoding,
              path.hasPrefix("/"), !path.hasPrefix("//"), !path.utf8.contains(0),
              !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
        else { return nil }
        // Explicit directory hint prevents Foundation from probing the volume.
        return URL(fileURLWithPath: path, isDirectory: path.hasSuffix("/"))
    }

    static func encode(_ urls: [URL]) -> Data? {
        guard (1...maxCount).contains(urls.count) else { return nil }
        var list = [String]()
        var remaining = maxBytes
        for url in urls {
            let value = url.absoluteString
            guard value.utf8.count <= remaining, let file = parse(value) else { return nil }
            let raw = file.absoluteString
            remaining -= raw.utf8.count
            guard remaining >= 0 else { return nil }
            list.append(raw)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        guard let data = try? encoder.encode(list), data.count <= maxBytes else { return nil }
        return data
    }

    static func decode(_ data: Data) -> [URL]? {
        guard data.count <= maxBytes, let list = try? JSONDecoder().decode([String].self, from: data),
              (1...maxCount).contains(list.count) else { return nil }
        var result: [URL] = []
        for raw in list {
            guard let url = parse(raw) else { return nil }
            result.append(url)
        }
        return result
    }

    /// Check the complete group *only* on explicit copy or reveal. Never put a
    /// partial selection on the pasteboard if a volume is offline or a file moved.
    static func available(_ urls: [URL]) -> Bool {
        guard (1...maxCount).contains(urls.count) else { return false }
        return urls.allSatisfy { url in
            guard let checked = parse(url.absoluteString) else { return false }
            var directory: ObjCBool = false
            return FileManager.default.fileExists(atPath: checked.path, isDirectory: &directory)
                && (!checked.hasDirectoryPath || directory.boolValue)
        }
    }

    static func name(_ url: URL) -> String {
        let name = url.lastPathComponent
        return name.isEmpty ? "/" : name
    }

    static func location(_ url: URL) -> String {
        let parent = url.deletingLastPathComponent().path
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if parent == home { return "~" }
        if parent.hasPrefix(home + "/") { return "~" + parent.dropFirst(home.count) }
        return parent
    }

    @MainActor static func icon(for url: URL) -> NSImage {
        // Use the native type icon without fetching remote or private contents.
        let type: UTType
        if url.pathExtension.lowercased() == "app" { type = .applicationBundle }
        else if url.hasDirectoryPath { type = .folder }
        else { type = UTType(filenameExtension: url.pathExtension) ?? .data }
        return NSWorkspace.shared.icon(for: type)
    }
}
