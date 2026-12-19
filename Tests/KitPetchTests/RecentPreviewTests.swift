import AppKit
import SwiftUI
import XCTest
@testable import KitPetch

@MainActor
final class RecentPreviewTests: XCTestCase, PreviewFixtures, SilentRecordingFixtures {
    private func record(_ format: RecordingFormat, in app: AppController, excluded: Bool = false) async throws -> RecordingDraft {
        let original = try await fixture(sandbox(), format: format)
        let file = try RecordingScratch(format: format, base: sandbox())
        try FileManager.default.copyItem(at: original.url, to: file.url)
        let draft = app.presentRecording(file, on: nil, elapsed: 2, excluded: excluded)
        await draft.waitForPreparation()
        XCTAssertEqual(draft.info.phase, .ready)
        return draft
    }

    func testPickerSizesForFivePreviewsAndSmallerSecondaryDisplays() {
        let desktop = CGRect(x: 0, y: 25, width: 1440, height: 875)
        XCTAssertEqual(RecentPreviewLayout.frame(for: 5, in: desktop).size, CGSize(width: 1176, height: 292))
        XCTAssertEqual(RecentPreviewLayout.frame(for: 1, in: desktop).size, CGSize(width: 460, height: 324))
        let secondary = CGRect(x: -800, y: -164, width: 800, height: 600)
        for screen in [desktop, secondary] {
            for count in 0...5 {
                let frame = RecentPreviewLayout.frame(for: count, in: screen)
                XCTAssertTrue(screen.insetBy(dx: 12, dy: 12).contains(frame))
                XCTAssertEqual(frame.midX, screen.midX, accuracy: 0.5)
                XCTAssertEqual(frame.midY, screen.midY, accuracy: 0.5)
                if count > 0 { XCTAssertGreaterThan(frame.height, 200) }
            }
        }
    }

    func testMixedFiveAndMouseChoicePreserveHistoryClipboardAndRecordingURLs() async throws {
        let (app, board) = try owner(history: true)
        defer { app.panels.closeAllPreviews() }
        let recent = app.panels.recent
        XCTAssertTrue(recent.choices(for: app).isEmpty)
        app.receive(DesignFixture.note(), on: nil, restriction: nil)
        _ = try await record(.gif, in: app)
        app.receive(DesignFixture.schedule(scale: 1), on: nil, restriction: nil)
        _ = try await record(.mov, in: app)
        app.receive(DesignFixture.schedule(), on: nil, restriction: nil)
        let ids = app.panels.previewIDs
        XCTAssertEqual(ids.count, 5)
        XCTAssertTrue(recent.choices(for: app).isEmpty)
        let history = app.store.records
        let generation = board.changeCount
        app.panels.closeAllPreviews()
        let options = recent.choices(for: app)
        XCTAssertEqual(options.map(\.reference.sessionID), ids)
        XCTAssertEqual(options.compactMap(\.format), [.mov, .gif])
        guard options.count == 5 else { return }
        if let path = ProcessInfo.processInfo.environment["KITPETCH_LAYOUT_DIR"] {
            let folder = URL(fileURLWithPath: path, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            func render(_ name: String, count: Int, width: CGFloat, scheme: ColorScheme) async throws {
                let picker = RecentPreviewPicker(browser: RecentPreviewBrowser(options: Array(options.prefix(count))),
                                                 store: app.store, choose: { _ in })
                let host = NSHostingView(rootView: picker.environment(\.controlActiveState, .key)
                    .environment(\.colorScheme, scheme))
                let frame = RecentPreviewLayout.frame(for: count, in: CGRect(x: 0, y: 0, width: width, height: 600))
                let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                defer { window.close() }
                host.sizingOptions = []
                window.contentView = host
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(180))
                host.layoutSubtreeIfNeeded()
                XCTAssertFalse(window.isVisible)
                XCTAssertEqual(host.bounds.size, frame.size)
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                try png.write(to: folder.appendingPathComponent(name))
            }
            try await render("RecentPreviews.png", count: 5, width: 1440, scheme: .light)
            try await render("RecentPreviewsCompact.png", count: 5, width: 800, scheme: .dark)
            try await render("RecentPreviewsSingle.png", count: 1, width: 1440, scheme: .light)
        }
        for option in options {
            let thumbnail = await option.thumbnail(in: app.store)
            XCTAssertNotNil(thumbnail)
        }
        for n in [1, 3, 5] {
            let group = RecentPreviews.Choice.first(n).selected(from: options)
            await recent.restore(group, in: app)
            await recent.restore(group, in: app)
            XCTAssertEqual(app.panels.previewIDs, Array(ids.prefix(n)))
            XCTAssertEqual(recent.choices(for: app).count, 5 - n)
            if n == 5 {
                for entry in options where entry.format != nil {
                    let id = entry.reference.sessionID
                    app.panels.togglePlayback(id)
                    let drag = try XCTUnwrap(app.panels.beginDrag(for: id))
                    XCTAssertEqual(drag.attachment?.url, entry.file?.url)
                    drag.finish(.copy)
                    let url = try XCTUnwrap(entry.file?.url)
                    XCTAssertFalse(FileManager.default.fileExists(
                        atPath: url.deletingLastPathComponent().appendingPathComponent(".kitpetch-drop").path))
                    app.panels.togglePlayback(id)
                }
            }
            app.panels.closeAllPreviews()
        }
        let one = RecentPreviews.Choice.only(options[2].id).selected(from: options)
        await recent.restore(one, in: app)
        XCTAssertEqual(app.panels.previewIDs, [ids[2]])
        XCTAssertNotNil(app.panels.screenshotMenu(for: ids[2]))
        XCTAssertEqual(history, app.store.records)
        XCTAssertEqual(generation, board.changeCount)
        XCTAssertTrue(options.allSatisfy { $0.valid(in: app.store) })
    }

    func testFiveItemLimitBackfillsAndCaptureCannotReviveDismissedCards() async throws {
        let (app, _) = try owner(history: true)
        let recent = app.panels.recent
        for scale in 1...6 {
            app.receive(DesignFixture.schedule(scale: scale), on: nil, restriction: nil)
        }
        let ids = app.panels.previewIDs
        app.panels.closeAllPreviews()
        let options = recent.choices(for: app)
        XCTAssertEqual(options.map(\.reference.sessionID), Array(ids.prefix(5)))
        app.store.delete(try XCTUnwrap(options.first?.record?.id))
        app.validateOpenRecords()
        let remaining = recent.choices(for: app)
        XCTAssertEqual(remaining.map(\.reference.sessionID), Array(ids.dropFirst()))
        app.panels.suspendForCapture()
        await recent.restore(remaining, in: app)
        app.panels.finishCapture()
        XCTAssertTrue(app.panels.previewIDs.isEmpty)
    }

    func testRemovedReplacedAndExpiredReferencesCannotReturnFromAnOpenPicker() async throws {
        let (app, _) = try owner(history: true)
        var time = Date()
        app.store = HistoryStore(directory: try sandbox(), days: 1, now: { time })
        let recent = app.panels.recent
        app.receive(DesignFixture.note(), on: nil, restriction: nil)
        app.receive(DesignFixture.schedule(scale: 1), on: nil, restriction: nil)
        app.receive(DesignFixture.schedule(), on: nil, restriction: nil)
        _ = try await record(.gif, in: app)
        app.panels.closeAllPreviews()
        let initial = recent.choices(for: app)
        XCTAssertEqual(initial.count, 4)
        guard initial.count == 4 else { return }
        try FileManager.default.removeItem(at: XCTUnwrap(initial[0].file?.url))
        app.store.delete(try XCTUnwrap(initial[1].record?.id))
        XCTAssertTrue(app.store.replaceImage(id: try XCTUnwrap(initial[2].record?.id), png: try XCTUnwrap(DesignFixture.schedule(scale: 3).outputPNG())))
        XCTAssertEqual(recent.choices(for: app).map(\.id), [initial[3].id])
        await recent.restore(RecentPreviews.Choice.first(5).selected(from: initial), in: app)
        XCTAssertEqual(app.panels.previewIDs, [initial[3].reference.sessionID])
        app.panels.closeAllPreviews()
        time = time.addingTimeInterval(86401)
        await recent.restore(initial, in: app)
        XCTAssertTrue(app.panels.previewIDs.isEmpty)
        XCTAssertTrue(recent.choices(for: app).isEmpty)
    }

    func testPauseEndingDuringRecordingDoesNotBackfillButAllowsReopeningExplicitSave() async throws {
        let (app, board) = try owner(history: true)
        let file = try RecordingScratch(format: .gif, base: sandbox())
        let original = try await fixture(sandbox(), format: .gif)
        try FileManager.default.copyItem(at: original.url, to: file.url)
        let generation = board.changeCount
        let draft = app.presentRecording(file, on: nil, elapsed: 2, skipHistory: true)
        await draft.waitForPreparation()
        let output = try sandbox().appendingPathComponent("saved.gif")
        try await draft.export(to: output)
        app.panels.closeAllPreviews()
        let items = app.panels.recent.choices(for: app)
        XCTAssertEqual(items.map(\.file?.url), [output])
        XCTAssertTrue(app.store.records.isEmpty)
        XCTAssertEqual(generation, board.changeCount)
    }

    func testNoHistoryOnlyExplicitlySavedOutputIsRecoverable() async throws {
        let (app, board) = try owner(history: false)
        let recent = app.panels.recent
        app.receive(DesignFixture.note(), on: nil, restriction: nil)
        let draft = try await record(.gif, in: app)
        let output = try sandbox().appendingPathComponent("keep.gif")
        try await draft.export(to: output)
        app.panels.closeAllPreviews()
        let generation = board.changeCount
        let options = recent.choices(for: app)
        XCTAssertEqual(options.map(\.reference.sessionID), [draft.reference.sessionID])
        await recent.restore(options, in: app)
        XCTAssertEqual(app.panels.previewIDs, [draft.reference.sessionID])
        app.panels.closeAllPreviews()
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.path))
        try Data("different".utf8).write(to: output, options: .atomic)
        await recent.restore(options, in: app)
        XCTAssertTrue(app.panels.previewIDs.isEmpty)
        XCTAssertTrue(app.store.records.isEmpty)
        XCTAssertEqual(generation, board.changeCount)
    }

    func testRestoredMovieCanPlayAndCommitAnEditInTheSameSlot() async throws {
        try XCTSkipUnless(NSScreen.screens.isEmpty, "仅在离屏会话打开录制编辑器。")
        let (app, board) = try owner(history: true)
        defer { app.panels.closeAllPreviews() }
        _ = try await record(.gif, in: app)
        app.panels.closeAllPreviews()
        let generation = board.changeCount
        let entry = try XCTUnwrap(app.panels.recent.choices(for: app).first)
        let clip = try await RecordingClip.load(url: XCTUnwrap(entry.file?.url), format: .gif)
        let draft = app.restoreRecording(clip, item: entry)
        app.panels.togglePlayback(draft.reference.sessionID)
        XCTAssertTrue(draft.playback?.playing == true)
        draft.edit()
        await draft.waitForPreparation()
        XCTAssertNotNil(draft.editor)
        draft.commit(0.5...1.5)
        await draft.waitForPreparation()
        XCTAssertEqual(app.store.records.map(\.id), [try XCTUnwrap(entry.record?.id)])
        app.panels.closeAllPreviews()
        let next = try XCTUnwrap(app.panels.recent.choices(for: app).first)
        let edited = try await RecordingClip.load(url: XCTUnwrap(next.file?.url), format: .gif)
        XCTAssertEqual(edited.duration, 1, accuracy: 0.01)
        XCTAssertEqual(board.changeCount, generation)
    }

    func testPrivateCapturesStayOutAndOnlyUnchangedSavedFilesAreRestored() async throws {
        let (app, _) = try owner(history: false)
        let folder = try sandbox()
        app.prefs.autoSave = true
        app.prefs.folder = folder.path
        let privateMovie = try await record(.gif, in: app, excluded: true)
        try await privateMovie.export(to: folder.appendingPathComponent("private.gif"))
        app.receive(DesignFixture.note(), on: nil, restriction: ShotRestriction(.window))
        app.receive(DesignFixture.schedule(), on: nil, restriction: nil)
        let id = try XCTUnwrap(app.panels.previewIDs.first)
        app.panels.closeAllPreviews()
        let options = app.panels.recent.choices(for: app)
        XCTAssertEqual(options.map(\.reference.sessionID), [id])
        await app.panels.recent.restore(options, in: app)
        XCTAssertEqual(app.panels.previewIDs, [id])
        app.panels.closeAllPreviews()
        let file = try XCTUnwrap(options.first?.file?.url)
        let thumbnail = await options.first?.thumbnail(in: app.store)
        let pixels = try XCTUnwrap(StillFormat.pixels(of: XCTUnwrap(thumbnail)))
        XCTAssertGreaterThanOrEqual(max(pixels.width, pixels.height), Int(2 * RecentPreviewLayout.tileWidth))
        try FileManager.default.removeItem(at: file)
        await app.panels.recent.restore(options, in: app)
        XCTAssertTrue(app.panels.previewIDs.isEmpty)
    }

    func testDigitsAreLocalToThePickerAndEscapeNeverRestores() throws {
        func key(_ code: UInt16, text: String, modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                                          timestamp: 1, windowNumber: 0, context: nil, characters: text,
                                          charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
        }
        let three = try key(20, text: "3")
        XCTAssertNil(RecentPreviewPanel.choice(for: three, focused: false))
        XCTAssertNil(RecentPreviewPanel.choice(for: try key(20, text: "3", modifiers: .command), focused: true))
        XCTAssertNil(RecentPreviewPanel.choice(for: try key(22, text: "6"), focused: true))
        XCTAssertEqual(RecentPreviewPanel.choice(for: three, focused: true), .first(3))
        XCTAssertEqual(RecentPreviewPanel.choice(for: try key(53, text: "\u{1b}"), focused: true), .cancel)
    }
}
