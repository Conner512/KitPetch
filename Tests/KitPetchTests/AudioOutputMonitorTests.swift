import XCTest
@testable import KitPetch

/// Only synthetic application records and an injected subscription are used.
final class AudioOutputMonitorTests: XCTestCase {
    private let safari = OutputApp(pid: 100, bundleID: "com.apple.Safari", name: "Safari")
    private let chrome = OutputApp(pid: 200, bundleID: "com.google.Chrome", name: "Chrome")
    private let music = OutputApp(pid: 300, bundleID: "com.apple.Music", name: "Music")

    func testAttributionRequiresAnUnambiguousHost() {
        func resolve(_ pid: pid_t, _ id: String, _ label: String? = nil, extra: [OutputApp] = []) -> OutputApp? {
            OutputApp.owner(pid: pid, bundleID: id, processName: label,
                            apps: [safari, chrome, music] + extra, excluding: 42)
        }
        XCTAssertEqual(resolve(music.pid, ""), music)
        XCTAssertEqual(resolve(11, "com.google.Chrome.helper"), chrome)
        XCTAssertEqual(resolve(12, "com.google.Chrome.helper.renderer"), chrome)
        XCTAssertEqual(resolve(13, "com.apple.Safari.WebContent"), safari)
        XCTAssertEqual(resolve(14, "com.apple.WebKit.GPU", "Safari Graphics and Media"), safari)
        XCTAssertNil(resolve(15, "com.apple.WebKit.GPU", "WebKit Graphics and Media"))
        XCTAssertNil(resolve(16, "com.google.ChromeBackup.helper"))
        XCTAssertNil(resolve(17, "com.google.Chrome.helper", extra: [
            .init(pid: 201, bundleID: chrome.bundleID, name: "Another Chrome")
        ]))
        XCTAssertNil(resolve(42, "com.apple.Music"))
        XCTAssertNil(resolve(0, "com.apple.Music"))
        for id in ["com.apple.finder", "com.apple.systemsoundserver", "com.conner.kitpetch"] {
            XCTAssertNil(resolve(101, id, extra: [.init(pid: 101, bundleID: id, name: "Ignored")]))
        }
    }

    func testFirstEmptyListThenIgnoreShortAlertsAndRepeatEvents() {
        var activity = OutputActivity()
        XCTAssertEqual(activity.sample([], at: 0).changed, [])
        XCTAssertNil(activity.sample([], at: 0.1).changed)
        let brief = activity.sample([chrome], at: 1)
        XCTAssertNil(brief.changed)
        XCTAssertNotNil(brief.recheck)
        XCTAssertNil(activity.sample([], at: 1.2).changed)
        XCTAssertNil(activity.sample([], at: 1.7).recheck)
        XCTAssertNil(activity.sample([chrome], at: 2).changed)
        XCTAssertEqual(activity.sample([chrome], at: 2.6).changed, [chrome])
        XCTAssertNil(activity.sample([chrome], at: 3).changed)
        XCTAssertEqual(activity.sample([], at: 3.5).changed, [])
    }

    func testConcurrentOutputsAreConfirmedIndependentlyAndSortedByPID() {
        var activity = OutputActivity()
        XCTAssertNil(activity.sample([music], at: 0).changed)
        XCTAssertNil(activity.sample([music, chrome], at: 0.4).changed)
        let first = activity.sample([chrome, music, chrome], at: 0.6)
        XCTAssertEqual(first.changed, [music])
        XCTAssertNotNil(first.recheck)
        XCTAssertEqual(activity.sample([music, chrome], at: 1).changed, [chrome, music])
        XCTAssertNil(activity.sample([chrome, chrome, music], at: 1.1).changed)
        XCTAssertEqual(activity.sample([chrome, safari], at: 1.2).changed, [chrome])
        XCTAssertEqual(activity.sample([chrome, safari], at: 1.8).changed, [safari, chrome])
        let replacement = OutputApp(pid: safari.pid, bundleID: "test.New", name: "Different")
        XCTAssertEqual(activity.sample([replacement], at: 2).changed, [])
        XCTAssertEqual(activity.sample([replacement], at: 2.6).changed, [replacement])
    }

    @MainActor func testStopRestartAndDeinitUnsubscribeAndDropPendingCallbacks() {
        var callbacks: [AudioOutputMonitor.Receiver] = []
        var cancellations = 0
        var received: [[OutputApp]] = []
        var monitor: AudioOutputMonitor? = AudioOutputMonitor(subscribe: { callback in
            callbacks.append(callback)
            return { cancellations += 1 }
        })
        monitor?.start { received.append($0) }
        callbacks[0]([chrome])
        monitor?.stop()
        monitor?.stop()
        callbacks[0]([music])
        monitor?.start { received.append($0) }
        callbacks[0]([safari])
        callbacks[1]([music])
        monitor = nil
        callbacks[1]([])
        XCTAssertEqual(received, [[chrome], [music]])
        XCTAssertEqual(cancellations, 2)
    }
}
