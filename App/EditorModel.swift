import AVFoundation
import AppKit
import StudioCore
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class EditorModel: ObservableObject {
    enum Selection: Equatable {
        case zoom(String)
        case highlight(String)
        case clip(String)
    }

    let url: URL
    let player = AVPlayer()

    @Published var project: Project { didSet { projectChanged(from: oldValue) } }
    /// Playhead on the edited timeline.
    @Published var currentTime: Double = 0
    @Published var isPlaying = false
    @Published var selection: Selection?
    /// Length of each video the clips use, keyed by file ("" is the screen recording).
    @Published private(set) var sourceDurations: [String: Double] = [:]
    /// Projects as they were before each cut, for Undo.
    @Published private(set) var undoStack: [Project] = []
    @Published var hasCamera = false
    @Published var exportProgress: Double?
    @Published var status: String?

    private(set) var session: StudioSession?
    private var timeObserver: Any?
    private var saveTask: Task<Void, Never>?
    private var rebuildTask: Task<Void, Never>?
    private var watchTimer: Timer?
    private var lastSaved: Date?
    private var suppressChange = false

    init(url: URL, project: Project) {
        self.url = url
        self.project = project.withClips().project
        hasCamera = project.camera != nil
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(value: 1, timescale: 30), queue: .main
        ) { [weak self] time in
            Task { @MainActor in
                guard let self, self.session != nil else { return }
                self.currentTime = time.seconds
                self.isPlaying = self.player.rate != 0
            }
        }
        lastSaved = modified()
        // Picks up edits made to project.json outside the app (by hand or by an agent).
        watchTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.reloadIfChangedOnDisk() }
        }
        rebuild(keepTime: false)
    }

    func close() {
        watchTimer?.invalidate()
        player.pause()
        saveTask?.cancel()
        try? ProjectStore.save(project, to: url)
    }

    // MARK: Project changes

    private func projectChanged(from old: Project) {
        guard !suppressChange, old != project else { return }
        let structural = old.canvas != project.canvas || old.clips != project.clips
            || old.screen != project.screen || old.camera != project.camera || old.mic != project.mic
        if structural {
            rebuild(keepTime: true)
        } else {
            session?.renderer.update(project)
            refreshFrame()
        }
        scheduleSave()
    }

    private func rebuild(keepTime: Bool) {
        rebuildTask?.cancel()
        let project = project, url = url, at = currentTime
        rebuildTask = Task {
            do {
                let session = try await SessionBuilder.build(projectDir: url, project: project, preview: true)
                guard !Task.isCancelled else { return }
                self.session = session
                sourceDurations = session.sourceDurations
                let item = AVPlayerItem(asset: session.composition)
                item.videoComposition = session.videoComposition
                player.replaceCurrentItem(with: item)
                seek(keepTime ? at : 0)
                status = nil
            } catch {
                status = error.localizedDescription
            }
        }
    }

    /// Re-renders the paused frame after a setting changes.
    private func refreshFrame() {
        guard let item = player.currentItem, player.rate == 0 else { return }
        item.videoComposition = item.videoComposition?.mutableCopy() as? AVVideoComposition
    }

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            try? ProjectStore.save(project, to: url)
            lastSaved = modified()
        }
    }

    private func modified() -> Date? {
        let path = url.appendingPathComponent(ProjectStore.fileName).path
        return (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }

    private func reloadIfChangedOnDisk() {
        guard let m = modified(), m != lastSaved else { return }
        lastSaved = m
        guard let loaded = try? ProjectStore.load(url).withClips().project, loaded != project else { return }
        project = loaded
        saveTask?.cancel()
    }

    // MARK: Playback

    /// The clips laid end to end, straight from the project so the timeline never waits for a rebuild.
    var spans: [ClipSpan] { project.clipSpans { sourceDurations[$0 ?? ""] } }
    /// Length of the edited timeline.
    var duration: Double { max(spans.last?.end ?? 0, 0.1) }

    func seek(_ time: Double) {
        let t = min(max(time, 0), duration)
        currentTime = t
        player.seek(
            to: CMTime(seconds: t, preferredTimescale: 600),
            toleranceBefore: .zero, toleranceAfter: .zero
        )
    }

    func togglePlay() {
        if player.rate != 0 {
            player.pause()
        } else {
            if currentTime >= duration - 0.05 { seek(0) }
            player.play()
        }
        isPlaying = player.rate != 0
    }

    // MARK: Zooms and highlights

    func addZoom() {
        var z = Zoom(start: currentTime, end: min(currentTime + 2.5, duration))
        if z.end - z.start < 0.3 { z.start = max(0, z.end - 2.5) }
        project.zooms.append(z)
        selection = .zoom(z.id)
        seek((z.start + z.end) / 2)
    }

    func addHighlight() {
        var h = Highlight(start: currentTime, end: min(currentTime + 2.5, duration))
        if h.end - h.start < 0.3 { h.start = max(0, h.end - 2.5) }
        project.highlights.append(h)
        selection = .highlight(h.id)
        seek((h.start + h.end) / 2)
    }

    func deleteSelection() {
        switch selection {
        case .zoom(let id): project.zooms.removeAll { $0.id == id }
        case .highlight(let id): project.highlights.removeAll { $0.id == id }
        case .clip(let id):
            guard project.clips.count > 1 else { return }
            editClips { $0.removeClip(id) }
        case nil: return
        }
        selection = nil
    }

    func select(_ selection: Selection, start: Double, end: Double) {
        self.selection = selection
        if currentTime < start || currentTime > end { seek((start + end) / 2) }
    }

    func zoomBinding(_ id: String) -> Binding<Zoom>? {
        guard let i = project.zooms.firstIndex(where: { $0.id == id }) else { return nil }
        return Binding(
            get: { [weak self] in
                guard let self, i < self.project.zooms.count else { return Zoom(start: 0, end: 1) }
                return self.project.zooms[i]
            },
            set: { [weak self] in
                guard let self, i < self.project.zooms.count else { return }
                self.project.zooms[i] = $0
            }
        )
    }

    func highlightBinding(_ id: String) -> Binding<Highlight>? {
        guard let i = project.highlights.firstIndex(where: { $0.id == id }) else { return nil }
        return Binding(
            get: { [weak self] in
                guard let self, i < self.project.highlights.count else { return Highlight(start: 0, end: 1) }
                return self.project.highlights[i]
            },
            set: { [weak self] in
                guard let self, i < self.project.highlights.count else { return }
                self.project.highlights[i] = $0
            }
        )
    }

    /// A click or drag on the preview, in canvas pixels (top-left origin).
    /// With a zoom selected it sets the focus point; with a highlight selected it draws the region.
    func previewDrag(from start: CGPoint, to current: CGPoint) {
        guard let renderer = session?.renderer else { return }
        let canvas = project.canvas.size
        func map(_ p: CGPoint) -> CGPoint {
            let s = renderer.screenPoint(fromCanvas: p, canvas: canvas, time: currentTime)
            return CGPoint(x: min(max(s.x, 0), 1), y: min(max(s.y, 0), 1))
        }
        switch selection {
        case .zoom(let id):
            guard let i = project.zooms.firstIndex(where: { $0.id == id }) else { return }
            let p = map(current)
            project.zooms[i].x = Double(p.x)
            project.zooms[i].y = Double(p.y)
        case .highlight(let id):
            guard let i = project.highlights.firstIndex(where: { $0.id == id }) else { return }
            let a = map(start), b = map(current)
            let w = abs(b.x - a.x), h = abs(b.y - a.y)
            guard w > 0.02, h > 0.01 else { return }
            project.highlights[i].x = Double(min(a.x, b.x))
            project.highlights[i].y = Double(min(a.y, b.y))
            project.highlights[i].w = Double(w)
            project.highlights[i].h = Double(h)
        case .clip, nil:
            return
        }
    }

    // MARK: Clips

    /// Runs a cut, remembering the project as it was so it can be undone.
    private func editClips(_ edit: (inout Project) -> Void) {
        var base = project
        guard base.resolveClips({ sourceDurations[$0 ?? ""] }) else { return }
        var edited = base
        edit(&edited)
        guard edited != base else { return }
        undoStack.append(project)
        if undoStack.count > 50 { undoStack.removeFirst() }
        project = edited
        if case .clip(let id) = selection, !edited.clips.contains(where: { $0.id == id }) { selection = nil }
    }

    func undo() {
        guard let last = undoStack.popLast() else { return }
        project = last
        selection = nil
    }

    var canSplit: Bool {
        spans.contains { currentTime > $0.start + 0.1 && currentTime < $0.end - 0.1 }
    }

    func splitAtPlayhead() {
        player.pause()
        let time = currentTime
        editClips { $0.splitClip(at: time) }
        // Select the piece after the cut, ready to be deleted or moved.
        if let after = spans.first(where: { abs($0.start - time) < 0.001 }) { selection = .clip(after.id) }
    }

    func removeFootage(before: Bool) {
        player.pause()
        let time = currentTime
        editClips { $0.removeFootage(before: before, time: time) }
        seek(before ? 0 : duration)
    }

    func moveClip(_ id: String, by places: Int) {
        editClips { $0.moveClip(id, by: places) }
        if let span = spans.first(where: { $0.id == id }) { seek(span.start) }
    }

    /// Adds videos to the timeline, after the selected clip or at the end.
    func addClips() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie]
        panel.allowsMultipleSelection = true
        panel.message = "Choose videos to add to the timeline"
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        player.pause()
        let sources = panel.urls, dir = url
        var after: String?
        if case .clip(let id) = selection { after = id }
        Task {
            var added: [Clip] = []
            var lengths: [String: Double] = [:]
            for src in sources {
                // Copied into the project so it keeps working if the original moves.
                var n = 1
                let ext = src.pathExtension.isEmpty ? "mov" : src.pathExtension
                while FileManager.default.fileExists(atPath: dir.appendingPathComponent("clip-\(n).\(ext)").path) { n += 1 }
                var file = "clip-\(n).\(ext)"
                do {
                    try FileManager.default.copyItem(at: src, to: dir.appendingPathComponent(file))
                } catch {
                    file = src.path
                }
                let asset = AVURLAsset(url: ProjectStore.resolve(file, in: dir))
                guard let track = try? await asset.loadTracks(withMediaType: .video).first,
                      let range = try? await track.load(.timeRange), range.end.seconds > 0.1 else {
                    status = "\(src.lastPathComponent) has no video in it"
                    continue
                }
                lengths[file] = range.end.seconds
                added.append(Clip(file: file, start: 0, end: range.end.seconds))
            }
            guard !added.isEmpty else { return }
            sourceDurations.merge(lengths) { $1 }
            editClips { $0.insertClips(added, after: after) }
            if let first = spans.first(where: { $0.id == added[0].id }) {
                selection = .clip(first.id)
                seek(first.start)
            }
        }
    }

    func clipName(_ span: ClipSpan) -> String {
        span.file.map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent } ?? "Recording"
    }

    // MARK: Export

    private func savePanel(_ name: String, _ types: [UTType]) -> URL? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = types
        panel.nameFieldStringValue = name
        return panel.runModal() == .OK ? panel.url : nil
    }

    /// A small, sharp file for a web page. Audio is kept only when a microphone was recorded.
    func exportWeb(longSide: Int) {
        let name = url.deletingPathExtension().lastPathComponent + "-web"
        guard let out = savePanel(name + (project.isTransparent ? ".webm" : ".mp4"),
                                  [project.isTransparent ? (UTType(filenameExtension: "webm") ?? .movie) : .mpeg4Movie]) else { return }
        player.pause()
        exportProgress = 0
        let project = project, dir = url
        Task {
            do {
                let files = try await WebExporter.export(
                    projectDir: dir, project: project, to: out,
                    options: .init(longSide: longSide, fps: 30, audio: project.mic != nil)
                ) { p in
                    Task { @MainActor in self.exportProgress = p }
                }
                exportProgress = nil
                NSWorkspace.shared.activateFileViewerSelecting(files)
            } catch {
                exportProgress = nil
                status = "Export failed: \(error.localizedDescription)"
            }
        }
    }

    func exportFrame() {
        let name = url.deletingPathExtension().lastPathComponent + ".png"
        guard let out = savePanel(name, [.png, .jpeg, .webP]) else { return }
        let project = project, dir = url, time = currentTime
        Task {
            do {
                let session = try await SessionBuilder.build(projectDir: dir, project: project)
                try ImageWriter.write(try await Exporter.frame(session, at: time), to: out)
                NSWorkspace.shared.activateFileViewerSelecting([out])
            } catch {
                status = "Export failed: \(error.localizedDescription)"
            }
        }
    }

    func export() {
        let panel = NSSavePanel()
        // Transparent videos need a QuickTime movie to carry the alpha channel.
        panel.allowedContentTypes = [project.isTransparent ? .quickTimeMovie : .mpeg4Movie]
        panel.nameFieldStringValue = url.deletingPathExtension().lastPathComponent
            + (project.isTransparent ? ".mov" : ".mp4")
        guard panel.runModal() == .OK, let out = panel.url else { return }
        player.pause()
        exportProgress = 0
        let project = project, dir = url
        Task {
            do {
                let session = try await SessionBuilder.build(projectDir: dir, project: project)
                try await Exporter.export(session, to: out) { p in
                    Task { @MainActor in self.exportProgress = p }
                }
                exportProgress = nil
                NSWorkspace.shared.activateFileViewerSelecting([out])
            } catch {
                exportProgress = nil
                status = "Export failed: \(error.localizedDescription)"
            }
        }
    }
}
