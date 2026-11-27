import AppKit
import StudioCore
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    enum Screen {
        case home
        case recorder
        case editor(EditorModel)
        case still(StillModel)
    }

    @Published var screen: Screen = .home
    @Published var error: String?

    static var projectsFolder: URL {
        let movies = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies")
        return movies.appendingPathComponent("PhoneStudio")
    }

    var recentProjects: [URL] {
        let items = (try? FileManager.default.contentsOfDirectory(
            at: Self.projectsFolder, includingPropertiesForKeys: [.contentModificationDateKey]
        )) ?? []
        func modified(_ url: URL) -> Date {
            (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        }
        return items
            .filter { $0.pathExtension == "phonestudio" }
            .sorted { modified($0) > modified($1) }
    }

    func open(_ dir: URL) {
        do {
            let project = try ProjectStore.load(dir)
            screen = project.isStill
                ? .still(try StillModel(url: dir, project: project))
                : .editor(EditorModel(url: dir, project: project))
        } catch {
            self.error = "Could not open \(dir.lastPathComponent): \(error.localizedDescription)"
        }
    }

    func chooseProject() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.treatsFilePackagesAsDirectories = false
        panel.directoryURL = Self.projectsFolder
        panel.message = "Choose a .phonestudio project folder"
        if panel.runModal() == .OK, let url = panel.url { open(url) }
    }

    /// Makes a project from an existing video, such as a simulator recording.
    func importVideo() { importMedia([.movie]) }

    /// Makes a mock-up project from one or more screenshots.
    func importScreenshot() { importMedia([.image], several: true) }

    private func importMedia(_ types: [UTType], several: Bool = false) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = types
        panel.allowsMultipleSelection = several
        if several { panel.message = "Choose one or more screenshots" }
        guard panel.runModal() == .OK, let src = panel.urls.first else { return }
        let name = src.deletingPathExtension().lastPathComponent
        var dir = Self.projectsFolder.appendingPathComponent("\(name).phonestudio")
        var n = 2
        while FileManager.default.fileExists(atPath: dir.path) {
            dir = Self.projectsFolder.appendingPathComponent("\(name) \(n).phonestudio")
            n += 1
        }
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if several {
                let files = try panel.urls.map { try StillModel.copyIn($0, to: dir) }
                var project = Project(screen: MediaRef(file: files[0]))
                if files.count > 1 { project.screenshots = files }
                try ProjectStore.save(project, to: dir)
                open(dir)
                return
            }
            let file = "screen." + (src.pathExtension.isEmpty ? "mov" : src.pathExtension)
            try FileManager.default.copyItem(at: src, to: dir.appendingPathComponent(file))
            try ProjectStore.save(Project(screen: MediaRef(file: file)), to: dir)
            open(dir)
        } catch {
            self.error = error.localizedDescription
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first else { return }
        Task { @MainActor in AppModel.shared.open(url) }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@main
struct PhoneStudioApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var app = AppModel.shared

    var body: some Scene {
        Window("PhoneStudio", id: "main") {
            RootView()
                .environmentObject(app)
                .frame(minWidth: 1000, minHeight: 680)
                .preferredColorScheme(.dark)
        }
    }
}

struct RootView: View {
    @EnvironmentObject var app: AppModel

    var body: some View {
        Group {
            switch app.screen {
            case .home: HomeView()
            case .recorder: RecorderView()
            case .editor(let model): EditorView(model: model).id(model.url)
            case .still(let model): StillView(model: model).id(model.url)
            }
        }
        .alert("Something went wrong", isPresented: Binding(
            get: { app.error != nil }, set: { if !$0 { app.error = nil } }
        )) {
            Button("OK") {}
        } message: {
            Text(app.error ?? "")
        }
    }
}

struct HomeView: View {
    @EnvironmentObject var app: AppModel

    var body: some View {
        VStack(spacing: 28) {
            VStack(spacing: 6) {
                Image(systemName: "iphone.gen3.radiowaves.left.and.right")
                    .font(.system(size: 44))
                    .foregroundStyle(.tint)
                Text("PhoneStudio").font(.largeTitle.weight(.semibold))
            }
            HStack(spacing: 12) {
                Button { app.screen = .recorder } label: {
                    Label("New Recording", systemImage: "record.circle")
                }
                .buttonStyle(.borderedProminent)
                Button { app.importScreenshot() } label: {
                    Label("Screenshot Mock-up…", systemImage: "photo")
                }
                Button { app.importVideo() } label: {
                    Label("Import Video…", systemImage: "square.and.arrow.down")
                }
                Button { app.chooseProject() } label: {
                    Label("Open Project…", systemImage: "folder")
                }
            }
            .controlSize(.large)

            let recents = app.recentProjects
            if !recents.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Recent").font(.headline).foregroundStyle(.secondary)
                    ScrollView {
                        VStack(spacing: 2) {
                            ForEach(recents, id: \.self) { url in
                                Button { app.open(url) } label: {
                                    HStack {
                                        Image(systemName: (try? ProjectStore.load(url))?.isStill == true ? "photo" : "film")
                                        Text(url.deletingPathExtension().lastPathComponent)
                                        Spacer()
                                    }
                                    .padding(.vertical, 6)
                                    .padding(.horizontal, 8)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .frame(maxHeight: 220)
                }
                .frame(width: 420)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
