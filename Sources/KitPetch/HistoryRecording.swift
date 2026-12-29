import SwiftUI
import ImageIO
import Combine

/// File references can point to unavailable volumes. Their badge is derived
/// from the stored URL alone and deliberately has no playback control.
struct HistoryVideoFormatBadge: View {
    let url: URL
    let compact: Bool

    var format: String { url.pathExtension.uppercased() }

    var body: some View {
        VStack(spacing: 3) {
            if !compact {
                Image(systemName: "film").font(.system(size: 21, weight: .medium))
            }
            Text(verbatim: format)
                .font(.system(size: compact ? 10 : 11, weight: .bold, design: .rounded))
                .lineLimit(1).minimumScaleFactor(0.8)
        }
        .foregroundStyle(KP.color(0x005FBF, 0x85C1FF))
        .frame(width: compact ? 42 : 58, height: compact ? 23 : 52)
        .background(KP.highlight, in: RoundedRectangle(cornerRadius: compact ? 6 : 11, style: .continuous))
        .accessibilityHidden(true)
    }
}

/// Format and source select the artwork only. Neither a filename nor an
/// application name grants access to the file behind a clipboard reference.
struct HistoryRecording {
    let item: ClipRecord
    let url: URL
    let format: RecordingFormat

    let managed: Bool

    static func supportsPlayback(_ item: ClipRecord, in store: HistoryStore) -> Bool {
        guard (item.isVideo || item.includesGIF), store.isCurrentAndAccessible(item),
              case .files(let urls) = store.content(item.id) else { return false }
        return format(of: urls) != nil
    }

    private static func format(of urls: [URL]) -> RecordingFormat? {
        guard urls.count == 1, let url = urls.first, url.isFileURL, !url.hasDirectoryPath else { return nil }
        return RecordingFormat(rawValue: url.pathExtension.lowercased())
    }

    @MainActor init?(item: ClipRecord, urls: [URL], store: HistoryStore) {
        guard item.isFile, store.isCurrentAndAccessible(item), let format = Self.format(of: urls),
              store.content(item.id) == .files(urls) else { return nil }
        self.item = item
        self.url = urls[0]
        self.format = format
        self.managed = store.ownsRecording(item.id)
    }

    @MainActor func canPlay(in store: HistoryStore) -> Bool {
        guard !Task.isCancelled, store.isCurrentAndAccessible(item),
              managed == store.ownsRecording(item.id) else { return false }
        return managed ? canPreview(in: store) : store.content(item.id) == .files([url])
    }

    // Automatic poster reads remain exclusive to verified recordings.
    @MainActor func canPreview(in store: HistoryStore) -> Bool {
        managed && !Task.isCancelled && store.isCurrentAndAccessible(item) && store.managedRecordingURL(for: item) == url
    }

    @MainActor func clip(in store: HistoryStore) async -> RecordingClip? {
        guard canPreview(in: store), let clip = try? await RecordingClip.load(url: url, format: format),
              canPreview(in: store) else { return nil }
        return clip
    }

    struct CardArtwork {
        let image: NSImage?
        let label: String
        let detail: String
    }

    @MainActor func thumbnail(in store: HistoryStore) async -> NSImage? {
        await artwork(in: store)?.image
    }

    @MainActor func artwork(in store: HistoryStore) async -> CardArtwork? {
        if format == .gif {
            // The playback parser walks every frame. The card only needs the first.
            guard canPreview(in: store), let image = await gifPoster(), canPreview(in: store) else { return nil }
            return CardArtwork(image: NSImage(cgImage: image, size: .zero), label: format.title, detail: "GIF 动图")
        }
        // Extract poster, source dimensions and duration in the same pass. Keep
        // only a thumbnail in view state, never the full-resolution movie frame.
        guard let clip = await clip(in: store) else { return nil }
        let poster = clip.hasPoster
            ? ImagePanels.thumbnail(NSImage(cgImage: clip.poster, size: .zero), backingScale: 2) : nil
        let label = RecordingInfo(format: format, duration: clip.duration, phase: .ready).label
        return CardArtwork(image: poster, label: label, detail: "\(Int(clip.size.width)) × \(Int(clip.size.height))")
    }

    private func gifPoster() async -> CGImage? {
        guard !Task.isCancelled, let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 448,
            kCGImageSourceShouldCacheImmediately: true
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

/// One session per history panel. Only playback state reaches the list and
/// toolbar. Frame updates stay local to RecordingPlaybackView.
@MainActor
final class HistoryInlinePlayback: ObservableObject {
    struct Video {
        let player: RecordingPlayback
        let poster: NSImage
    }

    @Published private(set) var current: ClipRecord?
    @Published private(set) var video: Video?
    @Published private(set) var playing = false
    @Published private(set) var failed = false
    private(set) var failure: HistoryMediaSource.Failure?
    private var loading: Task<Void, Never>?
    private var activity: AnyCancellable?

    func toggle(_ recording: HistoryRecording, in store: HistoryStore) {
        guard recording.canPlay(in: store) else { stop(); return }
        if current == recording.item {
            if let video { video.player.toggle(); return }
            if loading != nil { stop(); return }
        }
        stop()
        current = recording.item
        loading = Task { [weak self] in
            guard !Task.isCancelled else { return }
            guard recording.canPlay(in: store) else {
                if self?.current == recording.item { self?.stop() }
                return
            }
            let clip: RecordingClip?
            var reason: HistoryMediaSource.Failure?
            if recording.managed { clip = await recording.clip(in: store) }
            else {
                do {
                    clip = try await RecordingClip.localPreview(url: recording.url, format: recording.format)
                } catch {
                    clip = nil
                    reason = error as? HistoryMediaSource.Failure ?? .invalid
                }
            }
            // A selection can leave and return to the very same revision
            // while its first decode is still pending.
            guard !Task.isCancelled, let self, current == recording.item else { return }
            loading = nil
            guard recording.canPlay(in: store) else { stop(); return }
            guard let clip else { failure = reason; failed = true; return }
            let player = RecordingPlayback(clip: clip, range: clip.fullRange)
            video = Video(player: player, poster: NSImage(cgImage: clip.poster, size: .zero))
            activity = player.$playing.removeDuplicates().dropFirst().sink { [weak self] in
                self?.playing = $0
            }
            player.toggle()
        }
    }

    func stop() {
        guard current != nil else { return }
        loading?.cancel()
        loading = nil
        activity = nil
        video?.player.stop()
        video = nil
        playing = false
        failure = nil
        failed = false
        current = nil
    }

    isolated deinit { loading?.cancel() }
}

@MainActor
struct HistoryRecordingCard: View {
    let recording: HistoryRecording
    let store: HistoryStore
    @ObservedObject var playback: HistoryInlinePlayback
    let primary: () -> Void
    let preview: () -> Void
    @ViewState private var artwork: HistoryRecording.CardArtwork?
    @Environment(\.locale) private var locale
    private var l: HistoryLabels { HistoryLabels(locale) }

    private var errorText: String {
        switch playback.failure {
        case .unavailable:
            l("请确认文件已下载到本机，并可从访达访问。", "Choose a downloaded local file accessible in Finder.")
        case .tooLarge:
            l("文件过大，无法生成临时预览。", "This file is too large for a temporary preview.")
        default:
            l("暂时无法播放此文件。", "This file cannot be played right now.")
        }
    }

    var body: some View {
        let playable = recording.canPlay(in: store)
        let active = playable && playback.current == recording.item
        let playing = active && playback.playing
        let label = artwork?.label ?? recording.format.title
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        ZStack(alignment: .bottomLeading) {
            shape.fill(KP.canvas)
                .overlay {
                    if active, let video = playback.video {
                        RecordingPlaybackView(playback: video.player, poster: video.poster)
                            .background(Color.black)
                    } else if active && playback.failed {
                        Text(errorText)
                            .font(.callout).foregroundStyle(KP.muted)
                            .multilineTextAlignment(.center).padding(.horizontal, 10)
                            .padding(.bottom, 25)
                    } else if let poster = artwork?.image {
                        Image(nsImage: poster).resizable().interpolation(.high).scaledToFit()
                    } else {
                        VStack(spacing: 7) {
                            Image(systemName: recording.format == .gif ? "photo.stack" : "film")
                                .font(.system(size: 28, weight: .medium)).foregroundStyle(KP.accent)
                            if !recording.managed {
                                Text(verbatim: FileReferences.name(recording.url))
                                    .font(.system(size: 13, weight: .medium)).lineLimit(1)
                                    .truncationMode(.middle).padding(.horizontal, 6)
                                    .help(recording.url.path)
                            }
                        }
                    }
                }
                .overlay {
                    if active && playback.video == nil && !playback.failed { ProgressView() }
                }
                .clipShape(shape)
                // Keep the transport button outside the picture's double-click
                // gesture. A quick play then pause must never copy the file.
                .contentShape(Rectangle())
                .onTapGesture { if active { preview() } }
                .simultaneousGesture(TapGesture(count: 2).onEnded { primary() })
                .accessibilityHidden(playable && !playback.failed)
            if playable {
                let title = playing ? l("暂停播放", "Pause") : l.preview(recording.item, in: store)
                HStack(spacing: 4) {
                    Button(action: preview) {
                        HStack(spacing: 6) {
                            Image(systemName: playing ? "pause.fill" : "play.fill").font(.system(size: 10))
                            if !active || playback.video == nil {
                                Text(verbatim: label).monospacedDigit()
                            }
                        }
                        .font(.system(size: 11.5, weight: .semibold)).lineLimit(1)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 9).frame(height: 23)
                        .background(Color.black.opacity(0.78), in: Capsule())
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .help(title + l("（空格）", " (Space)"))
                    .accessibilityLabel(title + " " + label)
                    .accessibilityIdentifier("history.playback.toggle")
                    if active, let video = playback.video {
                        HistoryMediaProgress(player: video.player)
                            .id(ObjectIdentifier(video.player))
                    }
                }
                .padding(6)
            }
        }
        .preference(key: HistoryCardDetail.self, value: artwork?.detail ?? recording.format.title)
        .task(id: recording.item) {
            let result = await recording.artwork(in: store)
            guard !Task.isCancelled else { return }
            artwork = result
        }
        .onDisappear {
            if playback.current == recording.item { playback.stop() }
            artwork = nil
        }
    }
}

/// Restrict per-frame refreshes to the progress control. Seeking must never
/// reach the card's copy gesture or resume a previously paused recording.
@MainActor
struct HistoryMediaProgress: View {
    @ObservedObject var player: RecordingPlayback
    @Environment(\.locale) private var locale
    @ViewState private var resumeAfterDrag: Bool?
    @ViewState private var draggingTo: TimeInterval?

    private var duration: TimeInterval { player.range.upperBound - player.range.lowerBound }
    private var position: TimeInterval {
        if let draggingTo { return draggingTo }
        if let transport = player.transport { return transport.selection.position - player.range.lowerBound }
        return player.lastFrame == nil ? 0 : duration
    }

    static func clock(_ value: TimeInterval) -> String {
        let seconds = Int(min(359_999_999, max(0, value)))
        if seconds >= 3600 { return String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60) }
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    static func timeText(position: TimeInterval, duration: TimeInterval) -> String {
        // Same rounding as the recording badge. Keep the elapsed clock from
        // advancing ahead of the playhead until the last frame.
        let total = duration.rounded()
        return clock(position >= duration ? total : position) + " / " + clock(total)
    }

    private var timeText: String {
        Self.timeText(position: position, duration: duration)
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 15, paused: !player.playing)) { _ in
            HStack(spacing: 7) {
                Text(verbatim: timeText)
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                    .lineLimit(1).minimumScaleFactor(0.7)
                GeometryReader { proxy in
                    let width = max(1, proxy.size.width - 8)
                    let x = width * min(1, max(0, position / max(0.001, duration)))
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.32)).frame(width: width, height: 3).offset(x: 4)
                        Capsule().fill(Color.white).frame(width: x, height: 3).offset(x: 4)
                        Circle().fill(Color.white).frame(width: 8, height: 8).offset(x: x)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0)
                        .onChanged { drag in
                            if resumeAfterDrag == nil { resumeAfterDrag = player.playing }
                            let seconds = duration * min(1, max(0, (drag.location.x - 4) / width))
                            draggingTo = seconds
                            player.seek(to: player.range.lowerBound + seconds)
                        }
                        .onEnded { _ in
                            let resume = resumeAfterDrag == true && position < duration
                            resumeAfterDrag = nil
                            draggingTo = nil
                            if resume && !player.playing { player.toggle() }
                        })
                }
                .frame(minWidth: 34)
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 9).frame(height: 23)
        .background(Color.black.opacity(0.78), in: Capsule())
        .accessibilityElement(children: .ignore)
        .accessibilityIdentifier("history.playback.position")
        .accessibilityLabel(HistoryLabels(locale)("播放进度", "Playback position"))
        .accessibilityValue(timeText)
        .accessibilityAdjustableAction { direction in
            let next = position + (direction == .increment ? 1 : -1) * min(5, duration / 10)
            let resume = player.playing
            player.seek(to: player.range.lowerBound + next)
            if resume && next < duration { player.toggle() }
        }
    }
}
