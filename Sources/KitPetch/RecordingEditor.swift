import SwiftUI
import AVFoundation

/// Times always refer to the original file. Reopening an edited clip can
/// expand either end again without recompressing the previous selection.
struct RecordingSelection {
    enum Target { case start, end, playhead }

    let duration: TimeInterval
    let minimum: TimeInterval
    private(set) var range: ClosedRange<TimeInterval>
    private(set) var position: TimeInterval
    var length: TimeInterval { range.upperBound - range.lowerBound }
    var trimmed: Bool { range.lowerBound > 0 || range.upperBound < duration }

    init(duration: TimeInterval, range: ClosedRange<TimeInterval>) {
        self.duration = duration
        minimum = min(duration, 0.02)
        let start = min(max(0, range.lowerBound), duration - minimum)
        let end = min(duration, max(start + minimum, range.upperBound))
        self.range = start...end
        position = start
    }

    static func clock(_ time: TimeInterval) -> String {
        let ticks = Int((time * 100).rounded())
        return String(format: "%02d:%02d.%02d", ticks / 6000, ticks / 100 % 60, ticks % 100)
    }

    mutating func move(_ target: Target, to time: TimeInterval) {
        guard time.isFinite else { return }
        position = min(duration, max(0, time))
        switch target {
        case .start:
            position = max(0, min(position, range.upperBound - minimum))
            range = position...range.upperBound
        case .end:
            position = min(duration, max(position, range.lowerBound + minimum))
            range = range.lowerBound...position
        case .playhead: break
        }
    }

    var playbackStart: TimeInterval {
        position >= range.lowerBound && position < range.upperBound ? position : range.lowerBound
    }
}

/// No default player chrome, file controls or external playback. The custom
/// transport and trim controls are identical for GIFs and movies.
struct SilentMovieSurface: NSViewRepresentable {
    let player: AVPlayer
    let edit: RecordingFrameEdit

    final class Surface: NSView {
        let video = AVPlayerLayer()
        var frameEdit: RecordingFrameEdit? { didSet { if frameEdit != oldValue { needsLayout = true } } }

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.masksToBounds = true
            video.videoGravity = .resize
            layer?.addSublayer(video)
        }
        required init?(coder: NSCoder) { fatalError() }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func layout() {
            super.layout()
            guard let frameEdit else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            video.frame = frameEdit.movieLayerFrame(in: bounds.size)
            CATransaction.commit()
        }
    }
    func makeNSView(context: Context) -> Surface {
        let view = Surface(frame: .zero)
        view.video.player = player
        view.frameEdit = edit
        return view
    }
    func updateNSView(_ view: Surface, context: Context) {
        if view.video.player !== player { view.video.player = player }
        view.frameEdit = edit
    }
    static func dismantleNSView(_ view: Surface, coordinator: ()) {
        view.video.player = nil
    }
}

@MainActor
final class RecordingTransport: ObservableObject {
    let clip: RecordingClip
    @Published var selection: RecordingSelection
    @Published var playing = false
    @Published var frame: CGImage
    @Published var movie: AVPlayer?
    @Published var failed = false
    @Published var strip: [CGImage] = []
    private var run: Task<Void, Never>?
    private var seek: Task<Void, Never>?

    init(clip: RecordingClip, range: ClosedRange<TimeInterval>) {
        self.clip = clip
        selection = RecordingSelection(duration: clip.duration, range: range)
        frame = clip.poster
    }

    func open() {
        if clip.format != .gif {
            let player = AVPlayer(playerItem: AVPlayerItem(asset: RecordingClip.localAsset(clip.url)))
            player.isMuted = true
            player.allowsExternalPlayback = false
            movie = player
        }
        move(.playhead, to: selection.position)
    }

    func close() {
        pause()
        seek?.cancel()
        movie = nil
    }

    func move(_ target: RecordingSelection.Target, to time: TimeInterval) {
        pause()
        selection.move(target, to: time)
        seek?.cancel()
        // At the out point preview the last *included* frame, even when
        // the next transition falls exactly on the selected boundary.
        let t = selection.position == selection.range.upperBound
            ? max(selection.range.lowerBound, selection.position - 0.001)
            : min(selection.position, max(0, clip.duration - 0.001))
        if let movie, movie.status != .failed, movie.currentItem?.status != .failed {
            movie.currentItem?.forwardPlaybackEndTime = .invalid
            movie.seek(to: CMTime(seconds: t, preferredTimescale: 60000),
                       toleranceBefore: .zero, toleranceAfter: .zero)
        } else {
            movie = nil
            seek = Task { [weak self, clip] in
                // Coalesce transient seeks when a handle is dragged quickly.
                do {
                    try await Task.sleep(for: .milliseconds(16))
                    let image = try await clip.frame(at: t)
                    guard !Task.isCancelled else { return }
                    self?.frame = image
                    self?.failed = false
                } catch { if !Task.isCancelled { self?.failed = true } }
            }
        }
    }

    func reset() {
        selection = RecordingSelection(duration: clip.duration, range: clip.fullRange)
        move(.playhead, to: 0)
    }

    func pause() {
        run?.cancel()
        run = nil
        movie?.pause()
        playing = false
    }

    func toggle() {
        if playing { pause(); return }
        let start = selection.playbackStart, end = selection.range.upperBound
        seek?.cancel()
        selection.move(.playhead, to: start)
        playing = true
        run = Task { [weak self] in
            guard let self else { return }
            if let movie {
                let item = movie.currentItem
                item?.forwardPlaybackEndTime = CMTime(seconds: end, preferredTimescale: 60000)
                let ready = await movie.seek(to: CMTime(seconds: start, preferredTimescale: 60000),
                                             toleranceBefore: .zero, toleranceAfter: .zero)
                guard !Task.isCancelled else { return }
                if ready { movie.play() }
                let began = ProcessInfo.processInfo.systemUptime
                while ready && movie.status != .failed && item?.status != .failed {
                    guard !Task.isCancelled else { return }
                    let now = movie.currentTime().seconds
                    if now.isFinite {
                        selection.move(.playhead, to: min(end, max(start, now)))
                        if now >= end - 0.001 { pause(); return }
                    }
                    if movie.rate == 0 && ProcessInfo.processInfo.systemUptime - began > 0.5 {
                        if now >= end - 0.05 { move(.playhead, to: end); return }
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(33))
                }
                guard !Task.isCancelled else { return }
                movie.pause()
                self.movie = nil
            }
            // Decode at most one full GIF frame at a time. Drop late frames
            // rather than stretching the selected clip's playback duration.
            let first = selection.position
            let began = ProcessInfo.processInfo.systemUptime
            while !Task.isCancelled {
                let t = first + (ProcessInfo.processInfo.systemUptime - began)
                if t >= end { move(.playhead, to: end); return }
                do {
                    let image = try await clip.frame(at: t)
                    guard !Task.isCancelled else { return }
                    frame = image
                    failed = false
                    selection.move(.playhead, to: t)
                    try await Task.sleep(for: .milliseconds(32))
                } catch {
                    guard !Task.isCancelled else { return }
                    failed = true
                    pause()
                    return
                }
            }
        }
    }

    func thumbnails() async {
        guard strip.isEmpty else { return }
        // Never retain the full-size frame for every thumbnail.
        var samples: [CGImage] = []
        for i in 0..<10 {
            guard !Task.isCancelled else { return }
            let image = (try? await clip.frame(at: clip.duration * (Double(i) + 0.5) / 10)) ?? clip.poster
            if let small = Self.thumbnail(image) { samples.append(small) }
        }
        if !Task.isCancelled { strip = samples }
    }

    nonisolated private static func thumbnail(_ image: CGImage) -> CGImage? {
        let w = 208, h = 116
        guard let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let factor = max(CGFloat(w) / CGFloat(image.width), CGFloat(h) / CGFloat(image.height))
        let width = factor * CGFloat(image.width), height = factor * CGFloat(image.height)
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: (CGFloat(w) - width) / 2, y: (CGFloat(h) - height) / 2,
                                       width: width, height: height))
        return context.makeImage()
    }
}

@MainActor
struct RecordingEditor: View {
    @StateObject private var transport: RecordingTransport
    struct Edits: Equatable {
        let range: ClosedRange<TimeInterval>
        let frameEdit: RecordingFrameEdit
    }
    @RecordingState private var sizing: RecordingSizing
    @RecordingState private var cropping: Bool
    let done: (Edits) -> Void
    let save: (Edits) -> Void
    let cancel: () -> Void
    let bindEdits: (@escaping () -> Edits) -> Void

    init(clip: RecordingClip, range: ClosedRange<TimeInterval>,
         frameEdit: RecordingFrameEdit? = nil, cropping: Bool = false,
         done: @escaping (Edits) -> Void, save: @escaping (Edits) -> Void, cancel: @escaping () -> Void,
         bindEdits: @escaping (@escaping () -> Edits) -> Void = { _ in }) {
        _transport = StateObject(wrappedValue: RecordingTransport(clip: clip, range: range))
        _sizing = RecordingState(initialValue: RecordingSizing(frameEdit ?? RecordingFrameEdit(sourceSize: clip.size),
                                                              format: clip.format))
        _cropping = RecordingState(initialValue: cropping)
        self.done = done
        self.save = save
        self.cancel = cancel
        self.bindEdits = bindEdits
    }

    private var edits: Edits { Edits(range: current.range, frameEdit: sizing.edit) }
    private var current: RecordingSelection { transport.selection }
    private var clip: RecordingClip { transport.clip }
    private var step: TimeInterval { clip.format == .gif ? 1 / 12 : 1 / 30 }

    var body: some View {
        GeometryReader { frame in
            let compact = EditorMetrics.isCompact(frame.size)
            let narrow = frame.size.width < 760
            VStack(spacing: 0) {
                header(compact: compact)
                preview
                    .clipShape(RoundedRectangle(cornerRadius: compact ? 14 : 18, style: .continuous))
                    .padding(.horizontal, compact ? 8 : 11)
                if cropping {
                    RecordingSizeBar(sizing: $sizing, narrow: narrow, preview: toggleCrop)
                        .padding(.top, compact ? 8 : 12)
                }
                VStack(spacing: compact ? 4 : 8) {
                    controls(compact: compact)
                    RecordingFilmstrip(transport: transport, height: compact ? 44 : 62)
                    trimBar
                }
                .padding(.horizontal, narrow ? 16 : 24)
                .padding(.top, cropping ? 4 : (compact ? 8 : 14))
                .padding(.bottom, compact ? 6 : 12)
            }
        }
        .font(.system(size: 13)).foregroundStyle(.primary)
        .background(KP.background).tint(KP.accent)
        .ignoresSafeArea(.container, edges: .top)
        .onAppear {
            // Read only exportable changes, synchronously even on an immediate
            // Cmd-W. Playback, playhead, crop controls and invalid text are UI.
            let player = transport, size = $sizing
            bindEdits { Edits(range: player.selection.range, frameEdit: size.wrappedValue.edit) }
            transport.open()
        }
        .task { await transport.thumbnails() }
        .onDisappear { transport.close() }
    }

    private func toggleCrop() {
        transport.pause()
        cropping.toggle()
    }

    private func header(compact: Bool) -> some View {
        KPEditorHeader(size: sizing.edit.outputSize, compact: compact, canExport: sizing.error == nil,
                       save: { transport.pause(); save(edits) },
                       done: { transport.pause(); done(edits) }, image: false) {
            Button(action: toggleCrop) {
                Label("裁画面", systemImage: "crop")
                    .labelStyle(.titleAndIcon)
                    .font(.system(size: 13, weight: .medium))
                    .frame(width: 96, height: compact ? 30 : 36)
                    .background(cropping ? KP.highlight : Color.primary.opacity(0.08), in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .foregroundStyle(cropping ? KP.accent : Color.primary)
            .disabled(sizing.error != nil)
            .accessibilityAddTraits(cropping ? .isSelected : [])
            .accessibilityLabel("裁剪与尺寸")
            .help(cropping ? "预览最终画面" : "拖动边框裁剪，或输入输出宽高")
        } secondary: {
            Button("取消") { transport.pause(); cancel() }
                .keyboardShortcut(.cancelAction)
        }
    }

    private var preview: some View {
        let display = cropping ? RecordingFrameEdit(sourceSize: clip.size) : sizing.edit
        return ZStack {
            KP.canvas
            if transport.failed || (transport.movie == nil && !clip.hasPoster) {
                ContentUnavailableView("暂时无法预览", systemImage: "film",
                                       description: Text("仍可另存原始录制文件。"))
            } else {
                ZStack {
                    if let pixels = display.croppedPreview(transport.frame) {
                        Image(decorative: pixels, scale: 1).resizable().interpolation(.high)
                    }
                    if let player = transport.movie {
                        SilentMovieSurface(player: player, edit: display)
                    }
                }
                .aspectRatio(display.outputSize, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: cropping ? 0 : 5))
                .shadow(color: .black.opacity(0.12), radius: 7, y: 3)
                .overlay {
                    if cropping {
                        RecordingCropOverlay(sizing: $sizing, pause: transport.pause)
                    }
                }
                .padding(14)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { if !cropping { transport.toggle() } }
    }

    private func controls(compact: Bool) -> some View {
        ZStack {
            HStack(spacing: 8) {
                time(current.position)
                Text("/").foregroundStyle(KP.muted)
                time(current.duration).foregroundStyle(KP.muted)
                Spacer()
                Button { transport.reset() } label: {
                    Label("还原时段", systemImage: "arrow.counterclockwise")
                        .labelStyle(.titleAndIcon)
                        .frame(minHeight: 28)
                }
                .buttonStyle(.plain)
                .disabled(!current.trimmed)
                .help("恢复完整录制范围")
            }
            HStack(spacing: compact ? 12 : 22) {
                Button { transport.move(.playhead, to: current.position - step) } label: {
                    Image(systemName: "backward.frame.fill").frame(width: 32, height: 30)
                }.keyboardShortcut(.leftArrow, modifiers: [])
                    .accessibilityLabel("后退一步").help("后退一步（←）")
                Button { transport.toggle() } label: {
                    Image(systemName: transport.playing ? "pause.fill" : "play.fill")
                        .font(.system(size: compact ? 14 : 16))
                        .frame(width: compact ? 32 : 40, height: compact ? 32 : 40)
                        .background(Color.primary.opacity(0.10), in: Circle())
                        .contentShape(Circle())
                }.keyboardShortcut(.space, modifiers: [])
                    .accessibilityLabel(transport.playing ? "暂停" : "播放所选片段")
                    .help(transport.playing ? "暂停（空格）" : "播放所选片段（空格）")
                Button { transport.move(.playhead, to: current.position + step) } label: {
                    Image(systemName: "forward.frame.fill").frame(width: 32, height: 30)
                }.keyboardShortcut(.rightArrow, modifiers: [])
                    .accessibilityLabel("前进一步").help("前进一步（→）")
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 8)
        .frame(height: compact ? 36 : 44)
    }

    private func time(_ seconds: TimeInterval) -> Text {
        Text(verbatim: RecordingSelection.clock(seconds))
            .font(.system(size: 13, weight: .medium, design: .monospaced))
    }

    private var trimBar: some View {
        HStack(spacing: 0) {
            trimPoint(start: true).frame(maxWidth: .infinity)
            HStack(spacing: 8) {
                Text("已选").fontWeight(.semibold)
                time(current.length)
            }.frame(maxWidth: .infinity)
            trimPoint(start: false).frame(maxWidth: .infinity)
        }
        .lineLimit(1)
        .frame(height: 30)
    }

    private func trimPoint(start: Bool) -> some View {
        let title = start ? "起点" : "终点"
        let timestamp = start ? current.range.lowerBound : current.range.upperBound
        return Button {
            transport.move(start ? .start : .end, to: current.position)
        } label: {
            HStack(spacing: 8) {
                Text(title)
                time(timestamp)
                Text(start ? "I" : "O")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 19, height: 18)
                    .background(Color.primary.opacity(0.075), in: RoundedRectangle(cornerRadius: 5))
            }
            .frame(minHeight: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(KP.muted)
        .keyboardShortcut(start ? "i" : "o", modifiers: [])
        .accessibilityLabel("将播放位置设为" + title)
        .accessibilityValue(RecordingSelection.clock(timestamp))
        .help(start ? "将播放位置设为起点（I）" : "将播放位置设为终点（O）")
    }
}

private typealias RecordingState<Value> = State<Value>

@MainActor private struct RecordingFilmstrip: View {
    @ObservedObject var transport: RecordingTransport
    @RecordingState private var dragging: RecordingSelection.Target?
    @RecordingState private var grabOffset: CGFloat = 0
    private let grip: CGFloat = 15
    let height: CGFloat

    var body: some View {
        GeometryReader { proxy in
            let width = max(1, proxy.size.width - 2 * grip)
            let selection = transport.selection
            let lower = width * selection.range.lowerBound / selection.duration
            let upper = width * selection.range.upperBound / selection.duration
            let cursor = width * selection.position / selection.duration
            ZStack(alignment: .leading) {
                HStack(spacing: 0) {
                    ForEach(0..<10, id: \.self) { index in
                        let pixels = transport.strip.count > index ? transport.strip[index] : transport.clip.poster
                        Image(decorative: pixels, scale: 1).resizable().scaledToFill()
                            .frame(width: width / 10, height: height - 4).clipped()
                            .overlay(Rectangle().strokeBorder(.black.opacity(0.12), lineWidth: 0.5))
                    }
                }
                .overlay(alignment: .leading) {
                    Color.black.opacity(0.58).frame(width: lower)
                }
                .overlay(alignment: .trailing) {
                    Color.black.opacity(0.58).frame(width: max(0, width - upper))
                }
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                .offset(x: grip)
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(KP.selection, lineWidth: 2.5)
                    .frame(width: upper - lower + grip * 2, height: height)
                    .offset(x: lower)
                handle(left: true).offset(x: lower)
                handle(left: false).offset(x: upper + grip)
                Capsule().fill(.white).frame(width: 3, height: height + 8)
                    .overlay(Capsule().strokeBorder(.black.opacity(0.35), lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.45), radius: 1.5)
                    .offset(x: grip + cursor - 1.5)
            }
            .frame(width: proxy.size.width, height: height + 8, alignment: .leading)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { event in
                let x = event.startLocation.x - grip
                if dragging == nil {
                    if x >= lower - grip && x <= lower {
                        dragging = .start
                        grabOffset = lower - x
                    } else if x >= upper && x <= upper + grip {
                        dragging = .end
                        grabOffset = upper - x
                    } else {
                        dragging = .playhead
                        grabOffset = 0
                    }
                }
                let fraction = (event.location.x - grip + grabOffset) / width
                transport.move(dragging ?? .playhead, to: selection.duration * fraction)
            }.onEnded { _ in dragging = nil })
            .help("拖动蓝色手柄修剪，点按画面帧定位")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("播放位置")
            .accessibilityValue(RecordingSelection.clock(selection.position))
            .accessibilityAdjustableAction { change in
                transport.move(.playhead, to: selection.position + (change == .increment ? 0.1 : -0.1))
            }
        }.frame(height: height + 8)
    }

    private func handle(left: Bool) -> some View {
        Capsule().fill(.white)
            .frame(width: 3, height: height * 0.35)
            .frame(width: grip, height: height).background(KP.selection)
            .clipShape(UnevenRoundedRectangle(topLeadingRadius: left ? 8 : 0,
                bottomLeadingRadius: left ? 8 : 0, bottomTrailingRadius: left ? 0 : 8, topTrailingRadius: left ? 0 : 8))
    }
}
