import AppKit

/// The event vocabulary comes from Music.app's com.apple.Music.sdef.
/// Address only an existing process. Do not launch Music, read a library or
/// emulate system media keys that could go to another application.
actor MusicEvents {
    typealias Descriptor = NSAppleEventDescriptor
    typealias Getter = (NSAppleEventDescriptor) throws -> NSAppleEventDescriptor?
    enum Issue: LocalizedError {
        case permission, failed
        var errorDescription: String? {
            switch self {
            case .permission: return "请在“系统设置 › 隐私与安全性 › 自动化”中允许 KitPetch 控制“音乐”。"
            case .failed: return "“音乐”暂时无法响应，请稍后再试。"
            }
        }
    }

    static func code(_ text: String) -> OSType {
        precondition(text.utf8.count == 4)
        return text.utf8.reduce(0) { $0 << 8 | OSType($1) }
    }

    nonisolated static func eventID(for command: AppleMusicCommand) -> OSType {
        switch command {
        case .playPause: return code("PlPs")
        case .previous: return code("Prev")
        case .next: return code("Next")
        }
    }

    private static func object(_ type: OSType, form: OSType, key: Descriptor, of container: Descriptor) throws -> Descriptor {
        let record = Descriptor.record()
        record.setDescriptor(Descriptor(typeCode: type), forKeyword: AEKeyword(keyAEDesiredClass))
        record.setDescriptor(container, forKeyword: AEKeyword(keyAEContainer))
        record.setDescriptor(Descriptor(enumCode: form), forKeyword: AEKeyword(keyAEKeyForm))
        record.setDescriptor(key, forKeyword: AEKeyword(keyAEKeyData))
        guard let spec = record.coerce(toDescriptorType: DescType(typeObjectSpecifier)) else { throw Issue.failed }
        return spec
    }

    static func property(_ name: String, of container: Descriptor = .null()) throws -> Descriptor {
        try object(OSType(cProperty), form: OSType(formPropertyID), key: Descriptor(typeCode: code(name)), of: container)
    }

    // raw data of artwork 1 of current track. The index is one-based.
    static func artworkSpecifier(of track: NSAppleEventDescriptor? = nil, original: Bool = true) throws -> NSAppleEventDescriptor {
        let artwork = try object(code("cArt"), form: OSType(formAbsolutePosition),
                                 key: Descriptor(int32: 1), of: track ?? property("pTrk"))
        return try property(original ? "pRaw" : "pPCT", of: artwork)
    }

    // This call can block until the user answers. Run it on the events actor,
    // separate from UI work. No event or transport command is sent here.
    func authorization(pid: pid_t, prompt: Bool) -> OSStatus {
        guard pid > 0, !Task.isCancelled else { return OSStatus(procNotFound) }
        return Self.authorization(target: Descriptor(processIdentifier: pid), prompt: prompt)
    }

    private static func authorization(target: Descriptor, prompt: Bool) -> OSStatus {
        withExtendedLifetime(target) {
            guard let address = target.aeDesc else { return OSStatus(paramErr) }
            return AEDeterminePermissionToAutomateTarget(address, AEEventClass(typeWildCard),
                                                         AEEventID(typeWildCard), prompt)
        }
    }

    // Never replay a command after an error or a lost reply.
    struct Connection {
        let target: Descriptor
        private let reportFailure: ((Int) -> Void)?

        init(pid: pid_t, prompt: Bool, reportFailure: ((Int) -> Void)? = nil) throws {
            try Task.checkCancellation()
            guard pid > 0 else { throw Issue.failed }
            self.reportFailure = reportFailure
            target = Descriptor(processIdentifier: pid)
            let permission = MusicEvents.authorization(target: target, prompt: prompt)
            guard permission == noErr else {
                reportFailure?(Int(permission))
                throw Issue.permission
            }
        }

        func send(_ eventClass: OSType, _ id: OSType, _ object: Descriptor? = nil,
                  value: Descriptor? = nil) throws -> Descriptor? {
            try Task.checkCancellation()
            let event = Descriptor(eventClass: eventClass, eventID: id, targetDescriptor: target,
                                   returnID: AEReturnID(kAutoGenerateReturnID),
                                   transactionID: AETransactionID(kAnyTransactionID))
            if let object { event.setParam(object, forKeyword: AEKeyword(keyDirectObject)) }
            if let value { event.setParam(value, forKeyword: AEKeyword(keyAEData)) }
            let reply: Descriptor
            do {
                reply = try event.sendEvent(options: [.waitForReply, .neverInteract, .dontRecord], timeout: 1)
            } catch {
                let code = (error as NSError).code
                reportFailure?(code)
                throw code == errAEEventNotPermitted ? Issue.permission : Issue.failed
            }
            let error = reply.paramDescriptor(forKeyword: AEKeyword(keyErrorNumber))?.int32Value ?? 0
            guard error == 0 else {
                reportFailure?(Int(error))
                throw error == errAEEventNotPermitted ? Issue.permission : Issue.failed
            }
            return reply.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))
        }
        func get(_ spec: Descriptor) throws -> Descriptor? {
            try send(AEEventClass(kAECoreSuite), AEEventID(kAEGetData), spec)
        }
    }

    func request(pid: pid_t, command: AppleMusicCommand?, prompt: Bool) throws -> AppleMusicTrack? {
        let session = try Connection(pid: pid, prompt: prompt)
        if let command {
            _ = try session.send(Self.code("hook"), Self.eventID(for: command))
        }
        // Only data reads can repeat. A skip is never sent twice.
        return try Self.readPlayback(get: session.get)
    }

    private static func optional(_ spec: Descriptor, get: Getter) throws -> Descriptor? {
        // Streams can lack individual properties. Never swallow a permission
        // error or cancellation and continue sending events.
        do { return try get(spec) }
        catch Issue.failed { return nil }
    }

    private static func identity(of track: Descriptor, get: Getter) throws -> AppleMusicTrack? {
        let title = try get(property("pnam", of: track))?.stringValue
        let artist = try optional(property("pArt", of: track), get: get)?.stringValue
        let album = try optional(property("pAlb", of: track), get: get)?.stringValue
        let id = try optional(property("pPIS", of: track), get: get)?.stringValue
        return AppleMusicTrack.current(title: title, artist: artist, playing: false,
                                       album: album, persistentID: id)
    }

    // Notifications may omit fields. Two direct observations, on the other
    // hand, must agree even about which fields were available.
    private static func sameIdentity(_ first: AppleMusicTrack, _ second: AppleMusicTrack) -> Bool {
        first.title == second.title && first.artist == second.artist &&
            first.persistentID == second.persistentID && first.album == second.album
    }

    static func readPlayback(get: Getter) throws -> AppleMusicTrack? {
        let current = try property("pTrk")
        func playing() throws -> Bool? {
            switch try get(property("pPlS"))?.enumCodeValue {
            case code("kPSP"), code("kPSF"), code("kPSR"): return true
            case code("kPSp"): return false
            default: return nil
            }
        }
        func seconds(_ name: String, of container: Descriptor = .null()) throws -> TimeInterval? {
            try optional(property(name, of: container), get: get)?
                .coerce(toDescriptorType: DescType(typeIEEE64BitFloatingPoint))?.doubleValue
        }
        // Each access to pTrk can resolve to a different song. Discard a
        // torn snapshot and try once more before giving up on this request.
        for _ in 0..<2 {
            try Task.checkCancellation()
            guard let active = try playing() else { return nil }
            guard let before = try identity(of: current, get: get) else { continue }
            let duration = try seconds("pDur", of: current)
            let position = try seconds("pPos")
            let sampledAt = Date()
            guard let after = try identity(of: current, get: get), sameIdentity(before, after),
                  try playing() == active else { continue }
            return AppleMusicTrack(title: after.title, artist: after.artist, isPlaying: active,
                                   duration: duration, position: position, sampledAt: sampledAt,
                                   album: after.album, persistentID: after.persistentID)
        }
        throw Issue.failed
    }

    /// A stream's resolved track can lack artwork that Music exposes
    /// through its live "current track" property. Retries can use the latter.
    func artwork(pid: pid_t, for expected: AppleMusicTrack, preferCurrent: Bool = false,
                 excluding: [MusicArtwork.Fingerprint] = []) throws -> Data? {
        let session = try Connection(pid: pid, prompt: false)
        return try Self.readArtwork(for: expected, preferCurrent: preferCurrent, excluding: excluding, get: session.get)
    }

    func localFile(pid: pid_t, for expected: AppleMusicTrack) throws -> URL? {
        let session = try Connection(pid: pid, prompt: false)
        return try Self.readLocalFile(for: expected, get: session.get)
    }

    static func readLocalFile(for expected: AppleMusicTrack, get: Getter) throws -> URL? {
        // Do not coerce aliases or bookmarks. Even resolving a location
        // descriptor can otherwise try to mount a remote volume.
        let current = try property("pTrk")
        guard let before = try identity(of: current, get: get), before.matches(expected),
              let location = try optional(property("pLoc", of: current), get: get),
              location.descriptorType == DescType(typeFileURL),
              let raw = String(data: location.data, encoding: .utf8), raw.hasPrefix("file:///"),
              let url = URL(string: raw, encodingInvalidCharacters: false), url.isFileURL,
              url.host?.isEmpty != false, url.query == nil, url.fragment == nil,
              let path = url.path(percentEncoded: true).removingPercentEncoding,
              path.hasPrefix("/"), !path.hasPrefix("//"), !path.hasPrefix("/.file/"), !path.contains("\0"),
              let after = try identity(of: current, get: get), sameIdentity(before, after)
        else { return nil }
        return url
    }

    static func readArtwork(for expected: AppleMusicTrack, preferCurrent: Bool,
                            excluding: [MusicArtwork.Fingerprint] = [], get: Getter) throws -> Data? {
        let current = try property("pTrk")
        let track: Descriptor
        if !preferCurrent, let reference = try optional(current, get: get),
           reference.descriptorType == typeObjectSpecifier {
            track = reference
        } else { track = current }

        // A resolved object can stay readable long after Music starts the
        // next song. Verify that it belongs to the live track at both ends.
        func currentIdentity() throws -> AppleMusicTrack? {
            guard let live = try identity(of: current, get: get), live.matches(expected) else { return nil }
            if track !== current {
                guard let bound = try identity(of: track, get: get), sameIdentity(bound, live) else { return nil }
            }
            return live
        }
        guard let before = try currentIdentity() else { return nil }
        let image: Data?
        if let data = try picture(of: track, excluding: excluding, get: get) {
            image = data
        } else if preferCurrent {
            image = try playlistPicture(for: before, current: current, excluding: excluding, get: get)
        } else { return nil }
        guard let image, let after = try currentIdentity(), sameIdentity(before, after) else { return nil }
        return image
    }

    private static func picture(of track: Descriptor, excluding: [MusicArtwork.Fingerprint],
                                get: Getter) throws -> Data? {
        // Some tracks expose only the standard picture, not the original
        // bytes. Both requests address the first artwork of this track.
        for original in [true, false] {
            try Task.checkCancellation()
            guard let result = try optional(artworkSpecifier(of: track, original: original), get: get),
                  let descriptor = result.aeDesc,
                  (1...MusicArtwork.inputLimit).contains(AEGetDescDataSize(descriptor)),
                  let data = MusicArtwork.thumbnail(result.data) else { continue }
            // A valid image can still be the old album. Try the next field
            // even if Music has already updated the surrounding metadata.
            if !excluding.isEmpty {
                guard let candidate = MusicArtwork.Fingerprint(data),
                      !excluding.contains(where: { candidate.resembles($0) }) else { continue }
            }
            return data
        }
        return nil
    }

    // "artwork 1 of track id N of current playlist". Address only the
    // current item, never enumerate a playlist or use its own artwork.
    private static func playlistPicture(for live: AppleMusicTrack, current: Descriptor,
                                        excluding: [MusicArtwork.Fingerprint], get: Getter) throws -> Data? {
        func itemID(_ track: Descriptor) throws -> Int32? {
            guard let id = try optional(property("ID  ", of: track), get: get)?.int32Value,
                  id > 0 else { return nil }
            return id
        }
        guard let id = try itemID(current) else { return nil }
        let entry = try object(code("cTrk"), form: OSType(formUniqueID),
                               key: Descriptor(int32: id), of: property("pPla"))
        guard let candidate = try identity(of: entry, get: get), candidate.matches(live),
              try itemID(entry) == id else { return nil }
        if let a = live.persistentID, let b = candidate.persistentID {
            guard a == b, live.album == candidate.album else { return nil }
        } else {
            guard let album = live.album, !live.artist.isEmpty, candidate.album == album,
                  candidate.title == live.title, candidate.artist == live.artist else { return nil }
        }
        guard let data = try picture(of: entry, excluding: excluding, get: get),
              let after = try identity(of: entry, get: get), sameIdentity(candidate, after),
              try itemID(entry) == id, try itemID(current) == id else { return nil }
        return data
    }
}
