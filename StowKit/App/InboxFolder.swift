import Foundation
import Observation
import AppKit

/// One processing Mac chooses the folder. Only that Mac and that archive remember its access.
@MainActor @Observable final class InboxFolder {
    static let bookmarkKey = "StowKitInboxFolderBookmark"
    private(set) var url: URL?
    private(set) var status = ""
    private(set) var scanning = false
    private(set) var mailEnabled = false
    private(set) var mailStatus = ""
    private let mailReader = MailIntake.Reader()
    private var mailOffset = 0
    private var lastMailCheck = Date.distantPast

    func setMailEnabled(_ enabled: Bool) {
        guard !staging, url != nil, canImport() else { return }
        mailEnabled = enabled
        defaults.set(enabled, forKey: key + ".mail")
        mailStatus = enabled ? "Waiting for Mail…" : ""
        lastMailCheck = .distantPast
        if enabled { Task { await scan(retry: true) } }
    }

    private func checkMail(_ folder: URL, generation current: Int) async {
        func allowed() -> Bool { current == generation && canImport() && mailEnabled && !Task.isCancelled }
        guard allowed() else { return }
        guard NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.mail").isEmpty == false else {
            mailStatus = "Open Mail on this Mac to check the StowKit mailbox."
            return
        }
        lastMailCheck = Date()
        do {
            let ids = try await mailReader.messages()
            var done = Set(defaults.stringArray(forKey: key + ".mailMessages") ?? [])
            let present = Set(ids.map { String($0) })
            done.formIntersection(present)
            var count = 0
            var issue: String?
            let pending = ids.filter { !done.contains(String($0)) }
            let offset = pending.isEmpty ? 0 : mailOffset % pending.count
            let batch = (pending.dropFirst(offset) + pending.prefix(offset)).prefix(20)
            mailOffset = offset + batch.count
            for id in batch {
                guard allowed() else { return }
                do {
                    let attachments = try await mailReader.read(id)
                    guard allowed() else { return }
                    for attachment in attachments {
                        guard try importer.repository.matching(hash: attachment.fingerprint) == nil else { continue }
                        guard allowed() else { return }
                        try await mailReader.deliver(attachment, to: folder)
                        count += 1
                    }
                    guard allowed() else { return }
                    done.insert(String(id))
                    defaults.set(Array(done), forKey: key + ".mailMessages")
                } catch { issue = error.localizedDescription }
            }
            guard allowed() else { return }
            let remaining = present.subtracting(done).count
            mailStatus = "Checked Mail · \(count) attachments queued · \(remaining) messages pending" + (issue.map { "\n" + $0 } ?? "")
        } catch { if allowed() { mailStatus = error.localizedDescription } }
    }
    private(set) var paused = false
    private(set) var issues: [String: String] = [:]
    private(set) var lastArrival: (id: UUID, name: String, duplicate: Bool, date: Date)?
    private(set) var needsReconnect = false
    private(set) var customProcessedFolder: URL?
    private(set) var needsProcessedReconnect = false
    var processedFolder: URL? {
        guard !staging, let url, !needsProcessedReconnect else { return nil }
        return customProcessedFolder ?? InboxFiles.defaultProcessedFolder(in: url)
    }
    private(set) var filing = FilingOptions()
    private(set) var refiling: LibraryRefiling?
    private let waitForAnalysis: Bool
    private var processedKey: String { key + ".processed" }
    private let defaults: UserDefaults
    private let key: String
    private let importer: DocumentImporter
    private let onImported: (ImportResult) -> Void
    private let canImport: () -> Bool
    private let staging: Bool
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var activeScan: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    private struct Failure {
        let stamp: InboxFiles.Stamp
        let retry: Date
        let message: String
    }
    @ObservationIgnored private var failures: [String: Failure] = [:]

    init(importer: DocumentImporter, defaults: UserDefaults = .standard, waitForAnalysis: Bool = false,
         startWorkers: @escaping () -> Void = {}, canImport: @escaping () -> Bool = { true }, onImported: @escaping (ImportResult) -> Void) {
        self.importer = importer
        self.defaults = defaults
        self.onImported = onImported
        self.canImport = canImport
        self.waitForAnalysis = waitForAnalysis
        staging = false
        key = "\(Self.bookmarkKey).\(importer.repository.archiveID)"
        if let data = defaults.data(forKey: key + ".filing") {
            filing = (try? JSONDecoder().decode(FilingOptions.self, from: data)) ?? FilingOptions(storage: .database)
        } else if defaults.data(forKey: key) != nil {
            // Do not silently publish metadata into an existing, possibly shared destination.
            filing = FilingOptions(storage: .database, byCollection: false)
        }
        mailEnabled = defaults.bool(forKey: key + ".mail")
        paused = defaults.bool(forKey: key + ".paused")
        url = resolveBookmark(key)
        restoreProcessedFolder()
        refiling = LibraryRefiling(owner: self, importer: importer, defaults: defaults, key: key,
                                  allowed: canImport, startWorkers: startWorkers)
        // An old global bookmark doesn't say which library should receive its files.
        needsReconnect = url == nil && (defaults.data(forKey: key) != nil || defaults.data(forKey: Self.bookmarkKey) != nil)
    }

    /// Only the Share extension's own staging copies may be removed after a successful import.
    init(importer: DocumentImporter, fixedFolder: URL, canImport: @escaping () -> Bool = { true },
         onImported: @escaping (ImportResult) -> Void) {
        self.importer = importer
        defaults = .standard
        key = ""
        self.canImport = canImport
        self.onImported = onImported
        waitForAnalysis = false
        staging = true
        try? FileManager.default.createDirectory(at: fixedFolder, withIntermediateDirectories: true)
        url = fixedFolder
    }

    func configure(_ options: FilingOptions) {
        guard !staging, canImport(), !scanning, refiling?.blocked != true, let data = try? JSONEncoder().encode(options) else { return }
        defaults.set(data, forKey: key + ".filing")
        filing = options
        failures = [:]
    }

    func use(_ folder: URL, processed: URL? = nil, options: FilingOptions? = nil) throws {
        guard !staging, canImport() else { throw CocoaError(.fileWriteNoPermission) }
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
        let bookmark = try folder.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        let output = try processedBookmark(processed, scan: folder)
        stop()
        refiling?.reset()
        configure(options ?? filing)
        saveProcessedFolder(processed, bookmark: output)
        mailEnabled = false
        mailStatus = ""
        defaults.removeObject(forKey: key + ".mail")
        defaults.set(bookmark, forKey: key)
        defaults.removeObject(forKey: Self.bookmarkKey)
        defaults.removeObject(forKey: key + ".paused")
        url = folder
        paused = false
        needsReconnect = false
        failures = [:]
        issues = [:]
        lastArrival = nil
        status = "Waiting for the first check"
        start()
    }

    private func processedBookmark(_ folder: URL?, scan: URL) throws -> Data? {
        guard let folder else { return nil }
        let access = folder.startAccessingSecurityScopedResource()
        defer { if access { folder.stopAccessingSecurityScopedResource() } }
        try InboxFiles.validateDestination(folder, scan: scan, archive: importer.storage.root)
        return try folder.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    private func saveProcessedFolder(_ folder: URL?, bookmark: Data?) {
        if let bookmark { defaults.set(bookmark, forKey: processedKey) }
        else { defaults.removeObject(forKey: processedKey) }
        customProcessedFolder = folder
        needsProcessedReconnect = false
    }

    private func restoreProcessedFolder() {
        guard !staging, defaults.object(forKey: processedKey) != nil else { return }
        customProcessedFolder = resolveBookmark(processedKey)
        needsProcessedReconnect = customProcessedFolder == nil
    }

    func setProcessedFolder(_ folder: URL?) throws {
        guard !staging, let url, canImport() else { throw CocoaError(.fileWriteNoPermission) }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let bookmark = try processedBookmark(folder, scan: url)
        stop()
        refiling?.reset()
        saveProcessedFolder(folder, bookmark: bookmark)
        failures = [:]
        issues = [:]
        status = "Waiting for the next check"
        start()
    }

    func stopUsing() {
        guard !staging else { return }
        stop()
        refiling?.reset()
        saveProcessedFolder(nil, bookmark: nil)
        mailEnabled = false
        mailStatus = ""
        defaults.removeObject(forKey: key + ".mail")
        defaults.removeObject(forKey: key)
        defaults.removeObject(forKey: key + ".paused")
        defaults.removeObject(forKey: Self.bookmarkKey)
        url = nil
        needsReconnect = false
        paused = false
        lastArrival = nil
        failures = [:]
        issues = [:]
        status = ""
    }

    func setPaused(_ value: Bool) {
        guard !staging, url != nil else { return }
        paused = value
        defaults.set(value, forKey: key + ".paused")
        if value { stop() } else { start() }
    }

    func start() {
        guard url != nil, loop == nil, !paused, canImport() else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled, self != nil {
                await self?.scan()
                do { try await Task.sleep(for: .seconds(30)) } catch { break }
            }
        }
    }
    func stop() {
        refiling?.cancel()
        generation += 1
        loop?.cancel()
        loop = nil
        activeScan?.cancel()
        activeScan = nil
        scanning = false
    }

    func scan(retry: Bool = false) async {
        guard let url, !scanning, refiling?.blocked != true, !paused, !Task.isCancelled, canImport() else { return }
        let current = generation
        scanning = true
        let run = Task { await self.performScan(url, generation: current, retry: retry) }
        activeScan = run
        await run.value
        if current == generation {
            activeScan = nil
            scanning = false
            refiling?.resume()
        }
    }

    private func performScan(_ folder: URL, generation current: Int, retry: Bool) async {
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
        func allowed() -> Bool { generation == current && !Task.isCancelled && canImport() }
        if mailEnabled && !staging && (retry || Date().timeIntervalSince(lastMailCheck) >= 120) {
            await checkMail(folder, generation: current)
            guard allowed() else { return }
        }
        let listing: InboxFiles.Listing
        do {
            listing = try await InboxFiles.list(folder)
            // Share writes are atomic. For user files, sample the whole batch again after a quiet interval.
            if !staging && !listing.ready.isEmpty { try await Task.sleep(for: .seconds(1)) }
        } catch {
            guard allowed() else { return }
            status = "Can’t read this folder"
            issues = [folder.lastPathComponent: error.localizedDescription]
            return
        }
        guard allowed() else { return }
        // Refresh a renamed or reconnected destination before moving any sources.
        // Never fall back to the scan folder when a custom bookmark is unavailable.
        if !listing.ready.isEmpty { restoreProcessedFolder() }
        var imported = 0, duplicates = 0, changing = 0
        var problems = listing.issues
        let present = Set(listing.ready.map { $0.0.lastPathComponent })
        failures = failures.filter { present.contains($0.key) }
        for (file, stamp) in listing.ready {
            guard allowed() else { return }
            let name = file.lastPathComponent
            if !retry, let failure = failures[name], failure.stamp == stamp, failure.retry > Date() {
                problems[name] = failure.message
                continue
            }
            guard await InboxFiles.isStable(file, since: stamp) else { changing += 1; continue }
            guard allowed() else { return }
            var committed = false
            do {
                let result = try await importer.importFile(file)
                // Pausing a folder only pauses intake. A copy committed during the pause
                // still needs its processing jobs, even when the source can no longer move.
                if canImport() { onImported(result) }
                guard allowed() else { return }
                if result.document.trashedAt != nil {
                    let message = "Already in StowKit Trash. Restore it there or move this file out of the folder."
                    failures[name] = Failure(stamp: stamp, retry: Date().addingTimeInterval(300), message: message)
                    problems[name] = message
                    continue
                }
                committed = true
                if result.isDuplicate { duplicates += 1 } else { imported += 1 }
                lastArrival = (result.document.id, name, result.isDuplicate, Date())
                guard allowed() else { return }
                guard !needsProcessedReconnect else { throw InboxFiles.DestinationError.unavailable }
                var final = result.document
                let needsDetails = waitForAnalysis && (filing.grouping != .none || filing.filenameStyle != .keep || filing.storage != .database)
                let minimal = needsDetails && !filing.includeProtected ? await InboxFiles.protectedPDF(file) : false
                if needsDetails && !minimal {
                    status = "Reading \(name) before filing…"
                    let deadline = ContinuousClock.now.advanced(by: .seconds(90))
                    while allowed() {
                        let state = try importer.repository.analysis(final.id)?.state
                        let reading = try importer.repository.processingJob(final.id)?.state
                        if !["queued", "waitingText", "analyzing"].contains(state ?? "") ||
                            reading == "failed" || reading == "paused" || reading == "remote" { break }
                        if ContinuousClock.now >= deadline {
                            throw MetadataError.pending
                        }
                        try await Task.sleep(for: .milliseconds(250))
                    }
                    guard allowed(), let updated = try importer.repository.document(final.id), updated.trashedAt == nil else {
                        throw ArchiveError.missingRecord
                    }
                    final = updated
                }
                let destination: InboxFiles.Destination = staging ? .shareStaging :
                    .processed(custom: customProcessedFolder, archive: importer.storage.root, document: final, options: filing)
                if let filed = try await InboxFiles.finish(file, stamp: stamp, matching: result.sourceHash ?? final.contentHash,
                                                           destination: destination), allowed() {
                    refiling?.track(filed, document: final.id)
                }
                guard allowed() else { return }
                failures[name] = nil
            } catch {
                guard allowed() else { return }
                let message = committed ? "Archived, but filing needs attention. \(error.localizedDescription)" : error.localizedDescription
                failures[name] = Failure(stamp: stamp, retry: Date().addingTimeInterval(300), message: message)
                problems[name] = message
            }
        }
        guard allowed() else { return }
        issues = problems
        var parts = ["Checked \(Date().formatted(date: .omitted, time: .shortened))"]
        if imported > 0 { parts.append("imported \(imported)") }
        if duplicates > 0 { parts.append("\(duplicates) already archived") }
        if listing.waiting > 0 { parts.append("\(listing.waiting) downloading from iCloud") }
        if changing > 0 { parts.append("\(changing) still saving") }
        if !issues.isEmpty { parts.append("\(issues.count) need attention") }
        status = parts.joined(separator: " · ")
    }

    nonisolated static func candidates(in folder: URL) throws -> [URL] { try InboxFiles.candidates(in: folder) }

    private func resolveBookmark(_ key: String) -> URL? {
        guard let data = defaults.data(forKey: key) else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [.withSecurityScope, .withoutUI, .withoutMounting],
                                 relativeTo: nil, bookmarkDataIsStale: &stale) else { return nil }
        if stale {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            if let fresh = try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil) {
                defaults.set(fresh, forKey: key)
            }
        }
        return url
    }
}
