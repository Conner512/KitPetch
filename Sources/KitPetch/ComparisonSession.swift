import SwiftUI

@MainActor final class ComparisonSession: ObservableObject {
    let current: CGImage
    let date: Date
    let contentRect: CGRect?
    @Published var candidates: [ComparisonCandidate] = []
    @Published var selectedID: UUID?
    @Published var old: CGImage? {
        didSet {
            let marks = manualActive ? manualMarks : selectedID.flatMap { annotations[$0] }
            let reference = candidates.first { $0.id == selectedID }
            let order = ComparisonWorkspace.Order(reference: reference?.date, current: date,
                                                  referenceID: reference?.id, currentID: captureID)
            workspace = old.map {
                ComparisonWorkspace(old: $0, current: current, marks: marks, manual: manualActive,
                                    alignment: manualActive ? manualLink : (alignment ?? candidateLink), order: order)
            }
        }
    }
    private(set) var workspace: ComparisonWorkspace?
    private var annotations = [UUID: ComparisonWorkspace.Marks]()
    // A dropped reference is scoped to this window, never a search candidate.
    @Published private var manualReference: CGImage?
    // A partial match may be safe for linked movement without being
    // precise enough to overlay the two images in the slider.
    private var manualLink: ComparisonAlignment?
    private var candidateLink: ComparisonAlignment?
    private var manualMarks: ComparisonWorkspace.Marks?
    private var dropTask: Task<Void, Never>?
    @Published private(set) var loadingDrop = false
    @Published private(set) var dropError: String?
    var hasManualReference: Bool { manualReference != nil }
    var manualActive: Bool { manualReference != nil && old === manualReference && selectedID == nil }
    // An update must not discard annotations on the visible or another
    // cached pair, including edits not yet committed by the canvas.
    var hasAnnotations: Bool {
        if let workspace, workspace.drawing || workspace.editingText || workspace.marks != nil { return true }
        if !manualActive && manualMarks != nil { return true }
        return annotations.keys.contains { $0 != selectedID }
    }

    weak var hostWindow: NSWindow?
    weak var copyTarget: ClipboardService?
    var outputFeedback: ((String, Bool) -> Void)?
    var outputActivity: ((Bool) -> Void)?
    @Published var outputTask: Task<Void, Never>?
    @Published var alignment: ComparisonAlignment?
    @Published var status: String? = "正在查找相似截图…"
    @Published var searching = true
    @Published var selecting = false
    @Published var selectionError: String?
    private weak var service: ComparisonService?
    private var captureID = UUID()
    private var query: ComparisonFeatures?
    private var queryPNG: Data?
    private var queryDigest: Data?
    private var searchThrough: Date?
    private var exactIDs = Set<UUID>()
    private var search: Task<Void, Never>?
    private var selection: Task<Void, Never>?
    private var scores = [UUID: Double]()
    private var confidentIDs = Set<UUID>()
    private var autoSelect = false
    private var didAutoSelect = false

    init(current: CGImage, date: Date, contentRect: CGRect? = nil, png: Data? = nil) {
        self.current = current
        self.date = date
        self.contentRect = contentRect
        queryPNG = png
    }

    func start(_ service: ComparisonService, id: UUID, autoSelect: Bool = false) {
        service.session?.close()
        captureID = id
        self.autoSelect = autoSelect
        self.didAutoSelect = false
        self.service = service
        service.session = self
        searchAgain()
    }

    func cancelSearch() {
        search?.cancel()
        search = nil
        searchThrough = nil
        searching = false
        status = "已停止查找"
    }

    func close() {
        outputTask?.cancel()
        cancelSearch()
        cancelDrop()
        resetSelection()
        manualReference = nil
        manualLink = nil
        manualMarks = nil
        annotations.removeAll()
        candidates.removeAll()
        scores.removeAll()
        confidentIDs.removeAll()
        exactIDs.removeAll()
        autoSelect = false
        didAutoSelect = false
        query = nil
        queryDigest = nil
        queryPNG = nil
        if service?.session === self { service?.session = nil }
        service = nil
    }

    private func resetSelection() {
        if manualActive, let workspace {
            workspace.commitText()
            manualMarks = workspace.marks
        } else if let selectedID, let workspace, service?.allows(selectedID) == true {
            workspace.commitText()
            annotations[selectedID] = workspace.marks
        }
        selection?.cancel()
        selection = nil
        old = nil
        alignment = nil
        candidateLink = nil
        selectedID = nil
        selectionError = nil
        selecting = false
    }

    private func cancelDrop() {
        dropTask?.cancel()
        dropTask = nil
        loadingDrop = false
        dropError = nil
    }

    @discardableResult
    func acceptDrop(_ providers: [NSItemProvider]) -> Bool {
        guard let service, service.session === self, service.rules?.enabled == true,
              hostWindow?.attachedSheet == nil else { return false }
        cancelDrop()
        guard providers.count == 1, let request = ComparisonImageDrop(providers[0]) else {
            dropError = "请一次拖入一张图片"
            return false
        }
        // Do not discard the previous image or its marks until a new image
        // decodes successfully. A newer selection cancels this entire task.
        loadingDrop = true
        dropTask = Task(priority: .userInitiated) { [weak self] in
            let image: CGImage
            do {
                image = try await request.read()
            } catch {
                guard !Task.isCancelled, let self else { return }
                loadingDrop = false
                dropTask = nil
                dropError = error.localizedDescription
                return
            }
            guard !Task.isCancelled, let self, service.session === self else { return }
            let link = await Self.manualAlignment(query, current, contentRect, image)
            guard !Task.isCancelled, service.session === self else { return }
            loadingDrop = false
            dropTask = nil
            guard hostWindow?.attachedSheet == nil else { return }
            resetSelection()
            manualMarks = nil
            manualLink = link
            manualReference = image
            old = image
            if let hostWindow, hostWindow.isVisible, NSApp.isActive { hostWindow.makeKey() }
        }
        return true
    }

    func showManualReference() {
        cancelDrop()
        guard let manualReference, !manualActive else { return }
        resetSelection()
        old = manualReference
    }

    func removeManualReference() {
        cancelDrop()
        if manualActive { resetSelection() }
        manualReference = nil
        manualLink = nil
        manualMarks = nil
    }

    func validateSelection() {
        guard let service else { return }
        annotations = annotations.filter { service.allows($0.key) }
        candidates.removeAll { !service.allows($0.id) }
        scores = scores.filter { service.allows($0.key) }
        confidentIDs = confidentIDs.filter { service.allows($0) }
        exactIDs = exactIDs.filter { service.allows($0) }
        if let selectedID, !service.allows(selectedID) { unavailable(selectedID) }
        if !searching, searchThrough != nil, candidates.isEmpty, service.records.allSatisfy({ $0.id == captureID }) {
            status = "没有历史截图"
        }
    }

    private func unavailable(_ id: UUID) {
        resetSelection()
        annotations[id] = nil
        scores[id] = nil
        confidentIDs.remove(id)
        exactIDs.remove(id)
        candidates.removeAll { $0.id == id }
        selectionError = "这张截图已过期或不可用"
    }

    /// A screenshot can arrive after the first empty query has finished.
    /// Never replace a selected pair, a manual drop, or a cancelled search.
    func indexDidSettle() {
        guard let service, let cutoff = searchThrough, !searching, !selecting, !loadingDrop,
              candidates.isEmpty, selectedID == nil, old == nil, selectionError == nil,
              service.records.contains(where: {
                  $0.id != captureID && $0.date > cutoff && $0.date <= Date() && service.allows($0.id)
              }) else { return }
        beginSearch(service)
    }

    func searchAgain() {
        guard let service, service.rules?.enabled == true else { return }
        service.retryUnreadable()
        beginSearch(service)
    }

    private func beginSearch(_ service: ComparisonService) {
        // The original capture date is a label, not a ceiling for matches.
        let cutoff = Date()
        searchThrough = cutoff
        search?.cancel()
        cancelDrop()
        if !manualActive { resetSelection() }
        candidates.removeAll()
        scores.removeAll()
        confidentIDs.removeAll()
        exactIDs.removeAll()
        searching = true
        status = "正在分析截图…"
        let roi = contentRect
        search = Task(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            // Reuse across every page and selection, including a manual retry.
            if query == nil {
                let (value, digest) = await Self.extract(current, contentRect: roi, png: queryPNG)
                guard !Task.isCancelled else { return }
                query = value
                queryDigest = digest
                queryPNG = nil
            }
            guard let query else { return }
            var reviewed = Set<UUID>()
            var checked = -1
            repeat {
                guard !Task.isCancelled else { return }
                let stamp = service.revision
                if checked != stamp {
                    checked = stamp
                    let ranked = await service.repository.ranked(query, excluding: captureID, before: cutoff, digest: queryDigest)
                    guard !Task.isCancelled else { return }
                    // The repository can finish a write just before its snapshot
                    // reaches the UI. Wait for that snapshot before reviewing it.
                    let fresh = ranked.filter { service.allows($0) && !reviewed.contains($0) }
                    for begin in stride(from: 0, to: fresh.count, by: 12) {
                        let ids = Array(fresh[begin..<min(begin + 12, fresh.count)])
                        let result = await Self.review(query, ids, digest: queryDigest, repository: service.repository)
                        guard !Task.isCancelled else { return }
                        reviewed.formUnion(result.reviewed)
                        var added = false
                        for hit in result.hits {
                            guard let item = service.candidate(hit.id) else { continue }
                            scores[hit.id] = hit.score
                            if hit.confident { confidentIDs.insert(hit.id) }
                            if hit.exact { exactIDs.insert(hit.id) }
                            candidates.append(item)
                            added = true
                        }
                        if added { sortCandidates() }
                        status = "继续查找中…"
                        await Task.yield()
                    }
                }
                if !service.busy && checked == service.revision {
                    let unreadable = await service.repository.hasUnreadableEntries(before: cutoff, excluding: captureID)
                    guard !Task.isCancelled else { return }
                    if !service.busy && checked == service.revision {
                        let hasHistory = service.records.contains { $0.id != self.captureID && $0.date <= cutoff && service.allows($0.id) }
                        if unreadable {
                            status = "部分截图暂时无法读取，请重新查找"
                        } else {
                            status = candidates.isEmpty ? (hasHistory ? "没找到相似截图" : "没有历史截图") : nil
                        }
                        break
                    }
                }
                status = candidates.isEmpty ? "正在分析截图…" : "继续查找中…"
                try? await Task.sleep(for: .milliseconds(125))
            } while !Task.isCancelled
            guard !Task.isCancelled else { return }
            searching = false
            search = nil
            indexDidSettle()
            if autoSelect, !didAutoSelect, selectedID == nil, !manualActive, !loadingDrop,
               let top = candidates.first, confidentIDs.contains(top.id) {
                didAutoSelect = true
                select(top.id, automatic: true)
            }
        }
    }

    private func sortCandidates() {
        candidates.sort { lhs, rhs in
            if exactIDs.contains(lhs.id) != exactIDs.contains(rhs.id) { return exactIDs.contains(lhs.id) }
            let ls = scores[lhs.id] ?? 0, rs = scores[rhs.id] ?? 0
            if ls != rs { return ls > rs }
            if lhs.date != rhs.date { return lhs.date > rhs.date }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    private struct ReviewedHit: Sendable {
        let id: UUID
        let score: Double
        let confident: Bool
        let exact: Bool
    }

    nonisolated private static func extract(_ image: CGImage, contentRect: CGRect?, png: Data?) async -> (ComparisonFeatures, Data?) {
        let features = ComparisonFeatures.extract(image, contentRect: contentRect)
        let digest = Task.isCancelled ? nil : ComparisonRepository.exactDigest(image, png: png)
        return (features, digest)
    }

    nonisolated private static func review(_ query: ComparisonFeatures, _ ids: [UUID], digest: Data?,
                                            repository: ComparisonRepository) async -> (hits: [ReviewedHit], reviewed: [UUID]) {
        var scored: [ReviewedHit] = []
        var reviewed: [UUID] = []
        for id in ids {
            if Task.isCancelled { break }
            if await repository.isExactMatch(id, digest: digest) {
                scored.append(ReviewedHit(id: id, score: 1, confident: true, exact: true))
                reviewed.append(id)
                continue
            }
            guard let features = await repository.descriptor(id) else { continue }
            reviewed.append(id)
            guard let match = query.match(features) else { continue }
            scored.append(ReviewedHit(id: id, score: match.score, confident: match.confident, exact: false))
        }
        return (scored, reviewed)
    }

    func thumbnail(_ id: UUID) async -> CGImage? {
        guard let service, service.allows(id) else { return nil }
        let image = await service.repository.thumbnail(id)
        guard !Task.isCancelled, self.service === service, service.allows(id) else { return nil }
        return image
    }

    func select(_ id: UUID, automatic: Bool = false) {
        guard let service, let query, candidates.contains(where: { $0.id == id }) else { return }
        if !automatic { didAutoSelect = true }
        cancelDrop()
        guard service.allows(id) else { unavailable(id); return }
        guard selectedID != id else { return }
        resetSelection()
        selectedID = id
        selecting = true
        selection = Task(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            let result = await service.repository.selected(id)
            guard !Task.isCancelled else { return }
            guard let (image, features) = result, service.allows(id) else { unavailable(id); return }
            let exact = exactIDs.contains(id) && current.width == image.width && current.height == image.height
            let transform = exact ? ComparisonAlignment(scale: 1, offset: .zero, overlap: query.bounds)
                                  : await Self.align(query, features, current, image)
            let linked = (transform == nil && !automatic && !Task.isCancelled)
                ? await Self.link(query, features, current, image) : nil
            guard !Task.isCancelled, selectedID == id else { return }
            guard service.allows(id) else { unavailable(id); return }
            if automatic && transform == nil {
                resetSelection()
                return
            }
            alignment = transform
            candidateLink = linked
            old = image
            selecting = false
            selection = nil
        }
    }

    nonisolated private static func align(_ query: ComparisonFeatures, _ previous: ComparisonFeatures,
                                           _ current: CGImage, _ old: CGImage) async -> ComparisonAlignment? {
        query.verifiedAlignment(with: previous, currentImage: current, oldImage: old)
    }

    nonisolated private static func link(_ query: ComparisonFeatures, _ previous: ComparisonFeatures,
                                        _ current: CGImage, _ old: CGImage) async -> ComparisonAlignment? {
        query.linkedAlignment(with: previous, currentImage: current, oldImage: old)
    }

    nonisolated private static func manualAlignment(_ cached: ComparisonFeatures?, _ current: CGImage,
                                                    _ roi: CGRect?, _ dropped: CGImage) async -> ComparisonAlignment? {
        let features = cached ?? ComparisonFeatures.extract(current, contentRect: roi)
        guard !Task.isCancelled else { return nil }
        let previous = ComparisonFeatures.extract(dropped)
        guard !Task.isCancelled else { return nil }
        return features.verifiedAlignment(with: previous, currentImage: current, oldImage: dropped)
            ?? features.linkedAlignment(with: previous, currentImage: current, oldImage: dropped)
    }
}

extension AppController {
    func showComparison(_ image: CGImage, reference: ShotReference, contentRect: CGRect? = nil, png: Data? = nil) {
        guard prefs.comparison.enabled, !reference.excluded, comparisons.rules?.enabled == true else { return }
        comparisonWindow?.close()
        let session = ComparisonSession(current: image, date: reference.capturedAt, contentRect: contentRect, png: png)
        let window = mainWindow(title: "截图对照", width: 1060, height: 720,
                                minimum: CGSize(width: 740, height: 460))
        let host = NSHostingView(rootView: ComparisonView(session: session, openClipboard: { [weak self] in
            guard let self else { return }
            if let panel { focus(panel) } else { togglePanel() }
        }))
        host.sizingOptions = []
        session.hostWindow = window
        session.copyTarget = clipboard
        session.outputFeedback = { [weak self] message, warning in self?.toast(message, warning: warning) }
        session.outputActivity = { [weak self] busy in self?.pendingStillExports += busy ? 1 : -1 }
        window.contentView = host
        comparisonWindow = window
        session.start(comparisons, id: reference.sessionID, autoSelect: true)
        focusRequestedWindow(window)
    }
}
