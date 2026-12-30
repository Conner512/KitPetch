import AppKit
import AVFoundation
import SwiftUI
import XCTest
@testable import KitPetch

final class HistoryLocalPlaybackTests: XCTestCase, SilentRecordingFixtures {
    @MainActor func testGIFReferencesAndMediaSelectionsRemainInBothFiltersAfterRestart() throws {
        let folder = try sandbox()
        let store = HistoryStore(directory: folder, days: 7)
        let gif = folder.appendingPathComponent("Still offline.GiF", isDirectory: false)
        let movie = folder.appendingPathComponent("movie.mov", isDirectory: false)
        let pdf = folder.appendingPathComponent("doc.pdf", isDirectory: false)
        let gifID = try XCTUnwrap(store.add(.files([gif]), source: "Finder"))
        let mediaID = try XCTUnwrap(store.add(.files([movie, gif]), source: "Finder"))
        let other = try XCTUnwrap(store.add(.files([gif, pdf]), source: "Finder"))
        for session in [store, HistoryStore(directory: folder, days: 7)] {
            XCTAssertEqual(session.records.filter(HistoryFilter.video.includes).map(\.id), [mediaID, gifID])
            XCTAssertEqual(session.records.filter(HistoryFilter.file.includes).map(\.id), [other, mediaID, gifID])
            XCTAssertEqual(session.records.filter { HistoryRecording.supportsPlayback($0, in: session) }.map(\.id), [gifID])
            XCTAssertFalse(session.ownsRecording(gifID))
        }
    }

    @MainActor func testExplicitLocalPlaybackRechecksRevisionAndNeverTakesOwnership() async throws {
        let store = HistoryStore(directory: try sandbox(), days: 30)
        let original = try await fixture(sandbox(), format: .mov)
        let id = try XCTUnwrap(store.add(.files([original.url]), source: "Finder"))
        let entry = try XCTUnwrap(store.record(id))
        let recording = try XCTUnwrap(HistoryRecording(item: entry, urls: [original.url], store: store))
        let other = try await fixture(sandbox(), format: .mov)
        XCTAssertNil(HistoryRecording(item: entry, urls: [other.url], store: store))
        XCTAssertFalse(recording.managed)
        XCTAssertFalse(recording.canPreview(in: store))
        let poster = await recording.artwork(in: store)
        XCTAssertNil(poster)
        let session = HistoryInlinePlayback()
        session.toggle(recording, in: store)
        for _ in 0..<100 where !session.playing && !session.failed { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(session.playing)
        let previewURL = try XCTUnwrap(session.video?.player.transport?.clip.url)
        XCTAssertNotEqual(previewURL, original.url)
        XCTAssertEqual(store.content(id), .files([original.url]))
        XCTAssertEqual(store.records, [entry])
        session.stop()
        for _ in 0..<30 where FileManager.default.fileExists(atPath: previewURL.path) {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: previewURL.path))
        session.toggle(recording, in: store)
        store.delete(id)
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertNil(session.current)
        session.toggle(recording, in: store)
        XCTAssertNil(session.current)
        XCTAssertTrue(FileManager.default.fileExists(atPath: original.url.path))
    }

    func testLocalSnapshotRejectsNetworkProvidersSymlinksFoldersAndPlaylists() async throws {
        for path in ["/net/host/share/clip.mp4", "/Network/share/clip.mov", "/Volumes/NotMounted/clip.mp4",
                     "/Users/fixture/Library/CloudStorage/provider/clip.gif",
                     "/Users/fixture/Library/Mobile Documents/iCloud/clip.mov"] {
            XCTAssertNil(HistoryMediaSource.localPath(URL(fileURLWithPath: path, isDirectory: false)))
        }
        XCTAssertNil(HistoryMediaSource.localPath(try XCTUnwrap(URL(string: "file://server/share/test.mp4"))))
        let folder = try sandbox()
        let source = try await fixture(folder, format: .gif)
        let link = folder.appendingPathComponent("link.gif")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source.url)
        XCTAssertThrowsError(try HistoryMediaSource.snapshot(of: link, format: .gif))
        let alias = folder.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: folder)
        XCTAssertThrowsError(try HistoryMediaSource.snapshot(of: alias.appendingPathComponent(source.url.lastPathComponent), format: .gif))
        let playlist = folder.appendingPathComponent("bad.mov")
        try Data("#EXTM3U\nhttps://example.invalid/file.mp4".utf8).write(to: playlist)
        XCTAssertThrowsError(try HistoryMediaSource.snapshot(of: playlist, format: .mov))
        let directory = folder.appendingPathComponent("subfolder.gif", isDirectory: false)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        XCTAssertThrowsError(try HistoryMediaSource.snapshot(of: directory, format: .gif))
        XCTAssertEqual(RecordingClip.localAsset(playlist).referenceRestrictions, .forbidAll)
    }

    @MainActor func testExternalGIFAndMOVScrubPauseResumeAndClamp() async throws {
        _ = NSApplication.shared
        for format in [RecordingFormat.gif, .mov] {
            let source = try await fixture(sandbox(), format: format)
            let clip = try await RecordingClip.localPreview(url: source.url, format: format)
            XCTAssertEqual(clip.duration, 2, accuracy: 0.01)
            XCTAssertNotEqual(source.url, clip.url)
            try FileManager.default.removeItem(at: source.url)
            let player = RecordingPlayback(clip: clip, range: clip.fullRange)
            defer { player.stop() }
            player.toggle()
            player.seek(to: 1.4)
            XCTAssertFalse(player.playing)
            let transport = try XCTUnwrap(player.transport)
            XCTAssertEqual(transport.selection.position, 1.4, accuracy: 0.001)
            try await Task.sleep(for: .milliseconds(150))
            if transport.movie == nil { try check(transport.frame, blue: true) }
            player.seek(to: -.infinity)
            XCTAssertEqual(transport.selection.position, 1.4, accuracy: 0.001)
            player.seek(to: -1)
            XCTAssertEqual(transport.selection.position, 0)
            player.seek(to: 0.45)
            player.toggle()
            XCTAssertTrue(player.playing)
            XCTAssertEqual(transport.selection.position, 0.45, accuracy: 0.001)
            player.seek(to: 100)
            XCTAssertEqual(transport.selection.position, clip.duration)
            XCTAssertFalse(player.playing)
            player.toggle()
            XCTAssertEqual(transport.selection.position, 0)
        }
        XCTAssertEqual(HistoryMediaProgress.clock(75.3), "1:15")
        XCTAssertEqual(HistoryMediaProgress.clock(3605), "1:00:05")
        XCTAssertEqual(HistoryMediaProgress.timeText(position: 1.9, duration: 11.8), "0:01 / 0:12")
        XCTAssertEqual(HistoryMediaProgress.timeText(position: 11.8, duration: 11.8), "0:12 / 0:12")
    }

    func testExternalMP4UsesIndependentRestrictedSnapshot() async throws {
        let source = try await mp4Fixture()
        let clip = try await RecordingClip.localPreview(url: source.url, format: .mp4)
        XCTAssertEqual(clip.duration, source.duration, accuracy: 0.05)
        XCTAssertEqual(clip.size, source.size)
        XCTAssertNotEqual(clip.url, source.url)
        XCTAssertEqual(try Data(contentsOf: clip.url), try Data(contentsOf: source.url))
    }

    @MainActor func testHistoryObserverAttachesToOnlyItsOwnPanelAndHonorsInactiveState() throws {
        _ = NSApplication.shared
        let panel = KeyPanel(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        let other = KeyPanel(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        other.isReleasedWhenClosed = false
        defer { panel.close(); other.close() }
        let observer = HistoryKeyEvents.Observer()
        observer.handler = { _, _ in XCTFail("An inactive panel must not receive keyboard commands"); return true }
        panel.contentView = observer
        XCTAssertTrue(panel.historyKeyObserver === observer)
        XCTAssertTrue(panel.canBecomeMain)
        XCTAssertTrue(panel.canBecomeKey)
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: panel.windowNumber, context: nil,
            characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49))
        XCTAssertFalse(observer.consume(event, in: other))
        XCTAssertFalse(observer.consume(event, in: panel))
        panel.contentView = nil
        XCTAssertNil(panel.historyKeyObserver)
    }

    @MainActor func testTimelineDragUpdatesVisibleFrameWithoutChangingPausedState() async throws {
        _ = NSApplication.shared
        let clip = try await fixture(sandbox(), format: .gif)
        let player = RecordingPlayback(clip: clip, range: clip.fullRange)
        defer { player.stop() }
        let host = NSHostingView(rootView: HistoryMediaProgress(player: player))
        let bounds = NSRect(x: 0, y: 0, width: 500, height: 23)
        let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        host.sizingOptions = []
        window.contentView = host
        window.alphaValue = 0
        window.order(.below, relativeTo: 0)
        host.layoutSubtreeIfNeeded()
        func drag(from start: CGFloat, to end: CGFloat) async throws {
            for (type, x) in [(NSEvent.EventType.leftMouseDown, start), (.leftMouseDragged, end), (.leftMouseUp, end)] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: 12),
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                window.sendEvent(event)
                try await Task.sleep(for: .milliseconds(30))
            }
        }
        player.toggle()
        player.pause()
        try await Task.sleep(for: .milliseconds(100))
        try await drag(from: 115, to: 390)
        let transport = try XCTUnwrap(player.transport)
        XCTAssertFalse(player.playing)
        XCTAssertEqual(transport.selection.position, 1.5, accuracy: 0.1)
        try check(transport.frame, blue: true)
        player.toggle()
        try await drag(from: 390, to: 150)
        XCTAssertTrue(player.playing)
        XCTAssertLessThan(transport.selection.position, 0.75)
        try check(transport.frame, blue: false)
    }
}
