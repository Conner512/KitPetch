import AppKit
import CryptoKit
import SwiftUI

/// A drag owns its input even if the preview closes while the receiver reads.
final class PreviewAttachment: Sendable {
    let url: URL
    // Hold the file, not the full-size PNG buffer, for deferred readers.
    private final class Lease: Sendable {
        let recording: RecordingScratch?
        let directory: URL?
        init(recording: RecordingScratch? = nil, directory: URL? = nil) {
            self.recording = recording
            self.directory = directory
        }
        deinit { if let directory { try? FileManager.default.removeItem(at: directory) } }
    }

    private let lease: Lease?
    private let inlinePNG: Data?

    /// Reuse a completed auto-save only if it still contains what we wrote.
    /// A new file at an old path must never replace the displayed screenshot.
    struct SavedImage {
        let url: URL
        private let digest: SHA256.Digest
        private let size: Int

        init(_ url: URL, contents: Data) {
            self.url = url
            self.size = contents.count
            self.digest = SHA256.hash(data: contents)
        }

        var current: URL? {
            guard let values = try? FileManager.default.attributesOfItem(atPath: url.path),
                  values[.type] as? FileAttributeType == .typeRegular, values[.size] as? Int == size,
                  let data = try? Data(contentsOf: url, options: .mappedIfSafe),
                  SHA256.hash(data: data) == digest else { return nil }
            return url
        }
    }

    init?(recording: RecordingScratch) {
        guard FileManager.default.isReadableFile(atPath: recording.url.path) else { return nil }
        self.url = recording.url
        // A restored preview borrows an existing user or history file. In
        // particular, never write a drag receipt beside one of those files.
        self.lease = recording.isBorrowed ? nil : Lease(recording: recording)
        self.inlinePNG = nil
    }

    init?(png: Data, saved: SavedImage? = nil, base: URL = FileManager.default.temporaryDirectory) {
        guard !png.isEmpty else { return nil }
        if let existing = saved?.current {
            url = existing
            lease = nil
            inlinePNG = png
            return
        }
        let directory = base.appendingPathComponent("KitPetch-Drag-" + UUID().uuidString, isDirectory: true)
        let url = directory.appendingPathComponent("KitPetch-\(UUID().uuidString.prefix(8)).png")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            do { try png.write(to: url, options: .withoutOverwriting) }
            catch { try? FileManager.default.removeItem(at: directory); return nil }
        } catch { return nil }
        self.url = url
        lease = Lease(directory: directory)
        inlinePNG = png
    }

    /// Offer one item, with the file URL first for attachment targets, while
    /// preserving inline PNG drops in image editors.
    func pasteboardItem() -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setString(url.absoluteString, forType: .fileURL)
        if let inlinePNG { item.setData(inlinePNG, forType: .png) }
        return item
    }

    private static let receipt = ".kitpetch-drop"
    static let graceSeconds: TimeInterval = 600

    /// The drag manager can still be unwinding a failed drop after endedAt.
    /// Keep just the file and source alive briefly, without a delivery receipt.
    @MainActor
    fileprivate func deferRejectionCleanup(source: PreviewDragSource) {
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(300)) { [lease] in
            withExtendedLifetime((lease, source)) {}
        }
    }

    func finish(_ operation: NSDragOperation, grace: Duration = .seconds(PreviewAttachment.graceSeconds)) {
        guard !operation.isEmpty, let lease else { return }
        // Only mark our own temporary files. The receiver may defer opening
        // the URL until after the card closes or the app restarts for an update.
        let receipt = url.deletingLastPathComponent().appendingPathComponent(Self.receipt)
        try? Data(url.lastPathComponent.utf8).write(to: receipt, options: .atomic)
        Task { [lease] in
            try? await Task.sleep(for: grace)
            withExtendedLifetime(lease) {}
        }
    }

    static func recoverPreviousDrops() {
        let launch = Date()
        Task.detached(priority: .background) {
            let base = FileManager.default.temporaryDirectory
            if reap(in: base, before: launch, now: launch) {
                try? await Task.sleep(for: .seconds(graceSeconds))
                _ = reap(in: base, before: launch, now: Date())
            }
        }
    }

    /// Ignore active sessions, untouched recording drafts, externally saved
    /// files and symbolic links. Never recursively remove a recovered folder.
    static func reap(in base: URL, before launch: Date, now: Date) -> Bool {
        let files = FileManager.default
        guard let entries = try? files.contentsOfDirectory(atPath: base.path) else { return false }
        var pending = false
        for name in entries {
            let still = name.hasPrefix("KitPetch-Drag-")
            let prefix = still ? "KitPetch-Drag-" : "KitPetch-Draft-"
            guard name.hasPrefix(prefix), UUID(uuidString: String(name.dropFirst(prefix.count))) != nil else { continue }
            let folder = base.appendingPathComponent(name, isDirectory: true)
            let marker = folder.appendingPathComponent(receipt)
            guard let meta = try? files.attributesOfItem(atPath: folder.path),
                  meta[.type] as? FileAttributeType == .typeDirectory,
                  meta[.ownerAccountID] as? Int == Int(getuid()),
                  let receiptInfo = try? files.attributesOfItem(atPath: marker.path),
                  receiptInfo[.type] as? FileAttributeType == .typeRegular,
                  let length = receiptInfo[.size] as? Int, (1...64).contains(length),
                  let date = receiptInfo[.modificationDate] as? Date, date < launch else { continue }
            if now.timeIntervalSince(date) < graceSeconds { pending = true; continue }
            guard let leaf = try? String(contentsOf: marker, encoding: .utf8),
                  still ? leaf.range(of: #"^KitPetch-[A-F0-9]{8}\.png$"#, options: .regularExpression) != nil
                        : ["Capture.mov", "Capture.mp4", "Capture.gif"].contains(leaf) else { continue }
            let media = folder.appendingPathComponent(leaf)
            guard let attributes = try? files.attributesOfItem(atPath: media.path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  let modified = attributes[.modificationDate] as? Date, modified <= date else { continue }
            if unlink(media.path) == 0 {
                _ = unlink(marker.path)
                _ = rmdir(folder.path)
            }
        }
        return pending
    }

}

/// AppKit may finish an old drag after a view has been replaced or a new
/// gesture has already begun. Each gesture owns its own immutable callback.
@MainActor
final class PreviewDragSource: NSObject, NSDraggingSource {
    private(set) var attachment: PreviewAttachment?
    private let ended: (PreviewDragSource) -> Void
    private var recovery: Task<Void, Never>?

    init(_ attachment: PreviewAttachment, ended: @escaping (PreviewDragSource) -> Void) {
        self.attachment = attachment
        self.ended = ended
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }
    func ignoreModifierKeys(for session: NSDraggingSession) -> Bool { true }
    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        sessionEnded(operation)
    }

    func sessionEnded(_ operation: NSDragOperation) {
        if operation.isEmpty { attachment?.deferRejectionCleanup(source: self) }
        finish(operation)
    }

    func finish(_ operation: NSDragOperation, grace: Duration = .seconds(PreviewAttachment.graceSeconds)) {
        guard let attachment else { return }
        self.attachment = nil
        recovery?.cancel()
        recovery = nil
        attachment.finish(operation, grace: grace)
        ended(self)
    }

    // If AppKit never delivers endedAt, release the preview timer once the
    // button is up. A receiver may already be reading the URL, so keep it
    // available for the normal grace period on an ambiguous completion.
    func recoverAfterMouseUp(interval: Duration = .milliseconds(350),
                             isPressed: @escaping @MainActor () -> Bool = { NSEvent.pressedMouseButtons & 1 != 0 }) {
        guard attachment != nil, recovery == nil else { return }
        recovery = Task { [weak self] in
            repeat {
                do { try await Task.sleep(for: interval) } catch { return }
                guard self != nil, !Task.isCancelled else { return }
            } while isPressed()
            self?.finish(.copy)
        }
    }
}

/// An offscreen preview can exercise the same session setup without a
/// connection to the system drag pasteboard.
@MainActor
protocol PreviewDragSession: AnyObject {
    var animatesToStartingPositionsOnCancelOrFail: Bool { get set }
}

extension NSDraggingSession: PreviewDragSession {}

/// A press becomes exactly one click or one native drag. SwiftUI buttons
/// for the surrounding toolbar remain above this surface in the view tree.
struct PreviewDragSurface: NSViewRepresentable {
    let image: NSImage
    let click: () -> Void
    let begin: () -> PreviewDragSource?

    func makeNSView(context: Context) -> Surface { Surface(self) }
    func updateNSView(_ view: Surface, context: Context) { view.content = self }
    static func dismantleNSView(_ view: Surface, coordinator: ()) { view.reset() }

    class Surface: NSView {
        var content: PreviewDragSurface
        private var down: NSEvent?
        private weak var lastSource: PreviewDragSource?

        init(_ content: PreviewDragSurface) {
            self.content = content
            super.init(frame: .zero)
            setAccessibilityElement(false)
        }
        required init?(coder: NSCoder) { nil }
        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) {
            // A new physical press always supersedes the previous gesture.
            reset()
            down = event
        }
        func reset() {
            down = nil
            lastSource?.finish(.copy)
            lastSource = nil
        }
        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow == nil { reset() }
            super.viewWillMove(toWindow: newWindow)
        }
        override func mouseUp(with event: NSEvent) {
            guard down != nil else { return }
            down = nil
            if bounds.contains(convert(event.locationInWindow, from: nil)) { content.click() }
        }
        override func mouseDragged(with event: NSEvent) {
            let location = event.locationInWindow
            guard let press = down else { return }
            let start = press.locationInWindow
            guard hypot(start.x - location.x, start.y - location.y) >= 4 else { return }
            down = nil
            guard let source = content.begin(), let attachment = source.attachment else { return }
            lastSource = source
            let item = NSDraggingItem(pasteboardWriter: attachment.pasteboardItem())
            let size = content.image.size
            let scale = min(1, bounds.width / max(1, size.width), bounds.height / max(1, size.height))
            let frame = CGRect(x: bounds.midX - size.width * scale / 2, y: bounds.midY - size.height * scale / 2,
                               width: size.width * scale, height: size.height * scale)
            item.setDraggingFrame(frame, contents: content.image)
            // Movement only crosses the threshold. AppKit needs the initiating
            // mouse-down, and the original thumbnail never leaves the panel.
            guard let session = makeSession(with: item, press: press, source: source) else {
                source.finish([])
                return
            }
            session.animatesToStartingPositionsOnCancelOrFail = false
            source.recoverAfterMouseUp()
        }

        func makeSession(with item: NSDraggingItem, press: NSEvent,
                         source: PreviewDragSource) -> (any PreviewDragSession)? {
            guard window != nil else { return nil }
            return beginDraggingSession(with: [item], event: press, source: source)
        }
    }
}
