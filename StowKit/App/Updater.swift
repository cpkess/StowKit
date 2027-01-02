import Foundation
import Observation
import Sparkle

/// Sparkle uses a dedicated feed for betas and the latest GitHub release for stable builds. Only signed builds carry a
/// feed and key (Config/StowKitCloud-Info.plist), so an ad-hoc contributor build never tries to
/// replace itself with an official one.
@MainActor @Observable final class Updater {
    static var isConfigured: Bool {
#if STOWKIT_LIVE_VERIFICATION || STOWKIT_ARCHIVE_MAINTENANCE
        false
#else
        Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil && Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") != nil
            && NSClassFromString("XCTestCase") == nil
#endif
    }
    static func channel(for feed: String?) -> String {
        switch feed {
        case "https://raw.githubusercontent.com/cpkess/StowKit/main/docs/updates/beta.xml": "Beta"
        case "https://github.com/cpkess/StowKit/releases/latest/download/appcast.xml": "Stable"
        default: "Custom"
        }
    }
    var channel: String { Self.channel(for: Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String) }
    private(set) var canCheck = false
    private var checks = false
    private var downloads = false
    @ObservationIgnored private var settingsObservations: [NSKeyValueObservation] = []

    private func refreshPreferences() {
        checks = controller?.updater.automaticallyChecksForUpdates ?? false
        downloads = controller?.updater.automaticallyDownloadsUpdates ?? false
    }
    @ObservationIgnored private let controller: SPUStandardUpdaterController?
    @ObservationIgnored private var observation: NSKeyValueObservation?

    init() {
        controller = Self.isConfigured ? SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil) : nil
        if let updater = controller?.updater {
            refreshPreferences()
            settingsObservations = [\SPUUpdater.automaticallyChecksForUpdates, \SPUUpdater.automaticallyDownloadsUpdates].map { path in
                updater.observe(path, options: [.new]) { [weak self] _, _ in
                    Task { @MainActor in self?.refreshPreferences() }
                }
            }
        }
        observation = controller?.updater.observe(\.canCheckForUpdates, options: [.initial, .new]) { [weak self] updater, _ in
            let value = updater.canCheckForUpdates
            Task { @MainActor in self?.canCheck = value }
        }
    }
    var isAvailable: Bool { controller != nil }
    func checkForUpdates() { controller?.checkForUpdates(nil) }
    var automaticallyChecks: Bool {
        get { checks }
        set { controller?.updater.automaticallyChecksForUpdates = newValue; refreshPreferences() }
    }
    var automaticallyInstalls: Bool {
        get { downloads }
        set { controller?.updater.automaticallyDownloadsUpdates = newValue; refreshPreferences() }
    }
}
