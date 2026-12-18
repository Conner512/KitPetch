import SwiftUI

/// An illustrative desktop, independent of the user's wallpaper, tray and player.
struct IslandSettingsPreview: View {
    let filesEnabled: Bool
    let musicEnabled: Bool

    @StateObject private var demo = ShelfState()
    @ViewState private var replay = 0
    @Environment(\.accessibilityReduceMotion) private var reduced

    var body: some View {
        GeometryReader { proxy in
            let top = demo.geometry.extraHeight
            let scale = min(1, (proxy.size.height - 12) / (232 + top))
            ZStack(alignment: .top) {
                IslandSky()
                HStack(spacing: 12) {
                    Image(systemName: "apple.logo")
                    Text("访达").fontWeight(.semibold)
                    Spacer()
                    Image(systemName: "wifi")
                    Image(systemName: "magnifyingglass")
                    Image(systemName: "switch.2")
                }
                .font(.system(size: 12, weight: .medium))
                .padding(.horizontal, 18).frame(height: demo.geometry.menuHeight * scale)
                .foregroundStyle(.white)
                .background(.black.opacity(0.14))
                if musicEnabled || filesEnabled {
                    TopShelfView(state: demo, tray: demo.tray, show: { _ in }, command: { _ in }, copy: { _ in }, interactive: false)
                        .frame(width: 444, height: 230 + top, alignment: .top)
                        .shadow(color: .black.opacity((demo.presentation?.elevation ?? 1) * 0.34), radius: 15, y: 7)
                        .scaleEffect(scale, anchor: .top)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .top)
            .allowsHitTesting(false).accessibilityHidden(true)
            .overlay(alignment: .bottomTrailing) {
                if !reduced && (musicEnabled || filesEnabled) {
                    Button { replay &+= 1 } label: {
                        Label("重播动效", systemImage: "arrow.clockwise")
                            .font(.system(size: 12, weight: .medium)).foregroundStyle(.white)
                            .padding(.horizontal, 12).frame(height: 28)
                            .background(.black.opacity(0.28), in: Capsule())
                    }.buttonStyle(.plain).padding(12)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            if let screen = NSScreen.screens.first { demo.geometry = ShelfGeometry(screen) }
        }
        .task(id: replay) {
            if let screen = NSScreen.screens.first { demo.geometry = ShelfGeometry(screen) }
            demo.filesEnabled = filesEnabled
            demo.musicEnabled = musicEnabled
            demo.track = musicEnabled ? IslandSample.track : nil
            demo.page = demo.preferredPage
            guard replay > 0, !reduced else { return }
            let open = demo.target(demo.page)
            // Demonstrate the cover and waveform at the actual menu height.
            let rest = demo.target(.folded)
            let hover = demo.target(.folded, hovering: true)
            var sequence = [rest, hover, open]
            if demo.showsSwitch { sequence += [demo.target(.files), open] }
            for target in sequence {
                guard !Task.isCancelled else { return }
                let motion = ShelfMotion(from: demo.presentation ?? open, to: target, geometry: demo.geometry)
                let start = ProcessInfo.processInfo.systemUptime
                while !Task.isCancelled {
                    let elapsed = ProcessInfo.processInfo.systemUptime - start
                    demo.presentation = motion.sample(elapsed)
                    if elapsed >= motion.duration { break }
                    try? await Task.sleep(for: .milliseconds(16))
                }
                if Task.isCancelled { return }
                if target == rest || target == hover { try? await Task.sleep(for: .milliseconds(360)) }
                if target.expansion == 1 { try? await Task.sleep(for: .milliseconds(600)) }
            }
            demo.presentation = nil
        }
    }
}

struct IslandSky: View {
    var body: some View {
        LinearGradient(colors: [Color(red: 0.21, green: 0.33, blue: 0.65),
                                Color(red: 0.51, green: 0.61, blue: 0.91),
                                Color(red: 0.89, green: 0.75, blue: 0.90)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
        .overlay {
            Canvas { context, size in
                let w = size.width, h = size.height
                for i in 0..<3 {
                    let shift = CGFloat(i) * 0.14
                    var path = Path()
                    path.move(to: CGPoint(x: 0, y: h * (0.42 + shift)))
                    path.addCurve(to: CGPoint(x: w, y: h * (0.16 + shift)),
                                  control1: CGPoint(x: w * 0.46, y: h * (1.60 + shift)),
                                  control2: CGPoint(x: w * 0.60, y: h * (0.38 + shift)))
                    path.addLine(to: CGPoint(x: w, y: h))
                    path.addLine(to: CGPoint(x: 0, y: h))
                    path.closeSubpath()
                    let tones: [Color] = i == 0 ? [.white.opacity(0.38), .indigo.opacity(0.4)]
                        : i == 1 ? [.blue.opacity(0.34), .white.opacity(0.32)] : [.indigo.opacity(0.6), .blue.opacity(0.28)]
                    context.fill(path, with: .linearGradient(Gradient(colors: tones),
                        startPoint: CGPoint(x: 0, y: h), endPoint: CGPoint(x: w, y: 0)))
                }
            }
        }
    }
}

/// Illustration used exclusively for the isolated preview and layout tests.
/// Never substitute sample art for a missing Music response in the real panel.
@MainActor enum IslandSample {
    static let track = AppleMusicTrack(title: "夏日海岸", artist: "示例专辑", isPlaying: true,
                                       duration: 242, position: 89, sampledAt: .distantFuture,
                                       artwork: thumbnail)
    static let thumbnail: Data? = {
        let scene = Canvas { context, _ in
            func color(_ r: Double, _ g: Double, _ b: Double) -> Color {
                Color(red: r / 255, green: g / 255, blue: b / 255)
            }
            let coral = color(255, 117, 85), sand = color(255, 202, 135), sea = color(40, 82, 143)
            let sky = Gradient(colors: [color(115, 79, 155), coral, sand])
            context.fill(Path(CGRect(x: 0, y: 0, width: 192, height: 192)), with:
                .linearGradient(sky, startPoint: .zero, endPoint: CGPoint(x: 16, y: 116)))
            context.fill(Path(ellipseIn: CGRect(x: 85, y: 45, width: 67, height: 67)),
                         with: .color(color(255, 245, 203)))
            context.fill(Path(CGRect(x: 0, y: 106, width: 192, height: 86)), with:
                .linearGradient(.init(colors: [color(252, 151, 133), color(119, 109, 161), sea]),
                                startPoint: .init(x: 0, y: 106), endPoint: .init(x: 0, y: 192)))
            for i in 0..<10 {
                let x = 88 + i * 2 + (i % 3) * 4
                context.fill(Path(CGRect(x: x, y: 107 + i * 5, width: 54 - i * 4, height: 2)),
                             with: .color(sand.opacity(0.86 - Double(i) * 0.067)))
            }
            func headland(_ points: [(Int,Int)], _ fill: Color) {
                var path = Path()
                path.addLines(points.map { CGPoint(x: $0.0, y: $0.1) })
                path.closeSubpath()
                context.fill(path, with: .color(fill))
            }
            headland([(0,60),(46,80),(65,98),(107,122),(0,124)], color(85,72,125))
            headland([(192,94),(168,106),(139,112),(192,111)], color(146,88,118))
            headland([(0,94),(40,111),(69,142),(105,157),(0,163)], color(41,53,98))
            headland([(192,125),(134,157),(102,164),(65,182),(0,180),(0,192),(192,192)], color(23,36,66))
        }.frame(width: 192, height: 192)
        guard let image = ImageRenderer(content: scene).cgImage else { return nil }
        return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    }()
}
