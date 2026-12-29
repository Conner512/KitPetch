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

    @MainActor init?(item: ClipRecord, urls: [URL], store: HistoryStore) {
        guard item.isFile, store.isCurrentAndAccessible(item),
              item.source == "KitPetch" || store.ownsRecording(item.id),
              urls.count == 1, let url = urls.first,
              url.isFileURL, !url.hasDirectoryPath,
              let format = RecordingFormat(rawValue: url.pathExtension.lowercased()) else { return nil }
        self.item = item
        self.url = url
        self.format = format
    }

    @MainActor func canPreview(in store: HistoryStore) -> Bool {
        !Task.isCancelled && store.isCurrentAndAccessible(item) && store.managedRecordingURL(for: item) == url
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
    private var loading: Task<Void, Never>?
    private var activity: AnyCancellable?

    func toggle(_ recording: HistoryRecording, in store: HistoryStore) {
        guard recording.canPreview(in: store) else { stop(); return }
        if current == recording.item {
            if let video { video.player.toggle(); return }
            if loading != nil { stop(); return }
        }
        stop()
        current = recording.item
        loading = Task { [weak self] in
            let clip = await recording.clip(in: store)
            // A selection can leave and return to the very same revision
            // while its first decode is still pending.
            guard !Task.isCancelled, let self, current == recording.item else { return }
            loading = nil
            guard recording.canPreview(in: store) else { stop(); return }
            guard let clip else { failed = true; return }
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

    var body: some View {
        let playable = recording.canPreview(in: store)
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
                        Text(l("暂时无法播放这条录制。", "This recording cannot be played right now."))
                            .foregroundStyle(KP.muted)
                    } else if let poster = artwork?.image {
                        Image(nsImage: poster).resizable().interpolation(.high).scaledToFit()
                    } else {
                        VStack(spacing: 7) {
                            Image(systemName: recording.format == .gif ? "photo.stack" : "film")
                                .font(.system(size: 28, weight: .medium)).foregroundStyle(KP.accent)
                            if !playable {
                                Text(verbatim: FileReferences.name(recording.url))
                                    .font(.system(size: 13, weight: .medium)).lineLimit(1)
                                    .truncationMode(.middle).padding(.horizontal, 6)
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
                let title = playing ? l("暂停播放", "Pause") : l("播放录制", "Play Recording")
                Button(action: preview) {
                    HStack(spacing: 6) {
                        Image(systemName: playing ? "pause.fill" : "play.fill").font(.system(size: 10))
                        Text(verbatim: label).monospacedDigit()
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
