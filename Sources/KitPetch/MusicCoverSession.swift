import Foundation

/// Music can return the previous album's bytes even when the track descriptor
/// and both metadata snapshots agree. Keep a small, session-only set of
/// confirmed covers. A playback notification alone never proves ownership.
struct MusicCoverSession {
    private struct Entry {
        let album: String
        let artist: String
        let image: Data
        let fingerprint: MusicArtwork.Fingerprint

        func belongs(to track: AppleMusicTrack) -> Bool {
            album == track.album && !artist.isEmpty && artist == track.artist
        }
    }

    private var recent: [Entry] = []
    private var candidate: MusicArtwork.Fingerprint?
    private var interrupted: (album: String, fingerprint: MusicArtwork.Fingerprint)?
    private var waitingForChange = false
    var hasCandidate: Bool { candidate != nil }

    mutating func begin(previous: AppleMusicTrack?) {
        // A quick skip can interrupt confirmation. Remember only the
        // signature of the provisional picture, never display it from cache.
        if previous != nil { interrupted = nil }
        if let candidate, let album = previous?.album, previous?.artwork == nil {
            interrupted = (album, candidate)
        }
        candidate = nil
        if let previous { waitingForChange = previous.artwork == nil }
    }

    func exclusions(for track: AppleMusicTrack) -> [MusicArtwork.Fingerprint] {
        // A compilation may legitimately share art across different artists.
        // A known different album may not borrow a recently seen image.
        var result: [MusicArtwork.Fingerprint] = recent.compactMap { entry in
            if let album = track.album { return album == entry.album ? nil : entry.fingerprint }
            return entry.artist == track.artist ? nil : entry.fingerprint
        }
        if let interrupted, let album = track.album, album != interrupted.album {
            result.append(interrupted.fingerprint)
        }
        return result
    }

    func cached(for track: AppleMusicTrack) -> Data? {
        recent.first { $0.belongs(to: track) }?.image
    }

    mutating func accept(_ image: Data, for track: AppleMusicTrack, attempt: Int,
                         embedded: Bool = false) -> Bool {
        guard let signature = MusicArtwork.Fingerprint(image),
              embedded || !exclusions(for: track).contains(where: { signature.resembles($0) }) else { return false }
        guard let album = track.album else { return true }
        // Embedded art came from this exact file after a tag check. For
        // unrecognised Music results wait for a second, independent sample.
        let known = recent.contains { $0.belongs(to: track) && signature.resembles($0.fingerprint) }
        if !embedded && !known {
            let confirmed = candidate?.resembles(signature) == true
            candidate = signature
            guard confirmed, !waitingForChange || attempt >= 2 else { return false }
        }
        recent.removeAll { $0.belongs(to: track) }
        recent.insert(Entry(album: album, artist: track.artist, image: image, fingerprint: signature), at: 0)
        if recent.count > 8 { recent.removeLast() }
        candidate = nil
        interrupted = nil
        return true
    }
}
