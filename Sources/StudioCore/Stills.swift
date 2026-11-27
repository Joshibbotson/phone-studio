import AVFoundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

public extension Project {
    /// A screenshot mock-up: the "recording" is a single image.
    var isStill: Bool {
        ["png", "jpg", "jpeg", "heic", "webp", "tif", "tiff", "bmp", "gif"]
            .contains((screen.file as NSString).pathExtension.lowercased())
    }

    /// Every screenshot in a mock-up project.
    var screenshotFiles: [String] { screenshots.isEmpty ? [screen.file] : screenshots }
}

public enum StillRenderer {
    /// Loads a screenshot (the first one unless `file` says otherwise) and a renderer sized for it.
    public static func load(
        projectDir: URL, project: Project, file: String? = nil
    ) throws -> (renderer: Renderer, screenshot: CGImage) {
        let url = ProjectStore.resolve(file ?? project.screenshotFiles[0], in: projectDir)
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            throw StudioError("Could not read the screenshot at \(url.path)")
        }
        let renderer = Renderer(
            project: project, baseURL: projectDir,
            screenSize: CGSize(width: image.width, height: image.height)
        )
        return (renderer, image)
    }

    public static func render(projectDir: URL, project: Project, file: String? = nil) throws -> CGImage {
        let (renderer, screenshot) = try load(projectDir: projectDir, project: project, file: file)
        guard let image = renderer.still(screen: screenshot) else {
            throw StudioError("Could not render the mock-up")
        }
        return image
    }
}

enum Tools {
    static func find(_ name: String) -> URL? {
        let dirs = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"]
            + (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        for dir in dirs {
            let url = URL(fileURLWithPath: dir).appendingPathComponent(name)
            if FileManager.default.isExecutableFile(atPath: url.path) { return url }
        }
        return nil
    }

    static func run(_ tool: URL, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = tool
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        let errors = Pipe()
        process.standardError = errors
        try process.run()
        let data = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw StudioError("\(tool.lastPathComponent) failed: \(text.suffix(400))")
        }
    }
}

public enum ImageWriter {
    public static let formats = ["png", "jpg", "webp"]

    /// Writes PNG, JPEG or WebP, chosen by the file extension. `quality` is 0...1 and applies to JPEG and WebP;
    /// WebP at 1 is lossless.
    public static func write(_ image: CGImage, to url: URL, quality: Double = 0.9) throws {
        let q = min(max(quality, 0.05), 1)
        switch url.pathExtension.lowercased() {
        case "png":
            try encode(image, to: url, type: .png, properties: [:])
        case "jpg", "jpeg":
            // JPEG has no transparency, so a transparent background becomes white.
            try encode(flattened(image), to: url, type: .jpeg, properties: [kCGImageDestinationLossyCompressionQuality: q])
        case "webp":
            // macOS can read WebP but not write it, so this goes through cwebp or ffmpeg.
            let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
            defer { try? FileManager.default.removeItem(at: temp) }
            try encode(image, to: temp, type: .png, properties: [:])
            try? FileManager.default.removeItem(at: url)
            let percent = String(Int((q * 100).rounded()))
            if let cwebp = Tools.find("cwebp") {
                try Tools.run(cwebp, (q >= 1 ? ["-lossless"] : ["-q", percent]) + ["-m", "6", "-quiet", temp.path, "-o", url.path])
            } else if let ffmpeg = Tools.find("ffmpeg") {
                try Tools.run(ffmpeg, ["-y", "-v", "error", "-i", temp.path, "-c:v", "libwebp"]
                    + (q >= 1 ? ["-lossless", "1"] : ["-quality", percent]) + [url.path])
            } else {
                throw StudioError("WebP export needs cwebp or ffmpeg. Install one with: brew install webp")
            }
        default:
            throw StudioError("Unsupported image type .\(url.pathExtension). Use png, jpg or webp.")
        }
    }

    private static func encode(_ image: CGImage, to url: URL, type: UTType, properties: [CFString: Any]) throws {
        guard let dst = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else {
            throw StudioError("Could not write \(url.path)")
        }
        CGImageDestinationAddImage(dst, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(dst) else { throw StudioError("Could not write \(url.path)") }
    }

    private static func flattened(_ image: CGImage) -> CGImage {
        guard let ctx = CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return image }
        let rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(rect)
        ctx.draw(image, in: rect)
        return ctx.makeImage() ?? image
    }
}

/// Small, sharp files for embedding in a web page.
public enum WebExporter {
    public struct Options: Sendable {
        /// Longest side of the video in pixels. The project is rendered at this size, not shrunk afterwards.
        public var longSide = 1280
        public var fps = 30
        /// Autoplaying web video has to be muted, so audio is dropped unless asked for.
        public var audio = false

        public init(longSide: Int = 1280, fps: Int = 30, audio: Bool = false) {
            self.longSide = longSide
            self.fps = fps
            self.audio = audio
        }
    }

    /// Returns the files written. An opaque project gives one H.264 .mp4. A transparent one gives a VP9 .webm
    /// (Chrome, Firefox, Edge) and an HEVC .mov (Safari), because no single format plays with alpha everywhere.
    public static func export(
        projectDir: URL, project: Project, to url: URL, options: Options = Options(),
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> [URL] {
        guard let ffmpeg = Tools.find("ffmpeg") else {
            throw StudioError("Web export needs ffmpeg. Install it with: brew install ffmpeg")
        }
        var p = project
        let k = min(1, Double(options.longSide) / Double(max(p.canvas.width, p.canvas.height)))
        // Encoders want even dimensions.
        p.canvas.width = max(2, Int((Double(p.canvas.width) * k / 2).rounded()) * 2)
        p.canvas.height = max(2, Int((Double(p.canvas.height) * k / 2).rounded()) * 2)
        p.canvas.fps = min(p.canvas.fps, options.fps)

        let base = url.deletingPathExtension()
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("phonestudio-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temp) }

        if p.isTransparent {
            p.alphaCodec = "prores"
            let master = temp.appendingPathExtension("mov")
            try await Exporter.export(try await SessionBuilder.build(projectDir: projectDir, project: p), to: master) {
                progress?($0 * 0.4)
            }
            let webm = base.appendingPathExtension("webm")
            try Tools.run(ffmpeg, [
                "-y", "-v", "error", "-i", master.path, "-c:v", "libvpx-vp9", "-pix_fmt", "yuva420p",
                "-crf", "30", "-b:v", "0", "-row-mt", "1", "-deadline", "good", "-cpu-used", "2", "-an", webm.path,
            ])
            progress?(0.7)
            p.alphaCodec = "hevc"
            let mov = base.appendingPathExtension("mov")
            try await Exporter.export(try await SessionBuilder.build(projectDir: projectDir, project: p), to: mov) {
                progress?(0.7 + $0 * 0.3)
            }
            return [webm, mov]
        }

        let master = temp.appendingPathExtension("mp4")
        try await Exporter.export(try await SessionBuilder.build(projectDir: projectDir, project: p), to: master) {
            progress?($0 * 0.6)
        }
        let mp4 = base.appendingPathExtension("mp4")
        // Software x264 at a quality target beats the hardware encoder at these sizes;
        // faststart puts the index first so playback can begin before the download ends.
        try Tools.run(ffmpeg, [
            "-y", "-v", "error", "-i", master.path, "-c:v", "libx264", "-preset", "slow", "-crf", "23",
            "-pix_fmt", "yuv420p", "-movflags", "+faststart",
        ] + (options.audio ? ["-c:a", "aac", "-b:a", "128k"] : ["-an"]) + [mp4.path])
        progress?(1)
        return [mp4]
    }
}
