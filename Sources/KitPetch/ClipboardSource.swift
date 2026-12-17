import AppKit

struct ClipboardSourceInfo {
    let label: String
    let screenshotBundleID: String?
    /// Include aliases and conflicting evidence for exclusion checks, even
    /// when we cannot confidently name the application on a history card.
    let excludedIDs: Set<String>
}

/// Classifies metadata already supplied by the pasteboard. It neither
/// requests pasteboard contents nor probes the files named on it.
enum ClipboardSource {
    private enum Tool: String, CaseIterable {
        case cleanShot = "pl.maketheweb.cleanshotx"
        case shottr = "cc.ffitch.shottr"
        case snipaste = "com.snipaste"
        case xnip = "com.zzd.xnip"
        case pixPin = "com.depthpicture.pixpin"
        case snagit = "com.techsmith.snagit"
        case screenshot = "com.apple.screenshot.launcher"

        var label: String {
            switch self {
            case .cleanShot: "CleanShot X"
            case .shottr: "Shottr"
            case .snipaste: "Snipaste"
            case .xnip: "Xnip"
            case .pixPin: "PixPin"
            case .snagit: "Snagit"
            case .screenshot: "截屏"
            }
        }

        var aliases: [String] {
            switch self {
            case .cleanShot:
                [rawValue, rawValue + "-setapp", rawValue + ".helper", rawValue + "-helper",
                 rawValue + ".pinshareextension", rawValue + ".annotateshareextension",
                 rawValue + "-launchatloginhelper", "pl.maketheweb.cleanshot"]
            case .screenshot:
                [rawValue, "com.apple.screencaptureui", "com.apple.screencapture"]
            default: [rawValue]
            }
        }

        static let bundles = Dictionary(uniqueKeysWithValues:
            allCases.flatMap { tool in tool.aliases.map { ($0, tool) } })

        static func marker(_ type: String) -> Tool? {
            // Match complete namespaces, never e.g. "notcleanshot" or a
            // regular file's description containing the name of a tool.
            if let tool = bundles[type] { return tool }
            if type.hasPrefix("com.cleanshot.") { return .cleanShot }
            if type == "com.zzd.xnipdrawing" { return .xnip }
            return allCases.first { type.hasPrefix($0.rawValue + ".") }
        }
    }

    private static let unknown = "来源未知"
    private static let bitmaps: Set<String> = [
        "public.png", "public.tiff", "public.jpeg", "public.heic", "public.heif",
        "org.webmproject.webp", "com.compuserve.gif"
    ]
    static func displayLabel(_ value: String) -> String {
        guard !value.isEmpty else { return unknown }
        if value.lowercased() == "com.apple.finder" { return "访达" }
        return Tool.bundles[value.lowercased()]?.label ?? value
    }

    static func isFinder(origins: [String], types: [NSPasteboard.PasteboardType]) -> Bool {
        origins.contains { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "com.apple.finder" } || types.contains {
            let id = $0.rawValue.lowercased()
            return id == "com.apple.finder" || id.hasPrefix("com.apple.finder.")
        }
    }

    @MainActor
    static func identify(origins: [String], types: [NSPasteboard.PasteboardType],
                         stable: ClipboardForeground?, fileURL: URL?) -> ClipboardSourceInfo {
        let declarations = Set(origins.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        var blocked = declarations
        if let id = stable?.bundleID?.lowercased() {
            blocked.insert(id)
            if let tool = Tool.bundles[id] { blocked.formUnion(tool.aliases) }
        }
        let finder = isFinder(origins: origins, types: types)
        if finder { blocked.insert("com.apple.finder") }
        let hasBitmap = types.contains { bitmaps.contains($0.rawValue.lowercased()) }
        let isImage = fileURL != nil || hasBitmap
        var tools = Set(declarations.compactMap { Tool.bundles[$0] })
        if isImage {
            for type in types {
                if let marker = Tool.marker(type.rawValue.lowercased()) { tools.insert(marker) }
            }
            if let fileURL, let path = screenshotLocation(fileURL) {
                tools.insert(path.tool)
            } else if let fileURL, hasBitmap, declarations.isSubset(of: [""]), !finder,
                      stable?.bundleID?.lowercased() != "com.apple.finder",
                      let id = screenshotFilename(fileURL), let tool = Tool(rawValue: id) {
                // A name alone cannot establish ownership. Apply the user's
                // exclusion anyway when preferring the accompanying bitmap.
                blocked.formUnion(tool.aliases)
                if stable?.bundleID.flatMap({ Tool.bundles[$0.lowercased()] }) == tool { tools.insert(tool) }
            }
        }
        for tool in tools { blocked.formUnion(tool.aliases) }
        func result(_ label: String, _ tool: Tool? = nil) -> ClipboardSourceInfo {
            ClipboardSourceInfo(label: label, screenshotBundleID: tool?.rawValue, excludedIDs: blocked)
        }

        // A declared empty source means "original author unknown". Multiple
        // contradictory declarations must not fall back to the focused app.
        guard declarations.count <= 1, !declarations.contains("") else { return result(unknown) }
        if finder { return result(declarations.isEmpty || declarations.contains("com.apple.finder") ? "访达" : unknown) }
        if let id = declarations.first, Tool.bundles[id] == nil {
            guard tools.isEmpty, id.utf8.count <= 255, id.contains("."),
                  id.utf8.allSatisfy({ (48...57).contains($0) || (97...122).contains($0) || $0 == 46 || $0 == 45 }),
                  let bundle = origins.first,
                  let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle)
            else { return result(unknown) }
            return result(url.deletingPathExtension().lastPathComponent)
        }
        if tools.count == 1, let tool = tools.first { return result(tool.label, isImage ? tool : nil) }
        // With bare pixels, a stable foreground capture tool is a hint
        // only. Never let it authorize a file read or override a conflict.
        if tools.isEmpty, hasBitmap, fileURL == nil, let id = stable?.bundleID,
           let front = Tool.bundles[id.lowercased()] { return result("前台 · " + front.label) }
        guard !isImage, let name = stable?.name, !name.isEmpty else { return result(unknown) }
        return result("前台 · " + name)
    }

    /// A conventional filename is weak evidence. It may favor bitmap bytes
    /// already offered by the same item, but never authorizes opening a file.
    static func screenshotFilename(_ url: URL) -> String? {
        guard url.isFileURL, ClipboardScreenshot.isStill(url) else { return nil }
        let stem = url.deletingPathExtension().lastPathComponent.lowercased()
        guard stem.utf8.count < 96,
              stem.range(of: #"\A(?:cleanshot(?: x)? |shottr |snipaste_|pixpin_|xnip[ _]?|snagit[ _])[0-9]{4}-(?:0[1-9]|1[0-2])-(?:0[1-9]|[12][0-9]|3[01])(?: at |[ _-])(?:[01]?[0-9]|2[0-3])[.-][0-5][0-9][.-][0-5][0-9](?:[ \x{202f}][ap]m)?(?:@[2-4]x)?\z"#,
                         options: .regularExpression) != nil else { return nil }
        if stem.hasPrefix("cleanshot") { return Tool.cleanShot.rawValue }
        return Tool.allCases.first { stem.hasPrefix($0.label.lowercased()) }?.rawValue
    }

    /// The caller must still verify the target, ownership, symlinks and size
    /// against this root while opening the file. No filesystem traversal here.
    static func screenshotDirectory(_ url: URL) -> URL? { screenshotLocation(url)?.root }

    private static func screenshotLocation(_ url: URL) -> (root: URL, tool: Tool)? {
        guard url.absoluteString.utf8.count <= 4096, let file = FileReferences.parse(url.absoluteString),
              ClipboardScreenshot.isStill(file) else { return nil }
        let tool = screenshotFilename(file).flatMap { Tool(rawValue: $0) }
        let fm = FileManager.default
        let media = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/CleanShot/media",
                                                                        isDirectory: true)
        if tool == .cleanShot && file.deletingLastPathComponent().deletingLastPathComponent().path == media.path {
            let folder = file.deletingLastPathComponent().lastPathComponent
            guard folder.range(of: #"\Amedia_[a-zA-Z0-9_-]{4,64}\z"#, options: .regularExpression) != nil else { return nil }
            return (media, .cleanShot)
        }

        // macOS can represent the same user temp directory under /var or
        // /private/var. Compare lexical components without resolving links.
        func normalized(_ path: String) -> String {
            path.hasPrefix("/var/") || path.hasPrefix("/tmp/") ? "/private" + path : path
        }
        let root = fm.temporaryDirectory
        let base = normalized(root.path) + "/"
        let path = normalized(file.path)
        guard path.hasPrefix(base) else { return nil }
        let parts = path.dropFirst(base.count).split(separator: "/")
        if parts.count >= 2 {
            let folder = parts[0].lowercased()
            let app = Tool.bundles[folder] ?? Tool.allCases.first {
                $0 != .screenshot && ($0.label.lowercased() == folder || ($0 == .cleanShot && folder == "cleanshot"))
            }
            if let app {
                guard tool == nil || app == tool else { return nil }
                return (root, app)
            }
        }
        guard let tool else { return nil }
        return (root, tool)
    }
}
