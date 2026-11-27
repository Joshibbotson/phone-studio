import AppKit
import StudioCore
import SwiftUI

/// Canvas, background and phone settings, shared by the video editor and the screenshot mock-up editor.
struct StyleSections: View {
    @Binding var project: Project
    let dir: URL
    let still: Bool

    private let videoSizes: [(String, Int, Int)] = [
        ("Vertical 9:16", 1080, 1920), ("Portrait 4:5", 1080, 1350),
        ("Square 1:1", 1080, 1080), ("Landscape 16:9", 1920, 1080),
    ]
    private let finishes: [(String, String)] = [
        ("Black", "#3B3B3D"), ("Natural", "#A39E94"), ("White", "#E6E4DF"),
        ("Desert", "#C8B39E"), ("Blue", "#3D4A63"), ("Orange", "#D9773D"),
    ]
    private let gradients: [[String]] = [
        ["#4F46E5", "#EC4899"], ["#0EA5E9", "#22D3EE"], ["#F97316", "#FACC15"],
        ["#10B981", "#065F46"], ["#111827", "#4B5563"], ["#F5F5F4", "#D6D3D1"],
    ]

    private var sizes: [(String, Int, Int)] {
        still ? videoSizes + [("App Store 6.9\"", 1320, 2868), ("App Store 6.5\"", 1284, 2778)] : videoSizes
    }

    private func dimension(_ path: WritableKeyPath<StudioCore.Canvas, Int>) -> Binding<Int> {
        Binding(
            get: { project.canvas[keyPath: path] },
            set: { project.canvas[keyPath: path] = min(max($0, 64), 8192) }
        )
    }

    var body: some View {
        Group {
            Section("Canvas") {
                Picker("Size", selection: Binding(
                    get: {
                        let key = "\(project.canvas.width)x\(project.canvas.height)"
                        return sizes.contains { "\($0.1)x\($0.2)" == key } ? key : "custom"
                    },
                    set: { value in
                        if let c = sizes.first(where: { "\($0.1)x\($0.2)" == value }) {
                            project.canvas.width = c.1
                            project.canvas.height = c.2
                        }
                    }
                )) {
                    ForEach(sizes, id: \.0) { Text($0.0).tag("\($0.1)x\($0.2)") }
                    if !sizes.contains(where: { $0.1 == project.canvas.width && $0.2 == project.canvas.height }) {
                        Text("Custom").tag("custom")
                    }
                }
                if still {
                    LabeledContent("Pixels") {
                        HStack(spacing: 4) {
                            TextField("Width", value: dimension(\.width), format: .number.grouping(.never))
                            Text("×")
                            TextField("Height", value: dimension(\.height), format: .number.grouping(.never))
                        }
                        .labelsHidden()
                        .frame(width: 150)
                    }
                }
            }

            Section("Background") {
                Picker("Type", selection: $project.background.kind) {
                    Text("Gradient").tag("gradient")
                    Text("Solid").tag("solid")
                    Text("Image").tag("image")
                    Text("None").tag("transparent")
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                if project.background.kind == "transparent" {
                    Text(still
                        ? "Exports with a transparent background as PNG or WebP. JPG has no transparency, so it gets white."
                        : "Exports with a transparent background, ready to layer over other footage.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if !still {
                        Picker("Format", selection: $project.alphaCodec) {
                            Text("HEVC with alpha (small)").tag("hevc")
                            Text("ProRes 4444 (large)").tag("prores")
                        }
                    }
                } else if project.background.kind == "image" {
                    Button("Choose Image…") { chooseImage() }
                    if let image = project.background.image {
                        Text(URL(fileURLWithPath: image).lastPathComponent).font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    HStack(spacing: 8) {
                        ForEach(gradients, id: \.self) { colors in
                            Button {
                                project.background.colors = colors
                            } label: {
                                LinearGradient(
                                    colors: project.background.kind == "solid"
                                        ? [Color(hex: colors[0])] : colors.map { Color(hex: $0) },
                                    startPoint: .topLeading, endPoint: .bottomTrailing
                                )
                                .frame(width: 30, height: 30)
                                .clipShape(RoundedRectangle(cornerRadius: 7))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    ColorPicker("Colour", selection: colorBinding(0))
                    if project.background.kind == "gradient" {
                        ColorPicker("Second colour", selection: colorBinding(1))
                        slider("Angle", $project.background.angle, 0...360)
                    }
                }
            }

            Section("iPhone") {
                Toggle("Show phone body", isOn: $project.device.frame)
                if project.device.frame {
                    if let image = project.device.frameImage {
                        LabeledContent("Frame image") {
                            Text(URL(fileURLWithPath: image).lastPathComponent).lineLimit(1)
                        }
                        Button("Use Built-in Phone") { project.device.frameImage = nil }
                    } else {
                        Toggle("Dynamic Island", isOn: $project.device.island)
                        HStack(spacing: 8) {
                            ForEach(finishes, id: \.0) { finish in
                                Button {
                                    project.device.color = finish.1
                                } label: {
                                    Circle()
                                        .fill(Color(hex: finish.1))
                                        .frame(width: 24, height: 24)
                                        .overlay(Circle().stroke(.white.opacity(
                                            project.device.color == finish.1 ? 0.9 : 0.2
                                        ), lineWidth: 1.5))
                                }
                                .buttonStyle(.plain)
                                .help(finish.0)
                            }
                        }
                        ColorPicker("Body colour", selection: Binding(
                            get: { Color(hex: project.device.color) },
                            set: { project.device.color = $0.hex }
                        ))
                        Button("Use Frame Image…") { chooseFrameImage() }
                            .help("A PNG of a phone with a transparent screen, such as Apple's product bezels")
                    }
                }
                slider("Size", $project.device.scale, 0.4...1)
                slider("Shadow", $project.device.shadow, 0...1)
                slider("Left / right", $project.device.offsetX, -0.4...0.4)
                slider("Up / down", $project.device.offsetY, -0.4...0.4)
            }
        }
    }

    private func slider(_ title: String, _ value: Binding<Double>, _ range: ClosedRange<Double>) -> some View {
        LabeledContent(title) {
            Slider(value: value, in: range).frame(width: 150)
        }
    }

    private func colorBinding(_ index: Int) -> Binding<Color> {
        Binding(
            get: {
                let colors = project.background.colors
                return Color(hex: index < colors.count ? colors[index] : colors.last ?? "#000000")
            },
            set: { color in
                var colors = project.background.colors
                while colors.count <= index { colors.append(colors.last ?? "#000000") }
                colors[index] = color.hex
                project.background.colors = colors
            }
        )
    }

    private func chooseFrameImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png]
        panel.message = "Choose a PNG of a phone with a transparent screen area"
        guard panel.runModal() == .OK, let src = panel.url else { return }
        // A fresh name each time so the renderer never shows a previously loaded frame.
        let name = "frame-\(Int(Date().timeIntervalSince1970)).png"
        do {
            try FileManager.default.copyItem(at: src, to: dir.appendingPathComponent(name))
            project.device.frameImage = name
        } catch {
            project.device.frameImage = src.path
        }
    }

    private func chooseImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        guard panel.runModal() == .OK, let src = panel.url else { return }
        // Copied into the project so it keeps working if the original moves.
        let name = "background." + src.pathExtension
        let dst = dir.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: dst)
        do {
            try FileManager.default.copyItem(at: src, to: dst)
            project.background.image = name
        } catch {
            project.background.image = src.path
        }
    }
}
