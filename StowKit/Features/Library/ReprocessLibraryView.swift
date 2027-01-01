import SwiftUI
import AppKit

struct ReprocessLibraryView: View {
    let inbox: InboxFolder
    @Bindable var refiling: LibraryRefiling
    let allowed: Bool
    @State private var previous: URL?
    @State private var create = false
    @State private var reread = false

    var body: some View {
        Section("Library updates") {
            Toggle("Keep processed files in sync with edits", isOn: Binding(
                get: { refiling.automatic }, set: { refiling.setAutomatic($0) }))
                .disabled(!allowed || refiling.blocked)
            Text("Moves matching files when their collection changes and updates saved metadata. Pausing imports also pauses automatic updates. Files stay in Finder if you use Trash.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Reprocess Library…") {
                    previous = nil
                    create = false
                    reread = false
                    refiling.preview()
                }.disabled(!allowed || refiling.blocked || inbox.scanning || inbox.processedFolder == nil)
                if refiling.busy { ProgressView().controlSize(.small) }
                Text(refiling.busy ? refiling.progress : refiling.summary)
                    .font(.callout).foregroundStyle(.secondary).lineLimit(2)
            }
            if !refiling.problems.isEmpty { issues }
        }
        .sheet(isPresented: $refiling.reviewing, onDismiss: { refiling.cancel(); refiling.resume() }) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Reprocess Library").font(.title2.bold())
                if let output = inbox.processedFolder {
                    Label(output.path, systemImage: "folder").font(.callout).lineLimit(2).truncationMode(.middle)
                }
                if refiling.busy {
                    Spacer()
                    ProgressView().frame(maxWidth: .infinity)
                    Text(refiling.progress).frame(maxWidth: .infinity).lineLimit(2)
                    Spacer()
                } else if let plan = refiling.plan {
                    preview(plan)
                } else {
                    Text(refiling.summary)
                    if !refiling.problems.isEmpty { issues }
                    Spacer()
                }
                Divider()
                HStack {
                    Button(refiling.busy ? "Stop" : refiling.plan == nil ? "Done" : "Cancel") { refiling.cancel() }
                        .keyboardShortcut(.cancelAction)
                    Spacer()
                    if !refiling.busy, let plan = refiling.plan {
                        Button("Apply Changes") { refiling.apply(create: create, reread: reread) }
                            .buttonStyle(.borderedProminent)
                            .disabled(!allowed || plan.documents.isEmpty || (plan.count == 0 && !create && !reread))
                    }
                }
            }.padding(22).frame(width: 580, height: 610).interactiveDismissDisabled(refiling.busy)
        }
    }

    private var issues: some View {
        DisclosureGroup(refiling.problems.count == 1 ? "1 item needs attention" : "\(refiling.problems.count) items need attention") {
            ScrollView {
                VStack(alignment: .leading) {
                    ForEach(Array(refiling.problems.enumerated()), id: \.offset) { _, issue in
                        Text(issue).font(.caption).textSelection(.enabled)
                    }
                }
            }.frame(maxHeight: 96)
        }
    }

    @ViewBuilder private func preview(_ plan: ProcessedFiles.Plan) -> some View {
        let missing = plan.missing.count
        let total = plan.documents.count
        let matched = plan.count
        Text("\(total) \(total == 1 ? "document" : "documents") outside Trash · \(matched) \(matched == 1 ? "match" : "matches") · \(missing) missing")
            .font(.headline)
        HStack {
            Button(previous == nil ? "Include Previous Folder…" : "Change Previous Folder…") {
                let panel = NSOpenPanel()
                panel.canChooseFiles = false
                panel.canChooseDirectories = true
                panel.message = "Choose a previous processed folder. Matching files will move to the current destination when you apply changes."
                if panel.runModal() == .OK, let url = panel.url {
                    previous = url
                    create = false
                    refiling.preview(previous: url)
                }
            }
            if plan.incomplete {
                Button("Check Again") { create = false; refiling.preview(previous: previous) }
            }
            if let previous {
                Text(previous.lastPathComponent).lineLimit(1).help(previous.path)
                Button("Remove") { self.previous = nil; create = false; refiling.preview() }
            }
        }
        List {
            ForEach(Array(plan.issues.enumerated()), id: \.offset) { _, issue in Text(issue).foregroundStyle(.orange) }
            ForEach(plan.documents) { doc in
                if let matches = plan.matches[doc.id] {
                    ForEach(matches, id: \.url) { match in
                        let dest = plan.destination(match, for: doc)
                        let move = dest.standardizedFileURL != match.url.standardizedFileURL
                        VStack(alignment: .leading, spacing: 2) {
                            Text(match.url.lastPathComponent).lineLimit(1)
                            Text(move ? "\(match.url.deletingLastPathComponent().lastPathComponent) → \(dest.deletingLastPathComponent().lastPathComponent)" : "Already in place")
                                .foregroundStyle(.secondary).font(.caption)
                        }.help("\(match.url.path)\n→ \(dest.path)")
                    }
                } else {
                    Label(doc.originalFilename, systemImage: create ? "doc.badge.plus" : "minus.circle")
                        .lineLimit(1).foregroundStyle(.secondary)
                }
            }
        }
        if missing > 0 {
            Toggle(missing == 1 ? "Create the missing copy from the archive" : "Create \(missing) missing copies from archive originals", isOn: $create).disabled(plan.incomplete)
            Text(plan.incomplete ? "Resolve skipped items and check again before creating copies." :
                 "Check old folders first. This can download originals and use additional storage.")
                .font(.caption).foregroundStyle(.secondary)
        }
        Toggle("Also reread every document and refresh suggestions", isOn: $reread)
        Text(reread ? "Reading runs in the background and rebuilds searchable text. Manual edits are protected. Keep sync on to apply later suggestions." :
                "Uses saved details and current grouping. No text recognition or new suggestions.")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        Text("Matching files move with their sidecars. Name conflicts get a suffix. Anyone with destination access can see filed documents and saved details.")
            .font(.caption).fixedSize(horizontal: false, vertical: true)
    }
}
