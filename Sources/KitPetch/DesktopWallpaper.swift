import AppKit

/// A request is scoped to one screen, at the time of the capture or editor
/// refresh. A frame from a different Space or display is never reused.
enum DesktopWallpaper {
    @MainActor static func current(on screen: NSScreen) async -> ShotBackground? {
        let id = (screen.deviceDescription[.init("NSScreenNumber")] as? NSNumber)?.uint32Value
        return await resolve(snapshot: {
            guard let id else { return nil }
            return await WallpaperWindow.snapshot(displayID: id, wideGamut: screen.canRepresent(.p3))
        }, file: {
            NSWorkspace.shared.desktopImageURL(for: screen)
        })
    }

    @MainActor static func resolve(snapshot: () async -> CGImage?, file: () -> URL?,
                                   isDefault: @escaping @Sendable () -> Bool = { usesSystemDefault() }) async -> ShotBackground? {
        let frame = await snapshot()
        guard !Task.isCancelled else { return nil }
        if let frame { return .wallpaper(frame) }
        let url = file()
        let pixels = await Task.detached(priority: .userInitiated) {
            fileImage(url, isDefault: isDefault)
        }.value
        guard !Task.isCancelled, let pixels else { return nil }
        return .wallpaper(pixels)
    }

    // Resolve only system-owned aliases, never a link supplied by the user.
    // Some macOS releases expose a HEIF alias or a movie for the default
    // aerial. Its corresponding still image is shipped alongside it.
    private static let background = "/System/Library/CoreServices/DefaultBackground.jpg"
    private static let desktop = "/System/Library/CoreServices/DefaultDesktop.heic"

    private static func systemFile(_ path: String) -> URL? {
        let target = URL(fileURLWithPath: path, isDirectory: false).resolvingSymlinksInPath()
        guard target.path.hasPrefix("/System/Library/") else { return nil }
        return target
    }

    static func fileImage(_ url: URL?, isDefault: () -> Bool) -> CGImage? {
        let poster = systemFile(background)
        let still = systemFile(desktop)
        func defaultImage() -> CGImage? {
            for candidate in [poster, still].compactMap({ $0 }) {
                if let image = ShotBackground.cachedImage(candidate)?.imagePixels,
                   WallpaperWindow.hasVisibleContent(image) { return image }
            }
            return nil
        }
        guard let url, let source = EditorPhoto.localURL(url) else {
            // Wallpaper extensions may supply a directory or an opaque URL.
            // Neither is a file we can open. Never follow a network reference.
            return isDefault() ? defaultImage() : nil
        }
        let path = source.path
        if path == desktop || path == background || path == poster?.path || path == still?.path {
            return defaultImage()
        }
        if path.hasPrefix("/System/Library/"), let target = systemFile(path) {
            if target == poster || target == still { return defaultImage() }
            if let image = ShotBackground.cachedImage(target)?.imagePixels { return image }
        } else if let image = ShotBackground.cachedImage(source)?.imagePixels {
            return image
        }
        // Never guess from an arbitrary cached image or the newest download.
        return isDefault() ? defaultImage() : nil
    }

    /// NSWorkspace can return nil for a wallpaper provided by an extension.
    /// Only infer the OS default when the configuration applies globally.
    static func usesSystemDefault() -> Bool {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/com.apple.wallpaper/Store/Index.plist", isDirectory: false)
        guard let local = EditorPhoto.localURL(url),
              let data = try? EditorPhoto.localData(from: local, limit: 2 * 1_024 * 1_024) else { return false }
        return defaultForAllScreens(in: data)
    }

    static func defaultForAllScreens(in data: Data) -> Bool {
        typealias Dictionary = [String: Any]
        guard let root = try? PropertyListSerialization.propertyList(from: data, format: nil) as? Dictionary,
              let displays = root["Displays"] as? Dictionary, displays.isEmpty,
              let spaces = root["Spaces"] as? Dictionary, spaces.isEmpty,
              let global = root["AllSpacesAndDisplays"] as? Dictionary,
              let type = global["Type"] as? String else { return false }
        let key: String
        switch type {
        case "linked": key = "Linked"
        case "individual": key = "Desktop"
        default: return false
        }
        guard let desktop = global[key] as? Dictionary, let content = desktop["Content"] as? Dictionary,
              let choices = content["Choices"] as? [Dictionary], choices.count == 1,
              let choice = choices.first, choice["Provider"] as? String == "default",
              let files = choice["Files"] as? [Any], files.isEmpty else { return false }
        return true
    }
}
