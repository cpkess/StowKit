import SwiftUI

struct AdvancedSearchView: View {
    let filter: LibraryFilter
    let apply: (LibraryFilter) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var minimum = ""
    @State private var maximum = ""
    @State private var useRange = false
    @State private var from = Date()
    @State private var through = Date()
    @State private var field = ""
    @State private var value = ""
    private var problem: String? {
        let a = SearchAmount.cents(minimum), b = SearchAmount.cents(maximum)
        if (!minimum.isEmpty && a == nil) || (!maximum.isEmpty && b == nil) { return "Enter an amount like 125.50." }
        if let a, let b, a > b { return "Minimum exceeds maximum." }
        if useRange && Calendar.current.compare(from, to: through, toGranularity: .day) == .orderedDescending { return "Choose an end date on or after the start." }
        if LocalFields.normalized(field).isEmpty && !LocalFields.normalized(value).isEmpty { return "Enter the field name." }
        return nil
    }
    var body: some View {
        VStack(alignment: .leading) {
            Text("Advanced filters").font(.title2.bold())
            Form {
                Section("Amount") {
                    TextField("Minimum", text: $minimum, prompt: Text("No minimum"))
                    TextField("Maximum", text: $maximum, prompt: Text("No maximum"))
                    Text("Includes both limits. Matches US-style dollar amounts and plain numbers. No currency conversion.").font(.caption)
                }
                Section("Document date") {
                    Toggle("Use a custom date range", isOn: $useRange)
                    if useRange {
                        DatePicker("From", selection: $from, displayedComponents: .date)
                        DatePicker("Through", selection: $through, displayedComponents: .date)
                    } else if let period = filter.period, !isCustom {
                        Text("Keeping \(period.label)").font(.caption)
                    }
                }
                Section("Custom field") {
                    TextField("Field", text: $field, prompt: Text("Invoice number"))
                    TextField("Exact value", text: $value, prompt: Text("Any value"))
                }
            }.formStyle(.grouped)
            HStack {
                if let problem { Text(problem).font(.caption).foregroundStyle(.orange) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Apply Filters") {
                    var next = filter
                    next.minimumCents = SearchAmount.cents(minimum)
                    next.maximumCents = SearchAmount.cents(maximum)
                    if useRange { next.period = .range(from, through) }
                    else if isCustom { next.period = nil }
                    next.fieldName = LocalFields.normalized(field).isEmpty ? nil : field.trimmingCharacters(in: .whitespacesAndNewlines)
                    next.fieldValue = LocalFields.normalized(value).isEmpty ? nil : value.trimmingCharacters(in: .whitespacesAndNewlines)
                    apply(next)
                    dismiss()
                }.disabled(problem != nil).keyboardShortcut(.defaultAction)
            }
        }.padding(20).frame(width: 480, height: 610)
        .onAppear {
            minimum = filter.minimumCents.map(SearchAmount.label) ?? ""
            maximum = filter.maximumCents.map(SearchAmount.label) ?? ""
            field = filter.fieldName ?? ""
            value = filter.fieldValue ?? ""
            if case let .range(a,b) = filter.period { useRange = true; from = a; through = b }
        }
    }
    private var isCustom: Bool { if case .range = filter.period { return true }; return false }
}

struct DocumentFieldsView: View {
    let library: LibraryStore
    let id: UUID
    let trashed: Bool
    @State private var saved: [String: String] = [:]
    @State private var editing = false
    @State private var error = ""
    @State private var loaded = false
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Custom fields").font(.headline)
                Spacer()
                Button(saved.isEmpty ? "Add Field…" : "Edit Fields…") { editing = true }
                    .disabled(trashed || !loaded || !library.canReceiveFiles)
            }
            ForEach(saved.keys.sorted(), id: \.self) { key in
                LabeledContent(key, value: saved[key] ?? "").textSelection(.enabled)
            }
            if !error.isEmpty { Text(error).foregroundStyle(.orange) }
        }.onChange(of: library.fieldRevision, initial: true) { _, _ in
            guard !editing else { return }
            do { saved = try library.customFields(id); loaded = true }
            catch { self.error = error.localizedDescription }
        }.sheet(isPresented: $editing, onDismiss: {
            do { saved = try library.customFields(id) } catch { self.error = error.localizedDescription }
        }) {
            FieldEditor(fields: saved) { fields in
                guard try library.customFields(id) == saved else {
                    throw NSError(domain: "StowKit.Fields", code: 2, userInfo: [NSLocalizedDescriptionKey: "Fields changed elsewhere. Cancel and reopen to review the latest values."])
                }
                try library.saveCustomFields(fields, for: id)
                saved = fields
            }
        }
    }
}

private struct FieldEditor: View {
    struct Row: Identifiable {
        let id = UUID()
        var name = ""
        var value = ""
    }
    @Environment(\.dismiss) private var dismiss
    @State private var rows: [Row]
    @State private var error = ""
    let save: ([String: String]) throws -> Void
    init(fields: [String: String], save: @escaping ([String: String]) throws -> Void) {
        _rows = State(initialValue: fields.isEmpty ? [Row()] : fields.keys.sorted().map { Row(name: $0, value: fields[$0] ?? "") })
        self.save = save
    }
    private var invalid: Bool {
        Set(rows.map { LocalFields.normalized($0.name) }).count != rows.count ||
        rows.contains { LocalFields.normalized($0.name).isEmpty || LocalFields.normalized($0.value).isEmpty }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Custom fields").font(.title2.bold())
            Text("Fields are included in JSON exports and shared with anyone who can access this archive when iCloud sync is enabled. Originals stay unchanged.").fixedSize(horizontal: false, vertical: true)
            ScrollView {
                ForEach($rows) { $row in
                    let rowID = row.id
                    HStack {
                        TextField("Field name", text: $row.name)
                        TextField("Value", text: $row.value)
                        Button("Remove", systemImage: "minus.circle") { rows.removeAll { $0.id == rowID } }.labelStyle(.iconOnly)
                    }
                }
            }
            if invalid { Text("Give each field a unique name and a value.").font(.caption) }
            if !error.isEmpty { Text(error).foregroundStyle(.orange) }
            HStack {
                Button("Add Field", systemImage: "plus") { rows.append(Row()) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    do {
                        let pairs = rows.map { ($0.name.trimmingCharacters(in: .whitespacesAndNewlines), $0.value.trimmingCharacters(in: .whitespacesAndNewlines)) }
                        try save(Dictionary(uniqueKeysWithValues: pairs))
                        dismiss()
                    } catch { self.error = error.localizedDescription }
                }.keyboardShortcut(.defaultAction).disabled(invalid)
            }
        }.padding(20).frame(width: 480, height: 340)
    }
}

struct HouseholdProfilesView: View {
    let library: LibraryStore
    @Environment(\.dismiss) private var dismiss
    @State private var selection: String?
    @State private var total = 0
    @State private var docs: [HouseholdDocument] = []
    @State private var query = ""
    @State private var error = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Household profiles").font(.title2.bold())
            Text("Link records by adding a name under More Details → People & things. Separate names with commas.").font(.callout)
            HStack {
                VStack {
                    TextField("Find a profile", text: $query)
                    List(selection: $selection) {
                        ForEach(library.facets.entities.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) }, id: \.name) { item in
                            Label(item.name, systemImage: library.kind(of: item.name)?.symbol ?? "person.crop.circle").tag(item.name)
                        }
                    }
                }.frame(width: 220)
                if let selection {
                    VStack(alignment: .leading) {
                        Text(selection).font(.title3.bold())
                        Picker("Kind", selection: Binding(get: { library.kind(of: selection) ?? .other }, set: { library.setKind($0, for: selection) })) {
                            ForEach(EntityKind.allCases, id: \.self) { kind in Text(kind.label).tag(kind) }
                        }
                        Text(total > docs.count ? "Showing \(docs.count) of \(total) linked documents" : "\(total) linked · \(docs.filter(\.needsReview).count) for review").foregroundStyle(.secondary)
                        if !error.isEmpty { Text(error).foregroundStyle(.orange) }
                        List(docs) { doc in
                            Button { dismiss(); library.showDocument(doc.id) } label: {
                                VStack(alignment: .leading) {
                                    Text(doc.title).font(.headline)
                                    Text([doc.documentDate.formatted(date: .abbreviated, time: .omitted), doc.correspondent, doc.amount].filter { !$0.isEmpty }.joined(separator: " · ")).font(.caption)
                                    if let expiry = doc.expiresAt { Text("Expires \(expiry.formatted(date: .abbreviated, time: .omitted))").font(.caption) }
                                }
                            }.buttonStyle(.plain)
                        }
                        Button("Search These Documents") { dismiss(); library.showEntity(selection) }
                    }
                } else { ContentUnavailableView("Select a profile", systemImage: "person.2") }
            }
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.cancelAction) }
        }.padding(20).frame(width: 700, height: 480)
        .onAppear { selection = library.facets.entities.first?.name }
        .task(id: selection) {
            docs = []; total = 0; error = ""
            guard let selection else { return }
            do {
                let result = try await library.profileDocuments(selection)
                guard !Task.isCancelled else { return }
                docs = result.hits.map(\.document)
                total = result.total
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }
}
