import AppKit
import MemoryStore
import SwiftUI

@MainActor
public final class AutofillModel: ObservableObject {
    @Published var files: [FillFile] = []
    @Published var count = 1
    @Published var pattern = "{name}-01"
    @Published var example = ""
    @Published var message = ""
    @Published var working = false
    @Published var demonstratedName: String?
    private var reference: RenameExample?
    @Published var undo: RenameBatch?
    @Published var patternMode = false
    public init() {}

    func selectFiles() {
        let picker = NSOpenPanel()
        picker.allowsMultipleSelection = true
        picker.canChooseDirectories = false
        picker.prompt = "Preview in Use"
        guard picker.runModal() == .OK else { return }
        let urls = picker.urls.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        guard urls.count <= 250 else { message = "Select up to 250 files."; return }
        working = true
        message = "Reading files locally…"
        Task {
            do {
                files = try await Task.detached(priority: .userInitiated) {
                    try urls.map { try FillFile($0, readPDF: true) }
                }.value
                reference = nil
                demonstratedName = nil
                count = 1
                example = files.first?.url.deletingPathExtension().lastPathComponent ?? ""
                if !patternMode { pattern = "{name}" }
                message = ""
            } catch { message = error.localizedDescription }
            working = false
        }
    }

    func demonstrate() {
        guard let file = files.first, let ref = RenameExample(file) else {
            message = "Finder demonstration unavailable on this volume. Use Example instead."
            return
        }
        reference = ref
        message = "Rename the highlighted file in Finder, then come back to this window."
        NSWorkspace.shared.activateFileViewerSelecting([file.url])
    }

    func returnedToUse() {
        guard !working, let file = files.first, let ref = reference else { return }
        reference = nil
        guard let path = ref.currentURL, path.lastPathComponent != file.url.lastPathComponent else {
            message = "No rename detected. Try Show in Finder again or enter an example."
            return
        }
        do {
            pattern = try file.learnedRename(at: path)
            demonstratedName = path.lastPathComponent
            patternMode = true
            message = "Learned from your Finder rename. The example stays untouched."
        } catch { message = error.localizedDescription }
    }

    func apply(_ batch: RenameBatch, isUndo: Bool, library: SkillLibrary, learn: Bool) {
        working = true
        Task {
            do {
                let reverse = try await Task.detached { try batch.apply() }.value
                undo = isUndo ? nil : reverse
                if !isUndo && learn && pattern.contains("{") { library.remember(pattern: pattern) }
                reference = nil
                demonstratedName = nil
                files = []
                message = isUndo ? "Restored original names." : "Renamed \(batch.moves.count) files."
            } catch { message = error.localizedDescription }
            working = false
        }
    }
}

public struct AutofillView: View {
    @ObservedObject var model: AutofillModel
    @ObservedObject var library: SkillLibrary
    let learn: Bool
    @State private var origin: Int?
    public init(model: AutofillModel, library: SkillLibrary, learn: Bool) {
        self.model = model; self.library = library; self.learn = learn
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("Autofill", systemImage: "square.on.square.dashed").font(.title2.bold())
                Spacer()
                if model.files.count > 1, model.demonstratedName == nil {
                    Button("Show in Finder") { model.demonstrate() }
                }
                if let undo = model.undo {
                    Button("Undo last rename") { model.apply(undo, isUndo: true, library: library, learn: learn) }
                }
                Button("Choose files…") { model.selectFiles() }
            }
            Text("Show Use one rename. Drag the handle to extend it. Files stay on this Mac and extensions are preserved.")
                .foregroundStyle(.secondary)
            HStack {
                Picker("Mode", selection: $model.patternMode) {
                    Text("Example").tag(false); Text("Pattern").tag(true)
                }.labelsHidden().pickerStyle(.segmented).frame(width: 170).disabled(model.demonstratedName != nil)
                if model.patternMode {
                    TextField("New filename pattern", text: $model.pattern)
                } else {
                    TextField("Rename the first file here, without its extension", text: $model.example)
                        .onChange(of: model.example) { _, value in
                            if !model.patternMode { model.pattern = model.files.first?.infer(example: value) ?? "{name}" }
                        }
                }
                Menu("Patterns") {
                    Button("Invoice · date, company, amount") { use("{invoiceDate}_{company}_{amount}") }
                    Button("Numbered · original name") { use("{n}_{name}") }
                    Button("Modification date · original name") { use("{date}_{name}") }
                    if !library.patterns.isEmpty {
                        Divider()
                        ForEach(library.patterns, id: \.self) { value in Button(value) { use(value) } }
                    }
                }.fixedSize()
            }
            .onChange(of: model.patternMode) { _, enabled in
                if !enabled, let first = model.files.first { model.pattern = first.infer(example: model.example) }
            }
            Text(model.patternMode ? "{name}   {n}   {date}   {invoiceDate}   {company}   {amount}" : "Detected pattern   \(model.pattern)")
                .font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(Array(model.files.enumerated()), id: \.element.id) { index, file in
                        row(index, file)
                    }
                }
            }
            .overlay {
                if model.files.isEmpty {
                    ContentUnavailableView("Preview before applying", systemImage: "doc.on.doc",
                        description: Text("Choose files to start. Invoice fields require a readable PDF with unambiguous labels."))
                }
            }
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
            let selection = Array(model.files.prefix(model.count))
            let preview = Result { try RenameBatch(files: selection, pattern: model.pattern, hasExample: model.demonstratedName != nil) }
            if !model.message.isEmpty { Text(model.message).font(.callout) }
            if case .failure(let error) = preview { Text(error.localizedDescription).foregroundStyle(.orange) }
            HStack {
                Button("Fill all \(model.files.count)") { model.count = max(1, model.files.count) }
                Button("Reset range") { model.count = 1 }
                Spacer()
                if case .success(let batch) = preview, !batch.moves.isEmpty {
                    Button("Rename \(batch.moves.count) files") { model.apply(batch, isUndo: false, library: library, learn: learn) }
                        .buttonStyle(.borderedProminent)
                }
            }
        }.onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.returnedToUse()
        }.disabled(model.working).padding(22).frame(minWidth: 680, minHeight: 460)
    }

    private func use(_ pattern: String) { model.patternMode = true; model.pattern = pattern }

    private func row(_ index: Int, _ file: FillFile) -> some View {
        HStack(spacing: 12) {
            Text(file.url.lastPathComponent).frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "arrow.right").foregroundStyle(.secondary)
            let preview = try? file.destination(model.pattern, index: index)
            Text(index == 0 && model.demonstratedName != nil ? (model.demonstratedName ?? "") : (index < model.count ? (preview?.lastPathComponent ?? "Missing field") : " "))
                .frame(maxWidth: .infinity, alignment: .leading)
                .foregroundStyle(preview == nil ? Color.orange : Color.primary)
                .padding(6).background(index < model.count ? Color.accentColor.opacity(0.12) : .clear)
                .overlay {
                    if index == model.count - 1 { Rectangle().stroke(Color.accentColor, lineWidth: 1.5) }
                }
                .overlay(alignment: .bottomTrailing) {
                    // Keep the initiating view alive throughout a drag.
                    RoundedRectangle(cornerRadius: 2).fill(Color.accentColor).frame(width: 10, height: 10)
                        .padding(6).contentShape(Rectangle()).offset(x: 10, y: 10)
                        .opacity(index == model.count - 1 ? 1 : 0)
                        .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global).onChanged { value in
                            if origin == nil { origin = index + 1 }
                            model.count = min(model.files.count, max(1, (origin ?? 1) + Int((value.translation.height / 36).rounded())))
                        }.onEnded { _ in origin = nil })
                }
        }
        .lineLimit(1).truncationMode(.middle).padding(.horizontal, 18).frame(height: 36)
        .contentShape(Rectangle()).onTapGesture { model.count = index + 1 }
    }
}
