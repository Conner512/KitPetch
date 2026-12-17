import Foundation
import XCTest
@testable import KitPetch

final class EmbeddedMusicArtworkTests: XCTestCase {
    private let track = AppleMusicTrack(title: "Demo", artist: "Artist", isPlaying: true, album: "Studio")

    @MainActor func testRequiresConsistentEmbeddedMetadata() throws {
        let bytes = try XCTUnwrap(IslandSample.thumbnail)
        var reads = 0
        func image() -> Data? { reads += 1; return bytes }
        let tags = ["title": " Demo ", "artist": "Artist", "album": "Studio"]
        XCTAssertNotNil(EmbeddedMusicArtwork.thumbnail(tags, for: track, artwork: image))
        for key in tags.keys {
            var altered = tags
            altered[key] = "Other"
            XCTAssertNil(EmbeddedMusicArtwork.thumbnail(altered, for: track, artwork: image))
            altered[key] = nil
            XCTAssertNil(EmbeddedMusicArtwork.thumbnail(altered, for: track, artwork: image))
        }
        let unknown = AppleMusicTrack(title: "Demo", artist: "", isPlaying: false)
        XCTAssertNil(EmbeddedMusicArtwork.thumbnail(tags, for: unknown, artwork: image))
        XCTAssertEqual(reads, 1)
    }

    @MainActor func testID3FrontPictureWithoutAudioOrExternalReferences() throws {
        let image = try XCTUnwrap(IslandSample.thumbnail)
        // A single ID3v2.3 tag, no audio. Frame lengths use 8 bits per byte,
        // while the outer tag length uses 7.
        func length(_ value: Int, bits: Int) -> Data {
            Data((0...3).reversed().map { UInt8((value >> ($0 * bits)) & ((1 << bits) - 1)) })
        }
        func picture(_ type: UInt8, _ mime: String, _ data: Data) -> Data {
            let body = Data([0]) + Data(mime.utf8) + Data([0, type, 0]) + data
            let frame = Data("APIC".utf8) + length(body.count, bits: 8) + Data([0, 0]) + body
            return Data([73, 68, 51, 3, 0, 0]) + length(frame.count, bits: 7) + frame
        }
        XCTAssertEqual(EmbeddedMusicArtwork.id3Artwork(picture(3, "image/png", image)), image)
        XCTAssertEqual(EmbeddedMusicArtwork.id3Artwork(picture(0, "image/png", image)), image)
        XCTAssertNil(EmbeddedMusicArtwork.id3Artwork(picture(4, "image/png", image)))
        XCTAssertNil(EmbeddedMusicArtwork.id3Artwork(picture(3, "-->", image)))
        XCTAssertNil(EmbeddedMusicArtwork.id3Artwork(picture(3, "image/png", Data("https://example.invalid".utf8))))
        XCTAssertNil(EmbeddedMusicArtwork.id3Artwork(Data("ID3".utf8)))
        XCTAssertNil(EmbeddedMusicArtwork.id3Artwork(Data(count: MusicArtwork.inputLimit + 1)))
    }

    func testRejectsNetworkCloudAndNonTrackURLsBeforeOpening() throws {
        for text in ["https://example.invalid/song.mp3", "file://example.invalid/song.mp3",
                     "file:///Network/host/song.mp3", "file:///net/host/song.mp3",
                     "file:///Users/test/Library/CloudStorage/One/song.mp3",
                     "file:///Users/test/Library/Mobile%20Documents/Two/song.m4a",
                     "file:///tmp/song.m3u8", "file:///tmp/song.mp3?redirect", "file:///tmp/audio.wav/"] {
            let url = try XCTUnwrap(URL(string: text))
            XCTAssertNil(EmbeddedMusicArtwork.localPath(url), text)
        }
    }

    func testRejectsDirectoriesLinksAndUnreadableMetadata() async throws {
        let manager = FileManager.default
        let dir = manager.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: dir) }
        let fake = dir.appendingPathComponent("broken.mp3")
        let link = dir.appendingPathComponent("link.mp3")
        let folder = dir.appendingPathComponent("folder.mp3")
        try Data("invalid".utf8).write(to: fake)
        try manager.createSymbolicLink(at: link, withDestinationURL: fake)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        XCTAssertEqual(EmbeddedMusicArtwork.localPath(fake), fake.path)
        for url in [fake, link, folder, dir.appendingPathComponent("absent.m4a")] {
            let thumbnail = await EmbeddedMusicArtwork.read(from: url, for: track)
            XCTAssertNil(thumbnail)
        }
    }
}
