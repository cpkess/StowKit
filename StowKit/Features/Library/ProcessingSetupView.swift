import SwiftUI
import ServiceManagement
import FoundationModels

/// Quick setup shares the folder controls with Settings.
struct ProcessingSetupView: View {
    @Bindable var library: LibraryStore
    @Environment(\.openSettings) private var openSettings
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Image(systemName: "folder.badge.plus").font(.system(size: 32))
                    .symbolRenderingMode(.hierarchical).foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Automatic imports").font(.title2.bold())
                    Text("This Mac reads your scans and makes them searchable.")
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }.padding(22)
            Divider()
            Form {
                InboxFolderSettingsView(library: library, setup: true)
                if library.inboxFolderURL != nil {
                    Section("After import") {
                        Button("Processed Files Settings…") {
                            library.settingsNavigation.open(.processed)
                            dismiss()
                            openSettings()
                        }
                        Text("Change the destination, folder layout and file names, or reorganize older documents.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                ProcessingOptions()
            }.formStyle(.grouped)
            Divider()
            HStack {
                Label(library.archiveTitle, systemImage: library.cloudEnabled ? "icloud" : "internaldrive")
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }.padding(16)
        }.frame(width: 580, height: 590)
    }
}

struct ProcessingOptions: View {
    @State private var service = SMAppService.mainApp.status
    @State private var loginError: String?
    var body: some View {
        Section("Startup") {
            Toggle("Open StowKit at login", isOn: Binding(
                get: { service == .enabled || service == .requiresApproval },
                set: setLogin))
            if service == .requiresApproval {
                Button("Approve in Login Items…") { SMAppService.openSystemSettingsLoginItems() }
            }
            if let loginError { Text(loginError).font(.caption).foregroundStyle(.orange) }
            Text("Imports continue when you close the window. They pause when this Mac sleeps or you quit StowKit.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            service = SMAppService.mainApp.status
        }
    }

    private func setLogin(_ enabled: Bool) {
        loginError = nil
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
        } catch {
            loginError = "Couldn’t change Login Items. \(error.localizedDescription)"
        }
        service = SMAppService.mainApp.status
    }
}

struct IntelligenceAvailability: View {
    @State private var intelligence = IntelligenceStatus.current
    var body: some View {
        Group {
            LabeledContent {
                Text(intelligence.label).foregroundStyle(.secondary)
            } label: {
                Label("Apple Intelligence", systemImage: "sparkles")
            }
            Text(intelligence.detail).font(.caption).foregroundStyle(.secondary)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            intelligence = .current
        }
    }
}

struct IntelligenceStatus {
    let label: String
    let detail: String
    static var current: Self {
        guard #available(macOS 26.0, *) else {
            return Self(label: "Built-in rules", detail: "Apple Intelligence needs macOS 26 or later. StowKit can still read, search and file documents.")
        }
        switch SystemLanguageModel.default.availability {
        case .available:
            return Self(label: "Available", detail: "StowKit uses the on-device model to suggest titles, collections, dates and other details. Built-in rules take over if the model can’t help.")
        case .unavailable(.appleIntelligenceNotEnabled):
            return Self(label: "Off", detail: "Turn on Apple Intelligence in System Settings to get on-device suggestions. StowKit uses built-in rules in the meantime.")
        case .unavailable(.modelNotReady):
            return Self(label: "Getting ready", detail: "Apple is preparing the on-device model. StowKit uses built-in rules until it’s ready.")
        default:
            return Self(label: "Unavailable", detail: "StowKit uses built-in rules on this Mac. Text recognition, filing and search still work without Apple Intelligence.")
        }
    }
}
