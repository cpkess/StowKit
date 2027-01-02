import SwiftUI
import AppKit

struct InboxFolderSettingsView: View {
    @Bindable var library: LibraryStore
    var setup = false
    @State private var checking = false
    private struct Proposal: Identifiable {
        let id = UUID()
        let folder: URL
        let existing: Int
    }
    @State private var proposed: Proposal?
    @State private var pendingProcessed: URL?
    @State private var pendingOptions = FilingOptions()
    @State private var setupProblem: String?
    @State private var problem: String?
    @State private var stop = false

    @ViewBuilder var body: some View {
        if library.isRestoredCopy {
            Section("Automatic imports are off") {
                Text("Return to the main library to set up imports. A restored copy stays separate.")
            }
        } else {
            scanFolder
            if !setup { mail }
        }
    }

    private var scanFolder: some View {
        Section("Scan folder") {
            if let inbox = library.inboxFolder, let url = inbox.url {
                HStack {
                    Label(url.lastPathComponent, systemImage: "folder").lineLimit(1)
                    Spacer()
                    Button("Open in Finder", action: library.openInboxFolder)
                }
                Text(url.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                HStack {
                    if inbox.scanning { ProgressView().controlSize(.small) }
                    Text(!library.canReceiveFiles ? "Waiting for archive access" : inbox.paused ? "Imports paused" : inbox.status)
                        .font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button(inbox.paused ? "Resume" : "Pause") { inbox.setPaused(!inbox.paused) }
                        .disabled(!library.canConfigureFolder)
                    Button(inbox.issues.isEmpty ? "Check Now" : "Retry") { library.checkInboxFolder() }
                        .disabled(inbox.scanning || inbox.paused || !library.canConfigureFolder)
                }
                if let arrival = inbox.lastArrival {
                    LabeledContent(arrival.duplicate ? "Already archived" : "Last imported", value: arrival.name)
                        .lineLimit(1).truncationMode(.middle)
                }
                if !inbox.issues.isEmpty {
                    DisclosureGroup("\(inbox.issues.count) left in the folder") {
                        ForEach(inbox.issues.keys.sorted(), id: \.self) { name in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(name).fontWeight(.medium)
                                Text(inbox.issues[name] ?? "").font(.caption).foregroundStyle(.secondary)
                            }.textSelection(.enabled)
                        }
                    }
                }
                HStack {
                    Button("Change Folder…") { chooseFolder() }.disabled(!library.canConfigureFolder || checking)
                    Button("Disconnect…") { stop = true }.disabled(!library.canConfigureFolder)
                }
                Text("Save a PDF, JPEG, PNG or HEIC directly in this folder. On iPhone, open the folder in Files and choose Scan Documents. Use one Mac per scan folder.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                if library.inboxFolder?.needsReconnect == true {
                    Label("Choose your folder again to link it to this archive.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
                Text("In iCloud Drive, choose or create a folder such as “StowKit Inbox”. Save scans there from any device. Set this up only on the Mac you want to process them.")
                HStack {
                    Button("Choose Folder…") { chooseFolder() }
                        .buttonStyle(.borderedProminent)
                        .disabled(!library.canConfigureFolder || checking)
                    if checking { ProgressView().controlSize(.small) }
                    if library.inboxFolder?.needsReconnect == true {
                        Button("Forget Previous Folder") { library.inboxFolder?.stopUsing() }
                    }
                }
                if !library.canConfigureFolder {
                    Text(library.cloudReadOnly ? "You need write access to this archive." : "Waiting for the archive to open…")
                        .foregroundStyle(.secondary)
                }
                Text("Every 30 seconds, StowKit checks for PDFs, JPEGs, PNGs and HEICs directly in the folder. You can choose where verified files go before imports start.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let problem { Text(problem).font(.callout).foregroundStyle(.orange) }
        }
        .sheet(item: $proposed) { proposal in
            confirmFolder(proposal.folder, existing: proposal.existing)
        }
        .confirmationDialog("Disconnect this folder?", isPresented: $stop, titleVisibility: .visible) {
            Button("Disconnect") { library.inboxFolder?.stopUsing() }
        } message: {
            Text("Automatic imports stop. Your archive and the files in this folder stay where they are.")
        }

    }

    @ViewBuilder private var mail: some View {
        if let inbox = library.inboxFolder, inbox.url != nil {
            Section("Apple Mail") {
                Toggle("Import attachments from the StowKit mailbox", isOn: Binding(
                    get: { inbox.mailEnabled }, set: { inbox.setMailEnabled($0) }))
                    .disabled(!library.canConfigureFolder || inbox.scanning)
                Text("Create one top-level mailbox named StowKit in an account in Mail. Keep Mail open. All existing and new messages in that mailbox are checked. PDFs and attached JPEG, PNG and HEIC images go to the scan folder, where anyone with access can read them. Messages stay in Mail.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if inbox.mailEnabled {
                    Text(inbox.mailStatus).font(.callout)
                    Button("Check Mail Now") { library.checkInboxFolder() }
                        .disabled(inbox.scanning || inbox.paused || !library.canConfigureFolder)
                }
            }
        } else {
            Section("Apple Mail") {
                Text("Choose a scan folder above to import attachments from Apple Mail.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func confirmFolder(_ folder: URL, existing: Int) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Review your folders").font(.title2.bold())
            Label(folder.lastPathComponent, systemImage: "folder").font(.headline)
            Text("StowKit will import \(existing) existing \(existing == 1 ? "file" : "files") and future scans \(target).")
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            Text("Processed folder").font(.headline)
            ProcessedFolderPicker(scan: folder, custom: pendingProcessed, unavailable: false,
                                  canChange: true, showOpen: false) { pendingProcessed = $0; setupProblem = nil }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    FilingPreferences(options: $pendingOptions)
                }.padding(4)
            }.frame(height: 255)
            Text("Anyone with access to the processed folder can read these files and details.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let setupProblem { Text(setupProblem).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                Button("Cancel") { proposed = nil }.keyboardShortcut(.cancelAction)
                Button("Start Importing") {
                    do {
                        try library.useInboxFolder(folder, processed: pendingProcessed, options: pendingOptions)
                        proposed = nil
                    } catch { setupProblem = error.localizedDescription }
                }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(!library.canConfigureFolder)
            }
        }.padding(22).frame(width: 550)
    }

    private func chooseFolder() {
        guard library.canConfigureFolder else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose Folder"
        panel.message = "Choose a dedicated folder in iCloud Drive or on this Mac. You’ll confirm before any files move."
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        problem = nil
        checking = true
        Task {
            defer { checking = false }
            do {
                let existing = try await InboxFiles.preview(folder, archive: library.storage.root)
                pendingProcessed = library.inboxFolder?.customProcessedFolder
                pendingOptions = library.inboxFolder?.filing ?? FilingOptions()
                setupProblem = library.inboxFolder?.needsProcessedReconnect == true
                    ? "The previous processed folder is unavailable. Choose another folder or confirm the default shown above." : nil
                proposed = Proposal(folder: folder, existing: existing)
            } catch { problem = "Couldn’t check this folder. \(error.localizedDescription)" }
        }
    }

    private var target: String {
        if library.isSharedArchive { return "into the shared household, where other members can see them" }
        return library.cloudEnabled ? "into your iCloud archive, including text and details" : "into your archive on this Mac"
    }
}

struct ProcessedFilesSettings: View {
    @Bindable var library: LibraryStore

    var body: some View {
        if library.isRestoredCopy {
            Section("Processed files are paused") {
                Text("Return to the main library to manage processed files. A restored copy won’t move or rename them.")
            }
        } else if let inbox = library.inboxFolder, let scan = inbox.url {
            Section("Processed folder") {
                ProcessedFolderPicker(scan: scan, custom: inbox.customProcessedFolder,
                                      unavailable: inbox.needsProcessedReconnect,
                                      canChange: library.canConfigureFolder && !inbox.scanning,
                                      showOpen: true) { try inbox.setProcessedFolder($0) }
                Text("Verified files and duplicates move here. Changing this folder leaves previous files in place.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Names and document details") {
                FilingPreferences(options: Binding(get: { inbox.filing }, set: { inbox.configure($0) }))
                    .disabled(inbox.scanning || !library.canConfigureFolder)
                Text("Use Reprocess Library to apply new settings to older files. Anyone with folder access can read the saved details.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let refiling = inbox.refiling {
                ReprocessLibraryView(inbox: inbox, refiling: refiling, allowed: library.canReceiveFiles)
            }
        } else {
            Section("Processed folder") {
                Text("Choose a scan folder first. You can then choose where finished files go and how they’re named.")
                Button("Set Up Scan Folder…") { library.settingsNavigation.open(.imports) }
            }
        }
    }
}

private struct ProcessedFolderPicker: View {
    let scan: URL
    let custom: URL?
    let unavailable: Bool
    let canChange: Bool
    let showOpen: Bool
    let change: (URL?) throws -> Void
    @State private var problem: String?

    var body: some View {
        let destination = custom ?? InboxFiles.defaultProcessedFolder(in: scan)
        VStack(alignment: .leading, spacing: 8) {
            if unavailable {
                Label("Reconnect the processed folder. Archived files will wait in the scan folder.",
                      systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            } else {
                Label(custom == nil ? "Processed inside the scan folder" : destination.lastPathComponent,
                      systemImage: "folder.fill").lineLimit(1).truncationMode(.middle)
                Text(destination.path).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(2).truncationMode(.middle).textSelection(.enabled).help(destination.path)
            }
            HStack {
                Button("Choose Folder…") { choose() }.disabled(!canChange)
                    .accessibilityLabel("Choose processed folder")
                if custom != nil || unavailable {
                    Button("Use Default") { apply(nil) }.disabled(!canChange)
                }
                if showOpen && !unavailable {
                    Spacer()
                    Button("Open in Finder") {
                        let scope = custom ?? scan
                        let access = scope.startAccessingSecurityScopedResource()
                        defer { if access { scope.stopAccessingSecurityScopedResource() } }
                        if let values = try? destination.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                           values.isDirectory == true, values.isSymbolicLink != true, NSWorkspace.shared.open(destination) {
                            problem = nil
                        } else {
                            problem = custom == nil ? "Processed appears after the first successful import." :
                                "Can’t open this folder. Choose it again or use the default."
                        }
                    }.accessibilityLabel("Open processed folder in Finder")
                }
            }
            if let problem { Text(problem).font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
        }
    }

    private func apply(_ folder: URL?) {
        do { try change(folder); problem = nil }
        catch { problem = error.localizedDescription }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Use Folder"
        panel.message = "Choose where verified scans and duplicates will go. Use a different folder from the scan folder."
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        apply(folder)
    }
}

private struct FilingPreferences: View {
    @Binding var options: FilingOptions
    var body: some View {
        Picker("Group files by", selection: $options.grouping) {
            ForEach(FilingOptions.Layout.allCases, id: \.self) { Text($0 == .senderYear ? "Sender → Year" : $0.rawValue).tag($0) }
        }
        Picker("File name", selection: $options.filenameStyle) {
            ForEach(FilingOptions.Naming.allCases, id: \.self) { Text($0 == .full ? "Date – Sender – Title" : $0.rawValue).tag($0) }
        }
        LabeledContent("Example", value: options.examplePath)
            .font(.callout).foregroundStyle(.secondary)
        if options.filenameStyle != .keep || options.grouping == .senderYear {
            Text("Names are visible to anyone with folder access. Reprocess Library previews existing files. Later edits can rename files when automatic updates are on.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        Picker("Save document details", selection: $options.storage) {
            ForEach(FilingOptions.Storage.allCases, id: \.self) { mode in Text(mode.settingsLabel).tag(mode) }
        }
        if options.storage == .database {
            Text("New details stay in StowKit. Existing .xmp files move with their documents.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        } else {
            Text(options.storage == .automatic
                 ? "Adds details to supported PDFs, JPEGs and PNGs. Other files get a separate .xmp file."
                 : "Keeps documents unchanged. Details go in a matching .xmp file next to each document.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Toggle("Include summaries and names found in the text", isOn: $options.includeSummary)
            Toggle("Include details for protected PDFs", isOn: $options.includeProtected)
            Text(options.includeProtected
                 ? "Protected PDF details will be readable in a separate file without a password. Anyone with folder access can read them."
                 : "Signed, encrypted and form PDFs stay unchanged. Their .xmp files only identify the matching document.")
                .font(.caption).foregroundStyle(options.includeProtected ? Color.orange : .secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct RecoveryControls: View {
    @Bindable var library: LibraryStore
    @State private var report: MetadataRecovery.Report?
    @State private var root: URL?
    @State private var busy = false
    @State private var message: String?
    @State private var showReport = false
    @State private var confirmRefresh = false

    var body: some View {
        HStack {
            Button("Recover Details from Files…") {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                panel.prompt = "Check Folder"
                panel.message = "Look for saved document details inside files and in matching .xmp files. Checking makes no changes."
                if panel.runModal() == .OK, let picked = panel.url {
                    root = picked
                    message = nil
                    inspect(picked)
                }
            }.disabled(busy || !library.canReceiveFiles || library.inboxFolder?.refiling?.blocked == true)
            if busy { ProgressView().controlSize(.small) }
        }
        Text("Check a folder for missing documents or reconnect a document to its .xmp details file. You can review the results first.")
            .font(.caption).foregroundStyle(.secondary)
            .sheet(isPresented: $showReport) {
                if let report, let root {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Recover details from files").font(.title2.bold())
                        Text(root.path).font(.caption).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
                        Text("\(report.ready.count) verified · \(report.orphans.count) without a document · \(report.problems.count) skipped")
                        Text("Restore adds missing documents and keeps existing library details. Files stay in this folder.")
                            .fixedSize(horizontal: false, vertical: true)
                        List {
                            ForEach(report.orphans, id: \.self) { sidecar in
                                HStack {
                                    Text(sidecar.lastPathComponent).lineLimit(1).help(sidecar.path)
                                    Spacer()
                                    Button("Reconnect…") { reconnect(sidecar, root) }
                                }
                            }
                            ForEach(Array(report.problems.enumerated()), id: \.offset) { _, issue in
                                Text(issue).foregroundStyle(.orange)
                            }
                            ForEach(report.ready, id: \.self) { url in
                                Label(url.lastPathComponent, systemImage: "checkmark.circle").help(url.path)
                            }
                        }.disabled(busy)
                        if let message { Text(message).font(.callout) }
                        HStack {
                            if busy { ProgressView().controlSize(.small) }
                            Button("Done") { showReport = false }.keyboardShortcut(.cancelAction)
                            Spacer()
                            if let options = library.inboxFolder?.filing, options.storage != .database {
                                Button("Update File Details…") { confirmRefresh = true }.disabled(report.ready.isEmpty)
                                    .confirmationDialog("Update document details in this folder?", isPresented: $confirmRefresh) {
                                        Button("Update Verified Files") {
                                            run(root) { await library.refreshPortableMetadata(report.ready, options: options) }
                                        }
                                    } message: {
                                        Text("This writes current library details into matching files or their .xmp files using your Processed Files settings. Anyone with folder access can read them.")
                                    }
                            }
                            Button("Restore Missing") { run(root) { await library.recoverDocuments(report.ready) } }
                                .disabled(report.ready.isEmpty || library.isImporting)
                        }.disabled(busy)
                    }.padding(20).frame(width: 530, height: 440).interactiveDismissDisabled(busy)
                }
            }
        if let message { Text(message).font(.callout).textSelection(.enabled) }
    }

    private func inspect(_ folder: URL) {
        run(folder) {
            report = try await MetadataRecovery.scan(folder, archive: library.storage.root)
            showReport = true
            return ""
        }
    }
    private func reconnect(_ sidecar: URL, _ folder: URL) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = DocumentStorageManager.supportedTypes
        panel.directoryURL = sidecar.deletingLastPathComponent()
        panel.message = "Choose the original in this folder. Only an exact match can be reconnected."
        panel.prompt = "Reconnect"
        guard panel.runModal() == .OK, let file = panel.url else { return }
        run(folder) {
            guard file.resolvingSymlinksInPath().path.hasPrefix(folder.resolvingSymlinksInPath().path + "/")
            else { return "Choose a document inside the checked folder." }
            try InboxFiles.requireExternal(file, archive: library.storage.root)
            try InboxFiles.requireExternal(sidecar, archive: library.storage.root)
            try await MetadataRecovery.reconnect(sidecar, to: file)
            report = try await MetadataRecovery.scan(folder, archive: library.storage.root)
            return "Reconnected \(file.lastPathComponent)."
        }
    }
    private func run(_ folder: URL, action: @escaping @MainActor () async throws -> String) {
        guard !busy else { return }
        busy = true
        Task { @MainActor in
            let scope = folder.startAccessingSecurityScopedResource()
            defer { if scope { folder.stopAccessingSecurityScopedResource() }; busy = false }
            do { let result = try await action(); message = result.isEmpty ? nil : result }
            catch { message = error.localizedDescription }
        }
    }
}

extension FilingOptions.Storage {
    // Keep the original raw values for previously saved folder preferences.
    var settingsLabel: String {
        switch self {
        case .automatic: "In files when possible"
        case .sidecar: "In separate .xmp files"
        case .database: "Only in StowKit"
        }
    }
}

extension FilingOptions {
    /// Use the real naming rules, without revealing a document from this library.
    var examplePath: String {
        let date = Calendar.current.date(from: DateComponents(year: 2026, month: 5, day: 4)) ?? .now
        let sample = HouseholdDocument(id: UUID(), archiveID: UUID(), title: "Oil change",
            originalFilename: "Scan.pdf", correspondent: "Main Street Garage",
            documentDate: date, importedAt: date, modifiedAt: date, collections: ["Vehicles"],
            contentType: "com.adobe.pdf", contentHash: "", fileSize: 0, relativePath: "Scan.pdf")
        let name = filename(for: sample, source: URL(fileURLWithPath: "/Scan.pdf"), protected: false)
        return (directories(for: sample, protected: false) + [name]).joined(separator: " / ")
    }
}
