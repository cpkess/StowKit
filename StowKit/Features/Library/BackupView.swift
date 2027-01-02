import SwiftUI
import Observation

enum BackupInterval: Int, CaseIterable {
    case off = 0, daily = 1, weekly = 7
    var title: String {
        switch self { case .off: "Off"; case .daily: "Daily"; case .weekly: "Weekly" }
    }
    func due(last: Date?, now: Date) -> Bool {
        guard self != .off else { return false }
        guard let last else { return true }
        return now.timeIntervalSince(last) >= Double(rawValue) * 86400
    }
}

@MainActor @Observable final class BackupController {
    static var restores: URL { DocumentStorageManager.defaultRoot.appendingPathComponent("Restored Libraries") }
    static func isRestore(_ url: URL) -> Bool {
        url.deletingLastPathComponent().standardizedFileURL.path == restores.standardizedFileURL.path &&
        UUID(uuidString: url.lastPathComponent) != nil
    }
    private weak var library: LibraryStore?
    private let service = LibraryBackup()
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var work: Task<Void, Never>?
    private var defaults = UserDefaults.standard
    private var key = ""
    private var lastAttempt: Date?
    private(set) var interval = BackupInterval.off
    private(set) var destination: URL?
    private(set) var lastSuccess: Date?
    private(set) var preview: BackupPreview?
    private(set) var recovered: URL?
    private(set) var health: LibraryHealth?
    private(set) var copies: [URL] = []
    func refreshCopies() {
        let fm = FileManager.default
        copies = ((try? fm.contentsOfDirectory(at: Self.restores, includingPropertiesForKeys: [.creationDateKey])) ?? [])
            .filter { Self.isRestore($0) && fm.fileExists(atPath: $0.appendingPathComponent("Restore.complete").path) &&
                      fm.fileExists(atPath: $0.appendingPathComponent("Library.store").path) && $0.path != library?.storage.root.path }
            .sorted { Self.created($0) > Self.created($1) }
    }
    static func created(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
    }
    private(set) var progress = ""
    private(set) var message = ""
    private(set) var failure = ""
    var busy: Bool { work != nil || !progress.isEmpty }

    func start(_ library: LibraryStore, archiveID: UUID, defaults: UserDefaults, schedule: Bool) {
        self.library = library
        self.defaults = defaults
        key = "backup.\(archiveID)."
        lastSuccess = defaults.object(forKey: key + "success") as? Date
        interval = BackupInterval(rawValue: defaults.integer(forKey: key + "interval")) ?? .off
        failure = defaults.string(forKey: key + "failure") ?? ""
        if let data = defaults.data(forKey: key + "folder") {
            var stale = false
            destination = try? URL(resolvingBookmarkData: data, options: [.withSecurityScope,.withoutUI,.withoutMounting],
                                   relativeTo: nil, bookmarkDataIsStale: &stale)
            if destination == nil || stale {
                destination = nil
                failure = "Reconnect your backup drive and choose the folder again."
            }
        }
        timer?.cancel()
        guard schedule else { return }
        timer = Task { [weak self] in
            while !Task.isCancelled {
                guard self != nil else { return }
                self?.checkSchedule()
                do { try await Task.sleep(for: .seconds(900)) } catch { return }
            }
        }
    }

    func stop() async {
        timer?.cancel()
        work?.cancel()
        await work?.value
    }
    func cancel() { work?.cancel() }

    func setInterval(_ value: BackupInterval) {
        interval = value
        defaults.set(value.rawValue, forKey: key + "interval")
        checkSchedule()
    }

    private func checkSchedule() {
        guard !busy, let library, library.isReady, !library.isLoading, !library.cloudAccessSuspended,
              destination != nil, interval.due(last: lastSuccess, now: Date()),
              lastAttempt.map({ Date().timeIntervalSince($0) >= 3600 }) ?? true else { return }
        backUp()
    }

    private func choose(_ title: String, prompt: String) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.message = title
        panel.prompt = prompt
        return panel.runModal() == .OK ? panel.url : nil
    }

    func chooseDestination() {
        guard !busy, !key.isEmpty, let url = choose("Choose a private folder, preferably on a separate encrypted drive.", prompt: "Use Folder") else { return }
        do {
            guard let library else { return }
            let excluded = [library.inboxFolderURL, library.inboxFolder?.processedFolder, DocumentStorageManager.defaultRoot].compactMap { $0 }
            guard !excluded.contains(where: { LibraryBackup.inside(url, $0) }) else { throw BackupFailure.destination }
            let data = try url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
            defaults.set(data, forKey: key + "folder")
            if destination != url {
                lastSuccess = nil
                lastAttempt = nil
                defaults.removeObject(forKey: key + "success")
            }
            destination = url
            failure = ""; message = ""
            checkSchedule()
        } catch { failure = error.localizedDescription }
    }

    private func perform(_ label: String, folder: URL, action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        message = ""; failure = ""; progress = label
        work = Task {
            let scoped = folder.startAccessingSecurityScopedResource()
            defer {
                if scoped { folder.stopAccessingSecurityScopedResource() }
                progress = ""; work = nil
            }
            do { try await action() }
            catch is CancellationError { message = "Cancelled. Your active library is unchanged." }
            catch { failure = error.localizedDescription }
        }
    }

    private func report(_ label: String) -> LibraryBackup.Progress {
        { [weak self] i, total in await self?.update("\(label) \(i + 1) of \(total)") }
    }
    private func update(_ text: String) { progress = text }

    func backUp() {
        guard !busy, let library, library.isReady, !library.cloudAccessSuspended, let destination else { return }
        lastAttempt = Date()
        let excluded = [library.inboxFolderURL, library.inboxFolder?.processedFolder, DocumentStorageManager.defaultRoot].compactMap { $0 }
        perform("Preparing snapshot…", folder: destination) { [self] in
            do {
                let result = try await service.create(storage: library.storage, in: destination, excluded: excluded,
                                                      progress: report("Copying"))
                lastSuccess = Date()
                defaults.set(lastSuccess, forKey: key + "success")
                defaults.removeObject(forKey: key + "failure")
                message = "Saved \(result.lastPathComponent)"
            } catch {
                if !(error is CancellationError) { defaults.set(error.localizedDescription, forKey: key + "failure") }
                throw error
            }
        }
    }

    func checkHealth() {
        guard let library, !busy else { return }
        health = nil
        perform("Checking library…", folder: library.storage.root) { [self] in
            let (docs, cloud) = try library.healthInputs()
            health = try await service.health(docs, cloud: cloud, storage: library.storage, progress: report("Checking"))
        }
    }

    func selectBackup() {
        guard !busy, let url = choose("Choose a completed StowKit Backup folder from a trusted source.", prompt: "Preview Backup") else { return }
        preview = nil
        perform("Reading backup…", folder: url) { [self] in
            preview = try await service.preview(url)
        }
    }

    func clearPreview() { preview = nil; failure = "" }

    func restore() {
        guard let selected = preview else { return }
        perform("Preparing a separate library…", folder: selected.folder) { [self] in
            try FileManager.default.createDirectory(at: Self.restores, withIntermediateDirectories: true)
            let result = try await service.restore(selected, under: Self.restores, progress: report("Verifying and restoring"))
            recovered = result
            refreshCopies()
            preview = nil
            message = "Restored \(selected.manifest.entries.count) documents to a separate library on this Mac."
        }
    }

    func switchTo(_ url: URL?) {
        guard !busy else { return }
        if let url {
            guard Self.isRestore(url), FileManager.default.fileExists(atPath: url.appendingPathComponent("Restore.complete").path) else { return }
            UserDefaults.standard.set(url.lastPathComponent, forKey: "StowKitRecoveryCopy")
        } else { UserDefaults.standard.removeObject(forKey: "StowKitRecoveryCopy") }
        NotificationCenter.default.post(name: .stowKitSwitchArchive, object: CloudSetup.activeRoot)
    }
}

struct BackupView: View {
    @Bindable var library: LibraryStore
    var embedded = false
    @Environment(\.dismiss) private var dismiss
    private var backup: BackupController { library.backups }
    @State private var section = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !embedded { Label("Backup & Restore", systemImage: "externaldrive.badge.timemachine").font(.title2.bold()) }
            if backup.preview == nil {
                Picker("Section", selection: $section) {
                    Text("Backups").tag(0)
                    Text("Restore").tag(1)
                    Text("Library Health").tag(2)
                }.pickerStyle(.segmented).labelsHidden().disabled(backup.busy)
            }
            if let selected = backup.preview {
                let m = selected.manifest
                Form {
                    Section("Review backup") {
                        LabeledContent("Created", value: m.created.formatted())
                        LabeledContent("Documents", value: "\(m.entries.count - m.trashed) active, \(m.trashed) in Trash")
                        LabeledContent("Filing rules", value: "\(m.rules.count)")
                        LabeledContent("Saved views", value: "\(m.views.count)")
                    }
                    Section {
                        Text("StowKit will check every original and build a separate local library. Your current archive stays in place. Sync and automatic imports stay off in the restored copy.")
                        HStack {
                            Button("Back") { backup.clearPreview() }
                            Spacer()
                            Button("Restore Separate Copy") { backup.restore() }.buttonStyle(.borderedProminent)
                        }
                    }
                }.formStyle(.grouped).disabled(backup.busy)
            } else if section == 0 {
                Form {
                    Section("Full backups") {
                        HStack {
                            Text(backup.destination?.path ?? "No folder selected").lineLimit(2).truncationMode(.middle)
                            Spacer()
                            Button("Choose Folder…") { backup.chooseDestination() }
                        }
                        Picker("Schedule", selection: Binding(get: { backup.interval }, set: { backup.setInterval($0) })) {
                            ForEach(BackupInterval.allCases, id: \.rawValue) { Text($0.title).tag($0) }
                        }.disabled(backup.destination == nil && backup.interval == .off)
                        HStack {
                            Text(backup.lastSuccess.map { "Last backup \($0.formatted())" } ?? "No completed backup yet").foregroundStyle(.secondary)
                            Spacer()
                            Button("Back Up Now") { backup.backUp() }.disabled(backup.destination == nil || !library.isReady)
                        }
                        Text("Each run saves a full, unencrypted copy including Trash. iCloud originals may download. Use an encrypted drive. StowKit checks while open and keeps every backup until you remove it.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }.formStyle(.grouped).disabled(backup.busy || !library.isReady)
            } else if section == 1 {
                Form {
                    Section("Restore from a backup") {
                        Text("Select a finished backup folder. You can review its contents before creating a separate local copy.")
                        Button("Choose Backup…") { backup.selectBackup() }
                        if let url = backup.recovered {
                            Button("Open Restored Library") { dismiss(); backup.switchTo(url) }.buttonStyle(.borderedProminent)
                        }
                        if library.isRestoredCopy {
                            Button("Return to Main Library") { dismiss(); backup.switchTo(nil) }
                        }
                    }
                    if backup.copies.contains(where: { $0 != backup.recovered }) {
                        Section("Restored libraries on this Mac") {
                            ForEach(backup.copies.filter { $0 != backup.recovered }, id: \.self) { url in
                                Button("Open copy from \(BackupController.created(url).formatted()) · \(url.lastPathComponent.prefix(6))") {
                                    dismiss(); backup.switchTo(url)
                                }
                            }
                        }
                    }
                }.formStyle(.grouped).disabled(backup.busy)
            } else {
                Form {
                    Section("Original files") {
                        Text("Check for missing or changed files on this Mac, including Trash. Files stored only in iCloud are counted separately and won’t download.")
                        Button("Check Library") { backup.checkHealth() }.disabled(backup.busy || !library.isReady)
                    }
                    if let health = backup.health {
                        Section("Last check") {
                            LabeledContent("Verified on this Mac", value: "\(health.verified)")
                            LabeledContent("Only in iCloud, not checked", value: "\(health.remote)")
                            LabeledContent("Needs attention", value: "\(health.issues.count)")
                            ForEach(Array(health.issues.enumerated()), id: \.offset) { _, issue in
                                Text(issue).foregroundStyle(.orange).textSelection(.enabled)
                            }
                        }
                    }
                }.formStyle(.grouped)
            }
            HStack {
                if backup.busy {
                    ProgressView().controlSize(.small)
                    Text(backup.progress)
                    Button("Cancel") { backup.cancel() }
                } else if !backup.failure.isEmpty {
                    Text(backup.failure).foregroundStyle(.orange).textSelection(.enabled)
                } else { Text(backup.message).foregroundStyle(.secondary) }
                Spacer()
                if !embedded { Button(backup.busy ? "Hide" : "Done") { dismiss() }.keyboardShortcut(.cancelAction) }
            }.font(.callout)
        }.padding(20).frame(width: embedded ? nil : 550, height: embedded ? nil : 540)
        .onAppear {
            backup.refreshCopies()
            if backup.preview != nil || backup.recovered != nil { section = 1 }
        }
    }
}

struct ProcessingHistoryView: View {
    let library: LibraryStore
    let document: HouseholdDocument
    @State private var history = ProcessingHistory()
    @State private var showing = false
    @State private var error = ""

    var body: some View {
        Button("Processing History…", systemImage: "clock.arrow.circlepath") {
            error = ""
            do { history = try library.processingHistory(document.id) }
            catch { history = ProcessingHistory(); self.error = error.localizedDescription }
            showing = true
        }.sheet(isPresented: $showing) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Processing history").font(.title2.bold())
                Text(document.title).lineLimit(2).foregroundStyle(.secondary)
                List(history.events) { item in
                    VStack(alignment: .leading) {
                        Text(item.label)
                        Text(item.date.formatted()).font(.caption).foregroundStyle(.secondary)
                    }
                }.overlay {
                    if history.events.isEmpty { Text("No processing events recorded on this Mac.").foregroundStyle(.secondary) }
                }
                if let previous = history.before, history.after == document, let event = history.events.first {
                    let names = previous.collections.sorted().joined(separator: ", ")
                    Text("Undo restores the previous document details, including the title “\(previous.title)” and collections (\(names.isEmpty ? "none" : names)). These changes sync if iCloud is on.")
                        .font(.callout).lineLimit(4)
                    Button("Undo Last Automatic Filing") {
                        do { try library.undoFiling(document.id, event: event.id); showing = false }
                        catch { self.error = error.localizedDescription }
                    }.disabled(!library.canReceiveFiles)
                }
                HStack {
                    if !error.isEmpty { Text(error).foregroundStyle(.orange) }
                    Spacer()
                    Button("Done") { showing = false }.keyboardShortcut(.cancelAction)
                }
            }.padding(20).frame(width: 480, height: 440)
        }
    }
}
