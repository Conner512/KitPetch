import AudioToolbox
import Darwin
import Foundation

/// Last local fallback for a verified file track. The parser gets read-only
/// callbacks for one descriptor, never a URL, playlist or external reference.
enum EmbeddedMusicArtwork {
    static func read(from url: URL, for track: AppleMusicTrack) async -> Data? {
        guard !Task.isCancelled, let path = localPath(url) else { return nil }
        return readFile(path, for: track)
    }

    static func localPath(_ url: URL) -> String? {
        guard url.isFileURL, url.host?.isEmpty != false || url.host == "localhost",
              url.user == nil, url.password == nil, url.port == nil,
              url.query == nil, url.fragment == nil, !url.hasDirectoryPath,
              ["mp3", "m4a", "aac", "aiff", "aif", "wav", "flac", "caf"].contains(url.pathExtension.lowercased())
        else { return nil }
        let path = url.path
        guard path.hasPrefix("/"), !path.contains("//"), !path.utf8.contains(0),
              !path.split(separator: "/").contains(where: { $0 == ".." || $0 == "." }) else { return nil }
        let lower = path.lowercased()
        guard !lower.hasPrefix("/net/"), !lower.hasPrefix("/network/"), !lower.hasPrefix("/.file/"),
              !lower.contains("/library/cloudstorage/"), !lower.contains("/library/mobile documents/")
        else { return nil }

        // Consult the cached mount list before touching the path. A file:
        // URL may point at a mounted share even when it has no hostname.
        var mounts: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&mounts, MNT_NOWAIT)
        guard count > 0, let mounts else { return nil }
        defer { free(mounts) }
        for mount in UnsafeBufferPointer(start: mounts, count: Int(count)) where mount.f_flags & UInt32(MNT_LOCAL) == 0 {
            let prefix = withUnsafeBytes(of: mount.f_mntonname) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self).lowercased()
            }
            if lower == prefix || lower.hasPrefix(prefix + "/") { return nil }
        }
        return path
    }

    private static func readFile(_ path: String, for track: AppleMusicTrack) -> Data? {
        // No suspension inside this scope. Restrict just this thread and
        // restore its previous policy even when opening the file fails.
        let type = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let previous = getiopolicy_np(type, IOPOL_SCOPE_THREAD)
        guard previous >= 0,
              setiopolicy_np(type, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0 else { return nil }
        defer { _ = setiopolicy_np(type, IOPOL_SCOPE_THREAD, previous) }
        let fd = open(path, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        var volume = statfs()
        guard !Task.isCancelled, fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_flags & UInt32(SF_DATALESS) == 0, info.st_size > 0,
              fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else { return nil }

        var reader = Reader(fd: fd, size: info.st_size)
        return withUnsafeMutablePointer(to: &reader) { context in
            var file: AudioFileID?
            let status = AudioFileOpenWithCallbacks(context, { context, offset, count, buffer, actual in
                actual.pointee = 0
                let reader = context.assumingMemoryBound(to: Reader.self)
                guard !Task.isCancelled, offset >= 0, Int(count) <= reader.pointee.remaining else { return -1 }
                let bytes = pread(reader.pointee.fd, buffer, Int(count), offset)
                guard bytes >= 0 else { return -1 }
                reader.pointee.remaining -= bytes
                actual.pointee = UInt32(bytes)
                return noErr
            }, nil, { $0.assumingMemoryBound(to: Reader.self).pointee.size }, nil, 0, &file)
            guard status == noErr, let file else { return nil }
            defer { AudioFileClose(file) }
            guard let tags = property(kAudioFilePropertyInfoDictionary, in: file) as? [String: Any] else { return nil }
            return thumbnail(tags, for: track) {
                if let image = property(kAudioFilePropertyAlbumArtwork, in: file) as? Data, !image.isEmpty {
                    return image
                }
                return id3Artwork(in: file)
            }
        }
    }

    private struct Reader {
        let fd: Int32
        let size: Int64
        var remaining = MusicArtwork.inputLimit * 3
    }

    // Both properties return retained CF objects. Do not read any samples.
    private static func property(_ id: AudioFilePropertyID, in file: AudioFileID) -> AnyObject? {
        var value: Unmanaged<AnyObject>?
        var size = UInt32(MemoryLayout.size(ofValue: value))
        guard !Task.isCancelled, AudioFileGetProperty(file, id, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue()
    }

    // Some MP3 readers expose a tagged picture only via the raw ID3 property.
    // Limit the complete tag before allocation, then let AudioToolbox decode
    // the frame sizes, text encodings and optional frame headers.
    private static func id3Artwork(in file: AudioFileID) -> Data? {
        var count: UInt32 = 0
        guard !Task.isCancelled, AudioFileGetPropertyInfo(file, kAudioFilePropertyID3Tag, &count, nil) == noErr,
              (10...MusicArtwork.inputLimit).contains(Int(count)) else { return nil }
        var tag = Data(count: Int(count))
        let status = tag.withUnsafeMutableBytes {
            AudioFileGetProperty(file, kAudioFilePropertyID3Tag, &count, $0.baseAddress!)
        }
        guard status == noErr, Int(count) == tag.count else { return nil }
        return id3Artwork(tag)
    }

    static func id3Artwork(_ tag: Data) -> Data? {
        guard !Task.isCancelled, (10...MusicArtwork.inputLimit).contains(tag.count),
              tag.starts(with: "ID3".utf8) else { return nil }
        var dictionary: Unmanaged<CFDictionary>?
        var size = UInt32(MemoryLayout.size(ofValue: dictionary))
        let status = tag.withUnsafeBytes {
            AudioFormatGetProperty(kAudioFormatProperty_ID3TagToDictionary, UInt32(tag.count),
                                   $0.baseAddress, &size, &dictionary)
        }
        guard status == noErr, let frames = dictionary?.takeRetainedValue() as? [String: Any],
              let pictures = frames["APIC"] as? [String: [String: Any]], !Task.isCancelled else { return nil }
        // MIME "-->" contains a URL, never an image. Avoid icons, back covers
        // and artist portraits. Accept an unspecified image only on its own.
        for picture in pictures.values {
            guard let kind = picture["picturetype"] as? String,
                  kind == "Cover (front)" || (kind == "Other" && pictures.count == 1),
                  let mime = (picture["MIME"] as? String)?.lowercased(),
                  let data = picture["data"] as? Data, data.count <= MusicArtwork.inputLimit else { continue }
            if mime == "image/png", data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) { return data }
            if ["image/jpeg", "image/jpg"].contains(mime), data.starts(with: [255, 216, 255]) { return data }
        }
        return nil
    }

    static func thumbnail(_ tags: [String: Any], for track: AppleMusicTrack, artwork: () -> Data?) -> Data? {
        func field(_ key: String) -> String? {
            (tags[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard field(kAFInfoDictionary_Title) == track.title, !track.title.isEmpty,
              track.album != nil || !track.artist.isEmpty else { return nil }
        if let album = track.album, field(kAFInfoDictionary_Album) != album { return nil }
        if !track.artist.isEmpty, field(kAFInfoDictionary_Artist) != track.artist { return nil }
        guard !Task.isCancelled, let data = artwork() else { return nil }
        return MusicArtwork.thumbnail(data)
    }
}
