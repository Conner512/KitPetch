import AppKit

/// The settings list reflects installed copies only. Privacy rules stay in
/// Preferences.excluded even if an application has been uninstalled.
@MainActor
struct ExcludedApp: Identifiable {
    let id: String
    let name: String
    let icon: NSImage

    static func list(_ ids: Set<String>, preferredURLs: [String: URL] = [:]) -> [Self] {
        scan(ids, preferredURLs: preferredURLs).apps
    }

    struct Scan {
        let apps: [ExcludedApp]
        let incomplete: Bool
    }

    static func scan(_ ids: Set<String>, preferredURLs: [String: URL] = [:]) -> Scan {
        let roots = [
            URL(fileURLWithPath: "/System/Applications", isDirectory: true),
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)
        ]
        var unresolved = Set<String>()
        let apps = list(ids, preferredURLs: preferredURLs, roots: roots) { id in
            let registered = NSWorkspace.shared.urlsForApplications(withBundleIdentifier: id)
            let locations = registered + [preferredURLs[id.lowercased()]].compactMap { $0 }
            // Distinguish an existing, unreadable registered application from
            // an uninstalled rule. Never guess a name from the identifier.
            if locations.contains(where: { allowedPath($0) && FileManager.default.fileExists(atPath: $0.path) }) {
                unresolved.insert(id)
            }
            return registered
        }
        unresolved.subtract(apps.map(\.id))
        return Scan(apps: apps, incomplete: !unresolved.isEmpty)
    }

    // Launch Services can return stale locations or take time to index a new
    // installation. These filenames are search hints, never display labels.
    private static let presetFiles = [
        "com.apple.passwords": ["Passwords.app"],
        "com.1password.1password": ["1Password.app", "1Password 8.app"],
        "com.agilebits.onepassword7": ["1Password 7.app", "1Password.app"],
        "com.bitwarden.desktop": ["Bitwarden.app"],
        "org.keepassxc.keepassxc": ["KeePassXC.app"]
    ]

    static func list(_ ids: Set<String>, preferredURLs: [String: URL] = [:],
                     roots: [URL], lookup: (String) -> [URL]) -> [Self] {
        ids.compactMap { id -> Self? in
            let key = id.lowercased()
            if let preferred = preferredURLs[key], let app = Self(id: id, at: preferred) { return app }
            for url in lookup(id) {
                if let app = Self(id: id, at: url) { return app }
            }
            for filename in Self.presetFiles[key] ?? [] {
                for root in roots {
                    if let app = Self(id: id, at: root.appendingPathComponent(filename, isDirectory: true)) {
                        return app
                    }
                }
            }
            return nil
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private static func allowedPath(_ url: URL) -> Bool {
        guard url.isFileURL, ["", "localhost"].contains(url.host?.lowercased() ?? ""),
              url.pathExtension.lowercased() == "app" else { return false }
        return !url.pathComponents.contains {
            [".trash", ".trashes", ".temporaryitems", "apptranslocation"].contains($0.lowercased())
        }
    }

    private init?(id: String, at candidate: URL) {
        guard !id.isEmpty, Self.allowedPath(candidate) else { return nil }
        let url = candidate.standardizedFileURL.resolvingSymlinksInPath()
        guard Self.allowedPath(url),
              let attributes = try? url.resourceValues(forKeys: [.isDirectoryKey, .volumeIsLocalKey, .volumeIsReadOnlyKey]),
              attributes.isDirectory == true, attributes.volumeIsLocal != false,
              !(url.path.hasPrefix("/Volumes/") && attributes.volumeIsReadOnly == true) else { return nil }

        // Read the on-disk identifier on each refresh. Bundle can cache an old
        // Info.plist even when another app has replaced it at the same path.
        let contents = url.appendingPathComponent("Contents", isDirectory: true)
        guard let bytes = try? Data(contentsOf: contents.appendingPathComponent("Info.plist")),
              let plist = try? PropertyListSerialization.propertyList(from: bytes, format: nil),
              let info = plist as? [String: Any],
              let actual = info["CFBundleIdentifier"] as? String,
              actual.caseInsensitiveCompare(id) == .orderedSame,
              let executable = info["CFBundleExecutable"] as? String,
              !executable.isEmpty, executable == (executable as NSString).lastPathComponent else { return nil }
        // Some system applications, including Passwords, have XPC! as their
        // package type. Check for their actual executable rather than APPL.
        let binary = contents.appendingPathComponent("MacOS").appendingPathComponent(executable)
        guard (try? binary.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
              FileManager.default.isExecutableFile(atPath: binary.path),
              let label = Self.displayName(at: url, info: info, id: id),
              let image = Self.appIcon(at: url, info: info) else { return nil }
        self.id = id
        name = label
        icon = image
    }

    static func appIcon(at url: URL, info: [String: Any]) -> NSImage? {
        if let file = info["CFBundleIconFile"] as? String,
           !file.isEmpty, file == (file as NSString).lastPathComponent {
            let filename = (file as NSString).pathExtension.isEmpty ? file + ".icns" : file
            let resource = url.appendingPathComponent("Contents/Resources").appendingPathComponent(filename)
            if let image = NSImage(contentsOf: resource), image.isValid { return image }
        }
        // Icon Services also resolves icons in asset catalogs.
        let image = NSWorkspace.shared.icon(forFile: url.path)
        return image.isValid ? image : nil
    }

    private static func displayName(at url: URL, info: [String: Any], id: String) -> String? {
        let localized = Bundle(url: url)?.localizedInfoDictionary
        let candidates: [String?] = [
            localized?["CFBundleDisplayName"] as? String,
            localized?["CFBundleName"] as? String,
            info["CFBundleDisplayName"] as? String,
            FileManager.default.displayName(atPath: url.path),
            info["CFBundleName"] as? String
        ]
        for case let value? in candidates {
            var label = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if label.lowercased().hasSuffix(".app") { label.removeLast(4) }
            if !label.isEmpty && label.caseInsensitiveCompare(id) != .orderedSame { return label }
        }
        return nil
    }
}
