import Foundation

/// One ordered, complete metadata page for the current local archive.
/// Tokens are opaque. The future CloudKit adapter must serialize its own zone feeds.
struct IncomingMetadataPage: Sendable {
    let previousToken: String
    let nextToken: String
    let records: [SyncMetadata]
}

protocol IncomingMetadataTransport: Sendable {
    func fetch(after token: String) async throws -> IncomingMetadataPage?
}

@MainActor final class LocalSyncReceiver {
    private let repository: ArchiveRepository
    private let transport: any IncomingMetadataTransport
    private var receiving = false
    init(repository: ArchiveRepository, transport: any IncomingMetadataTransport) {
        self.repository = repository; self.transport = transport
    }
    func receivePage() async throws {
        guard !receiving else { return }
        receiving = true
        defer { receiving = false }
        let token = try repository.incomingSyncToken()
        if let page = try await transport.fetch(after: token) {
            try repository.applyIncomingPage(page)
        }
    }
}

struct StoredSyncConflict: Identifiable, Sendable {
    let id: UUID
    let recordKey: String
    let conflict: SyncConflict
    let status: String
}

enum SyncConflictChoice { case local, server }

enum SyncRecoveryError: LocalizedError {
    case stalePage, invalidPayload, unsupportedRecord, staleConflict
    var errorDescription: String? {
        switch self {
        case .stalePage: "Sync progress changed. Fetch the next page again."
        case .invalidPayload: "Sync metadata failed validation. No changes from this page were saved."
        case .unsupportedRecord: "This sync record requires archive or collection support that is not enabled yet."
        case .staleConflict: "This conflict changed. Reload its current values before resolving it."
        }
    }
}

extension LocalFields {
    // Keep the user's spelling in the payload. Empty text means explicit removal.
    static func decode(_ key: String, _ field: SyncField) throws -> (String, String)? {
        let name = String(key.dropFirst(cloudPrefix.count))
        guard field.manual, name == normalized(name), !name.isEmpty, name.utf8.count <= 384,
              case .text(let raw) = field.value else { throw SyncRecoveryError.invalidPayload }
        if raw.isEmpty { return nil }
        guard let separator = raw.firstIndex(of: "\n") else { throw SyncRecoveryError.invalidPayload }
        let label = String(raw[..<separator]), value = String(raw[raw.index(after: separator)...])
        guard valid(label, value), normalized(label) == name else { throw SyncRecoveryError.invalidPayload }
        return (label, value)
    }
}
