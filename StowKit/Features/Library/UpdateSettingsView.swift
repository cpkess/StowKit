import SwiftUI
import Accessibility

struct UpdateSettingsView: View {
    @Bindable var updater: Updater
    var body: some View {
        Section("Software updates") {
            LabeledContent("Version", value: "\(Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "StowKit") · Build \(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "")")
            if updater.isAvailable {
                LabeledContent("Updates from", value: updater.channel + " releases")
                Toggle("Check for updates automatically", isOn: $updater.automaticallyChecks)
                Toggle("Download and install updates automatically", isOn: $updater.automaticallyInstalls)
                    .disabled(!updater.automaticallyChecks)
                Button("Check for Updates…") { updater.checkForUpdates() }.disabled(!updater.canCheck)
                Text("StowKit verifies the signature of every update before installing it.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("This build of StowKit doesn’t update itself. Signed releases from GitHub do.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

enum SettingsPage: String, CaseIterable, Identifiable {
    case general = "General"
    case imports = "Scan Folder & Mail"
    case reading = "Reading & AI"
    case rules = "Filing Rules"
    case processed = "Processed Files"
    case cloud = "iCloud"
    case backups = "Backup & Restore"
    case storage = "Storage & Search"

    var id: Self { self }
    var icon: String {
        switch self {
        case .general: "gearshape"
        case .imports: "tray.and.arrow.down"
        case .reading: "text.viewfinder"
        case .rules: "list.bullet.rectangle"
        case .processed: "folder"
        case .cloud: "icloud"
        case .backups: "externaldrive.badge.timemachine"
        case .storage: "internaldrive"
        }
    }

    private var keywords: String {
        switch self {
        case .general: "login startup launch start automatically software updates version beta"
        case .imports: "imports automatic inbox attachments email apple mail icloud drive scans scanner pause disconnect"
        case .reading: "read documents text recognition OCR apple intelligence suggestions model server LM Studio LMStudio Ollama Strata API key vision privacy"
        case .rules: "automatic file sort organize learn from filing corrections"
        case .processed: "processed folder group collection year file name filename rename move metadata xmp sidecar reprocess library sync edits"
        case .cloud: "sync library archive household sharing family conflicts"
        case .backups: "back up automatic schedule daily weekly restore recover library health check originals"
        case .storage: "archive library location disk space usage export rebuild search index recover metadata xmp sidecars"
        }
    }

    static func results(for query: String) -> [Self] {
        let terms = query.split(whereSeparator: \.isWhitespace)
        let phrase = terms.joined(separator: " ")
        if let exact = allCases.first(where: { $0.rawValue.localizedCaseInsensitiveCompare(phrase) == .orderedSame }) {
            return [exact]
        }
        return allCases.filter { page in
            let text = page.rawValue + " " + page.keywords
            return terms.allSatisfy { text.localizedStandardContains(String($0)) }
        }
    }
}

struct SettingsNavigation {
    var page: SettingsPage = .general
    var query = ""
    var matches: [SettingsPage] { SettingsPage.results(for: query) }

    var current: SettingsPage? {
        let results = matches
        return results.contains(page) ? page : results.first
    }

    var spokenSelection: String {
        guard let current else { return "No matching settings" }
        return current.rawValue.replacingOccurrences(of: "&", with: "and")
    }

    mutating func open(_ target: SettingsPage) {
        query = ""
        page = target
    }
}

struct LibrarySettingsView: View {
    @Bindable var library: LibraryStore
    let updater: Updater
    private enum Focus { case search, categories }
    @FocusState private var focus: Focus?
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver

    @State private var announcement: Task<Void, Never>?

    private func finishSearch(_ target: SettingsPage) {
        library.settingsNavigation.open(target)
        focus = .categories
    }

    private func repeatCategory() {
        // VoiceOver first speaks the menu shortcut and restores the focused control.
        // Let those notifications settle. Never speak a previous choice over a new one.
        announcement?.cancel()
        let selection = library.settingsNavigation.current
        announcement = Task { @MainActor in
            do { try await Task.sleep(for: .milliseconds(650)) } catch { return }
            guard !Task.isCancelled, NSWorkspace.shared.isVoiceOverEnabled,
                  library.settingsNavigation.current == selection else { return }
            var message = AttributedString(library.settingsNavigation.spokenSelection)
            message.accessibilitySpeechAnnouncementPriority = .high
            AccessibilityNotification.Announcement(message).post()
        }
    }

    var body: some View {
        let matches = library.settingsNavigation.matches
        let current = library.settingsNavigation.current
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                    TextField("Search settings", text: $library.settingsNavigation.query)
                        .textFieldStyle(.plain).focused($focus, equals: .search)
                        .accessibilityLabel("Search settings")
                        .accessibilityHint("Press Return to select a match or Escape to return to the previous category.")
                        .onSubmit { if let current { finishSearch(current) } else if voiceOver { repeatCategory() } }
                        .onExitCommand { finishSearch(library.settingsNavigation.page) }
                    if !library.settingsNavigation.query.isEmpty {
                        Button { library.settingsNavigation.query = ""; focus = .search } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).accessibilityLabel("Clear search")
                    }
                }.padding(7).background(.quaternary, in: RoundedRectangle(cornerRadius: 8)).padding(12)
                List(selection: Binding<SettingsPage?>(get: { current }, set: {
                    if let page = $0 { library.settingsNavigation.page = page }
                })) {
                    ForEach(matches) { page in
                        Label(page.rawValue, systemImage: page.icon)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(page.rawValue)
                            .padding(.vertical, 4).tag(page)
                    }
                }
                .listStyle(.sidebar)
                .focused($focus, equals: .categories)
                .accessibilityLabel("Settings categories")
                .accessibilityHint("Use the arrow keys to change categories. Press Shift Command L to repeat the category.")
            }.frame(width: 212)
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                if let current {
                    Text(current.rawValue).font(.title2.bold()).accessibilityAddTraits(.isHeader)
                        .padding(.horizontal, 20).padding(.top, 16)
                }
                ZStack {
                    // Keep unsaved server credentials in this window while switching categories.
                    if let settings = library.readerSettings {
                        ReaderSettingsView(settings: settings)
                            .opacity(current == .reading ? 1 : 0)
                            .disabled(current != .reading).accessibilityHidden(current != .reading)
                            .allowsHitTesting(current == .reading)
                    }
                    if let current {
                        detail(current)
                    } else {
                        ContentUnavailableView("No matching settings", systemImage: "magnifyingglass",
                            description: Text("Try “folder”, “updates” or “backup”."))
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }.frame(minWidth: 820, idealWidth: 860, minHeight: 540, idealHeight: 610)
        .onDisappear { announcement?.cancel() }
        .onChange(of: current) { _, _ in announcement?.cancel() }
        .onChange(of: focus) { _, _ in announcement?.cancel() }
        .onChange(of: library.settingsNavigation.query) { _, _ in announcement?.cancel() }
        .focusedSceneValue(\.focusSettingsSearch, { focus = .search })
        .focusedSceneValue(\.repeatSettingsCategory, voiceOver ? repeatCategory : nil)
    }

    @ViewBuilder private func detail(_ page: SettingsPage) -> some View {
        switch page {
        case .rules: FilingRulesView(library: library)
        case .backups: BackupView(library: library, embedded: true)
        case .reading:
            if library.readerSettings == nil { Text("Open a library to set up document reading.") }
        default:
            Form {
                switch page {
                case .general:
                    ProcessingOptions()
                    UpdateSettingsView(updater: updater)
                case .imports: InboxFolderSettingsView(library: library)
                case .processed: ProcessedFilesSettings(library: library)
                case .cloud: CloudSettingsView(library: library)
                case .storage: storage
                default: EmptyView()
                }
            }.formStyle(.grouped)
        }
    }

    @ViewBuilder private var storage: some View {
        Section("Library on this Mac") {
            LabeledContent("Documents", value: "\(library.statistics.documents)")
            ArchiveUsageView(library: library)
            Text(library.storage.root.path).font(.caption).textSelection(.enabled)
                .accessibilityLabel("Library location, \(library.storage.root.path)")
            Text("Originals stay unchanged. Opening a document gives you a copy. Items in Trash still use space.")
                .font(.caption).foregroundStyle(.secondary)
        }
        Section("Export documents") {
            Button("Export Archive…") { library.exportArchive() }.disabled(!library.isReady || library.exportProgress != nil)
            Text("Export saves readable copies of documents outside Trash. For a full copy including Trash and filing rules, use Backup & Restore.")
                .font(.caption).foregroundStyle(.secondary)
        }
        Section("Troubleshooting") {
            Button(library.isRebuildingIndex ? "Rebuilding Search Index…" : "Rebuild Search Index") { library.rebuildSearchIndex() }
                .disabled(!library.isReady || library.isRebuildingIndex)
            Text("Try this if search misses documents you know are in the library.").font(.caption).foregroundStyle(.secondary)
            RecoveryControls(library: library)
        }
    }
}

private struct RepeatSettingsKey: FocusedValueKey {
    typealias Value = () -> Void
}

private struct SettingsSearchKey: FocusedValueKey {
    typealias Value = () -> Void
}

extension FocusedValues {
    var repeatSettingsCategory: (() -> Void)? {
        get { self[RepeatSettingsKey.self] }
        set { self[RepeatSettingsKey.self] = newValue }
    }
    var focusSettingsSearch: (() -> Void)? {
        get { self[SettingsSearchKey.self] }
        set { self[SettingsSearchKey.self] = newValue }
    }
}
