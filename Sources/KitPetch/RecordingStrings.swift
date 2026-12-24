import Foundation

enum RecordingStrings {
    // Avoid embedding SwiftPM’s absolute build path in distributed binaries.
    // The resource bundle lives under Contents/Resources in the app and
    // beside the executable or XCTest bundle in a SwiftPM build.
    private final class Token {}
    private static let resources: Bundle = {
        let container = Bundle(for: Token.self)
        let name = "KitPetch_KitPetch.bundle"
        let directory = container.bundleURL.pathExtension == "xctest"
            ? container.bundleURL.deletingLastPathComponent() : container.resourceURL
        return directory.flatMap { Bundle(url: $0.appendingPathComponent(name)) } ?? container
    }()

    // The rest of the app currently declares only Simplified Chinese. Match
    // this table independently so its translations can ship incrementally.
    private static let current = localizedBundle(for: Locale.preferredLanguages)

    private static func localizedBundle(for languages: [String]) -> Bundle {
        let available = resources.localizations
        let matches = Bundle.preferredLocalizations(from: available, forPreferences: languages + ["en"])
        guard let language = matches.first, let url = resources.url(forResource: language, withExtension: "lproj"),
              let bundle = Bundle(url: url) else { return resources }
        return bundle
    }

    static func text(_ key: String, table: String = "Recording", language: String? = nil, _ arguments: CVarArg...) -> String {
        let bundle = language.map { localizedBundle(for: [$0]) } ?? current
        let format = bundle.localizedString(forKey: key, value: nil, table: table)
        return arguments.isEmpty ? format : String(format: format, arguments: arguments)
    }
}
