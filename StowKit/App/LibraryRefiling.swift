import Foundation
import Observation

/// One writer for each processing Mac. Imports yield while a preview or move is
/// active. A path hint accelerates edits but never bypasses byte verification.
@MainActor @Observable final class LibraryRefiling {
    private weak var owner: InboxFolder?
    private let importer: DocumentImporter
    private let defaults: UserDefaults
    private let key: String
    private let allowed: () -> Bool
    private let startWorkers: () -> Void
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var paths: [UUID: [String]] = [:]
    @ObservationIgnored private var pending: Set<UUID> = []
    @ObservationIgnored private var serial = 0
    @ObservationIgnored private var runningIDs = Set<UUID>()
    private(set) var automatic: Bool
    private(set) var busy = false
    private(set) var progress = ""
    private(set) var summary = ""
    private(set) var problems: [String] = []
    private(set) var plan: ProcessedFiles.Plan?
    var reviewing = false
    var blocked: Bool { busy || reviewing }
    private var repository: ArchiveRepository { importer.repository }

    init(owner: InboxFolder, importer: DocumentImporter, defaults: UserDefaults, key: String,
         allowed: @escaping () -> Bool, startWorkers: @escaping () -> Void) {
        self.owner = owner
        self.importer = importer
        self.defaults = defaults
        self.key = key + ".refile"
        self.allowed = allowed
        self.startWorkers = startWorkers
        automatic = defaults.object(forKey: self.key + ".enabled") as? Bool ?? true
        pending = Set((defaults.stringArray(forKey: self.key) ?? []).compactMap(UUID.init(uuidString:)))
        repository.onDocumentEdits = { [weak self] ids in self?.changed(ids) }
    }

    func setAutomatic(_ value: Bool) {
        automatic = value
        defaults.set(value, forKey: key + ".enabled")
        if !value { cancel(); pending.removeAll(); persist() }
    }

    func reset() {
        cancel()
        pending.removeAll()
        persist()
        paths.removeAll()
        summary = ""
        problems = []
    }

    private func persist() { defaults.set(pending.union(runningIDs).map(\.uuidString), forKey: key) }
    private func changed(_ ids: [UUID]) {
        guard automatic, owner?.url != nil else { return }
        pending.formUnion(ids)
        persist()
        resume()
    }

    func track(_ file: URL, document: UUID) {
        guard let root = owner?.processedFolder else { return }
        let base = root.standardizedFileURL.path + "/"
        let full = file.standardizedFileURL.path
        guard full.hasPrefix(base) else { return }
        let relative = String(full.dropFirst(base.count))
        if paths[document]?.contains(relative) != true { paths[document, default: []].append(relative) }
    }

    private func folders(previous: URL? = nil) throws -> ProcessedFiles {
        guard allowed(), let owner, let scan = owner.url, let output = owner.processedFolder else {
            throw InboxFiles.DestinationError.unavailable
        }
        return ProcessedFiles(scan: scan, output: output, previous: previous, archive: importer.storage.root,
                              options: owner.filing, useDefault: owner.customProcessedFolder == nil)
    }

    func resume(delay: Duration = .milliseconds(900)) {
        guard automatic, !pending.isEmpty, !blocked, worker == nil, owner?.paused == false,
              owner?.scanning == false, owner?.processedFolder != nil, allowed() else { return }
        let token = serial
        worker = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, token == self.serial else { return }
            guard !self.blocked, self.owner?.scanning == false, self.allowed() else { self.worker = nil; return }
            let ids = self.pending
            self.runningIDs = ids
            self.pending.removeAll() // The stored list remains until the operation finishes.
            self.busy = true
            self.progress = "Updating processed files…"
            var retry = Set<UUID>()
            do {
                let folders = try self.folders()
                let docs = try ids.compactMap { try self.repository.document($0) }.filter { $0.trashedAt == nil }
                if !docs.isEmpty {
                    let plan = try await folders.inventory(docs, known: self.paths)
                    try self.check(plan, token)
                    retry = try await self.execute(plan, create: false, reread: false, token: token, automatic: true)
                }
            } catch {
                guard token == self.serial else { return }
                self.problems = [error.localizedDescription]
                retry = ids
            }
            guard token == self.serial else { return }
            let more = !self.pending.isEmpty
            self.worker = nil
            self.runningIDs.removeAll()
            self.pending.formUnion(retry)
            self.persist()
            self.busy = false
            self.progress = ""
            if more { self.resume() }
        }
    }

    private func check(_ plan: ProcessedFiles.Plan, _ token: Int) throws {
        try Task.checkCancellation()
        guard token == serial, allowed(), try folders(previous: plan.folders.previous) == plan.folders else {
            throw CancellationError()
        }
    }

    func cancel() {
        serial += 1
        pending.formUnion(runningIDs)
        runningIDs.removeAll()
        worker?.cancel()
        worker = nil
        if busy { summary = "Stopped. Completed changes were kept." }
        busy = false
        progress = ""
        plan = nil
        reviewing = false
    }

    func preview(previous: URL? = nil) {
        guard !busy, owner?.scanning == false, allowed() else { return }
        cancel()
        reviewing = true
        busy = true
        progress = "Checking the library and processed files…"
        problems = []
        summary = ""
        let token = serial
        worker = Task {
            do {
                let target = try folders(previous: previous)
                let result = try await target.inventory(repository.documents())
                try check(result, token)
                plan = result
                problems = result.issues
            } catch {
                guard token == serial else { return }
                problems = [error.localizedDescription]
                summary = "Couldn’t check the folder."
            }
            guard token == serial else { return }
            progress = ""
            busy = false
            worker = nil
        }
    }

    func apply(create: Bool, reread: Bool) {
        guard let plan, !busy, reviewing, allowed(), !create || !plan.incomplete else { return }
        let token = serial
        busy = true
        progress = "Preparing to file…"
        worker = Task {
            do {
                try check(plan, token)
                _ = try await execute(plan, create: create, reread: reread, token: token, automatic: false)
            } catch {
                guard token == serial else { return }
                problems = [error.localizedDescription]
                summary = "Stopped. Completed changes were kept."
            }
            guard token == serial else { return }
            busy = false
            progress = ""
            self.plan = nil
            worker = nil
        }
    }

    func waitUntilIdle() async { await worker?.value }

    private func execute(_ plan: ProcessedFiles.Plan, create: Bool, reread: Bool, token: Int,
                         automatic: Bool) async throws -> Set<UUID> {
        var filed = 0, added = 0, queued = 0, skipped = 0
        var retry = Set<UUID>()
        var notes = plan.issues
        let missing = plan.missing
        if create && !missing.isEmpty {
            // A file can arrive between preview and confirmation, including via iCloud.
            let fresh = try await plan.folders.inventory(missing)
            guard !fresh.incomplete, fresh.matches.isEmpty else { throw ArchiveError.changedSource }
        }
        for (index, snapshot) in plan.documents.enumerated() {
            try check(plan, token)
            progress = "Filing \(index + 1) of \(plan.documents.count) · \(snapshot.originalFilename)"
            guard let doc = try repository.document(snapshot.id), doc.trashedAt == nil,
                  doc.contentHash == snapshot.contentHash else { skipped += 1; continue }
            var items: [ProcessedFiles.Match?] = (plan.matches[doc.id] ?? []).map { $0 }
            if items.isEmpty && create { items = [nil] }
            if items.isEmpty {
                skipped += 1
                if plan.incomplete { retry.insert(doc.id) }
                if paths[doc.id] != nil {
                    notes.append("\(doc.originalFilename) · Processed file missing or changed. Check it in Finder.")
                }
            } else { paths[doc.id] = nil }
            for match in items {
                try check(plan, token)
                do {
                    let target = try await plan.folders.place(doc, match: match, storage: importer.storage)
                    try check(plan, token)
                    track(target, document: doc.id)
                    if match?.embedded == true && plan.folders.options.storage == .sidecar {
                        notes.append("\(target.lastPathComponent) · Existing embedded details kept. Use Automatic to refresh them.")
                    }
                    if match == nil { added += 1 } else { filed += 1 }
                } catch is CancellationError { throw CancellationError() }
                catch {
                    retry.insert(doc.id)
                    notes.append("\(doc.originalFilename) · \(error.localizedDescription)")
                }
            }
            if reread {
                do {
                    try check(plan, token)
                    guard let job = try repository.processingJob(doc.id), !job.snapshot.state.isActive else { continue }
                    let original = try await importer.storage.localOriginal(for: doc)
                    guard try await importer.storage.hash(original) == doc.contentHash else { throw ArchiveError.recoveryMismatch }
                    try check(plan, token)
                    guard let current = try repository.document(doc.id), current.trashedAt == nil,
                          let currentJob = try repository.processingJob(doc.id), !currentJob.snapshot.state.isActive else { continue }
                    _ = try repository.retryProcessing(doc.id, restart: true)
                    queued += 1
                    startWorkers()
                } catch is CancellationError { throw CancellationError() }
                catch { notes.append("\(doc.originalFilename) · \(error.localizedDescription)") }
            }
        }
        try check(plan, token)
        problems = notes
        if !automatic || filed > 0 || !notes.isEmpty {
            summary = "\(filed) verified or updated · \(added) created · \(skipped) skipped"
            if reread { summary += " · \(queued) queued for reading" }
        }
        return retry
    }
}
