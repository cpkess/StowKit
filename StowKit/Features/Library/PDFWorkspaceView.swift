import SwiftUI

struct PDFWorkspaceView: View {
    let library: LibraryStore
    @Environment(\.dismiss) private var dismiss
    @State private var editor = PDFWorkspace()
    @State private var pages: [ScanPage] = []
    @State private var selected: UUID?
    @State private var name = ""
    @State private var busy = true
    @State private var message = ""
    @State private var finished = false

    private var index: Int? { pages.firstIndex { $0.id == selected } }
    private var groups: [[ScanPage]] { ScanPage.groups(pages) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Organize PDF pages").font(.title2.bold())
            Text("Pages appear in library order. Keep them together to combine files, or start a new PDF at a selected page. Originals stay in the archive.")
                .fixedSize(horizontal: false, vertical: true)
            if pages.isEmpty {
                if busy { ProgressView("Reading pages…").frame(maxWidth: .infinity, maxHeight: .infinity) }
                else { ContentUnavailableView("Unable to load pages", systemImage: "doc", description: Text(message)) }
            } else {
                HStack(spacing: 14) {
                    List(pages, selection: $selected) { page in
                        VStack(alignment: .leading, spacing: 3) {
                            if page.splitBefore { Label("New PDF", systemImage: "scissors").foregroundStyle(.blue) }
                            Text(page.label).lineLimit(1).truncationMode(.middle)
                            HStack {
                                Text("Page \(page.index + 1)").foregroundStyle(.secondary)
                                if !page.included { Text("Excluded") }
                                else if page.likelyBlank { Text("Check blank").foregroundStyle(.orange) }
                                if page.turns != 0 { Text("\(page.turns * 90)°") }
                            }.font(.caption)
                        }.padding(.vertical, 3).tag(page.id)
                    }.frame(width: 260)
                    if let i = index {
                        VStack {
                            if let image = NSImage(data: pages[i].preview) {
                                GeometryReader { proxy in
                                    let sideways = pages[i].turns % 2 != 0
                                    Image(nsImage: image).resizable().scaledToFit()
                                        .frame(width: sideways ? proxy.size.height : proxy.size.width,
                                               height: sideways ? proxy.size.width : proxy.size.height)
                                        .rotationEffect(.degrees(Double(pages[i].turns * 90)))
                                        .position(x: proxy.size.width/2, y: proxy.size.height/2)
                                }
                            }
                            HStack {
                                Button("Up", systemImage: "arrow.up") { pages.swapAt(i, i-1) }.disabled(i == 0)
                                Button("Down", systemImage: "arrow.down") { pages.swapAt(i, i+1) }.disabled(i+1 == pages.count)
                                Button("Rotate", systemImage: "rotate.right") { pages[i].turns = (pages[i].turns + 1) % 4 }
                            }
                            HStack {
                                Toggle("Include page", isOn: $pages[i].included)
                                Toggle("Start new PDF", isOn: $pages[i].splitBefore).disabled(i == 0 && !pages[i].splitBefore)
                            }
                        }
                    }
                }.disabled(busy || finished)
                TextField("Name for copies", text: $name).disabled(busy || finished)
                if !message.isEmpty { Text(message).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            }
            HStack {
                if !pages.isEmpty {
                    Text("\(pages.filter(\.included).count) of \(pages.count) pages · \(groups.count) PDF\(groups.count == 1 ? "" : "s")")
                }
                Spacer()
                Button(finished ? "Done" : "Cancel") { dismiss() }.disabled(busy && !pages.isEmpty)
                if !finished && !pages.isEmpty {
                    Button("Create Copies") { busy = true; Task { await save() } }
                        .buttonStyle(.borderedProminent)
                        .disabled(busy || groups.isEmpty || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }.padding(20).frame(width: 740, height: 640).interactiveDismissDisabled(busy && !pages.isEmpty)
        .task {
            defer { busy = false }
            do {
                let docs = try library.selectedPDFs()
                let loaded = try await editor.load(docs, storage: library.storage)
                name = docs.count == 1 ? (docs[0].title.lowercased().hasSuffix(".pdf") ? String(docs[0].title.dropLast(4)) : docs[0].title) + " copy" : "Combined scan"
                pages = loaded
                selected = loaded.first?.id
            } catch { message = error.localizedDescription }
        }
    }

    private func save() async {
        defer { busy = false }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: folder) }
            message = "Creating copies…"
            let files = try await editor.write(pages, title: name, into: folder)
            let count = try await library.importPageCopies(files)
            message = "Added \(count) of \(files.count) to the archive. Exact duplicates are skipped."
            finished = true
        } catch {
            message = error.localizedDescription + " Check the library for any copies already added before retrying."
        }
    }
}
