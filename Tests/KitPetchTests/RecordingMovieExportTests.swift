import AVFoundation
import XCTest
@testable import KitPetch

final class RecordingMovieExportTests: XCTestCase {
    private let natural = CGSize(width: 96, height: 64)
    private let clockwise = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 64, ty: 0)

    // Two independent one-second samples: the upper and lower rows are
    // interchanged in the second. The file can be decoded without VideoToolbox.
    private func fixture(transform: CGAffineTransform = .identity) async throws -> RecordingClip {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("source.mov")
        let format = try MotionJPEG.description(width: 96, height: 64)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: format)
        input.transform = transform
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? RecordingError("测试录制初始化失败") }
        writer.startSession(atSourceTime: .zero)
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 96, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        for index in 0...1 {
            // Red and green above blue and yellow (the bitmap origin is below).
            for q in 0...3 {
                let color = q ^ (2 * index)
                ctx.setFillColor(red: color == 0 || color == 3 ? 1 : 0,
                                 green: color == 1 || color == 3 ? 1 : 0, blue: color == 2 ? 1 : 0, alpha: 1)
                ctx.fill(CGRect(x: (q % 2) * 48, y: (1 - q / 2) * 32, width: 48, height: 32))
            }
            let data = try MotionJPEG.encode(XCTUnwrap(ctx.makeImage()))
            let timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 1),
                presentationTimeStamp: CMTime(value: Int64(index), timescale: 1), decodeTimeStamp: .invalid)
            let sample = try MotionJPEG.sample(data: data, format: format, timing: timing)
            XCTAssertTrue(input.append(sample))
        }
        writer.endSession(atSourceTime: CMTime(value: 2, timescale: 1))
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
        return try await RecordingClip.load(url: url, format: .mov)
    }

    private func check(_ image: CGImage, channel: Int) throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let color = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        for i in 0...2 {
            if i == channel { XCTAssertGreaterThan(color[i], 220) }
            else { XCTAssertLessThan(color[i], 35) }
        }
    }

    func testCropAndResizePreserveTrimmedStaticFramesAndSource() async throws {
        let clip = try await fixture()
        let original = try Data(contentsOf: clip.url)
        let edit = RecordingFrameEdit(sourceSize: natural, crop: CGRect(x: 0, y: 0, width: 48, height: 32),
                                      outputSize: CGSize(width: 24, height: 16))
        let output = clip.url.deletingLastPathComponent().appendingPathComponent("edited.mov")
        try await clip.export(range: 0.25...1.75, frameEdit: edit, to: output)
        let saved = try await RecordingClip.load(url: output, format: .mov)
        XCTAssertEqual(saved.size, edit.outputSize)
        XCTAssertEqual(saved.duration, 1.5, accuracy: 0.01)
        try check(saved.poster, channel: 0)
        let last = try await saved.frame(at: saved.duration)
        try check(last, channel: 2)
        XCTAssertEqual(try Data(contentsOf: clip.url), original)
        let tracks = try await AVURLAsset(url: output).loadTracks(withMediaType: .audio)
        XCTAssertTrue(tracks.isEmpty)
    }

    func testFullRangeResizePreservesTheRequestedRetinaDimensions() async throws {
        let clip = try await fixture()
        let edit = RecordingFrameEdit(sourceSize: natural, outputSize: CGSize(width: 2016, height: 1344))
        let output = clip.url.deletingLastPathComponent().appendingPathComponent("larger.mov")
        try await clip.export(range: clip.fullRange, frameEdit: edit, to: output)
        let saved = try await RecordingClip.load(url: output, format: .mov)
        XCTAssertEqual(saved.size, edit.outputSize)
        XCTAssertEqual(saved.poster.width, 2016)
        XCTAssertEqual(saved.poster.height, 1344)
        XCTAssertEqual(saved.duration, 2, accuracy: 0.01)
    }

    func testPortraitMovieKeepsOrientationOnCopyAndUsesDisplayCoordinatesForCrop() async throws {
        let clip = try await fixture(transform: clockwise)
        XCTAssertEqual(clip.size, CGSize(width: 64, height: 96))
        let edit = RecordingFrameEdit(sourceSize: clip.size, crop: CGRect(x: 0, y: 0, width: 32, height: 48),
                                      outputSize: CGSize(width: 16, height: 24))
        try check(edit.render(clip.poster), channel: 2)
        let dir = clip.url.deletingLastPathComponent()
        let cut = dir.appendingPathComponent("trim.mov")
        try await clip.export(range: 0.25...0.75, to: cut)
        let trimmed = try await RecordingClip.load(url: cut, format: .mov)
        XCTAssertEqual(trimmed.size, clip.size)
        try check(edit.render(trimmed.poster), channel: 2)
        let portrait = dir.appendingPathComponent("portrait.mov")
        try await clip.export(range: 0.5...1.5, frameEdit: edit, to: portrait)
        let saved = try await RecordingClip.load(url: portrait, format: .mov)
        XCTAssertEqual(saved.size, edit.outputSize)
        try check(saved.poster, channel: 2)
        let last = try await saved.frame(at: 0.8)
        try check(last, channel: 0)
    }

    func testAVCompositionMapsCropFromUprightPixelsToTheOutputCanvas() async throws {
        let clip = try await fixture(transform: clockwise)
        let asset = AVURLAsset(url: clip.url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let geometry = try RecordingMovieFrame(naturalSize: natural, preferredTransform: clockwise)
        let edit = RecordingFrameEdit(sourceSize: geometry.size, crop: CGRect(x: 32, y: 48, width: 32, height: 48),
                                      outputSize: CGSize(width: 48, height: 72))
        let composition = geometry.composition(for: track, duration: CMTime(value: 2, timescale: 1), edit: edit)
        XCTAssertEqual(composition.renderSize, edit.outputSize)
        XCTAssertEqual(composition.sourceTrackIDForFrameTiming, track.trackID)
        XCTAssertEqual(composition.colorPrimaries, AVVideoColorPrimaries_ITU_R_709_2)
        XCTAssertEqual(composition.colorTransferFunction, RecordingVideoColor.h264[AVVideoTransferFunctionKey])
        XCTAssertEqual(composition.colorYCbCrMatrix, AVVideoYCbCrMatrix_ITU_R_709_2)
        let source = try await track.load(.formatDescriptions)
        let tagged = geometry.composition(for: track, duration: CMTime(value: 2, timescale: 1),
                                          edit: edit, source: try XCTUnwrap(source.first))
        XCTAssertEqual(tagged.colorTransferFunction, kCVImageBufferTransferFunction_sRGB as String)
        XCTAssertEqual(tagged.colorYCbCrMatrix, AVVideoYCbCrMatrix_ITU_R_601_4)
        let instruction = try XCTUnwrap(composition.instructions.first as? AVVideoCompositionInstruction)
        let layer = try XCTUnwrap(instruction.layerInstructions.first)
        var transform = CGAffineTransform.identity, crop = CGRect.zero
        XCTAssertTrue(layer.getTransformRamp(for: .zero, start: &transform, end: nil, timeRange: nil))
        XCTAssertTrue(layer.getCropRectangleRamp(for: .zero, startCropRectangle: &crop,
                                                 endCropRectangle: nil, timeRange: nil))
        XCTAssertEqual(crop, CGRect(x: 48, y: 0, width: 48, height: 32))
        XCTAssertEqual(crop.applying(transform), CGRect(origin: .zero, size: edit.outputSize))
    }
}
