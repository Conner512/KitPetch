import Darwin
import Foundation
import ImageIO

/// An app identifier or a filename on the pasteboard is not permission to
/// open arbitrary files. This path is only for single, local screenshot
/// handoffs in narrow, recognized temporary directories.
enum ClipboardScreenshot {
    static func isStill(_ url: URL) -> Bool {
        !url.hasDirectoryPath &&
            ["png", "jpg", "jpeg", "tiff", "tif", "heic", "heif", "webp"].contains(url.pathExtension.lowercased())
    }

    static func isStill(_ source: CGImageSource) -> Bool {
        guard let type = CGImageSourceGetType(source) as String?,
              ["public.png", "public.jpeg", "public.tiff", "public.heic", "public.heif", "org.webmproject.webp"].contains(type)
        else { return false }
        return CGImageSourceGetCount(source) == 1 && CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete
    }

    private static func directPath(_ url: URL) -> String {
        let path = url.path
        return path.hasPrefix("/var/") || path.hasPrefix("/tmp/") ? "/private" + path : path
    }

    static func read(_ url: URL, limit: Int) -> Data? {
        guard !Task.isCancelled, limit > 0, limit < Int.max, isStill(url),
              let file = EditorPhoto.localURL(url), let directory = ClipboardSource.screenshotDirectory(file),
              directPath(file).hasPrefix(directPath(directory) + "/") else { return nil }

        let policy = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let previous = getiopolicy_np(policy, IOPOL_SCOPE_THREAD)
        guard previous >= 0,
              setiopolicy_np(policy, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0 else { return nil }
        defer { _ = setiopolicy_np(policy, IOPOL_SCOPE_THREAD, previous) }
        // Check and read the same descriptor. Reject symlinks at every
        // level, pipes, hard links, foreign files and remote mounts.
        let fd = open(directPath(file), O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        var volume = statfs()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_nlink == 1, info.st_flags & UInt32(SF_DATALESS) == 0,
              info.st_size > 0, info.st_size <= limit,
              fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else { return nil }
        guard let data = try? handle.read(upToCount: Int(info.st_size) + 1), data.count == info.st_size,
              !Task.isCancelled else { return nil }
        return data
    }
}
