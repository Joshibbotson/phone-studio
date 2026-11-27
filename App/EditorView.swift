import AVFoundation
import AppKit
import StudioCore
import SwiftUI

struct EditorView: View {
    @EnvironmentObject var app: AppModel
    @ObservedObject var model: EditorModel

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    PreviewView(model: model)
                    Divider()
                    transport
                    TimelineView(model: model)
                        .frame(height: 160)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 12)
                }
                Divider()
                InspectorView(model: model).frame(width: 300)
            }
        }
        .overlay {
            if let progress = model.exportProgress {
                ZStack {
                    Color.black.opacity(0.6)
                    VStack(spacing: 12) {
                        Text("Exporting…").font(.headline)
                        ProgressView(value: progress).frame(width: 260)
                    }
                    .padding(28)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                }
            }
        }
        .onDisappear { model.close() }
    }

    private var toolbar: some View {
        HStack {
            Button {
                model.close()
                app.screen = .home
            } label: {
                Label("Projects", systemImage: "chevron.left")
            }
            Text(model.url.deletingPathExtension().lastPathComponent).font(.headline)
            if let status = model.status {
                Text(status).foregroundStyle(.red).lineLimit(1)
            }
            Spacer()
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([model.url])
            } label: {
                Label("Show in Finder", systemImage: "folder")
            }
            Menu {
                Button("Full Quality…") { model.export() }
                Divider()
                Button("For Web, Sharp (1080p)…") { model.exportWeb(longSide: 1920) }
                Button("For Web, Smaller (720p)…") { model.exportWeb(longSide: 1280) }
                Divider()
                Button("Current Frame as Image…") { model.exportFrame() }
            } label: {
                Label("Export", systemImage: "square.and.arrow.up")
            }
            .menuStyle(.borderedButton)
            .fixedSize()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private var transport: some View {
        HStack(spacing: 14) {
            Button { model.togglePlay() } label: {
                Image(systemName: model.isPlaying ? "pause.fill" : "play.fill").frame(width: 18)
            }
            .keyboardShortcut(.space, modifiers: [])
            Text("\(timeString(model.currentTime)) / \(timeString(model.duration))")
                .font(.body.monospacedDigit())
                .foregroundStyle(.secondary)
            Button { model.splitAtPlayhead() } label: { Label("Split", systemImage: "scissors") }
                .keyboardShortcut("b", modifiers: .command)
                .disabled(!model.canSplit)
                .help("Cut the clip at the playhead (⌘B)")
            Button { model.deleteSelection() } label: { Label("Delete", systemImage: "trash") }
                .keyboardShortcut(.delete, modifiers: [])
                .disabled(!canDelete)
                .help("Delete the selected clip, zoom or highlight (⌫)")
            Button { model.undo() } label: { Label("Undo", systemImage: "arrow.uturn.backward") }
                .keyboardShortcut("z", modifiers: .command)
                .disabled(model.undoStack.isEmpty)
                .help("Undo the last cut (⌘Z)")
            Spacer()
            Button { model.addClips() } label: { Label("Add Clip…", systemImage: "film.stack") }
                .help("Add videos to the timeline, after the selected clip or at the end")
            Button { model.addZoom() } label: { Label("Add Zoom", systemImage: "plus.magnifyingglass") }
            Button { model.addHighlight() } label: { Label("Add Highlight", systemImage: "rectangle.dashed") }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }
}

extension EditorView {
    fileprivate var canDelete: Bool {
        switch model.selection {
        case .clip: model.project.clips.count > 1
        case .zoom, .highlight: true
        case nil: false
        }
    }
}

// MARK: Preview

struct PlayerLayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let layer = AVPlayerLayer(player: player)
        layer.videoGravity = .resizeAspect
        view.layer = layer
        view.wantsLayer = true
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}
}

struct PreviewView: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        GeometryReader { geo in
            let canvas = model.project.canvas.size
            let rect = AVMakeRect(aspectRatio: canvas, insideRect: CGRect(origin: .zero, size: geo.size).insetBy(dx: 16, dy: 16))
            ZStack(alignment: .topLeading) {
                Color(nsColor: .underPageBackgroundColor)
                PlayerLayerView(player: model.player)
                    .frame(width: rect.width, height: rect.height)
                    .offset(x: rect.minX, y: rect.minY)
                    .gesture(
                        DragGesture(minimumDistance: 0).onChanged { value in
                            let k = canvas.width / max(rect.width, 1)
                            model.previewDrag(
                                from: CGPoint(x: value.startLocation.x * k, y: value.startLocation.y * k),
                                to: CGPoint(x: value.location.x * k, y: value.location.y * k)
                            )
                        }
                    )
                if let hint {
                    Text(hint)
                        .font(.callout)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(.black.opacity(0.6), in: Capsule())
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 22)
                        .allowsHitTesting(false)
                }
            }
        }
    }

    private var hint: String? {
        switch model.selection {
        case .zoom: "Click the phone screen to set where the zoom points"
        case .highlight: "Drag on the phone screen to draw the highlight"
        case .clip, nil: nil
        }
    }
}

// MARK: Timeline

struct TimelineView: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let duration = model.duration
            VStack(spacing: 6) {
                ruler(width: width, duration: duration)
                clips(width: width, duration: duration)
                track(width: width) {
                    ForEach(model.project.zooms) { z in
                        SegmentBar(
                            start: z.start, end: z.end, duration: duration, width: width,
                            color: .blue, label: String(format: "%.1f×", z.scale),
                            selected: model.selection == .zoom(z.id),
                            onSelect: { model.select(.zoom(z.id), start: z.start, end: z.end) },
                            onChange: { s, e in
                                if let i = model.project.zooms.firstIndex(where: { $0.id == z.id }) {
                                    model.project.zooms[i].start = s
                                    model.project.zooms[i].end = e
                                }
                            }
                        )
                    }
                }
                track(width: width) {
                    ForEach(model.project.highlights) { h in
                        SegmentBar(
                            start: h.start, end: h.end, duration: duration, width: width,
                            color: .yellow, label: "Highlight",
                            selected: model.selection == .highlight(h.id),
                            onSelect: { model.select(.highlight(h.id), start: h.start, end: h.end) },
                            onChange: { s, e in
                                if let i = model.project.highlights.firstIndex(where: { $0.id == h.id }) {
                                    model.project.highlights[i].start = s
                                    model.project.highlights[i].end = e
                                }
                            }
                        )
                    }
                }
            }
            .overlay(alignment: .topLeading) {
                Rectangle()
                    .fill(.red)
                    .frame(width: 2)
                    .offset(x: CGFloat(model.currentTime / duration) * width - 1)
                    .allowsHitTesting(false)
            }
        }
    }

    private func ruler(width: CGFloat, duration: Double) -> some View {
        Canvas { context, size in
            // A tick every second, or less often on a long timeline.
            let step = [1.0, 2, 5, 10, 30, 60, 120, 300].first { CGFloat($0 / duration) * size.width >= 28 } ?? 600
            var t = 0.0
            while t <= duration {
                let x = CGFloat(t / duration) * size.width
                context.fill(Path(CGRect(x: x, y: size.height - 6, width: 1, height: 6)), with: .color(.secondary))
                context.draw(
                    Text(timeString(t)).font(.system(size: 9).monospacedDigit()).foregroundStyle(.secondary),
                    at: CGPoint(x: x + 3, y: 7), anchor: .leading
                )
                t += step
            }
        }
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 5))
        .frame(height: 22)
        .contentShape(Rectangle())
        .gesture(scrub(width: width, duration: duration))
    }

    private func scrub(width: CGFloat, duration: Double) -> some Gesture {
        DragGesture(minimumDistance: 0).onChanged { value in
            model.seek(Double(value.location.x / max(width, 1)) * duration)
        }
    }

    /// The video itself: one block per clip, with a gap at every cut.
    private func clips(width: CGFloat, duration: Double) -> some View {
        ZStack(alignment: .leading) {
            ForEach(model.spans) { span in
                ClipBlock(
                    name: model.clipName(span), added: span.file != nil,
                    selected: model.selection == .clip(span.id)
                )
                .frame(width: max(CGFloat(span.length / duration) * width - 2, 3), height: 28)
                .offset(x: CGFloat(span.start / duration) * width + 1)
            }
        }
        .frame(width: width, height: 34, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
        // A click moves the playhead and selects the clip under it; dragging scrubs.
        .gesture(
            DragGesture(minimumDistance: 0).onChanged { value in
                let t = Double(value.location.x / max(width, 1)) * duration
                model.seek(t)
                if let span = model.spans.first(where: { t >= $0.start && t < $0.end }) ?? model.spans.last {
                    model.selection = .clip(span.id)
                }
            }
        )
    }

    private func track<Content: View>(width: CGFloat, @ViewBuilder content: () -> Content) -> some View {
        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 6).fill(.quaternary.opacity(0.5))
            content()
        }
        .frame(width: width, height: 34, alignment: .leading)
    }
}

struct ClipBlock: View {
    let name: String
    /// Added from another video rather than cut from the recording.
    let added: Bool
    let selected: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6)
        let tint: Color = added ? .teal : .green
        return shape
            .fill(tint.opacity(selected ? 0.95 : 0.55))
            .overlay(shape.stroke(Color.white.opacity(selected ? 0.9 : 0), lineWidth: 1.5))
            .overlay {
                Text(name)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Color.black.opacity(0.8))
                    .lineLimit(1)
                    .padding(.horizontal, 6)
            }
    }
}

struct SegmentBar: View {
    let start: Double
    let end: Double
    let duration: Double
    let width: CGFloat
    let color: Color
    let label: String
    let selected: Bool
    let onSelect: () -> Void
    let onChange: (Double, Double) -> Void

    @State private var origin: (Double, Double)?
    private let minLength = 0.3

    var body: some View {
        let x = CGFloat(start / duration) * width
        let w = max(CGFloat((end - start) / duration) * width, 14)
        ZStack {
            RoundedRectangle(cornerRadius: 6)
                .fill(color.opacity(selected ? 0.95 : 0.55))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.white.opacity(selected ? 0.9 : 0), lineWidth: 1.5))
            Text(label)
                .font(.caption.weight(.medium))
                .foregroundStyle(.black.opacity(0.8))
                .lineLimit(1)
                .padding(.horizontal, 10)
            HStack {
                handle { dt, o in (min(max(o.0 + dt, 0), o.1 - minLength), o.1) }
                Spacer(minLength: 0)
                handle { dt, o in (o.0, max(min(o.1 + dt, duration), o.0 + minLength)) }
            }
        }
        .frame(width: w, height: 28)
        .contentShape(Rectangle())
        .gesture(drag { dt, o in
            let length = o.1 - o.0
            let s = min(max(o.0 + dt, 0), duration - length)
            return (s, s + length)
        })
        .onTapGesture(perform: onSelect)
        .offset(x: x)
    }

    private func handle(_ apply: @escaping (Double, (Double, Double)) -> (Double, Double)) -> some View {
        RoundedRectangle(cornerRadius: 2)
            .fill(.black.opacity(0.35))
            .frame(width: 4, height: 14)
            .padding(.horizontal, 3)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(drag(apply))
    }

    private func drag(_ apply: @escaping (Double, (Double, Double)) -> (Double, Double)) -> some Gesture {
        DragGesture(minimumDistance: 2, coordinateSpace: .global)
            .onChanged { value in
                if origin == nil {
                    origin = (start, end)
                    onSelect()
                }
                guard let origin else { return }
                let dt = Double(value.translation.width / max(width, 1)) * duration
                let (s, e) = apply(dt, origin)
                onChange(s, e)
            }
            .onEnded { _ in origin = nil }
    }
}

// MARK: Inspector

struct InspectorView: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        Form {
            selectionSection

            StyleSections(project: $model.project, dir: model.url, still: false)

            if model.hasCamera {
                Section("Camera") {
                    Toggle("Show camera", isOn: $model.project.cameraBubble.visible)
                    Picker("Corner", selection: $model.project.cameraBubble.position) {
                        Text("Bottom right").tag("bottomRight")
                        Text("Bottom left").tag("bottomLeft")
                        Text("Top right").tag("topRight")
                        Text("Top left").tag("topLeft")
                    }
                    slider("Size", $model.project.cameraBubble.size, 0.1...0.6)
                    slider("Roundness", $model.project.cameraBubble.roundness, 0...0.5)
                    Toggle("Mirror", isOn: $model.project.cameraBubble.mirror)
                }
            }

            Section("Timeline") {
                Button("Remove Everything Before Playhead") { model.removeFootage(before: true) }
                Button("Remove Everything After Playhead") { model.removeFootage(before: false) }
                Text("Split (⌘B) cuts the clip at the playhead. Select a piece and press ⌫ to remove it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder
    private var selectionSection: some View {
        switch model.selection {
        case .zoom(let id):
            if let zoom = model.zoomBinding(id) {
                Section("Zoom") {
                    slider("Amount", zoom.scale, 1.1...4)
                    slider("Ease", zoom.ease, 0...1.5)
                    Button("Delete Zoom", role: .destructive) { model.deleteSelection() }
                }
            }
        case .highlight(let id):
            if let highlight = model.highlightBinding(id) {
                Section("Highlight") {
                    Picker("Style", selection: highlight.style) {
                        Text("Spotlight").tag("spotlight")
                        Text("Outline").tag("outline")
                        Text("Both").tag("both")
                    }
                    if highlight.wrappedValue.style != "outline" {
                        slider("Dim", highlight.dim, 0.1...0.95)
                    }
                    if highlight.wrappedValue.style != "spotlight" {
                        ColorPicker("Outline colour", selection: Binding(
                            get: { Color(hex: highlight.wrappedValue.color) },
                            set: { highlight.wrappedValue.color = $0.hex }
                        ))
                    }
                    slider("Corners", highlight.cornerRadius, 0...0.12)
                    Button("Delete Highlight", role: .destructive) { model.deleteSelection() }
                }
            }
        case .clip(let id):
            if let i = model.spans.firstIndex(where: { $0.id == id }) {
                let span = model.spans[i]
                Section("Clip") {
                    LabeledContent("Source", value: model.clipName(span))
                    LabeledContent("Length", value: timeString(span.length))
                    HStack {
                        Button("Move Earlier") { model.moveClip(id, by: -1) }.disabled(i == 0)
                        Button("Move Later") { model.moveClip(id, by: 1) }.disabled(i == model.spans.count - 1)
                    }
                    Button("Delete Clip", role: .destructive) { model.deleteSelection() }
                        .disabled(model.spans.count < 2)
                }
            }
        case nil:
            EmptyView()
        }
    }

    private func slider(_ title: String, _ value: Binding<Double>, _ range: ClosedRange<Double>) -> some View {
        LabeledContent(title) {
            Slider(value: value, in: range).frame(width: 150)
        }
    }
}

extension Color {
    init(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") { s.removeFirst() }
        let v = UInt64(s.prefix(6), radix: 16) ?? 0
        self.init(
            .sRGB,
            red: Double((v >> 16) & 0xFF) / 255,
            green: Double((v >> 8) & 0xFF) / 255,
            blue: Double(v & 0xFF) / 255
        )
    }

    var hex: String {
        let c = NSColor(self).usingColorSpace(.sRGB) ?? .black
        return String(
            format: "#%02X%02X%02X",
            Int((c.redComponent * 255).rounded()),
            Int((c.greenComponent * 255).rounded()),
            Int((c.blueComponent * 255).rounded())
        )
    }
}
