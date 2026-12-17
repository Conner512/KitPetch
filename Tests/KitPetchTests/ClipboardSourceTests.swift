import AppKit
import XCTest
@testable import KitPetch

/// Metadata-only fixtures. No general pasteboard, app launches or file reads.
final class ClipboardSourceTests: XCTestCase {
    private let cleanShot = "pl.maketheweb.cleanshotx"
    private let shottr = "cc.ffitch.shottr"
    private let front = ClipboardForeground(pid: 33, bundleID: "example.editor", name: "Editor")
    private let sampleName = "CleanShot 2026-12-17 at 13.26.45.png"

    @MainActor func testBitmapSourceIgnoresUnrelatedForegroundAndResolvesHelperAliases() {
        for (app, label) in [
            (cleanShot, "CleanShot X"), (cleanShot + ".Helper", "CleanShot X"),
            (cleanShot + ".AnnotateShareExtension", "CleanShot X"), (shottr, "Shottr"),
            ("com.Snipaste", "Snipaste"), ("com.zzd.Xnip", "Xnip"),
            ("com.depthpicture.PixPin", "PixPin"), ("com.TechSmith.Snagit", "Snagit")
        ] {
            let result = ClipboardSource.identify(origins: [app.uppercased()], types: [.png],
                                                  stable: front, fileURL: nil)
            XCTAssertEqual(result.label, label)
            XCTAssertEqual(ClipboardSource.displayLabel(app), label)
            XCTAssertTrue(result.excludedIDs.contains(app.lowercased()))
            XCTAssertTrue(result.excludedIDs.contains("example.editor"))
            if label == "CleanShot X" {
                XCTAssertEqual(result.screenshotBundleID, cleanShot)
                XCTAssertTrue(result.excludedIDs.contains(cleanShot))
            }
        }
        let marker = ClipboardSource.identify(origins: [], types: [.tiff, .init("com.cleanshot.document")],
                                              stable: front, fileURL: nil)
        XCTAssertEqual(marker.screenshotBundleID, cleanShot)
        XCTAssertEqual(marker.label, "CleanShot X")
        XCTAssertEqual(ClipboardSource.displayLabel("前台 · Editor"), "前台 · Editor")
    }

    @MainActor func testImageWithoutReliableEvidenceIsUnknownAndTextKeepsItsHint() {
        for type in [NSPasteboard.PasteboardType.png, .tiff, .init("public.jpeg"), .init("public.heic"),
                     .init("public.heif"), .init("org.webmproject.webp"), .init("com.compuserve.gif")] {
            let result = ClipboardSource.identify(origins: [], types: [type, .init("not." + cleanShot)],
                                                  stable: front, fileURL: nil)
            XCTAssertEqual(result.label, "来源未知")
            XCTAssertNil(result.screenshotBundleID)
        }
        let capture = ClipboardForeground(pid: 99, bundleID: cleanShot, name: "CleanShot X")
        let hint = ClipboardSource.identify(origins: [], types: [.png], stable: capture, fileURL: nil)
        XCTAssertEqual(hint.label, "前台 · CleanShot X")
        XCTAssertNil(hint.screenshotBundleID)
        let text = ClipboardSource.identify(origins: [], types: [.string], stable: front, fileURL: nil)
        XCTAssertEqual(text.label, "前台 · Editor")
        let noOrigin = ClipboardSource.identify(origins: [""], types: [.string], stable: front, fileURL: nil)
        XCTAssertEqual(noOrigin.label, "来源未知")
    }

    @MainActor func testDisagreeingMarkersRemainExcludedAndNeverAuthorizeImageReads() {
        for declarations in [[cleanShot], [cleanShot, shottr], ["", cleanShot]] {
            let result = ClipboardSource.identify(origins: declarations,
                                                  types: [.png, .init(shottr + ".capture")],
                                                  stable: front, fileURL: nil)
            XCTAssertEqual(result.label, "来源未知")
            XCTAssertNil(result.screenshotBundleID)
            XCTAssertTrue(result.excludedIDs.isSuperset(of: [cleanShot, shottr]))
        }
    }

    @MainActor func testFileNamesAreWeakAndFinderWinsOverBitmapAndToolMarkers() {
        let url = URL(fileURLWithPath: "/Users/example/Desktop/" + sampleName, isDirectory: false)
        XCTAssertEqual(ClipboardSource.screenshotFilename(url), cleanShot)
        XCTAssertNil(ClipboardSource.screenshotDirectory(url))
        let weak = ClipboardSource.identify(origins: [], types: [.png, .fileURL], stable: front, fileURL: url)
        XCTAssertNil(weak.screenshotBundleID)
        XCTAssertEqual(weak.label, "来源未知")
        XCTAssertTrue(weak.excludedIDs.contains(cleanShot))
        let anonymous = ClipboardSource.identify(origins: [""], types: [.png, .fileURL], stable: front, fileURL: url)
        XCTAssertNil(anonymous.screenshotBundleID)
        XCTAssertEqual(anonymous.label, "来源未知")
        XCTAssertTrue(anonymous.excludedIDs.contains(cleanShot))
        let finder = ClipboardSource.identify(origins: ["com.apple.finder"], types: [.png, .fileURL],
                                              stable: front, fileURL: url)
        XCTAssertNil(finder.screenshotBundleID)
        XCTAssertEqual(finder.label, "访达")
        XCTAssertFalse(finder.excludedIDs.contains(cleanShot))
        let marked = ClipboardSource.identify(origins: [],
            types: [.png, .fileURL, .init(cleanShot + ".image"), .init("com.apple.finder.node")],
            stable: front, fileURL: url)
        XCTAssertNil(marked.screenshotBundleID)
        XCTAssertEqual(marked.label, "访达")
    }

    @MainActor func testRecognizedTemporaryDirectoriesAndDateFormatsRequireLocalImage() {
        let root = FileManager.default.temporaryDirectory
        for (relative, id) in [
            ("temporary/" + sampleName, cleanShot),
            ("CleanShot X/\(UUID().uuidString).png", cleanShot),
            ("Snipaste_2026-12-17_13-26-45.png", "com.snipaste"),
            ("Xnip2026-12-17_13-26-45.png", "com.zzd.xnip"),
            ("Shottr 2026-12-17 at 13.26.45.webp", shottr),
            ("PixPin_2026-12-17_13-26-45.jpg", "com.depthpicture.pixpin")
        ] {
            let url = root.appendingPathComponent(relative, isDirectory: false)
            XCTAssertEqual(ClipboardSource.screenshotDirectory(url), root, relative)
            let result = ClipboardSource.identify(origins: [], types: [.fileURL], stable: front, fileURL: url)
            XCTAssertEqual(result.screenshotBundleID, id)
            XCTAssertTrue(result.excludedIDs.contains(id))
        }
        for path in ["CleanShot report.png", "CleanShot 2026-14-17 at 13.50.99.png",
                     "notCleanShot/\(sampleName).gif", "CleanShot X/clip.mp4", "random/notes.jpg"] {
            XCTAssertNil(ClipboardSource.screenshotDirectory(root.appendingPathComponent(path, isDirectory: false)))
        }
        let other = URL(fileURLWithPath: root.path + "-other/" + sampleName, isDirectory: false)
        XCTAssertNil(ClipboardSource.screenshotDirectory(other))
    }

    func testCleanShotMediaLayoutIsNarrowAndTwelveHourClockIsAccepted() {
        let base = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/CleanShot/media", isDirectory: true)
        let file = base.appendingPathComponent("media_7Qx4Vd/CleanShot 2026-09-10 at 7.39.56 PM@2x.png", isDirectory: false)
        XCTAssertEqual(ClipboardSource.screenshotDirectory(file), base)
        for path in ["media_7Qx4Vd/note.png", "other/" + sampleName, sampleName, "media_7Qx4Vd/folder/" + sampleName,
                     "media_7Qx4Vd/Shottr 2026-12-17 at 13.26.45.png"] {
            XCTAssertNil(ClipboardSource.screenshotDirectory(base.appendingPathComponent(path, isDirectory: false)))
        }
    }
}
