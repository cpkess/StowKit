import SwiftUI

struct FilingRulesView: View {
    @Bindable var library: LibraryStore
    @State private var learning = false
    @State private var editing: FilingRule?
    @State private var selection: FilingRule.ID?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Use rules to sort documents after StowKit reads them. Rules take priority over AI suggestions and keep your manual edits.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            List(selection: $selection) {
                ForEach(library.filingRules) { rule in
                    HStack(alignment: .top) {
                        Toggle("", isOn: Binding(get: { rule.enabled }, set: { enabled in
                            var changed = rule; changed.enabled = enabled; library.saveRule(changed)
                        })).labelsHidden().toggleStyle(.checkbox).accessibilityLabel("Enable \(rule.name.isEmpty ? "Untitled Rule" : rule.name)")
                        VStack(alignment: .leading, spacing: 2) {
                            Text(rule.name.isEmpty ? "Untitled Rule" : rule.name).font(.headline)
                            Text(Self.summary(rule)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                    .padding(.vertical, 2).tag(rule.id)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { editing = rule }
                    .contextMenu {
                        Button("Edit…") { editing = rule }
                        Button("Delete", role: .destructive) { library.deleteRule(rule.id) }
                    }
                }
                .onMove { library.moveRules(from: $0, to: $1) }
            }
            .frame(minHeight: 220)
            .overlay {
                if library.filingRules.isEmpty {
                    ContentUnavailableView("No Rules", systemImage: "line.3.horizontal.decrease.circle",
                        description: Text("Add a rule such as “sender contains Electric Company → Home”."))
                }
            }
            HStack {
                Button { editing = FilingRule() } label: { Image(systemName: "plus") }.help("Add Rule")
                Button { if let id = selection { library.deleteRule(id) } } label: { Image(systemName: "minus") }
                    .help("Delete Rule").disabled(selection == nil)
                Button("Edit…") { editing = library.filingRules.first { $0.id == selection } }.disabled(selection == nil)
                Spacer()
                Button("Learn from Filing…") { learning = true }.disabled(!library.canReceiveFiles)
                Button("Apply to Existing Documents") { library.applyRulesToAll() }
                    .disabled(library.filingRules.allSatisfy { !$0.enabled } || !library.isReady)
            }
            if !library.rulesMessage.isEmpty { Text(library.rulesMessage).font(.caption).foregroundStyle(.secondary) }
        }
        .padding(20)
        .sheet(isPresented: $learning) { FilingIdeasView(library: library) }
        .sheet(item: $editing) { rule in
            FilingRuleEditor(rule: rule, collections: library.collections.map(\.name)) { library.saveRule($0) }
        }
    }

    static func summary(_ rule: FilingRule) -> String {
        var actions: [String] = []
        if !rule.collection.isEmpty { actions.append("file in \(rule.collection)") }
        if !rule.tagList.isEmpty { actions.append("tag \(rule.tagList.joined(separator: ", "))") }
        if !rule.sender.isEmpty { actions.append("sender \(rule.sender)") }
        if rule.markReviewed { actions.append("mark reviewed") }
        var condition = "\(rule.field.label) \(rule.algorithm.label) “\(rule.terms)”"
        if let type = rule.requiredType { condition += " and type is “\(type)”" }
        return actions.isEmpty ? condition : "\(condition) → \(actions.joined(separator: ", "))"
    }
}

private struct FilingRuleEditor: View {
    @State var rule: FilingRule
    let collections: [String]
    let save: (FilingRule) -> Void
    @Environment(\.dismiss) private var dismiss

    private var patternError: String? {
        guard rule.algorithm == .pattern, !rule.terms.isEmpty else { return nil }
        return (try? NSRegularExpression(pattern: rule.terms)) == nil ? "This isn’t a valid regular expression." : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(rule.name.isEmpty ? "New Rule" : rule.name).font(.title2.weight(.semibold))
            Form {
                TextField("Name", text: $rule.name, prompt: Text("NovoCare forms"))
                Section("When") {
                    Picker("Look in", selection: $rule.field) {
                        ForEach(FilingRule.Field.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    Picker("Match", selection: $rule.algorithm) {
                        ForEach(FilingRule.Algorithm.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    TextField("Words", text: $rule.terms, prompt: Text(rule.algorithm == .pattern ? "invoice\\s+#\\d+" : "novocare novo nordisk"))
                    TextField("Exact document type", text: Binding(get: { rule.requiredType ?? "" }, set: {
                        let value = $0.trimmingCharacters(in: .whitespacesAndNewlines)
                        rule.requiredType = value.isEmpty ? nil : $0
                    }), prompt: Text("Any type"))
                    if let patternError { Text(patternError).font(.caption).foregroundStyle(.orange) }
                    Text("Matching ignores case and accents. Words match whole words only.").font(.caption).foregroundStyle(.secondary)
                }
                Section("Then") {
                    Picker("Add to collection", selection: $rule.collection) {
                        Text("None").tag("")
                        ForEach(collections, id: \.self) { Text($0).tag($0) }
                    }
                    TextField("Add tags", text: $rule.tags, prompt: Text("insurance, medical"))
                    TextField("Set sender", text: $rule.sender, prompt: Text("Novo Nordisk"))
                    Toggle("Mark reviewed, so it leaves Inbox", isOn: $rule.markReviewed)
                }
            }.formStyle(.grouped)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { save(rule); dismiss() }.keyboardShortcut(.defaultAction)
                    .disabled(rule.terms.trimmingCharacters(in: .whitespaces).isEmpty || !rule.hasAction || patternError != nil)
            }
        }.padding(20).frame(width: 520, height: 560)
    }
}

private struct FilingIdeasView: View {
    let library: LibraryStore
    @Environment(\.dismiss) private var dismiss
    @State private var history = false
    @State private var ideas: [FilingIdea] = []
    @State private var message = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Learn from filing").font(.title2.bold())
            Text("Three consistent collection choices for the same sender and type can suggest a rule. This check runs on this Mac. Creating a rule leaves existing documents unchanged.")
                .fixedSize(horizontal: false, vertical: true)
            Toggle("Include reviewed documents with saved collection choices", isOn: $history)
                .onChange(of: history) { _, _ in refresh() }
            List(ideas) { idea in
                VStack(alignment: .leading, spacing: 6) {
                    Text(FilingRulesView.summary(idea.rule)).font(.headline)
                    Text("\(idea.examples.count) examples · \(idea.matches) matching documents in this library")
                        .foregroundStyle(.secondary)
                    DisclosureGroup("Review examples") {
                        ForEach(idea.examples) { doc in
                            Text(doc.title + " · " + doc.originalFilename).font(.caption).textSelection(.enabled)
                        }
                    }
                    HStack {
                        Button("Create Rule") { decide(idea, true) }
                        Button("Dismiss") { decide(idea, false) }
                        Spacer()
                        Text("Doesn’t mark reviewed").font(.caption).foregroundStyle(.secondary)
                    }.buttonStyle(.bordered)
                }.padding(.vertical, 6)
            }.overlay {
                if ideas.isEmpty {
                    ContentUnavailableView("No suggestions", systemImage: "folder.badge.questionmark",
                        description: Text("Mixed collection choices and existing exact sender rules are skipped."))
                }
            }
            HStack {
                Text(message).font(.callout)
                Spacer()
                Button("Check Again") { refresh() }
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.padding(20).frame(width: 590, height: 480).onAppear { refresh() }
    }

    private func refresh() {
        message = ""
        do { ideas = try library.filingIdeas(includeHistory: history) }
        catch { ideas = []; message = error.localizedDescription }
    }

    private func decide(_ idea: FilingIdea, _ approve: Bool) {
        do {
            try library.decideIdea(idea, approve: approve, includeHistory: history)
            refresh()
            if message.isEmpty { message = library.rulesMessage }
        } catch { refresh(); message = "Couldn’t save this choice. Check the updated list." }
    }
}
