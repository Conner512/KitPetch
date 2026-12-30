import AppKit
import UniformTypeIdentifiers
import Foundation

func require(_ value: Bool, _ what: String, line: Int = #line) {
    if !value {
        print("FAIL [\(line)]", what)
        exit(1)
    }
}

final class FakeBoard: ClipboardBoard {
    var changeCount = 0
    var pasteboardItems: [NSPasteboardItem]?
    var clipboardAccessNote: String?
    var writable = true
    var writes = 0
    var png: Data? { pasteboardItems?.first?.data(forType:.png) }

    func clearContents() -> Int {
        changeCount += 1
        pasteboardItems = nil
        return changeCount
    }
    func writeObjects(_ objects: [NSPasteboardWriting]) -> Bool {
        writes += 1
        guard writable, let items = objects as? [NSPasteboardItem] else { return false }
        changeCount += 1
        pasteboardItems = items
        return true
    }
}

@MainActor final class TestDialog: StillSavePanel {
    var accessoryView: NSView?
    var allowsOtherFileTypes = true
    var isExtensionHidden = true
    static var accept = true
    static var limit: String?
    static var onPresent: (() -> Void)?
    static var calls = 0
    var title = ""
    var nameFieldStringValue = ""
    var directoryURL: URL?
    var canCreateDirectories = false
    var allowedContentTypes: [UTType] = []
    var url: URL? { directoryURL?.appendingPathComponent("synthetic.png") }
    func runModal() -> NSApplication.ModalResponse {
        Self.calls += 1
        if let limit = Self.limit {
            let stack = accessoryView as! NSStackView
            stack.arrangedSubviews.compactMap { $0 as? NSComboBox }.first!.stringValue = limit
        }
        Self.onPresent?()
        return Self.accept ? .OK : .cancel
    }
}

final class FakePanel {
    final class Recent {
        var savedImages = [UUID: PreviewAttachment.SavedImage]()
        func forget(_ reference: ShotReference) { savedImages[reference.sessionID] = nil }
        func remember(_ reference: ShotReference, record: ClipRecord?, saved: PreviewAttachment.SavedImage) {
            savedImages[reference.sessionID] = saved
        }
    }
    let recent = Recent()
    var previewIDs = Set<UUID>()
    var pins = [(UUID, NSImage)]()
    var updates = 0
    var closes = 0
    func pin(_ image: NSImage, id: UUID) { pins.append((id,image)) }
    func updatePins(id: UUID, image: NSImage) {
        updates += 1
        for i in pins.indices where pins[i].0 == id { pins[i].1 = image }
    }
    func closePreview(matching reference: ShotReference? = nil) { closes += 1 }
}
final class FakeEditor { var calls = 0; func close() { calls += 1 } }

@MainActor final class AppController {
    let store: HistoryStore
    let board = FakeBoard()
    let clipboard: ClipboardService
    let panels = FakePanel()
    let editor: FakeEditor? = FakeEditor()
    var editorDirty = true
    var pendingStillExports = 0
    var prefs = Preferences()
    var alerts = 0
    var errors = 0
    var echoed = 0
    func runModal<T>(_ work: () -> T) -> T { work() }
    func inform(_ title: String, _ body: String) { alerts += 1 }
    func toast(_ title: String, warning: Bool = false, reveal file: URL? = nil) { if warning { errors += 1 } }
    init(store: HistoryStore, folder: URL) {
        self.store = store
        self.clipboard = ClipboardService(board: board, foreground: {nil}, destination: {nil})
        prefs.onboarded = true
        prefs.autoCopy = false
        prefs.folder = folder.path
        store.onError = { [weak self] _ in self?.errors += 1 }
        clipboard.onError = { [weak self] _ in self?.errors += 1 }
        clipboard.onNew = { [weak self] _,_ in self?.echoed += 1 }
    }
}

func synthetic() -> NSImage {
    let ctx = CGContext(data:nil,width:128,height:96,bitsPerComponent:8,bytesPerRow:0,
                        space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(red:0,green:1,blue:0,alpha:1)
    ctx.fill(CGRect(x:0,y:0,width:128,height:96))
    ctx.setFillColor(red:1,green:0,blue:0,alpha:1)
    ctx.fill(CGRect(x:48,y:32,width:32,height:32))
    return NSImage(cgImage:ctx.makeImage()!,size:CGSize(width:64,height:48))
}
// A red-only source mirrored to a separate part of the image. All public
// output, history and preview checks must cover both rectangles.
func inset() -> EditorMark {
    let lens = EditorMagnifier(origin: CGPoint(x: 90, y: 32), factor: 2)
    return EditorMark(kind: .magnifier(lens), a: CGPoint(x: 56, y: 40),
                      b: CGPoint(x: 72, y: 56), ink: .blue, weight: 1)
}
// Cross the protected pixels with both new tools before a real submit.
// The original and the inset must still be opaque black after export.
func addHighlights(to doc: inout EditorDocument) {
    doc.put(EditorMark(kind: .highlighter([]), a: CGPoint(x: 5, y: 48), b: CGPoint(x: 88, y: 48),
                       ink: .yellow, weight: 12, highlightOpacity: 0.42))
    doc.put(EditorMark(kind: .highlight, a: CGPoint(x: 48, y: 32), b: CGPoint(x: 84, y: 68),
                       ink: .blue, weight: 1, highlightStyle: .tint))
    doc.put(EditorMark(kind: .highlight, a: .zero, b: CGPoint(x: 86, y: 96), ink: .yellow, weight: 1))
}

func isCovered(_ png: Data?, expected: Bool) -> Bool {
    guard let png, let bitmap = NSBitmapImageRep(data:png),
          let middle = bitmap.colorAt(x:bitmap.pixelsWide/2,y:bitmap.pixelsHigh/2)?.usingColorSpace(.deviceRGB),
          let detail = bitmap.colorAt(x: bitmap.pixelsWide * 106 / 128, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.deviceRGB),
          let outside = bitmap.colorAt(x:0,y:0)?.usingColorSpace(.deviceRGB) else { return false }
    if expected && (detail.alphaComponent < 0.99 || detail.redComponent + detail.greenComponent + detail.blueComponent > 0.03) {
        return false
    }
    return middle.alphaComponent > 0.99 && middle.redComponent < (expected ? 0.01 : 1.01)
        && middle.redComponent >= (expected ? 0 : 0.95) && middle.blueComponent < 0.01
        && middle.greenComponent < (expected ? 0.01 : 0.25) && outside.greenComponent > 0.90
}

enum Mode: String, CaseIterable { case live, paused, off, excluded }
enum Origin: String { case existing, fresh, older, deleted, expired, saveCancelled, expireDuringSave, copyFailed, duplicate, overLimit }
final class Clock { var now = Date(timeIntervalSince1970: 1800000000) }
@main enum QA {
    @MainActor static func run(_ root: URL, _ action: ImageAction, _ origin: Origin, _ mode: Mode) async throws {
        let title = "\(origin.rawValue)_\(mode.rawValue)_\(action)"
        let directory = root.appendingPathComponent(title)
        let storage = directory.appendingPathComponent("history",isDirectory:true)
        let exports = directory.appendingPathComponent("export",isDirectory:true)
        let fileURL = exports.appendingPathComponent("synthetic.png")
        let dbURL = storage.appendingPathComponent("history.sqlite")
        let clock = Clock()
        let store = HistoryStore(directory:storage,days:7,now:{clock.now},
                                 byteLimit: origin == .overLimit ? 1_048_576 : HistoryStore.defaultByteLimit)
        let controller = AppController(store:store,folder:exports)
        controller.prefs.paused = mode == .paused
        controller.prefs.history = mode != .off
        controller.clipboard.monitor(enabled:controller.prefs.recording, excluding:[])
        defer { controller.clipboard.stop(); TestDialog.onPresent = nil }
        TestDialog.accept = origin != .saveCancelled
        TestDialog.calls = 0
        let original = synthetic()
        let raw = original.outputPNG()!
        require(isCovered(raw,expected:false), "source must include red marker")
        var doc = EditorDocument(image:original)
        let block = EditorMark(kind:.solid,a:CGPoint(x:44.5,y:28.5),b:CGPoint(x:83.5,y:67.5),ink:.black,weight:1)
        doc.put(block)
        addHighlights(to: &doc)
        doc.put(inset())
        var edited = doc.flattened()!
        if origin == .overLimit {
            controller.prefs.storageLimitMB = 1
            // Deterministic high-entropy RGB data cannot compress below 1 MB.
            let ctx = CGContext(data:nil,width:800,height:600,bitsPerComponent:8,bytesPerRow:3200,
                                space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
            let p = ctx.data!.assumingMemoryBound(to: UInt8.self)
            var seed: UInt32 = 7
            for offset in stride(from: 0, to: 800 * 600 * 4, by: 4) {
                seed = seed &* 1664525 &+ 1013904223
                for i in 0..<3 { p[offset+i] = UInt8(truncatingIfNeeded: seed >> (8 * (i + 1))) }
                p[offset+3] = 255
            }
            edited = NSImage(cgImage:ctx.makeImage()!,size:.init(width:800,height:600))
        }
        let png = edited.outputPNG()!
        if origin == .overLimit { require(png.count > 1_048_576, "test must exceed one MB") }
        else { require(isCovered(png,expected:true), "flatten must hide red marker") }
        var id: UUID?
        if origin != .fresh {
            // A real, successful initial copy before editing. The board is simulated.
            require(controller.clipboard.write(.image(raw)), "initial copy")
            id = ShotHistory(store:store).commit(ShotReference(id:nil),png:raw,copied:true,recording:true)
            let thumb = await store.loadThumbnail(id!)
            require(isCovered(thumb?.outputPNG(),expected:false),"original thumbnail")
            controller.panels.pin(original,id:id!)
            require(try Data(contentsOf:dbURL).range(of:raw) != nil,"baseline PNG must be byte-detectable in database")
            clock.now.addTimeInterval(90)
            store.add(.text("SYNTHETIC-KEEP"),source:"fixture")
            if origin == .duplicate { store.add(.image(png),source:"fixture") }
        }
        let ref = ShotReference(id:id,excluded:mode == .excluded)
        let startPins = controller.panels.pins.count
        let initialWrites = controller.board.writes
        switch origin {
        case .older:
            for i in 0..<4 { store.add(.text("SYNTHETIC-\(i)"),source:"fixture") }
        case .expired: clock.now.addTimeInterval(8 * 86_400)
        case .deleted: store.delete(id!)
        case .copyFailed: controller.board.writable = false
        case .expireDuringSave:
            TestDialog.onPresent = { clock.now.addTimeInterval(8 * 86_400) }
        default: break
        }
        let before = store.records
        clock.now.addTimeInterval(32)
        var returned = 0
        let ok = controller.submit(edited,action,reference:ref) { image, next, status in
            require(controller.editor?.calls == 1, "close editor before presenting preview")
            require(isCovered(image.outputPNG(), expected:true), "returned preview must show redacted pixels")
            require(next.sessionID == ref.sessionID && next.excluded == ref.excluded, "shot identity")
            require((status != nil) == (action == .copy), "correct preview outcome")
            controller.panels.previewIDs.insert(next.sessionID)
            if let id = next.recordID {
                require(store.content(id) == .image(png), "returned preview history must be current")
            }
            returned += 1
        }
        controller.clipboard.poll()
        let permitted = [Origin.existing,.fresh,.duplicate,.older].contains(origin)
        require(returned == (ok && action != .pin ? 1 : 0), "return exactly one preview on success")
        require(ok == permitted,"\(title) output \(ok) vs \(permitted)")
        require(controller.echoed == 0,"internal copy echoed externally")
        require(controller.editorDirty == !ok && controller.editor?.calls == (ok ? 1:0),"editor preserved on block")
        require(controller.panels.closes == (ok ? 1:0) && controller.panels.updates == (ok ? 1:0),"preview cleanup and pin update")
        require(controller.panels.pins.count == startPins + (ok && action == .pin ? 1:0),"unexpected new pins")
        require(controller.errors == (origin == .copyFailed ? 1:0),"unexpected errors")
        require(controller.alerts == (origin == .expireDuringSave || origin == .overLimit ? 1:0),"unexpected notice")
        let wrote = FileManager.default.fileExists(atPath:fileURL.path)
        require(wrote == (action == .save && ok),"file presence")
        if wrote { require(try Data(contentsOf:fileURL) == png,"save contents") }
        let recentSave = controller.panels.recent.savedImages[ref.sessionID]
        require(recentSave?.current == (wrote && id == nil ? fileURL : nil), "saved preview reference")
        if action == .save && ![Origin.saveCancelled,.expireDuringSave].contains(origin) {
            require(TestDialog.calls == ((ok || origin == .overLimit) ? 1 : 0),"unavailable images should never reach dialog")
        }
        if action == .copy && ok {
            require(controller.board.writes == initialWrites + 1 && controller.board.png == png,"single mock copy")
        } else if origin != .copyFailed {
            require(controller.board.writes == initialWrites && controller.board.png == (id == nil ? nil : raw),"noncopy leaves clipboard alone")
        }
        for (token,img) in controller.panels.pins {
            require(token == ref.pinID && isCovered(img.outputPNG(),expected:ok),"stale or wrong pin content")
        }
        if ok && id != nil {
            require(store.records.count == (origin == .older ? 6 : 2) && store.records.first?.id == id,"edit moved existing item to front")
            require(store.records[0].date == clock.now && store.records[0].source == "KitPetch","retimed and kept source")
            require(store.content(id!) == .image(png),"stored edited PNG mismatch")
            let refreshed = await store.loadThumbnail(id!)
            require(isCovered(refreshed?.outputPNG(),expected:true),"stale thumbnail after edit")
            let disk = try Data(contentsOf:dbURL)
            require(disk.range(of:raw) == nil && disk.range(of:png) != nil,"original PNG still present in SQLite bytes")
            let reopen = HistoryStore(directory:storage,days:7,now:{clock.now})
            require(reopen.records == store.records && reopen.content(id!) == .image(png),"reopened database differs")
            require(isCovered(reopen.thumbnail(id!)?.outputPNG(),expected:true),"reopened thumbnail")
        } else if origin == .fresh {
            let shouldAdd = ok && action == .copy && mode == .live
            require(store.records.count == (shouldAdd ? 1:0),"wrong fresh item count")
            if shouldAdd { require(store.content(store.records[0].id) == .image(png),"fresh copy mismatch") }
        } else {
            require(before == store.records,"blocked action changed metadata")
            if origin == .expired || origin == .expireDuringSave {
                require(store.content(id!) == nil && store.thumbnail(id!) == nil,"late access bypass")
            }
            if origin != .deleted {
                require(try Data(contentsOf:dbURL).range(of:raw) != nil,"failed action discarded original")
            }
            if store.accessible(id!) {
                require(store.content(id!) == .image(raw) && isCovered(store.thumbnail(id!)?.outputPNG(),expected:false),"cancel changed original")
            }
        }
        let files = try FileManager.default.contentsOfDirectory(atPath:storage.path)
        require(files == ["history.sqlite"],"history sidecars after commit \(files)")
        print("PASS",title)
    }

    @MainActor static func limitedCopy(_ root: URL, invalidate: Bool) async throws {
        let folder = root.appendingPathComponent("limited-\(invalidate)")
        let store = HistoryStore(directory: folder.appendingPathComponent("history"), days: 30)
        let controller = AppController(store: store, folder: folder)
        let original = synthetic(), raw = original.outputPNG()!
        let id = store.add(.image(raw), source: "test")!
        let ref = ShotReference(id: id)
        var doc = EditorDocument(image: original)
        doc.put(inset())
        addHighlights(to: &doc)
        doc.put(EditorMark(kind:.solid,a:.init(x:44.5,y:28.5),b:.init(x:83.5,y:67.5),ink:.black,weight:1))
        let edited = doc.flattened()!
        TestDialog.accept = true
        TestDialog.limit = "5"
        defer { TestDialog.limit = nil }
        let committed = controller.submit(edited, .save, reference: ref)
        require(!committed && controller.pendingStillExports == 1, "copy must not commit original")
        if invalidate { store.delete(id) }
        for _ in 0..<100 where controller.pendingStillExports > 0 {
            try await Task.sleep(for: .milliseconds(20))
        }
        require(controller.pendingStillExports == 0, "copy export finished")
        require(controller.editor?.calls == 0 && controller.editorDirty, "editing session retained")
        require(controller.panels.updates == 0 && controller.panels.closes == 0, "pin and preview untouched")
        require(controller.board.writes == 0, "clipboard unchanged")
        let url = folder.appendingPathComponent("synthetic.png")
        if invalidate {
            require(controller.alerts == 1 && !FileManager.default.fileExists(atPath: url.path), "late write rejected")
        } else {
            require(controller.alerts == 0 && store.content(id) == .image(raw), "full history image retained")
            require(isCovered(try Data(contentsOf: url), expected: true), "saved copy contains edit")
        }
        print("PASS limitedCopy invalidated=\(invalidate)")
    }

    @MainActor static func main() async throws {
        let root = URL(fileURLWithPath:FileManager.default.currentDirectoryPath).appendingPathComponent("run-\(UUID().uuidString)")
        require(root.path.contains("/.build/qa-editor/"),"wrong QA directory")
        defer { try? FileManager.default.removeItem(at: root) }
        for action in [ImageAction.copy,.save,.pin] {
            for mode in Mode.allCases {
                try await run(root,action,.existing,mode)
                try await run(root,action,.fresh,mode)
            }
            try await run(root,action,.older,.live)
            try await run(root,action,.deleted,.live)
            try await run(root,action,.expired,.live)
            try await run(root,action,.duplicate,.live)
            try await run(root,action,.overLimit,.live)
        }
        try await run(root,.save,.saveCancelled,.paused)
        try await run(root,.save,.expireDuringSave,.live)
        try await run(root,.copy,.copyFailed,.live)
        try await limitedCopy(root, invalidate: false)
        try await limitedCopy(root, invalidate: true)
        print("PASS ALL")
    }
}
