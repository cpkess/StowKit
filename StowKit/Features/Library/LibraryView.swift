import SwiftUI
import UniformTypeIdentifiers

struct LibraryView: View {
    @Bindable var library: LibraryStore
    @FocusState private var searchFocused: Bool
    @State private var showImporter = false
    @State private var dropTargeted = false
    @State private var showCollectionSheet = false
    @State private var collectionName = ""
    @State private var pendingDeletion: [UUID] = []

    var body: some View {
        if library.cloudAccessSuspended {
            ContentUnavailableView {
                Label("Household Access Paused", systemImage: "icloud.slash")
            } description: { Text(library.cloudStatus) } actions: {
                Button("Verify iCloud Access") { Task { await library.connectCloud() } }
                Button("Open Local Archive") {
                    UserDefaults.standard.removeObject(forKey: "StowKitArchiveRoot")
                    NotificationCenter.default.post(name: .stowKitSwitchArchive, object: DocumentStorageManager.defaultRoot)
                }
            }
        } else { archiveBody }
    }
    private var sidebar: some View {
        List(selection: Binding(get: { library.destination }, set: { library.navigate(to: $0) })) {
            Section {
                Label("Overview", systemImage: "square.grid.2x2").tag(LibraryDestination.overview)
                Label("Inbox", systemImage: "tray")
                    .badge(library.inboxCount)
                    .tag(LibraryDestination.inbox)
                Label("Recent", systemImage: "clock").tag(LibraryDestination.recent)
                Label("Favorites", systemImage: "star").tag(LibraryDestination.favorites)
                Button { library.showUpcoming() } label: { Label("Upcoming", systemImage: "calendar.badge.clock") }
                    .buttonStyle(.plain).help("Overdue, or due or expiring within 90 days")
            }
            if library.statistics.documents > 0 || library.collections.count > LibraryCollection.defaults.count {
                Section("Collections") {
                    ForEach(library.collections) { collection in
                        Label(collection.name, systemImage: collection.symbol)
                            .tag(LibraryDestination.collection(collection.name))
                    }
                }
            }
            SidebarExtras(library: library)
            Section {
                Label("Trash", systemImage: "trash").badge(library.trashCount).tag(LibraryDestination.trash)
            }
        }
        .listStyle(.sidebar)
        .navigationTitle("StowKit")
        .navigationSplitViewColumnWidth(min: 180, ideal: 205, max: 260)
        .safeAreaInset(edge: .bottom) {
            // The sidebar scrolls under this strip, so it needs its own background: without one,
            // tag rows show through the archive status.
            VStack(spacing: 0) {
                Divider()
                Button { library.showProcessingSetup = true } label: {
                    Label(library.inboxFolderURL == nil ? "Set Up Imports…" : "Scan Folder…",
                          systemImage: library.inboxFolder?.issues.isEmpty == false ? "exclamationmark.triangle" : "folder.badge.plus")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).padding(.horizontal, 14).padding(.top, 12)
                HStack {
                    SyncStatusButton(library: library)
                    Spacer()
                    Button { showCollectionSheet = true } label: { Image(systemName: "plus") }
                        .buttonStyle(.borderless).help("New Collection")
                        .accessibilityLabel("New Collection").disabled(!library.canReceiveFiles)
                }.font(.caption).foregroundStyle(.secondary).padding(.horizontal, 14).padding(.vertical, 10)
            }.background(.bar)
        }
    }
    private var results: some View {
        VStack(spacing: 0) {
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(library.searchIsNarrowed && !library.searchEverywhere
                          ? "Search \(library.destination?.title ?? "documents")" : "Search every document", text: $library.search)
                    .textFieldStyle(.plain).focused($searchFocused)
                    .accessibilityLabel("Search documents")
                if !library.search.isEmpty {
                    Button { library.search = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Clear Search")
                }
            }.padding(9).background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 6)).padding(.horizontal, 12).padding(.top, 12)
            if library.isReady && !library.search.isEmpty && library.searchIsNarrowed {
                Picker("Search In", selection: $library.searchEverywhere) {
                    Text("In \(library.destination?.title ?? "This View")").tag(false)
                    Text("Everywhere").tag(true)
                }.pickerStyle(.segmented).labelsHidden().padding(.horizontal, 12).padding(.top, 8)
            }
            Spacer().frame(height: 12)
            if library.isReady { FilterBar(library: library) }
            Divider()
            if let failure = library.startupError {
                ContentUnavailableView {
                    Label("Library Unavailable", systemImage: "externaldrive.badge.exclamationmark")
                } description: { Text(failure) } actions: {
                    Button("Try Again") { Task { await library.start() } }
                }.frame(maxHeight: .infinity)
            } else if !library.isReady {
                ProgressView("Opening Library…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if library.visibleDocuments.isEmpty && library.isSearchingText {
                ProgressView("Searching Document Text…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if library.visibleDocuments.isEmpty {
                ContentUnavailableView {
                    Label(library.search.isEmpty ? (library.destination == .inbox ? "Inbox is clear" : "No Documents") : "No Results", systemImage: library.search.isEmpty ? "tray" : "magnifyingglass")
                } description: {
                    Text(library.search.isEmpty
                         ? (library.destination == .trash ? "Documents in Trash stay here until you restore them or delete them permanently." : library.destination == .inbox ? "StowKit files clear matches automatically. Documents that need your help appear here." : "Drop PDFs or images here, or import documents to get started.")
                         : (library.elsewhereCount > 0
                            ? "Nothing in \(library.destination?.title ?? "this view"). \(library.elsewhereCount) elsewhere in the archive."
                            : "Try a title, sender, tag, or words inside a document."))
                } actions: {
                    if library.search.isEmpty && library.destination != .trash && library.canReceiveFiles {
                        Button("Import Documents") { showImporter = true }
                    }
                    if !library.search.isEmpty && library.elsewhereCount > 0 {
                        Button("Search Everywhere (\(library.elsewhereCount))") { library.searchEverything() }
                    }
                }.frame(maxHeight: .infinity)
            } else {
                List(selection: $library.selectedIDs) {
                    ForEach(library.visibleDocuments) { document in
                        DocumentRow(document: document, thumbnails: library.thumbnails, processing: library.processing[document.id], snippet: library.snippets[document.id] ?? "", searching: library.showingSearchResults, analysis: library.analysis[document.id], downloaded: library.cloudEnabled ? library.isDownloaded(document) : nil).tag(document.id)
                            .contextMenu {
                                Button(document.favorite ? "Remove from Favorites" : "Add to Favorites", systemImage: "star") {
                                    library.toggleFavorite(document.id)
                                }
                                Button("Open a Copy", systemImage: "arrow.up.forward.app") { library.openCopy(document) }
                                if library.cloudEnabled && document.trashedAt == nil {
                                    if library.isDownloaded(document) {
                                        Button("Remove Download", systemImage: "icloud") { library.removeDownload(document.id) }
                                    } else {
                                        Button("Download Now", systemImage: "icloud.and.arrow.down") { library.download(document.id) }
                                    }
                                }
                                Divider()
                                if document.trashedAt != nil {
                                    Button("Restore", systemImage: "arrow.uturn.backward") { library.restore(document.id) }
                                    Button("Delete Permanently…", systemImage: "xmark.bin", role: .destructive) { pendingDeletion = [document.id] }
                                } else {
                                    Button("Move to Trash", systemImage: "trash", role: .destructive) { library.moveToTrash(document.id) }
                                }
                            }
                    }
                }.onDeleteCommand {
                    if library.destination != .trash, !library.selectedIDs.isEmpty {
                        let ids = library.selectedIDs
                        library.bulkEdit(ids) { $0.trashedAt = Date() }
                    }
                }.listStyle(.inset).alternatingRowBackgrounds(.disabled)
                // A new query gets a new table: row heights differ between browsing and searching,
                // and growing the table in place trips AppKit's reentrancy warning.
                .id(library.listIdentity)
            }
            if library.canReceiveFiles && library.destination == .inbox && !library.visibleDocuments.isEmpty && library.search.isEmpty {
                Button { library.showOrganizeInbox = true } label: { Label("Organize Inbox…", systemImage: "wand.and.stars") }
                    .padding(8).help("Review suggestions and file selected documents together (⇧⌘I)")
            }
            if library.destination == .trash && !library.visibleDocuments.isEmpty && library.search.isEmpty {
                Button("Empty Trash…", role: .destructive) { pendingDeletion = library.trashedDocumentIDs() }
                    .padding(8)
            }
            if library.hasMore {
                Button(library.isLoadingMore ? "Loading…" : "Load More") { library.loadMore() }
                    .disabled(library.isSearchingText).padding(8)
            }
            if let progress = library.paperlessProgress {
                HStack(spacing: 8) {
                    ProgressView(value: Double(progress.done), total: Double(max(progress.total, 1))).frame(width: 60)
                    Text("Importing from paperless-ngx: \(progress.done) of \(progress.total)").lineLimit(1)
                    Spacer()
                }.font(.caption).foregroundStyle(.secondary).padding(10)
            }
            if let progress = library.exportProgress {
                HStack(spacing: 8) {
                    ProgressView(value: Double(progress.done), total: Double(max(progress.total, 1))).frame(width: 60)
                    Text("Exporting \(progress.done) of \(progress.total)").lineLimit(1)
                    Spacer()
                    Button("Stop") { library.cancelExport() }.buttonStyle(.borderless)
                }.font(.caption).foregroundStyle(.secondary).padding(10)
            }
            if library.pendingProcessingCount > 0 {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(library.activeProcessing?.progressLabel ?? "Waiting to read text").lineLimit(1)
                    Spacer()
                    Text("\(library.pendingProcessingCount) remaining")
                }.font(.caption).foregroundStyle(.secondary).padding(10)
            }
            if let message = library.textSearchError {
                Text(message).font(.caption).foregroundStyle(.secondary).padding(10)
            }
            if library.isImporting {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(library.importProgress).lineLimit(1).font(.caption)
                }.padding(10)
            }
            Divider()
            HStack {
                Text("\(library.visibleDocuments.count) of \(library.totalResults) documents")
                Spacer()
                if library.destination == .inbox { Text("Needs review") }
                else { Text(library.archiveTitle) }
            }.font(.caption).foregroundStyle(.secondary).padding(.horizontal, 15).padding(.vertical, 10)
        }
        .navigationTitle(library.destination?.title ?? "Recent")
        .navigationSplitViewColumnWidth(min: 280, ideal: 340, max: 450)
    }
    @ViewBuilder private var details: some View {
        if library.selectedIDs.count > 1 {
            BulkEditView(library: library, ids: library.selectedIDs)
        } else if let document = library.selectedDocument {
            DocumentDetailView(document: library.binding(for: document), collections: library.collections, fieldStore: library,
                storage: library.storage, thumbnails: library.thumbnails,
                openCopy: { library.openCopy(document) },
                trashOrRestore: { document.trashedAt == nil ? library.moveToTrash(document.id) : library.restore(document.id) },
                processing: library.processing[document.id], readByModel: library.readByModel.contains(document.id),
                textService: library.textSearchService,
                retryProcessing: { library.retryProcessing(document.id, restart: $0) },
                analysis: library.analysis[document.id], retryAnalysis: { library.retryAnalysis(document.id) }, applyAnalysis: { library.applyAnalysis(document.id) },
                storageState: library.storageState?.documentID == document.id ? library.storageState : nil,
                storageError: library.storageError,
                setPinned: { library.setPinned(document.id, $0) },
                removeDownload: { library.removeDownload(document.id) },
                deletePermanently: { pendingDeletion = [document.id] },
                review: library.inboxReview(for: document.id),
                related: { await library.related(to: $0) }, openDocument: { library.showDocument($0) },
                reminders: ReminderActions(has: { library.hasReminder(document.id, $0) }, add: { library.addReminder(for: document, kind: $0) }))
                .id(document.id)
                // iCloud connects after launch; re-derive when it does so the controls appear.
                .task(id: "\(document.id)|\(library.cloudEnabled)|\(library.cloudReadOnly)|\(library.cloudAccessSuspended)") {
                    library.refreshStorageState(document.id)
                }

        } else {
            ContentUnavailableView("Select a Document", systemImage: "doc.text.magnifyingglass", description: Text("Preview a document and view its details."))
        }
    }

    private var archiveBody: some View {
        Group {
            if library.destination == .overview {
                NavigationSplitView { sidebar } detail: {
                    HomeView(library: library, importFiles: { showImporter = true })
                }
            } else {
                NavigationSplitView { sidebar } content: { results } detail: { details }
            }
        }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                if library.destination != .overview {
                    Button { library.showOverview() } label: { Label("Overview", systemImage: "square.grid.2x2") }
                        .help("Overview (⇧⌘H)")
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Button { showImporter = true } label: { Label("Import Document", systemImage: "plus") }
                    .help("Import Document (⌘N)").keyboardShortcut("n").disabled(!library.canReceiveFiles)
            }
            ToolbarItem(placement: .primaryAction) {
                if library.destination != .overview {
                    Menu {
                        Picker("Sort Documents", selection: $library.newestFirst) {
                            Text("Date Added").tag(true)
                            Text("Title").tag(false)
                        }
                    } label: { Label("Sort", systemImage: "arrow.up.arrow.down") }.help("Sort Documents")
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if library.isRestoredCopy {
                HStack {
                    Label("Restored copy on this Mac", systemImage: "externaldrive")
                    Text("Sync and intake are off.").foregroundStyle(.secondary)
                    Spacer()
                    Button("Return to Main Library") { library.backups.switchTo(nil) }.disabled(library.backups.busy)
                }.padding(10).background(.bar)
            } else if !library.backups.failure.isEmpty && !library.showBackups {
                Button("Backup needs attention…") { library.showBackups = true }.padding(6)
            }
        }
        .disabled(library.isLoading)
        .sheet(isPresented: $library.showBackups) { BackupView(library: library) }
        .sheet(isPresented: $library.showProcessingSetup) { ProcessingSetupView(library: library) }
        .confirmationDialog(deletionTitle, isPresented: Binding(get: { !pendingDeletion.isEmpty }, set: { if !$0 { pendingDeletion = [] } }),
                            titleVisibility: .visible) {
            Button(pendingDeletion.count == 1 ? "Delete Permanently" : "Delete \(pendingDeletion.count) Documents", role: .destructive) {
                library.deletePermanently(pendingDeletion); pendingDeletion = []
            }
            Button("Cancel", role: .cancel) { pendingDeletion = [] }
        } message: {
            Text(library.cloudEnabled
                 ? "This removes it from iCloud and from every Mac that uses this archive. You can’t undo this."
                 : "This removes it from this Mac. You can’t undo this.")
        }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: DocumentStorageManager.supportedTypes, allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): library.enqueueImports(urls)
            case .failure(let error):
                if (error as NSError).code != NSUserCancelledError { library.errorMessage = error.localizedDescription }
            }
        }
        .onDrop(of: [UTType.fileURL], isTargeted: $dropTargeted, perform: library.acceptDrop)
        .overlay {
            if dropTargeted && library.isReady {
                RoundedRectangle(cornerRadius: 8).strokeBorder(Color.accentColor, lineWidth: 3).padding(4).allowsHitTesting(false)
            }
        }
        .onChange(of: library.destination) { library.reconcileSelection() }
        .onChange(of: library.search) { library.reconcileSelection() }
        .onChange(of: library.visibleDocuments.map(\.id)) { library.reconcileSelection() }
        .onReceive(NotificationCenter.default.publisher(for: .stowKitSearch)) { _ in if library.destination != .overview { searchFocused = true } }
        .onReceive(NotificationCenter.default.publisher(for: .stowKitGlobalSearch)) { _ in
            if library.destination != .overview {
                library.searchEverything()
                searchFocused = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .stowKitHome)) { _ in library.showOverview() }
        .sheet(isPresented: $library.showPDFWorkspace) { PDFWorkspaceView(library: library) }
        .sheet(isPresented: $library.showSimilar) { SimilarDocumentsView(library: library) }
        .sheet(isPresented: $library.showOrganizeInbox) { OrganizeInboxView(library: library) }
        .alert("paperless-ngx Import Finished", isPresented: Binding(get: { library.paperlessSummary != nil }, set: { if !$0 { library.paperlessSummary = nil } })) {
            Button("OK") { library.paperlessSummary = nil }
        } message: { Text(library.paperlessSummary ?? "") }
        .alert("Export Finished", isPresented: Binding(get: { library.exportResult != nil }, set: { if !$0 { library.exportResult = nil } })) {
            Button("Show in Finder") { if let folder = library.exportResult?.folder { NSWorkspace.shared.activateFileViewerSelecting([folder]) }; library.exportResult = nil }
            Button("OK", role: .cancel) { library.exportResult = nil }
        } message: {
            if let result = library.exportResult {
                Text("\(result.exported) \(result.exported == 1 ? "document was" : "documents were") exported and verified against their originals." + (result.failures.isEmpty ? "" : " \(result.failures.count) couldn’t be exported; README.txt in the folder lists them."))
            }
        }
        .confirmationDialog("Keep your archive in iCloud?", isPresented: $library.cloudProposal, titleVisibility: .visible) {
            Button("Enable Archive Sync") { Task { await library.connectCloud() } }
            Button("Not Now", role: .cancel) {}
        } message: {
            Text("Sync originals, details and extracted text between your Macs. StowKit will check for an existing iCloud archive first. You can use an iCloud Drive scan folder without enabling archive sync.")
        }
        .alert("StowKit", isPresented: Binding(get: { library.errorMessage != nil }, set: { if !$0 { library.errorMessage = nil } })) {
            Button("OK") { library.errorMessage = nil }
        } message: { Text(library.errorMessage ?? "") }
        .sheet(item: $library.importReport) { report in
            VStack(alignment: .leading, spacing: 16) {
                Text("Import Results").font(.title2.weight(.semibold))
                Text("Imported \(report.imported) · Already in archive \(report.duplicates) · Failed \(report.issues.filter { $0.documentID == nil }.count)")
                    .font(.subheadline).foregroundStyle(.secondary)
                List(report.issues) { issue in
                    VStack(alignment: .leading, spacing: 5) {
                        Text(issue.filename).font(.headline)
                        Text(issue.message).foregroundStyle(.secondary).textSelection(.enabled)
                        if let id = issue.documentID {
                            Button("Show Document") { library.importReport = nil; library.showDocument(id) }
                        }
                    }.padding(.vertical, 5)
                }
                HStack { Spacer(); Button("Done") { library.importReport = nil }.keyboardShortcut(.defaultAction) }
            }.padding(24).frame(width: 540, height: 380)
        }
        .sheet(isPresented: $showCollectionSheet) {
            VStack(alignment: .leading, spacing: 18) {
                Text("New Collection").font(.headline)
                TextField("Collection name", text: $collectionName).onSubmit { createCollection() }
                Text("Collections organize documents without moving files.").font(.caption).foregroundStyle(.secondary)
                HStack {
                    Spacer()
                    Button("Cancel", role: .cancel) { showCollectionSheet = false }
                    Button("Create", action: createCollection).keyboardShortcut(.defaultAction).disabled(!canCreateCollection)
                }
            }.padding(24).frame(width: 360)
        }
    }
    private var canCreateCollection: Bool {
        let name = collectionName.trimmingCharacters(in: .whitespacesAndNewlines)
        return !name.isEmpty && !library.collections.contains { $0.name.compare(name, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }
    }
    private func createCollection() {
        guard canCreateCollection else { return }
        let name = collectionName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard library.createCollection(name) else { return }
        collectionName = ""
        showCollectionSheet = false
    }
}

private extension LibraryView {
    var deletionTitle: String {
        pendingDeletion.count == 1 ? "Delete this document permanently?" : "Delete \(pendingDeletion.count) documents permanently?"
    }
}

struct DocumentRow: View {
    let document: HouseholdDocument
    let thumbnails: ThumbnailService
    let processing: ProcessingSnapshot?
    let snippet: String
    let searching: Bool
    let analysis: AnalysisSnapshot?
    /// nil when the archive is not in iCloud, so the badge never appears for local archives.
    let downloaded: Bool?
    @State private var thumbnail: NSImage?
    private var highlightedSnippet: Text {
        var result = Text("")
        for (index, part) in snippet.components(separatedBy: "\u{E000}").enumerated() {
            if index == 0 { result = result + Text(part); continue }
            let pieces = part.components(separatedBy: "\u{E001}")
            result = result + Text(pieces[0]).bold()
            if pieces.count > 1 { result = result + Text(pieces.dropFirst().joined()) }
        }
        return result
    }
    var body: some View {
        HStack(alignment: .top, spacing: 11) {
            Group {
                if let thumbnail {
                    Image(nsImage: thumbnail).resizable().scaledToFit()
                } else {
                    Image(systemName: document.isImage ? "photo" : "doc.richtext")
                        .font(.system(size: 26, weight: .light)).foregroundStyle(.secondary)
                }
            }.frame(width: 30, height: 40).padding(.top, 3).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    // The list doesn't re-measure a row whose content changes in place, so a
                    // title or sender arriving after import must not change the row's height.
                    Text(document.title).font(.headline).lineLimit(2, reservesSpace: true)
                    if document.favorite { Image(systemName: "star.fill").font(.caption2).foregroundStyle(.yellow).accessibilityLabel("Favorite") }
                    if downloaded == false {
                        Image(systemName: "icloud.and.arrow.down").font(.caption2).foregroundStyle(.secondary)
                            .help("In iCloud — downloads when opened").accessibilityLabel("Not downloaded")
                    }
                }
                Text(document.correspondent.isEmpty ? " " : document.correspondent)
                    .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    .accessibilityHidden(document.correspondent.isEmpty)
                if searching {
                    highlightedSnippet.font(.caption).foregroundStyle(.secondary).lineLimit(3, reservesSpace: true)
                }
                HStack {
                    Text(document.documentDate, format: .dateTime.month(.abbreviated).day().year())
                    Spacer(minLength: 4)
                    if processing?.state == .failed {
                        Label("Text unavailable", systemImage: "exclamationmark.circle").foregroundStyle(.orange)
                    } else if processing?.state.isActive == true {
                        Text("Reading text")
                    } else if processing?.state == .queued {
                        Text("Waiting")
                    } else if let due = document.dueDate, due >= Calendar.current.startOfDay(for: Date()) {
                        Text("Due \(due, format: .dateTime.month(.abbreviated).day())").foregroundStyle(.orange)
                    } else if document.needsReview {
                        Image(systemName: "circle.fill").font(.system(size: 6)).foregroundStyle(.orange)
                        Text("Needs review")
                    } else if analysis?.reviewProtected == false, let confidence = analysis?.result?.confidence, confidence >= 0.65 && confidence < 0.90 {
                        Text("Filed automatically").foregroundStyle(.secondary)
                    } else { Text(document.formatLabel) }
                }.font(.caption).foregroundStyle(.secondary)
            }
        }.padding(.vertical, 9).accessibilityElement(children: .combine)
            .task(id: document.id) {
                thumbnail = nil
                if let data = try? await thumbnails.thumbnail(for: document), !Task.isCancelled { thumbnail = NSImage(data: data) }
            }
    }
}

private struct SimilarDocumentsView: View {
    let library: LibraryStore
    @Environment(\.dismiss) private var dismiss
    @State private var report: SimilarReport?
    @State private var error = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Similar documents").font(.title2.bold())
            Text("Compares samples of saved text on this Mac. Similar wording can indicate a revision or a shared form. Check dates, amounts and signatures. Both originals stay in your archive.")
                .fixedSize(horizontal: false, vertical: true)
            if let report {
                List(report.pairs) { pair in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("\(pair.overlap)% shared phrases").bold()
                            if pair.differentNumbers {
                                Label("Numbers differ", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                            }
                        }
                        row(pair.first)
                        row(pair.second)
                    }.padding(.vertical, 6)
                }.overlay {
                    if report.pairs.isEmpty {
                        ContentUnavailableView("No close matches", systemImage: "doc.on.doc")
                    }
                }
                Text("\(report.pairs.count) pairs · \(report.skipped) skipped for insufficient text")
                    .foregroundStyle(.secondary)
                if report.limited { Text("Results limited for frequent phrases or large numbers of matches.").font(.caption) }
            } else if error.isEmpty {
                ProgressView("Comparing saved text…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else { Text(error); Spacer() }
            HStack {
                Spacer()
                Button(report == nil && error.isEmpty ? "Cancel" : "Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }.padding(20).frame(width: 660, height: 520)
        .task {
            do {
                guard let service = library.textSearchService else { throw ArchiveError.missingRecord }
                report = try await service.similarDocuments()
            } catch { self.error = error.localizedDescription }
        }
    }

    private func row(_ doc: HouseholdDocument) -> some View {
        HStack {
            VStack(alignment: .leading) {
                Text(doc.title).lineLimit(1)
                Text("\(doc.originalFilename) · \(doc.documentDate.formatted(date: .abbreviated, time: .omitted)) · \(ByteCountFormatter.string(fromByteCount: doc.fileSize, countStyle: .file))")
                    .lineLimit(1).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Open Copy") { library.openCopy(doc) }.buttonStyle(.bordered)
            Button("Show") { dismiss(); library.showDocument(doc.id) }.buttonStyle(.bordered)
        }
    }
}
