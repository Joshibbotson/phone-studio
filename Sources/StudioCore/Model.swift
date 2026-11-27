import CoreGraphics
import Foundation

// The project file (project.json inside a .phonestudio folder).
// Every field except `screen` is optional when decoding, so hand-written or
// agent-written JSON only needs to list what it changes.
// A project with `clips` is an edited timeline: the clips play one after another, and zoom and
// highlight times are seconds on that edited timeline. A project without clips is the whole screen
// recording cut down by `trim`, and its times are seconds in the recording (before trim).
// All screen positions are normalised 0...1 with the origin at the top left.

extension KeyedDecodingContainer {
    func val<T: Decodable>(_ key: Key, _ fallback: @autoclosure () -> T) throws -> T {
        try decodeIfPresent(T.self, forKey: key) ?? fallback()
    }
}

public struct MediaRef: Codable, Equatable {
    /// Path relative to the project folder, or absolute.
    public var file: String
    /// Seconds after the screen recording started that this media started.
    public var offset: Double = 0

    public init(file: String, offset: Double = 0) {
        self.file = file
        self.offset = offset
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        file = try c.decode(String.self, forKey: .file)
        offset = try c.val(.offset, 0)
    }
}

public struct Canvas: Codable, Equatable {
    public var width = 1080
    public var height = 1920
    public var fps = 60

    public init() {}
    public init(width: Int, height: Int, fps: Int = 60) {
        self.width = width
        self.height = height
        self.fps = fps
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        width = try c.val(.width, 1080)
        height = try c.val(.height, 1920)
        fps = try c.val(.fps, 60)
    }

    public var size: CGSize { CGSize(width: width, height: height) }
}

public struct Background: Codable, Equatable {
    /// "gradient", "solid", "image" or "transparent" (exports with an alpha channel)
    public var kind = "gradient"
    /// Hex colours. Solid uses the first one.
    public var colors = ["#4F46E5", "#EC4899"]
    /// CSS-style angle: 0 points up, 90 right, 180 down.
    public var angle: Double = 135
    /// Image path for kind "image", relative to the project folder or absolute.
    public var image: String?

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = try c.val(.kind, "gradient")
        colors = try c.val(.colors, ["#4F46E5", "#EC4899"])
        angle = try c.val(.angle, 135)
        image = try c.decodeIfPresent(String.self, forKey: .image)
    }
}

public struct DeviceStyle: Codable, Equatable {
    /// Draw the iPhone body around the recording.
    public var frame = true
    /// Colour of the metal band (hex). Ignored when `frameImage` is set.
    public var color = "#3B3B3D"
    /// Optional PNG of a phone with a transparent screen area, used instead of the drawn body.
    /// Path relative to the project folder, or absolute.
    public var frameImage: String?
    /// How much of the canvas the phone may fill, 0...1.
    public var scale: Double = 0.82
    /// Shift from the centre as a fraction of the canvas. Positive y is down.
    public var offsetX: Double = 0
    public var offsetY: Double = 0
    /// Draw the Dynamic Island (portrait recordings only).
    public var island = true
    /// Shadow strength, 0...1.
    public var shadow: Double = 0.6
    /// Screen corner radius as a fraction of the screen's short side. Nil picks a sensible default.
    public var cornerRadius: Double?

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        frame = try c.val(.frame, true)
        color = try c.val(.color, "#3B3B3D")
        frameImage = try c.decodeIfPresent(String.self, forKey: .frameImage)
        scale = try c.val(.scale, 0.82)
        offsetX = try c.val(.offsetX, 0)
        offsetY = try c.val(.offsetY, 0)
        island = try c.val(.island, true)
        shadow = try c.val(.shadow, 0.6)
        cornerRadius = try c.decodeIfPresent(Double.self, forKey: .cornerRadius)
    }
}

public struct CameraBubble: Codable, Equatable {
    public var visible = true
    /// "bottomLeft", "bottomRight", "topLeft" or "topRight"
    public var position = "bottomRight"
    /// Diameter as a fraction of the canvas's short side.
    public var size: Double = 0.28
    /// 0.5 is a circle, smaller values give a rounded square.
    public var roundness: Double = 0.5
    public var mirror = true

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        visible = try c.val(.visible, true)
        position = try c.val(.position, "bottomRight")
        size = try c.val(.size, 0.28)
        roundness = try c.val(.roundness, 0.5)
        mirror = try c.val(.mirror, true)
    }
}

public struct Trim: Codable, Equatable {
    public var start: Double = 0
    /// Nil means the end of the recording.
    public var end: Double?

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        start = try c.val(.start, 0)
        end = try c.decodeIfPresent(Double.self, forKey: .end)
    }
}

/// One piece of video on the edited timeline.
public struct Clip: Codable, Equatable, Identifiable {
    public var id = UUID().uuidString
    /// The video this clip comes from, relative to the project folder or absolute. Nil is the screen recording.
    public var file: String?
    /// The part of that video to play, in its own seconds. A nil end is the end of the video.
    public var start: Double = 0
    public var end: Double?

    public init(file: String? = nil, start: Double = 0, end: Double? = nil) {
        self.file = file
        self.start = start
        self.end = end
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.val(.id, UUID().uuidString)
        file = try c.decodeIfPresent(String.self, forKey: .file)
        start = try c.val(.start, 0)
        end = try c.decodeIfPresent(Double.self, forKey: .end)
    }
}

public struct Zoom: Codable, Equatable, Identifiable {
    public var id = UUID().uuidString
    public var start: Double
    public var end: Double
    /// Magnification at full zoom.
    public var scale: Double = 1.8
    /// Point on the phone screen to zoom toward.
    public var x: Double = 0.5
    public var y: Double = 0.5
    /// Seconds the camera takes to settle into the zoom, and to settle back out before `end`.
    public var ease: Double = 0.9

    public init(start: Double, end: Double) {
        self.start = start
        self.end = end
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.val(.id, UUID().uuidString)
        start = try c.decode(Double.self, forKey: .start)
        end = try c.decode(Double.self, forKey: .end)
        scale = try c.val(.scale, 1.8)
        x = try c.val(.x, 0.5)
        y = try c.val(.y, 0.5)
        ease = try c.val(.ease, 0.9)
    }
}

public struct Highlight: Codable, Equatable, Identifiable {
    public var id = UUID().uuidString
    public var start: Double
    public var end: Double
    /// Region of the phone screen, top-left origin.
    public var x: Double = 0.1
    public var y: Double = 0.4
    public var w: Double = 0.8
    public var h: Double = 0.12
    /// "spotlight" dims everything else, "outline" draws a border, "both" does both.
    public var style = "spotlight"
    /// How dark the rest of the screen gets, 0...1.
    public var dim: Double = 0.65
    /// Outline colour (hex).
    public var color = "#FFD60A"
    /// Corner radius as a fraction of the screen width.
    public var cornerRadius: Double = 0.03
    /// Fade in/out seconds.
    public var fade: Double = 0.3

    public init(start: Double, end: Double) {
        self.start = start
        self.end = end
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.val(.id, UUID().uuidString)
        start = try c.decode(Double.self, forKey: .start)
        end = try c.decode(Double.self, forKey: .end)
        x = try c.val(.x, 0.1)
        y = try c.val(.y, 0.4)
        w = try c.val(.w, 0.8)
        h = try c.val(.h, 0.12)
        style = try c.val(.style, "spotlight")
        dim = try c.val(.dim, 0.65)
        color = try c.val(.color, "#FFD60A")
        cornerRadius = try c.val(.cornerRadius, 0.03)
        fade = try c.val(.fade, 0.3)
    }
}

public struct Project: Codable, Equatable {
    public var version = 1
    public var screen: MediaRef
    public var camera: MediaRef?
    public var mic: MediaRef?
    public var canvas = Canvas()
    public var background = Background()
    public var device = DeviceStyle()
    public var cameraBubble = CameraBubble()
    /// Only read when there are no clips.
    public var trim = Trim()
    /// The edited timeline. Empty means the screen recording, cut down by `trim`.
    public var clips: [Clip] = []
    /// Mock-up projects: every screenshot in the set, the first being `screen`. Empty means just `screen`.
    public var screenshots: [String] = []
    public var zooms: [Zoom] = []
    public var highlights: [Highlight] = []
    /// Codec for transparent exports: "hevc" (small, HEVC with alpha) or "prores" (ProRes 4444, widest editor support).
    public var alphaCodec = "hevc"

    public var isTransparent: Bool { background.kind == "transparent" }

    public init(screen: MediaRef) {
        self.screen = screen
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.val(.version, 1)
        screen = try c.decode(MediaRef.self, forKey: .screen)
        camera = try c.decodeIfPresent(MediaRef.self, forKey: .camera)
        mic = try c.decodeIfPresent(MediaRef.self, forKey: .mic)
        canvas = try c.val(.canvas, Canvas())
        background = try c.val(.background, Background())
        device = try c.val(.device, DeviceStyle())
        cameraBubble = try c.val(.cameraBubble, CameraBubble())
        trim = try c.val(.trim, Trim())
        clips = try c.val(.clips, [])
        screenshots = try c.val(.screenshots, [])
        zooms = try c.val(.zooms, [])
        highlights = try c.val(.highlights, [])
        alphaCodec = try c.val(.alphaCodec, "hevc")
    }
}

public struct StudioError: LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public enum ProjectStore {
    public static let fileName = "project.json"

    public static func load(_ dir: URL) throws -> Project {
        let data = try Data(contentsOf: dir.appendingPathComponent(fileName))
        return try JSONDecoder().decode(Project.self, from: data)
    }

    public static func save(_ project: Project, to dir: URL) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try enc.encode(project).write(to: dir.appendingPathComponent(fileName), options: .atomic)
    }

    public static func resolve(_ path: String, in dir: URL) -> URL {
        path.hasPrefix("/") ? URL(fileURLWithPath: path) : dir.appendingPathComponent(path)
    }
}

func parseHex(_ hex: String) -> (r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat) {
    var s = hex.trimmingCharacters(in: .whitespaces)
    if s.hasPrefix("#") { s.removeFirst() }
    if s.count == 3 { s = s.map { "\($0)\($0)" }.joined() }
    guard s.count == 6 || s.count == 8, let v = UInt64(s, radix: 16) else { return (0, 0, 0, 1) }
    let full = s.count == 8 ? v : (v << 8) | 0xFF
    return (
        CGFloat((full >> 24) & 0xFF) / 255,
        CGFloat((full >> 16) & 0xFF) / 255,
        CGFloat((full >> 8) & 0xFF) / 255,
        CGFloat(full & 0xFF) / 255
    )
}

func cgColor(_ hex: String, alpha: CGFloat = 1) -> CGColor {
    let c = parseHex(hex)
    return CGColor(srgbRed: c.r, green: c.g, blue: c.b, alpha: c.a * alpha)
}
