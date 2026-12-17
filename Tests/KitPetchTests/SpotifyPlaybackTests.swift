import XCTest
@testable import KitPetch

/// Only synthetic notification payloads. No distributed events or app lookups.
final class SpotifyPlaybackTests: XCTestCase {
    private let instant = Date(timeIntervalSince1970: 100)
    private let song: [String: Any] = [
        "Player State": "Playing", "Name": " Demo ", "Artist": "Example", "Album": "First",
        "Track ID": "spotify:track:one", "Duration": 205_750, "Playback Position": "21.25",
        "Has Artwork": true, "Artwork URL": "https://example.invalid/track"
    ]

    func testMixedTimeUnitsAndLocalClock() throws {
        var state = SpotifyPlaybackState()
        XCTAssertTrue(state.update(song, at: instant))
        let track = try XCTUnwrap(state.track)
        XCTAssertEqual(track.title, "Demo")
        XCTAssertEqual(track.artist, "Example")
        XCTAssertEqual(track.album, "First")
        XCTAssertEqual(track.duration, 205.75)
        XCTAssertEqual(track.position(at: instant.addingTimeInterval(2)), 23.25)
        XCTAssertNil(track.artwork)
        XCTAssertNil(track.persistentID)
    }

    func testPartialPauseAndResumeDoNotLoseTheClock() {
        var state = SpotifyPlaybackState()
        XCTAssertTrue(state.update(song, at: instant))
        XCTAssertTrue(state.update(["Player State": "Paused"], at: instant.addingTimeInterval(4)))
        XCTAssertTrue(state.update(["Player State": "Paused"], at: instant.addingTimeInterval(8)))
        XCTAssertEqual(state.track?.isPlaying, false)
        XCTAssertEqual(state.track?.position(at: .distantFuture), 25.25)
        XCTAssertTrue(state.update(["Player State": "Playing", "Track ID": "spotify:track:one"],
                                   at: instant.addingTimeInterval(14)))
        XCTAssertEqual(state.track?.title, "Demo")
        XCTAssertEqual(state.track?.position(at: instant.addingTimeInterval(16)), 27.25)
    }

    func testChangedIDNeverInheritsPositionOrAlbumEvenWithSameTitle() {
        var state = SpotifyPlaybackState()
        XCTAssertTrue(state.update(song, at: instant))
        XCTAssertTrue(state.update(["Player State": "Paused", "Track ID": "spotify:track:two",
                                    "Name": "Demo", "Artist": "Example"]))
        XCTAssertNil(state.track?.album)
        XCTAssertNil(state.track?.position)
        XCTAssertNil(state.track?.duration)
        XCTAssertTrue(state.update(["Player State": "Playing", "Track ID": "spotify:track:three"]))
        XCTAssertNil(state.track)
    }

    func testStopClearsAndUnknownStatesAreIgnored() {
        var state = SpotifyPlaybackState()
        XCTAssertTrue(state.update(song, at: instant))
        XCTAssertFalse(state.update(nil))
        XCTAssertFalse(state.update(["Player State": "Unknown"]))
        XCTAssertEqual(state.track?.title, "Demo")
        XCTAssertTrue(state.update(["Player State": "Stopped"]))
        XCTAssertNil(state.track)
        XCTAssertTrue(state.update(["Player State": "Paused", "Track ID": "spotify:track:one"]))
        XCTAssertNil(state.track)
    }

    func testInvalidTimingAndExplicitSeek() {
        var state = SpotifyPlaybackState()
        XCTAssertTrue(state.update(["Player State": "Playing", "Name": "A", "Album Artist": "Artist",
                                    "Duration": "NaN", "Playback Position": true], at: instant))
        XCTAssertEqual(state.track?.artist, "Artist")
        XCTAssertNil(state.track?.duration)
        XCTAssertNil(state.track?.position)
        XCTAssertTrue(state.update(["Player State": "Playing", "Name": "B", "Duration": "42000",
                                    "Playback Position": 12.5], at: instant))
        XCTAssertEqual(state.track?.duration, 42)
        XCTAssertEqual(state.track?.position, 12.5)
    }
}
