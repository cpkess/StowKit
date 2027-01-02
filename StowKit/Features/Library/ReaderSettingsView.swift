import SwiftUI
import AppKit

struct ReaderSettingsView: View {
    let settings: ReaderSettings
    @State private var choice: ModelConfigurationChoice
    @State private var secret = ""
    @State private var clear = false
    @State private var models: [String] = []
    @State private var busy = false
    @State private var message = ""
    @State private var failed = false

    init(settings: ReaderSettings) {
        self.settings = settings
        _choice = State(initialValue: settings.config)
    }

    var body: some View {
        Form {
            Section("On this Mac") {
                IntelligenceAvailability()
                Label("Text recognition", systemImage: "text.viewfinder")
                Text("StowKit reads PDF text and looks for words in scans. It retries faint, small or sideways text automatically. Review any pages read by an AI model.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section("Optional AI server") {
                Picker("Use an AI server", selection: $choice.routing) {
                    ForEach(ModelConfigurationChoice.Routing.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                Text(choice.routing == .off ? "Apple Intelligence and built-in rules handle suggestions on this Mac." :
                     choice.routing == .manual ? "Use the server only from the two model commands in File. Automatic imports stay on the built-in path." :
                     choice.routing == .difficult ? "Try the server if the built-in result is missing, uncertain, rule-based or limited to excerpts." :
                     "Try the server first for all new suggestions. Built-in processing remains available if the server fails.")
                    .font(.caption).foregroundStyle(.secondary)
                if choice.routing != .off {
                    Picker("Server", selection: $choice.host) {
                        ForEach(ModelHost.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.onChange(of: choice.host) { _, host in
                        choice.base = host.url
                        choice.model = ""
                        choice.visionModel = ""
                        choice.images = false
                        reset()
                    }
                    TextField("Server address", text: $choice.base, prompt: Text("http://127.0.0.1:1234/v1"))
                        .onChange(of: choice.base) { _, _ in reset() }
                    HStack {
                        SecureField("API key", text: $secret, prompt: Text(clear ? "Will remove saved key" : "Optional · blank keeps saved key"))
                        Button("Clear Key") { secret = ""; clear = true }
                    }
                    HStack {
                        model("Model", id: $choice.model, prompt: "Model ID")
                        Button("Find Models") { check(list: true) }
                    }
                    Toggle(choice.routing == .manual ? "Let me send selected pages as images" : "Send hard-to-read pages as images", isOn: $choice.images)
                    if choice.images {
                        model("Vision model", id: $choice.visionModel, prompt: "Same as above")
                    }
                    Text("This library’s document text and collection names\(choice.images ? ", plus images of difficult or explicitly selected pages," : "") go to the selected server. Even a local server can log or forward data. Only use a server you trust. Keys stay in Keychain.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Button("Test with Sample Document") { check(list: false) }
                }
            }.disabled(busy)
            Section {
                HStack {
                    if busy { ProgressView().controlSize(.small) }
                    Text(message.isEmpty ? settings.status : message)
                        .font(.callout).foregroundStyle(failed ? Color.orange : Color.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Save Settings") { save() }
                        .buttonStyle(.borderedProminent).disabled(busy)
                }
                if choice.routing != .off {
                    Text("In File, choose Reread with Vision Model for selected scans or Suggest with Configured Model to use existing text.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }.formStyle(.grouped)
        .onChange(of: choice) { _, _ in if !busy && choice != settings.config { message = "Unsaved changes"; failed = false } }
    }

    private func model(_ label: String, id: Binding<String>, prompt: String) -> some View {
        HStack {
            TextField(label, text: id, prompt: Text(prompt))
            if !models.isEmpty {
                Menu("Choose") {
                    ForEach(models, id: \.self) { item in Button(item) { id.wrappedValue = item } }
                }.fixedSize()
            }
        }
    }
    private var token: String? { secret.isEmpty && !clear ? nil : secret }
    private func reset() { models = []; secret = ""; clear = false; message = "" }

    private func save() {
        do {
            if choice.routing == .off { choice.images = false }
            try settings.save(choice, token: choice.routing == .off ? nil : token)
            message = "Saved for this library on this Mac."
            secret = ""
            clear = false
            failed = false
        } catch { message = ModelServer.message(error); failed = true }
    }

    private func check(list: Bool) {
        busy = true
        failed = false
        message = list ? "Looking for models…" : "Checking the sample…"
        Task {
            defer { busy = false }
            do {
                let server = try settings.connection(choice, token: token)
                if list {
                    models = try await server.models()
                    message = models.isEmpty ? "No models listed. Enter a model ID." : "Choose a model from the list."
                } else {
                    try await server.test()
                    message = choice.images ? "Text and image checks passed." : "Text check passed."
                }
            } catch { message = ModelServer.message(error); failed = true }
        }
    }
}

extension ModelServer {
    func test() async throws {
        let sample = HouseholdDocument(id: UUID(), archiveID: UUID(), title: "Sample", originalFilename: "sample.pdf",
            documentDate: Date(), importedAt: Date(), modifiedAt: Date(), contentType: "com.adobe.pdf",
            contentHash: "", fileSize: 0, relativePath: "")
        let input = UnderstandingInput(document: sample,
            text: "Fictional Motor Bureau\nVehicle registration renewal\nLicense plate EXAMPLE. Vehicle identification number TEST1234. Total due $42.00.",
            collections: ["Vehicles", "Home", "Travel"], truncated: false)
        let result = try await suggest(input)
        guard result.collection == "Vehicles" else { throw ServerFailure.response }
        if config.images {
            let result = try await transcribe(Self.sampleImage())
            guard result.contains("5729") else { throw ServerFailure.unsupported }
        }
    }

    static func sampleImage() throws -> CGImage {
        guard let context = CGContext(data: nil, width: 920, height: 280, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw ServerFailure.unsupported }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 920, height: 280))
        let text = NSAttributedString(string: "Sample receipt 5729", attributes: [
            .init(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 64, nil)])
        context.textPosition = CGPoint(x: 100, y: 115)
        CTLineDraw(CTLineCreateWithAttributedString(text), context)
        guard let image = context.makeImage() else { throw ServerFailure.unsupported }
        return image
    }
}
