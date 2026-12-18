// Run from the project root after Scripts/build.sh --dmg.
// Add --beta when signing or verifying a beta-only release. A shared
// main/beta starting build uses the unmarked, default channel.
// Uses the public key embedded in KitPetch for independent verification.
import Foundation
import CryptoKit

func require(_ ok: Bool, _ message: String) {
    if !ok { FileHandle.standardError.write(Data((message + "\n").utf8)); exit(1) }
}

let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
func file(_ path: String) -> URL { root.appendingPathComponent(path) }
let plist = try Data(contentsOf: file("Resources/Info.plist"))
let info = try PropertyListSerialization.propertyList(from: plist, format: nil) as! [String: Any]
let release = info["CFBundleShortVersionString"] as! String
let build = info["CFBundleVersion"] as! String
let minimum = info["LSMinimumSystemVersion"] as! String
let bundleID = info["CFBundleIdentifier"] as! String
let key = try Curve25519.Signing.PublicKey(rawRepresentation: Data(base64Encoded: info["SUPublicEDKey"] as! String)!)
let name = "KitPetch-\(release).dmg"
let download = "https://github.com/Conner512/KitPetch/releases/download/v\(release)/\(name)"
let tag = "http://www.andymatuschak.org/xml-namespaces/sparkle"
let betaOnly = CommandLine.arguments.dropFirst().first == "--beta"
let args = Array(CommandLine.arguments.dropFirst(betaOnly ? 2 : 1))
let verifyOnly = args.first == "--verify"
require((verifyOnly && args.count == 3) || (!verifyOnly && args.count == 1 && !args[0].hasPrefix("--")),
        "Usage: swift Scripts/UpdateFeed.swift [--beta] (NOTES.txt | --verify appcast.xml update.dmg)")
let dmg = verifyOnly ? URL(fileURLWithPath: args[2]) : file("dist/\(name)")
let data = try Data(contentsOf: dmg, options: [.mappedIfSafe])
let temp = file(".build/\(UUID().uuidString).xml")
defer { try? FileManager.default.removeItem(at: temp) }

func sign(_ url: URL) throws -> String {
    let process = Process()
    let pipe = Pipe()
    process.executableURL = file(".build/sparkle/2.11.0/bin/sign_update")
    let secret = file(".kitpetch-signing.nosync/sparkle-ed25519.key")
    let attrs = try FileManager.default.attributesOfItem(atPath: secret.path)
    require(attrs[.type] as? FileAttributeType == .typeRegular && attrs[.posixPermissions] as? Int == 0o600 &&
            attrs[.ownerAccountID] as? UInt32 == getuid(), "Check local Sparkle key permissions")
    process.arguments = ["-f", secret.path, "-p", url.path]
    process.standardOutput = pipe
    try process.run()
    let output = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    require(process.terminationStatus == 0, "Sparkle signing failed")
    return String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
}

if !verifyOnly {
    let embedded = try Data(contentsOf: file("dist/\(release)/KitPetch.app/Contents/Info.plist"))
    require(embedded == plist, "Rebuild this version before signing")
    let notes = try String(contentsOfFile: args[0], encoding: .utf8)
    require(!notes.contains("]]>"), "Invalid notes")
    let signature = try sign(dmg)
    let marker = betaOnly ? "<sparkle:channel>beta</sparkle:channel>\n      " : ""
    let xml = """
    <?xml version="1.0" encoding="utf-8"?>
    <rss version="2.0" xmlns:sparkle="\(tag)">
      <channel>
        <title>KitPetch</title>
        <sparkle:bundleIdentifier>\(bundleID)</sparkle:bundleIdentifier>
        <item>
          <title>KitPetch \(release)</title>
          <sparkle:version>\(build)</sparkle:version>
          <sparkle:shortVersionString>\(release)</sparkle:shortVersionString>
          \(marker)<sparkle:minimumSystemVersion>\(minimum)</sparkle:minimumSystemVersion>
          <description sparkle:format="plain-text"><![CDATA[\(notes)]]></description>
          <enclosure url="\(download)" type="application/octet-stream" length="\(data.count)" sparkle:edSignature="\(signature)"/>
        </item>
      </channel>
    </rss>
    """
    try xml.write(to: temp, atomically: true, encoding: .utf8)
    _ = try sign(temp)
}

let feed = try Data(contentsOf: verifyOnly ? URL(fileURLWithPath: args[1]) : temp)
guard let marker = feed.range(of: Data("<!-- sparkle-signatures:".utf8), options: .backwards) else {
    require(false, "Missing feed signature"); exit(1)
}
let payload = feed.prefix(marker.lowerBound)
let block = String(decoding: feed[marker.lowerBound...], as: UTF8.self).split(separator: "\n")
require(block.count == 4 && block[0] == "<!-- sparkle-signatures:" && block[1].hasPrefix("edSignature: ") &&
        block[2] == "length: \(payload.count)" && block[3] == "-->", "Invalid signature block")
let feedSignature = Data(base64Encoded: String(block[1].dropFirst("edSignature: ".count))) ?? Data()
require(key.isValidSignature(feedSignature, for: payload), "Invalid feed signature")
let xml = try XMLDocument(data: payload, options: [.nodeLoadExternalEntitiesNever])
let channel = xml.rootElement()!.elements(forName: "channel").first!
let item = channel.elements(forName: "item").first!
let channels = item.elements(forLocalName: "channel", uri: tag).map { $0.stringValue ?? "" }
require(channels == (betaOnly ? ["beta"] : []), "Feed does not match the requested update channel")
let enclosure = item.elements(forName: "enclosure").first!
require(channel.elements(forLocalName: "bundleIdentifier", uri: tag).first?.stringValue == bundleID &&
        item.elements(forLocalName: "version", uri: tag).first?.stringValue == build &&
        item.elements(forLocalName: "shortVersionString", uri: tag).first?.stringValue == release &&
        enclosure.attribute(forName: "url")?.stringValue == download &&
        enclosure.attribute(forName: "length")?.stringValue == String(data.count), "Feed does not match the build")
let signature = Data(base64Encoded: enclosure.attribute(forLocalName: "edSignature", uri: tag)?.stringValue ?? "") ?? Data()
require(key.isValidSignature(signature, for: data), "Invalid DMG signature")
if !verifyOnly { try feed.write(to: file("appcast.xml"), options: .atomic) }
print("Verified signed appcast and DMG for \(release) (\(build)) · \(data.count) bytes")
