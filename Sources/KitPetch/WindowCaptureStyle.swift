import AppKit

/// This recipe is the only part persisted in preferences. The screenshot
/// and the decoded background stay local to the preview/editing session.
struct WindowCaptureStyle: Codable, Equatable {
    enum Mode: String, CaseIterable, Codable {
        case wallpaper, gradient, custom, transparent

        var title: String {
            switch self {
            case .wallpaper: "桌面壁纸"
            case .gradient: "渐变"
            case .custom: "自选图片"
            case .transparent: "透明"
            }
        }
    }

    static let transparent = WindowCaptureStyle(mode: .transparent)
    static let paddingRange = 0...180
    static let shadowRange = 0...60
    var mode: Mode = .wallpaper
    var padding = 56
    var shadow = 22
    var gradient = 0
    var imagePath: String?

    // Evaluate the modifiers from the mouse-up event, never the keyboard
    // shortcut that opened the picker. Other capture modes bypass styling.
    func background(for mode: CaptureMode, modifiers: NSEvent.ModifierFlags,
                    desktop: () -> ShotBackground,
                    load: (URL) -> ShotBackground? = ShotBackground.load) -> ShotBackground? {
        guard mode == .window, !modifiers.contains(.shift) else { return nil }
        var background: ShotBackground
        switch self.mode {
        case .wallpaper: background = desktop()
        case .gradient: background = ShotBackground(style: .gradient(gradient))
        case .custom:
            // If the selected image disappeared, never reveal a different
            // personal image (for example the desktop wallpaper) in its place.
            background = imagePath.flatMap { load(URL(fileURLWithPath: $0, isDirectory: false)) }
                ?? ShotBackground(style: .gradient(0))
        case .transparent: return nil
        }
        background.padding = CGFloat(padding)
        background.shadow = CGFloat(shadow)
        // Keep the actual window's alpha, including its own corner geometry.
        background.cornerRadius = 0
        return background
    }
}

extension WindowCaptureStyle {
    // Each field can migrate independently, including future style names.
    init(from decoder: Decoder) throws {
        self.init()
        mode = .transparent
        guard let values = try? decoder.container(keyedBy: CodingKeys.self) else { return }
        if let saved = try? values.decode(Mode.self, forKey: .mode) { mode = saved }
        if let n = try? values.decode(Int.self, forKey: .padding), Self.paddingRange.contains(n) { padding = n }
        if let n = try? values.decode(Int.self, forKey: .shadow), Self.shadowRange.contains(n) { shadow = n }
        if let n = try? values.decode(Int.self, forKey: .gradient), ShotBackground.gradientNames.indices.contains(n) {
            gradient = n
        }
        if mode == .custom, let path = try? values.decode(String.self, forKey: .imagePath),
           path.hasPrefix("/"), !path.utf8.contains(0) {
            imagePath = path
        }
    }
}

struct WindowComposition {
    let original: NSImage
    let background: ShotBackground

    /// Top-left pixel bounds of the actual window inside the styled composite,
    /// allowing comparison indexing to ignore decorative wallpaper/shadow borders.
    var contentRect: CGRect? {
        guard background.style != .none,
              original.size.width.isFinite, original.size.height.isFinite,
              original.size.width > 0, original.size.height > 0,
              let pixels = StillFormat.pixels(of: original) else { return nil }
        let size = CGSize(width: pixels.width, height: pixels.height)
        let sx = size.width / original.size.width
        let plan = background.layout(content: size, scale: max(1, sx))
        guard plan.isValid else { return nil }
        let rect = CGRect(x: plan.content.minX, y: plan.size.height - plan.content.maxY,
                          width: plan.content.width, height: plan.content.height)
        guard rect.width < plan.size.width || rect.height < plan.size.height else { return nil }
        return rect
    }
}
