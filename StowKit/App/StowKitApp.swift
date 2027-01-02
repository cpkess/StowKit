import SwiftUI
import AppKit

@main
struct StowKitApp: App {
    @NSApplicationDelegateAdaptor(StowKitAppDelegate.self) private var appDelegate
    private var library: LibraryStore { appDelegate.library }
    @FocusedValue(\.focusSettingsSearch) private var focusSettingsSearch
    @FocusedValue(\.repeatSettingsCategory) private var repeatSettingsCategory
    @State private var updater = Updater()
    /// The library, unless a Debug build was asked for the OCR probe instead.
    @ViewBuilder private var main: some View {
#if DEBUG
        if OCRDiagnostic.isRequested { Color.clear.task { OCRDiagnostic.run(root: CloudSetup.activeRoot) } }
        else { LibraryView(library: library) }
#else
        LibraryView(library: library)
#endif
    }
    var body: some Scene {
        Window("StowKit", id: "library") {
            Group {
#if STOWKIT_LIVE_VERIFICATION
                Color.clear.task { await CloudLiveVerification.run() }
#elseif STOWKIT_ARCHIVE_MAINTENANCE
                Color.clear.task { await ArchiveMaintenance.run() }
#else
                if NSClassFromString("XCTestCase") != nil { Color.clear }
                else { main }
#endif
            }
                .id(library.storage.root)
                .frame(minWidth: 1000, minHeight: 650)
        }
        .defaultSize(width: 1320, height: 850)
        .commands {
            if updater.isAvailable {
                CommandGroup(after: .appInfo) {
                    Button("Check for Updates…") { updater.checkForUpdates() }.disabled(!updater.canCheck)
                }
            }
            CommandGroup(after: .toolbar) {
                if let repeatSettingsCategory {
                    Button("Repeat Settings Category", action: repeatSettingsCategory)
                        .keyboardShortcut("l", modifiers: [.command, .shift])
                }
            }
            CommandGroup(after: .newItem) {
                Button("Overview") { NotificationCenter.default.post(name: .stowKitHome, object: nil) }
                    .keyboardShortcut("h", modifiers: [.command, .shift])
                Button("Search Everywhere") {
                    NotificationCenter.default.post(name: .stowKitGlobalSearch, object: nil)
                }.keyboardShortcut("f", modifiers: [.command, .shift])
                Button(focusSettingsSearch == nil ? "Search Current View" : "Search Settings") {
                    if let focusSettingsSearch { focusSettingsSearch(); return }
                    NotificationCenter.default.post(name: .stowKitSearch, object: nil)
                }.keyboardShortcut("f")
                Divider()
                Button("Read Text Again") { library.readTextAgain() }
                    .keyboardShortcut("r", modifiers: [.command, .option])
                    .disabled(!library.isReady || library.selectedIDs.isEmpty)
                Button("Reread with Vision Model…") {
                    let alert = NSAlert()
                    alert.messageText = "Reread selected documents with the vision model?"
                    alert.informativeText = "This rebuilds saved text and sends every page image of the selected documents to the server in Settings → Reading & AI. Check model transcriptions against the originals. Documents already being read are skipped."
                    alert.addButton(withTitle: "Reread")
                    alert.addButton(withTitle: "Cancel")
                    if alert.runModal() == .alertFirstButtonReturn { library.rereadWithVisionModel() }
                }.disabled(!library.canReceiveFiles || library.selectedIDs.isEmpty || library.readerSettings?.allowsImages != true)
                Button("Suggest with Configured Model") { library.useModelForSelection() }
                    .disabled(!library.canReceiveFiles || library.selectedIDs.isEmpty || library.readerSettings?.config.enabled != true)
                Button("Organize PDF Pages…") { library.showPDFWorkspace = true }
                    .disabled(!library.canReceiveFiles || library.selectedIDs.isEmpty)
                Button("Find Similar Documents…") { library.showSimilar = true }
                    .disabled(!library.isReady || library.textSearchService == nil)
                Button("Organize Inbox…") { library.showInbox(); library.showOrganizeInbox = true }
                    .keyboardShortcut("i", modifiers: [.command, .shift]).disabled(!library.canReceiveFiles || library.inboxCount == 0)
                Button("Import from paperless-ngx…") { library.importPaperless() }
                    .disabled(!library.canReceiveFiles || library.paperlessProgress != nil)
                Button("Backup & Restore…") { library.showBackups = true }
                    .disabled(library.isLoading || library.cloudAccessSuspended)
                Button("Export Archive…") { library.exportArchive() }
                    .keyboardShortcut("e", modifiers: [.command, .shift]).disabled(!library.isReady || library.exportProgress != nil)
                Button("Sync Now") { library.syncNow() }.disabled(!library.cloudEnabled)
            }
        }
        MenuBarExtra("StowKit", systemImage: "tray.and.arrow.down",
                     isInserted: .constant(library.inboxFolderURL != nil)) {
            IntakeMenu(library: library)
        }
        Settings {
            LibrarySettingsView(library: library, updater: updater)
                .id(library.storage.root)
        }
    }
}

extension Notification.Name {
    static let stowKitSearch = Notification.Name("StowKit.search")
    static let stowKitGlobalSearch = Notification.Name("StowKit.globalSearch")
    static let stowKitHome = Notification.Name("StowKit.home")
}

private struct IntakeMenu: View {
    @Bindable var library: LibraryStore
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button("Open StowKit") {
            openWindow(id: "library")
            NSApp.activate(ignoringOtherApps: true)
        }
        if let folder = library.inboxFolder {
            Text(!library.canReceiveFiles ? "Waiting for archive access" : folder.paused ? "Imports paused" : folder.status)
            Button("Open Scan Folder", action: library.openInboxFolder)
            Button("Check Now", action: library.checkInboxFolder)
                .disabled(!library.canReceiveFiles || folder.paused || folder.scanning)
            Button(folder.paused ? "Resume Imports" : "Pause Imports") { folder.setPaused(!folder.paused) }
                .disabled(!library.canReceiveFiles)
        }
        Divider()
        Button("Quit StowKit") { NSApp.terminate(nil) }
    }
}
