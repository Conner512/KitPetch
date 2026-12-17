import AppKit
import ImageIO
import Combine
import XCTest
@testable import KitPetch

/// This source is local to the test. No calls go to Music or the system notification center.
@MainActor
private final class SyntheticMusic: AppleMusicSource {
    var pid: pid_t? = 71
    var receive: ((AppleMusicUpdate) -> Void)?
    var calls: [(pid_t, AppleMusicCommand?, Bool)] = []
    var value: AppleMusicTrack?
    var response: CheckedContinuation<AppleMusicTrack?, Error>?
    var completed = 0
    var hold = false
    var denied = false
    var artworkRequests: [AppleMusicTrack] = []
    var currentLookups: [Bool] = []
    var artworkResponse: ((AppleMusicTrack) async throws -> Data?)?
    var embedded: Data?
    var embeddedRequests = 0

    func artwork(pid: pid_t, for track: AppleMusicTrack, preferCurrent: Bool,
                 excluding: [MusicArtwork.Fingerprint]) async throws -> Data? {
        artworkRequests.append(track)
        currentLookups.append(preferCurrent)
        if denied { throw MusicEvents.Issue.permission }
        return try await artworkResponse?(track)
    }

    func embeddedArtwork(pid: pid_t, for track: AppleMusicTrack) async throws -> Data? {
        embeddedRequests += 1
        return embedded
    }

    func observe(_ receive: @escaping @MainActor (AppleMusicUpdate) -> Void) -> AnyCancellable {
        self.receive = receive
        return AnyCancellable { [weak self] in self?.receive = nil }
    }

    func request(pid: pid_t, command: AppleMusicCommand?, prompt: Bool) async throws -> AppleMusicTrack? {
        calls.append((pid, command, prompt))
        defer { completed += 1 }
        if denied { throw NSError(domain: "SyntheticMusic", code: -1743) }
        if hold { return try await withCheckedThrowingContinuation { response = $0 } }
        return value
    }
}

final class AppleMusicTests: XCTestCase {
    private let first = AppleMusicTrack(title: "A", artist: "Demo", isPlaying: true)
    private let second = AppleMusicTrack(title: "B", artist: "Demo", isPlaying: false)

    func testNotificationFieldsAndMusicDictionaryCommands() {
        XCTAssertEqual(AppleMusicUpdate.parse(["Player State": "Playing", "Name": " A ", "Artist": "Demo"]), .changed(first))
        XCTAssertEqual(AppleMusicUpdate.parse(["Player State": "Paused", "Name": "B", "Artist": "Demo"]), .changed(second))
        XCTAssertEqual(AppleMusicUpdate.parse(["Player State": "Stopped", "Name": "Old"]), .changed(nil))
        XCTAssertEqual(AppleMusicUpdate.parse(["Player State": "Paused", "Name": 99]), .refresh)
        XCTAssertEqual(AppleMusicUpdate.parse(nil), .refresh)
        XCTAssertEqual(MusicEvents.eventID(for: .previous), 0x50726576) // Prev
        XCTAssertEqual(MusicEvents.eventID(for: .playPause), 0x506c5073) // PlPs
        XCTAssertEqual(MusicEvents.eventID(for: .next), 0x4e657874) // Next
    }

    func testLocalClockClampsAndFreezesWithoutChangingThePlayer() {
        let stamp = Date(timeIntervalSince1970: 100)
        let track = AppleMusicTrack(title: "A", artist: "Demo", isPlaying: true,
                                    duration: 120, position: 18.5, sampledAt: stamp)
        XCTAssertEqual(track.position(at: stamp.addingTimeInterval(-2)), 18.5)
        XCTAssertEqual(track.position(at: stamp.addingTimeInterval(2.5)), 21)
        XCTAssertEqual(track.position(at: stamp.addingTimeInterval(500)), 120)
        let paused = AppleMusicTrack(title: "A", artist: "Demo", isPlaying: false,
                                     duration: 120, position: 18.5, sampledAt: stamp)
        XCTAssertEqual(paused.position(at: stamp.addingTimeInterval(500)), 18.5)
        XCTAssertEqual(AppleMusicTrack(title: "A", artist: "Demo", isPlaying: true,
                                       duration: 60, position: 70).position, 60)
        XCTAssertNil(first.position(at: stamp))
    }

    func testNotificationTimeUnitsAndInvalidProgress() {
        let track = AppleMusicTrack(title: "A", artist: "Demo", isPlaying: true, duration: 123.25)
        XCTAssertEqual(AppleMusicUpdate.parse(["Player State": "Playing", "Name": "A", "Artist": "Demo",
                                                "Total Time": 123250]), .changed(track))
        for invalid in [-1.0, .nan, .infinity, -.infinity, .greatestFiniteMagnitude] {
            let item = AppleMusicTrack(title: "A", artist: "Demo", isPlaying: true,
                                        duration: invalid, position: invalid)
            XCTAssertNil(item.duration)
            XCTAssertNil(item.position(at: Date()))
        }
        let live = AppleMusicTrack(title: "A", artist: "Demo", isPlaying: true, duration: 0, position: 0)
        XCTAssertNil(live.duration)
        XCTAssertEqual(live.position, 0)
    }

    // Task.yield() is not a scheduling barrier. Wait for the actual mock
    // request, continuation or response instead of counting executor turns.
    @MainActor private func waitForMusic(_ ready: () -> Bool, file: StaticString = #filePath,
                                         line: UInt = #line) async {
        let deadline = ContinuousClock.now + .seconds(2)
        while !ready() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for the simulated Music response", file: file, line: line)
                return
            }
            try? await Task.sleep(for: .milliseconds(1))
        }
    }

    @MainActor func testProgressOnlyRefreshesVisibleNotificationsWithoutPrompting() async {
        let source = SyntheticMusic()
        let controller = AppleMusicController(source: source)
        controller.refreshIfAllowed()
        XCTAssertTrue(source.calls.isEmpty)
        source.value = first
        controller.start()
        await waitForMusic { controller.track == first }
        source.receive?(.changed(second))
        XCTAssertEqual(source.calls.count, 1)
        source.value = AppleMusicTrack(title: "B", artist: "Demo", isPlaying: false, duration: 90, position: 20)
        controller.refreshIfAllowed()
        await waitForMusic { controller.track == source.value }
        XCTAssertEqual(controller.track, source.value)
        source.value = AppleMusicTrack(title: "A", artist: "Demo", isPlaying: true, duration: 42, position: 5)
        source.receive?(.changed(first))
        await waitForMusic { controller.track == source.value }
        XCTAssertEqual(controller.track, source.value)
        XCTAssertEqual(source.calls.count, 3)
        XCTAssertTrue(source.calls.allSatisfy { $0.1 == nil && !$0.2 })
        controller.endProgressUpdates()
        source.receive?(.changed(AppleMusicTrack(title: "A", artist: "Demo", isPlaying: false)))
        XCTAssertEqual(controller.track?.duration, 42)
        XCTAssertEqual(controller.track?.position(at: .distantFuture), controller.track?.position)
        source.receive?(.changed(second))
        XCTAssertNil(controller.track?.position)
        XCTAssertEqual(source.calls.count, 3)
        controller.stop()
    }

    @MainActor func testVisibleTimingRequestsCoalesceAndIgnoreMismatchedReplies() async {
        let source = SyntheticMusic()
        let controller = AppleMusicController(source: source)
        source.hold = true
        controller.start()
        controller.refreshIfAllowed()
        await waitForMusic { source.response != nil }
        source.receive?(.changed(first))
        source.receive?(.changed(second))
        source.hold = false
        source.value = AppleMusicTrack(title: "A", artist: "Demo", isPlaying: true, duration: 50, position: 25)
        source.response?.resume(returning: first)
        source.response = nil
        await waitForMusic { source.completed >= 2 }
        XCTAssertEqual(source.calls.count, 2)
        XCTAssertEqual(controller.track, second)
        source.hold = true
        controller.refreshIfAllowed()
        await waitForMusic { source.response != nil }
        source.receive?(.changed(first))
        controller.endProgressUpdates()
        source.response?.resume(returning: second)
        await waitForMusic { source.completed >= 3 }
        XCTAssertEqual(source.calls.count, 3)
        XCTAssertEqual(controller.track, first)
        controller.stop()
    }

    @MainActor func testStartupIsSilentAndControlsUseRunningPlayerOnly() async {
        let source = SyntheticMusic()
        let controller = AppleMusicController(source: source)
        source.value = first
        controller.start()
        controller.start()
        await waitForMusic { controller.track == first }
        XCTAssertEqual(source.calls.count, 1)
        XCTAssertEqual(source.calls.first?.2, false)
        XCTAssertEqual(controller.track, first)
        for command in [AppleMusicCommand.playPause, .next, .previous] {
            source.value = command == .previous ? first : second
            let expected = source.calls.count + 1
            controller.send(command)
            await waitForMusic { source.completed >= expected && controller.track == source.value }
            XCTAssertEqual(controller.track, source.value)
        }
        XCTAssertEqual(source.calls.compactMap { $0.1 }, [.playPause, .next, .previous])
        XCTAssertTrue(source.calls.dropFirst().allSatisfy { $0.0 == 71 && $0.2 })
        source.receive?(.changed(second))
        XCTAssertEqual(controller.track, second)
        source.receive?(.changed(nil))
        XCTAssertNil(controller.track)
        source.pid = nil
        source.receive?(.quit(71))
        controller.send(.next)
        controller.refreshFromUser()
        XCTAssertNil(controller.track)
        XCTAssertEqual(source.calls.count, 4)
        controller.stop()
        XCTAssertNil(source.receive)
    }

    @MainActor func testLateRepliesCannotRestoreOldTitleOrClosedApp() async {
        let source = SyntheticMusic()
        source.hold = true
        let controller = AppleMusicController(source: source)
        controller.start()
        await waitForMusic { source.response != nil }
        XCTAssertNotNil(source.response)
        source.receive?(.changed(second))
        source.response?.resume(returning: first)
        source.response = nil
        await waitForMusic { source.completed >= 1 }
        XCTAssertEqual(controller.track, second)
        controller.refreshFromUser()
        await waitForMusic { source.response != nil }
        XCTAssertNotNil(source.response)
        source.pid = nil
        source.receive?(.quit(71))
        source.response?.resume(returning: first)
        source.response = nil
        await waitForMusic { source.completed >= 2 }
        XCTAssertNil(controller.track)
        source.pid = 72
        source.hold = false
        source.value = first
        source.receive?(.refresh)
        await waitForMusic { controller.track == first }
        source.receive?(.quit(71))
        XCTAssertEqual(controller.track, first)
        controller.stop()
        XCTAssertNil(controller.track)
    }

    @MainActor func testDisabledAndDeniedSourcesDoNotPostCommandsOrFakeState() async {
        let source = SyntheticMusic()
        let controller = AppleMusicController(source: source)
        source.denied = true
        var errors = 0
        controller.onError = { _ in errors += 1 }
        controller.refreshFromUser()
        controller.send(.playPause)
        XCTAssertTrue(source.calls.isEmpty)
        controller.start()
        await waitForMusic { source.completed == 1 }
        XCTAssertEqual(errors, 0)
        source.receive?(.changed(second))
        controller.send(.playPause)
        await waitForMusic { errors == 1 }
        XCTAssertEqual(errors, 1)
        XCTAssertEqual(controller.track, second)
        source.pid = 74
        controller.send(.next)
        XCTAssertEqual(source.calls.count, 2)
        XCTAssertNil(controller.track)
        controller.stop()
    }
}

extension AppleMusicTests {
    @MainActor func testDifferentAlbumRejectsThePreviousCoverEvenWithCorrectNewMetadata() async throws {
        let oldCover = try XCTUnwrap(MusicArtwork.thumbnail(fixture()))
        let newCover = try XCTUnwrap(MusicArtwork.thumbnail(fixture(120, 120)))
        let source = SyntheticMusic()
        let controller = AppleMusicController(source: source, artworkRetryDelays: Array(repeating: .milliseconds(10), count: 5))
        defer { controller.stop() }
        let a = AppleMusicTrack(title: "A", artist: "One", isPlaying: true, album: "First", persistentID: "12")
        let b = AppleMusicTrack(title: "B", artist: "Two", isPlaying: true, album: "Second", persistentID: "34")
        var badPublications = 0
        let token = controller.$track.sink {
            if $0?.title == "B" && $0?.artwork == oldCover { badPublications += 1 }
        }
        defer { token.cancel() }
        source.value = a
        var bReads = 0
        source.artworkResponse = { track in
            if track.title == "A" { return oldCover }
            bReads += 1
            return bReads < 3 ? oldCover : newCover
        }
        controller.start()
        await waitForMusic { controller.track?.artwork == oldCover }
        source.receive?(.changed(b))
        await waitForMusic { controller.track?.artwork == newCover }
        XCTAssertEqual(badPublications, 0, "A stale response must not even flash on the next song")
        XCTAssertEqual(controller.track?.title, "B")
        XCTAssertEqual(source.calls.count, 1)
    }

    func testOnlyMatchingStableIDsBridgeLocalizedArtistNames() {
        let a = AppleMusicTrack(title: "A", artist: "示例", isPlaying: true, album: "Album", persistentID: "0x0012A")
        func other(_ id: String?, _ album: String = "Album") -> AppleMusicTrack {
            .init(title: "A", artist: "Demo", isPlaying: false, album: album, persistentID: id)
        }
        XCTAssertTrue(a.matches(other("12a")))
        XCTAssertFalse(a.matches(other("12b")))
        XCTAssertFalse(a.matches(other("12a", "Other edition")))
        XCTAssertFalse(a.matches(other(nil)))
        XCTAssertNil(other("0000000000000000").persistentID)
        XCTAssertNil(other("missing value").persistentID)
    }

    @MainActor func testSameAlbumCanRecoverFromMemoryButOtherArtistsAndNewPlayersCannot() async throws {
        let image = try XCTUnwrap(MusicArtwork.thumbnail(fixture()))
        let source = SyntheticMusic()
        let controller = AppleMusicController(source: source, artworkRetryDelays: [.milliseconds(3)])
        defer { controller.stop() }
        let a = AppleMusicTrack(title: "A", artist: "One", isPlaying: true, album: "Common")
        let b = AppleMusicTrack(title: "B", artist: "One", isPlaying: true, album: "Common")
        let c = AppleMusicTrack(title: "C", artist: "Two", isPlaying: true, album: "Common")
        source.value = a
        source.artworkResponse = { _ in image }
        controller.start()
        await waitForMusic { controller.track?.artwork == image }
        source.artworkResponse = { _ in nil }
        source.receive?(.changed(b))
        await waitForMusic { controller.track?.artwork == image }
        XCTAssertEqual(controller.track?.title, "B")
        source.receive?(.changed(c))
        await waitForMusic { source.embeddedRequests == 2 }
        XCTAssertNil(controller.track?.artwork)
        source.receive?(.quit(71))
        source.pid = 72
        source.receive?(.changed(a))
        await waitForMusic { source.embeddedRequests == 3 }
        XCTAssertNil(controller.track?.artwork)
    }

    @MainActor func testManualSyncReplacesAnExistingCoverWithoutClearingProgress() async throws {
        let initial = try XCTUnwrap(MusicArtwork.thumbnail(fixture()))
        let corrected = try XCTUnwrap(MusicArtwork.thumbnail(fixture(120, 120)))
        let source = SyntheticMusic()
        let controller = AppleMusicController(source: source, artworkRetryDelays: [.milliseconds(4)])
        defer { controller.stop() }
        source.value = .init(title: "A", artist: "Demo", isPlaying: false, position: 16, album: "Album")
        source.artworkResponse = { _ in initial }
        controller.start()
        await waitForMusic { controller.track?.artwork == initial }
        source.artworkResponse = { _ in corrected }
        controller.refreshFromUser()
        await waitForMusic { controller.track?.artwork == corrected }
        XCTAssertEqual(controller.track?.position, 16)
        XCTAssertEqual(source.calls.map { $0.2 }, [false, true])
        XCTAssertTrue(source.calls.compactMap { $0.1 }.isEmpty)
    }

    @MainActor func testEmbeddedFallbackOnlyRunsOnceAfterMusicMissesAndNeverPrompts() async throws {
        let image = try XCTUnwrap(MusicArtwork.thumbnail(fixture()))
        let source = SyntheticMusic()
        let controller = AppleMusicController(source: source, artworkRetryDelays: [.milliseconds(2), .milliseconds(5)])
        defer { controller.stop() }
        source.value = .init(title: "A", artist: "Demo", isPlaying: true, album: "Album")
        source.artworkResponse = { _ in throw MusicEvents.Issue.failed }
        source.embedded = image
        controller.start()
        await waitForMusic { controller.track?.artwork == image }
        XCTAssertEqual(source.embeddedRequests, 1)
        XCTAssertEqual(source.currentLookups, [false, true])
        XCTAssertEqual(source.calls.map { $0.2 }, [false])
    }

    @MainActor func testInterruptedFirstCoverAndUnstablePicturesAreNotPublished() async throws {
        let previous = try XCTUnwrap(MusicArtwork.thumbnail(fixture()))
        let transient = try XCTUnwrap(MusicArtwork.thumbnail(fixture(120, 120)))
        let correct = try XCTUnwrap(MusicArtwork.thumbnail(fixture(100, 200)))
        let source = SyntheticMusic()
        let controller = AppleMusicController(source: source, artworkRetryDelays: Array(repeating: .milliseconds(12), count: 6))
        defer { controller.stop() }
        var publications: [Data] = []
        let token = controller.$track.sink { if let data = $0?.artwork { publications.append(data) } }
        defer { token.cancel() }
        source.value = .init(title: "A", artist: "One", isPlaying: true, album: "First")
        var steps = [previous, previous, previous, transient, correct, correct]
        source.artworkResponse = { _ in steps.isEmpty ? correct : steps.removeFirst() }
        controller.start()
        await waitForMusic { source.artworkRequests.count == 1 }
        source.receive?(.changed(.init(title: "B", artist: "Two", isPlaying: true, album: "Second")))
        await waitForMusic { controller.track?.artwork == correct }
        XCTAssertEqual(publications, [correct])
    }

    private func fixture(_ width: Int = 320, _ height: Int = 240) throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: 0.15, green: 0.34, blue: 0.79, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let rep = NSBitmapImageRep(cgImage: try XCTUnwrap(context.makeImage()))
        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }

    func testEmbeddedArtworkSpecifierIsScopedToCurrentTrackAndFirstIndex() throws {
        let raw = try MusicEvents.artworkSpecifier()
        func record(_ info: NSAppleEventDescriptor?) throws -> NSAppleEventDescriptor {
            let object = try XCTUnwrap(info)
            XCTAssertEqual(object.descriptorType, DescType(typeObjectSpecifier))
            return try XCTUnwrap(object.coerce(toDescriptorType: DescType(typeAERecord)))
        }
        let picture = try record(MusicEvents.artworkSpecifier(original: false))
        XCTAssertEqual(picture.forKeyword(AEKeyword(keyAEKeyData))?.typeCodeValue, 0x70504354) // pPCT
        let outer = try record(raw)
        XCTAssertEqual(outer.forKeyword(AEKeyword(keyAEKeyData))?.typeCodeValue, 0x70526177) // pRaw
        let image = try record(outer.forKeyword(AEKeyword(keyAEContainer)))
        XCTAssertEqual(image.forKeyword(AEKeyword(keyAEDesiredClass))?.typeCodeValue, 0x63417274) // cArt
        XCTAssertEqual(image.forKeyword(AEKeyword(keyAEKeyForm))?.enumCodeValue, OSType(formAbsolutePosition))
        XCTAssertEqual(image.forKeyword(AEKeyword(keyAEKeyData))?.int32Value, 1)
        let track = try record(image.forKeyword(AEKeyword(keyAEContainer)))
        XCTAssertEqual(track.forKeyword(AEKeyword(keyAEKeyData))?.typeCodeValue, 0x7054726B) // pTrk
    }

    func testArtworkThumbnailBoundsAndRejectsInvalidImages() throws {
        let data = try XCTUnwrap(MusicArtwork.thumbnail(fixture()))
        let image = try XCTUnwrap(NSBitmapImageRep(data: data))
        XCTAssertEqual(image.pixelsWide, 192)
        XCTAssertEqual(image.pixelsHigh, 144)
        XCTAssertNil(MusicArtwork.thumbnail(Data()))
        XCTAssertNil(MusicArtwork.thumbnail(Data("not a cover".utf8)))
        XCTAssertNil(MusicArtwork.thumbnail(Data(count: MusicArtwork.inputLimit + 1)))
        XCTAssertNil(MusicArtwork.thumbnail(try fixture(8193, 1)))
    }

    @MainActor func testArtworkUpdatesWhileFoldedWithoutRefetchingOnTimingOrPause() async throws {
        let cover = try XCTUnwrap(MusicArtwork.thumbnail(fixture()))
        let source = SyntheticMusic()
        let controller = AppleMusicController(source: source)
        source.value = first
        source.artworkResponse = { _ in cover }
        controller.start()
        await waitForMusic { controller.track?.artwork == cover }
        XCTAssertEqual(source.artworkRequests.count, 1)
        source.receive?(.changed(.init(title: "A", artist: "Demo", isPlaying: false)))
        XCTAssertEqual(controller.track?.artwork, cover)
        source.value = AppleMusicTrack(title: "A", artist: "Demo", isPlaying: false, duration: 20, position: 3)
        controller.refreshIfAllowed()
        await waitForMusic { controller.track?.position == 3 }
        XCTAssertEqual(controller.track?.artwork, cover)
        XCTAssertEqual(source.artworkRequests.count, 1)
        controller.endProgressUpdates()
        source.receive?(.changed(second))
        XCTAssertNil(controller.track?.artwork)
        await waitForMusic { controller.track?.artwork == cover }
        XCTAssertEqual(source.artworkRequests.map(\.title), ["A", "B"])
        XCTAssertEqual(source.calls.count, 2)
        source.receive?(.changed(nil))
        XCTAssertNil(controller.track)
        controller.stop()
    }

    @MainActor func testLateArtworkCannotOverwriteNewAlbumOrRestoredPlaybackState() async throws {
        let a = try XCTUnwrap(MusicArtwork.thumbnail(fixture()))
        let b = try XCTUnwrap(MusicArtwork.thumbnail(fixture(120, 120)))
        let source = SyntheticMusic()
        let controller = AppleMusicController(source: source)
        var pending: CheckedContinuation<Data?, Never>?
        var completed = false
        source.artworkResponse = { track in
            guard track.album == "First" else { return b }
            let response = await withCheckedContinuation { pending = $0 }
            completed = true
            return response
        }
        controller.start()
        await waitForMusic { source.completed > 0 }
        source.receive?(.parse(["Name": "A", "Artist": "Demo", "Album": "First", "Player State": "Playing"]))
        await waitForMusic { pending != nil }
        source.receive?(.parse(["Name": "A", "Artist": "Demo", "Album": "Second", "Player State": "Playing"]))
        await waitForMusic { controller.track?.artwork == b }
        source.receive?(.changed(.init(title: "A", artist: "Demo", isPlaying: false, position: 23)))
        pending?.resume(returning: a)
        await waitForMusic { completed }
        XCTAssertEqual(controller.track?.artwork, b)
        XCTAssertEqual(controller.track?.position, 23)
        XCTAssertEqual(controller.track?.isPlaying, false)
        XCTAssertEqual(source.artworkRequests.map(\.album), ["First", "Second", "Second", "Second"])
        controller.stop()
    }

    @MainActor func testSkipRecoversDelayedArtworkWithoutReopeningOrSendingAnotherCommand() async throws {
        let oldCover = try XCTUnwrap(MusicArtwork.thumbnail(fixture()))
        let newCover = try XCTUnwrap(MusicArtwork.thumbnail(fixture(120, 120)))
        let source = SyntheticMusic()
        let controller = AppleMusicController(source: source)
        defer { controller.stop() }
        source.value = first
        var attempts = 0
        source.artworkResponse = { track in
            if track.title == "A" { return oldCover }
            attempts += 1
            return attempts < 3 ? nil : newCover
        }
        controller.start()
        await waitForMusic { controller.track?.artwork == oldCover }
        controller.refreshIfAllowed()
        await waitForMusic { source.completed == 2 }
        source.value = .init(title: "B", artist: "Demo", isPlaying: true, duration: 212, position: 0)
        controller.send(.next)
        await waitForMusic { attempts > 0 }
        XCTAssertEqual(controller.track?.title, "B")
        XCTAssertNil(controller.track?.artwork)
        source.receive?(.changed(.init(title: "B", artist: "Demo", isPlaying: true, duration: 212, position: 1)))
        await waitForMusic { controller.track?.artwork == newCover }
        XCTAssertEqual(controller.track?.position, 1)
        XCTAssertEqual(attempts, 3)
        XCTAssertEqual(source.currentLookups, [false, false, true, false])
        XCTAssertEqual(source.calls.compactMap { $0.1 }, [.next])
        XCTAssertEqual(source.calls.map { $0.2 }, [false, false, true])
    }

    @MainActor func testFoldedRetryUsesLatestMetadataAndKeepsPausedPosition() async throws {
        let cover = try XCTUnwrap(MusicArtwork.thumbnail(fixture()))
        let source = SyntheticMusic()
        let controller = AppleMusicController(source: source, artworkRetryDelays: [.milliseconds(5)])
        let shelf = ShelfState()
        let subscription = controller.$track.removeDuplicates().sink { shelf.track = $0 }
        defer { subscription.cancel(); controller.stop() }
        controller.start()
        await waitForMusic { source.completed == 1 }
        let paused = AppleMusicTrack(title: "A", artist: "Demo", isPlaying: false,
                                     position: 14, album: "Live", persistentID: "ABCD")
        source.artworkResponse = { [weak source] track in
            guard track.persistentID != nil else {
                source?.receive?(.changed(paused))
                throw MusicEvents.Issue.failed
            }
            return cover
        }
        source.receive?(.changed(first))
        await waitForMusic { shelf.cover != nil }
        XCTAssertEqual(shelf.page, .folded)
        XCTAssertEqual(shelf.track?.artwork, cover)
        XCTAssertEqual(shelf.track?.position, 14)
        XCTAssertEqual(shelf.track?.isPlaying, false)
        XCTAssertEqual(source.artworkRequests, [first, paused, paused])
        XCTAssertEqual(source.calls.count, 1)
    }

    @MainActor func testNotificationBeforeSkipReplyKeepsOneRetrySequence() async throws {
        let cover = try XCTUnwrap(MusicArtwork.thumbnail(fixture()))
        let source = SyntheticMusic()
        let controller = AppleMusicController(source: source, artworkRetryDelays: [.milliseconds(20)])
        defer { controller.stop() }
        source.value = first
        var reads = 0
        source.artworkResponse = { track in
            if track.title == "A" { return cover }
            reads += 1
            return reads == 1 ? nil : cover
        }
        controller.start()
        await waitForMusic { controller.track?.artwork != nil }
        source.hold = true
        controller.send(.previous)
        await waitForMusic { source.response != nil }
        source.receive?(.changed(second))
        await waitForMusic { reads > 0 }
        source.response?.resume(returning: second)
        await waitForMusic { controller.track?.artwork == cover && source.completed == 2 }
        XCTAssertEqual(source.currentLookups, [false, false, true])
        XCTAssertEqual(source.calls.compactMap { $0.1 }, [.previous])
    }

    @MainActor func testSkipBackDiscardsOldRetryEvenWhenTitleMatchesAgain() async throws {
        let early = try XCTUnwrap(MusicArtwork.thumbnail(fixture()))
        let fresh = try XCTUnwrap(MusicArtwork.thumbnail(fixture(120, 120)))
        let source = SyntheticMusic()
        let controller = AppleMusicController(source: source, artworkRetryDelays: [.milliseconds(5)])
        defer { controller.stop() }
        var pending: CheckedContinuation<Data?, Never>?
        var returned = false
        var count = 0
        source.artworkResponse = { track in
            guard track.title == "A" else { return nil }
            count += 1
            if count == 1 { return nil }
            if count > 2 { return fresh }
            let data = await withCheckedContinuation { pending = $0 }
            returned = true
            return data
        }
        source.value = first
        controller.start()
        await waitForMusic { pending != nil }
        source.receive?(.changed(second))
        await waitForMusic { source.artworkRequests.last?.title == "B" }
        source.receive?(.changed(first))
        await waitForMusic { controller.track?.artwork == fresh }
        pending?.resume(returning: early)
        await waitForMusic { returned }
        XCTAssertEqual(controller.track?.artwork, fresh)
        XCTAssertEqual(count, 3)
    }

    @MainActor func testNoArtworkStopsAtLimitAndSameTrackEventsDoNotResetBudget() async throws {
        let source = SyntheticMusic()
        let controller = AppleMusicController(source: source, artworkRetryDelays: [.milliseconds(2), .milliseconds(4)])
        defer { controller.stop() }
        source.value = first
        controller.start()
        await waitForMusic { source.artworkRequests.count >= 3 }
        for _ in 0..<10 { source.receive?(.changed(first)) }
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(source.artworkRequests.count, 3)
        XCTAssertEqual(source.calls.count, 1)
        XCTAssertNil(controller.track?.artwork)
        let cover = try XCTUnwrap(MusicArtwork.thumbnail(fixture()))
        source.artworkResponse = { _ in cover }
        controller.refreshFromUser()
        await waitForMusic { controller.track?.artwork == cover }
        XCTAssertEqual(source.artworkRequests.count, 4)
    }

    @MainActor func testUserSyncDuringFirstReadIsCoalescedAndNotLost() async throws {
        let cover = try XCTUnwrap(MusicArtwork.thumbnail(fixture()))
        let source = SyntheticMusic()
        let controller = AppleMusicController(source: source, artworkRetryDelays: [])
        defer { controller.stop() }
        var pending: CheckedContinuation<Data?, Never>?
        source.value = first
        source.artworkResponse = { _ in await withCheckedContinuation { pending = $0 } }
        controller.start()
        await waitForMusic { pending != nil }
        source.artworkResponse = { _ in cover }
        controller.refreshFromUser()
        await waitForMusic { source.completed == 2 }
        controller.refreshIfAllowed()
        await waitForMusic { source.completed == 3 }
        XCTAssertEqual(source.artworkRequests.count, 1)
        pending?.resume(returning: nil)
        await waitForMusic { controller.track?.artwork == cover }
        XCTAssertEqual(source.artworkRequests.count, 2)
    }

    @MainActor func testStopQuitAndPIDChangePreventDelayedLookups() async throws {
        for event in ["stop", "quit", "pid", "empty"] {
            let source = SyntheticMusic()
            let controller = AppleMusicController(source: source, artworkRetryDelays: [.milliseconds(10)])
            defer { controller.stop() }
            source.value = first
            controller.start()
            await waitForMusic { !source.artworkRequests.isEmpty }
            switch event {
            case "stop": controller.stop()
            case "quit": source.receive?(.quit(71))
            case "pid": source.pid = 72
            default: source.receive?(.changed(nil))
            }
            try await Task.sleep(for: .milliseconds(30))
            XCTAssertEqual(source.artworkRequests.count, 1, event)
            XCTAssertNil(controller.track?.artwork)
        }
    }

    @MainActor func testCoverReleasedLateCanBeRecoveredByOpeningMusic() async throws {
        let cover = try XCTUnwrap(MusicArtwork.thumbnail(fixture()))
        let source = SyntheticMusic()
        let controller = AppleMusicController(source: source)
        source.value = first
        controller.start()
        await waitForMusic { source.artworkRequests.count == 1 }
        XCTAssertNil(controller.track?.artwork)
        source.artworkResponse = { _ in cover }
        controller.refreshIfAllowed()
        await waitForMusic { controller.track?.artwork == cover }
        XCTAssertEqual(source.artworkRequests.count, 2)
        XCTAssertEqual(source.calls.map { $0.2 }, [false, false])
        controller.stop()
    }

    @MainActor func testArtworkRetryAfterManualAuthorizationAndCleanupOnQuit() async throws {
        let source = SyntheticMusic()
        let controller = AppleMusicController(source: source, artworkRetryDelays: [.milliseconds(5)])
        var errors = 0
        controller.onError = { _ in errors += 1 }
        source.denied = true
        controller.start()
        await waitForMusic { source.completed == 1 }
        source.receive?(.changed(first))
        await waitForMusic { source.artworkRequests.count == 1 }
        try await Task.sleep(for: .milliseconds(25))
        XCTAssertEqual(source.artworkRequests.count, 1)
        XCTAssertNil(controller.track?.artwork)
        XCTAssertEqual(errors, 0)
        source.denied = false
        source.value = first
        let cover = try XCTUnwrap(MusicArtwork.thumbnail(fixture()))
        source.artworkResponse = { _ in cover }
        controller.refreshFromUser()
        await waitForMusic { controller.track?.artwork == cover }
        XCTAssertEqual(source.artworkRequests.count, 2)
        XCTAssertEqual(source.calls.map { $0.2 }, [false, true])
        source.receive?(.quit(71))
        XCTAssertNil(controller.track)
        controller.stop()
    }

    @MainActor func testIslandSettingsGrantRefreshesPlaybackAndCoverWithoutChangingSongs() async throws {
        let source = SyntheticMusic()
        let cover = try XCTUnwrap(MusicArtwork.thumbnail(fixture()))
        let controller = AppleMusicController(source: source, artworkRetryDelays: [])
        defer { controller.stop() }
        source.denied = true
        source.value = AppleMusicTrack(title: first.title, artist: first.artist, isPlaying: true,
                                       duration: 140, position: 24)
        source.artworkResponse = { _ in cover }
        controller.start()
        await waitForMusic { source.completed == 1 }
        source.receive?(.changed(first))
        await waitForMusic { source.artworkRequests.count == 1 }
        XCTAssertNil(controller.track?.artwork)

        var checks: [Bool] = []
        let access = MusicAuthorization(currentPID: { source.pid }) { pid, prompt in
            XCTAssertEqual(pid, source.pid)
            checks.append(prompt)
            if prompt { source.denied = false }
            return source.denied ? OSStatus(errAEEventWouldRequireUserConsent) : OSStatus(noErr)
        }
        func openSettings() {
            access.update(enabled: true, canPrompt: { true }, onGrant: controller.refreshAfterAuthorization)
        }
        openSettings()
        openSettings()
        await waitForMusic { controller.track?.artwork == cover }
        XCTAssertEqual(access.status, .granted)
        XCTAssertEqual(checks, [false, true])
        XCTAssertEqual(controller.track?.position, 24)
        XCTAssertEqual(controller.track?.isPlaying, true)
        openSettings()
        await waitForMusic { checks.count == 3 }
        XCTAssertEqual(checks, [false, true, false])
        XCTAssertEqual(source.calls.count, 2)
        XCTAssertTrue(source.calls.allSatisfy { $0.1 == nil && !$0.2 })
        source.receive?(.changed(first))
        XCTAssertEqual(source.calls.count, 2)
    }

    @MainActor func testMusicSettingsDoNotLaunchPromptAfterDenialOrPromptOutsideIsland() async {
        var pid: pid_t?
        var answer = OSStatus(errAEEventWouldRequireUserConsent)
        var checks: [Bool] = []
        var grants = 0
        let access = MusicAuthorization(currentPID: { pid }) { _, prompt in
            checks.append(prompt)
            return answer
        }
        func check(enabled: Bool = true, visible: Bool = true) {
            access.update(enabled: enabled, canPrompt: { visible }) { grants += 1 }
        }
        check()
        XCTAssertEqual(access.status, .notRunning)
        pid = 47
        check(enabled: false)
        XCTAssertNil(access.status)
        XCTAssertTrue(checks.isEmpty)
        check(visible: false)
        await waitForMusic { checks.count == 1 }
        answer = OSStatus(errAEEventNotPermitted)
        check()
        await waitForMusic { access.status == .denied }
        XCTAssertEqual(grants, 0)
        answer = OSStatus(noErr)
        check()
        await waitForMusic { access.status == .granted }
        XCTAssertEqual(grants, 1)
        XCTAssertEqual(checks, [false, false, false])
    }

    @MainActor func testMusicPermissionReplyIsIgnoredIfControlsWereDisabled() async {
        var answer: CheckedContinuation<OSStatus, Never>?
        var resolved = false
        let access = MusicAuthorization(currentPID: { 41 }) { _, prompt in
            guard prompt else { return OSStatus(errAEEventWouldRequireUserConsent) }
            defer { resolved = true }
            return await withCheckedContinuation { answer = $0 }
        }
        access.update(enabled: true, canPrompt: { true }) { XCTFail("Late refresh") }
        await waitForMusic { answer != nil }
        XCTAssertEqual(access.status, .requesting)
        access.update(enabled: false, canPrompt: { true }) { XCTFail("Disabled") }
        answer?.resume(returning: OSStatus(noErr))
        await waitForMusic { resolved }
        XCTAssertNil(access.status)
    }

    @MainActor func testAuthorizationDuringStartupReadRefreshesOnceWithoutSendingCommands() async {
        let source = SyntheticMusic()
        let controller = AppleMusicController(source: source, artworkRetryDelays: [])
        defer { controller.stop() }
        source.hold = true
        controller.start()
        await waitForMusic { source.response != nil }
        controller.refreshAfterAuthorization()
        controller.refreshAfterAuthorization()
        source.value = second
        source.hold = false
        source.response?.resume(throwing: MusicEvents.Issue.permission)
        await waitForMusic { controller.track == self.second }
        XCTAssertEqual(source.calls.count, 2)
        XCTAssertTrue(source.calls.allSatisfy { $0.1 == nil && !$0.2 })
    }
}
