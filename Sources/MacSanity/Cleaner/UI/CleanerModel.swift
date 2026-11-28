import AppKit
import MacSanityCore
import Observation

// UI RULE: the cleaner UI keeps all state in this @Observable model and never
// uses SwiftUI's @State. The Command Line Tools on this Mac don't ship the
// SwiftUI macro plugin that @State needs (Observation's plugin is present).

/// Sidebar sections.
enum CleanerSection: Hashable {
    case overview, diskMap, category(CleanerCategory), uninstall, history
}

/// Presentation metadata for each category.
extension CleanerCategory {
    static let displayOrder: [CleanerCategory] = [
        .temporary, .installers, .worktrees, .appCaches, .developer, .projects,
        .leftovers, .backgroundItems, .unusedApps, .largeFiles, .system,
    ]

    var title: String {
        switch self {
        case .uninstall: "Uninstall"
        case .leftovers: "App Leftovers"
        case .worktrees: "Git Worktrees"
        case .temporary: "Temporary Files"
        case .installers: "Installers & Updates"
        case .backgroundItems: "Background Items"
        case .developer: "Developer"
        case .projects: "Projects"
        case .appCaches: "App Caches"
        case .unusedApps: "Unused Apps"
        case .largeFiles: "Large & Old Files"
        case .system: "System"
        }
    }

    var symbol: String {
        switch self {
        case .uninstall: "trash"
        case .leftovers: "shippingbox"
        case .worktrees: "arrow.triangle.branch"
        case .temporary: "clock.arrow.circlepath"
        case .installers: "arrow.down.circle"
        case .backgroundItems: "gearshape.2"
        case .developer: "hammer"
        case .projects: "folder.badge.gearshape"
        case .appCaches: "square.stack.3d.up"
        case .unusedApps: "app.dashed"
        case .largeFiles: "doc.richtext"
        case .system: "lock.shield"
        }
    }

    var blurb: String {
        switch self {
        case .uninstall: "Remove an app and everything it keeps."
        case .leftovers: "Data left behind by apps you removed."
        case .worktrees: "Extra git working copies. Uncommitted work is never preselected."
        case .temporary: "Old temporary files and finished agent sessions."
        case .installers: "Restore images, update downloads and installers you no longer need."
        case .backgroundItems: "Startup items whose app is gone."
        case .developer: "Developer tool and package caches, rebuilt when needed."
        case .projects: "Build output in your projects. Idle projects are preselected."
        case .appCaches: "Caches apps rebuild on their own."
        case .unusedApps: "Apps you haven't opened in six months."
        case .largeFiles: "Your biggest and oldest files. Nothing is preselected."
        case .system: "System-wide items. Asks for your password."
        }
    }
}

enum FindingSort: String, CaseIterable { case size = "Size", date = "Last Used", name = "Name" }

/// A checkbox that stands for several findings.
enum CheckState { case off, mixed, on }

/// What the last cleanup did, shown in a bar at the bottom of the window
/// instead of a dialog. Emptying the Trash is left to you.
struct CleanupNotice: Identifiable {
    let id = UUID()
    let outcome: Remover.Outcome
    /// Set once Undo ran: what couldn't be put back.
    var undoFailures: [String]?

    var undoable: [HistoryEntry] { outcome.entries.filter { $0.state == .inTrash } }
    var problems: [(title: String, lines: [String])] {
        [("Couldn't clean", outcome.failures), ("Skipped", outcome.skipped), ("Couldn't put back", undoFailures ?? [])]
            .filter { !$0.lines.isEmpty }
    }
}

@MainActor
@Observable
final class CleanerModel {
    enum Phase: Equatable { case idle, scanning, ready, cleaning }

    // Scan
    private(set) var phase: Phase = .idle
    private(set) var status = ""
    /// 0…1 while scanning.
    private(set) var scanFraction: Double = 0
    private(set) var progress: [CleanerCategory: CategoryProgress] = [:]
    private(set) var result: ScanResult?
    @ObservationIgnored private var cancel: CancelFlag?
    @ObservationIgnored private var scanTask: Task<Void, Never>?

    // Rescans of one section; the rest of the window stays usable meanwhile.
    private(set) var refreshing: Set<CleanerCategory> = []
    private(set) var diskMapRefreshing = false
    @ObservationIgnored private var refreshFlags: [CleanerCategory: CancelFlag] = [:]
    @ObservationIgnored private var diskMapFlag: CancelFlag?

    // Navigation & presentation
    var section: CleanerSection? = .overview
    var query = ""
    var sort: FindingSort = .size
    var showUncertain = false
    var diskMapPath: String = "/"
    var showConfirm = false
    var showFullDiskAccessHelp = false
    private(set) var notice: CleanupNotice?
    var showNoticeDetails = false
    private(set) var undoing = false
    @ObservationIgnored private var noticeDismissTask: Task<Void, Never>?

    // Selection — totals are recomputed once per change, not on every render.
    var selection: Set<String> = [] { didSet { recomputeSelectionTotals() } }
    private(set) var selectedTotal: Int64 = 0
    private(set) var selectedByCategory: [CleanerCategory: Int64] = [:]
    private(set) var totalsByCategory: [CleanerCategory: Int64] = [:]
    private(set) var countsByCategory: [CleanerCategory: Int] = [:]
    /// Build tools running when the confirm sheet was opened.
    private(set) var busyTools: [String] = []
    /// What the confirm sheet will clean: one category's selection, or (nil)
    /// everything selected across all categories (the Overview).
    private(set) var cleanScope: CleanerCategory?

    // Environment
    private(set) var fullDiskAccess = FullDiskAccess.isGranted
    let history = CleanerHistory()
    private(set) var historyEntries: [HistoryEntry] = []
    @ObservationIgnored private var iconCache: [String: NSImage] = [:]

    // Uninstall
    var uninstallApp: AppRecord?
    var uninstallItems: [FindingItem] = []
    var uninstallSearch = ""
    private(set) var uninstallBusy = false

    init() {
        history.refreshStates()
        historyEntries = history.entries
    }

    // MARK: Scanning

    func startScan() {
        guard phase != .scanning, phase != .cleaning else { return }
        cancelRefreshes()
        let flag = CancelFlag()
        cancel = flag
        phase = .scanning
        progress = [:]
        scanFraction = 0
        status = "Getting ready"
        fullDiskAccess = FullDiskAccess.isGranted
        scanTask = Task { [weak self] in
            let result = await Scanner.run(cancel: flag, onProgress: { category, p in
                guard let self, self.cancel === flag, !flag.isCancelled else { return }
                self.progress[category] = p
            }, onStatus: { text, fraction in
                guard let self, self.cancel === flag, !flag.isCancelled else { return }
                self.status = text
                self.scanFraction = max(self.scanFraction, fraction)
            })
            guard let self, !flag.isCancelled else { return }
            self.apply(result)
        }
    }

    func cancelScan() {
        cancel?.cancel()
        scanTask?.cancel()
        phase = result == nil ? .idle : .ready
        status = ""
    }

    private func apply(_ result: ScanResult) {
        install(result, known: Set(self.result?.findings.map(\.id) ?? []))
        phase = .ready
        status = ""
    }

    /// Show new results. Findings seen before keep your choice; new ones start
    /// with the default (Safe items checked).
    private func install(_ new: ScanResult, known: Set<String>) {
        let ids = Set(new.findings.map(\.id))
        let fresh = new.findings.filter { !known.contains($0.id) && Self.isPreselected($0) }.map(\.id)
        result = new
        rebuildTopLevelClaims()
        selection = selection.intersection(ids).union(fresh)
        recomputeTotals()
    }

    // MARK: Refreshing one section

    /// The toolbar's refresh: the Overview rescans everything; any other
    /// section rescans only what it shows.
    func refreshCurrentSection() {
        guard result != nil else { startScan(); return }
        switch section ?? .overview {
        case .overview: startScan()
        case .diskMap: refreshDiskMap()
        case .category(let c): refresh(c)
        case .uninstall: refreshUninstall()
        case .history: refreshHistory()
        }
    }

    var isRefreshingCurrentSection: Bool {
        switch section ?? .overview {
        case .diskMap: diskMapRefreshing
        case .category(let c): refreshing.contains(c)
        case .uninstall: uninstallBusy
        default: false
        }
    }

    var canRefreshCurrentSection: Bool {
        guard result != nil else { return phase == .idle }
        guard phase == .ready else { return false }
        switch section ?? .overview {
        case .overview: return true
        case .diskMap: return !diskMapRefreshing && !refreshing.contains(.largeFiles)
        case .category(let c): return canRefresh(c)
        case .uninstall: return !uninstallBusy && (uninstallApp != nil || uninstallSearch.trimmingCharacters(in: .whitespaces).count >= 3)
        case .history: return true
        }
    }

    var refreshHelp: String {
        guard result != nil else { return "Scan your Mac" }
        switch section ?? .overview {
        case .overview: return "Rescan everything"
        case .diskMap: return diskMapNode.map { $0.path == "/" ? "Measure the whole disk again" : "Measure \($0.name) again" } ?? "Rescan"
        case .category(let c): return "Rescan \(c.title)"
        case .uninstall: return "Search again"
        case .history: return "Refresh History"
        }
    }

    func canRefresh(_ category: CleanerCategory) -> Bool {
        phase == .ready && !refreshing.contains(category) && category != .uninstall
            && !(category == .largeFiles && diskMapRefreshing)
    }

    func isRefreshing(_ category: CleanerCategory) -> Bool { refreshing.contains(category) }

    /// Rescan one category; its results replace the old ones when done.
    func refresh(_ category: CleanerCategory) {
        guard canRefresh(category) else { return }
        guard let map = result?.diskMap else { startScan(); return }   // nothing to build on
        let flag = CancelFlag()
        refreshFlags[category] = flag
        refreshing.insert(category)
        Task { [weak self] in
            let fresh = await Scanner.rescan(category, diskMap: map, cancel: flag)
            guard let self, self.refreshFlags[category] === flag else { return }
            self.refreshFlags[category] = nil
            self.refreshing.remove(category)
            guard !flag.isCancelled else { return }
            self.merge(category, fresh.findings, diskMap: fresh.diskMap)
        }
    }

    /// Measure the folder shown in the Disk Map again (only the Disk Map changes).
    func refreshDiskMap() {
        guard phase == .ready, !diskMapRefreshing, !refreshing.contains(.largeFiles),
              let map = result?.diskMap, let path = diskMapNode?.path else { return }
        let flag = CancelFlag()
        diskMapFlag = flag
        diskMapRefreshing = true
        Task { [weak self] in
            let fresh = await DiskMap.rebuild(path, in: map, home: NSHomeDirectory(), cancel: flag)
            guard let self, self.diskMapFlag === flag else { return }
            self.diskMapFlag = nil
            self.diskMapRefreshing = false
            guard !flag.isCancelled else { return }
            self.result?.diskMap = fresh
        }
    }

    func stopRefreshingCurrentSection() {
        switch section ?? .overview {
        case .diskMap:
            diskMapFlag?.cancel(); diskMapFlag = nil; diskMapRefreshing = false
        case .category(let c):
            refreshFlags[c]?.cancel(); refreshFlags[c] = nil; refreshing.remove(c)
        default: break
        }
    }

    private func cancelRefreshes() {
        refreshFlags.values.forEach { $0.cancel() }
        refreshFlags = [:]
        refreshing = []
        diskMapFlag?.cancel()
        diskMapFlag = nil
        diskMapRefreshing = false
    }

    /// Swap one category's findings for freshly scanned ones.
    private func merge(_ category: CleanerCategory, _ fresh: [Finding], diskMap: DiskNode) {
        guard var updated = result else { return }
        let known = Set(updated.findings.map(\.id))
        (updated.findings, updated.resolver) = Scanner.resolve(updated.findings.filter { $0.category != category } + fresh)
        // Only Large Files changes the map; others would put back a stale copy.
        if category == .largeFiles { updated.diskMap = diskMap }
        install(updated, known: known)
    }

    private func refreshUninstall() {
        if let app = uninstallApp {
            searchRelated(bundleIDs: [app.bundleID], names: app.names, include: DiskIO.exists(app.path) ? app.path : nil)
        } else {
            searchLeftovers()
        }
    }

    static func isPreselected(_ f: Finding) -> Bool {
        f.safety == .safe && f.isRemovable && !f.needsAdmin && f.category != .largeFiles
    }

    /// Free memory when the window closes; nothing keeps running.
    func reset() {
        cancelScan()
        cancelRefreshes()
        dismissNotice()
        result = nil
        selection = []
        totalsByCategory = [:]
        countsByCategory = [:]
        progress = [:]
        diskMapPath = "/"
        phase = .idle
        iconCache = [:]
        uninstallApp = nil
        uninstallItems = []
    }

    // MARK: Queries

    func findings(in category: CleanerCategory) -> [Finding] {
        guard let result else { return [] }
        var list = result.findings.filter { $0.category == category }
        if category == .leftovers && !showUncertain { list = list.filter { $0.group != "Uncertain matches" } }
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        if !q.isEmpty {
            list = list.filter { f in
                f.title.lowercased().contains(q) || f.reason.lowercased().contains(q)
                    || (f.group?.lowercased().contains(q) ?? false) || f.items.contains { $0.path.lowercased().contains(q) }
            }
        }
        switch sort {
        case .size: list.sort { $0.size > $1.size }
        case .date: list.sort { ($0.lastUsed ?? .distantPast) < ($1.lastUsed ?? .distantPast) }
        case .name: list.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        }
        return list
    }

    /// Findings grouped for display, groups ordered by their total size.
    func groupedFindings(in category: CleanerCategory) -> [(group: String, findings: [Finding])] {
        let list = findings(in: category)
        var order: [String] = []
        var groups: [String: [Finding]] = [:]
        for f in list {
            let g = f.group ?? category.title
            if groups[g] == nil { order.append(g) }
            groups[g, default: []].append(f)
        }
        if sort == .size {
            order.sort { groups[$0]!.reduce(0) { $0 + $1.size } > groups[$1]!.reduce(0) { $0 + $1.size } }
        }
        return order.map { ($0, groups[$0]!) }
    }

    func totalSize(in category: CleanerCategory) -> Int64 { totalsByCategory[category] ?? 0 }

    func selectedSize(in category: CleanerCategory) -> Int64 { selectedByCategory[category] ?? 0 }

    func count(in category: CleanerCategory) -> Int { countsByCategory[category] ?? 0 }

    /// Size, or the item count for findings that take no space (receipts, snapshots).
    func summary(in category: CleanerCategory) -> String {
        let size = totalSize(in: category)
        if size > 0 { return Bytes.text(size) }
        let n = count(in: category)
        return n == 1 ? "1 item" : "\(n) items"
    }

    private func recomputeTotals() {
        var totals: [CleanerCategory: Int64] = [:]
        var counts: [CleanerCategory: Int] = [:]
        for f in result?.findings ?? [] {
            totals[f.category, default: 0] += f.size
            counts[f.category, default: 0] += 1
        }
        totalsByCategory = totals
        countsByCategory = counts
        recomputeSelectionTotals()
    }

    /// Effective (deduplicated) selected bytes, overall and per category.
    private func recomputeSelectionTotals() {
        guard let result else { selectedTotal = 0; selectedByCategory = [:]; return }
        var perCategory: [CleanerCategory: Int64] = [:]
        var total: Int64 = 0
        for (finding, item) in result.effectiveItems(for: selection) {
            perCategory[finding.category, default: 0] += item.size
            total += item.size
        }
        selectedByCategory = perCategory
        selectedTotal = total
    }

    /// Open the confirm sheet for one category's selection, or for everything
    /// selected when `category` is nil, capturing what's running at that moment.
    func reviewAndClean(in category: CleanerCategory? = nil) {
        guard canClean else { return }
        cleanScope = category
        busyTools = Array(Set(toClean.flatMap(\.blockingProcesses)).intersection(ProcessProbe.executableNames())).sorted()
        showConfirm = true
    }

    var selectedFindings: [Finding] {
        result?.findings.filter { selection.contains($0.id) && $0.isRemovable } ?? []
    }

    func selectedFindings(in category: CleanerCategory) -> [Finding] {
        selectedFindings.filter { $0.category == category }
    }

    /// The selected findings the confirm sheet acts on (respects `cleanScope`).
    var toClean: [Finding] {
        guard let cleanScope else { return selectedFindings }
        return selectedFindings(in: cleanScope)
    }

    /// Effective bytes of `toClean`.
    var toCleanTotal: Int64 {
        cleanScope.map(selectedSize(in:)) ?? selectedTotal
    }

    /// Categories with something to clean in the current scope.
    var toCleanCategories: [CleanerCategory] {
        CleanerCategory.displayOrder.filter { (cleanScope == nil || $0 == cleanScope) && selectedSize(in: $0) > 0 }
    }

    var count: (selected: Int, total: Int) {
        (selectedFindings.count, result?.findings.count ?? 0)
    }

    // MARK: Selection

    func isSelected(_ f: Finding) -> Bool { selection.contains(f.id) }

    func setSelected(_ f: Finding, _ on: Bool) {
        guard f.isRemovable else { return }
        if on { selection.insert(f.id) } else { selection.remove(f.id) }
    }

    func selectAll(in category: CleanerCategory, safety: Safety?) {
        let ids = findings(in: category).filter { $0.isRemovable && (safety == nil || $0.safety == safety) }.map(\.id)
        selection.formUnion(ids)   // one assignment → one recompute
    }

    func selectNone(in category: CleanerCategory) {
        selection.subtract(findings(in: category).map(\.id))
    }

    /// Checked state of a set of findings (a group, or a whole list).
    func checkState(_ findings: [Finding]) -> CheckState {
        let removable = findings.filter(\.isRemovable)
        let n = removable.count { selection.contains($0.id) }
        return n == 0 ? .off : n == removable.count ? .on : .mixed
    }

    /// Check all of them, or uncheck all if they're all checked already.
    func toggle(_ findings: [Finding]) {
        let ids = findings.filter(\.isRemovable).map(\.id)
        if ids.allSatisfy(selection.contains) { selection.subtract(ids) } else { selection.formUnion(ids) }
    }

    /// Whether a category counts toward "Clean All" on the Overview.
    func isIncluded(_ category: CleanerCategory) -> Bool { !selectedFindings(in: category).isEmpty }

    /// Leave a whole category out of "Clean All", or bring back its default
    /// (Safe) selection — without opening it.
    func setIncluded(_ category: CleanerCategory, _ on: Bool) {
        let all = result?.findings.filter { $0.category == category && $0.isRemovable } ?? []
        if on { selection.formUnion(all.filter(Self.isPreselected).map(\.id)) } else { selection.subtract(all.map(\.id)) }
    }

    /// A category with nothing Safe has no default to bring back; open it to choose.
    func canInclude(_ category: CleanerCategory) -> Bool {
        isIncluded(category) || (result?.findings.contains { $0.category == category && Self.isPreselected($0) } ?? false)
    }

    /// Check exactly the Safe items in a category's visible list (one selection change).
    func selectSafeOnly(in category: CleanerCategory) {
        let visible = findings(in: category).filter(\.isRemovable)
        selection = selection.subtracting(visible.map(\.id)).union(visible.filter { $0.safety == .safe }.map(\.id))
    }

    /// No cleaning while results are being replaced.
    var canClean: Bool { phase == .ready && refreshing.isEmpty }


    // MARK: Cleaning

    /// Running apps among the selected findings that must quit first.
    var appsToQuit: [(bundleID: String, name: String)] {
        let ids = Set(toClean.flatMap(\.quitFirst))
        return NSWorkspace.shared.runningApplications.compactMap { app in
            guard let id = app.bundleIdentifier, ids.contains(id) else { return nil }
            return (id, app.localizedName ?? id)
        }
    }

    var commandsToRun: [String] {
        toClean.compactMap { f in
            if case .command(let argv, _) = f.action { return argv.joined(separator: " ") }
            return nil
        }
    }

    var needsAdmin: Bool { toClean.contains(where: \.needsAdmin) }

    /// Quit the apps that hold selected items (they can save documents), then move everything.
    func clean() async {
        guard result != nil, canClean else { return }
        showConfirm = false
        phase = .cleaning
        let quit = appsToQuit.map(\.bundleID)
        if !quit.isEmpty {
            status = "Quitting apps"
            _ = await RunningApps.quit(quit)
        }
        status = "Moving to Trash"
        guard let result else { phase = .idle; return }
        let findings = toClean
        let work = result.effectiveItems(for: Set(findings.map(\.id)))
        let outcome = await Remover.perform(work, allSelected: findings, history: history)
        historyEntries = history.entries
        post(outcome)
        // Remove what was handled from the results without a full rescan.
        let done = Set(outcome.entries.map(\.originalPath))
        var updated = result
        let remaining: [Finding] = updated.findings.compactMap { f in
            var f = f
            if f.items.isEmpty {
                return outcome.entries.contains { $0.title == f.title && $0.category == f.category } ? nil : f
            }
            f.items.removeAll { done.contains($0.path) }
            return f.items.isEmpty ? nil : f
        }
        // Item indices changed: rebuild the claims so containment stays exact.
        (updated.findings, updated.resolver) = Scanner.resolve(remaining)
        // A Disk Map refresh may have finished while files were moving.
        updated.diskMap = self.result?.diskMap ?? updated.diskMap
        self.result = updated
        rebuildTopLevelClaims()
        selection = selection.intersection(Set(updated.findings.map(\.id)))
        recomputeTotals()
        phase = .ready
        status = ""
    }

    // MARK: Cleanup notice

    private func post(_ outcome: Remover.Outcome) {
        notice = CleanupNotice(outcome: outcome)
        showNoticeDetails = false
        scheduleNoticeDismiss(after: 15)
    }

    /// The bar goes away by itself unless something needs reading.
    private func scheduleNoticeDismiss(after seconds: Double) {
        noticeDismissTask?.cancel()
        guard let notice, notice.problems.isEmpty else { return }
        let id = notice.id
        noticeDismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self, self.notice?.id == id, !self.showNoticeDetails else { return }
            self.notice = nil
        }
    }

    func dismissNotice() {
        noticeDismissTask?.cancel()
        notice = nil
        showNoticeDetails = false
    }

    /// Put back everything the last cleanup moved, then rescan what it came from.
    func undoLastCleanup() async {
        guard var n = notice, n.undoFailures == nil, !undoing else { return }
        undoing = true
        defer { undoing = false }
        noticeDismissTask?.cancel()
        // History may have changed meanwhile (Put Back, Empty from Trash).
        refreshHistory()
        let ids = Set(n.undoable.map(\.id))
        let entries = historyEntries.filter { ids.contains($0.id) && $0.state == .inTrash }
        n.undoFailures = await restore(entries)
        guard notice?.id == n.id else { return }
        notice = n
        scheduleNoticeDismiss(after: 6)
        for category in Set(entries.map(\.category)) {
            if category == .uninstall { if uninstallApp != nil || !uninstallSearch.isEmpty { refreshUninstall() } } else { refresh(category) }
        }
    }

    // MARK: History

    func refreshHistory() {
        history.refreshStates()
        historyEntries = history.entries
    }

    func restore(_ entries: [HistoryEntry]) async -> [String] {
        let failures = await Remover.restore(entries, history: history)
        historyEntries = history.entries
        return failures
    }

    func emptyFromTrash(_ entries: [HistoryEntry]) async {
        _ = await Remover.emptyFromTrash(entries, history: history)
        historyEntries = history.entries
    }

    // MARK: Uninstall

    func chooseAppToUninstall() {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.applicationBundle]
        panel.allowsMultipleSelection = false
        panel.message = "Choose an app to uninstall"
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url { prepareUninstall(path: url.path) }
    }

    func prepareUninstall(path: String) {
        guard let bundle = Bundle(path: path), let id = bundle.bundleIdentifier else { return }
        let info = bundle.infoDictionary ?? [:]
        let name = (path as NSString).lastPathComponent.replacingOccurrences(of: ".app", with: "")
        let names = [info["CFBundleName"], info["CFBundleDisplayName"], info["CFBundleExecutable"]].compactMap { $0 as? String } + [name]
        uninstallApp = AppRecord(path: path, bundleID: id, name: name, names: names, lastUsed: nil, isApple: id.hasPrefix("com.apple."))
        uninstallSearch = ""
        searchRelated(bundleIDs: [id], names: names, include: path)
    }

    /// Search leftovers by name or bundle ID — works for apps removed long ago.
    func searchLeftovers() {
        let term = uninstallSearch.trimmingCharacters(in: .whitespaces)
        guard term.count >= 3 else { return }
        uninstallApp = nil
        searchRelated(bundleIDs: term.contains(".") ? [term] : [], names: [term], containing: term, include: nil)
    }

    private func searchRelated(bundleIDs: [String], names: [String], containing: String? = nil, include appPath: String?) {
        uninstallBusy = true
        uninstallItems = []
        uninstallSelection = []
        let home = NSHomeDirectory()
        Task {
            let policy = SafetyPolicy(home: home, userVarFolder: Remover.userVarFolder())
            let paths = await DiskIO.run {
                RelatedFiles.find(bundleIDs: bundleIDs, names: names, containing: containing, home: home)
            }
            let all = ((appPath.map { [$0] } ?? []) + paths).filter { policy.check($0) == .allowed }
            let sizes = await DiskIO.sizes(all)
            uninstallItems = all.compactMap { p in sizes[p].map { FindingItem(path: p, size: $0.allocated, modified: $0.newest) } }
                .sorted { $0.size > $1.size }
            uninstallSelection = Set(uninstallItems.map(\.path))   // everything found starts checked
            uninstallBusy = false
        }
    }

    /// Paths checked for removal (explicit — an empty set means nothing).
    var uninstallSelection: Set<String> = []

    var uninstallSelectedItems: [FindingItem] {
        uninstallItems.filter { uninstallSelection.contains($0.path) }
    }

    func uninstall() async {
        let items = uninstallSelectedItems
        // A category rescan finishing afterwards would list the removed files again.
        guard !items.isEmpty, refreshing.isEmpty else { return }
        let title = uninstallApp?.name ?? uninstallSearch
        let quit = uninstallApp.map { [$0.bundleID] } ?? []
        if !quit.isEmpty { _ = await RunningApps.quit(quit) }
        let finding = Finding(id: Finding.makeID(.uninstall, title), category: .uninstall, title: title,
                              reason: "", afterRemoval: "", safety: .review, items: items, group: nil, lastUsed: nil,
                              action: .trash, quitFirst: quit,
                              needsAdmin: items.contains { DiskIO.ownerUID($0.path) != getuid() })
        uninstallBusy = true
        let outcome = await Remover.perform(items.map { (finding, $0) }, allSelected: [finding], history: history)
        historyEntries = history.entries
        post(outcome)
        uninstallItems.removeAll { item in outcome.entries.contains { $0.originalPath == item.path } }
        uninstallSelection.formIntersection(uninstallItems.map(\.path))
        uninstallBusy = false
    }

    // MARK: Disk Map

    var diskMapNode: DiskNode? {
        result?.diskMap?.node(at: diskMapPath) ?? result?.diskMap
    }

    /// Bytes of findings under a path (for "X reclaimable" badges). Only
    /// outermost claims count, so a worktree and the `target/` inside it aren't
    /// added twice.
    func reclaimable(under path: String) -> (size: Int64, categories: [CleanerCategory]) {
        var total: Int64 = 0
        var cats = Set<CleanerCategory>()
        for claim in topLevelClaims where claim.path == path || SafetyPolicy.isInside(claim.path, path) {
            total += claim.size
            cats.insert(claim.category)
        }
        return (total, CleanerCategory.displayOrder.filter(cats.contains))
    }

    /// Removable items not contained in another finding's item; rebuilt per scan.
    @ObservationIgnored private var topLevelClaims: [(path: String, size: Int64, category: CleanerCategory)] = []

    private func rebuildTopLevelClaims() {
        guard let result else { topLevelClaims = []; return }
        topLevelClaims = result.findings.filter(\.isRemovable).flatMap { f in
            f.items.enumerated().compactMap { i, item in
                result.resolver.containedIn[ScanResult.claimID(f.id, i)] == nil ? (item.path, item.size, f.category) : nil
            }
        }
    }

    /// Select every finding item under a Disk Map folder.
    func selectFindings(under path: String) {
        guard let result else { return }
        selection.formUnion(result.findings.filter { f in
            f.isRemovable && f.items.contains { $0.path == path || SafetyPolicy.isInside($0.path, path) }
        }.map(\.id))
    }

    // MARK: Helpers

    func icon(for path: String) -> NSImage {
        if let cached = iconCache[path] { return cached }
        let image = NSWorkspace.shared.icon(forFile: path)
        iconCache[path] = image
        return image
    }

    func reveal(_ path: String) { reveal([path]) }

    /// Select the items in Finder (one window, all of them selected).
    func reveal(_ paths: [String]) {
        let urls = paths.filter(DiskIO.exists).map { URL(fileURLWithPath: $0) }
        if !urls.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(urls) }
    }

    func openFullDiskAccessSettings() { FullDiskAccess.openSettings() }

    /// Full Disk Access can only be granted to an app bundle.
    var canGrantFullDiskAccess: Bool { AppRelaunch.isAppBundle }

    /// Select the app in Finder so it can be dragged into the Full Disk Access list.
    func revealAppForFullDiskAccess() { reveal(Bundle.main.bundleURL.path) }

    /// The grant only applies to a newly started process.
    func relaunchForFullDiskAccess() { AppRelaunch.relaunch() }
}

enum Bytes {
    /// Decimal units, like Finder. "—" for zero, for size columns.
    static func format(_ n: Int64) -> String {
        n == 0 ? "—" : n.formatted(.byteCount(style: .file))
    }

    /// For sentences ("Zero KB selected").
    static func text(_ n: Int64) -> String { n.formatted(.byteCount(style: .file)) }
}
