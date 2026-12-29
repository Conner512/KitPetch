import Darwin
import Foundation

/// Each explicit play request gets its own private, short-lived local file.
/// AVFoundation may reopen the asset after a seek, so handing it a path from
/// the clipboard after a one-time stat check would allow a file swap.
final class HistoryMediaSource: Sendable {
    let url: URL
    private let directory: URL

    private init(directory: URL, url: URL) {
        self.directory = directory
        self.url = url
    }

    deinit {
        unlink(url.path)
        rmdir(directory.path)
    }

    enum Failure: Error { case unavailable, tooLarge, invalid }

    // The mount table is cached. Never stat a remote mount just to determine
    // whether the original file is local. The two OS temporary path aliases
    // are expanded lexically so O_NOFOLLOW_ANY can reject all other links.
    static func localPath(_ url: URL) -> String? {
        guard let parsed = FileReferences.parse(url.absoluteString), !parsed.hasDirectoryPath else { return nil }
        var path = parsed.path
        if path.hasPrefix("/var/") || path.hasPrefix("/tmp/") { path = "/private" + path }
        let folded = path.lowercased()
        guard !["/net/", "/network/", "/automount/", "/home/", "/dev/"].contains(where: folded.hasPrefix),
              !folded.contains("/library/cloudstorage/"), !folded.contains("/library/mobile documents/"),
              !folded.contains("/library/fileprovider/") else { return nil }
        var records: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&records, MNT_NOWAIT)
        guard count > 0, let records else { return nil }
        defer { free(records) }
        var longest = -1
        var local = false
        for index in 0..<Int(count) {
            var record = records[index]
            let mount = withUnsafeBytes(of: &record.f_mntonname) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self).lowercased()
            }
            guard !mount.isEmpty, mount.count > longest,
                  mount == "/" || folded.hasPrefix(mount + "/") || folded == mount else { continue }
            longest = mount.count
            let type = withUnsafeBytes(of: &record.f_fstypename) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }
            local = record.f_flags & UInt32(MNT_LOCAL) != 0 && type != "autofs"
        }
        guard local, !folded.hasPrefix("/volumes/") || longest > "/volumes".count else { return nil }
        return path
    }

    /// Keep the materialization policy thread-local with no suspension points.
    /// The source file is opened only here, never when filtering or rendering.
    static func snapshot(of url: URL, format: RecordingFormat) throws -> HistoryMediaSource {
        try Task.checkCancellation()
        guard let path = localPath(url), url.pathExtension.lowercased() == format.rawValue else {
            throw Failure.unavailable
        }
        let policy = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let previous = getiopolicy_np(policy, IOPOL_SCOPE_THREAD)
        guard previous >= 0,
              setiopolicy_np(policy, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0
        else { throw Failure.unavailable }
        defer { _ = setiopolicy_np(policy, IOPOL_SCOPE_THREAD, previous) }
        let input = open(path, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK | O_NOCTTY)
        guard input >= 0 else { throw Failure.unavailable }
        defer { close(input) }
        var info = stat()
        var volume = statfs()
        guard fstatfs(input, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0,
              fstat(input, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_flags & UInt32(SF_DATALESS) == 0, info.st_size > 0 else { throw Failure.unavailable }

        // Exclude text playlists renamed to .mov/.mp4 before passing anything
        // to a decoder. QuickTime can start with an older atom instead of ftyp.
        var bytes = [UInt8](repeating: 0, count: 12)
        guard pread(input, &bytes, bytes.count, 0) == bytes.count else { throw Failure.invalid }
        if format == .gif {
            guard info.st_size <= 128 * 1024 * 1024 else { throw Failure.tooLarge }
            let width = Int(bytes[6]) + Int(bytes[7]) * 256
            let height = Int(bytes[8]) + Int(bytes[9]) * 256
            guard ["GIF87a", "GIF89a"].contains(String(decoding: bytes.prefix(6), as: UTF8.self)),
                  (1...4096).contains(width), (1...4096).contains(height) else { throw Failure.invalid }
        } else {
            let atom = String(decoding: bytes[4..<8], as: UTF8.self)
            guard ["ftyp", "wide", "free", "mdat", "moov", "skip", "pnot"].contains(atom) else { throw Failure.invalid }
        }
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("KitPetch-Media-" + UUID().uuidString, isDirectory: true)
        guard mkdir(folder.path, 0o700) == 0 else { throw Failure.unavailable }
        let destination = folder.appendingPathComponent("Preview." + format.rawValue, isDirectory: false)
        let source = HistoryMediaSource(directory: folder, url: destination)
        try Task.checkCancellation()
        let cloneable = info.st_flags & UInt32(UF_IMMUTABLE | UF_APPEND | SF_IMMUTABLE | SF_APPEND) == 0
        if cloneable && fclonefileat(input, AT_FDCWD, destination.path, UInt32(CLONE_NOOWNERCOPY)) == 0 {
            guard chmod(destination.path, 0o600) == 0 else { throw Failure.unavailable }
        } else {
            // Cross-volume playback cannot use APFS copy-on-write. Bound
            // temporary space and check cancellation between blocks.
            guard info.st_size <= 512 * 1024 * 1024 else { throw Failure.tooLarge }
            let output = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            guard output >= 0 else { throw Failure.unavailable }
            defer { close(output) }
            let reader = FileHandle(fileDescriptor: input, closeOnDealloc: false)
            let writer = FileHandle(fileDescriptor: output, closeOnDealloc: false)
            var remaining = Int(info.st_size)
            while remaining > 0 {
                try Task.checkCancellation()
                guard let data = try reader.read(upToCount: min(1_048_576, remaining)), !data.isEmpty else {
                    throw Failure.unavailable
                }
                try writer.write(contentsOf: data)
                remaining -= data.count
            }
        }
        try Task.checkCancellation()
        var final = stat()
        guard fstat(input, &final) == 0, final.st_size == info.st_size,
              final.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec,
              final.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec else { throw Failure.unavailable }
        return source
    }
}
