import Foundation

/// Opt-in, local to the controller's preference suite. Only store the inputs
/// for a reproducible style, never image data, file paths or wallpaper IDs.
struct EditorBackgroundMemory {
    let defaults: UserDefaults
    private static let key = "editor.background.v1"

    private struct Preset: Codable {
        let style: ShotBackground.Style
        let padding: CGFloat
        let cornerRadius: CGFloat
        let shadow: CGFloat
        let ratio: CGFloat?
        let alignment: Int

        init(_ background: ShotBackground) {
            switch background.style {
            case .image, .wallpaper: style = .none
            default: style = background.style
            }
            padding = background.padding
            cornerRadius = background.cornerRadius
            shadow = background.shadow
            ratio = background.ratio
            alignment = background.alignment
        }

        var background: ShotBackground? {
            guard (0...180).contains(padding), (0...50).contains(cornerRadius),
                  (0...60).contains(shadow), (0...8).contains(alignment) else { return nil }
            if let ratio, !ShotBackground.ratios.contains(where: { $0.1 == ratio }) { return nil }
            switch style {
            case .image, .wallpaper: return nil
            case .gradient(let i) where !ShotBackground.gradientNames.indices.contains(i): return nil
            case .solid(let rgb) where rgb > 0xFFFFFF: return nil
            default: break
            }
            return ShotBackground(style: style, padding: padding, cornerRadius: cornerRadius,
                                  shadow: shadow, ratio: ratio, alignment: alignment)
        }
    }

    var remembered: ShotBackground? {
        guard let data = defaults.data(forKey: Self.key) else { return nil }
        return (try? JSONDecoder().decode(Preset.self, from: data))?.background
    }

    func save(_ background: ShotBackground?) {
        guard let background else {
            defaults.removeObject(forKey: Self.key)
            return
        }
        let preset = Preset(background)
        guard preset.background != nil, let data = try? JSONEncoder().encode(preset) else { return }
        defaults.set(data, forKey: Self.key)
    }
}
