import AppKit
import StudioCore
import SwiftUI
import UniformTypeIdentifiers

/// A screenshot mock-up: one or more images, each inside the phone on the chosen background.
/// Every screenshot in the set shares the same canvas, background and phone settings.
@MainActor
final class StillModel: ObservableObject {
    struct Shot: Identifiable {
        let file: String
        let image: CGImage
        let renderer: Renderer
        let thumbnail: NSImage
        var id: String { file }
        var name: String { URL(fileURLWithPath: file).deletingPathExtension().lastPathComponent }
    }

    let url: URL
    @Published var project: Project { didSet { if project != oldValue { changed() } } }
    @Published private(set) var shots: [Shot] = []
    /// File of the screenshot being shown.
    @Published var selected: String { didSet { if selected != oldValue { render() } } }
    @Published var preview: NSImage?
    @Published var format = "png"
    @Published var quality = 0.9
    @Published var status: String?

    private var renderTask: Task<Void, Never>?
    private var saveTask: Task<Void, Never>?

    init(url: URL, project: Project) throws {
        self.url = url
        self.project = project
        selected = project.screenshotFiles[0]
        shots = try project.screenshotFiles.map { try Self.load($0, dir: url, project: project) }
        render()
    }

    private static func load(_ file: String, dir: URL, project: Project) throws -> Shot {
        let (renderer, image) = try StillRenderer.load(projectDir: dir, project: project, file: file)
        return Shot(
            file: file, image: image, renderer: renderer,
            thumbnail: NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        )
    }

    /// Copies a screenshot into the project under its own name and returns that name.
    static func copyIn(_ src: URL, to dir: URL) throws -> String {
        let base = src.deletingPathExtension().lastPathComponent
        let ext = src.pathExtension.isEmpty ? "png" : src.pathExtension
        var name = "\(base).\(ext)", n = 2
        while FileManager.default.fileExists(atPath: dir.appendingPathComponent(name).path) {
            name = "\(base) \(n).\(ext)"
            n += 1
        }
        try FileManager.default.copyItem(at: src, to: dir.appendingPathComponent(name))
        return name
    }

    private var current: Shot? { shots.first { $0.file == selected } ?? shots.first }

    private func changed() {
        shots.forEach { $0.renderer.update(project) }
        render()
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            try? ProjectStore.save(project, to: url)
        }
    }

    private func render() {
        renderTask?.cancel()
        guard let shot = current else { return }
        renderTask = Task {
            let image = await Task.detached(priority: .userInitiated) { shot.renderer.still(screen: shot.image) }.value
            guard !Task.isCancelled, let image else { return }
            preview = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        }
    }

    func close() {
        saveTask?.cancel()
        try? ProjectStore.save(project, to: url)
    }

    // MARK: Screenshots

    func addScreenshots() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = true
        panel.message = "Choose screenshots to add"
        guard panel.runModal() == .OK else { return }
        var added: [Shot] = []
        for src in panel.urls {
            do {
                added.append(try Self.load(try Self.copyIn(src, to: url), dir: url, project: project))
            } catch {
                status = error.localizedDescription
            }
        }
        guard let first = added.first else { return }
        shots += added
        project.screenshots = shots.map(\.file)
        selected = first.file
    }

    /// Takes a screenshot out of the set. Its file stays in the project folder.
    func remove(_ file: String) {
        guard shots.count > 1, let i = shots.firstIndex(where: { $0.file == file }) else { return }
        shots.remove(at: i)
        if selected == file { selected = shots[min(i, shots.count - 1)].file }
        var p = project
        p.screenshots = shots.map(\.file)
        p.screen.file = shots[0].file
        project = p
    }

    // MARK: Export

    private var type: UTType { format == "png" ? .png : format == "jpg" ? .jpeg : .webP }

    private func write(_ jobs: [(Shot, URL)]) {
        let quality = quality
        Task {
            do {
                try await Task.detached {
                    for (shot, out) in jobs {
                        guard let image = shot.renderer.still(screen: shot.image) else {
                            throw StudioError("Could not render the mock-up")
                        }
                        try ImageWriter.write(image, to: out, quality: quality)
                    }
                }.value
                status = nil
                NSWorkspace.shared.activateFileViewerSelecting(jobs.map(\.1))
            } catch {
                status = error.localizedDescription
            }
        }
    }

    /// Exports the screenshot being shown.
    func export() {
        guard let shot = current else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [type]
        let name = shots.count > 1 ? shot.name : url.deletingPathExtension().lastPathComponent
        panel.nameFieldStringValue = name + "." + format
        guard panel.runModal() == .OK, let out = panel.url else { return }
        write([(shot, out)])
    }

    /// Exports every screenshot into a folder, each named after its screenshot.
    func exportAll() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Export"
        panel.message = "Choose a folder for the \(shots.count) mock-ups"
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        var used = Set<String>()
        let jobs = shots.map { shot -> (Shot, URL) in
            var name = shot.name, n = 2
            while !used.insert(name.lowercased()).inserted {
                name = "\(shot.name) \(n)"
                n += 1
            }
            return (shot, folder.appendingPathComponent(name + "." + format))
        }
        let existing = jobs.filter { FileManager.default.fileExists(atPath: $0.1.path) }
        if !existing.isEmpty {
            let alert = NSAlert()
            alert.messageText = "Replace \(existing.count) existing file\(existing.count == 1 ? "" : "s")?"
            alert.informativeText = existing.map(\.1.lastPathComponent).prefix(8).joined(separator: "\n")
            alert.addButton(withTitle: "Replace")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        write(jobs)
    }
}

struct StillView: View {
    @EnvironmentObject var app: AppModel
    @ObservedObject var model: StillModel

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button {
                    model.close()
                    app.screen = .home
                } label: {
                    Label("Projects", systemImage: "chevron.left")
                }
                Text(model.url.deletingPathExtension().lastPathComponent).font(.headline)
                if let status = model.status {
                    Text(status).foregroundStyle(.red).lineLimit(2)
                }
                Spacer()
                if model.shots.count > 1 {
                    Button { model.export() } label: {
                        Label("Export This One", systemImage: "square.and.arrow.up")
                    }
                    Button { model.exportAll() } label: {
                        Label("Export All \(model.shots.count)", systemImage: "square.and.arrow.up.on.square")
                    }
                    .buttonStyle(.borderedProminent)
                } else {
                    Button { model.export() } label: {
                        Label("Export", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            Divider()
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    preview
                    Divider()
                    strip
                }
                Divider()
                Form {
                    Section("Export") {
                        Picker("Format", selection: $model.format) {
                            Text("PNG").tag("png")
                            Text("JPG").tag("jpg")
                            Text("WebP").tag("webp")
                        }
                        .pickerStyle(.segmented)
                        if model.format != "png" {
                            LabeledContent("Quality") {
                                Slider(value: $model.quality, in: 0.4...1).frame(width: 150)
                            }
                            if model.format == "webp", model.quality >= 1 {
                                Text("Lossless").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    StyleSections(project: $model.project, dir: model.url, still: true)
                }
                .formStyle(.grouped)
                .frame(width: 300)
            }
        }
        .onDisappear { model.close() }
    }

    private var preview: some View {
        ZStack {
            Color(nsColor: .underPageBackgroundColor)
            if let image = model.preview {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .background {
                        if model.project.isTransparent { Checkerboard() }
                    }
                    .padding(16)
            } else {
                ProgressView()
            }
        }
    }

    /// The screenshots in the set. The settings on the right apply to all of them.
    private var strip: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 10) {
                ForEach(model.shots) { shot in
                    let selected = shot.file == model.selected
                    Button { model.selected = shot.file } label: {
                        Image(nsImage: shot.thumbnail)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(height: 76)
                            .clipShape(RoundedRectangle(cornerRadius: 5))
                            .overlay(RoundedRectangle(cornerRadius: 5).stroke(
                                selected ? Color.accentColor : .white.opacity(0.15), lineWidth: selected ? 2.5 : 1
                            ))
                    }
                    .buttonStyle(.plain)
                    .help(shot.name)
                    .contextMenu {
                        Button("Remove from Mock-up") { model.remove(shot.file) }.disabled(model.shots.count < 2)
                    }
                }
                Button { model.addScreenshots() } label: {
                    VStack(spacing: 4) {
                        Image(systemName: "plus").font(.title3)
                        Text("Add").font(.caption)
                    }
                    .frame(width: 44, height: 76)
                    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 5))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Add more screenshots. They share this mock-up's settings.")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .frame(height: 96)
    }
}

/// Shown behind transparent mock-ups so the transparency is visible.
struct Checkerboard: View {
    var body: some View {
        Canvas { context, size in
            let cell: CGFloat = 12
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color(white: 0.17)))
            var path = Path()
            for row in 0...Int(size.height / cell) {
                for column in 0...Int(size.width / cell) where (row + column).isMultiple(of: 2) {
                    path.addRect(CGRect(x: CGFloat(column) * cell, y: CGFloat(row) * cell, width: cell, height: cell))
                }
            }
            context.fill(path, with: .color(Color(white: 0.23)))
        }
    }
}
