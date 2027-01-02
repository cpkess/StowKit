import SwiftUI

struct CloudSettingsView: View {
    @Bindable var library: LibraryStore
    @State private var confirmEnable = false
    var body: some View {
        Section("Sync this library") {
            Label(library.cloudStatus, systemImage: library.cloudHasError ? "icloud.slash" : "icloud")
                .foregroundStyle(library.cloudHasError ? .orange : .secondary)
            if library.isRestoredCopy {
                Text("Return to the main library to use iCloud.").font(.caption)
            } else if CloudSetup.containerID == nil {
                Text("This build stores your archive on this Mac. You can still choose a scan folder in iCloud Drive under Scan Folder & Mail.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                if library.cloudEnabled {
                    HStack {
                        Button("Sync Now") { library.syncNow() }
                        if !library.isSharedArchive {
                            Button("Pause iCloud") { Task { await library.pauseCloud() } }
                            Button("Household Sharing…") { Task { await library.showHouseholdSharing() } }
                        }
                    }
                    if library.cloudReadOnly { Text("You have read-only access to this household.").font(.caption) }
                } else {
                    if let note = library.archiveNote, note != library.cloudStatus { Text(note).font(.caption).foregroundStyle(.secondary) }
                    Button("Keep Archive in iCloud…") { confirmEnable = true }
                        .disabled(!library.isReady || library.isLoading || library.cloudBusy)
                }
            }
            Text("iCloud keeps documents, details and searchable text up to date across your Macs. Deleting a document deletes it everywhere. You can use a scan folder in iCloud Drive without syncing the library.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .confirmationDialog("Keep your archive in iCloud?", isPresented: $confirmEnable, titleVisibility: .visible) {
            Button("Enable Archive Sync") { Task { await library.connectCloud() } }
        } message: {
            Text("StowKit will check for an existing archive, then sync originals, details and extracted text. Household sharing requires a separate invitation.")
        }
        if !library.cloudConflicts.isEmpty {
            Section("Changes to Review") {
                ForEach(library.cloudConflicts) { stored in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(library.cloudConflictTitle(stored.recordKey)).font(.headline)
                        Text(stored.conflict.field.replacingOccurrences(of: LocalFields.cloudPrefix, with: "Custom field · ").capitalized).font(.subheadline)
                        Text("On this Mac: \(display(stored.conflict.local.value))").textSelection(.enabled)
                        Text("From iCloud: \(display(stored.conflict.server.value))").textSelection(.enabled)
                        HStack {
                            Button("Keep This Mac’s Value") { library.resolveConflict(stored.id, choice: .local) }
                            Button("Use iCloud Value") { library.resolveConflict(stored.id, choice: .server) }
                        }.disabled(library.cloudReadOnly || library.cloudAccessSuspended)
                    }.padding(.vertical, 4)
                }
            }
        }
    }
    private func display(_ value: SyncValue) -> String {
        switch value {
        case .text(let text): text.isEmpty ? "(empty)" : text
        case .date(let date): date.formatted()
        case .flag(let flag): flag ? "Yes" : "No"
        case .integer(let number): String(number)
        case .null: "None"
        }
    }
}
