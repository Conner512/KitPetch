import CoreGraphics
import Darwin
import Foundation
import ImageIO

/// The pixels are immutable. Moving a layer or saving an undo state only
/// copies the reference, and never needs to reopen the user's file.
struct EditorPhoto: Equatable, Sendable {
    let pixels: CGImage
    var pixelCount: Int { pixels.width * pixels.height }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.pixels === rhs.pixels }

    enum ReadError: LocalizedError {
        case inaccessible, invalid, tooLarge

        var errorDescription: String? {
            switch self {
            case .inaccessible: "无法读取图片，请确认文件在本机且有权访问。"
            case .invalid: "无法解码图片，请检查文件格式和内容。"
            case .tooLarge: "图片过大，请选择不超过 128 MiB、4800 万像素且单边不超过 32768 像素的图片。"
            }
        }
    }

    private static let byteLimit = 128 * 1_024 * 1_024

    static func localURL(_ url: URL) -> URL? {
        guard let file = FileReferences.parse(url.absoluteString), !file.hasDirectoryPath,
              isLocalPath(file.path) else { return nil }
        return file
    }

    static func read(_ url: URL) throws -> Self {
        guard let file = localURL(url) else { throw ReadError.inaccessible }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return try read(localData(from: file))
    }

    // Reject network mounts from the cached mount list before probing the file.
    private static func isLocalPath(_ path: String) -> Bool {
        let lower = path.lowercased()
        guard !lower.hasPrefix("/net/"), !lower.hasPrefix("/network/"),
              !lower.hasPrefix("/.file/"), !lower.contains("//") else { return false }
        var mounts: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&mounts, MNT_NOWAIT)
        guard count > 0, let mounts else { return false }
        defer { free(mounts) }
        for mount in UnsafeBufferPointer(start: mounts, count: Int(count)) where mount.f_flags & UInt32(MNT_LOCAL) == 0 {
            let prefix = withUnsafeBytes(of: mount.f_mntonname) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self).lowercased()
            }
            if lower == prefix || lower.hasPrefix(prefix + "/") { return false }
        }
        return true
    }

    static func localData(from url: URL, limit: Int = byteLimit) throws -> Data {
        // Do not materialize a cloud placeholder, even if the file changes
        // after inspection. Restore this thread's policy before decoding.
        let type = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let previous = getiopolicy_np(type, IOPOL_SCOPE_THREAD)
        guard previous >= 0,
              setiopolicy_np(type, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0 else {
            throw ReadError.inaccessible
        }
        defer { _ = setiopolicy_np(type, IOPOL_SCOPE_THREAD, previous) }
        // macOS exposes its temporary directories through /var and /tmp.
        let path = url.path
        let direct = path.hasPrefix("/var/") || path.hasPrefix("/tmp/") ? "/private" + path : path
        let fd = open(direct, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw ReadError.inaccessible }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_flags & UInt32(SF_DATALESS) == 0,
              let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .volumeIsLocalKey,
                    .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey]),
              values.isRegularFile == true, values.volumeIsLocal == true,
              values.isUbiquitousItem != true || values.ubiquitousItemDownloadingStatus == .current ||
                  values.ubiquitousItemDownloadingStatus == .downloaded else { throw ReadError.inaccessible }
        guard info.st_size > 0 else { throw ReadError.invalid }
        guard info.st_size <= limit else { throw ReadError.tooLarge }
        let size = Int(info.st_size)
        // Bound even a file that grows or is replaced during the read.
        guard let data = try? handle.read(upToCount: size + 1), data.count == size else {
            throw ReadError.inaccessible
        }
        return data
    }

    static func read(_ data: Data) throws -> Self {
        guard data.count <= byteLimit else { throw ReadError.tooLarge }
        guard !data.isEmpty, let source = CGImageSourceCreateWithData(data as CFData,
            [kCGImageSourceShouldCache: false] as CFDictionary) else { throw ReadError.invalid }
        let index = CGImageSourceGetPrimaryImageIndex(source)
        guard index < CGImageSourceGetCount(source),
              CGImageSourceGetStatusAtIndex(source, index) == .statusComplete,
              let info = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
              let w = info[kCGImagePropertyPixelWidth] as? Int,
              let h = info[kCGImagePropertyPixelHeight] as? Int, w > 0, h > 0 else { throw ReadError.invalid }
        guard w <= 32_768, h <= 32_768, w <= 48_000_000 / h else { throw ReadError.tooLarge }

        // Only use the thumbnail API for EXIF transforms, always at native
        // resolution. An embedded preview can be stale or much smaller.
        let orientation = info[kCGImagePropertyOrientation] as? Int ?? 1
        let image: CGImage?
        var options: [CFString: Any] = [kCGImageSourceShouldCache: true,
                                        kCGImageSourceShouldCacheImmediately: true]
        if (2...8).contains(orientation) {
            options[kCGImageSourceCreateThumbnailFromImageAlways] = true
            options[kCGImageSourceCreateThumbnailWithTransform] = true
            options[kCGImageSourceThumbnailMaxPixelSize] = max(w, h)
            image = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary)
        } else {
            image = CGImageSourceCreateImageAtIndex(source, index, options as CFDictionary)
        }
        guard let image, CGImageSourceGetStatusAtIndex(source, index) == .statusComplete,
              image.width == ((5...8).contains(orientation) ? h : w),
              image.height == ((5...8).contains(orientation) ? w : h) else { throw ReadError.invalid }
        return Self(pixels: image)
    }

    func fitted(in crop: CGRect, index: Int = 0) -> CGRect {
        guard !crop.isEmpty, !crop.isInfinite else { return .zero }
        let w = CGFloat(pixels.width), h = CGFloat(pixels.height)
        let scale = min(1, 0.6 * crop.width / w, 0.6 * crop.height / h)
        let width = w * scale, height = h * scale
        // Stagger a batch so each layer can be found before repositioning.
        let offsets: [(CGFloat, CGFloat)] = [(0, 0), (1, -1), (-1, 1), (1, 1), (-1, -1),
                                             (1, 0), (0, 1), (-1, 0), (0, -1),
                                             (2, 0), (0, 2), (-2, 0), (0, -2)]
        let (dx, dy) = offsets[max(0, index) % offsets.count]
        let step = min(32, crop.width * 0.09, crop.height * 0.09)
        let x = (crop.midX - width / 2 + step * dx).rounded()
        let y = (crop.midY - height / 2 + step * dy).rounded()
        return CGRect(x: min(crop.maxX - width, max(crop.minX, x)),
                      y: min(crop.maxY - height, max(crop.minY, y)), width: width, height: height)
    }

    /// Handle order is lower left, upper right, upper left, lower right.
    /// Project the drag onto the diagonal to keep the opposite corner fixed
    /// without jumping between horizontal and vertical constraints.
    func resized(from rect: CGRect, handle: Int, delta: CGPoint, in crop: CGRect) -> CGRect {
        guard (0...3).contains(handle), !rect.isEmpty, !crop.isEmpty,
              delta.x.isFinite, delta.y.isFinite, delta != .zero else { return rect }
        let right = handle == 1 || handle == 3
        let top = handle == 1 || handle == 2
        let anchorX = right ? rect.minX : rect.maxX
        let anchorY = top ? rect.minY : rect.maxY
        let w = CGFloat(pixels.width), h = CGFloat(pixels.height)
        let maxWidth = right ? crop.maxX - anchorX : anchorX - crop.minX
        let maxHeight = top ? crop.maxY - anchorY : anchorY - crop.minY
        let limit = min(maxWidth / w, maxHeight / h)
        guard limit > 0 else { return rect }
        let x = rect.width + (right ? delta.x : -delta.x)
        let y = rect.height + (top ? delta.y : -delta.y)
        let projected = (x * w + y * h) / (w * w + h * h)
        let minimum = min(rect.width / w, 8 / max(w, h))
        let scale = min(limit, max(minimum, projected))
        return CGRect(x: right ? anchorX : anchorX - w * scale,
                      y: top ? anchorY : anchorY - h * scale, width: w * scale, height: h * scale)
    }
}
