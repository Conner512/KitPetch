import AppKit
import XCTest
@testable import KitPetch

/// Exercise the Apple Event descriptors with synthetic replies only. No PID,
/// permission request, process lookup or event dispatch is involved.
final class MusicArtworkEventTests: XCTestCase {
    private typealias Descriptor = NSAppleEventDescriptor
    private let expected = AppleMusicTrack(title: "A", artist: "Demo", isPlaying: true)

    private func key(_ spec: Descriptor) throws -> OSType {
        let record = try XCTUnwrap(spec.coerce(toDescriptorType: DescType(typeAERecord)))
        return try XCTUnwrap(record.forKeyword(AEKeyword(keyAEKeyData))).typeCodeValue
    }

    private func container(_ spec: Descriptor) throws -> Descriptor {
        let record = try XCTUnwrap(spec.coerce(toDescriptorType: DescType(typeAERecord)))
        return try XCTUnwrap(record.forKeyword(AEKeyword(keyAEContainer)))
    }

    func testPlaybackRetriesOnlyTheMetadataWhenTrackChangesMidSample() throws {
        var samples = 0
        let track = try XCTUnwrap(MusicEvents.readPlayback { spec in
            switch try self.key(spec) {
            case 0x70506C53: return Descriptor(enumCode: 0x6B505350) // pPlS, kPSP
            case 0x706E616D: return Descriptor(string: "Same title")
            case 0x70417274: return Descriptor(string: "Demo")
            case 0x70416C62: return Descriptor(string: "Album")
            case 0x70504953: return Descriptor(string: samples == 0 ? "1234" : "5678")
            case 0x70447572: return Descriptor(double: samples == 0 ? 342 : 130) // pDur
            case 0x70506F73: // pPos
                samples += 1
                return Descriptor(double: samples == 1 ? 55 : 4)
            default: XCTFail("Unexpected request"); return nil
            }
        })
        XCTAssertEqual(samples, 2)
        XCTAssertEqual(track.duration, 130)
        XCTAssertEqual(track.position, 4)
        XCTAssertEqual(track.persistentID, "5678")
        XCTAssertEqual(track.album, "Album")
        XCTAssertTrue(track.isPlaying)
    }

    func testUnstableStreamNeverCombinesAlbumFromOneSongAndTimeFromAnother() {
        var albums = 0
        XCTAssertThrowsError(try MusicEvents.readPlayback { spec in
            switch try self.key(spec) {
            case 0x70506C53: return Descriptor(enumCode: 0x6B505370) // kPSp
            case 0x706E616D: return Descriptor(string: "Same title")
            case 0x70417274: return Descriptor(string: "Demo")
            case 0x70416C62: albums += 1; return Descriptor(string: "Album \(albums)")
            default: return nil
            }
        })
        XCTAssertEqual(albums, 4)
    }

    @MainActor func testResolvedObjectStillReadableAfterSkipIsRejected() throws {
        let data = try XCTUnwrap(IslandSample.thumbnail)
        // Distinct object specifier standing in for a previously resolved track.
        let reference = try MusicEvents.artworkSpecifier()
        for change in ["before", "during", "never"] {
            var read = false
            let result = try MusicEvents.readArtwork(for: expected, preferCurrent: false) { spec in
                switch try self.key(spec) {
                case 0x7054726B: return reference
                case 0x706E616D: return Descriptor(string: "A")
                case 0x70417274: return Descriptor(string: "Demo")
                case 0x70416C62: return Descriptor(string: "Album")
                case 0x70504953:
                    let live = try self.key(self.container(spec)) == 0x7054726B
                    let changed = change == "before" || (change == "during" && read)
                    return Descriptor(string: live && changed ? "1235" : "1234")
                case 0x70526177:
                    read = true
                    return Descriptor(descriptorType: 0x74647461, data: data)
                default: XCTFail("Unexpected property"); return nil
                }
            }
            XCTAssertEqual(read, change != "before")
            XCTAssertEqual(result != nil, change == "never")
        }
    }

    private func plainCover() throws -> Data {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try XCTUnwrap(CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8,
            bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: 0.15, green: 0.34, blue: 0.79, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        let image = NSBitmapImageRep(cgImage: try XCTUnwrap(context.makeImage()))
        return try XCTUnwrap(image.representation(using: .png, properties: [:]))
    }

    @MainActor func testStaleRawArtworkDoesNotHideFreshPictureField() throws {
        let stale = try plainCover()
        let rejected = try XCTUnwrap(MusicArtwork.Fingerprint(stale))
        let fresh = try XCTUnwrap(IslandSample.thumbnail)
        var fields = [OSType]()
        let result = try MusicEvents.readArtwork(for: expected, preferCurrent: true, excluding: [rejected]) { spec in
            let field = try self.key(spec)
            switch field {
            case 0x706E616D: return Descriptor(string: "A")
            case 0x70417274: return Descriptor(string: "Demo")
            case 0x70416C62: return Descriptor(string: "Album")
            case 0x70504953: return Descriptor(string: "1234")
            case 0x70526177, 0x70504354:
                fields.append(field)
                return Descriptor(descriptorType: 0x74647461, data: field == 0x70526177 ? stale : fresh)
            default: XCTFail("Unexpected property"); return nil
            }
        }
        XCTAssertEqual(fields, [0x70526177, 0x70504354])
        let received = try XCTUnwrap(MusicArtwork.Fingerprint(XCTUnwrap(result)))
        XCTAssertTrue(try received.resembles(XCTUnwrap(MusicArtwork.Fingerprint(fresh))))
    }

    @MainActor func testMissingLiveArtworkUsesOnlyCurrentPlaylistTrackByID() throws {
        let data = try XCTUnwrap(IslandSample.thumbnail)
        let stale = try plainCover()
        let rejected = try XCTUnwrap(MusicArtwork.Fingerprint(stale))
        for mode in ["valid", "noPersistentID", "wrongID", "wrongAlbum", "switched", "stale", "allStale"] {
            var fields = [OSType]()
            var entryRead = false
            let result = try MusicEvents.readArtwork(for: expected, preferCurrent: true, excluding: [rejected]) { spec in
                let field = try self.key(spec)
                let picture = field == 0x70526177 || field == 0x70504354
                let track = try picture ? self.container(self.container(spec)) : self.container(spec)
                let record = try XCTUnwrap(track.coerce(toDescriptorType: DescType(typeAERecord)))
                let entry = record.forKeyword(AEKeyword(keyAEDesiredClass))?.typeCodeValue == 0x6354726B
                if entry {
                    XCTAssertEqual(record.forKeyword(AEKeyword(keyAEKeyForm))?.enumCodeValue, OSType(formUniqueID))
                    XCTAssertEqual(record.forKeyword(AEKeyword(keyAEKeyData))?.int32Value, 42)
                    XCTAssertEqual(try self.key(self.container(track)), 0x70506C61) // pPla
                } else {
                    XCTAssertEqual(try self.key(track), 0x7054726B) // pTrk
                }
                switch field {
                case 0x706E616D: return Descriptor(string: "A")
                case 0x70417274: return Descriptor(string: "Demo")
                case 0x70416C62: return Descriptor(string: entry && mode == "wrongAlbum" ? "Other" : "Album")
                case 0x70504953:
                    if mode == "noPersistentID" { return nil }
                    return Descriptor(string: mode == "wrongID" && entry ? "1235" : "1234")
                case 0x49442020:
                    let changed = !entry && entryRead && mode == "switched"
                    return Descriptor(int32: changed ? 43 : 42)
                case 0x70526177, 0x70504354:
                    if !entry {
                        fields.append(field)
                        return mode == "stale" ? Descriptor(descriptorType: 0x74647461, data: stale) : nil
                    }
                    entryRead = true
                    return Descriptor(descriptorType: 0x74647461, data: mode == "allStale" ? stale : data)
                default: XCTFail("Unexpected property"); return nil
                }
            }
            XCTAssertEqual(fields, [0x70526177, 0x70504354])
            XCTAssertEqual(entryRead, mode != "wrongID" && mode != "wrongAlbum")
            XCTAssertEqual(result != nil, mode == "valid" || mode == "noPersistentID" || mode == "stale")
        }
    }

    func testLocationAcceptsOnlyAnUnchangedTracksLocalFileURL() throws {
        let local = "file:///example/Track%20One.m4a"
        func location(_ raw: String, type: DescType = DescType(typeFileURL), switched: Bool = false) throws -> URL? {
            var locations = 0
            let url = try MusicEvents.readLocalFile(for: expected) { spec in
                XCTAssertEqual(try self.key(self.container(spec)), 0x7054726B)
                switch try self.key(spec) {
                case 0x706E616D: return Descriptor(string: "A")
                case 0x70417274: return Descriptor(string: "Demo")
                case 0x70416C62: return Descriptor(string: "Album")
                case 0x70504953: return Descriptor(string: switched && locations > 0 ? "5678" : "1234")
                case 0x704C6F63: // pLoc
                    locations += 1
                    return Descriptor(descriptorType: type, data: Data(raw.utf8))
                default: XCTFail("Unexpected property"); return nil
                }
            }
            XCTAssertEqual(locations, 1)
            return url
        }
        XCTAssertEqual(try location(local)?.absoluteString, local)
        XCTAssertNil(try location(local, switched: true))
        XCTAssertNil(try location(local, type: 0x616C6973)) // alias
        XCTAssertNil(try location(local, type: 0x75747874)) // text
        for raw in ["file://server/share/a.m4a", "file:////server/share/a.m4a", "file:///.file/id=12.2",
                    "file:///a.m4a?x", "https://example.invalid/a.m4a", "file:///bad%00name"] {
            XCTAssertNil(try location(raw))
        }
    }

    @MainActor func testLiveLookupSkipsObjectResolutionAndChecksIdentityTwice() throws {
        let data = try XCTUnwrap(IslandSample.thumbnail)
        var checks = 0
        let result = try MusicEvents.readArtwork(for: expected, preferCurrent: true) { spec in
            switch try self.key(spec) {
            case 0x706E616D: checks += 1; return Descriptor(string: "A") // pnam
            case 0x70417274: return Descriptor(string: "Demo") // pArt
            case 0x70416C62: return Descriptor(string: "Album") // pAlb
            case 0x70504953: return Descriptor(string: "1234") // pPIS
            case 0x70526177: throw MusicEvents.Issue.failed // pRaw unavailable
            case 0x70504354: return Descriptor(descriptorType: 0x74647461, data: data) // pPCT
            default: XCTFail("Unexpected property or explicit track resolution"); return nil
            }
        }
        XCTAssertNotNil(result)
        XCTAssertEqual(checks, 2)
    }

    @MainActor func testMissingReferenceUsesLivePathAndRejectsTrackChangeDuringImageRead() throws {
        let data = try XCTUnwrap(IslandSample.thumbnail)
        for changed in [OSType(0x70504953), OSType(0x70416C62), OSType(0x70417274)] {
            var resolved = false
            var readImage = false
            let result = try MusicEvents.readArtwork(for: expected, preferCurrent: false) { spec in
                let code = try self.key(spec)
                if code == changed && readImage { return Descriptor(string: code == 0x70504953 ? "9ABC" : "Other") }
                switch code {
                case 0x7054726B: resolved = true; return nil // pTrk
                case 0x706E616D: return Descriptor(string: "A")
                case 0x70417274: return Descriptor(string: "Demo")
                case 0x70416C62: return Descriptor(string: "Album")
                case 0x70504953: return Descriptor(string: "1234")
                case 0x70526177:
                    readImage = true
                    return Descriptor(descriptorType: 0x74647461, data: data)
                default: XCTFail("Unexpected property"); return nil
                }
            }
            XCTAssertTrue(resolved && readImage)
            XCTAssertNil(result)
        }
    }

    func testDeniedResolutionNeverFallsBackToLiveLookup() {
        var reads = 0
        XCTAssertThrowsError(try MusicEvents.readArtwork(for: expected, preferCurrent: false) { _ in
            reads += 1
            throw MusicEvents.Issue.permission
        }) { error in
            guard case MusicEvents.Issue.permission = error else { return XCTFail("Expected permission error") }
        }
        XCTAssertEqual(reads, 1)
    }
}
