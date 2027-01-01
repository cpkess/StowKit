import Foundation
import Observation

/// This setting belongs to one archive on one Mac. A different or shared archive
/// never silently inherits permission to send text or page images.
@MainActor @Observable final class ReaderSettings {
    private let defaults: UserDefaults
    private let key: String
    private(set) var config: ModelConfigurationChoice
    private(set) var status = ""
    private var requested: Set<UUID> = []
    private var requestedImages: Set<UUID> = []

    init(archive: UUID, defaults: UserDefaults) {
        self.defaults = defaults
        let key = "StowKit.reader.\(archive)"
        self.key = key
        config = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(ModelConfigurationChoice.self, from: $0) } ?? .init()
    }

    private func account(_ choice: ModelConfigurationChoice) throws -> String {
        try key + "|" + choice.endpoint("chat/completions").absoluteString
    }

    func connection(_ choice: ModelConfigurationChoice, token: String? = nil) throws -> ModelServer {
        let account = try account(choice)
        let secret = try token ?? ServerKey.get(account)
        guard !secret.contains(where: { $0.isNewline }) else { throw ServerFailure.key }
        return ModelServer(config: choice, token: secret)
    }

    func save(_ choice: ModelConfigurationChoice, token: String?) throws {
        if choice.routing != .off {
            guard !choice.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ServerFailure.model }
            _ = try connection(choice, token: token)
        }
        if let token { try ServerKey.set(token, account: account(choice)) }
        defaults.set(try JSONEncoder().encode(choice), forKey: key)
        config = choice
        requested.removeAll()
        requestedImages.removeAll()
        status = ""
    }

    var allowsImages: Bool { config.enabled && config.images }
    func requestImages(_ id: UUID) {
        guard allowsImages else { return }
        requestedImages.insert(id)
    }
    func wantsImages(_ id: UUID) -> Bool { allowsImages && requestedImages.contains(id) }
    func finishImages(_ id: UUID) { requestedImages.remove(id) }

    func force(_ ids: Set<UUID>) { requested.formUnion(ids) }
    func takeRequest(_ id: UUID) -> Bool { requested.remove(id) != nil }
    func report(_ text: String, for choice: ModelConfigurationChoice) {
        if choice == config { status = text }
    }

    func server(for choice: ModelConfigurationChoice) -> ModelServer? {
        guard choice.enabled, choice == config else { return nil }
        do { return try connection(choice) }
        catch { status = "Couldn’t access the server key. Using built-in processing."; return nil }
    }

    func visionServer(forced: Bool = false) -> ModelServer? {
        guard config.images, forced || config.routing != .manual else { return nil }
        return server(for: config)
    }
}

struct AssistedUnderstanding: DocumentIntelligenceProvider {
    let settings: ReaderSettings
    var builtIn: any DocumentIntelligenceProvider = LocalIntelligenceProvider()
    var inputByteLimit: Int { 32_768 }

    static func needsHelp(_ result: DocumentUnderstanding, input: UnderstandingInput) -> Bool {
        result.confidence < UnderstandingPolicy.filingThreshold || result.title.isEmpty ||
        result.collection.isEmpty || result.provider == "Local rules" || input.truncated ||
        TextQuality.looksUnusable(input.text)
    }

    func understand(_ input: UnderstandingInput) async throws -> DocumentUnderstanding {
        let choice = await settings.config
        let force = await settings.takeRequest(input.document.id)
        let local = input.limited(to: builtIn.inputByteLimit)
        guard choice.enabled, force || choice.routing != .manual, input.text.contains(where: { $0.isLetter || $0.isNumber }) else {
            return try await builtIn.understand(local)
        }
        var first: DocumentUnderstanding?
        if choice.routing == .difficult && !force {
            do {
                let result = try await builtIn.validatedUnderstanding(local)
                if !Self.needsHelp(result, input: local) { return result }
                first = result
            } catch is CancellationError { throw CancellationError() }
            catch { try Task.checkCancellation() }
        }
        try Task.checkCancellation()
        if let server = await settings.server(for: choice) {
            do {
                let answer = try await server.suggest(input)
                try Task.checkCancellation()
                await settings.report("Last suggestion from \(answer.provider)", for: choice)
                return answer
            } catch is CancellationError { throw CancellationError() }
            catch {
                try Task.checkCancellation()
                await settings.report("Suggestions fell back to built-in processing. " + ModelServer.message(error), for: choice)
            }
        }
        var fallback: DocumentUnderstanding
        if let first { fallback = first } else { fallback = try await builtIn.understand(local) }
        fallback.note = "The configured model couldn’t provide verified suggestions. " + fallback.note
        return fallback
    }
}

extension ModelServer {
    static func message(_ error: Error) -> String {
        if let failure = error as? ServerFailure { return failure.localizedDescription }
        if (error as? URLError)?.code == .timedOut { return "The request timed out." }
        return "Check that the server is running, reachable and serving the selected model."
    }
}
