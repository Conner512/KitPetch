import AppKit
import ImageIO
import UniformTypeIdentifiers

/// Clipboard, history, and drag sessions always keep the original PNG.
enum StillFormat: String, CaseIterable, Codable {
    case png, jpeg, heic, tiff

    var title: String { rawValue.uppercased() }
    var fileExtension: String { self == .jpeg ? "jpg" : rawValue }
    var contentType: UTType {
        switch self {
        case .png: return .png
        case .jpeg: return .jpeg
        case .heic: return .heic
        case .tiff: return .tiff
        }
    }

    func matches(_ ext: String) -> Bool {
        let ext = ext.lowercased()
        return ext == fileExtension || (self == .jpeg && ext == "jpeg") || (self == .tiff && ext == "tif")
    }

    func filename(_ name: String) -> String {
        let path = name as NSString
        let stem = Self.allCases.contains { $0.matches(path.pathExtension) }
            ? path.deletingPathExtension : name
        return stem + "." + fileExtension
    }

    /// Keep the true backing pixels even for an odd number of Retina pixels
    /// (fractional point sizes can make AppKit rasterize a new 1× image).
    static func pixels(of image: NSImage) -> CGImage? {
        if let rep = image.representations.compactMap({ $0 as? NSBitmapImageRep })
            .max(by: { $0.pixelsWide < $1.pixelsWide }), let cg = rep.cgImage {
            return cg
        }
        var rect = NSRect(origin: .zero, size: image.size)
        return image.cgImage(forProposedRect: &rect, context: nil, hints: nil)
    }

    static func image(_ pixels: CGImage, logicalSize: CGSize) -> NSImage {
        let rep = NSBitmapImageRep(cgImage: pixels)
        rep.size = logicalSize
        let image = NSImage(size: logicalSize)
        image.addRepresentation(rep)
        return image
    }

    static func losslessPNG(from image: NSImage) -> Data? {
        guard let cg = pixels(of: image) else { return nil }
        let dpi = CGSize(width: CGFloat(cg.width) * 72 / image.size.width,
                         height: CGFloat(cg.height) * 72 / image.size.height)
        return pngData(cg, dpi: dpi)
    }

    /// Encode backing pixels directly. A point size belongs in the density
    /// metadata, never in a resized bitmap. ImageIO embeds the CGImage's own
    /// profile and preserves its alpha without compositing against a background.
    static func pngData(_ pixels: CGImage, dpi: CGSize?) -> Data? {
        let data = NSMutableData()
        guard let output = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
        else { return nil }
        var options: [CFString: Any] = [:]
        if let dpi, dpi.width.isFinite, dpi.height.isFinite, dpi.width > 0, dpi.height > 0 {
            options[kCGImagePropertyDPIWidth] = dpi.width
            options[kCGImagePropertyDPIHeight] = dpi.height
        }
        CGImageDestinationAddImage(output, pixels, options as CFDictionary)
        guard CGImageDestinationFinalize(output), data.length > 0 else { return nil }
        return data as Data
    }

    /// Only flattened pixels and their density are exported. Never carry an
    /// original thumbnail, EXIF or other metadata across a redaction.
    func encoded(fromPNG png: Data) -> Data? {
        try? encoded(fromPNG: png, maximumBytes: nil)
    }

    /// Decode once. Each quality trial starts with the same flattened pixels,
    /// not the previous trial's compressed result.
    func encoded(fromPNG png: Data, maximumBytes: Int?) throws -> Data {
        guard let source = CGImageSourceCreateWithData(png as CFData, nil),
              CGImageSourceGetType(source) as String? == UTType.png.identifier else { throw StillExportError.codec(self) }
        if self == .png {
            if let maximumBytes, png.count > maximumBytes { throw StillExportError.tooLarge(self, maximumBytes) }
            return png
        }
        guard let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw StillExportError.codec(self) }
        let density = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        func attempt(_ quality: Double) throws -> Data {
            try autoreleasepool {
                guard let data = encode(image, density: density, quality: quality) else { throw StillExportError.codec(self) }
                return data
            }
        }
        guard let maximumBytes else { return try attempt(1) }
        if let fullQuality = try fitting(maximumBytes, attempt: attempt) { return fullQuality }
        throw StillExportError.tooLarge(self, maximumBytes)
    }

    private func fitting(_ limit: Int, attempt: (Double) throws -> Data) throws -> Data? {
        func fit(_ quality: Double) throws -> Data? {
            let data = try attempt(quality)
            return data.count <= limit ? data : nil
        }
        if let original = try fit(1) { return original }
        guard self == .jpeg || self == .heic else { return nil }
        // Stay at full resolution and stop before text becomes too degraded.
        // File size is not strictly monotonic, so retain only measured fits.
        var low = 0.75, high = 1.0
        guard var best = try fit(low) else { return nil }
        for _ in 0..<5 {
            let quality = (high + low) / 2
            if let candidate = try fit(quality) {
                best = candidate
                low = quality
            } else {
                high = quality
            }
        }
        return best
    }

    /// A flattened long capture already has an immutable raster. Reuse it
    /// for auto-save rather than decoding its full-size clipboard PNG again.
    func encoded(fromPixels image: CGImage, dpi: CGSize) -> Data? {
        if self == .png { return Self.pngData(image, dpi: dpi) }
        return encode(image, density: [kCGImagePropertyDPIWidth: dpi.width,
                                       kCGImagePropertyDPIHeight: dpi.height], quality: 1)
    }

    private func encode(_ image: CGImage, density: [CFString: Any]?, quality: Double) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, contentType.identifier as CFString, 1, nil)
        else { return nil }
        var options: [CFString: Any] = [
            kCGImagePropertyDPIWidth: density?[kCGImagePropertyDPIWidth],
            kCGImagePropertyDPIHeight: density?[kCGImagePropertyDPIHeight]
        ].compactMapValues { $0 }
        switch self {
        case .jpeg, .heic:
            // At 0.97 ImageIO's JPEG encoder still subsamples chroma. A
            // one-pixel coloured stroke then bleeds into adjacent glyphs.
            options[kCGImageDestinationLossyCompressionQuality] = quality
            if self == .jpeg { options[kCGImageDestinationBackgroundColor] = CGColor(gray: 1, alpha: 1) }
        case .tiff:
            options[kCGImagePropertyTIFFDictionary] = [kCGImagePropertyTIFFCompression: 5] // LZW
        case .png: break
        }
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination), output.length > 0 else { return nil }
        return output as Data
    }
}

@MainActor
protocol StillSavePanel: AnyObject {
    var accessoryView: NSView? { get set }
    var allowedContentTypes: [UTType] { get set }
    var nameFieldStringValue: String { get set }
}

extension NSSavePanel: StillSavePanel {}

/// Set the extension before confirmation so Finder checks replacement of
/// exactly the same path that will be written.
@MainActor
final class StillFormatPicker: NSObject {
    private weak var panel: StillSavePanel?
    private(set) var format: StillFormat
    private let limit = NSComboBox()

    var maximumBytes: Int? {
        get throws { try StillExportLimit.bytes(limit.stringValue) }
    }

    init(panel: StillSavePanel, format: StillFormat) {
        self.panel = panel
        self.format = format
        super.init()
        let picker = NSPopUpButton(frame: .zero, pullsDown: false)
        picker.addItems(withTitles: StillFormat.allCases.map(\.title))
        picker.selectItem(withTitle: format.title)
        picker.target = self
        picker.action = #selector(selectFormat(_:))
        picker.widthAnchor.constraint(greaterThanOrEqualToConstant: 132).isActive = true
        picker.setAccessibilityLabel("图片格式")
        limit.addItems(withObjectValues: ["不限", "1", "2", "5", "10", "20"])
        limit.placeholderString = "不限"
        limit.completes = false
        limit.numberOfVisibleItems = 6
        limit.widthAnchor.constraint(equalToConstant: 100).isActive = true
        limit.setAccessibilityLabel("体积上限，单位 MB")
        limit.toolTip = "可输入数值，留空不限。限制体积时另存副本，保持原始像素尺寸。JPEG 和 HEIC 可自动调整质量。"
        let row = NSStackView(views: [NSTextField(labelWithString: "体积上限"), limit,
                                      NSTextField(labelWithString: "MB"), NSTextField(labelWithString: "图片格式"), picker])
        row.setCustomSpacing(24, after: row.arrangedSubviews[2])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        row.edgeInsets = NSEdgeInsets(top: 6, left: 12, bottom: 8, right: 12)
        row.setFrameSize(row.fittingSize)
        panel.allowedContentTypes = [format.contentType]
        panel.accessoryView = row
    }

    @objc private func selectFormat(_ sender: NSPopUpButton) {
        guard let panel, StillFormat.allCases.indices.contains(sender.indexOfSelectedItem) else { return }
        format = StillFormat.allCases[sender.indexOfSelectedItem]
        let name = format.filename(panel.nameFieldStringValue)
        panel.allowedContentTypes = [format.contentType]
        panel.nameFieldStringValue = name
    }
}
