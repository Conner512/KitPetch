import AppKit
import XCTest
@testable import KitPetch

final class EditorBackgroundMemoryTests: XCTestCase {
    private let suite = "kitpetch.tests.background.\(UUID().uuidString)"
    private var memory: EditorBackgroundMemory { EditorBackgroundMemory(defaults: UserDefaults(suiteName: suite)!) }

    override func tearDown() {
        memory.defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    func testOptInRestoresLayoutAndStyleUntilDisabled() {
        XCTAssertNil(memory.remembered)
        for style: ShotBackground.Style in [.none, .transparent, .solid(0x00FF22), .gradient(1)] {
            for ratio in ShotBackground.ratios {
                let background = ShotBackground(style: style, padding: 97, cornerRadius: 32,
                                                shadow: 46, ratio: ratio.1, alignment: 7)
                memory.save(background)
                XCTAssertEqual(memory.remembered, background)
            }
        }
        memory.save(nil)
        XCTAssertNil(memory.remembered)
    }

    func testImagesNeverRestoreAndMalformedValuesAreIgnored() throws {
        for style: ShotBackground.Style in [.image, .wallpaper] {
            memory.save(ShotBackground(style: style, padding: 82, blur: 53))
            XCTAssertEqual(memory.remembered, ShotBackground(padding: 82))
        }
        let id = try XCTUnwrap(memory.defaults.persistentDomain(forName: suite)?.keys.first)
        memory.defaults.set(Data("bad".utf8), forKey: id)
        XCTAssertNil(memory.remembered)
        for invalid in [ShotBackground(style: .solid(0xFFFFFFFF)), ShotBackground(style: .gradient(-1)),
                        ShotBackground(padding: 190), ShotBackground(cornerRadius: -1), ShotBackground(shadow: 61),
                        ShotBackground(ratio: 0), ShotBackground(alignment: 9)] {
            memory.save(invalid)
            XCTAssertNil(memory.remembered)
        }
    }

    func testRestorationIsAnInitialStyleAndCannotOverrideExplicitOrOversizedComposition() throws {
        let bitmap = try XCTUnwrap(ShotBackground.bitmap(CGSize(width: 80, height: 60), space: nil)?.makeImage())
        let image = StillFormat.image(bitmap, logicalSize: CGSize(width: 40, height: 30))
        let remembered = ShotBackground(style: .gradient(0), padding: 24)
        let document = EditorDocument(image: image, remembered: remembered)
        XCTAssertEqual(document.state.background, remembered)
        XCTAssertEqual(document.layout.size, CGSize(width: 176, height: 156))
        XCTAssertFalse(document.isModified)
        XCTAssertEqual(EditorDocument(image: image).state.background, .none)
        let window = ShotBackground.wallpaper(bitmap)
        XCTAssertEqual(EditorDocument(image: image, background: window, remembered: remembered).state.background, window)
        let oversized = StillFormat.image(bitmap, logicalSize: CGSize(width: 0.01, height: 0.01))
        XCTAssertEqual(EditorDocument(image: oversized, remembered: remembered).state.background, .none)
    }
}
