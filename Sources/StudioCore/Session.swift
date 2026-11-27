import AVFoundation
import CoreImage
import ImageIO
import UniformTypeIdentifiers

/// Carries the renderer and track IDs to the compositor. There is one per clip.
final class StudioInstruction: NSObject, AVVideoCompositionInstructionProtocol {
    let timeRange: CMTimeRange
    let enablePostProcessing = false
    let containsTweening = true
    let requiredSourceTrackIDs: [NSValue]?
    let passthroughTrackID = kCMPersistentTrackID_Invalid
    let renderer: Renderer
    let screenTrack: CMPersistentTrackID
    let cameraTrack: CMPersistentTrackID?
    /// Orientation of this clip's video.
    let screenTransform: CGAffineTransform

    init(timeRange: CMTimeRange, renderer: Renderer, screenTrack: CMPersistentTrackID,
         cameraTrack: CMPersistentTrackID?, screenTransform: CGAffineTransform) {
        self.timeRange = timeRange
        self.renderer = renderer
        self.screenTrack = screenTrack
        self.cameraTrack = cameraTrack
        self.screenTransform = screenTransform
        requiredSourceTrackIDs = ([screenTrack] + (cameraTrack.map { [$0] } ?? [])).map { NSNumber(value: $0) }
    }
}

final class StudioCompositor: NSObject, AVVideoCompositing, @unchecked Sendable {
    private let queue = DispatchQueue(label: "phonestudio.compositor")

    let sourcePixelBufferAttributes: [String: any Sendable]? = [
        kCVPixelBufferPixelFormatTypeKey as String: [kCVPixelFormatType_32BGRA],
        kCVPixelBufferMetalCompatibilityKey as String: true,
    ]
    let requiredPixelBufferAttributesForRenderContext: [String: any Sendable] = [
        kCVPixelBufferPixelFormatTypeKey as String: [kCVPixelFormatType_32BGRA],
        kCVPixelBufferMetalCompatibilityKey as String: true,
    ]

    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}

    func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        queue.async {
            guard let instruction = request.videoCompositionInstruction as? StudioInstruction,
                  let dst = request.renderContext.newPixelBuffer() else {
                request.finish(with: StudioError("Compositor could not start a frame"))
                return
            }
            instruction.renderer.render(
                screen: request.sourceFrame(byTrackID: instruction.screenTrack),
                camera: instruction.cameraTrack.flatMap { request.sourceFrame(byTrackID: $0) },
                time: request.compositionTime.seconds,
                into: dst, screenTransform: instruction.screenTransform
            )
            request.finish(withComposedVideoFrame: dst)
        }
    }
}

/// A project turned into something AVFoundation can play, scrub and export.
public struct StudioSession: @unchecked Sendable {
    public let composition: AVMutableComposition
    public let videoComposition: AVMutableVideoComposition
    public let renderer: Renderer
    /// Length of the whole screen recording.
    public let screenDuration: Double
    /// For a project that only has a trim, the trim start: add it to a time on the edited timeline to
    /// get the time in the screen recording. Zero for a project with clips.
    public let trimStart: Double
    /// Length of the edited timeline.
    public let duration: Double
    /// Where each clip sits on the edited timeline.
    public let spans: [ClipSpan]
    /// Length of every video the clips use, keyed by its `file` ("" is the screen recording).
    public let sourceDurations: [String: Double]
    /// Preset for an alpha export, or nil for a normal opaque one.
    public let alphaPreset: String?

    /// Transparent exports have to be QuickTime movies.
    public var fileExtension: String { alphaPreset == nil ? "mp4" : "mov" }
}

public enum SessionBuilder {
    private struct Source {
        /// Tracks stop working once their asset is gone, so it is kept with them.
        let asset: AVURLAsset
        let video: AVAssetTrack
        let audio: [AVAssetTrack]
        let transform: CGAffineTransform
        let size: CGSize
        let duration: Double
    }

    private static func source(_ url: URL, what: String) async throws -> Source {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw StudioError("\(what) not found at \(url.path)")
        }
        let asset = AVURLAsset(url: url)
        guard let video = try await asset.loadTracks(withMediaType: .video).first else {
            throw StudioError("\(url.lastPathComponent) has no video track")
        }
        let (natural, transform, range) = try await video.load(.naturalSize, .preferredTransform, .timeRange)
        let oriented = CGRect(origin: .zero, size: natural).applying(transform).size
        return Source(
            asset: asset, video: video, audio: try await asset.loadTracks(withMediaType: .audio), transform: transform,
            size: CGSize(width: abs(oriented.width), height: abs(oriented.height)), duration: range.end.seconds
        )
    }

    /// `preview` draws a checkerboard behind transparent backgrounds so the editor has something to show.
    public static func build(projectDir: URL, project original: Project, preview: Bool = false) async throws -> StudioSession {
        let (project, shift) = original.withClips()
        let screen = try await source(ProjectStore.resolve(project.screen.file, in: projectDir), what: "Screen recording")
        var sources = ["": screen]

        let scale: CMTimeScale = 600
        func time(_ s: Double) -> CMTime { CMTime(seconds: s, preferredTimescale: scale) }

        let composition = AVMutableComposition()
        func addTrack(_ type: AVMediaType) throws -> AVMutableCompositionTrack {
            guard let track = composition.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw StudioError("Could not create a track")
            }
            return track
        }
        let compScreen = try addTrack(.video)
        /// Sound that belongs to the clips themselves.
        var clipAudio: [AVMutableCompositionTrack] = []

        // The camera and microphone were recorded alongside the screen, so they are cut wherever it is.
        var assets: [AVURLAsset] = []
        var camera: (video: AVAssetTrack, audio: [AVAssetTrack], offset: Double)?
        var cameraTransform = CGAffineTransform.identity
        var compCamera: AVMutableCompositionTrack?
        var compCameraAudio: [AVMutableCompositionTrack] = []
        if let cam = project.camera {
            let url = ProjectStore.resolve(cam.file, in: projectDir)
            let asset = AVURLAsset(url: url)
            assets.append(asset)
            if FileManager.default.fileExists(atPath: url.path),
               let track = try await asset.loadTracks(withMediaType: .video).first {
                cameraTransform = try await track.load(.preferredTransform)
                camera = (track, try await asset.loadTracks(withMediaType: .audio), cam.offset)
                compCamera = try addTrack(.video)
                compCameraAudio = try camera!.audio.map { _ in try addTrack(.audio) }
            }
        }
        var mic: (audio: [AVAssetTrack], offset: Double)?
        var compMic: [AVMutableCompositionTrack] = []
        if let m = project.mic {
            let url = ProjectStore.resolve(m.file, in: projectDir)
            if FileManager.default.fileExists(atPath: url.path) {
                let asset = AVURLAsset(url: url)
                assets.append(asset)
                mic = (try await asset.loadTracks(withMediaType: .audio), m.offset)
                compMic = try mic!.audio.map { _ in try addTrack(.audio) }
            }
        }

        /// Places the part of `track` that overlaps `from..<to` of the screen recording, which sits at `at`.
        /// `offset` is how long after the screen recording the track started.
        func insert(
            _ track: AVAssetTrack, offset: Double, from: Double, to: Double, at: CMTime,
            into dst: AVMutableCompositionTrack
        ) async throws {
            let range = try await track.load(.timeRange)
            let a = max(from - offset, range.start.seconds), b = min(to - offset, range.end.seconds)
            guard b - a > 0.02 else { return }
            try dst.insertTimeRange(CMTimeRange(start: time(a), end: time(b)), of: track, at: at + time(a + offset - from))
        }

        let renderer = Renderer(
            project: project, baseURL: projectDir, screenSize: screen.size,
            screenTransform: screen.transform, cameraTransform: cameraTransform, preview: preview
        )
        var instructions: [StudioInstruction] = []
        var spans: [ClipSpan] = []
        var cursor = CMTime.zero
        for clip in project.clips {
            let key = clip.file ?? ""
            if sources[key] == nil {
                sources[key] = try await source(ProjectStore.resolve(key, in: projectDir), what: "Clip")
            }
            let src = sources[key]!
            let start = min(max(clip.start, 0), max(src.duration - 0.05, 0))
            let end = max(min(clip.end ?? src.duration, src.duration), start + 0.05)
            let range = CMTimeRange(start: time(start), end: time(end))
            try compScreen.insertTimeRange(range, of: src.video, at: cursor)
            for (i, track) in src.audio.enumerated() {
                if i == clipAudio.count { clipAudio.append(try addTrack(.audio)) }
                try await insert(track, offset: 0, from: start, to: end, at: cursor, into: clipAudio[i])
            }
            if clip.file == nil {
                if let camera, let compCamera {
                    try await insert(camera.video, offset: camera.offset, from: start, to: end, at: cursor, into: compCamera)
                    for (track, dst) in zip(camera.audio, compCameraAudio) {
                        try await insert(track, offset: camera.offset, from: start, to: end, at: cursor, into: dst)
                    }
                }
                if let mic {
                    for (track, dst) in zip(mic.audio, compMic) {
                        try await insert(track, offset: mic.offset, from: start, to: end, at: cursor, into: dst)
                    }
                }
            }
            instructions.append(StudioInstruction(
                timeRange: CMTimeRange(start: cursor, duration: range.duration), renderer: renderer,
                screenTrack: compScreen.trackID, cameraTrack: compCamera?.trackID, screenTransform: src.transform
            ))
            spans.append(ClipSpan(
                id: clip.id, file: clip.file, start: cursor.seconds, length: range.duration.seconds, sourceStart: start
            ))
            cursor = cursor + range.duration
        }
        // Tracks that ended up with nothing in them stop the export.
        for track in composition.tracks where track.segments.isEmpty { composition.removeTrack(track) }
        let cameraID = compCamera.flatMap { cam in composition.tracks.contains(cam) ? cam.trackID : nil }
        if cameraID == nil, compCamera != nil {
            instructions = instructions.map {
                StudioInstruction(timeRange: $0.timeRange, renderer: renderer, screenTrack: $0.screenTrack,
                                  cameraTrack: nil, screenTransform: $0.screenTransform)
            }
        }

        withExtendedLifetime(assets) {}

        let video = AVMutableVideoComposition()
        video.customVideoCompositorClass = StudioCompositor.self
        video.renderSize = project.canvas.size
        video.frameDuration = CMTime(value: 1, timescale: CMTimeScale(max(project.canvas.fps, 1)))
        video.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        video.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        video.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
        video.instructions = instructions

        return StudioSession(
            composition: composition, videoComposition: video, renderer: renderer,
            screenDuration: screen.duration, trimStart: shift, duration: cursor.seconds,
            spans: spans, sourceDurations: sources.mapValues(\.duration),
            alphaPreset: !project.isTransparent ? nil
                : project.alphaCodec == "prores" ? AVAssetExportPresetAppleProRes4444LPCM
                : AVAssetExportPresetHEVCHighestQualityWithAlpha
        )
    }
}

public enum Exporter {
    public static func export(
        _ session: StudioSession, to url: URL, progress: (@Sendable (Double) -> Void)? = nil
    ) async throws {
        try? FileManager.default.removeItem(at: url)
        let preset = session.alphaPreset ?? AVAssetExportPresetHighestQuality
        guard let export = AVAssetExportSession(asset: session.composition, presetName: preset) else {
            throw StudioError("Could not create an export session")
        }
        export.videoComposition = session.videoComposition
        export.outputURL = url
        export.outputFileType = session.alphaPreset == nil ? .mp4 : .mov
        export.shouldOptimizeForNetworkUse = true

        let ticker = Task {
            while !Task.isCancelled {
                progress?(Double(export.progress))
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            export.exportAsynchronously { c.resume() }
        }
        ticker.cancel()
        guard export.status == .completed else {
            throw export.error ?? StudioError("Export did not complete")
        }
        progress?(1)
    }

    /// Renders one frame. `time` is in the project's own times: the edited timeline, or the screen
    /// recording for a project that only has a trim.
    public static func frame(_ session: StudioSession, at time: Double) async throws -> CGImage {
        let generator = AVAssetImageGenerator(asset: session.composition)
        generator.videoComposition = session.videoComposition
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let t = min(max(time - session.trimStart, 0), max(session.duration - 0.02, 0))
        return try await generator.image(at: CMTime(seconds: t, preferredTimescale: 600)).image
    }

    public static func writePNG(_ image: CGImage, to url: URL) throws {
        guard let dst = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw StudioError("Could not write \(url.path)")
        }
        CGImageDestinationAddImage(dst, image, nil)
        guard CGImageDestinationFinalize(dst) else { throw StudioError("Could not write \(url.path)") }
    }
}
