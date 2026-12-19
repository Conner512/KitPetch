import AppKit
import XCTest
@testable import KitPetch

final class FilePanelTests: XCTestCase {
    @MainActor func testFileFilterAndDefaultActionDoNotTreatImageFilesAsPixelsOrText() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = HistoryStore(directory: dir, days: 30)
        let png = try XCTUnwrap(DesignFixture.note().outputPNG())
        let url = dir.appendingPathComponent("报价单.png", isDirectory: false)
        let text = try XCTUnwrap(store.add(.text(url.path), source: "TextEdit"))
        let image = try XCTUnwrap(store.add(.image(png), source: "预览"))
        let file = try XCTUnwrap(store.add(.files([url]), source: "Finder"))
        let group = try XCTUnwrap(store.add(.files([url, dir]), source: "Finder"))
        func matches(_ filter: HistoryFilter) -> [UUID] {
            store.records.filter { filter.includes($0) }.map(\.id)
        }
        XCTAssertEqual(matches(.all), [group, file, image, text])
        XCTAssertEqual(matches(.file), [group, file])
        XCTAssertEqual(matches(.video), [])
        XCTAssertEqual(matches(.image), [image])
        XCTAssertEqual(matches(.text), [text])
        for row in store.records {
            XCTAssertEqual(HistoryAction.primary(for: row), row.isFile ? .copy : .paste)
            if row.isFile {
                XCTAssertTrue(HistoryDrag.provider(for: row, store: store).registeredTypeIdentifiers.isEmpty)
            }
        }
    }

    @MainActor func testVideoFilterKeepsMixedFilesAndGIFsOutAndPreservesVideoGroups() throws {
        XCTAssertEqual(HistoryFilter.allCases, [.all, .text, .image, .file, .video])
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = HistoryStore(directory: dir, days: 30)
        let base = URL(fileURLWithPath: "/Volumes/Offline/培训", isDirectory: true)
        let mp4 = base.appendingPathComponent("操作说明.Mp4", isDirectory: false)
        let mov = base.appendingPathComponent("联调.mov", isDirectory: false)
        let gif = base.appendingPathComponent("演示.gif", isDirectory: false)
        let folder = base.appendingPathComponent("备份.mp4", isDirectory: true)
        let single = try XCTUnwrap(store.add(.files([mp4]), source: "Finder"))
        let group = try XCTUnwrap(store.add(.files([mov, mp4]), source: "Finder"))
        let mixed = try XCTUnwrap(store.add(.files([mp4, gif]), source: "Finder"))
        let animation = try XCTUnwrap(store.add(.files([gif]), source: "Finder"))
        let directory = try XCTUnwrap(store.add(.files([folder]), source: "Finder"))
        XCTAssertEqual(store.records.filter(HistoryFilter.video.includes).map(\.id), [group, single])
        XCTAssertEqual(store.records.filter(HistoryFilter.file.includes).map(\.id), [directory, animation, mixed])
        XCTAssertEqual(store.content(group), .files([mov, mp4]))
        XCTAssertEqual(store.content(mixed), .files([mp4, gif]))
        XCTAssertEqual(HistoryVideoFormatBadge(url: mp4, compact: false).format, "MP4")
        XCTAssertEqual(HistoryVideoFormatBadge(url: mov, compact: true).format, "MOV")
        XCTAssertEqual(store.records.filter {
            HistoryFilter.video.includes($0) && store.matches($0.id, query: "联调")
        }.map(\.id), [group])
        for item in store.records where item.isVideo {
            XCTAssertEqual(HistoryAction.primary(for: item), .copy)
            XCTAssertEqual(HistoryAction.previewTitle(for: item, in: store), "查看位置")
            XCTAssertFalse(store.ownsRecording(item.id))
            XCTAssertNil(store.managedRecordingURL(for: item))
            XCTAssertNil(HistoryRecording(item: item, urls: [mp4], store: store))
        }
    }

    func testFileCardStaysInsideShortDock() {
        for width: CGFloat in [220, 250, 259, 260, 423, 424, 500, 589, 590, 819, 820, 1200] {
            let card = HistoryPanelLayout.cardWidth(panelWidth: width)
            XCTAssertGreaterThanOrEqual(card, 196)
            XCTAssertLessThanOrEqual(card + HistoryPanelLayout.inset * 2, width)
            if width < HistoryPanelLayout.menuThreshold {
                XCTAssertLessThanOrEqual(card, 270)
            } else {
                XCTAssertLessThanOrEqual(card * 2 + HistoryPanelLayout.spacing + 2 * HistoryPanelLayout.inset, width)
            }
        }
    }
}
