import SwiftUI

struct HomeView: View {
    @Bindable var library: LibraryStore
    @Environment(\.openSettings) private var openSettings
    let importFiles: () -> Void
    @FocusState private var searchFocused: Bool

    var body: some View {
        Group {
            if let error = library.startupError {
                ContentUnavailableView {
                    Label("Library Unavailable", systemImage: "externaldrive.badge.exclamationmark")
                } description: { Text(error) } actions: {
                    Button("Try Again") { library.beginOpening() }
                }
            } else if !library.isReady || library.isLoading {
                ProgressView("Opening your archive…")
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        if library.statistics.documents == 0 && library.search.isEmpty && library.textSearchError == nil {
                            welcome
                        } else {
                            search
                            if library.search.isEmpty && library.filter.isEmpty {
                                if library.overview.needsAttention { needsYou }
                                if !library.cloudReadOnly { intake }
                                recent
                                if !counted.isEmpty { collections }
                            } else {
                                matches
                            }
                        }
                        if let progress = library.paperlessProgress {
                            ProgressView("Importing from paperless-ngx · \(progress.done) of \(progress.total)",
                                         value: Double(progress.done), total: Double(max(1, progress.total)))
                        }
                        if let message = library.textSearchError {
                            Text(message).foregroundStyle(.orange)
                            Button("Browse Documents") { library.navigate(to: .recent) }
                        }
                    }.frame(maxWidth: 800, alignment: .leading).padding(32).frame(maxWidth: .infinity)
                }
                .safeAreaInset(edge: .bottom) {
                    if library.statistics.documents > 0 { totals }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("Overview")
        .onReceive(NotificationCenter.default.publisher(for: .stowKitSearch)) { _ in startSearch() }
        .onReceive(NotificationCenter.default.publisher(for: .stowKitGlobalSearch)) { _ in startSearch() }
    }

    private func startSearch() {
        if library.statistics.documents == 0 { library.navigate(to: .recent) }
        else { searchFocused = true }
    }

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack(spacing: 16) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 74, height: 74).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 5) {
                    Text("Welcome to StowKit").font(.largeTitle.weight(.semibold))
                    Text("Save a scan and find it later by the words inside.").font(.title3).foregroundStyle(.secondary)
                }
            }
            if library.cloudReadOnly {
                Text("You have read-only access to this household. Documents will appear here when they sync.")
            } else {
                intake
                HStack(spacing: 12) {
                    Image(systemName: "doc.badge.plus").font(.title2).foregroundStyle(.secondary).frame(width: 34)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Add files from this Mac").font(.headline)
                        Text("Drop PDFs or images anywhere in the window.").foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Import Files…", action: importFiles).disabled(!library.canReceiveFiles)
                }
                .padding(.horizontal, 18)
                Divider()
                Label("StowKit files clear matches automatically. Check Inbox for anything that needs a decision.", systemImage: "sparkles")
                    .foregroundStyle(.secondary)
                if CloudSetup.containerID != nil && !library.cloudEnabled {
                    HStack {
                        Label("Your archive is on this Mac. Sync is optional.", systemImage: "internaldrive")
                        Spacer()
                        Button("Set Up iCloud Sync…") { library.cloudProposal = true }.disabled(library.cloudBusy)
                    }
                }
                Button("Import a paperless-ngx export…", action: library.importPaperless)
                    .buttonStyle(.link).disabled(!library.canReceiveFiles || library.paperlessProgress != nil)
            }
        }.padding(.top, 24).textSelection(.disabled)
    }

    @ViewBuilder private var intake: some View {
        let folder = library.inboxFolder
        let configured = folder?.url != nil
        let problem = folder?.needsReconnect == true || folder?.needsProcessedReconnect == true || folder?.issues.isEmpty == false
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: problem ? "exclamationmark.triangle" : configured ? "folder" : "folder.badge.plus")
                    .font(.title2).symbolRenderingMode(.hierarchical).foregroundStyle(problem ? Color.orange : .accentColor)
                    .frame(width: 34)
                VStack(alignment: .leading, spacing: 5) {
                    Text(folder?.url?.lastPathComponent ?? (problem ? "Reconnect your scan folder" : "Add scans from any device"))
                        .lineLimit(1).truncationMode(.middle).font(.headline)
                    if let folder, configured {
                        Text(folder.paused ? "Automatic imports paused" : folder.scanning ? "Checking for scans…" : folder.status)
                            .foregroundStyle(.secondary)
                    } else {
                        Text(problem ? "Choose the folder again to link it to this archive." : "Choose a folder in iCloud Drive. This Mac will import new files automatically.")
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 8)
                if configured {
                    Button("Open Folder", action: library.openInboxFolder)
                    Button { library.showProcessingSetup = true } label: { Image(systemName: "ellipsis.circle") }
                        .buttonStyle(.plain).accessibilityLabel("Manage automatic imports").help("Manage automatic imports")
                } else {
                    Button("Set Up Folder…") { library.showProcessingSetup = true }
                        .buttonStyle(.borderedProminent).controlSize(.large)
                }
            }
            if let folder, configured {
                if let arrival = folder.lastArrival {
                    HStack {
                        Image(systemName: "checkmark.circle").foregroundStyle(.green)
                        Text(arrival.duplicate ? "Already archived" : "Last imported").foregroundStyle(.secondary)
                        Button(arrival.name) { library.showDocument(arrival.id) }.buttonStyle(.link).lineLimit(1)
                        Spacer()
                        if let detail = arrivalStatus(arrival.id) {
                            Text(detail).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Text(arrival.date, style: .time).foregroundStyle(.secondary)
                    }.font(.callout)
                } else if library.statistics.documents == 0 {
                    Text("Try saving a PDF here from Files on your iPhone. The original moves to your processed folder after import.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if folder.needsProcessedReconnect {
                    Button("Reconnect processed folder…") {
                        library.settingsNavigation.open(.processed)
                        openSettings()
                    }.buttonStyle(.link)
                } else if !folder.issues.isEmpty {
                    Button("Review files left in the folder…") { library.showProcessingSetup = true }.buttonStyle(.link)
                }
            }
            if library.pendingProcessingCount > 0 || library.isImporting {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(library.isImporting ? library.importProgress : "Reading text · \(library.pendingProcessingCount) remaining")
                }.font(.callout)
            }
        }
        .padding(18).background(Color.accentColor.opacity(0.07), in: RoundedRectangle(cornerRadius: 14))
    }

    private func arrivalStatus(_ id: UUID) -> String? {
        guard let document = library.recentDocuments.first(where: { $0.id == id }) else { return nil }
        if let job = library.processing[id], job.state != .complete { return job.progressLabel }
        switch library.analysis[id]?.state {
        case "queued", "analyzing": return "Organizing…"
        case "failed": return "Check suggestions"
        case "complete":
            if document.needsReview { return "Needs review" }
            return document.collections.sorted().first.map { "Filed in " + $0 } ?? "Reviewed"
        default: return nil
        }
    }

    private var search: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Your documents").font(.largeTitle.weight(.semibold))
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search by title, sender or document text", text: $library.search)
                    .textFieldStyle(.plain).font(.title3).focused($searchFocused)
                    .accessibilityLabel("Search the whole archive")
                    .onSubmit { library.openSearchResults() }
                if !library.search.isEmpty {
                    Button { library.search = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Clear Search")
                } else { Text("⌘F").foregroundStyle(.tertiary) }
            }.padding(12).background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 9))
        }
    }

    @ViewBuilder private var matches: some View {
        if library.isSearchingText {
            ProgressView("Searching…")
        } else if library.visibleDocuments.isEmpty {
            ContentUnavailableView("No matches", systemImage: "magnifyingglass", description: Text("Try another word, sender or date."))
        } else {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("\(library.totalResults) \(library.totalResults == 1 ? "result" : "results")").font(.headline)
                    Spacer()
                    Button("View All Results") { library.openSearchResults() }.buttonStyle(.link)
                }
                ForEach(library.visibleDocuments.prefix(8)) { document in
                    Button { library.openSearchResults(selecting: document.id) } label: {
                        DocumentRow(document: document, thumbnails: library.thumbnails, processing: library.processing[document.id],
                                    snippet: library.snippets[document.id] ?? "", searching: true, analysis: library.analysis[document.id],
                                    downloaded: library.cloudEnabled ? library.isDownloaded(document) : nil)
                            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    Divider()
                }
            }
        }
    }

    private var needsYou: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Needs attention").font(.headline)
            if library.overview.needsAttention {
                FlowRow(spacing: 8) {
                    if library.overview.statistics.inbox > 0 {
                        chip("Review Inbox", count: library.overview.statistics.inbox, symbol: "tray", tint: .orange) { library.showInbox() }
                    }
                    if library.overview.overdue > 0 {
                        chip("Overdue", count: library.overview.overdue, symbol: "exclamationmark.circle", tint: .red) { library.show(upcoming: .overdue) }
                    }
                    if library.overview.dueSoon > 0 {
                        chip("Due in 30 days", count: library.overview.dueSoon, symbol: "calendar", tint: .orange) { library.show(upcoming: .dueSoon) }
                    }
                    if library.overview.expiringSoon > 0 {
                        chip("Expiring in 90 days", count: library.overview.expiringSoon, symbol: "clock.badge.exclamationmark", tint: .orange) { library.show(upcoming: .expiringSoon) }
                    }
                    if library.overview.unfiled > 0 {
                        chip("Not in a collection", count: library.overview.unfiled, symbol: "tray.2", tint: .secondary) { library.showUnfiled() }
                    }
                }
            } else {
                Label("Nothing is waiting for you.", systemImage: "checkmark.circle")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var recent: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Recently added").font(.headline)
                Spacer()
                Button("See All") { library.navigate(to: .recent) }.buttonStyle(.link)
            }
            if library.recentDocuments.isEmpty {
                Text("Import documents, or drop them anywhere in this window.").foregroundStyle(.secondary)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 150, maximum: 220), spacing: 12)], alignment: .leading, spacing: 12) {
                    ForEach(library.recentDocuments) { document in
                        Button { library.showDocument(document.id) } label: {
                            RecentCard(document: document, thumbnails: library.thumbnails)
                        }.buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private var collections: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Collections").font(.headline)
            FlowRow(spacing: 8) {
                ForEach(counted) { item in
                    chip(item.name, count: item.count, symbol: symbol(item.name), tint: .accentColor) { library.showCollection(item.name) }
                }
            }
        }
    }

    private var counted: [NamedCount] { library.overview.collections.filter { $0.count > 0 } }
    private func symbol(_ name: String) -> String {
        library.collections.first { $0.name == name }?.symbol ?? "folder"
    }

    private var totals: some View {
        HStack(spacing: 6) {
            Text("\(library.overview.active) \(library.overview.active == 1 ? "document" : "documents")")
            Text("·")
            Text(library.overview.statistics.bytes, format: .byteCount(style: .file)) +
                Text(library.overview.statistics.trash > 0 ? " in archive, including Trash" : " in archive")
            if library.overview.statistics.trash > 0 {
                Text("·")
                Text("\(library.overview.statistics.trash) in Trash")
            }
            Spacer()
            if library.cloudEnabled || library.cloudHasError { Text(library.cloudStatus).lineLimit(1).help(library.cloudStatus) }
        }.font(.caption).foregroundStyle(.secondary)
            .padding(.horizontal, 30).padding(.vertical, 10)
            .background(.bar)
    }

    private func chip(_ title: String, count: Int, symbol: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: symbol).foregroundStyle(tint)
                Text(title)
                Text("\(count)").monospacedDigit().foregroundStyle(.secondary)
            }.padding(.horizontal, 11).padding(.vertical, 7)
                .background(.quaternary.opacity(0.4), in: Capsule())
        }.buttonStyle(.plain).accessibilityLabel("\(title), \(count)")
    }
}

private struct RecentCard: View {
    let document: HouseholdDocument
    let thumbnails: ThumbnailService
    @State private var thumbnail: NSImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Color.clear.overlay {
                if let thumbnail {
                    Image(nsImage: thumbnail).resizable().scaledToFill()
                } else {
                    Image(systemName: document.isImage ? "photo" : "doc.richtext")
                        .font(.system(size: 30, weight: .light)).foregroundStyle(.secondary)
                }
            }
            // A thumbnail scaled to fill reports its whole size; clipping alone would leave the
            // card's button claiming that much of the page. Color.clear fixes the size first.
            .frame(height: 110).frame(maxWidth: .infinity).clipped()
                .background(.quaternary.opacity(0.35))
                .clipShape(RoundedRectangle(cornerRadius: 7))
                .accessibilityHidden(true)
            Text(document.title).font(.subheadline.weight(.medium)).lineLimit(2, reservesSpace: true)
            Text(document.documentDate, format: .dateTime.month(.abbreviated).day().year())
                .font(.caption).foregroundStyle(.secondary)
        }.contentShape(Rectangle()).accessibilityElement(children: .combine)
            .task(id: document.id) {
                thumbnail = nil
                if let data = try? await thumbnails.thumbnail(for: document), !Task.isCancelled { thumbnail = NSImage(data: data) }
            }
    }
}

/// Chips wrap onto as many lines as they need. SwiftUI has no flow layout of its own.
struct FlowRow: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        let rows = arrange(subviews, width: width)
        let height = rows.last.map { $0.y + $0.height } ?? 0
        return CGSize(width: proposal.width ?? rows.map { $0.width }.max() ?? 0, height: height)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for row in arrange(subviews, width: bounds.width) {
            var x = bounds.minX
            for index in row.range {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: bounds.minY + row.y), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
        }
    }
    private struct Row { var range: Range<Int>; var y: CGFloat; var height: CGFloat; var width: CGFloat }
    private func arrange(_ subviews: Subviews, width: CGFloat) -> [Row] {
        var rows: [Row] = [], start = 0, x: CGFloat = 0, y: CGFloat = 0, height: CGFloat = 0
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            if x > 0, x + size.width > width {
                rows.append(Row(range: start..<index, y: y, height: height, width: x - spacing))
                start = index; y += height + spacing; x = 0; height = 0
            }
            x += size.width + spacing
            height = max(height, size.height)
        }
        if start < subviews.endIndex {
            rows.append(Row(range: start..<subviews.endIndex, y: y, height: height, width: max(x - spacing, 0)))
        }
        return rows
    }
}
