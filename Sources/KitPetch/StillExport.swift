import Foundation

/// A hand-off to a mail or upload service must satisfy decimal MB limits.
enum StillExportLimit {
    static func bytes(_ input: String) throws -> Int? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "不限" { return nil }
        let number = trimmed.lowercased().hasSuffix("mb")
            ? trimmed.dropLast(2).trimmingCharacters(in: .whitespaces) : trimmed
        let fields = number.replacingOccurrences(of: ",", with: ".").split(separator: ".", omittingEmptySubsequences: false)
        guard fields.count == 1 || fields.count == 2,
              fields.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isASCII && $0.isNumber } }),
              let whole = Int(fields[0]), whole < Int.max / 1_000_000 else { throw StillExportError.invalidLimit }
        var bytes = whole * 1_000_000
        if fields.count == 2 {
            let fraction = fields[1]
            guard fraction.count <= 3, let units = Int(fraction + String(repeating: "0", count: 3 - fraction.count))
            else { throw StillExportError.invalidLimit }
            bytes += units * 1_000
        }
        guard bytes > 0 else { throw StillExportError.invalidLimit }
        return bytes
    }

    static func label(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .decimal)
    }
}

enum StillExportError: LocalizedError {
    case invalidLimit
    case codec(StillFormat)
    case tooLarge(StillFormat, Int)
    case wouldOverwrite
    case verificationFailed

    var errorDescription: String? {
        switch self {
        case .invalidLimit: return "体积上限请输入大于 0 的 MB 数值，最多三位小数。留空表示不限。"
        case .codec(let format): return "无法编码为 \(format.title)，请改用其他图片格式。"
        case .tooLarge(let format, let bytes):
            let advice = format == .png || format == .tiff
                ? "请改用 JPEG、HEIC 或调高上限。" : "请裁剪图片或调高上限。"
            return "在保留原始像素尺寸和可接受画质时，\(format.title) 无法压到 \(StillExportLimit.label(bytes)) 以内。\(advice)"
        case .wouldOverwrite: return "受限导出只保存新副本。此名称已被使用，请更换文件名。"
        case .verificationFailed: return "文件大小校验失败，请检查所选位置和磁盘空间。"
        }
    }
}

struct StillExport {
    let format: StillFormat
    let maximumBytes: Int

    /// Write beside the destination; a failed size check never publishes
    /// an oversize file. Moving also rejects a late collision with a new file.
    func writeCopy(_ data: Data, to url: URL) throws {
        guard !data.isEmpty, data.count <= maximumBytes else { throw StillExportError.verificationFailed }
        let files = FileManager.default
        guard !files.fileExists(atPath: url.path) else { throw StillExportError.wouldOverwrite }
        let staged = url.deletingLastPathComponent().appendingPathComponent(".KitPetch-\(UUID().uuidString).tmp")
        try data.write(to: staged, options: .withoutOverwriting)
        defer { try? files.removeItem(at: staged) }
        func verify(_ file: URL) throws {
            let attributes = try files.attributesOfItem(atPath: file.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  let size = attributes[.size] as? NSNumber,
                  size.intValue == data.count, size.intValue <= maximumBytes
            else { throw StillExportError.verificationFailed }
        }
        try verify(staged)
        try files.moveItem(at: staged, to: url)
        try verify(url)
    }
}
