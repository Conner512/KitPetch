import AVFoundation
import SwiftUI
import VideoToolbox
import XCTest
@testable import KitPetch

protocol SilentRecordingFixtures: XCTestCase {}

extension SilentRecordingFixtures {
    func sandbox() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func buffer(_ color: UInt32, artwork: CGImage? = nil) throws -> CVPixelBuffer {
        var result: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, artwork?.width ?? 96, artwork?.height ?? 64,
                                           kCVPixelFormatType_32BGRA, nil, &result), noErr)
        let pixels = try XCTUnwrap(result)
        CVPixelBufferLockBaseAddress(pixels, [])
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixels)).assumingMemoryBound(to: UInt32.self)
        base.initialize(repeating: color, count: CVPixelBufferGetDataSize(pixels) / 4)
        if let artwork {
            let ctx = try XCTUnwrap(CGContext(data: base, width: artwork.width, height: artwork.height,
                bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pixels),
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue |
                    CGImageAlphaInfo.noneSkipFirst.rawValue))
            ctx.draw(artwork, in: CGRect(x: 0, y: 0, width: artwork.width, height: artwork.height))
        }
        CVPixelBufferUnlockBaseAddress(pixels, [])
        return pixels
    }

    private func sample(_ pixels: CVPixelBuffer) throws -> CMSampleBuffer {
        var format: CMVideoFormatDescription?
        XCTAssertEqual(CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixels,
                                                                   formatDescriptionOut: &format), noErr)
        var result: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        XCTAssertEqual(CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pixels,
            formatDescription: try XCTUnwrap(format), sampleTiming: &timing, sampleBufferOut: &result), noErr)
        return try XCTUnwrap(result)
    }

    func fixture(_ directory: URL, format: RecordingFormat, artwork: CGImage? = nil) async throws -> RecordingClip {
        let url = directory.appendingPathComponent("原录制." + format.rawValue)
        let red = try buffer(0xffff0000, artwork: artwork), blue = try buffer(0xff0000ff, artwork: artwork)
        let width = CVPixelBufferGetWidth(red), height = CVPixelBufferGetHeight(red)
        let middle = CMTime(value: 1, timescale: 1), end = CMTime(value: 2, timescale: 1)
        if format == .gif {
            let gif = try RecordingGIF(url: url, width: width, height: height)
            try gif.append(red, at: .zero)
            try gif.append(blue, at: middle)
            try gif.finish(at: end)
        } else {
            let size = try RecordingSize(points: CGSize(width: width, height: height), scale: 1, format: format)
            let jpeg = try MotionJPEG(url: url, size: size)
            try jpeg.append(sample(red), at: .zero)
            try jpeg.append(sample(blue), at: middle)
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                do {
                    try jpeg.movie.finish(at: end) { continuation.resume(with: $0) }
                } catch { continuation.resume(throwing: error) }
            }
        }
        return try await RecordingClip.load(url: url, format: format)
    }

    func check(_ image: CGImage, blue: Bool) throws {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                         space: CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let bytes = try XCTUnwrap(ctx.data).assumingMemoryBound(to: UInt8.self)
        XCTAssertGreaterThan(bytes[blue ? 2 : 0], 215)
        XCTAssertLessThan(bytes[blue ? 0 : 2], 32)
    }

}

final class RecordingClipTests: XCTestCase, SilentRecordingFixtures {
    func testTrimmingStaticTailsAndBothEdgesPreservesColors() async throws {
        for format in [RecordingFormat.gif, .mov] {
            let dir = try sandbox()
            let clip = try await fixture(dir, format: format)
            let original = try Data(contentsOf: clip.url)
            XCTAssertTrue(clip.hasPoster)
            XCTAssertEqual(clip.duration, 2, accuracy: 0.01)
            try check(clip.poster, blue: false)
            for (index, range) in [0.35...1.65, 0.25...0.75, 1.25...1.70].enumerated() {
                let url = dir.appendingPathComponent("cut\(index)." + format.rawValue)
                try await clip.export(range: range, to: url)
                let saved = try await RecordingClip.load(url: url, format: format)
                XCTAssertEqual(saved.duration, range.upperBound - range.lowerBound, accuracy: 0.01)
                XCTAssertEqual(saved.size, clip.size)
                try check(saved.poster, blue: index == 2)
                let last = try await saved.frame(at: saved.duration)
                try check(last, blue: index != 1)
                if format == .gif {
                    let data = try Data(contentsOf: url)
                    XCTAssertNotNil(data.range(of: Data("NETSCAPE2.0".utf8)))
                    XCTAssertTrue(original.range(of: data.dropFirst(40).dropLast()) != nil || index == 0)
                }
            }
            XCTAssertEqual(original, try Data(contentsOf: clip.url))
        }
    }

    func testExplicitSaveCopiesWithoutReencodingAndProtectsFiles() async throws {
        let dir = try sandbox()
        let clip = try await fixture(dir, format: .gif)
        let url = dir.appendingPathComponent("output.gif")
        let original = try Data(contentsOf: clip.url)
        let sentinel = Data("existing".utf8)
        try sentinel.write(to: url)
        do { try await clip.export(range: clip.fullRange, to: url); XCTFail("Must protect a pre-existing file") } catch {}
        XCTAssertEqual(try Data(contentsOf: url), sentinel)
        do { try await clip.export(range: 0...0, to: url, replacingExisting: true); XCTFail("Empty clip") } catch {}
        XCTAssertEqual(try Data(contentsOf: url), sentinel)
        do { try await clip.export(range: 0...1, to: clip.url, replacingExisting: true); XCTFail("Overwrote source") } catch {}
        try await clip.export(range: clip.fullRange, to: url, replacingExisting: true)
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertEqual(try Data(contentsOf: clip.url), original)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted(),
                       [url.lastPathComponent, clip.url.lastPathComponent].sorted())
    }

}

extension SilentRecordingFixtures {
    func mp4Fixture() async throws -> RecordingClip {
        // Synthetic silent 32×24 red H.264 video with four independent frames.
        let bytes = try XCTUnwrap(Data(base64Encoded: "AAAAIGZ0eXBpc29tAAACAGlzb21pc28yYXZjMW1wNDEAAAAIZnJlZQAAAINtZGF0AAAAGmWIhAS//ujJ/MsrL+PUN7NGKbNJpxuwcC/hAAAAG2WIggF//u6CvgU2zRA/Bywqy8n5nPjk9cR/wAAAABtliIQF//7ugr4FNs0QPwcsKsvJ+Zz45PXEf8EAAAAbZYiCAX/+7oK+BTbNED8HLCrLyfmc+OT1xH/AAAAC/W1vb3YAAABsbXZoZAAAAAAAAAAAAAAAAAAAA+gAAAfQAAEAAAEAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAIAAAJMdHJhawAAAFx0a2hkAAAAAwAAAAAAAAAAAAAAAQAAAAAAAAfQAAAAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAQAAAAAAgAAAAGAAAAAAAJGVkdHMAAAAcZWxzdAAAAAAAAAABAAAH0AAAAAAAAQAAAAABxG1kaWEAAAAgbWRoZAAAAAAAAAAAAAAAAAAAQAAAAIAAVcQAAAAAAC1oZGxyAAAAAAAAAAB2aWRlAAAAAAAAAAAAAAAAVmlkZW9IYW5kbGVyAAAAAW9taW5mAAAAFHZtaGQAAAABAAAAAAAAAAAAAAAkZGluZgAAABxkcmVmAAAAAAAAAAEAAAAMdXJsIAAAAAEAAAEvc3RibAAAALtzdHNkAAAAAAAAAAEAAACrYXZjMQAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAgABgASAAAAEgAAAAAAAAAAQxMYXZjIGxpYngyNjQAAAAAAAAAAAAAAAAAAAAAAAAAABj//wAAADFhdmNDAWQQCv/hABVnZBAKrLkvy4CIAAADAAgAAAMAICABAAVo7g8si/34+AAAAAAQcGFzcAAAAAEAAAABAAAAFGJ0cnQAAAAAAAAB7AAAAAAAAAAYc3R0cwAAAAAAAAABAAAABAAAIAAAAAAcc3RzYwAAAAAAAAABAAAAAQAAAAQAAAABAAAAJHN0c3oAAAAAAAAAAAAAAAQAAAAeAAAAHwAAAB8AAAAfAAAAFHN0Y28AAAAAAAAAAQAAADAAAAA9dWR0YQAAADVtZXRhAAAAAAAAACFoZGxyAAAAAAAAAABtZGlyYXBwbAAAAAAAAAAAAAAAAAhpbHN0"))
        let dir = try sandbox()
        let url = dir.appendingPathComponent("in.mp4")
        try bytes.write(to: url)
        return try await RecordingClip.load(url: url, format: .mp4)
    }

}

extension RecordingClipTests {
    func testIntraMP4CutsCanBeSavedEvenWithoutVideoDecoder() async throws {
        let clip = try await mp4Fixture()
        let result = clip.url.deletingLastPathComponent().appendingPathComponent("out.mp4")
        try await clip.export(range: 0.45...1.3, to: result)
        let saved = try await RecordingClip.load(url: result, format: .mp4)
        XCTAssertEqual(saved.duration, 0.85, accuracy: 0.01)
        XCTAssertEqual(saved.size, CGSize(width: 32, height: 24))
        let audio = try await AVURLAsset(url: result).loadTracks(withMediaType: .audio)
        XCTAssertTrue(audio.isEmpty)
    }

    func testMP4CropAndResizeWhenH264EncodingIsAvailable() async throws {
        let clip = try await mp4Fixture()
        let original = try Data(contentsOf: clip.url)
        let result = clip.url.deletingLastPathComponent().appendingPathComponent("cropped.mp4")
        let sentinel = Data("existing".utf8)
        try sentinel.write(to: result)
        let edit = RecordingFrameEdit(sourceSize: clip.size, crop: CGRect(x: 4, y: 0, width: 24, height: 24),
                                      outputSize: CGSize(width: 128, height: 128))
        do {
            try await clip.export(range: 0.45...1.3, frameEdit: edit, to: result, replacingExisting: true)
        } catch {
            XCTAssertEqual(try Data(contentsOf: result), sentinel)
            XCTAssertEqual(try Data(contentsOf: clip.url), original)
            // Only classify an encoder as missing when a separate session
            // using default settings also fails with that specific status.
            var session: VTCompressionSession?
            let status = VTCompressionSessionCreate(allocator: nil, width: 640, height: 480,
                codecType: kCMVideoCodecType_H264, encoderSpecification: nil, imageBufferAttributes: nil,
                compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &session)
            if let session { VTCompressionSessionInvalidate(session) }
            if status == kVTCouldNotFindVideoEncoderErr ||
                (status == kVTInvalidSessionErr && !clip.hasPoster &&
                 error.localizedDescription.contains("系统视频编码服务不可用")) {
                throw XCTSkip("System H.264 encoder unavailable (VideoToolbox \(status))")
            }
            throw error
        }
        let saved = try await RecordingClip.load(url: result, format: .mp4)
        XCTAssertEqual(saved.duration, 0.85, accuracy: 0.04)
        XCTAssertEqual(saved.size, edit.outputSize)
        XCTAssertTrue(saved.hasPoster)
        try check(saved.poster, blue: false)
        XCTAssertEqual(try Data(contentsOf: clip.url), original)
    }
}

extension RecordingClipTests {
    @MainActor func testHistoryRecordingPosterAndPreviewForEachFormat() async throws {
        let store = HistoryStore(directory: try sandbox(), days: 30)
        for format in RecordingFormat.allCases {
            let original: RecordingClip
            if format == .mp4 {
                original = try await mp4Fixture()
            } else {
                original = try await fixture(sandbox(), format: format)
            }
            let entry = try XCTUnwrap(store.addRecording(at: original.url))
            let item = try XCTUnwrap(store.records.first)
            XCTAssertEqual(item.id, entry.id)
            XCTAssertTrue(HistoryFilter.all.includes(item))
            XCTAssertTrue(HistoryFilter.video.includes(item))
            XCTAssertEqual(HistoryFilter.file.includes(item), format == .gif)
            XCTAssertFalse(HistoryFilter.image.includes(item))
            XCTAssertEqual(HistoryAction.primary(for: item), .copy)
            XCTAssertEqual(HistoryAction.previewTitle(for: item, in: store), "播放录制")
            let card = try XCTUnwrap(HistoryRecording(item: item, urls: [entry.url], store: store))
            XCTAssertEqual(card.format, format)
            XCTAssertTrue(card.canPreview(in: store))
            let poster = await card.thumbnail(in: store)
            if original.hasPoster {
                let image = try XCTUnwrap(poster)
                let pixels = try XCTUnwrap(StillFormat.pixels(of: image))
                XCTAssertLessThanOrEqual(max(pixels.width, pixels.height), 448)
                try check(pixels, blue: false)
            }
            let preview = await card.clip(in: store)
            let clip = try XCTUnwrap(preview)
            XCTAssertEqual(clip.url, entry.url)
            XCTAssertEqual(clip.duration, original.duration, accuracy: 0.01)
            if format != .mp4 { try check(try await clip.frame(at: 1.1), blue: true) }
        }
    }

    @MainActor func testOlderRecordingRemainsAvailableAndRechecksRevisionAndOwnership() async throws {
        let store = HistoryStore(directory: try sandbox(), days: 7)
        let original = try await fixture(sandbox(), format: .gif)
        let entry = try XCTUnwrap(store.addRecording(at: original.url))
        let item = try XCTUnwrap(store.records.first)
        let card = try XCTUnwrap(HistoryRecording(item: item, urls: [entry.url], store: store))
        XCTAssertNil(HistoryRecording(item: item, urls: [entry.url, original.url], store: store))
        for i in 0..<5 { store.add(.text("Other \(i)"), source: "Test") }
        XCTAssertTrue(card.canPreview(in: store))
        XCTAssertNotNil(HistoryRecording(item: item, urls: [entry.url], store: store))
        let thumbnail = await card.thumbnail(in: store)
        XCTAssertNotNil(thumbnail)
        let saved = try XCTUnwrap(store.addRecording(at: original.url, replacing: item.id, saved: true))
        XCTAssertEqual(saved.id, entry.id)
        let stale = await card.clip(in: store)
        XCTAssertNil(stale)
        let current = try XCTUnwrap(store.records.first)
        let reference = try XCTUnwrap(HistoryRecording(item: current, urls: [saved.url], store: store))
        XCTAssertFalse(reference.canPreview(in: store))
        let external = await reference.thumbnail(in: store)
        XCTAssertNil(external)
        let externalClip = await reference.clip(in: store)
        XCTAssertNil(externalClip)
        let path = URL(fileURLWithPath: "/Volumes/Offline/KitPetch Example.mp4", isDirectory: false)
        let id = try XCTUnwrap(store.add(.files([path]), source: "Finder"))
        let finder = try XCTUnwrap(store.records.first { $0.id == id })
        XCTAssertTrue(HistoryFilter.video.includes(finder))
        let offline = try XCTUnwrap(HistoryRecording(item: finder, urls: [path], store: store))
        XCTAssertFalse(offline.canPreview(in: store))
        let idle = await offline.artwork(in: store)
        XCTAssertNil(idle)
    }
}

extension RecordingClipTests {
    @MainActor func testDraftUpdatesOneHistoryFileForEachFormatAndCopiesCommittedVersion() async throws {
        _ = NSApplication.shared
        let directory = try sandbox()
        let suite = "RecordingPanelWorkflow." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var prefs = Preferences()
        prefs.completeOnboarding(history: true)
        prefs.save(defaults)
        let store = HistoryStore(directory: directory.appendingPathComponent("history"), days: 30)
        let board = WorkflowBoard()
        let clipboard = ClipboardService(board: board, foreground: { nil }, destination: { nil })
        let owner = AppController(defaults: defaults, store: store, clipboard: clipboard)
        owner.onToast = { _ in }
        for format in [RecordingFormat.mp4, .gif, .mov] {
            let clip = try await (format == .mp4 ? mp4Fixture() : fixture(directory, format: format))
            let progress = CaptureProgress(tool: .video, video: prefs.videoFormat)
            progress.selectFormat(format)
            progress.phase = .starting
            let scratch = try RecordingScratch(format: progress.format, base: directory)
            XCTAssertEqual(scratch.url.pathExtension, format.rawValue)
            try FileManager.default.copyItem(at: clip.url, to: scratch.url)
            XCTAssertTrue(clipboard.write(.text("existing copy")))
            let draft = RecordingDraft(owner: owner, source: scratch, elapsed: 2)
            draft.prepare()
            await draft.waitForPreparation()
            XCTAssertEqual(draft.info.phase, .ready)
            XCTAssertEqual(draft.info.format, format)
            XCTAssertEqual(board.text, "existing copy")
            let entry = try XCTUnwrap(store.records.first)
            XCTAssertTrue(entry.isFile)
            XCTAssertTrue(store.ownsRecording(entry.id))
            let edit = format == .mp4 ? RecordingFrameEdit(sourceSize: clip.size)
                : RecordingFrameEdit(sourceSize: clip.size, crop: CGRect(x: 16, y: 8, width: 64, height: 48),
                                     outputSize: CGSize(width: 32, height: 24))
            draft.commit(0.5...1.5, frameEdit: edit)
            draft.copyFile()
            XCTAssertEqual(draft.playback?.frameEdit, edit)
            await draft.recordingClipboard.waitForUpdate()
            XCTAssertEqual(owner.pendingRecordingUpdates, 0)
            XCTAssertEqual(store.records.map(\.id), [entry.id])
            let url = try XCTUnwrap(store.managedRecordingURL(for: XCTUnwrap(store.records.first)))
            XCTAssertEqual(url.pathExtension, format.rawValue)
            XCTAssertEqual(board.pasteboardItems?.first?.string(forType: .fileURL), url.absoluteString)
            XCTAssertEqual(store.content(entry.id), .files([url]))
            let copied = try await RecordingClip.load(url: url, format: format)
            XCTAssertEqual(copied.size, edit.outputSize)
            XCTAssertEqual(copied.duration, 1, accuracy: 0.01)
            if format == .mov {
                let output = directory.appendingPathComponent("保存.mov")
                try await draft.export(to: output)
                draft.retire()
                XCTAssertEqual(store.content(entry.id), .files([output]))
                XCTAssertFalse(store.ownsRecording(entry.id))
                let exported = try XCTUnwrap(store.records.first)
                XCTAssertTrue(HistoryFilter.video.includes(exported))
                XCTAssertEqual(HistoryAction.previewTitle(for: exported, in: store), "播放")
                XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
                store.delete(entry.id)
                XCTAssertTrue(FileManager.default.fileExists(atPath: output.path))
            } else {
                draft.retire()
                XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
                XCTAssertEqual(store.content(entry.id), .files([url]))
                store.delete(entry.id)
                XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            }
        }
    }
}

extension RecordingClipTests {
    @MainActor func testSyntheticHistoryRecordingLayout() async throws {
        guard let dir = ProcessInfo.processInfo.environment["KITPETCH_LAYOUT_DIR"] else { return }
        let root = URL(fileURLWithPath: dir)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let app = NSApplication.shared
        let appearance = app.appearance
        defer { app.appearance = appearance }
        app.appearance = NSAppearance(named: .aqua)
        var stamp = Date().addingTimeInterval(-22 * 60)
        let store = HistoryStore(directory: try sandbox(), days: 30, now: { stamp })
        let gif = try await fixture(sandbox(), format: .gif, artwork: StillFormat.pixels(of: DesignFixture.schedule()))
        let mp4 = try await mp4Fixture()
        let movie = try await fixture(sandbox(), format: .mov, artwork: StillFormat.pixels(of: DesignFixture.note()))
        let savedURL = try sandbox().appendingPathComponent("项目管理功能操作演示-演示新导航.mov")
        try FileManager.default.copyItem(at: movie.url, to: savedURL)
        store.addRecording(at: savedURL, saved: true)
        stamp.addTimeInterval(4 * 60)
        store.addRecording(at: mp4.url)
        let folder = URL(fileURLWithPath: "/项目资料/培训视频", isDirectory: true)
        let videos = ["设备接入.mp4", "联调测试.mov", "交付验收.MP4"].map {
            folder.appendingPathComponent($0, isDirectory: false)
        }
        stamp.addTimeInterval(6 * 60)
        store.add(.files(videos), source: "Finder")
        stamp.addTimeInterval(4 * 60)
        store.add(.files([folder.appendingPathComponent("网络拓扑演示.mp4", isDirectory: false)]), source: "Finder")
        stamp.addTimeInterval(5 * 60)
        store.addRecording(at: gif.url)
        stamp.addTimeInterval(3 * 60)
        let movieEntry = try XCTUnwrap(store.addRecording(at: movie.url))
        func render<V: View>(_ view: V, _ name: String, _ w: CGFloat, _ h: CGFloat) async throws {
            let host = NSHostingView(rootView: view.environment(\.controlActiveState, .key))
            let window = NSWindow(contentRect: .init(x: 0, y: 0, width: w, height: h),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            host.sizingOptions = []
            window.contentView = host
            window.setContentSize(.init(width: w, height: h))
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(360))
            host.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            XCTAssertGreaterThan(data.count, 4500)
            try data.write(to: root.appendingPathComponent(name + ".png"))
            window.close()
        }
        let panel = HistoryPanelView(store: store, targetName: nil, paused: false, enabled: true, perform: { _,_ in })
        try await render(panel.background(KP.background), "HistoryRecordings", 955, HistoryPanelView.idealHeight)
        try await render(panel, "HistoryRecordingsCompact", 220, HistoryPanelView.idealHeight)
        let videoPanel = HistoryPanelView(store: store, targetName: nil, paused: false, enabled: true,
                                          filter: .video, perform: { _,_ in })
        try await render(videoPanel.background(KP.background), "HistoryVideos", 948, HistoryPanelView.idealHeight)
        try await render(videoPanel.background(KP.background), "HistoryVideosCompact", 220, HistoryPanelView.idealHeight)
        try await render(videoPanel.background(KP.background), "HistoryVideosNarrow", 424, HistoryPanelView.idealHeight)
        try await render(FileSelectionPreview(urls: videos, videos: true, reveal: { _ in }), "VideoSelection", 548, 275)
        let item = try XCTUnwrap(store.records.first)
        XCTAssertEqual(item.id, movieEntry.id)
        let url = try XCTUnwrap(store.managedRecordingURL(for: item))
        let recording = try XCTUnwrap(HistoryRecording(item: item, urls: [url], store: store))
        let playback = HistoryInlinePlayback()
        playback.toggle(recording, in: store)
        let playingPanel = HistoryPanelView(store: store, targetName: nil, paused: false, enabled: true,
                                            playback: playback) { _, _ in XCTFail("Inline playback must stay in the inspector") }
        try await render(playingPanel.background(KP.background), "HistoryRecordingViewer", 955, HistoryPanelView.idealHeight)
        playback.stop()
        app.appearance = NSAppearance(named: .darkAqua)
        try await render(panel.background(KP.background), "HistoryRecordingsDark", 955, HistoryPanelView.idealHeight)
        try await render(videoPanel.background(KP.background), "HistoryVideosDark", 948, HistoryPanelView.idealHeight)
    }
}

extension RecordingClipTests {
    @MainActor func testSyntheticHistoryRecordingPlaybackClick() async throws {
        _ = NSApplication.shared
        let store = HistoryStore(directory: try sandbox(), days: 30)
        let externalURL = try sandbox().appendingPathComponent("External.mp4")
        let external = try XCTUnwrap(store.add(.files([externalURL]), source: "Finder"))
        let mp4 = try await mp4Fixture()
        let mp4Entry = try XCTUnwrap(store.addRecording(at: mp4.url))
        let movie = try await fixture(sandbox(), format: .mov)
        let video = try XCTUnwrap(store.addRecording(at: movie.url))
        let gif = try await fixture(sandbox(), format: .gif)
        let entry = try XCTUnwrap(store.addRecording(at: gif.url))
        let original = store.records
        let playback = HistoryInlinePlayback()
        var calls: [HistoryAction] = []
        var targets: [UUID?] = []
        let panel = HistoryPanelView(store: store, targetName: nil, paused: false, enabled: true,
                                     playback: playback, filter: .file) { action, id in
            calls.append(action)
            targets.append(id)
        }
        let host = NSHostingView(rootView: panel.environment(\.locale, Locale(identifier: "zh-Hans")))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1024, height: HistoryPanelView.idealHeight),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        host.sizingOptions = []
        window.contentView = host
        window.alphaValue = 0
        window.order(.below, relativeTo: 0)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(160))
        host.layoutSubtreeIfNeeded()

        func click(_ x: CGFloat, _ y: CGFloat, count: Int = 1) async throws {
            for index in 1...count {
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    let tap = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: y),
                        modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: window.windowNumber, context: nil, eventNumber: index, clickCount: index, pressure: 1))
                    window.sendEvent(tap)
                }
                try await Task.sleep(for: .milliseconds(55))
                host.layoutSubtreeIfNeeded()
            }
        }
        func choose(_ filter: HistoryFilter) async throws {
            let filters = HistoryFilter.allCases
            let index = try XCTUnwrap(filters.firstIndex(of: filter))
            let pitch = CGFloat(342 - 4) / CGFloat(filters.count + 1)
            let x = HistoryPanelLayout.inset + 4 + 320 + 10 + (CGFloat(index) + 0.5) * pitch
            try await click(x, host.bounds.height - HistoryPanelView.headerHeight / 2)
        }
        func observer(in view: NSView) -> HistoryKeyEvents.Observer? {
            if let keys = view as? HistoryKeyEvents.Observer { return keys }
            for child in view.subviews {
                if let keys = observer(in: child) { return keys }
            }
            return nil
        }
        func space() async throws {
            // Keep events in the synthetic window even when XCTest has no keyboard focus.
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49))
            let handle = try XCTUnwrap(observer(in: host)?.handler)
            XCTAssertTrue(handle(event, false))
            try await Task.sleep(for: .milliseconds(55))
            host.layoutSubtreeIfNeeded()
        }
        func previewPixel() throws -> NSColor {
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            return try XCTUnwrap(bitmap.colorAt(x: bitmap.pixelsWide * 2 / 3,
                                                y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB))
        }
        func assertPlaying(_ id: UUID, line: UInt = #line) async throws {
            for _ in 0..<50 where !playback.playing { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertEqual(playback.current?.id, id, line: line)
            XCTAssertTrue(playback.playing, line: line)
        }

        // The card's play button starts here. Sending .preview to the controller
        // would instead open a separate Quick Look window.
        XCTAssertNil(playback.current)
        try await click(410, 92)
        try await assertPlaying(entry.id)
        // A second, nearby-in-time click on a distant part of the video
        // should pause, never combine with the play button to copy the file.
        try await click(696, 205)
        XCTAssertFalse(playback.playing)
        XCTAssertEqual(playback.current?.id, entry.id)
        // Inspect only this private hosting view. The second GIF frame must
        // actually reach the inspector instead of leaving a static red poster.
        XCTAssertGreaterThan(try previewPixel().redComponent, 0.8)
        try await space()
        try await assertPlaying(entry.id)
        for _ in 0..<25 {
            try await Task.sleep(for: .milliseconds(80))
            let pixel = try previewPixel()
            if pixel.blueComponent > 0.8 && pixel.redComponent < 0.2 { break }
        }
        let second = try previewPixel()
        XCTAssertLessThan(second.redComponent, 0.2)
        XCTAssertGreaterThan(second.blueComponent, 0.8)
        XCTAssertTrue(calls.isEmpty)
        try await click(960, 39)
        XCTAssertEqual(calls, [.copy])
        XCTAssertEqual(targets, [entry.id])

        try await choose(.video)
        XCTAssertNil(playback.current)
        XCTAssertFalse(playback.playing)
        try await click(120, 291) // GIF remains the first result in Videos.
        try await click(410, 92)
        try await assertPlaying(video.id)
        try await space()
        XCTAssertFalse(playback.playing)
        try await click(526, 39) // Fixed preview action next to Show in Finder.
        try await assertPlaying(video.id)
        try await click(960, 39)
        XCTAssertEqual(calls, [.copy, .copy])
        XCTAssertEqual(targets, [entry.id, video.id])

        try await click(120, 229) // Selecting MP4 stops MOV without autoplaying.
        XCTAssertNil(playback.current)
        XCTAssertFalse(playback.playing)
        try await space()
        XCTAssertEqual(playback.current?.id, mp4Entry.id)
        // A machine without a working H.264 decoder must stay in this panel too.
        if mp4.hasPoster { try await assertPlaying(mp4Entry.id) }
        XCTAssertEqual(calls, [.copy, .copy])
        try await click(120, 229, count: 2)
        XCTAssertEqual(calls, [.copy, .copy, .copy])
        XCTAssertEqual(targets.last, mp4Entry.id)

        try await click(120, 167) // A missing external file fails inside the inspector.
        XCTAssertNil(playback.current)
        XCTAssertFalse(playback.playing)
        try await space()
        XCTAssertEqual(playback.current?.id, external)
        XCTAssertTrue(playback.failed)
        XCTAssertEqual(calls, [.copy, .copy, .copy])
        try await choose(.file)
        try await click(960, 39)
        XCTAssertEqual(calls, [.copy, .copy, .copy, .copy])
        XCTAssertEqual(targets, [entry.id, video.id, mp4Entry.id, entry.id])
        XCTAssertEqual(store.records, original)

        // Saving the same record as an external file revokes access to its old
        // managed copy even though the selection UUID does not change.
        try await space()
        try await assertPlaying(entry.id)
        let saved = try XCTUnwrap(store.addRecording(at: gif.url, replacing: entry.id, saved: true))
        XCTAssertEqual(saved.id, entry.id)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(playback.current)
        XCTAssertFalse(playback.playing)
        try await space()
        try await assertPlaying(entry.id)
        XCTAssertEqual(calls.last, .copy)
        XCTAssertEqual(targets.last, entry.id)
        XCTAssertFalse(store.ownsRecording(entry.id))

        // A real double-click on the same point in the picture still copies.
        try await choose(.video)
        try await click(120, 291)
        let beforeDoubleClick = calls.count
        try await click(696, 205, count: 2)
        XCTAssertEqual(Array(calls.dropFirst(beforeDoubleClick)), [.copy])
        XCTAssertEqual(targets.last, video.id)
    }
}
