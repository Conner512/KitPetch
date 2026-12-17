import Darwin
import Foundation

/// Only KitPetch's own recordings have entries in the ownership ledger. The
/// clipboard payload is still a normal file URL. Never unlink a payload URL.
struct ManagedRecording {
    let name: String
    let size: Int
    let inode: Int

    static let exported = Self(name: "", size: 0, inode: 0)
    private static let formats = ["gif", "mp4", "mov"]
    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC
    enum Failure: Error { case inaccessible, tooLarge }

    static func create(from source: URL, in folder: URL, at date: Date,
                       limit: Int, saved: Bool) throws -> Self {
        let ext = source.pathExtension.lowercased()
        guard FileReferences.parse(source.absoluteString) != nil, formats.contains(ext) else {
            throw Failure.inaccessible
        }
        let input = open(source.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard input >= 0 else { throw Failure.inaccessible }
        defer { close(input) }
        var info = stat()
        guard fstat(input, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0 else {
            throw Failure.inaccessible
        }
        if saved { return .exported }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let name = "KitPetch \(formatter.string(from: date)) \(UUID().uuidString.prefix(8)).\(ext)"
        guard let payload = FileReferences.encode([folder.appendingPathComponent(name, isDirectory: false)]),
              info.st_size <= limit - payload.count else { throw Failure.tooLarge }

        guard mkdir(folder.path, 0o700) == 0 || errno == EEXIST else { throw Failure.inaccessible }
        let directory = open(folder.path, directoryFlags)
        guard directory >= 0 else { throw Failure.inaccessible }
        defer { close(directory) }
        guard fchmod(directory, 0o700) == 0 else { throw Failure.inaccessible }
        var url = folder
        var policy = URLResourceValues()
        policy.isExcludedFromBackup = true
        try? url.setResourceValues(policy)

        // APFS copy-on-write keeps the working file independent of clipboard
        // lifetime. Across volumes, copy by descriptor without loading a movie.
        let cloned = fclonefileat(input, directory, name, 0) == 0
        let output = cloned
            ? openat(directory, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            : openat(directory, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else {
            if cloned { unlinkat(directory, name, 0) }
            throw Failure.inaccessible
        }
        defer { close(output) }
        var copy = stat()
        guard fchmod(output, 0o600) == 0,
              cloned || fcopyfile(input, output, nil, copyfile_flags_t(COPYFILE_DATA)) == 0,
              fstat(output, &copy) == 0, copy.st_size == info.st_size else {
            unlinkat(directory, name, 0)
            throw Failure.inaccessible
        }
        return Self(name: name, size: Int(copy.st_size), inode: Int(truncatingIfNeeded: copy.st_ino))
    }

    /// A directory link, path traversal, or user file replacing a former
    /// recording must never become a thumbnail source or a cleanup target.
    private func matches(in directory: Int32) throws -> Bool {
        guard size > 0, name.hasPrefix("KitPetch "), !name.contains("/"), !name.utf8.contains(0) else { return false }
        var info = stat()
        guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return false }
            throw Failure.inaccessible
        }
        return info.st_mode & S_IFMT == S_IFREG && Int(truncatingIfNeeded: info.st_ino) == inode && info.st_size == size
    }

    func verifiedURL(in folder: URL) -> URL? {
        guard size > 0 else { return nil }
        let directory = open(folder.path, Self.directoryFlags)
        guard directory >= 0 else { return nil }
        defer { close(directory) }
        guard (try? matches(in: directory)) == true else { return nil }
        return folder.appendingPathComponent(name, isDirectory: false)
    }

    func remove(in folder: URL) throws {
        guard size > 0 else { return }
        let directory = open(folder.path, Self.directoryFlags)
        guard directory >= 0 else {
            if errno == ENOENT { return }
            throw Failure.inaccessible
        }
        defer { close(directory) }
        guard try matches(in: directory) else { return }
        guard unlinkat(directory, name, 0) == 0 || errno == ENOENT else { throw Failure.inaccessible }
    }
}
