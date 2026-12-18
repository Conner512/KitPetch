import AppKit
import UniformTypeIdentifiers

/// Start the representation request inside performDrop, before the drag
/// ends. The caller may already have closed the clipboard by the time the
/// deferred PNG arrives. Only the bytes, not the source panel, are needed.
struct ComparisonImageDrop {
    // Match explicit identifiers first. Some Launch Services contexts report
    // no generic public.image conformance, even for system PNG/TIFF types.
    static let accepted: [UTType] = [.fileURL, .png, .tiff, .jpeg, .heic, .heif, .webP, .gif, .bmp, .image]
    private let file: Bool
    private let bytes: AsyncStream<Data>
    private let finish: AsyncStream<Data>.Continuation
    private let request: Progress

    @MainActor init?(_ provider: NSItemProvider) {
        // A file can also advertise a generic TIFF icon. Read the original
        // file only. An inaccessible file must not import that icon instead.
        let identifiers = provider.registeredTypeIdentifiers
        let preferred = Self.accepted.first { identifiers.contains($0.identifier) }
        guard let type = preferred?.identifier ?? identifiers.first(where: {
            UTType($0)?.conforms(to: .image) == true
        }) else { return nil }
        file = type == UTType.fileURL.identifier
        let (stream, sink) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(1))
        bytes = stream
        finish = sink
        request = provider.loadDataRepresentation(forTypeIdentifier: type) { data, error in
            if error == nil, let data { sink.yield(data) }
            sink.finish()
        }
    }

    /// No database insert, URL fetch or thumbnail decoding. Reuse the image
    /// editor's local-file, source-byte, dimensions and orientation checks.
    func read(timeout: Duration = .seconds(12)) async throws -> CGImage {
        let timer = Task { [finish] in
            try await Task.sleep(for: timeout)
            finish.finish()
        }
        defer { timer.cancel() }
        var iterator = bytes.makeAsyncIterator()
        guard let data = await iterator.next() else {
            request.cancel()
            throw EditorPhoto.ReadError.inaccessible
        }
        try Task.checkCancellation()
        if file {
            guard data.count <= FileReferences.maxBytes, let raw = String(data: data, encoding: .utf8),
                  let url = FileReferences.parse(raw) else { throw EditorPhoto.ReadError.inaccessible }
            return try EditorPhoto.read(url).pixels
        }
        return try EditorPhoto.read(data).pixels
    }
}
