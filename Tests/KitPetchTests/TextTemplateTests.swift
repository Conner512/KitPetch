import Foundation
import XCTest
@testable import KitPetch

final class TextTemplateTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("KitPetch-templates-" + UUID().uuidString, isDirectory: true)
    private let day = 86_400.0
    private let report = "今天完成\n\n明天计划\n\n后续跟进\n"

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }

    func testNamedCopySurvivesExpiryClearAndRelaunchWithoutChangingTheSource() throws {
        var time = Date(timeIntervalSince1970: 1_800_000_000)
        let store = HistoryStore(directory: directory, days: 1, now: { time })
        let original = try XCTUnwrap(store.add(.text(report), source: "测试"))
        let records = store.records
        let template = try XCTUnwrap(store.saveTemplate(original, name: " 日报模板  "))
        XCTAssertNotEqual(template, original)
        XCTAssertEqual(store.records, records)
        XCTAssertEqual(store.templateID(for: original), template)
        XCTAssertEqual(store.templates.map(\.id), [template])
        XCTAssertEqual(store.templateName(template), "日报模板")
        XCTAssertTrue(try XCTUnwrap(store.record(template)).isTemplate)
        XCTAssertFalse(try XCTUnwrap(store.record(original)).isTemplate)
        time.addTimeInterval(day)
        XCTAssertFalse(store.accessible(original))
        XCTAssertNil(store.templateID(for: original))
        XCTAssertEqual(store.expiringCount(days: 1), 1)
        store.purge()
        XCTAssertTrue(store.records.isEmpty)
        XCTAssertEqual(store.textPreview(template), report)
        let replacement = try XCTUnwrap(store.add(.text(report), source: "测试"))
        XCTAssertEqual(store.templateID(for: replacement), template)
        XCTAssertTrue(store.clear())
        time.addTimeInterval(400 * day)
        let reopened = HistoryStore(directory: directory, days: 1, now: { time })
        XCTAssertTrue(reopened.records.isEmpty)
        XCTAssertEqual(reopened.templateName(template), "日报模板")
        for _ in 0..<3 {
            guard case .text(var copy) = reopened.content(template) else { return XCTFail("Missing text") }
            XCTAssertEqual(Data(copy.utf8), Data(report.utf8))
            copy += "今天完成了其他工作"
            XCTAssertEqual(reopened.content(template), .text(report))
        }
        XCTAssertTrue(reopened.removeTemplate(template))
        XCTAssertTrue(HistoryStore(directory: directory, days: 1).templates.isEmpty)
    }

    func testFullTextAndNameSearchRenameAndIndependentDeletion() throws {
        let store = HistoryStore(directory: directory, days: 7)
        let body = "  \(String(repeating: "字", count: 1_200))\r\n\u{0}Runbook: Case_99\n"
        let source = try XCTUnwrap(store.add(.text(body), source: "测试"))
        let id = try XCTUnwrap(store.saveTemplate(source, name: "模版一"))
        let initial = try XCTUnwrap(store.record(id))
        XCTAssertTrue(store.isCurrentAndAccessible(initial))
        XCTAssertEqual(store.content(id), .text(body))
        XCTAssertFalse(try XCTUnwrap(store.textPreview(id)).contains("Case_99"))
        XCTAssertTrue(store.matches(id, query: "case_99"))
        XCTAssertTrue(store.matches(id, query: "模版一"))
        XCTAssertFalse(store.matches(source, query: "模版一"))
        XCTAssertTrue(store.renameTemplate(id, name: "新名称"))
        XCTAssertFalse(store.matches(id, query: "模版一"))
        XCTAssertFalse(store.isCurrentAndAccessible(initial))
        XCTAssertTrue(store.matches(id, query: "新名称"))
        XCTAssertEqual(store.saveTemplate(source, name: "报告"), id)
        XCTAssertEqual(store.templates.count, 1)
        XCTAssertEqual(store.templateName(id), "报告")
        store.delete(id)
        XCTAssertEqual(store.content(source), .text(body))
        XCTAssertNil(store.templateID(for: source))
        XCTAssertFalse(store.matches(id, query: "报告"))
        XCTAssertNil(store.content(id))
        XCTAssertNil(store.record(id))
        let newTemplate = try XCTUnwrap(store.saveTemplate(source, name: "报告"))
        store.delete(source)
        XCTAssertEqual(store.content(newTemplate), .text(body))
        XCTAssertNil(store.content(source))
    }

    func testOlderSourcesAndFavouritesRemainUsableAcrossRestartAndRetentionChanges() throws {
        let store = HistoryStore(directory: directory, days: 7)
        let source = try XCTUnwrap(store.add(.text(report), source: "测试"))
        let others = try (1...6).map { try XCTUnwrap(store.add(.text(String($0)), source: "测试")) }
        let id = try XCTUnwrap(store.saveTemplate(source, name: "日报模板"))
        for other in others { XCTAssertNotNil(store.saveTemplate(other, name: "其它")) }
        let item = try XCTUnwrap(store.record(id))
        let reopened = HistoryStore(directory: directory, days: 7)
        XCTAssertTrue(reopened.configure(days: 0))
        XCTAssertEqual(reopened.templates.count, 7)
        XCTAssertTrue(reopened.templates.allSatisfy { reopened.isCurrentAndAccessible($0) })
        XCTAssertTrue(reopened.isCurrentAndAccessible(item))
        XCTAssertEqual(reopened.templateName(id), "日报模板")
        XCTAssertEqual(reopened.templateID(for: source), id)
        XCTAssertEqual(reopened.textPreview(id), report)
        XCTAssertTrue(reopened.matches(id, query: "日报"))
        XCTAssertTrue(reopened.renameTemplate(id, name: "工作日报"))
        XCTAssertFalse(reopened.isCurrentAndAccessible(item))
        XCTAssertEqual(reopened.content(id), .text(report))
        XCTAssertTrue(reopened.removeTemplate(id))
        XCTAssertNil(reopened.templateID(for: source))
        XCTAssertNil(reopened.content(id))
        XCTAssertEqual(reopened.content(source), .text(report))
        XCTAssertEqual(reopened.templates.count, 6)
    }

    func testInvalidNamesNonTextAndStaleSourceCannotCreateOrOverwriteFavourites() throws {
        var time = Date(timeIntervalSince1970: 1_800_000_000)
        let store = HistoryStore(directory: directory, days: 1, now: { time })
        let source = try XCTUnwrap(store.add(.text(report), source: "测试"))
        let path = try XCTUnwrap(store.add(.files([directory]), source: "测试"))
        XCTAssertNil(store.saveTemplate(path, name: "文件"))
        for name in [" ", "多\n行", "bad\u{0}end", String(repeating: "x", count: 81)] {
            XCTAssertNil(store.saveTemplate(source, name: name))
        }
        XCTAssertEqual(HistoryStore.validTemplateName("  👩‍💻 工作日报 "), "👩‍💻 工作日报")
        let id = try XCTUnwrap(store.saveTemplate(source, name: "原有"))
        XCTAssertFalse(store.renameTemplate(id, name: " "))
        time.addTimeInterval(day)
        XCTAssertNil(store.saveTemplate(source, name: "过期"))
        XCTAssertEqual(store.templateName(id), "原有")
        let fresh = try XCTUnwrap(store.add(.text("已移除"), source: "测试"))
        let other = HistoryStore(directory: directory, days: 1, now: { time })
        other.delete(fresh)
        XCTAssertNil(store.saveTemplate(fresh, name: "不应恢复"))
        XCTAssertEqual(store.templates.map(\.id), [id])
    }

    func testBytesAreReservedWithoutEvictingFavouritesOrDroppingClipsOnFailure() throws {
        let store = HistoryStore(directory: directory, days: 0, byteLimit: 12, recordLimit: 2)
        let source = try XCTUnwrap(store.add(.text("12345"), source: "测试"))
        XCTAssertNil(store.saveTemplate(source, name: "日"))
        XCTAssertTrue(store.templates.isEmpty)
        XCTAssertEqual(store.content(source), .text("12345"))
        let id = try XCTUnwrap(store.saveTemplate(source, name: "XY"))
        XCTAssertEqual(store.diskUsage?.textBytes, 12)
        XCTAssertFalse(store.renameTemplate(id, name: "日"))
        XCTAssertEqual(store.templateName(id), "XY")
        XCTAssertNil(store.add(.text("123456"), source: "测试"))
        XCTAssertEqual(store.content(source), .text("12345"))
        for i in 1...4 { XCTAssertNotNil(store.add(.text(String(i)), source: "测试")) }
        XCTAssertEqual(store.records.count, 2)
        XCTAssertNil(store.content(source))
        XCTAssertEqual(store.content(id), .text("12345"))
        XCTAssertEqual(store.diskUsage?.textBytes, 9)
        XCTAssertTrue(store.removeTemplate(id))
        XCTAssertEqual(store.diskUsage?.textBytes, 2)
        XCTAssertNotNil(store.add(.text("123456"), source: "测试"))
    }

    func testLimitConfirmationReservesFavouritesAndRejectsImpossibleReductions() throws {
        let store = HistoryStore(directory: directory, days: 0)
        let mb = 1_024 * 1_024
        let source = try XCTUnwrap(store.add(.text(String(repeating: "x", count: mb)), source: "测试"))
        let plan = try XCTUnwrap(store.previewStorageLimit(mb: 1))
        let id = try XCTUnwrap(store.saveTemplate(source, name: "Clip"))
        XCTAssertFalse(store.applyStorageLimit(plan))
        XCTAssertNil(store.previewStorageLimit(mb: 1))
        let next = try XCTUnwrap(store.previewStorageLimit(mb: 2))
        XCTAssertEqual(next.removalCount, 1)
        XCTAssertTrue(store.applyStorageLimit(next))
        XCTAssertTrue(store.records.isEmpty)
        XCTAssertTrue(store.accessible(id))
        XCTAssertEqual(store.diskUsage?.textBytes, Int64(mb + 4))
    }
}
