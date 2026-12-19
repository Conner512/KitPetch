import AppKit
import ScreenCaptureKit

/// Geometry selects candidates. Only an exact match after filtering can
/// establish that their pixels made no difference to the captured frame.
struct CapturePrivacy {
    enum Check { case identical, different, unavailable }

    let owners: Set<String>
    let selected: String?
    private let unknownOwner: Bool
    private(set) var verified = Set<String>()
    private(set) var changed = Set<String>()

    init(owners: Set<String> = []) {
        self.owners = owners
        self.selected = nil
        self.unknownOwner = false
    }

    init(windowOwner: String?) {
        owners = []
        selected = windowOwner
        unknownOwner = windowOwner?.isEmpty != false
    }

    func candidates(in excluded: Set<String>) -> Set<String> {
        let rules = Set(excluded.map { $0.lowercased() })
        return owners.filter { rules.contains($0.lowercased()) }
    }

    mutating func record(_ result: Check, for candidates: Set<String>) {
        verified = result == .identical ? candidates : []
        changed = result == .different ? candidates : []
    }

    func restriction(excluding excluded: Set<String>, scrollTarget: String? = nil,
                     unverifiedScrollApps: Set<String> = [],
                     appID: String = Bundle.main.bundleIdentifier ?? "com.conner.kitpetch") -> ShotRestriction? {
        let rules = Set(excluded.map { $0.lowercased() })
        if rules.contains(appID.lowercased()) { return ShotRestriction(.kitPetch, [appID]) }
        if unknownOwner && !rules.isEmpty { return ShotRestriction(.unknownWindow) }
        if let selected {
            return rules.contains(selected.lowercased()) ? ShotRestriction(.window, [selected]) : nil
        }
        if let scrollTarget, rules.contains(scrollTarget.lowercased()) {
            return ShotRestriction(.scrollTarget, [scrollTarget])
        }
        let hits = candidates(in: excluded).subtracting(verified).union(unverifiedScrollApps)
        guard !hits.isEmpty else { return nil }
        if scrollTarget != nil || !unverifiedScrollApps.isEmpty { return ShotRestriction(.scrollOverlap, hits) }
        return ShotRestriction(changed.isSuperset(of: hits) ? .changed : .uncertain, hits)
    }

    /// Do not attribute the cache record to an unrelated app that happened
    /// to have keyboard focus at the time of the shortcut.
    func source(preferred: String?) -> String? {
        if let selected { return selected }
        let remaining = owners.subtracting(verified)
        if let preferred, remaining.contains(preferred) { return preferred }
        return remaining.count == 1 ? remaining.first : nil
    }
}

/// This second image is transient. It may contain windows *behind* an
/// excluded app. Neither present it to the user nor pass it to the cache.
@MainActor
final class OcclusionCheck {
    let candidates: Set<String>
    private let request: (SCStreamConfiguration, @escaping (CGImage?) -> Void) -> Void
    private let deadline: Duration
    private(set) var result: CapturePrivacy.Check = .unavailable
    private var stopped = false
    private(set) var filteredProcesses = Set<pid_t>()

    init(candidates: Set<String>, deadline: Duration = .milliseconds(600),
         request: @escaping (SCStreamConfiguration, @escaping (CGImage?) -> Void) -> Void) {
        self.candidates = candidates
        self.deadline = deadline
        self.request = request
    }

    convenience init?(candidates: Set<String>, display: SCDisplay, content: SCShareableContent,
                      mask: CaptureVisibility.Mask) {
        guard !candidates.isEmpty else { return nil }
        let ids = Set(candidates.map { $0.lowercased() })
        let apps = content.applications + content.windows.compactMap(\.owningApplication)
        var seen = Set<pid_t>()
        let matches = apps.filter { ids.contains($0.bundleIdentifier.lowercased()) && seen.insert($0.processID).inserted }
        guard Set(matches.map { $0.bundleIdentifier.lowercased() }) == ids,
              mask.excludedApps.allSatisfy({ !ids.contains($0.bundleIdentifier.lowercased()) }) else { return nil }
        // Adding a protected app flips the meaning of that app's window
        // exceptions. Never re-include a hidden Finder or KitPetch window.
        let exceptions = mask.exceptions.filter { window in
            guard let owner = window.owningApplication else { return false }
            return !seen.contains(owner.processID)
        }
        let filter = SCContentFilter(display: display, excludingApplications: matches + mask.excludedApps,
                                     exceptingWindows: exceptions)
        self.init(candidates: candidates) { config, reply in
            SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) { image, error in
                reply(error == nil ? image : nil)
            }
        }
        filteredProcesses = seen
    }

    /// A scroll session can only pass if every frame passes. Stop doing
    /// extra work as soon as any frame is inconclusive or different.
    func inspect(_ original: CGImage, grid: StillCaptureGrid, wideGamut: Bool) async {
        guard !stopped else { return }
        stopped = true
        result = .unavailable
        let config = SCStreamConfiguration()
        grid.configure(config, wideGamut: wideGamut)
        let stream = AsyncStream<CGImage> { continuation in
            let timeout = Task { [deadline] in
                try await Task.sleep(for: deadline)
                continuation.finish()
            }
            continuation.onTermination = { _ in timeout.cancel() }
            request(config) { image in
                if let image { continuation.yield(image) }
                continuation.finish()
            }
        }
        var iterator = stream.makeAsyncIterator()
        guard let frame = await iterator.next(), let filtered = grid.extract(frame), !Task.isCancelled else { return }
        let same = await Task.detached(priority: .userInitiated) {
            CapturePixelProof.identical(original, filtered)
        }.value
        result = same ? .identical : .different
        stopped = !same
    }
}

/// Reuse the window snapshots needed for scroll targeting. A protected
/// process may move into one corner or launch after the picker closes.
/// Its pixels were not verified by the original filter, even if an older
/// instance of the same application was covered.
struct ScrollExclusionWatch {
    let region: CGRect
    let excluded: Set<String>
    let filteredProcesses: Set<pid_t>
    private(set) var unverified = Set<String>()

    init(region: CGRect, excluding: Set<String>, filteredProcesses: Set<pid_t>) {
        self.region = region
        self.excluded = Set(excluding.map { $0.lowercased() })
        self.filteredProcesses = filteredProcesses
    }

    mutating func observe(_ windows: [[String: Any]], identify: (pid_t) -> String?) {
        guard !excluded.isEmpty, unverified.isEmpty else { return }
        var visited = Set<pid_t>()
        for row in windows {
            guard let number = row[kCGWindowOwnerPID as String] as? NSNumber,
                  let pid = pid_t(exactly: number), pid > 0, !filteredProcesses.contains(pid),
                  !visited.contains(pid), ((row[kCGWindowLayer as String] as? NSNumber)?.intValue ?? -1) >= 0,
                  (row[kCGWindowAlpha as String] as? NSNumber)?.doubleValue != 0,
                  let bounds = row[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  !region.intersection(frame).isEmpty else { continue }
            visited.insert(pid)
            if let id = identify(pid), excluded.contains(id.lowercased()) { unverified.insert(id) }
        }
    }
}
