import XCTest
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
@testable import StowKit

@MainActor final class PortableMetadataTests: XCTestCase {
    private var base: URL!
    private var incoming: URL { base.appendingPathComponent("Input") }
    private var output: URL { incoming.appendingPathComponent("Processed") }
    private var defaults: UserDefaults!
    private let suite = "DocmetaTest-\(UUID())"

    override func setUp() async throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: incoming, withIntermediateDirectories: true)
        defaults = UserDefaults(suiteName: suite)
    }
    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: base)
    }
    private func importer(_ name: String = "Archive") async throws -> DocumentImporter {
        let root = base.appendingPathComponent(name)
        let storage = DocumentStorageManager(root: root)
        try await storage.prepare()
        return DocumentImporter(repository: try ArchiveRepository(root: root), storage: storage)
    }
    private func pdf(_ name: String = "Contract.pdf", marker: String = "") throws -> URL {
        let url = incoming.appendingPathComponent(name)
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        let ctx = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &box, [kCGPDFContextTitle: "Original title"] as CFDictionary))
        ctx.beginPDFPage(nil); ctx.fill(CGRect(x: 4, y: 4, width: 21, height: 35)); ctx.endPDFPage(); ctx.closePDF()
        if !marker.isEmpty {
            let handle = try FileHandle(forWritingTo: url)
            try handle.seekToEnd(); try handle.write(contentsOf: Data(marker.utf8)); try handle.close()
        }
        return url
    }
    private func image(_ type: UTType) throws -> URL {
        let url = incoming.appendingPathComponent("Page.\(type.preferredFilenameExtension!)")
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 100, height: 80, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        ctx.fill(CGRect(x: 0, y: 0, width: 100, height: 80))
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, try XCTUnwrap(ctx.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return url
    }
    private func prepared(_ url: URL, _ service: DocumentImporter) async throws -> HouseholdDocument {
        var doc = try await service.importFile(url).document
        doc.title = "Home <loan> & café 🏡"
        doc.collections = ["Taxes", "Legal"]
        doc.tags = "Home, Tax"
        doc.correspondent = "A & B"
        doc.documentType = "Agreement"
        doc.summary = "Private summary"
        doc.entities = "Private name"
        doc.amount = "$1,467"
        doc.needsReview = false
        doc.dueDate = DocumentFacts.date("2027-03-11")
        try service.repository.update(doc)
        return doc
    }
    private func scan(_ service: DocumentImporter, _ options: FilingOptions = .init()) async throws -> InboxFolder {
        let folder = InboxFolder(importer: service, defaults: defaults) { _ in }
        try folder.use(incoming, options: options)
        folder.stop()
        await folder.scan()
        return folder
    }
    func testNestedNamingAndSidecarFollowEdits() async throws {
        let service = try await importer()
        let file = try pdf()
        var doc = try await prepared(file, service)
        doc.documentDate = try XCTUnwrap(DocumentFacts.date("2026-05-04"))
        doc.title = "Policy.pdf"
        try service.repository.update(doc)
        let original = try Data(contentsOf: file)
        let options = FilingOptions(storage: .sidecar, layout: .collectionYear, naming: .full)
        let watcher = try await scan(service, options)
        let old = output.appendingPathComponent("Legal/2026/2026-05-04 - A & B - Policy.pdf")
        XCTAssertEqual(try Data(contentsOf: old), original)
        doc.title = "Renewal"
        doc.collections = ["Vehicles"]
        try service.repository.update(doc)
        let refiling = try XCTUnwrap(watcher.refiling)
        await refiling.waitUntilIdle()
        let new = output.appendingPathComponent("Vehicles/2026/2026-05-04 - A & B - Renewal.pdf")
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.appendingPathExtension("xmp").path))
        XCTAssertEqual(try Data(contentsOf: new), original)
        XCTAssertEqual(try PortableMetadata.readSidecar(new.appendingPathExtension("xmp")).1.fields["Title"], "Renewal")
    }

    func testSmartNameCollisionAndPreviewStayStable() async throws {
        let service = try await importer()
        let file = try pdf()
        var doc = try await prepared(file, service)
        doc.title = "Renewal"
        try service.repository.update(doc)
        let watcher = try await scan(service, .init(storage: .sidecar))
        let refiling = try XCTUnwrap(watcher.refiling)
        watcher.configure(.init(storage: .sidecar, layout: .senderYear, naming: .title))
        refiling.preview()
        await refiling.waitUntilIdle()
        let plan = try XCTUnwrap(refiling.plan)
        let match = try XCTUnwrap(plan.matches[doc.id]?.first)
        let target = plan.destination(match, for: doc)
        XCTAssertEqual(target.lastPathComponent, "Renewal.pdf")
        XCTAssertTrue(target.path.contains("/A & B/"))
        let directory = target.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let unrelated = Data("Other file".utf8)
        try unrelated.write(to: target)
        refiling.apply(create: false, reread: false)
        await refiling.waitUntilIdle()
        XCTAssertEqual(try Data(contentsOf: target), unrelated)
        let contents = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let copy = try XCTUnwrap(contents.first { $0.pathExtension == "pdf" && $0 != target })
        XCTAssertTrue(copy.lastPathComponent.hasPrefix("Renewal "))
        XCTAssertEqual(try MetadataRecovery.digest(copy), doc.contentHash)
        XCTAssertEqual(try PortableMetadata.readSidecar(copy.appendingPathExtension("xmp")).1.id, doc.id)
        XCTAssertEqual(watcher.filing.filename(for: doc, source: copy, protected: false), copy.lastPathComponent)
    }

    func testLegacyNamingAndProtectedPrivacy() async throws {
        let legacy = Data(#"{"storage":"Database only","byCollection":false,"includeSummary":false,"includeProtected":false}"#.utf8)
        var options = try JSONDecoder().decode(FilingOptions.self, from: legacy)
        XCTAssertEqual(options.grouping, .none)
        XCTAssertEqual(options.filenameStyle, .keep)
        let service = try await importer()
        let file = try pdf()
        var doc = try await prepared(file, service)
        options.grouping = .senderYear
        options.filenameStyle = .full
        XCTAssertEqual(options.directories(for: doc, protected: true), ["Protected"])
        XCTAssertEqual(options.filename(for: doc, source: file, protected: true), "Contract.pdf")
        doc.correspondent = "../../Bad/name"
        doc.title = String(repeating: "🏡", count: 300)
        let name = options.filename(for: doc, source: file, protected: false)
        XCTAssertFalse(name.contains("/"))
        XCTAssertTrue(name.hasSuffix(".pdf"))
        XCTAssertLessThan(name.utf8.count, 220)
        XCTAssertEqual(options.directories(for: doc, protected: false).first, "Bad name")
    }

    func testPacketNamespaceRoundTripAndRejectUntrustedInput() async throws {
        let service = try await importer()
        let doc = try await prepared(pdf(), service)
        let packet = PortableMetadata(doc, options: .init(includeSummary: true), protected: false)
        let bytes = try packet.packet()
        let text = String(decoding: bytes, as: UTF8.self)
        XCTAssertFalse(text.localizedCaseInsensitiveContains("stowkit"))
        XCTAssertTrue(text.contains("&lt;loan&gt; &amp;"))
        XCTAssertEqual(PortableMetadata.read(bytes), packet)
        XCTAssertEqual(PortableMetadata.read(Data(text.replacingOccurrences(of: "docmeta", with: "custom").utf8)), packet)
        XCTAssertNil(PortableMetadata.read(Data(text.replacingOccurrences(of: PortableMetadata.namespace, with: "urn:foreign").utf8)))
        XCTAssertNil(PortableMetadata.read(Data("<!DOCTYPE test>".utf8) + bytes))
        XCTAssertNil(PortableMetadata.read(Data(repeating: 0, count: PortableMetadata.limit + 1)))
    }
    func testAutomaticPDFAndImagesAreReversibleAndDeduplicate() async throws {
        for (i, url) in try [pdf(), image(.jpeg), image(.png)].enumerated() {
            let service = try await importer("Archive-\(i)")
            let doc = try await prepared(url, service)
            let original = try Data(contentsOf: url)
            let meta = PortableMetadata(doc, options: .init(), protected: false)
            let packet = try meta.packet()
            let embedded = try XCTUnwrap(EmbeddedMetadata.embed(original, packet: packet), url.lastPathComponent)
            XCTAssertEqual(EmbeddedMetadata.recover(embedded)?.original, original)
            XCTAssertEqual(EmbeddedMetadata.recover(embedded)?.metadata, meta)
            XCTAssertNil(EmbeddedMetadata.recover(embedded + Data([0x20])))
            let second = base.appendingPathComponent(url.lastPathComponent)
            try embedded.write(to: second)
            let imported = try await service.importFile(second)
            XCTAssertTrue(imported.isDuplicate)
            XCTAssertEqual(try service.repository.documentCount(), 1)
            let clean = try await importer("Restored-\(i)")
            let restored = try await clean.importFile(second)
            XCTAssertEqual(restored.document.title, doc.title)
            XCTAssertEqual(restored.document.contentHash, doc.contentHash)
            let stored = try clean.storage.originalURL(for: restored.document.relativePath)
            XCTAssertEqual(try Data(contentsOf: stored), original)
        }
    }
    func testReadOnlyPDFUsesCompanionAndRecoverySkipsArchive() async throws {
        let service = try await importer()
        let url = try pdf()
        let original = try Data(contentsOf: url)
        let doc = try await prepared(url, service)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path)
        let folder = try await scan(service)
        XCTAssertTrue(folder.issues.isEmpty, "\(folder.issues)")
        let filed = output.appendingPathComponent("Legal/Contract.pdf")
        XCTAssertEqual(try Data(contentsOf: filed), original)
        let side = filed.appendingPathExtension("xmp")
        XCTAssertEqual(try PortableMetadata.readSidecar(side).1.hash, doc.contentHash)
        let archive = service.storage.root
        try FileManager.default.copyItem(at: side, to: archive.appendingPathComponent("Orphan.pdf.xmp"))
        let report = try await MetadataRecovery.scan(base, archive: archive)
        XCTAssertTrue(report.orphans.isEmpty)
        XCTAssertEqual(report.ready.map(\.lastPathComponent), ["Contract.pdf"])
        do {
            _ = try await MetadataRecovery.scan(archive, archive: archive)
            XCTFail("The managed archive should be excluded")
        } catch InboxFiles.DestinationError.managed {}
    }
    func testSignatureMarkerForcesMinimalCompanionOnly() async throws {
        let service = try await importer()
        let source = try pdf(marker: "\n% /ByteRange [0 300 700 400] /Sig\n")
        let original = try Data(contentsOf: source)
        let doc = try await prepared(source, service)
        XCTAssertTrue(PortableMetadata.isProtected(source))
        let folder = try await scan(service)
        XCTAssertEqual(folder.issues, [:])
        let target = output.appendingPathComponent("Protected/Contract.pdf")
        XCTAssertEqual(try Data(contentsOf: target), original)
        let (data, packet) = try PortableMetadata.readSidecar(target.appendingPathExtension("xmp"))
        XCTAssertEqual(packet.id, doc.id)
        XCTAssertEqual(packet.hash, doc.contentHash)
        XCTAssertFalse(packet.hasDetails)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("Legal"))
        XCTAssertTrue(try InboxFiles.candidates(in: incoming).isEmpty)
    }
    func testSidecarRecoveryAndCollectionFiling() async throws {
        let service = try await importer()
        let source = try pdf()
        let doc = try await prepared(source, service)
        let bytes = try Data(contentsOf: source)
        let watcher = try await scan(service, FilingOptions(storage: .sidecar))
        XCTAssertEqual(watcher.issues, [:])
        let target = output.appendingPathComponent("Legal/Contract.pdf")
        XCTAssertEqual(try Data(contentsOf: target), bytes)
        let side = target.appendingPathExtension("xmp")
        let packet = try PortableMetadata.readSidecar(side).1
        XCTAssertNil(packet.fields["Summary"])
        XCTAssertNil(packet.fields["Entities"])
        XCTAssertEqual(packet.collections, ["Legal", "Taxes"])
        XCTAssertEqual(try InboxFiles.candidates(in: target.deletingLastPathComponent()), [target])
        let fresh = try await importer("Recovery")
        let record = try await fresh.importFile(target).document
        XCTAssertEqual(record.title, doc.title)
        XCTAssertEqual(record.collections, doc.collections)
        XCTAssertEqual(record.tags, doc.tags)
        XCTAssertEqual(record.dueDate, doc.dueDate)
        XCTAssertEqual(record.summary, "")
        XCTAssertFalse(record.needsReview)
        XCTAssertEqual(try fresh.repository.analysis(record.id)?.protectedFields.contains("title"), true)
    }
    func testExistingSidecarCollisionMovesBothFilesAndKeepsUnrelatedData() async throws {
        let service = try await importer()
        let source = try pdf()
        let doc = try await prepared(source, service)
        let packet = try PortableMetadata(doc, options: .init(), protected: false).packet()
        try packet.write(to: source.appendingPathExtension("xmp"))
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let unrelated = output.appendingPathComponent("Contract.pdf.xmp")
        try Data("foreign".utf8).write(to: unrelated)
        let watcher = try await scan(service, .init(byCollection: false))
        XCTAssertTrue(watcher.issues.isEmpty)
        let moved = try XCTUnwrap(InboxFiles.candidates(in: output).first)
        XCTAssertNotEqual(moved.lastPathComponent, source.lastPathComponent)
        XCTAssertEqual(try Data(contentsOf: moved.appendingPathExtension("xmp")), packet)
        XCTAssertEqual(try Data(contentsOf: unrelated), Data("foreign".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.appendingPathExtension("xmp").path))
    }
    func testDatabaseOnlyAndUnsafeSubfolder() async throws {
        let service = try await importer()
        let url = try pdf()
        _ = try await prepared(url, service)
        let data = try Data(contentsOf: url)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let link = output.appendingPathComponent("Legal")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: base)
        let watcher = try await scan(service, .init(storage: .database))
        XCTAssertNotNil(watcher.issues[url.lastPathComponent])
        XCTAssertEqual(try Data(contentsOf: url), data)
        try FileManager.default.removeItem(at: link)
        await watcher.scan(retry: true)
        XCTAssertTrue(watcher.issues.isEmpty)
        let target = link.appendingPathComponent(url.lastPathComponent)
        XCTAssertEqual(try Data(contentsOf: target), data)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.appendingPathExtension("xmp").path))
    }

    func testRecoveryRejectsWrongDocumentThenReconnectsAndRefreshes() async throws {
        let service = try await importer()
        let file = try pdf()
        var doc = try await prepared(file, service)
        let side = file.appendingPathExtension("xmp")
        let packet = try PortableMetadata(doc, options: .init(), protected: false).packet()
        try packet.write(to: side)
        let renamed = incoming.appendingPathComponent("Renamed.pdf")
        try FileManager.default.moveItem(at: file, to: renamed)
        let before = try await MetadataRecovery.scan(incoming)
        XCTAssertEqual(before.orphans.map(\.lastPathComponent), [side.lastPathComponent])
        let wrong = try pdf("Other.pdf", marker: "\n%changed")
        do { try await MetadataRecovery.reconnect(side, to: wrong); XCTFail("Accepted a different file") }
        catch MetadataError.mismatch {}
        try await MetadataRecovery.reconnect(side, to: renamed)
        let after = try await MetadataRecovery.scan(incoming)
        XCTAssertTrue(after.orphans.isEmpty)
        XCTAssertEqual(after.ready.map(\.lastPathComponent), ["Renamed.pdf"])
        let target = renamed.appendingPathExtension("xmp")
        XCTAssertEqual(try Data(contentsOf: target), packet)
        doc.title = "Edited after review"
        try await MetadataRecovery.refresh(renamed, from: doc, options: .init(storage: .sidecar))
        XCTAssertEqual(try PortableMetadata.readSidecar(target).1.fields["Title"], doc.title)
        let foreign = Data(String(decoding: packet, as: UTF8.self).replacingOccurrences(of: "</rdf:Description>",
            with: "<foreign:Label xmlns:foreign=\"urn:other\">Keep</foreign:Label></rdf:Description>").utf8)
        try foreign.write(to: target)
        do { try await MetadataRecovery.refresh(renamed, from: doc, options: .init()); XCTFail("Overwrote other metadata") }
        catch MetadataError.conflict {}
        XCTAssertEqual(try Data(contentsOf: target), foreign)
    }

    func testAutomaticEmbeddingAndManualRefreshThroughFolder() async throws {
        let service = try await importer()
        let file = try pdf()
        var doc = try await prepared(file, service)
        let original = try Data(contentsOf: file)
        let folder = try await scan(service)
        XCTAssertTrue(folder.issues.isEmpty)
        let target = output.appendingPathComponent("Legal/Contract.pdf")
        let report = try await MetadataRecovery.scan(output)
        XCTAssertEqual(report.ready.map(\.lastPathComponent), ["Contract.pdf"])
        let first = try XCTUnwrap(EmbeddedMetadata.recover(Data(contentsOf: target)))
        XCTAssertEqual(first.original, original)
        doc.title = "Updated"
        try await MetadataRecovery.refresh(target, from: doc, options: .init())
        let updated = try XCTUnwrap(EmbeddedMetadata.recover(Data(contentsOf: target)))
        XCTAssertEqual(updated.original, original)
        XCTAssertEqual(updated.metadata.fields["Title"], "Updated")
        let check = try await service.importFile(target)
        XCTAssertTrue(check.isDuplicate)
    }

    func testProtectedDisclosureRequiresOptInAndLegacyFolderIsPrivate() async throws {
        let service = try await importer()
        let source = try pdf(marker: "\n% /Sig")
        let doc = try await prepared(source, service)
        let minimal = PortableMetadata(doc, options: .init(includeSummary: true), protected: true)
        XCTAssertTrue(minimal.fields.isEmpty)
        XCTAssertTrue(minimal.collections.isEmpty)
        let allowed = PortableMetadata(doc, options: .init(includeProtected: true), protected: true)
        XCTAssertEqual(allowed.fields["Title"], doc.title)
        XCTAssertNil(allowed.fields["Summary"])
        let key = "\(InboxFolder.bookmarkKey).\(service.repository.archiveID)"
        defaults.set(try incoming.bookmarkData(options: .withSecurityScope), forKey: key)
        let watcher = InboxFolder(importer: service, defaults: defaults) { _ in }
        XCTAssertEqual(watcher.filing, FilingOptions(storage: .database, byCollection: false))
        watcher.configure(.init(storage: .sidecar))
        let again = InboxFolder(importer: service, defaults: defaults) { _ in }
        XCTAssertEqual(again.filing.storage, .sidecar)
        XCTAssertTrue(again.filing.byCollection)
    }

    func testAutomaticMoveAndMetadataAfterTwoSavedEdits() async throws {
        let service = try await importer()
        let file = try pdf()
        var doc = try await prepared(file, service)
        doc.collections = ["Home"]
        try service.repository.update(doc)
        let original = try Data(contentsOf: file)
        let watcher = try await scan(service, .init(storage: .sidecar))
        let refiling = try XCTUnwrap(watcher.refiling)
        let old = output.appendingPathComponent("Home/Contract.pdf")
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.path))
        doc.collections = ["Vehicles"]
        try service.repository.update(doc)
        doc.title = "Car insurance"
        try service.repository.update(doc)
        await refiling.waitUntilIdle()
        XCTAssertTrue(refiling.problems.isEmpty, "\(refiling.problems)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.appendingPathExtension("xmp").path))
        let new = output.appendingPathComponent("Vehicles/Contract.pdf")
        XCTAssertEqual(try Data(contentsOf: new), original)
        let side = new.appendingPathExtension("xmp")
        XCTAssertEqual(try PortableMetadata.readSidecar(side).1.fields["Title"], doc.title)
        XCTAssertEqual(try PortableMetadata.readSidecar(side).1.collections, ["Vehicles"])
        doc.title = "New premium"
        try service.repository.update(doc)
        await refiling.waitUntilIdle()
        XCTAssertEqual(try PortableMetadata.readSidecar(side).1.fields["Title"], doc.title)
        doc.trashedAt = Date()
        try service.repository.update(doc)
        await refiling.waitUntilIdle()
        XCTAssertEqual(try Data(contentsOf: new), original)
    }

    func testPreviewMovesPreviousFolderAndRebuildsMissingIdempotently() async throws {
        let service = try await importer()
        let previous = base.appendingPathComponent("Former")
        try FileManager.default.createDirectory(at: previous, withIntermediateDirectories: true)
        let file = try pdf("Home.pdf")
        let doc = try await prepared(file, service)
        let renamed = previous.appendingPathComponent("Renamed.pdf")
        let original = try Data(contentsOf: file)
        try FileManager.default.moveItem(at: file, to: renamed)
        let second = try pdf("Missing.pdf", marker: "\n% Other")
        let missing = try await prepared(second, service)
        try FileManager.default.removeItem(at: second)
        let trash = try pdf("Trash.pdf", marker: "\n% Trash")
        var discarded = try await prepared(trash, service)
        discarded.trashedAt = Date()
        try service.repository.update(discarded)
        try FileManager.default.removeItem(at: trash)
        let watcher = try await scan(service, .init(storage: .sidecar))
        let refiling = try XCTUnwrap(watcher.refiling)
        refiling.preview(previous: previous)
        await refiling.waitUntilIdle()
        let plan = try XCTUnwrap(refiling.plan, "\(refiling.problems)")
        XCTAssertEqual(plan.documents.count, 2)
        XCTAssertEqual(plan.matches[doc.id]?.count, 1)
        XCTAssertEqual(plan.missing.map(\.id), [missing.id])
        XCTAssertTrue(FileManager.default.fileExists(atPath: renamed.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        refiling.apply(create: true, reread: true)
        await refiling.waitUntilIdle()
        XCTAssertTrue(refiling.problems.isEmpty, "\(refiling.problems)")
        XCTAssertTrue(refiling.summary.contains("2 queued"), refiling.summary)
        XCTAssertFalse(FileManager.default.fileExists(atPath: renamed.path))
        XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent("Legal/Renamed.pdf")), original)
        XCTAssertEqual(try MetadataRecovery.digest(output.appendingPathComponent("Legal/Missing.pdf")), missing.contentHash)
        XCTAssertTrue(try service.repository.analysis(doc.id)?.protectedFields.contains("collections") == true)
        refiling.cancel()
        watcher.configure(.init(storage: .sidecar, byCollection: false))
        refiling.preview()
        await refiling.waitUntilIdle()
        XCTAssertEqual(refiling.plan?.count, 2)
        XCTAssertEqual(refiling.plan?.missing.count, 0)
        refiling.apply(create: true, reread: false)
        await refiling.waitUntilIdle()
        XCTAssertTrue(refiling.problems.isEmpty, "\(refiling.problems)")
        XCTAssertEqual(try InboxFiles.candidates(in: output).count, 2)
        XCTAssertEqual(try InboxFiles.candidates(in: output.appendingPathComponent("Legal")).count, 0)
        refiling.preview()
        await refiling.waitUntilIdle()
        refiling.apply(create: true, reread: false)
        await refiling.waitUntilIdle()
        XCTAssertEqual(try InboxFiles.candidates(in: output).count, 2)
    }

    func testPreviewRefusesChangedFileAndConflict() async throws {
        let service = try await importer()
        let source = try pdf()
        _ = try await prepared(source, service)
        let watcher = try await scan(service, .init(storage: .database, byCollection: false))
        let refiling = try XCTUnwrap(watcher.refiling)
        watcher.configure(.init(storage: .sidecar))
        let filed = output.appendingPathComponent("Contract.pdf")
        refiling.preview()
        await refiling.waitUntilIdle()
        XCTAssertEqual(refiling.plan?.count, 1)
        let changed = Data("Other data".utf8)
        try changed.write(to: filed)
        refiling.apply(create: false, reread: false)
        await refiling.waitUntilIdle()
        XCTAssertFalse(refiling.problems.isEmpty)
        XCTAssertEqual(try Data(contentsOf: filed), changed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.appendingPathComponent("Legal/Contract.pdf").path))
    }

    func testPausedEditsSurviveReopeningAndUseNewGrouping() async throws {
        let service = try await importer()
        let file = try pdf()
        var doc = try await prepared(file, service)
        let watcher = try await scan(service)
        watcher.setPaused(true)
        doc.collections = ["Vehicles"]
        try service.repository.update(doc)
        let old = output.appendingPathComponent("Legal/Contract.pdf")
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.path))
        let reopened = InboxFolder(importer: service, defaults: defaults) { _ in }
        let refiling = try XCTUnwrap(reopened.refiling)
        XCTAssertTrue(reopened.paused)
        reopened.setPaused(false)
        for _ in 0..<100 {
            if !FileManager.default.fileExists(atPath: old.path) { break }
            try await Task.sleep(for: .milliseconds(70))
        }
        await refiling.waitUntilIdle()
        reopened.stop()
        let new = output.appendingPathComponent("Vehicles/Contract.pdf")
        XCTAssertEqual(try EmbeddedMetadata.recover(Data(contentsOf: new))?.metadata.collections, ["Vehicles"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        refiling.setAutomatic(false)
        doc.collections = ["Home"]
        try service.repository.update(doc)
        await refiling.waitUntilIdle()
        XCTAssertTrue(FileManager.default.fileExists(atPath: new.path))
        XCTAssertFalse(try XCTUnwrap(InboxFolder(importer: service, defaults: defaults) { _ in }.refiling).automatic)
    }

    func testNewlyArrivedCopyPreventsDuplicateCreationAndStaleSidecarStopsMove() async throws {
        let service = try await importer()
        let source = try pdf()
        let doc = try await prepared(source, service)
        let original = try Data(contentsOf: source)
        try FileManager.default.removeItem(at: source)
        let watcher = try await scan(service, .init(storage: .sidecar))
        let refiling = try XCTUnwrap(watcher.refiling)
        refiling.preview()
        await refiling.waitUntilIdle()
        XCTAssertEqual(refiling.plan?.missing.count, 1)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let arrived = output.appendingPathComponent("Late.pdf")
        try original.write(to: arrived)
        refiling.apply(create: true, reread: false)
        await refiling.waitUntilIdle()
        XCTAssertFalse(refiling.problems.isEmpty)
        XCTAssertEqual(try InboxFiles.candidates(in: output).count, 1)
        let side = arrived.appendingPathExtension("xmp")
        try PortableMetadata(doc, options: .init(), protected: false).packet().write(to: side)
        refiling.preview()
        await refiling.waitUntilIdle()
        var edited = doc
        edited.title = "Changed in another app"
        let data = try PortableMetadata(edited, options: .init(), protected: false).packet()
        try data.write(to: side)
        refiling.apply(create: false, reread: false)
        await refiling.waitUntilIdle()
        XCTAssertFalse(refiling.problems.isEmpty)
        XCTAssertEqual(try Data(contentsOf: side), data)
        XCTAssertTrue(FileManager.default.fileExists(atPath: arrived.path))
    }
}
