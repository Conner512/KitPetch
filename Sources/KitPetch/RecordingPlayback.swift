import SwiftUI
import AVFoundation
import Combine

/// One per pending recording. Idle cards retain their existing clip and
/// thumbnail only. Never start a player or generate an editor filmstrip on hover.
@MainActor
final class RecordingPlayback: ObservableObject {
    private let clip: RecordingClip
    let range: ClosedRange<TimeInterval>
    let frameEdit: RecordingFrameEdit
    @Published private(set) var playing = false
    @Published private(set) var transport: RecordingTransport?
    @Published private(set) var lastFrame: CGImage?
    @Published private(set) var failed = false
    private var activity: AnyCancellable?
    private var finishing: Task<Void, Never>?
    private var pausing = false

    init(clip: RecordingClip, range: ClosedRange<TimeInterval>, frameEdit: RecordingFrameEdit? = nil) {
        self.frameEdit = frameEdit ?? RecordingFrameEdit(sourceSize: clip.size)
        self.clip = clip
        self.range = RecordingSelection(duration: clip.duration, range: range).range
    }

    func toggle() {
        if playing { pause(); return }
        ensureTransport()
        transport?.toggle()
    }

    /// A paused seek, including one after natural completion, must present
    /// that frame without starting playback or triggering end-of-range logic.
    func seek(to seconds: TimeInterval) {
        guard seconds.isFinite else { return }
        ensureTransport()
        pausing = true
        transport?.move(.playhead, to: min(range.upperBound, max(range.lowerBound, seconds)))
        pausing = false
    }

    private func ensureTransport() {
        if finishing != nil { stop() }
        guard transport == nil else { return }
        failed = false
        lastFrame = nil
        let player = RecordingTransport(clip: clip, range: range)
        // With no connected display use the transport's frame decoder.
        // It also handles GIFs and serves as the native player's fallback.
        if clip.format != .gif && !NSScreen.screens.isEmpty { player.open() }
        activity = player.$playing.removeDuplicates().dropFirst().sink { [weak self] active in
            guard let self else { return }
            self.playing = active
            if !active && !self.pausing { self.finish() }
        }
        transport = player
    }

    func pause() {
        guard playing else { return }
        pausing = true
        transport?.pause()
        pausing = false
    }

    /// A movie layer can go black at the natural end. Replace it with the
    /// last included frame, releasing the player while the card stays visible.
    private func finish() {
        let end = max(range.lowerBound, range.upperBound - 0.001)
        finishing = Task { [weak self, clip] in
            guard !Task.isCancelled else { return }
            let still = try? await clip.frame(at: end)
            guard !Task.isCancelled, let self else { return }
            // An exact seek to a sparse movie's tail may have no image.
            // Keep the last decoded picture or the selected poster in that case.
            let decoded = transport?.frame
            lastFrame = (still ?? (decoded === clip.poster ? nil : decoded)).flatMap(frameEdit.croppedPreview)
            failed = transport?.failed == true
            releasePlayer()
            finishing = nil
        }
    }

    private func releasePlayer() {
        activity = nil
        transport?.close()
        transport = nil
    }

    func stop() {
        finishing?.cancel()
        finishing = nil
        releasePlayer()
        playing = false
        lastFrame = nil
        failed = false
    }

    isolated deinit {
        finishing?.cancel()
        transport?.close()
    }
}

@MainActor
struct RecordingPlaybackView: View {
    @ObservedObject var playback: RecordingPlayback
    let poster: NSImage

    var body: some View {
        ZStack {
            if let player = playback.transport {
                PlayingFrames(player: player, poster: poster, edit: playback.frameEdit)
                    .id(ObjectIdentifier(player))
            } else if let still = playback.lastFrame {
                Image(decorative: still, scale: 1).resizable().interpolation(.high).scaledToFit()
            } else {
                Image(nsImage: poster).resizable().interpolation(.high).scaledToFit()
            }
            if playback.failed {
                Text("暂时无法播放")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white).padding(7)
                    .background(.black.opacity(0.72), in: Capsule())
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Keep high-frequency playhead changes local to the picture. The editor's
/// initial frame is always the original poster, possibly *outside* the trim.
@MainActor
private struct PlayingFrames: View {
    @ObservedObject var player: RecordingTransport
    let poster: NSImage
    let edit: RecordingFrameEdit
    @ViewState private var ready = false

    var body: some View {
        ZStack {
            if player.frame === player.clip.poster {
                Image(nsImage: poster).resizable().interpolation(.high)
            } else if let frame = edit.croppedPreview(player.frame) {
                Image(decorative: frame, scale: 1).resizable().interpolation(.high)
            }
            if let movie = player.movie {
                SilentMovieSurface(player: movie, edit: edit)
                    .opacity(ready ? 1 : 0)
                    .onReceive(player.$selection) { selection in
                        // A seek may expose the original first frame briefly.
                        // Wait until AVPlayer actually plays the chosen range.
                        guard !ready else { return }
                        // A seek from the completed state creates a fresh
                        // paused player. It will not tick until playback resumes.
                        if !player.playing, selection.position > selection.range.lowerBound {
                            ready = true
                            return
                        }
                        guard movie.rate > 0 else { return }
                        let t = movie.currentTime().seconds
                        ready = t >= selection.range.lowerBound - 1.0 / 60000 &&
                            t < selection.range.upperBound
                    }
            }
        }
        .aspectRatio(edit.outputSize, contentMode: .fit)
    }
}
