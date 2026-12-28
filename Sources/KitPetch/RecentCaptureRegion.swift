import AppKit

/// One rectangle shared by still captures and recordings. Coordinates are
/// display-local, so rearranging displays does not move the selected content.
struct RecentCaptureRegion: Codable {
    struct Display: Codable, Equatable {
        let uuid: String
        let size: CGSize
        let scale: CGFloat
        let pixels: CGSize
        let rotation: Double

        @MainActor static func current(_ screen: NSScreen) -> Self? {
            guard let number = screen.deviceDescription[.init("NSScreenNumber")] as? NSNumber else { return nil }
            let id = number.uint32Value
            guard let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue(),
                  let mode = CGDisplayCopyDisplayMode(id), mode.pixelWidth > 0, mode.pixelHeight > 0 else { return nil }
            return Self(uuid: CFUUIDCreateString(nil, uuid) as String, size: screen.frame.size,
                        scale: screen.backingScaleFactor,
                        pixels: CGSize(width: mode.pixelWidth, height: mode.pixelHeight),
                        rotation: CGDisplayRotation(id))
        }
    }

    static let key = "capture.recentRegion.v1"
    let display: Display
    let rect: CGRect

    func selection(on current: Display, for tool: CaptureTool) -> CGRect? {
        guard tool == .area || tool == .video, display == current, !display.uuid.isEmpty,
              display.scale >= 1, display.scale.isFinite,
              [rect.origin.x, rect.origin.y, rect.size.width, rect.size.height].allSatisfy({
                  let pixel = $0 * display.scale
                  return pixel.isFinite && pixel == pixel.rounded()
              }) else { return nil }
        let geometry = RegionGeometry(size: current.size, scale: current.scale, tool: tool)
        return geometry.valid(rect) ? rect : nil
    }

    static func load(from defaults: UserDefaults = .standard) -> Self? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    func save(to defaults: UserDefaults = .standard) {
        guard selection(on: display, for: .area) != nil,
              let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.key)
    }

    @MainActor static func remember(_ rect: CGRect, on screen: NSScreen, defaults: UserDefaults = .standard) {
        guard let display = Display.current(screen) else {
            // The new selection supersedes the old one even if a virtual
            // display cannot provide a stable identity for next time.
            defaults.removeObject(forKey: key)
            return
        }
        Self(display: display, rect: rect).save(to: defaults)
    }
}
