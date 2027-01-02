import SwiftUI
import Observation
import UniformTypeIdentifiers
import CloudKit

struct ImportIssue: Identifiable {
    let id = UUID()
    let filename: String
    let message: String
    var documentID: UUID?
}
struct ImportReport: Identifiable {
    let id = UUID()
    var imported = 0
    var duplicates = 0
    var issues: [ImportIssue] = []
}

@MainActor @Observable
final class LibraryStore {
    private(set) var documents: [HouseholdDocument] = []
    var destination: LibraryDestination? = .overview {
        didSet {
            selectedOverride = nil
            searchEverywhere = false
            // The home page shows where a document's details would, so arriving there clears the selection.
            if destination == .overview { selectedIDs = [] }
            refreshTextSearch()
        }
    }
    /// The list's selection; several documents open the bulk editor instead of one document.
    var selectedIDs: Set<UUID> = []
    /// The single selected document, if exactly one is selected. Setting it selects only that one.
    var selection: UUID? {
        get { selectedIDs.count == 1 ? selectedIDs.first : nil }
        set { selectedIDs = newValue.map { [$0] } ?? [] }
    }
    var search = "" {
        didSet {
            selectedOverride = nil
            if search.isEmpty { searchEverywhere = false }
            refreshTextSearch()
        }
    }
    /// Search the whole archive rather than the destination in the sidebar. Filter chips still apply:
    /// only the destination is widened. Trash stays separate — nothing outside it is searched from there.
    var searchEverywhere = false { didSet { if searchEverywhere != oldValue { refreshTextSearch() } } }
    /// How many documents the same search finds outside this destination, when it found none inside.
    private(set) var elsewhereCount = 0
    /// True where the sidebar is narrowing what search covers, so "Everywhere" would show more.
    var searchIsNarrowed: Bool {
        switch destination {
        case .inbox, .favorites, .collection: true
        default: false
        }
    }
    private(set) var overview = HomeOverview()
    /// The newest documents, for the home page; it shows them however the list is sorted.
    private(set) var recentDocuments: [HouseholdDocument] = []
    var filter = LibraryFilter() { didSet { if filter != oldValue { selectedOverride = nil; refreshTextSearch() } } }
    private(set) var facets = LibraryFacets()
    private(set) var savedViews: [SavedView] = []
    private(set) var entityKinds: [String: EntityKind] = [:]
    private(set) var addedReminders: [String: String] = [:]
    var errorMessage: String?
    var cloudStatus = "Archive sync is off"
    var cloudHasError = false
    var cloudReadOnly = false { didSet { if oldValue != cloudReadOnly { updateFolderAccess() } } }
    var cloudAccessSuspended = false { didSet { if oldValue != cloudAccessSuspended { updateFolderAccess() } } }
    var cloudEnabled = false
    var cloudBusy = false
    /// Why this Mac isn't using the iCloud archive, when the resolver decided to stay local.
    var archiveNote: String?
    /// Set when an archive holding documents could move to iCloud; the owner confirms first.
    var cloudProposal = false
    var cloudConflicts: [StoredSyncConflict] = []
    @ObservationIgnored private var cloudCoordinator: CloudSyncCoordinator?
    @ObservationIgnored private var cloudTimer: Task<Void, Never>?
    @ObservationIgnored private var accountObserver: NSObjectProtocol?
    private(set) var startupError: String?
    private(set) var isReady = false
    private(set) var isLoading = false
    private(set) var collections: [LibraryCollection] = []
    var newestFirst = true { didSet { refreshTextSearch() } }
    private(set) var isImporting = false
    private(set) var importProgress = ""
    private(set) var lastImportMessage = ""
    var importReport: ImportReport?
    private(set) var processing: [UUID: ProcessingSnapshot] = [:]
    private(set) var isSearchingText = false
    private(set) var textSearchError: String?
    private(set) var textSearchService: TextSearchService?
    private(set) var snippets: [UUID: String] = [:]
    private(set) var totalResults = 0
    private(set) var statistics = LibraryStatistics()
    private(set) var usage: ArchiveUsage?
    private(set) var isMeasuringUsage = false
    private(set) var usageError: String?
    private(set) var storageState: DocumentStorageState?
    private(set) var storageError: String?
    private(set) var pendingProcessingCount = 0
    private(set) var isLoadingMore = false
    private(set) var isRebuildingIndex = false
    private var pageLimit = 50
    var hasMore: Bool { documents.count < totalResults }
    private var selectedOverride: HouseholdDocument?
    var selectedDocument: HouseholdDocument? { documents.first { $0.id == selection } ?? (selectedOverride?.id == selection ? selectedOverride : nil) }
    private(set) var analysis: [UUID: AnalysisSnapshot] = [:]
    /// Documents with text transcribed from a page image by Apple Intelligence.
    private(set) var readByModel: Set<UUID> = []
    @ObservationIgnored private var intelligenceProcessor: DocumentIntelligenceProcessor?
    @ObservationIgnored private var processor: DocumentProcessor?
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var searchGeneration = 0
    /// Changes in the same update that brings a different query's results, so the list gets a
    /// fresh table. Growing a SwiftUI List in place, with rows inserted above one already shown,
    /// makes AppKit log a reentrant NSTableView delegate call (a 40-line SwiftUI app does it too).
    private(set) var listIdentity = 0
    /// Whether the rows on screen are search results; it follows the results, not the search field.
    private(set) var showingSearchResults = false
    @ObservationIgnored private var shownQuery: ShownQuery?
    private struct ShownQuery: Equatable { let text: String, destination: LibraryDestination?, filter: LibraryFilter, newestFirst: Bool }
    @ObservationIgnored private let processingEnabled: Bool
    func processingHistory(_ id: UUID) throws -> ProcessingHistory {
        guard let repository else { throw ArchiveError.missingRecord }
        return try repository.history(id)
    }
    func undoFiling(_ id: UUID, event: UUID) throws {
        guard let repository, canReceiveFiles else { throw ArchiveError.missingRecord }
        try repository.undoFiling(id, event: event)
        analysisDidUpdate(id)
    }

    func healthInputs() throws -> ([HouseholdDocument], Set<UUID>) {
        guard let repository, isReady, !cloudAccessSuspended else { throw ArchiveError.missingRecord }
        return try (repository.documents(), repository.cloudOriginalIDs())
    }
    let backups = BackupController()
    var showBackups = false
    var isRestoredCopy: Bool { BackupController.isRestore(storage.root) }
    let storage: DocumentStorageManager
    let thumbnails: ThumbnailService
    @ObservationIgnored private var repository: ArchiveRepository?
    @ObservationIgnored private var importer: DocumentImporter?
    @ObservationIgnored private var pendingURLs: [URL] = []
    private(set) var inboxFolder: InboxFolder?
    private(set) var readerSettings: ReaderSettings?
    @ObservationIgnored private var sharedInbox: InboxFolder?
    @ObservationIgnored private var shareObserver: NSObjectProtocol?
    var canReceiveFiles: Bool { isReady && !isLoading && !switchingArchive && !cloudReadOnly && !cloudAccessSuspended }
    private var switchingArchive = false
    var isSharedArchive = false
    var settingsNavigation = SettingsNavigation()
    var showProcessingSetup = false
    var canConfigureFolder: Bool { canReceiveFiles && inboxFolder != nil && inboxFolder?.refiling?.blocked != true }
    var inboxFolderURL: URL? { inboxFolder?.url }
    private(set) var filingRules: [FilingRule] = []
    private(set) var rulesMessage = ""
    private(set) var organizeItems: [InboxBatchItem] = []
    private(set) var exportProgress: (done: Int, total: Int)?
    var exportResult: ExportResult?
    private(set) var paperlessProgress: (done: Int, total: Int)?
    var paperlessSummary: String?
    @ObservationIgnored private var exportTask: Task<Void, Never>?
    var isOrganizingInbox = false
    var showPDFWorkspace = false
    func selectedPDFs() throws -> [HouseholdDocument] {
        guard let repository, canReceiveFiles else { throw ArchiveError.missingRecord }
        var ordered = documents.filter { selectedIDs.contains($0.id) }
        for id in selectedIDs.subtracting(ordered.map(\.id)) {
            guard let doc = try repository.document(id) else { throw ArchiveError.missingRecord }
            ordered.append(doc)
        }
        return ordered
    }

    func importPageCopies(_ files: [URL]) async throws -> Int {
        guard let importer, canReceiveFiles, allowCloudEdit() else { throw ArchiveError.missingRecord }
        var count = 0
        defer {
            refreshProcessingOverview()
            refreshTextSearch()
            if processingEnabled { processor?.start(); intelligenceProcessor?.start() }
            syncNow()
            lastImportMessage = "Created \(count) PDF copies"
        }
        for url in files {
            try Task.checkCancellation()
            guard canReceiveFiles else { throw ArchiveError.missingRecord }
            let result = try await importer.importFile(url)
            if !result.isDuplicate { count += 1 }
        }
        return count
    }

    var showSimilar = false
    var showOrganizeInbox = false

    /// An isolated library can run the full processor without opening the user’s cloud or Share destinations.
    @ObservationIgnored private let isolatedDefaults: UserDefaults?
    init(root: URL = DocumentStorageManager.defaultRoot, processingEnabled: Bool = true, isolatedDefaults: UserDefaults? = nil) {
        self.isolatedDefaults = isolatedDefaults
        self.processingEnabled = processingEnabled
        storage = DocumentStorageManager(root: root)
        thumbnails = ThumbnailService(storage: storage)
    }
    private(set) var fieldRevision = 0
    func refreshCloudState() {
        fieldRevision &+= 1
        if isOrganizingInbox { refreshOrganizeItems() }
        cloudConflicts = (try? repository?.syncConflicts()) ?? []
        collections = (try? repository?.collections()) ?? collections
        if let id = selection { selectedOverride = try? repository?.document(id) }
        refreshTextSearch(resetLimit: false)
    }
    func connectCloud() async {
        guard !isRestoredCopy else { return }
        guard let repository, let reader = textSearchService, isolatedDefaults == nil, !cloudBusy, !switchingArchive else { return }
        cloudBusy = true; defer { cloudBusy = false }
        do {
            let binding: CloudArchiveBinding
            if let existing = try repository.cloudBinding() { binding = existing.0 }
            else {
                // Explicit enable must follow the same one-archive decision as launch.
                // Re-check after the network call in case a local import happened in the meantime.
                let zones = try await CloudSetup.archives().filter { !$0.shared }
                guard !switchingArchive else { return }
                let facts = ArchiveFacts(localArchiveID: repository.archiveID, documentCount: try repository.documentCount(),
                                         binding: nil, pausedByOwner: false, privateZones: zones)
                switch ArchiveResolver.resolve(facts) {
                case .join(let existing):
                    guard !isImporting, paperlessProgress == nil, inboxFolder?.scanning != true,
                          sharedInbox?.scanning != true else { cloudStatus = "Finish importing before connecting to iCloud."; return }
                    await openCloudArchive(existing)
                    return
                case .stayLocal(let reason): archiveNote = reason; cloudStatus = reason; return
                case .connect, .upload: binding = try await CloudSetup.privateBinding(archiveID: repository.archiveID)
                }
            }
            guard CloudSetup.containerID == binding.containerID, CloudSetup.environment == binding.environment else { throw CloudArchiveError.setupRequired }
            if binding.shared { cloudAccessSuspended = true }
            let transport = CloudKitArchiveTransport(binding: binding)
            try await transport.verifyAccount()
            let writable = try await transport.canWrite()
            guard !switchingArchive else { return }
            try repository.bindCloud(binding)
            cloudReadOnly = !writable
            cloudEnabled = true; cloudHasError = false; cloudAccessSuspended = false; archiveNote = nil
            UserDefaults.standard.removeObject(forKey: Self.cloudPausedKey)
            await storage.setCloudTransport(transport)
            guard !switchingArchive else { return }
            cloudCoordinator = CloudSyncCoordinator(repository: repository, storage: storage, reader: reader, transport: transport,
                onStatus: { [weak self] status, failed in self?.cloudStatus = status; self?.cloudHasError = failed },
                onUpdate: { [weak self] in self?.refreshCloudState(); self?.processUnprocessedRemote() }, onAccess: { [weak self] writable in self?.cloudReadOnly = !writable },
                onSuspended: { [weak self] in self?.cloudAccessSuspended = binding.shared; self?.cloudEnabled = false; self?.cloudTimer?.cancel() })
            cloudCoordinator?.schedule()
            cloudTimer?.cancel()
            cloudTimer = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(60)) } catch { break }
                    self?.cloudCoordinator?.schedule()
                    self?.processUnprocessedRemote()
                }
            }
            if accountObserver == nil {
                accountObserver = NotificationCenter.default.addObserver(forName: .CKAccountChanged, object: nil, queue: .main) { [weak self] _ in
                    // Not `pauseCloud()`: that records an owner's pause and would leave iCloud off.
                    // Reconnecting re-verifies the account and refuses a different one.
                    Task { @MainActor in
                        guard let self, self.accountObserver != nil, !self.switchingArchive else { return }
                        self.cloudAccessSuspended = binding.shared
                        self.cloudEnabled = false
                        self.cloudReadOnly = true
                        await self.stopCloudTransport()
                        await self.connectCloud()
                    }
                }
            }
        } catch { cloudStatus = error.localizedDescription; cloudHasError = true }
    }
    /// Only the owner pauses iCloud. The pause is remembered so launch doesn't reconnect.
    func pauseCloud() async {
        guard !isSharedArchive, !cloudBusy, !switchingArchive else { return }
        if let accountObserver { NotificationCenter.default.removeObserver(accountObserver); self.accountObserver = nil }
        await stopCloudTransport()
        try? repository?.disableCloud(); cloudEnabled = false
        UserDefaults.standard.set(true, forKey: Self.cloudPausedKey)
        cloudStatus = "iCloud is paused"; cloudHasError = false
    }
    private func stopCloudTransport() async {
        cloudTimer?.cancel(); cloudTimer = nil
        await cloudCoordinator?.stop(); cloudCoordinator = nil
        await storage.setCloudTransport(nil)
    }
    func shutdownForSwitch() async {
        switchingArchive = true
        await backups.stop()
        inboxFolder?.stop(); sharedInbox?.stop()
        cloudTimer?.cancel(); searchTask?.cancel()
        await cloudCoordinator?.stop(); await processor?.stop(); await intelligenceProcessor?.stop()
        if let shareObserver { DistributedNotificationCenter.default().removeObserver(shareObserver); self.shareObserver = nil }
        if let accountObserver { NotificationCenter.default.removeObserver(accountObserver); self.accountObserver = nil }
    }
    func syncNow() { cloudCoordinator?.schedule() }

    // MARK: The one archive

    static let cloudPausedKey = "StowKitCloudPausedByOwner"
    /// This Mac's own archive ID, remembered so a stale iCloud copy of it is never reopened.
    static let thisMacArchiveKey = "StowKitThisMacArchiveID"
    private var isThisMacArchive: Bool { storage.root.standardizedFileURL == DocumentStorageManager.defaultRoot.standardizedFileURL }
    var archiveTitle: String { isRestoredCopy ? "Restored copy" : isSharedArchive ? "Shared Household" : (cloudEnabled ? "iCloud" : "On This Mac") }

    /// Launch-time: find the one archive in iCloud and use it. See `ArchiveResolver`.
    private func resolveArchive() async {
        guard let repository, CloudSetup.containerID != nil else { return }
        var facts = ArchiveFacts(localArchiveID: repository.archiveID, documentCount: (try? repository.documentCount()) ?? 1,
            binding: try? repository.cloudBinding(), pausedByOwner: UserDefaults.standard.bool(forKey: Self.cloudPausedKey), privateZones: [])
        if facts.binding?.1 != true && !facts.pausedByOwner {
            do { facts.privateZones = try await CloudSetup.archives().filter { !$0.shared } }
            catch { cloudStatus = error.localizedDescription; cloudHasError = true; return }
        }
        guard !switchingArchive else { return }
        switch ArchiveResolver.resolve(facts) {
        case .connect: await connectCloud()
        case .upload:
            // A new Mac may use Drive for intake without uploading the entire library.
            cloudStatus = "Archive stored on this Mac"
        case .join(let binding): await openCloudArchive(binding)
        case .stayLocal(let reason): archiveNote = reason; cloudStatus = reason
        }
    }
    private func openCloudArchive(_ binding: CloudArchiveBinding) async {
        switchingArchive = true
        updateFolderAccess()
        do {
            await stopCloudTransport()
            await processor?.stop(); await intelligenceProcessor?.stop()
            let root = try CloudSetup.prepareArchive(binding)
            NotificationCenter.default.post(name: .stowKitSwitchArchive, object: root)
        } catch {
            switchingArchive = false
            cloudStatus = error.localizedDescription
            cloudHasError = true
            updateFolderAccess()
            if processingEnabled && canReceiveFiles { processor?.start(); intelligenceProcessor?.start() }
        }
    }

    // MARK: Saved views and tags

    func apply(_ view: SavedView) {
        destination = view.destination; search = view.query; filter = view.filter
        searchEverywhere = view.everywhere == true && view.destination != .trash
    }
    func saveCurrentView(named name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        storeViews(savedViews + [SavedView(name: trimmed, destination: destination ?? .recent, query: search, filter: filter, everywhere: searchEverywhere)])
    }
    func deleteSavedView(_ id: UUID) { storeViews(savedViews.filter { $0.id != id }) }
    private func storeViews(_ views: [SavedView]) {
        do { try repository?.saveSavedViews(views); savedViews = views }
        catch { errorMessage = "Your saved views could not be saved.\n\n\(error.localizedDescription)" }
    }
    func showTag(_ tag: String) { destination = .recent; search = ""; filter = LibraryFilter(tag: tag) }
    /// The home page, with nothing selected: it shows where a document's details would.
    func showOverview() { destination = .overview; search = ""; filter = LibraryFilter(); selectedIDs = [] }
    func openSearchResults(selecting id: UUID? = nil) {
        destination = .recent
        selection = id
    }
    func navigate(to place: LibraryDestination?) {
        guard let place, place != destination else { return }
        search = ""
        filter = LibraryFilter()
        selectedIDs = []
        destination = place
    }
    func showCollection(_ name: String) { destination = .collection(name); search = ""; filter = LibraryFilter() }
    func showInbox() { destination = .inbox; search = ""; filter = LibraryFilter() }
    func show(upcoming: LibraryFilter.Upcoming) { destination = .recent; search = ""; filter = LibraryFilter(upcoming: upcoming); newestFirst = true }
    func showUnfiled() { destination = .recent; search = ""; filter = LibraryFilter(noCollection: true) }
    /// Widen the current search to the whole archive, from wherever the sidebar is.
    func searchEverything() { searchEverywhere = true }
    func showUpcoming() { destination = .recent; search = ""; filter = LibraryFilter(upcoming: .soon); newestFirst = true }
    func hasReminder(_ id: UUID, _ kind: ReminderDraft.Kind) -> Bool { addedReminders["\(id):\(kind.rawValue)"] != nil }
    /// Only on the owner's click; macOS asks for Reminders access the first time.
    func addReminder(for document: HouseholdDocument, kind: ReminderDraft.Kind) {
        guard let draft = ReminderDraft.make(for: document, kind: kind) else { return }
        Task {
            do {
                let identifier = try await ReminderService.add(draft)
                var added = addedReminders
                added["\(document.id):\(kind.rawValue)"] = identifier
                try? repository?.saveAddedReminders(added)
                addedReminders = added
            } catch { errorMessage = error.localizedDescription }
        }
    }
    func customFields(_ id: UUID) throws -> [String: String] {
        guard let repository else { throw ArchiveError.missingRecord }
        return try repository.customFields(id)
    }
    func saveCustomFields(_ values: [String: String], for id: UUID) throws {
        guard canReceiveFiles, let repository else { throw ArchiveError.missingRecord }
        try repository.saveCustomFields(values, for: id)
        syncNow()
        refreshTextSearch(resetLimit: false)
    }
    func profileDocuments(_ entity: String) async throws -> SearchPage {
        guard let textSearchService else { throw ArchiveError.missingRecord }
        return try await textSearchService.search("", destination: .recent, filter: LibraryFilter(entity: entity), newestFirst: true)
    }
    func showEntity(_ name: String) { destination = .recent; search = ""; filter = LibraryFilter(entity: name) }
    func kind(of entity: String) -> EntityKind? { entityKinds[entity.lowercased()] }
    func setKind(_ kind: EntityKind?, for entity: String) {
        var kinds = entityKinds
        kinds[entity.lowercased()] = kind
        do { try repository?.saveEntityKinds(kinds); entityKinds = kinds }
        catch { errorMessage = error.localizedDescription }
    }
    func renameEntity(_ old: String, to new: String) {
        guard allowCloudEdit(), let repository else { return }
        do {
            let changed = try repository.renameEntity(old, to: new)
            if let kind = kind(of: old), !new.isEmpty { setKind(kind, for: new) }
            if filter.entity?.caseInsensitiveCompare(old) == .orderedSame { filter.entity = new.isEmpty ? nil : new }
            lastImportMessage = "\(new.isEmpty ? "Removed" : "Renamed") it on \(changed) \(changed == 1 ? "document" : "documents")"
            refreshTextSearch(resetLimit: false); syncNow()
        } catch { errorMessage = "The change could not be saved.\n\n\(error.localizedDescription)" }
    }
    /// Documents sharing a person or thing with this one (see `FullTextIndex.related`).
    func related(to document: HouseholdDocument) async -> [(document: HouseholdDocument, shared: [String])] {
        guard !document.entityList.isEmpty, let service = textSearchService else { return [] }
        return (try? await service.related(to: document)) ?? []
    }
    func renameTag(_ old: String, to new: String) {
        guard allowCloudEdit(), let repository else { return }
        do {
            let changed = try repository.renameTag(old, to: new)
            if filter.tag?.caseInsensitiveCompare(old) == .orderedSame { filter.tag = new.isEmpty ? nil : new }
            lastImportMessage = "\(new.isEmpty ? "Removed" : "Renamed") the tag on \(changed) \(changed == 1 ? "document" : "documents")"
            refreshTextSearch(resetLimit: false); syncNow()
        } catch { errorMessage = "The tag could not be changed.\n\n\(error.localizedDescription)" }
    }

    // MARK: Filing rules

    func filingIdeas(includeHistory: Bool) throws -> [FilingIdea] {
        guard let repository else { throw ArchiveError.missingRecord }
        return try repository.filingIdeas(includeHistory: includeHistory)
    }

    func decideIdea(_ idea: FilingIdea, approve: Bool, includeHistory: Bool) throws {
        guard let repository, canReceiveFiles else { throw ArchiveError.missingRecord }
        filingRules = try repository.decideIdea(idea, approve: approve, includeHistory: includeHistory)
        rulesMessage = approve ? "Rule saved. Existing documents haven’t changed." : "Suggestion dismissed."
    }

    func saveRule(_ rule: FilingRule) {
        var rules = filingRules
        if let index = rules.firstIndex(where: { $0.id == rule.id }) { rules[index] = rule } else { rules.append(rule) }
        storeRules(rules)
    }
    func deleteRule(_ id: UUID) { storeRules(filingRules.filter { $0.id != id }) }
    func moveRules(from source: IndexSet, to destination: Int) {
        var rules = filingRules; rules.move(fromOffsets: source, toOffset: destination); storeRules(rules)
    }
    private func storeRules(_ rules: [FilingRule]) {
        do { try repository?.saveFilingRules(rules); filingRules = rules; rulesMessage = "" }
        catch { errorMessage = "Your rules could not be saved.\n\n\(error.localizedDescription)" }
    }
    func applyRulesToAll() {
        guard allowCloudEdit(), let repository else { return }
        do {
            let changed = try repository.applyFilingRulesToAll()
            rulesMessage = changed == 0 ? "No documents needed changes." : "Rules changed \(changed) \(changed == 1 ? "document" : "documents")."
            refreshTextSearch(resetLimit: false); refreshProcessingOverview(); syncNow()
        } catch { errorMessage = "Rules could not be applied.\n\n\(error.localizedDescription)" }
    }

    // MARK: Inbox folder

    func useInboxFolder(_ folder: URL, processed: URL? = nil, options: FilingOptions? = nil) throws {
        guard canConfigureFolder, let inboxFolder else { throw CocoaError(.fileWriteNoPermission) }
        try inboxFolder.use(folder, processed: processed, options: options)
    }
    func recoverDocuments(_ urls: [URL]) async -> String {
        guard canReceiveFiles, let importer, !isImporting else { return "Wait for the current import to finish." }
        isImporting = true
        defer { isImporting = false; importProgress = "" }
        var added = 0, existing = 0, failed = 0
        for url in urls {
            guard canReceiveFiles, !Task.isCancelled else { break }
            importProgress = "Restoring \(url.lastPathComponent)"
            do {
                let result = try await importer.importFile(url)
                if result.isDuplicate { existing += 1 }
                else { added += 1; inboxDidImport(result) }
            } catch { failed += 1 }
        }
        collections = (try? repository?.collections()) ?? collections
        refreshProcessingOverview()
        refreshTextSearch()
        syncNow()
        return "Restored \(added) · Already in library \(existing) · Failed \(failed)"
    }

    func refreshPortableMetadata(_ urls: [URL], options: FilingOptions) async -> String {
        guard let repository, canReceiveFiles, options.storage != .database else { return "Writing metadata is off." }
        var updated = 0, skipped = 0
        for file in urls {
            guard canReceiveFiles, !Task.isCancelled else { break }
            do {
                try InboxFiles.requireExternal(file, archive: storage.root)
                let digest = try await MetadataRecovery.identity(file)
                guard let document = try repository.matching(hash: digest), document.trashedAt == nil else { skipped += 1; continue }
                try await MetadataRecovery.refresh(file, from: document, options: options)
                updated += 1
            } catch { skipped += 1 }
        }
        return "Verified or updated \(updated) · Skipped \(skipped)"
    }

    func openInboxFolder() {
        guard let url = inboxFolderURL else { return }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        NSWorkspace.shared.open(url)
    }
    private func updateFolderAccess() {
        if canReceiveFiles {
            inboxFolder?.start()
            sharedInbox?.start()
        } else {
            inboxFolder?.stop()
            sharedInbox?.stop()
        }
    }
    private func startFolders(_ importer: DocumentImporter) {
        let allowed = { [weak self] in self?.canReceiveFiles == true }
        inboxFolder = InboxFolder(importer: importer, defaults: isolatedDefaults ?? .standard, waitForAnalysis: true,
                                  startWorkers: { [weak self] in self?.processor?.start(); self?.intelligenceProcessor?.start() },
                                  canImport: allowed,
                                  onImported: { [weak self] in self?.inboxDidImport($0) })
        // A Share extension drop has no target archive. Keep it out of other people's households.
        if isolatedDefaults == nil, !isSharedArchive, let folder = ShareDropbox.folder {
            sharedInbox = InboxFolder(importer: importer, fixedFolder: folder, canImport: allowed,
                                      onImported: { [weak self] in self?.inboxDidImport($0) })
            shareObserver = DistributedNotificationCenter.default().addObserver(forName: ShareDropbox.notification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in await self?.sharedInbox?.scan() }
            }
        }
        updateFolderAccess()
    }
    func checkInboxFolder() {
        guard canReceiveFiles else { return }
        Task { await inboxFolder?.scan(retry: true) }
    }
    /// Background imports update the lists but never move the owner's selection or view.
    private func inboxDidImport(_ result: ImportResult) {
        guard !result.isDuplicate else { return }
        collections = (try? repository?.collections()) ?? collections
        if let snapshot = try? repository?.processingJob(result.document.id)?.snapshot {
            processing[result.document.id] = snapshot
        }
        if processingEnabled { processor?.start(); intelligenceProcessor?.start() }
        refreshProcessingOverview()
        refreshTextSearch(resetLimit: false)
        syncNow()
    }

    // MARK: Local copies (iCloud Drive–style)

    /// Cheap enough for list rows: a single file-existence check, no reads.
    func isDownloaded(_ document: HouseholdDocument) -> Bool {
        guard let url = try? storage.originalURL(for: document.relativePath) else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }
    func download(_ id: UUID) {
        guard let document = try? repository?.document(id) else { return }
        storageError = nil
        Task {
            do { _ = try await storage.localOriginal(for: document); refreshStorageState(id); refreshTextSearch(resetLimit: false) }
            catch { storageError = error.localizedDescription }
        }
    }
    func showHouseholdSharing() async {
        do { if let binding = try repository?.cloudBinding()?.0 { try await CloudSetup.share(binding) } }
        catch { cloudStatus = error.localizedDescription; cloudHasError = true }
    }
    func cloudConflictTitle(_ recordKey: String) -> String {
        guard recordKey.hasPrefix("document:"), let id = UUID(uuidString: String(recordKey.dropFirst(9))) else { return "Collection" }
        return (try? repository?.document(id)?.title) ?? "Document"
    }
    func resolveConflict(_ id: UUID, choice: SyncConflictChoice) {
        guard allowCloudEdit() else { return }
        do { try repository?.resolveSyncConflict(id, choosing: choice); refreshCloudState(); syncNow() }
        catch { errorMessage = error.localizedDescription }
    }
    private func allowCloudEdit() -> Bool {
        guard isReady, !isLoading, !switchingArchive else { return false }
        guard !cloudReadOnly, !cloudAccessSuspended else { errorMessage = "This household is read-only or access is paused."; return false }
        return true
    }
    var inboxCount: Int { statistics.inbox }
    var trashCount: Int { statistics.trash }
    var activeProcessing: ProcessingSnapshot? { processing.values.first { $0.state.isActive } }
    var visibleDocuments: [HouseholdDocument] { documents }
    private func refreshProcessingOverview() {
        let ids = documents.map(\.id) + [selection, inboxFolder?.lastArrival?.id].compactMap { $0 }
        guard let overview = try? repository?.processingOverview(ids: ids) else { return }
        processing = overview.snapshots
        analysis = (try? repository?.analysisSnapshots(ids)) ?? [:]
        readByModel = Set(((try? repository?.modelReadPages()) ?? [:]).compactMap { UUID(uuidString: $0.key) })
        pendingProcessingCount = overview.pending
    }
    func reconcileSelection() {
        // Never collapse a multi-selection, which has no single selected document by design.
        // On the home page nothing is selected: the page itself fills the detail area.
        guard destination != .overview else { if selectedDocument == nil, selectedIDs.count <= 1 { selectedIDs = [] }; return }
        if !isSearchingText && selectedIDs.count <= 1 && selectedDocument == nil { selection = visibleDocuments.first?.id }
    }
    // A window disappearing must not cancel recovery, archive resolution or the intake loop.
    func beginOpening() {
        guard !isReady, !isLoading, !switchingArchive else { return }
        Task { await start() }
    }
    func start() async {
        guard !isReady, !isLoading, !switchingArchive else { return }
        isLoading = true
        startupError = nil
        defer { isLoading = false }
        do {
            try await storage.prepare()
            let repository = try ArchiveRepository(root: storage.root)
            if let binding = try repository.cloudBinding(), binding.0.shared {
                isSharedArchive = true
                cloudAccessSuspended = true
                cloudReadOnly = true
            }
            let settings = ReaderSettings(archive: repository.archiveID, defaults: isolatedDefaults ?? .standard)
            readerSettings = settings
            let importer = DocumentImporter(repository: repository, storage: storage)
            self.repository = repository
            self.importer = importer
            do {
                let recovered = try await importer.recover()
                if recovered > 0 { lastImportMessage = "Recovered \(recovered) interrupted import(s)." }
            } catch {
                errorMessage = "Some interrupted imports need attention. Their recovery files have been kept.\n\n\(error.localizedDescription)"
            }
            // Best effort: it rolls back on failure and simply runs again on the next launch.
            try? repository.refreshAutomaticMetadataOnce()
            if isThisMacArchive { UserDefaults.standard.set(repository.archiveID.uuidString, forKey: Self.thisMacArchiveKey) }
            await purgeDeletedFiles()
            collections = try repository.collections()
            filingRules = (try? repository.filingRules()) ?? []
            savedViews = (try? repository.savedViews()) ?? []
            entityKinds = (try? repository.entityKinds()) ?? [:]
            addedReminders = (try? repository.addedReminders()) ?? [:]
            let container = repository.container
            textSearchService = await Task.detached { TextSearchService(modelContainer: container) }.value
            do { try await textSearchService?.configure(root: storage.root, archiveID: repository.archiveID) }
            catch { textSearchError = error.localizedDescription }
            try await textSearchService?.recoverProcessingQueue()
            try await textSearchService?.recoverAnalysisQueue()
            if let reader = textSearchService {
                intelligenceProcessor = DocumentIntelligenceProcessor(repository: repository, reader: reader, provider: AssistedUnderstanding(settings: settings), onUpdate: { [weak self] id in
                    self?.analysisDidUpdate(id)
                }, onError: { [weak self] in self?.errorMessage = $0 })
            }
            refreshProcessingOverview()
            processor = DocumentProcessor(repository: repository, storage: storage, extractor: OCRService(settings: settings), onUpdate: { [weak self] snapshot in
                self?.processing[snapshot.id] = snapshot
                if [.complete, .paused, .failed].contains(snapshot.state) {
                    self?.readerSettings?.finishImages(snapshot.id)
                }
                if snapshot.state == .complete, self?.processingEnabled == true { self?.intelligenceProcessor?.start() }
                if snapshot.state == .complete || snapshot.state == .failed || snapshot.state == .paused {
                    self?.refreshProcessingOverview()
                }
                if snapshot.state == .complete || snapshot.state == .failed { self?.refreshTextSearch(resetLimit: false) }
            }, onError: { [weak self] message in self?.errorMessage = message })
            isReady = true
            refreshTextSearch()
            await waitForSearch()
            reconcileSelection()
            if isThisMacArchive { await ArchiveCopies.retire(duplicatesOf: repository, under: storage.root) }
            guard !switchingArchive else { return }
            if isRestoredCopy {
                cloudStatus = "Restored locally. Sync and automatic imports are off."
                archiveNote = cloudStatus
            } else if processingEnabled && isolatedDefaults == nil { await resolveArchive() }
            guard !switchingArchive else { return }
            isLoading = false
            if processingEnabled && !isRestoredCopy && !cloudReadOnly && !cloudAccessSuspended {
                processor?.start(); processUnprocessedRemote(); intelligenceProcessor?.start()
            }
            if processingEnabled && !isRestoredCopy { startFolders(importer) }
            backups.start(self, archiveID: repository.archiveID, defaults: isolatedDefaults ?? .standard,
                          schedule: processingEnabled && isolatedDefaults == nil)
        } catch {
            isReady = false
            startupError = error.localizedDescription
        }
    }

    func binding(for document: HouseholdDocument) -> Binding<HouseholdDocument> {
        Binding(get: { self.documents.first(where: { $0.id == document.id }) ?? (self.selectedOverride?.id == document.id ? self.selectedOverride! : document) }, set: { self.update($0) })
    }
    func update(_ document: HouseholdDocument) {
        guard allowCloudEdit() else { return }
        guard let repository else { return }
        var edited = document
        edited.modifiedAt = Date()
        do {
            try repository.update(edited, manualFiling: true)
            syncNow()
            if let index = documents.firstIndex(where: { $0.id == document.id }) { documents[index] = edited }
            if selectedOverride?.id == document.id {
                selectedOverride = (edited.trashedAt != nil) == (destination == .trash) ? edited : nil
            }
            refreshTextSearch(resetLimit: false)
            if let snapshot = try repository.processingJob(document.id)?.snapshot { processing[document.id] = snapshot }
            if processingEnabled { processor?.start(); intelligenceProcessor?.start() }
            reconcileSelection()
        } catch { errorMessage = "Your change could not be saved.\n\n\(error.localizedDescription)" }
    }
    func toggleFavorite(_ id: UUID) {
        guard var document = (try? repository?.document(id)) else { return }
        document.favorite.toggle()
        update(document)
    }
    func setPinned(_ id: UUID, _ pinned: Bool) {
        guard let repository else { return }
        do { try repository.setOriginalPinned(id, pinned); refreshStorageState(id) }
        catch { errorMessage = "Your change could not be saved.\n\n\(error.localizedDescription)" }
    }
    /// Removes this Mac's copy of an already-verified original. The document, its text, and its
    /// thumbnail stay; the bytes download again on request.
    func removeDownload(_ id: UUID) {
        guard let repository, let document = try? repository.document(id) else { return }
        storageError = nil
        Task {
            do {
                let facts = try repository.evictionFacts(id)
                try await storage.evictOriginal(document, facts: facts)
                refreshStorageState(id)
                if usage != nil { refreshUsage() }
            } catch { storageError = error.localizedDescription }
        }
    }
    func refreshStorageState(_ id: UUID) {
        guard let repository, let document = try? repository.document(id) else { return }
        Task {
            let location = await storage.originalLocation(for: document)
            let facts = try? repository.evictionFacts(id)
            let manageable = cloudEnabled && !cloudReadOnly && !cloudAccessSuspended && facts?.sharedArchive == false
            storageState = DocumentStorageState(documentID: id, location: location,
                                                pinned: facts?.pinned ?? false, manageable: manageable)
        }
    }
    /// Irreversible: removes documents in Trash from this Mac and, once synced, from iCloud and
    /// every other Mac. The views confirm before calling this.
    func deletePermanently(_ ids: [UUID]) {
        guard allowCloudEdit(), let repository, !ids.isEmpty else { return }
        do { try repository.permanentlyDelete(ids) }
        catch { errorMessage = "The documents could not be deleted.\n\n\(error.localizedDescription)"; return }
        if !selectedIDs.isDisjoint(with: ids) { selectedIDs.subtract(ids); selectedOverride = nil }
        refreshTextSearch(resetLimit: false)
        Task { await purgeDeletedFiles(); cloudCoordinator?.schedule() }
    }
    /// Every document in Trash, not just the page the list has loaded.
    func trashedDocumentIDs() -> [UUID] {
        ((try? repository?.documents()) ?? []).filter { $0.trashedAt != nil }.map(\.id)
    }
    private func purgeDeletedFiles() async {
        guard let repository, let purges = try? repository.pendingFilePurges() else { return }
        for item in purges {
            do {
                try await storage.purgeFiles(relativePath: item.relativePath, documentID: item.id)
                try repository.completeFilePurge(item.id)
            } catch { continue }   // left on the list; retried on the next launch or sync
        }
    }
    // MARK: Bulk editing

    /// Applies one change to each document, as the owner's edit: protected from suggestions and
    /// synced, exactly like editing each one. Returns how many changed; failures are reported once.
    @discardableResult
    func bulkEdit(_ ids: Set<UUID>, _ change: (inout HouseholdDocument) -> Void) -> Int {
        guard allowCloudEdit(), let repository else { return 0 }
        var changed = 0, failed = 0
        for id in ids {
            guard var document = try? repository.document(id) else { continue }
            let before = document
            change(&document)
            guard document != before else { continue }
            document.modifiedAt = Date()
            do { try repository.update(document, manualFiling: true); changed += 1 } catch { failed += 1 }
        }
        if failed > 0 { errorMessage = "\(failed) \(failed == 1 ? "document" : "documents") couldn’t be changed." }
        selectedOverride = nil
        refreshTextSearch(resetLimit: false); refreshProcessingOverview(); syncNow()
        lastImportMessage = "Changed \(changed) \(changed == 1 ? "document" : "documents")"
        return changed
    }
    func suggestAgain(_ ids: Set<UUID>) {
        guard allowCloudEdit(), let repository else { return }
        do { try repository.requestAnalyses(Array(ids)); refreshProcessingOverview(); if processingEnabled { intelligenceProcessor?.start() } }
        catch { errorMessage = error.localizedDescription }
    }

    func moveToTrash(_ id: UUID) {
        guard var document = (try? repository?.document(id)) else { return }
        document.trashedAt = Date()
        update(document)
    }
    func restore(_ id: UUID) {
        guard var document = (try? repository?.document(id)) else { return }
        document.trashedAt = nil
        update(document)
    }
    @discardableResult func createCollection(_ name: String) -> Bool {
        guard allowCloudEdit() else { return false }
        guard let repository else { return false }
        do {
            let collection = try repository.addCollection(name)
            syncNow()
            collections = try repository.collections()
            destination = .collection(collection.name)
            search = ""
            reconcileSelection()
            return true
        } catch { errorMessage = error.localizedDescription; return false }
    }
    func showDocument(_ id: UUID) {
        guard let document = (try? repository?.document(id)) else { return }
        destination = document.trashedAt == nil ? .recent : .trash
        search = ""; filter = LibraryFilter()
        selectedOverride = document
        selection = id
    }
    func openCopy(_ document: HouseholdDocument) {
        Task {
            do {
                let url = try await storage.prepareOpenCopy(document)
                NSWorkspace.shared.open(url, configuration: .init()) { _, error in
                    if let error { Task { @MainActor in self.errorMessage = error.localizedDescription } }
                }
            } catch { errorMessage = "The document could not be opened.\n\n\(error.localizedDescription)" }
        }
    }
    func enqueueImports(_ urls: [URL]) {
        guard allowCloudEdit() else { return }
        guard canReceiveFiles, let importer, !urls.isEmpty else { return }
        pendingURLs.append(contentsOf: urls.filter { $0.pathExtension.lowercased() != "xmp" })
        guard !pendingURLs.isEmpty else { return }
        guard !isImporting else { return }
        isImporting = true
        importReport = nil
        Task {
            var report = ImportReport()
            while !pendingURLs.isEmpty {
                let url = pendingURLs.removeFirst()
                importProgress = "Importing \(url.lastPathComponent) · \(pendingURLs.count) remaining"
                do {
                    let result = try await importer.importFile(url)
                    if result.isDuplicate {
                        report.duplicates += 1
                        report.issues.append(ImportIssue(filename: url.lastPathComponent,
                            message: result.document.trashedAt == nil ? "Already in your library as “\(result.document.title)”." : "Already in Trash as “\(result.document.title)”. Restore it from Trash.", documentID: result.document.id))
                    } else {
                        if let snapshot = try repository?.processingJob(result.document.id)?.snapshot { processing[result.document.id] = snapshot }
                        if processingEnabled { processor?.start(); intelligenceProcessor?.start() }
                        report.imported += 1
                        // Direct imports open for review. Folder arrivals leave the current view alone.
                        showInbox()
                        selectedOverride = result.document
                        selection = result.document.id
                    }
                } catch {
                    report.issues.append(ImportIssue(filename: url.lastPathComponent, message: error.localizedDescription))
                }
            }
            refreshProcessingOverview()
            collections = (try? repository?.collections()) ?? collections
            refreshTextSearch()
            isImporting = false
            syncNow()
            importProgress = ""
            lastImportMessage = "Imported \(report.imported) \(report.imported == 1 ? "document" : "documents")"
            if !report.issues.isEmpty { importReport = report }
        }
    }
    func useModelForSelection() {
        guard let readerSettings, readerSettings.config.enabled, allowCloudEdit(), let repository else { return }
        do {
            for id in selectedIDs {
                guard let doc = try repository.document(id), doc.trashedAt == nil else { continue }
                try repository.requestAnalysis(id)
                readerSettings.force([id])
            }
            refreshProcessingOverview()
            if processingEnabled { intelligenceProcessor?.start() }
        } catch { errorMessage = error.localizedDescription }
    }

    func rereadWithVisionModel() {
        guard let readerSettings, readerSettings.allowsImages, allowCloudEdit(), let repository else { return }
        do {
            for id in selectedIDs {
                guard let doc = try repository.document(id), doc.trashedAt == nil,
                      let job = try repository.processingJob(id), !job.snapshot.state.isActive else { continue }
                processing[id] = try repository.retryProcessing(id, restart: true)
                readerSettings.requestImages(id)
                readerSettings.force([id])
            }
            refreshTextSearch()
            if processingEnabled { processor?.start() }
        } catch { errorMessage = error.localizedDescription }
    }

    /// Rebuild the selected documents’ text and suggestions from the originals.
    func readTextAgain() {
        for id in selectedIDs { retryProcessing(id, restart: true) }
    }
    func retryProcessing(_ id: UUID, restart: Bool = false) {
        guard allowCloudEdit() else { return }
        guard let repository else { return }
        do {
            processing[id] = try repository.retryProcessing(id, restart: restart)
            refreshTextSearch()
            if processingEnabled { processor?.start(); intelligenceProcessor?.start() }
        } catch { errorMessage = error.localizedDescription }
    }
    /// This Mac is an edge processor for the one archive: it also makes suggestions for
    /// documents that arrived from iCloud without any. See `queueUnprocessedRemoteAnalyses`.
    private func processUnprocessedRemote() {
        guard processingEnabled, !cloudReadOnly, !cloudAccessSuspended,
              let queued = try? repository?.queueUnprocessedRemoteAnalyses(), queued > 0 else { return }
        refreshProcessingOverview()
        intelligenceProcessor?.start()
    }
    private func analysisDidUpdate(_ id: UUID) {
        syncNow()
        // Refresh metadata immediately so inspector edits cannot write an older pre-analysis
        // snapshot back while the asynchronous search refresh is still pending.
        if let document = try? repository?.document(id) {
            if let index = documents.firstIndex(where: { $0.id == id }) { documents[index] = document }
            if selectedOverride?.id == id { selectedOverride = document }
        }
        refreshProcessingOverview()
        refreshTextSearch(resetLimit: false)
        if isOrganizingInbox { refreshOrganizeItems() }
    }
    func retryAnalysis(_ id: UUID) {
        guard allowCloudEdit() else { return }
        do {
            try repository?.requestAnalysis(id)
            refreshProcessingOverview()
            if processingEnabled { intelligenceProcessor?.start() }
        } catch { errorMessage = error.localizedDescription }
    }
    // MARK: Export

    /// Everything outside Trash, as plain files in a folder the owner picks. See `ArchiveExporter`.
    func exportArchive() {
        guard let repository, let reader = textSearchService, exportTask == nil else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.canCreateDirectories = true
        panel.prompt = "Export Here"
        panel.message = "StowKit writes a new “StowKit Export” folder here with every document outside Trash, its text, and a manifest."
        guard panel.runModal() == .OK, let parent = panel.url else { return }
        let documents: [HouseholdDocument]
        do { documents = try repository.documents().filter { $0.trashedAt == nil } }
        catch { errorMessage = error.localizedDescription; return }
        let exporter = ArchiveExporter(storage: storage, reader: reader)
        exportProgress = (0, documents.count)
        exportTask = Task { [weak self] in
            let scoped = parent.startAccessingSecurityScopedResource()
            defer { if scoped { parent.stopAccessingSecurityScopedResource() } }
            do {
                let result = try await exporter.export(documents, into: parent) { done, total in
                    await MainActor.run { self?.exportProgress = (done, total) }
                }
                self?.exportResult = result
            } catch is CancellationError {
                self?.errorMessage = "Export stopped. The unfinished folder ends in “.partial”; it can be deleted."
            } catch {
                self?.errorMessage = "The export couldn’t finish. The unfinished folder ends in “.partial”.\n\n\(error.localizedDescription)"
            }
            self?.exportProgress = nil; self?.exportTask = nil
        }
    }
    func cancelExport() { exportTask?.cancel() }

    // MARK: Import from paperless-ngx

    /// Imports a paperless-ngx `document_exporter` folder: each original through the normal importer
    /// (duplicates are skipped by fingerprint), then its paperless details. See `applyPaperless`.
    func importPaperless() {
        guard canReceiveFiles, let importer, let repository, paperlessProgress == nil else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.prompt = "Import"
        panel.message = "Choose the folder paperless-ngx’s document exporter wrote (it contains manifest.json)."
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        let scoped = folder.startAccessingSecurityScopedResource()
        let sources: [PaperlessDocument]
        do { sources = try PaperlessExport.read(folder) }
        catch { if scoped { folder.stopAccessingSecurityScopedResource() }; errorMessage = error.localizedDescription; return }
        paperlessProgress = (0, sources.count)
        Task {
            defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
            var imported = 0, duplicates = 0, failures: [String] = []
            for (index, source) in sources.enumerated() {
                paperlessProgress = (index, sources.count)
                let name = source.title.isEmpty ? source.file : source.title
                do {
                    let result = try await importer.importFile(folder.appendingPathComponent(source.file))
                    if result.isDuplicate { duplicates += 1; continue }
                    try repository.applyPaperless(source, to: result.document.id)
                    imported += 1
                } catch { failures.append("\(name): \(error.localizedDescription)") }
            }
            paperlessProgress = nil
            var summary = "Imported \(imported) \(imported == 1 ? "document" : "documents") from paperless-ngx."
            if duplicates > 0 { summary += " \(duplicates) \(duplicates == 1 ? "was" : "were") already in StowKit and left as they were." }
            if !failures.isEmpty { summary += "\n\nNot imported:\n" + failures.prefix(20).joined(separator: "\n") + (failures.count > 20 ? "\n…and \(failures.count - 20) more." : "") }
            paperlessSummary = summary
            refreshProcessingOverview(); refreshTextSearch()
            if processingEnabled { processor?.start(); intelligenceProcessor?.start() }
            syncNow()
        }
    }

    // MARK: Organize Inbox (batch)

    func refreshOrganizeItems() { organizeItems = (try? repository?.inboxBatchItems()) ?? [] }
    /// Accepts each chosen document's suggestion with its collection; one failure doesn't stop the rest.
    func applyOrganize(_ choices: [(item: InboxBatchItem, collection: String)]) {
        guard allowCloudEdit(), let repository else { return }
        let current: [UUID: InboxBatchItem]
        do { current = Dictionary(uniqueKeysWithValues: try repository.inboxBatchItems().map { ($0.id, $0) }) }
        catch { errorMessage = "Couldn’t verify the Inbox. No changes were made."; return }
        var failed = 0
        for (item, collection) in choices {
            guard current[item.id] == item else { failed += 1; continue }
            do { try repository.acceptSuggestion(item.id, collection: collection) } catch { failed += 1 }
        }
        let done = choices.count - failed
        lastImportMessage = "Organized \(done) \(done == 1 ? "document" : "documents")"
        if failed > 0 { errorMessage = "\(failed) \(failed == 1 ? "document" : "documents") changed or couldn’t be saved. Check Inbox before trying again." }
        selectedOverride = nil
        refreshTextSearch(resetLimit: false); refreshProcessingOverview(); refreshOrganizeItems(); syncNow()
    }

    // MARK: Inbox review flow

    /// Present only while browsing Inbox, where each decision removes the document from the list.
    func inboxReview(for id: UUID) -> InboxReview? {
        // While the list reloads it still holds the previous view's documents, so wait for it.
        guard destination == .inbox, search.isEmpty, !isSearchingText, canReceiveFiles,
              let index = documents.firstIndex(where: { $0.id == id }) else { return nil }
        let before = index > 0 ? documents[index - 1].id : nil
        let after = index + 1 < documents.count ? documents[index + 1].id : nil
        return InboxReview(position: index + 1, count: totalResults, analysis: analysis[id],
            document: documents[index], protectedFields: Set((try? repository?.analysis(id)?.protectedFields) ?? []),
            accept: { [weak self] in
                guard let self, self.allowCloudEdit(), let repository = self.repository else { return }
                do {
                    try repository.acceptSuggestion(id, collection: nil)
                    self.decide(id) {
                        self.refreshTextSearch(resetLimit: false)
                        self.syncNow()
                    }
                } catch { self.errorMessage = error.localizedDescription }
            },
            file: { [weak self] name in self?.decide(id) {
                guard var document = try? self?.repository?.document(id) else { return }
                document.collections.insert(name); document.needsReview = false
                self?.update(document)
            } },
            done: { [weak self] in self?.decide(id) {
                guard var document = try? self?.repository?.document(id) else { return }
                document.needsReview = false
                self?.update(document)
            } },
            next: after.map { next in { [weak self] in self?.selection = next } },
            previous: before.map { previous in { [weak self] in self?.selection = previous } })
    }
    /// Runs a decision, then opens the document that followed this one (or preceded it, at the end).
    private func decide(_ id: UUID, _ action: () -> Void) {
        guard let index = documents.firstIndex(where: { $0.id == id }) else { return action() }
        let following = index + 1 < documents.count ? documents[index + 1].id : (index > 0 ? documents[index - 1].id : nil)
        action()
        selectedOverride = nil
        selection = following
    }
    func applyAnalysis(_ id: UUID) {
        guard allowCloudEdit() else { return }
        do { try repository?.acceptAnalysis(id); selectedOverride = try repository?.document(id); refreshTextSearch(resetLimit: false); syncNow() }
        catch { errorMessage = error.localizedDescription }
    }
    func waitForSearch() async {
        while let task = searchTask {
            let generation = searchGeneration
            await task.value
            if generation == searchGeneration { return }
        }
    }
    func loadMore() {
        guard hasMore, !isSearchingText else { return }
        pageLimit += 50
        isLoadingMore = true
        refreshTextSearch(resetLimit: false)
    }
    /// Measured on demand from Settings. Walking the archive is too expensive for every render,
    /// and a stale number would be worse than an absent one, so nothing caches it.
    func refreshUsage() {
        guard !isMeasuringUsage else { return }
        isMeasuringUsage = true
        usageError = nil
        Task {
            do { usage = try await storage.usage() }
            catch is CancellationError { }
            catch { usageError = error.localizedDescription }
            isMeasuringUsage = false
        }
    }
    func rebuildSearchIndex() {
        guard let service = textSearchService, !isRebuildingIndex else { return }
        isRebuildingIndex = true
        searchTask?.cancel()
        searchGeneration += 1
        searchTask = Task {
            do { try await service.rebuild() }
            catch {
                isRebuildingIndex = false
                isSearchingText = false
                textSearchError = error.localizedDescription
                return
            }
            isRebuildingIndex = false
            refreshTextSearch()
        }
    }
    func refreshTextSearch(resetLimit: Bool = true) {
        guard !isRebuildingIndex else { return }
        searchTask?.cancel()
        searchGeneration += 1
        let generation = searchGeneration
        if resetLimit { pageLimit = 50 }
        let query = search, sort = newestFirst, limit = pageLimit, narrowing = filter
        let scope: LibraryDestination? = searchEverywhere && destination != .trash ? nil : destination
        textSearchError = nil
        guard let service = textSearchService, isReady, !isRebuildingIndex else { isSearchingText = false; return }
        isSearchingText = true
        searchTask = Task {
            do {
                try await Task.sleep(for: .milliseconds(150))
                let page = try await service.search(query, destination: scope, filter: narrowing, newestFirst: sort, limit: limit)
                guard !Task.isCancelled, searchGeneration == generation else { return }
                show(ShownQuery(text: query, destination: scope, filter: narrowing, newestFirst: sort))
                documents = page.hits.map(\.document)
                if documents.contains(where: { $0.id == selectedOverride?.id }) { selectedOverride = nil }
                snippets = Dictionary(uniqueKeysWithValues: page.hits.map { ($0.document.id, $0.snippet) })
                totalResults = page.total
                statistics = page.statistics
                refreshProcessingOverview()
                isSearchingText = false
                isLoadingMore = false
                reconcileSelection()
                elsewhereCount = 0
                if page.total == 0, searchIsNarrowed, !searchEverywhere, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   let everywhere = try? await service.search(query, destination: nil, filter: narrowing, newestFirst: sort, limit: 1),
                   searchGeneration == generation {
                    elsewhereCount = everywhere.total
                }
                if let facets = try? await service.facets(), searchGeneration == generation { self.facets = facets }
                if let overview = try? await service.overview(), searchGeneration == generation { self.overview = overview }
                if let recent = try? await service.browse(destination: .recent, newestFirst: true, limit: 8), searchGeneration == generation {
                    recentDocuments = recent.hits.map(\.document)
                }
            } catch is CancellationError { }
            catch {
                guard searchGeneration == generation else { return }
                isSearchingText = false
                isLoadingMore = false
                if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   let page = try? await service.browse(destination: scope, newestFirst: sort, limit: limit), searchGeneration == generation {
                    show(ShownQuery(text: query, destination: scope, filter: narrowing, newestFirst: sort))
                    documents = page.hits.map(\.document)
                    snippets = [:]
                    totalResults = page.total
                    refreshProcessingOverview()
                    reconcileSelection()
                }
                guard searchGeneration == generation else { return }
                if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    documents = []; snippets = [:]; totalResults = 0
                }
                textSearchError = "Search unavailable. \(error.localizedDescription) Go to Settings → Storage & Search and choose Rebuild Search Index."
            }
        }
    }

    private func show(_ query: ShownQuery) {
        guard query != shownQuery else { return }
        shownQuery = query
        listIdentity += 1
        showingSearchResults = !query.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func acceptDrop(_ providers: [NSItemProvider]) -> Bool {
        guard canReceiveFiles else { return false }
        let supported = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !supported.isEmpty else { return false }
        Task {
            var urls: [URL] = []
            var failures: [String] = []
            for provider in supported {
                do {
                    let url: URL = try await withCheckedThrowingContinuation { continuation in
                        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, error in
                            if let error { continuation.resume(throwing: error) }
                            else if let url = item as? URL { continuation.resume(returning: url) }
                            else if let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) { continuation.resume(returning: url) }
                            else { continuation.resume(throwing: ArchiveError.unsupportedType) }
                        }
                    }
                    urls.append(url)
                } catch { failures.append(error.localizedDescription) }
            }
            enqueueImports(urls)
            if !failures.isEmpty { errorMessage = failures.joined(separator: "\n") }
        }
        return true
    }
}
