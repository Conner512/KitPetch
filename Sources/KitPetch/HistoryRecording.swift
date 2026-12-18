import SwiftUI
import ImageIO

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

    var title: String { format == .gif ? "录制动图" : "屏幕录制" }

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

@MainActor
struct HistoryRecordingCard: View {
    let recording: HistoryRecording
    let store: HistoryStore
    let preview: () -> Void
    @ViewState private var artwork: HistoryRecording.CardArtwork?

    var body: some View {
        let playable = recording.canPreview(in: store)
        let label = artwork?.label ?? recording.format.title
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        ZStack(alignment: .bottomLeading) {
            shape.fill(KP.canvas)
                .overlay {
                    if let poster = artwork?.image {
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
                .clipShape(shape)
                .accessibilityHidden(playable)
            if playable {
                Button(action: preview) {
                    HStack(spacing: 6) {
                        Image(systemName: "play.fill").font(.system(size: 10))
                        Text(verbatim: label).monospacedDigit()
                    }
                    .font(.system(size: 11.5, weight: .semibold)).lineLimit(1)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 9).frame(height: 23)
                    .background(Color.black.opacity(0.78), in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help("播放录制（空格）")
                .accessibilityLabel("播放" + recording.title + " " + label)
                .padding(6)
            }
        }
        .preference(key: HistoryCardDetail.self, value: artwork?.detail ?? recording.format.title)
        .task(id: recording.item) {
            let result = await recording.artwork(in: store)
            guard !Task.isCancelled else { return }
            artwork = result
        }
        .onDisappear { artwork = nil }
    }
}

@MainActor
struct HistoryRecordingPreview: View {
    let recording: HistoryRecording
    let store: HistoryStore
    @ViewState private var clip: RecordingClip?
    @ViewState private var failed = false

    var body: some View {
        Group {
            if let clip {
                HistoryRecordingPlayer(clip: clip)
            } else if failed {
                Text("暂时无法播放这条录制。").foregroundStyle(KP.muted)
            } else {
                ProgressView()
            }
        }
        .task(id: recording.item) {
            clip = await recording.clip(in: store)
            failed = clip == nil
        }
    }
}

@MainActor
private struct HistoryRecordingPlayer: View {
    let clip: RecordingClip
    @StateObject private var playback: RecordingPlayback
    @ViewState private var hovered = false

    init(clip: RecordingClip) {
        self.clip = clip
        _playback = StateObject(wrappedValue: RecordingPlayback(clip: clip, range: clip.fullRange))
    }

    var body: some View {
        Button { playback.toggle() } label: {
            RecordingPlaybackView(playback: playback, poster: NSImage(cgImage: clip.poster, size: .zero))
                .background(Color.black)
                .overlay(alignment: .bottomLeading) {
                    if hovered || !playback.playing {
                        Label(RecordingInfo(format: clip.format, duration: clip.duration, phase: .ready).label,
                              systemImage: playback.playing ? "pause.fill" : "play.fill")
                            .font(.system(size: 12, weight: .semibold)).foregroundStyle(.white)
                            .padding(.horizontal, 12).frame(height: 32)
                            .background(Color.black.opacity(0.74), in: Capsule()).padding(12)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .accessibilityLabel(playback.playing ? "暂停播放" : "播放录制")
        .onHover { hovered = $0 }
        .onAppear { if !playback.playing { playback.toggle() } }
        .onDisappear { playback.stop() }
    }
}
