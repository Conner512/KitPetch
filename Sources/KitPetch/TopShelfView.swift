import SwiftUI

/// The top corners flare into the bezel. On a flat display the compact
/// capsule's upper arcs straighten as the panel opens.
private struct IslandOutline: Shape {
    let pose: ShelfPose
    let notched: Bool

    func path(in rect: CGRect) -> Path {
        let top = rect.minY, bottom = rect.maxY
        let flare = pose.shoulder
        let left = rect.minX + flare, right = rect.maxX - flare
        let r = min(pose.radius, (right - left) / 2, rect.height / 2)
        let arc = notched ? 0 : r * (1 - pose.expansion)
        let edge = top + flare + arc
        let k = 0.55 + 0.16 * pose.expansion
        var path = Path()
        path.move(to: CGPoint(x: left - flare + arc, y: top))
        path.addLine(to: CGPoint(x: right + flare - arc, y: top))
        path.addCurve(to: CGPoint(x: right, y: edge),
                      control1: CGPoint(x: right + (flare - arc) * 0.4, y: top),
                      control2: CGPoint(x: right, y: top + (edge - top) * 0.35))
        path.addLine(to: CGPoint(x: right, y: bottom - r))
        path.addCurve(to: CGPoint(x: right - r, y: bottom),
                      control1: CGPoint(x: right, y: bottom - r + r * k),
                      control2: CGPoint(x: right - r + r * k, y: bottom))
        path.addLine(to: CGPoint(x: left + r, y: bottom))
        path.addCurve(to: CGPoint(x: left, y: bottom - r),
                      control1: CGPoint(x: left + r - r * k, y: bottom),
                      control2: CGPoint(x: left, y: bottom - r + r * k))
        path.addLine(to: CGPoint(x: left, y: edge))
        path.addCurve(to: CGPoint(x: left - flare + arc, y: top),
                      control1: CGPoint(x: left, y: top + (edge - top) * 0.35),
                      control2: CGPoint(x: left - (flare - arc) * 0.4, y: top))
        path.closeSubpath()
        return path
    }
}

@MainActor struct TopShelfView: View {
    @ObservedObject var state: ShelfState
    @ObservedObject var tray: TrayStore
    let show: (ShelfPage) -> Void
    let command: (AppleMusicCommand) -> Void
    let copy: (String) -> Void
    var chooseOutput: () -> Void = {}
    var interactive = true
    var previewTime: TimeInterval?
    @Environment(\.accessibilityReduceMotion) private var reduced

    var body: some View {
        let pose = state.presentation ?? state.target(state.page)
        let shape = IslandOutline(pose: pose, notched: state.geometry.hasNotch)
        ZStack(alignment: .top) {
            shape.fill(.black)
            if pose.compactOpacity > 0 {
                compact
                    .frame(width: pose.size.width, height: pose.size.height)
                    .blur(radius: 4 * (1 - pose.compactOpacity))
                    .opacity(pose.compactOpacity)
                    .allowsHitTesting(state.page == .folded)
                    .accessibilityHidden(state.page != .folded)
            }
            if pose.reveal > 0 {
                if pose.music > 0 && state.musicEnabled {
                    page(.music, in: pose, opacity: pose.music) { player }
                }
                if pose.music < 1 && state.filesEnabled {
                    page(.files, in: pose, opacity: 1 - pose.music) { files }
                }
                if state.showsSwitch {
                    let width = state.target(.music).size.width
                    IslandPageSwitch(selected: pose.music >= 0.5 ? .music : .files,
                                     count: tray.files.count, show: show)
                        .padding(.top, 4)
                        .padding(.trailing, 38)
                        .frame(width: width, alignment: .trailing)
                        .scaleEffect(pose.size.width / width, anchor: .top)
                        .frame(width: pose.size.width)
                        .blur(radius: 5 * (1 - pose.reveal))
                        .opacity(pose.reveal)
                        .allowsHitTesting(state.page != .folded && !state.dropping && pose.reveal > 0.9 &&
                                          (state.page == .music ? pose.music > 0.9 : pose.music < 0.1))
                        .accessibilityHidden(state.page == .folded)
                }
            }
        }
        .frame(width: pose.size.width, height: pose.size.height)
        .clipShape(shape)
        .contentShape(shape)
        .allowsHitTesting(interactive)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .foregroundStyle(Color.white)
        .environment(\.colorScheme, .dark)
        .environment(\.controlActiveState, .key)
    }

    /// Both pages lay out at full width. A height change exposes the content
    /// below the header without shifting the switch or resizing text.
    private func page<Content: View>(_ page: ShelfPage, in pose: ShelfPose, opacity: CGFloat,
                                     @ViewBuilder content: () -> Content) -> some View {
        let natural = state.target(page).size
        // Fade the outgoing page faster than the incoming page is revealed.
        // The switch itself stays sharp, with no overlapping text beneath.
        let visible = pose.reveal * opacity * opacity
        return content()
            .padding(.horizontal, ShelfGeometry.expandedShoulder)
            .frame(width: natural.width, height: natural.height)
            .scaleEffect(pose.size.width / natural.width, anchor: .top)
            .frame(width: pose.size.width, height: pose.size.height, alignment: .top)
            .offset(x: (page == .files ? 1 : -1) * (1 - opacity) * 42)
            .blur(radius: 5 * (1 - visible))
            .opacity(visible)
            .allowsHitTesting(state.page == page && visible > 0.8)
            .accessibilityHidden(state.page != page)
    }

    private var compact: some View {
        let count = state.filesEnabled ? tray.files.count : 0
        let track = state.musicEnabled ? state.track : nil
        let files = count > 0 && (track == nil || state.preferredPage == .files)
        let side = min(20, state.geometry.menuHeight - 8)
        return Button { show(state.preferredPage) } label: {
            HStack(spacing: 0) {
                if files {
                    Image(systemName: "tray.full.fill").frame(width: side)
                    Spacer(minLength: 0)
                    Text(verbatim: String(count)).monospacedDigit()
                        .frame(width: 25).minimumScaleFactor(0.65).lineLimit(1)
                } else if let track {
                    cover(size: side)
                    Spacer(minLength: 0)
                    bars(playing: track.isPlaying, compact: true).frame(width: side)
                } else { Color.clear }
            }
            .font(.system(size: 12, weight: .semibold))
            .padding(.horizontal, state.geometry.hasNotch ? 15 : 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(state.preferredPage == .music ? "展开播放控制" : "展开文件托盘")
        .accessibilityValue(files ? "共 \(count) 项" : track?.title ?? "")
    }

    private func bars(playing: Bool, compact: Bool = false) -> some View {
        LevelBars(previewTime: previewTime, playing: playing)
            .foregroundStyle(state.waveTint)
            .scaleEffect(compact ? 0.78 : 1)
            .frame(width: compact ? 18 : 23, height: 16)
    }

    private func cover(size: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
        return ZStack {
            Color(white: 0.105)
            if let image = state.cover {
                Image(nsImage: image).resizable().interpolation(.high).scaledToFill()
            } else if let icon = state.playerIcon {
                Image(nsImage: icon).resizable().interpolation(.high).scaledToFit()
            } else {
                Image(systemName: "music.note")
                    .font(.system(size: size * 0.47, weight: .semibold))
                    .foregroundStyle(.white.opacity(state.track == nil ? 0.40 : 0.85))
            }
        }
        .frame(width: size, height: size)
        .clipShape(shape)
        .overlay(shape.strokeBorder(.white.opacity(0.09), lineWidth: 0.5))
        .accessibilityHidden(true)
    }

    private var files: some View {
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                Image(systemName: state.dropping ? "tray.and.arrow.down.fill" : "tray.fill")
                    .foregroundStyle(state.dropping ? Color.cyan : .white)
                Text("文件托盘").font(.system(size: 15, weight: .semibold))
                if !tray.files.isEmpty {
                    Text("\(tray.files.count)").monospacedDigit().foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.leading, 20).padding(.top, state.geometry.hasNotch ? 38 : 10)
            .frame(height: 62).padding(.top, state.geometry.extraHeight)
            TrayView(store: tray, onCopyNames: copy, dropping: state.dropping, interactive: interactive)
                .padding(.horizontal, 5).padding(.bottom, 6)
                .overlay {
                    if state.dropping && !tray.files.isEmpty {
                        RoundedRectangle(cornerRadius: 21, style: .continuous)
                            .fill(.cyan.opacity(0.09)).strokeBorder(.cyan.opacity(0.6), lineWidth: 1)
                            .padding(.horizontal, 14).padding(.top, 1).padding(.bottom, 13)
                            .allowsHitTesting(false)
                    }
                }
        }
    }

    private var player: some View {
        let track = state.track
        let playing = track?.isPlaying == true
        let camera = state.geometry.hasNotch
        return VStack(spacing: 0) {
            HStack(spacing: 14) {
                Button { show(.music) } label: {
                    HStack(spacing: 16) {
                        cover(size: 56)
                            .scaleEffect(playing || track == nil ? 1 : 0.90)
                            .opacity(playing || track == nil ? 1 : 0.78)
                            .animation(reduced ? nil : .easeOut(duration: 0.18), value: playing)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: track?.title ?? "未在播放")
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(.white.opacity(track == nil ? 0.68 : 1))
                            Text(verbatim: subtitle)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(.white.opacity(0.50))
                        }
                        .lineLimit(1).truncationMode(.tail)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: camera ? .bottomLeading : .leading)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .help(state.source == .system ? "同步系统当前播放" : "同步 Apple Music 当前曲目和封面")
                    .accessibilityHint("点按以同步当前曲目和封面")
                bars(playing: playing)
                    .frame(width: 32)
                    .opacity(track == nil ? 0 : 1)
                    .allowsHitTesting(false)
            }
            .frame(height: 56)
            Group {
                if state.item.hasMetadata { SongProgress(track: track) }
                else { Color.clear }
            }
            .padding(.horizontal, 3).frame(height: 40)
            if track != nil && state.item.route == .unavailable {
                HStack {
                    Spacer(minLength: 44)
                    if let app = state.item.app {
                        Button {
                            guard app.pid > 0, let running = NSRunningApplication(processIdentifier: app.pid),
                                  !running.isTerminated, running.bundleIdentifier == app.bundleID else { return }
                            running.activate()
                        } label: {
                            Label("前往播放应用", systemImage: "arrow.up.forward.app")
                                .font(.system(size: 13, weight: .medium))
                                .padding(.horizontal, 16).frame(height: 34)
                                .background(.white.opacity(0.12), in: Capsule())
                        }.buttonStyle(.plain).help("切换到" + app.name)
                    } else {
                        Label("请在播放应用中控制", systemImage: "speaker.wave.2")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    OutputButton(audio: state.audio, action: chooseOutput)
                }.frame(height: 44)
            } else {
                HStack(spacing: 0) {
                    ShuffleButton(audio: state.audio)
                    Spacer(minLength: 0)
                    transport(.previous, "backward.fill", "上一首")
                    Spacer(minLength: 0)
                    transport(.playPause, playing ? "pause.fill" : "play.fill", playing ? "暂停" : "播放", primary: true)
                    Spacer(minLength: 0)
                    transport(.next, "forward.fill", "下一首")
                    Spacer(minLength: 0)
                    OutputButton(audio: state.audio, action: chooseOutput)
                }
                .padding(.horizontal, 2)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 18)
        .padding(.top, 18 + state.geometry.extraHeight)
    }

    private var subtitle: String {
        guard let track = state.track else { return state.source == .system ? "系统播放" : "Apple Music" }
        if track.artist.isEmpty { return state.item.sourceName }
        if state.source == .system, state.item.hasMetadata, let app = state.item.app,
           app.bundleID != "com.apple.Music" { return app.name + " · " + track.artist }
        return track.artist
    }

    private func transport(_ action: AppleMusicCommand, _ icon: String, _ name: String,
                           primary: Bool = false) -> some View {
        let enabled = state.track != nil && (state.item.allowsSkip || primary)
        return Button { command(action) } label: {
            Image(systemName: icon).font(.system(size: primary ? 24 : 19, weight: .semibold))
                .frame(width: 44, height: 44).contentShape(Circle())
        }
        .buttonStyle(IslandButtonStyle()).accessibilityLabel(name).help(name)
        .disabled(!enabled).opacity(enabled ? 1 : 0.32)
    }
}

private struct IslandButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) var reduced
    @ViewState private var inside = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(.white.opacity(configuration.isPressed ? 0.2 : inside ? 0.12 : 0), in: Circle())
            .scaleEffect(configuration.isPressed && !reduced ? 0.88 : 1)
            .onHover { inside = $0 }
            .animation(reduced ? nil : .easeOut(duration: 0.13), value: inside)
            .animation(reduced ? nil : .easeOut(duration: 0.11), value: configuration.isPressed)
    }
}

private struct LevelBars: View {
    let previewTime: TimeInterval?
    let playing: Bool
    @Environment(\.accessibilityReduceMotion) private var reduced

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 15.0, paused: !playing || reduced || previewTime != nil)) { context in
            let time = reduced ? 0 : previewTime ?? context.date.timeIntervalSinceReferenceDate
            HStack(spacing: 2) {
                ForEach(0..<5, id: \.self) { i in
                    let amplitude = abs(sin(time * (4.4 + Double(i) * 0.42) + Double(i) * 1.16))
                    Capsule().frame(width: 2, height: playing ? 3 + 10 * amplitude : 3)
                }
            }
            .frame(width: 18, height: 14)
        }.accessibilityHidden(true)
    }
}

private struct SongProgress: View {
    let track: AppleMusicTrack?

    var body: some View {
        if track?.isPlaying == true, track?.position != nil {
            TimelineView(.periodic(from: .now, by: 1)) { time in row(time.date) }
        } else { row(.now) }
    }

    private func row(_ date: Date) -> some View {
        let position = track?.position(at: date)
        let duration = track?.duration
        let fraction = min(1, (position ?? 0) / (duration ?? .infinity))
        let remaining = duration.flatMap { total in position.map { max(0, ceil(total - $0)) } }
        return HStack(spacing: 9) {
            Text(label(position))
            Capsule().fill(.white.opacity(0.16))
                .overlay(alignment: .leading) {
                    GeometryReader { proxy in
                        Rectangle().fill(.white.opacity(0.40)).frame(width: proxy.size.width * fraction)
                    }
                }.clipShape(Capsule()).frame(height: 6)
            Text(remaining == nil ? "–:––" : "−" + label(remaining))
        }
        .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
        .foregroundStyle(.white.opacity(0.52)).lineLimit(1)
        .accessibilityElement(children: .combine).accessibilityLabel("播放进度")
        .accessibilityValue("\(label(position)) / \(label(duration))")
    }

    private func label(_ value: TimeInterval?) -> String {
        guard let value else { return "–:––" }
        return String(format: "%d:%02d", Int(value) / 60, Int(value) % 60)
    }
}

private struct ShuffleButton: View {
    @ObservedObject var audio: ShelfAudioControls

    var body: some View {
        let enabled = audio.shuffleEnabled == true
        Button { audio.toggleShuffle() } label: {
            Image(systemName: "shuffle")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white.opacity(enabled ? 1 : 0.6))
                .frame(width: 32, height: 28)
                .background(.white.opacity(enabled ? 0.20 : 0), in: RoundedRectangle(cornerRadius: 9))
                .frame(width: 44, height: 44).contentShape(Circle())
        }
        .buttonStyle(IslandButtonStyle())
        .disabled(audio.shuffleBusy || audio.shuffleEnabled == nil)
        .opacity(audio.shuffleEnabled == nil ? 0.58 : 1)
        .accessibilityLabel("随机播放")
        .accessibilityValue(audio.shuffleEnabled == nil ? "不可用" : enabled ? "已开启" : "已关闭")
        .help(audio.shuffleEnabled == nil ? "当前来源未提供随机播放控制" : enabled ? "关闭随机播放" : "开启随机播放")
    }
}

private struct OutputButton: View {
    @ObservedObject var audio: ShelfAudioControls
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: audio.outputSymbol)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(.white.opacity(0.58))
                .frame(width: 44, height: 44).contentShape(Circle())
        }
        .buttonStyle(IslandButtonStyle())
        .help("选择系统声音输出设备")
        .accessibilityLabel("声音输出")
        .accessibilityValue(audio.outputs.first(where: \.isDefault)?.name ?? "")
    }
}

private struct IslandPageSwitch: View {
    let selected: ShelfPage
    let count: Int
    let show: (ShelfPage) -> Void

    var body: some View {
        let toFiles = selected == .music
        let title = toFiles ? "切换到文件托盘" : "切换到播放控制"
        Button { show(toFiles ? .files : .music) } label: {
            Image(systemName: toFiles ? (count > 0 ? "tray.full.fill" : "tray") : "music.note")
                .contentTransition(.symbolEffect(.replace))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white.opacity(0.77))
                .frame(width: 32, height: 23)
                .background(.white.opacity(0.115), in: Capsule())
                .frame(height: 28).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
        .accessibilityValue(toFiles && count > 0 ? "\(count) 项" : "")
    }
}
