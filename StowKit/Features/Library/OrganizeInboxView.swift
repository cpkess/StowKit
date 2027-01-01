import SwiftUI

/// This sheet only previews existing suggestions. Rerunning analysis can also run filing
/// rules and save changes, so that action stays outside the batch review.
struct OrganizeInboxView: View {
    @Bindable var library: LibraryStore
    @Environment(\.dismiss) private var dismiss
    /// A decision belongs to the exact version shown. Work finishing in the background
    /// must never check a new row or substitute different details under a checked row.
    private struct Choice {
        let item: InboxBatchItem
        let collection: String
        let selected: Bool
    }
    @State private var choices: [UUID: Choice] = [:]

    private var items: [InboxBatchItem] { library.organizeItems }
    private func choice(_ item: InboxBatchItem) -> Choice {
        if let choice = choices[item.id], choice.item == item { return choice }
        return Choice(item: item, collection: item.suggestedCollection, selected: false)
    }
    private func proposed(_ item: InboxBatchItem) -> HouseholdDocument {
        var suggestion = item.suggestion ?? DocumentUnderstanding()
        suggestion.collection = choice(item).collection
        return UnderstandingPolicy.reviewed(item.document, suggestion: suggestion, protected: item.protectedFields)
    }
    private func canReview(_ item: InboxBatchItem) -> Bool {
        !item.working && item.state != "readFailed" && (!choice(item).collection.isEmpty || item.suggestion != nil)
    }
    private var ready: [InboxBatchItem] { items.filter { choice($0).selected && canReview($0) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Organize Inbox").font(.title2.weight(.semibold))
            Text("Choose the documents to file together. Scans, uncertain suggestions, and documents you edited start unchecked.")
                .font(.callout).foregroundStyle(.secondary)
            Table(items) {
                TableColumn("") { item in
                    Toggle("Review \(item.document.title)", isOn: Binding(get: { choice(item).selected },
                        set: { choices[item.id] = Choice(item: item, collection: choice(item).collection, selected: $0) }))
                        .labelsHidden().toggleStyle(.checkbox).disabled(!canReview(item))
                }.width(24)
                TableColumn("Document") { item in
                    let preview = proposed(item)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(preview.title).lineLimit(1)
                        if preview.title != item.document.title {
                            Text(item.document.title).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        } else if !preview.correspondent.isEmpty {
                            Text(preview.correspondent).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                }
                TableColumn("Add to collection") { item in
                    if item.working {
                        HStack(spacing: 5) { ProgressView().controlSize(.mini); Text("Reading…").foregroundStyle(.secondary) }
                    } else if item.state == "readFailed" {
                        Text("Retry in Inbox").foregroundStyle(.secondary)
                    } else if item.protectedFields.contains("collections") {
                        Text("Keep your choices").foregroundStyle(.secondary)
                    } else {
                        Picker("Collection for \(item.document.title)", selection: Binding(get: { choice(item).collection }, set: { name in
                            let keepChecked = choice(item).selected && (!name.isEmpty || item.suggestion != nil)
                            choices[item.id] = Choice(item: item, collection: name, selected: keepChecked)
                        })) {
                            Text("No addition").tag("")
                            ForEach(library.collections) { Text($0.name).tag($0.name) }
                        }.labelsHidden()
                    }
                }.width(min: 130, ideal: 150)
                TableColumn("Suggestion") { item in
                    if let suggestion = item.suggestion {
                        Text(UnderstandingInspector.certainty(suggestion.confidence)).foregroundStyle(.secondary)
                            .help(suggestion.note)
                    } else if !item.working {
                        Text(item.state == "readFailed" ? "Text unavailable" : "No suggestion").foregroundStyle(.secondary)
                    }
                }.width(min: 130, ideal: 160)
                TableColumn("") { item in
                    if canReview(item) { InboxChangesButton(document: item.document, proposed: proposed(item)) }
                }.width(65)
            }
            .overlay { if items.isEmpty { ContentUnavailableView("Inbox Is Empty", systemImage: "tray") } }
            HStack {
                Text("StowKit saves the changes shown and marks each checked document as reviewed. Your edits are kept.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Apply to \(ready.count) \(ready.count == 1 ? "Document" : "Documents")") {
                    library.applyOrganize(ready.map { ($0, choice($0).collection) })
                    dismiss()
                }
                .keyboardShortcut(.defaultAction).disabled(ready.isEmpty)
            }
        }
        .padding(20).frame(minWidth: 760, minHeight: 480)
        .onAppear {
            library.refreshOrganizeItems()
            choices = Dictionary(uniqueKeysWithValues: items.filter(\.canPreselect).map {
                ($0.id, Choice(item: $0, collection: $0.suggestedCollection, selected: true))
            })
            library.isOrganizingInbox = true
        }
        .onDisappear { library.isOrganizingInbox = false }
    }
}
