import SwiftUI

@MainActor final class ComparisonSession: ObservableObject {
    let current: CGImage
    let date: Date
    @Published var candidates: [ComparisonCandidate] = []
    @Published var selectedID: UUID?
    @Published var old: CGImage? {
        didSet {
            let marks = manualActive ? manualMarks : selectedID.flatMap { annotations[$0] }
            workspace = old.map { ComparisonWorkspace(old: $0, current: current, marks: marks, manual: manualActive) }
        }
    }
    private(set) var workspace: ComparisonWorkspace?
    private var annotations = [UUID: ComparisonWorkspace.Marks]()
    // A dropped reference is scoped to this window, never a search candidate.
    @Published private var manualReference: CGImage?
    private var manualMarks: ComparisonWorkspace.Marks?
    private var dropTask: Task<Void, Never>?
    @Published private(set) var loadingDrop = false
    @Published private(set) var dropError: String?
    var hasManualReference: Bool { manualReference != nil }
    var manualActive: Bool { manualReference != nil && old === manualReference && selectedID == nil }
    weak var hostWindow: NSWindow?
    @Published var alignment: ComparisonAlignment?
    @Published var status: String? = "正在查找相似截图…"
    @Published var searching = true
    @Published var selecting = false
    @Published var selectionError: String?
    private weak var service: ComparisonService?
    private var captureID = UUID()
    private var query: ComparisonFeatures?
    private var search: Task<Void, Never>?
    private var selection: Task<Void, Never>?

    init(current: CGImage, date: Date) {
        self.current = current
        self.date = date
    }

    func start(_ service: ComparisonService, id: UUID) {
        service.session?.close()
        captureID = id
        self.service = service
        service.session = self
        searchAgain()
    }

    func cancelSearch() {
        search?.cancel()
        search = nil
        searching = false
        status = "已停止查找"
    }

    func close() {
        cancelSearch()
        cancelDrop()
        resetSelection()
        manualReference = nil
        manualMarks = nil
        annotations.removeAll()
        candidates.removeAll()
        query = nil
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
            loadingDrop = false
            dropTask = nil
            guard hostWindow?.attachedSheet == nil else { return }
            resetSelection()
            manualMarks = nil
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
        manualMarks = nil
    }

    func validateSelection() {
        guard let service else { return }
        annotations = annotations.filter { service.allows($0.key) }
        candidates.removeAll { !service.allows($0.id) }
        if let selectedID, !service.allows(selectedID) { unavailable(selectedID) }
        if !searching, candidates.isEmpty, service.records.allSatisfy({ $0.id == captureID || $0.date > date }) {
            status = "没有历史截图"
        }
    }

    private func unavailable(_ id: UUID) {
        resetSelection()
        annotations[id] = nil
        candidates.removeAll { $0.id == id }
        selectionError = "这张截图已过期或不可用"
    }

    func searchAgain() {
        guard let service, service.rules?.enabled == true else { return }
        search?.cancel()
        cancelDrop()
        if !manualActive { resetSelection() }
        candidates.removeAll()
        searching = true
        status = "正在查找相似截图…"
        search = Task(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            // Reuse across every page and selection, including a manual retry.
            if query == nil {
                let value = await Self.extract(current)
                guard !Task.isCancelled else { return }
                query = value
            }
            guard let query else { return }
            var reviewed = Set<UUID>()
            var checked = -1
            repeat {
                guard !Task.isCancelled else { return }
                let stamp = service.revision
                if checked != stamp {
                    checked = stamp
                    let ranked = await service.repository.ranked(query, excluding: captureID, before: date)
                    guard !Task.isCancelled else { return }
                    let fresh = ranked.filter { reviewed.insert($0).inserted }
                    for begin in stride(from: 0, to: fresh.count, by: 12) {
                        let ids = Array(fresh[begin..<min(begin + 12, fresh.count)])
                        let hits = await Self.review(query, ids, repository: service.repository)
                        guard !Task.isCancelled else { return }
                        // Already visible cards keep their order and selection.
                        candidates.append(contentsOf: hits.compactMap { service.candidate($0) })
                        status = "继续查找中…"
                        await Task.yield()
                    }
                }
                guard service.busy || checked != service.revision else { break }
                status = candidates.isEmpty ? "正在整理最近的截图…" : "继续查找中…"
                try? await Task.sleep(for: .milliseconds(125))
            } while !Task.isCancelled
            guard !Task.isCancelled else { return }
            let hasHistory = service.records.contains { $0.id != self.captureID && $0.date <= self.date && service.allows($0.id) }
            status = candidates.isEmpty ? (hasHistory ? "没找到相似截图" : "没有历史截图") : nil
            searching = false
            search = nil
        }
    }

    nonisolated private static func extract(_ image: CGImage) async -> ComparisonFeatures {
        ComparisonFeatures.extract(image)
    }

    nonisolated private static func review(_ query: ComparisonFeatures, _ ids: [UUID],
                                            repository: ComparisonRepository) async -> [UUID] {
        var scored: [(UUID,Double)] = []
        for id in ids {
            if Task.isCancelled { return [] }
            guard let features = await repository.descriptor(id), let match = query.match(features) else { continue }
            scored.append((id, match.score))
        }
        return scored.sorted { $0.1 > $1.1 }.map(\.0)
    }

    func thumbnail(_ id: UUID) async -> CGImage? {
        guard let service, service.allows(id) else { return nil }
        let image = await service.repository.thumbnail(id)
        guard !Task.isCancelled, self.service === service, service.allows(id) else { return nil }
        return image
    }

    func select(_ id: UUID) {
        guard let service, let query, candidates.contains(where: { $0.id == id }) else { return }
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
            let transform = await Self.align(query, features, current, image)
            guard !Task.isCancelled, selectedID == id else { return }
            guard service.allows(id) else { unavailable(id); return }
            alignment = transform
            old = image
            selecting = false
            selection = nil
        }
    }

    nonisolated private static func align(_ query: ComparisonFeatures, _ previous: ComparisonFeatures,
                                           _ current: CGImage, _ old: CGImage) async -> ComparisonAlignment? {
        query.verifiedAlignment(with: previous, currentImage: current, oldImage: old)
    }
}

extension AppController {
    func showComparison(_ image: CGImage, reference: ShotReference) {
        guard prefs.comparison.enabled, !reference.excluded, comparisons.rules?.enabled == true else { return }
        comparisonWindow?.close()
        let session = ComparisonSession(current: image, date: reference.capturedAt)
        let window = mainWindow(title: "截图对照", width: 1060, height: 720,
                                minimum: CGSize(width: 740, height: 460))
        let host = NSHostingView(rootView: ComparisonView(session: session, openClipboard: { [weak self] in
            guard let self else { return }
            if let panel { focus(panel) } else { togglePanel() }
        }))
        host.sizingOptions = []
        session.hostWindow = window
        window.contentView = host
        comparisonWindow = window
        session.start(comparisons, id: reference.sessionID)
        focus(window)
    }
}
