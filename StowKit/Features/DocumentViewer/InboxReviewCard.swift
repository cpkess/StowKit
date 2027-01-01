import SwiftUI

struct InboxReview {
    let position: Int
    let count: Int
    let analysis: AnalysisSnapshot?
    let document: HouseholdDocument
    let protectedFields: Set<String>
    let accept: () -> Void
    let file: (String) -> Void
    let done: () -> Void
    let next: (() -> Void)?
    let previous: (() -> Void)?
}

struct InboxReviewCard: View {
    let review: InboxReview
    let collections: [LibraryCollection]

    private var suggestion: DocumentUnderstanding? {
        guard review.analysis?.state == "complete", var result = review.analysis?.result else { return nil }
        if !collections.contains(where: { $0.name == result.collection }) { result.collection = "" }
        return result
    }
    private var waiting: Bool { ["queued", "analyzing", "waitingText"].contains(review.analysis?.state) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Label("Inbox · \(review.position) of \(review.count)", systemImage: "tray").font(.subheadline.weight(.semibold))
                Spacer()
                Button { review.previous?() } label: { Image(systemName: "chevron.left") }
                    .disabled(review.previous == nil).help("Previous (⌘[)").keyboardShortcut("[", modifiers: .command)
                Button { review.next?() } label: { Image(systemName: "chevron.right") }
                    .disabled(review.next == nil).help("Skip to Next (⌘])").keyboardShortcut("]", modifiers: .command)
            }.buttonStyle(.borderless)

            if let suggestion, !suggestion.title.isEmpty {
                let proposed = UnderstandingPolicy.reviewed(review.document, suggestion: suggestion, protected: review.protectedFields)
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text(UnderstandingInspector.certainty(suggestion.confidence)).font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        InboxChangesButton(document: review.document, proposed: proposed)
                    }
                    Text(proposed.title).font(.subheadline.weight(.medium)).lineLimit(2)
                    let added = proposed.collections.subtracting(review.document.collections)
                    if !added.isEmpty {
                        Label(added.sorted().joined(separator: ", "), systemImage: "folder").font(.caption)
                    }
                    if !suggestion.note.isEmpty {
                        Text(suggestion.note).font(.caption).foregroundStyle(.secondary)
                    }
                    Button("Use Suggestions & Next", action: review.accept)
                        .keyboardShortcut(.return, modifiers: .command)
                        .help("Apply suggestions, keep your edits, and mark reviewed (⌘↩)")
                }
            } else if waiting {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Reading the document for suggestions…").font(.caption).foregroundStyle(.secondary)
                }
            }

            HStack {
                Menu("File in…") {
                    ForEach(collections) { collection in
                        Button { review.file(collection.name) } label: {
                            Label(collection.name, systemImage: collection.symbol)
                        }
                    }
                }.fixedSize().help("Add to a collection, keep the current details, and open the next document")
                Button("Mark Reviewed & Next", action: review.done)
                    .keyboardShortcut(.return, modifiers: [.command, .option])
                    .help("Keep the details as they are, mark reviewed, and open the next document (⌥⌘↩)")
            }
        }
        .padding(14)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
    }
}

/// Show the actual changes after accounting for edited fields and the chosen collection.
struct InboxChangesButton: View {
    let document: HouseholdDocument
    let proposed: HouseholdDocument
    @State private var showingChanges = false

    var body: some View {
        Button("Changes") { showingChanges = true }
            .buttonStyle(.link).font(.caption)
            .accessibilityLabel("Review changes to \(document.title)")
            .popover(isPresented: $showingChanges) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Proposed changes").font(.headline)
                        if document.title != proposed.title { LabeledContent("Title", value: proposed.title) }
                        if document.correspondent != proposed.correspondent { LabeledContent("From", value: proposed.correspondent) }
                        if document.documentType != proposed.documentType { LabeledContent("Type", value: proposed.documentType) }
                        if document.collections != proposed.collections {
                            LabeledContent("Add to", value: proposed.collections.subtracting(document.collections).sorted().joined(separator: ", "))
                        }
                        if document.tags != proposed.tags { LabeledContent("Tags", value: proposed.tags) }
                        if document.entities != proposed.entities { LabeledContent("People & things", value: proposed.entities) }
                        if document.amount != proposed.amount { LabeledContent("Amount", value: proposed.amount) }
                        if document.documentDate != proposed.documentDate {
                            LabeledContent("Date", value: proposed.documentDate.formatted(date: .abbreviated, time: .omitted))
                        }
                        if document.dueDate != proposed.dueDate, let due = proposed.dueDate {
                            LabeledContent("Due", value: due.formatted(date: .abbreviated, time: .omitted))
                        }
                        if document.expiresAt != proposed.expiresAt, let expires = proposed.expiresAt {
                            LabeledContent("Expires", value: expires.formatted(date: .abbreviated, time: .omitted))
                        }
                        if document.summary != proposed.summary { LabeledContent("Summary", value: proposed.summary) }
                        Text("Marks this document reviewed and keeps your edits.").font(.caption).foregroundStyle(.secondary)
                    }.padding(16)
                }.frame(width: 340).frame(maxHeight: 360)
            }
    }
}
