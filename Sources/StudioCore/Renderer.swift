import AVFoundation
import CoreGraphics
import CoreImage
import ImageIO

/// Draws one output frame: background, phone mock-up with the screen recording
/// inside it (zoomed and highlighted as the project says), and the camera bubble.
public final class Renderer: @unchecked Sendable {
    private let lock = NSLock()
    private var project: Project
    private let baseURL: URL
    public let screenSize: CGSize
    private let screenTransform: CGAffineTransform
    private let cameraTransform: CGAffineTransform
    private let preview: Bool
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let outputSpace = CGColorSpace(name: CGColorSpace.itur_709)!
    private var cache: [String: (key: String, image: CIImage)] = [:]
    private var frameArt: (key: String, art: FrameArt?) = ("", nil)

    public init(
        project: Project, baseURL: URL, screenSize: CGSize,
        screenTransform: CGAffineTransform = .identity, cameraTransform: CGAffineTransform = .identity,
        preview: Bool = false
    ) {
        self.project = project
        self.baseURL = baseURL
        self.screenSize = screenSize
        self.screenTransform = screenTransform
        self.cameraTransform = cameraTransform
        self.preview = preview
    }

    public func update(_ project: Project) {
        lock.lock()
        self.project = project
        lock.unlock()
    }

    // MARK: Geometry

    /// A user-supplied phone image and the transparent screen area found in it.
    private struct FrameArt {
        let image: CGImage
        /// Screen area in image pixels, top-left origin.
        let hole: CGRect
    }

    /// The phone is laid out in its own "local" space at the recording's native
    /// resolution (y-up), then placed on the canvas with one affine transform.
    private struct Geo {
        let sw: CGFloat, sh: CGFloat
        /// Body thickness around the screen.
        let left: CGFloat, right: CGFloat, top: CGFloat, bottom: CGFloat
        let margin: CGFloat, radius: CGFloat
        /// Pixels per iOS point in the recording.
        let pt: CGFloat
        var bodyRect: CGRect { CGRect(x: margin, y: margin, width: sw + left + right, height: sh + top + bottom) }
        var localSize: CGSize { CGSize(width: bodyRect.width + 2 * margin, height: bodyRect.height + 2 * margin) }
        var screenOrigin: CGPoint { CGPoint(x: margin + left, y: margin + bottom) }
        var screenRect: CGRect { CGRect(origin: screenOrigin, size: CGSize(width: sw, height: sh)) }
        var portrait: Bool { sh > sw }
    }

    private static let metalWidth: CGFloat = 5
    private static let glassWidth: CGFloat = 7.5

    private func loadFrameArt(_ p: Project) -> FrameArt? {
        guard p.device.frame, let path = p.device.frameImage, !path.isEmpty else { return nil }
        if frameArt.key == path { return frameArt.art }
        var art: FrameArt?
        if let src = CGImageSourceCreateWithURL(ProjectStore.resolve(path, in: baseURL) as CFURL, nil),
           let image = CGImageSourceCreateImageAtIndex(src, 0, nil),
           let hole = Self.findScreenHole(image) {
            art = FrameArt(image: image, hole: hole)
        }
        frameArt = (path, art)
        return art
    }

    /// Finds the transparent screen area by walking out from the middle of the image.
    private static func findScreenHole(_ image: CGImage) -> CGRect? {
        let w = image.width, h = image.height
        guard w > 8, h > 8, let ctx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue
        ) else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let data = ctx.data else { return nil }
        let px = data.bindMemory(to: UInt8.self, capacity: w * h)
        // Bitmap rows run top to bottom.
        func clear(_ x: Int, _ y: Int) -> Bool { px[y * w + x] < 24 }
        let cx = w / 2, cy = h / 2
        guard clear(cx, cy) else { return nil }
        var x0 = cx, x1 = cx
        while x0 > 0, clear(x0 - 1, cy) { x0 -= 1 }
        while x1 < w - 1, clear(x1 + 1, cy) { x1 += 1 }
        // Scan vertically off-centre so a Dynamic Island drawn in the image doesn't stop the walk.
        let sx = x0 + (x1 - x0) / 6
        var y0 = cy, y1 = cy
        while y0 > 0, clear(sx, y0 - 1) { y0 -= 1 }
        while y1 < h - 1, clear(sx, y1 + 1) { y1 += 1 }
        guard x1 - x0 > w / 4, y1 - y0 > h / 4 else { return nil }
        return CGRect(x: x0, y: y0, width: x1 - x0 + 1, height: y1 - y0 + 1)
    }

    private func geo(_ p: Project) -> Geo {
        let sw = screenSize.width, sh = screenSize.height
        let short = min(sw, sh)
        let pt: CGFloat = short > 900 ? 3 : (short > 600 ? 2 : short / 402)
        let margin = 0.16 * short
        if let art = loadFrameArt(p) {
            let kx = sw / art.hole.width, ky = sh / art.hole.height
            return Geo(
                sw: sw, sh: sh,
                left: art.hole.minX * kx, right: (CGFloat(art.image.width) - art.hole.maxX) * kx,
                top: art.hole.minY * ky, bottom: (CGFloat(art.image.height) - art.hole.maxY) * ky,
                margin: margin, radius: CGFloat(p.device.cornerRadius ?? 0.11) * short, pt: pt
            )
        }
        let border = p.device.frame ? (Self.metalWidth + Self.glassWidth) * pt : 0
        let radius = p.device.cornerRadius.map { CGFloat($0) * short } ?? (p.device.frame ? 60 * pt : 0.05 * short)
        return Geo(
            sw: sw, sh: sh, left: border, right: border, top: border, bottom: border,
            margin: margin, radius: radius, pt: pt
        )
    }

    // MARK: Camera

    /// The zoom camera: what point of the (unzoomed) canvas sits in the middle of the frame, and how magnified.
    private struct Camera {
        var x: Double, y: Double, zoom: Double
    }

    /// Critically damped spring, solved exactly so any frame can be computed without stepping through earlier ones.
    private struct Spring {
        var value: Double
        var velocity: Double = 0

        mutating func advance(_ dt: Double, toward target: Double, omega: Double) {
            guard dt > 0 else { return }
            let a = value - target
            let b = velocity + omega * a
            let e = exp(-omega * dt)
            value = target + (a + b * dt) * e
            velocity = (b - omega * (a + b * dt)) * e
        }
    }

    /// The camera rests on the whole canvas, springs to each zoom's target at its start, and springs back
    /// in time to be settled by its end. Zooms that touch pan straight from one to the next.
    private func camera(_ p: Project, canvas: CGSize, body: CGRect, focus: (Zoom) -> CGPoint, time: Double) -> Camera {
        let rest = Camera(x: canvas.width / 2, y: canvas.height / 2, zoom: 1)
        let zooms = p.zooms.filter { $0.end > $0.start }.sorted { $0.start < $1.start }
        guard !zooms.isEmpty else { return rest }

        var events: [(time: Double, target: Camera, omega: Double)] = []
        for (i, z) in zooms.enumerated() {
            let settle = min(max(z.ease, 0.05), max((z.end - z.start) / 2, 0.05))
            // 6.6 time constants leaves about 1% of the move remaining.
            let omega = 6.6 / settle
            let scale = max(z.scale, 1)
            let f = focus(z)
            // Keep the view on the phone rather than drifting into empty background.
            func clamp(_ v: CGFloat, _ lo: CGFloat, _ hi: CGFloat, _ view: CGFloat) -> Double {
                let a = lo + view / 2, b = hi - view / 2
                return Double(a <= b ? min(max(v, a), b) : (lo + hi) / 2)
            }
            let target = Camera(
                x: clamp(f.x, body.minX, body.maxX, canvas.width / scale),
                y: clamp(f.y, body.minY, body.maxY, canvas.height / scale),
                zoom: scale
            )
            events.append((z.start, target, omega))
            let chained = i + 1 < zooms.count && zooms[i + 1].start <= z.end + 0.05
            if !chained { events.append((max(z.end - settle, z.start), rest, omega)) }
        }
        events.sort { $0.time < $1.time }

        var x = Spring(value: rest.x), y = Spring(value: rest.y), zoom = Spring(value: rest.zoom)
        var target = rest, omega = 1.0, clock = events[0].time
        guard time > clock else { return rest }
        for event in events {
            guard event.time <= time else { break }
            let dt = event.time - clock
            x.advance(dt, toward: target.x, omega: omega)
            y.advance(dt, toward: target.y, omega: omega)
            zoom.advance(dt, toward: target.zoom, omega: omega)
            (target, omega, clock) = (event.target, event.omega, event.time)
        }
        let dt = time - clock
        x.advance(dt, toward: target.x, omega: omega)
        y.advance(dt, toward: target.y, omega: omega)
        zoom.advance(dt, toward: target.zoom, omega: omega)
        return Camera(x: x.value, y: y.value, zoom: max(zoom.value, 0.05))
    }

    private func deviceTransform(_ p: Project, _ g: Geo, canvas: CGSize, time: Double) -> CGAffineTransform {
        let s0 = min(
            canvas.width * p.device.scale / g.bodyRect.width,
            canvas.height * p.device.scale / g.bodyRect.height
        )
        let tx = canvas.width * (0.5 + p.device.offsetX) - s0 * g.localSize.width / 2
        let ty = canvas.height * (0.5 - p.device.offsetY) - s0 * g.localSize.height / 2
        let base = CGAffineTransform(a: s0, b: 0, c: 0, d: s0, tx: tx, ty: ty)

        let cam = camera(p, canvas: canvas, body: g.bodyRect.applying(base), focus: { z in
            CGPoint(x: g.screenOrigin.x + z.x * g.sw, y: g.screenOrigin.y + (1 - z.y) * g.sh).applying(base)
        }, time: time)
        let z = CGFloat(cam.zoom)
        return CGAffineTransform(
            a: s0 * z, b: 0, c: 0, d: s0 * z,
            tx: (tx - cam.x) * z + canvas.width / 2,
            ty: (ty - cam.y) * z + canvas.height / 2
        )
    }

    /// Maps a point on the output canvas (pixels, top-left origin) to a
    /// normalised point on the phone screen. Used for click-to-place editing.
    public func screenPoint(fromCanvas pt: CGPoint, canvas: CGSize, time: Double) -> CGPoint {
        lock.lock()
        defer { lock.unlock() }
        let g = geo(project)
        let t = deviceTransform(project, g, canvas: canvas, time: time)
        let local = CGPoint(x: pt.x, y: canvas.height - pt.y).applying(t.inverted())
        return CGPoint(
            x: (local.x - g.screenOrigin.x) / g.sw,
            y: 1 - (local.y - g.screenOrigin.y) / g.sh
        )
    }

    // MARK: Drawing helpers

    private func cached(_ slot: String, _ key: String, _ make: () -> CIImage) -> CIImage {
        if let c = cache[slot], c.key == key { return c.image }
        let img = make()
        cache[slot] = (key, img)
        return img
    }

    private static func draw(_ size: CGSize, _ body: (CGContext) -> Void) -> CIImage {
        let w = max(1, Int(size.width.rounded(.up))), h = max(1, Int(size.height.rounded(.up)))
        guard let ctx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return CIImage.empty() }
        body(ctx)
        guard let img = ctx.makeImage() else { return CIImage.empty() }
        return CIImage(cgImage: img)
    }

    private static func rounded(_ rect: CGRect, _ radius: CGFloat) -> CGPath {
        let r = max(0, min(radius, min(rect.width, rect.height) / 2))
        return CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil)
    }

    /// Rounded rectangle with Apple-style continuous corners, which ease into
    /// the straight edges instead of meeting them abruptly like circular arcs.
    private static func squircle(_ rect: CGRect, _ radius: CGFloat) -> CGPath {
        let r = max(radius, 0)
        guard r > 0, 1.528665 * r <= min(rect.width, rect.height) / 2 else { return rounded(rect, r) }
        let path = CGMutablePath()
        // Each corner: the vertex, the direction of travel arriving at it, and leaving it.
        let corners: [(CGPoint, CGVector, CGVector)] = [
            (CGPoint(x: rect.maxX, y: rect.minY), CGVector(dx: 1, dy: 0), CGVector(dx: 0, dy: 1)),
            (CGPoint(x: rect.maxX, y: rect.maxY), CGVector(dx: 0, dy: 1), CGVector(dx: -1, dy: 0)),
            (CGPoint(x: rect.minX, y: rect.maxY), CGVector(dx: -1, dy: 0), CGVector(dx: 0, dy: -1)),
            (CGPoint(x: rect.minX, y: rect.minY), CGVector(dx: 0, dy: -1), CGVector(dx: 1, dy: 0)),
        ]
        for (i, (v, din, dout)) in corners.enumerated() {
            // Point `back` before the vertex along the arriving edge and `ahead` along the leaving edge.
            func at(_ back: CGFloat, _ ahead: CGFloat) -> CGPoint {
                CGPoint(
                    x: v.x - din.dx * back * r + dout.dx * ahead * r,
                    y: v.y - din.dy * back * r + dout.dy * ahead * r
                )
            }
            let start = at(1.528665, 0)
            if i == 0 { path.move(to: start) } else { path.addLine(to: start) }
            path.addCurve(to: at(0.63149379, 0.07491139), control1: at(1.08849296, 0), control2: at(0.86840694, 0))
            path.addCurve(to: at(0.07491139, 0.63149379), control1: at(0.37282383, 0.16905956), control2: at(0.16905956, 0.37282383))
            path.addCurve(to: at(0, 1.528665), control1: at(0, 0.86840694), control2: at(0, 1.08849296))
        }
        path.closeSubpath()
        return path
    }

    private static func shade(_ hex: String, _ k: CGFloat, alpha: CGFloat = 1) -> CGColor {
        let c = parseHex(hex)
        // Above 1 mixes toward white so dark metals still catch a highlight.
        func f(_ v: CGFloat) -> CGFloat { k <= 1 ? v * k : v + (1 - v) * min(k - 1, 1) }
        return CGColor(srgbRed: f(c.r), green: f(c.g), blue: f(c.b), alpha: alpha)
    }

    /// Applies a track's preferredTransform (defined y-down) to a y-up CIImage
    /// and moves the result back to the origin.
    private static func orient(_ image: CIImage, _ t: CGAffineTransform) -> CIImage {
        var img = image
        if !t.isIdentity {
            let h = img.extent.height
            let flip = CGAffineTransform(scaleX: 1, y: -1).translatedBy(x: 0, y: -h)
            img = img.transformed(by: flip).transformed(by: t)
            let h2 = img.extent.height
            img = img.transformed(by: CGAffineTransform(scaleX: 1, y: -1).translatedBy(x: 0, y: -h2))
        }
        let o = img.extent.origin
        return (o.x == 0 && o.y == 0) ? img : img.transformed(by: CGAffineTransform(translationX: -o.x, y: -o.y))
    }

    private static func masked(_ image: CIImage, by mask: CIImage, over background: CIImage = CIImage.empty()) -> CIImage {
        image.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: background,
            kCIInputMaskImageKey: mask,
        ])
    }

    private static func fade(_ image: CIImage, _ alpha: Double) -> CIImage {
        image.applyingFilter("CIColorMatrix", parameters: [
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: alpha),
        ])
    }

    private static func smooth(_ x: Double) -> Double {
        let t = min(max(x, 0), 1)
        return t * t * (3 - 2 * t)
    }

    private static func envelope(_ t: Double, _ start: Double, _ end: Double, _ ramp: Double) -> Double {
        guard t > start, t < end else { return 0 }
        let r = min(ramp, (end - start) / 2)
        guard r > 0.0001 else { return 1 }
        return min(smooth((t - start) / r), smooth((end - t) / r))
    }

    // MARK: Layers

    private func background(_ p: Project, _ canvas: CGSize) -> CIImage {
        let rect = CGRect(origin: .zero, size: canvas)
        if p.isTransparent {
            guard preview else { return CIImage(color: .clear).cropped(to: rect) }
            return cached("checker", "\(canvas)") {
                CIFilter(name: "CICheckerboardGenerator", parameters: [
                    "inputColor0": CIColor(red: 0.16, green: 0.16, blue: 0.17),
                    "inputColor1": CIColor(red: 0.22, green: 0.22, blue: 0.23),
                    "inputWidth": min(canvas.width, canvas.height) / 36,
                    "inputSharpness": 1,
                ])?.outputImage?.cropped(to: rect) ?? CIImage(color: .gray).cropped(to: rect)
            }
        }
        let b = p.background
        let key = "\(b.kind)|\(b.colors)|\(b.angle)|\(b.image ?? "")|\(canvas)"
        return cached("background", key) {
            Self.draw(canvas) { ctx in
                let colors = b.colors.isEmpty ? ["#111111"] : b.colors
                ctx.setFillColor(cgColor(colors[0]))
                ctx.fill(rect)

                if b.kind == "image", let path = b.image,
                   let src = CGImageSourceCreateWithURL(ProjectStore.resolve(path, in: self.baseURL) as CFURL, nil),
                   let img = CGImageSourceCreateImageAtIndex(src, 0, nil) {
                    let iw = CGFloat(img.width), ih = CGFloat(img.height)
                    let k = max(canvas.width / iw, canvas.height / ih)
                    ctx.interpolationQuality = .high
                    ctx.draw(img, in: CGRect(
                        x: (canvas.width - iw * k) / 2, y: (canvas.height - ih * k) / 2,
                        width: iw * k, height: ih * k
                    ))
                } else if b.kind == "gradient", colors.count > 1,
                          let gradient = CGGradient(
                              colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                              colors: colors.map { cgColor($0) } as CFArray, locations: nil
                          ) {
                    let a = b.angle * .pi / 180
                    let dx = CGFloat(sin(a)), dy = CGFloat(cos(a))
                    let half = abs(canvas.width * dx) / 2 + abs(canvas.height * dy) / 2
                    let c = CGPoint(x: canvas.width / 2, y: canvas.height / 2)
                    ctx.drawLinearGradient(
                        gradient,
                        start: CGPoint(x: c.x - dx * half, y: c.y - dy * half),
                        end: CGPoint(x: c.x + dx * half, y: c.y + dy * half),
                        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
                    )
                }
            }
        }
    }

    private static func drawShadow(_ ctx: CGContext, _ g: Geo, strength: Double, _ shape: () -> Void) {
        guard strength > 0 else { return }
        let short = min(g.sw, g.sh), s = CGFloat(min(strength, 1))
        // A wide soft shadow for depth plus a tight one so the phone sits on the background.
        for (offset, blur, alpha) in [(0.04, 0.09, 0.6), (0.008, 0.016, 0.35)] as [(CGFloat, CGFloat, CGFloat)] {
            ctx.saveGState()
            ctx.setShadow(
                offset: CGSize(width: 0, height: -offset * short), blur: blur * short,
                color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: alpha * s)
            )
            shape()
            ctx.restoreGState()
        }
    }

    /// Everything behind the screen recording: shadow, buttons, metal band and glass border.
    private func body(_ p: Project, _ g: Geo) -> CIImage {
        let d = p.device
        let art = loadFrameArt(p)
        let key = "\(d.frame)|\(d.color)|\(d.shadow)|\(g.radius)|\(g.sw)x\(g.sh)|\(d.frameImage ?? "")|\(art != nil)"
        return cached("body", key) {
            Self.draw(g.localSize) { ctx in
                let black = CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)

                if let art {
                    Self.drawShadow(ctx, g, strength: d.shadow) { ctx.draw(art.image, in: g.bodyRect) }
                    ctx.setFillColor(black)
                    ctx.fill(g.screenRect.insetBy(dx: 2, dy: 2))
                    return
                }

                let pt = g.pt
                let border = g.left
                let outer = Self.squircle(g.bodyRect, g.radius + border)
                Self.drawShadow(ctx, g, strength: d.shadow) {
                    ctx.setFillColor(black)
                    ctx.addPath(outer)
                    ctx.fillPath()
                }
                guard d.frame else { return }

                if g.portrait {
                    let out = 2.6 * pt, bh = g.bodyRect.height
                    // (right side, start, length) as fractions of the body height from the top:
                    // action button, volume up, volume down, side button.
                    let buttons: [(Bool, CGFloat, CGFloat)] = [
                        (false, 0.186, 0.036), (false, 0.262, 0.064), (false, 0.346, 0.064), (true, 0.292, 0.102),
                    ]
                    for (right, start, length) in buttons {
                        let x = right ? g.bodyRect.maxX - 3 * pt : g.bodyRect.minX - out
                        let r = CGRect(x: x, y: g.bodyRect.maxY - (start + length) * bh, width: out + 3 * pt, height: length * bh)
                        ctx.setFillColor(Self.shade(d.color, 0.8))
                        ctx.addPath(Self.rounded(r, out * 0.55))
                        ctx.fillPath()
                        // Light catching the outer edge of the button.
                        let edge = CGRect(x: right ? r.maxX - 0.9 * pt : r.minX, y: r.minY + out, width: 0.9 * pt, height: r.height - 2 * out)
                        ctx.setFillColor(Self.shade(d.color, 1.35))
                        ctx.fill(edge)
                    }
                }

                // Metal band: shaded as a rounded edge, dark at the rim, a highlight just inside it,
                // then falling off to a dark seam where it meets the glass.
                let metal = Self.metalWidth * pt
                let ramp: [(CGFloat, CGFloat)] = [(0, 0.5), (0.14, 1.5), (0.34, 1.12), (0.62, 0.86), (0.88, 0.6), (1, 0.28)]
                let steps = 22
                for i in 0..<steps {
                    let f = CGFloat(i) / CGFloat(steps - 1)
                    var k = ramp.last!.1
                    for j in 1..<ramp.count where f <= ramp[j].0 {
                        let (a, b) = (ramp[j - 1], ramp[j])
                        k = a.1 + (b.1 - a.1) * (f - a.0) / (b.0 - a.0)
                        break
                    }
                    let inset = metal * CGFloat(i) / CGFloat(steps)
                    ctx.setFillColor(Self.shade(d.color, k))
                    ctx.addPath(Self.squircle(g.bodyRect.insetBy(dx: inset, dy: inset), g.radius + border - inset))
                    ctx.fillPath()
                }

                // Antenna breaks across the band.
                let b = g.bodyRect, gap = 1.7 * pt
                ctx.setFillColor(Self.shade(d.color, 0.62, alpha: 0.85))
                for rect in [
                    CGRect(x: b.maxX - 0.2 * b.width, y: b.maxY - metal, width: gap, height: metal),
                    CGRect(x: b.minX + 0.2 * b.width, y: b.minY, width: gap, height: metal),
                    CGRect(x: b.minX, y: b.maxY - 0.1 * b.height, width: metal, height: gap),
                    CGRect(x: b.maxX - metal, y: b.maxY - 0.1 * b.height, width: metal, height: gap),
                    CGRect(x: b.minX, y: b.minY + 0.1 * b.height, width: metal, height: gap),
                    CGRect(x: b.maxX - metal, y: b.minY + 0.1 * b.height, width: metal, height: gap),
                ] { ctx.fill(rect) }

                // Glass border, with a faint edge where the glass curves into the band.
                let glass = Self.squircle(b.insetBy(dx: metal, dy: metal), g.radius + border - metal)
                ctx.setFillColor(CGColor(srgbRed: 0.012, green: 0.012, blue: 0.016, alpha: 1))
                ctx.addPath(glass)
                ctx.fillPath()
                ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.07))
                ctx.setLineWidth(0.8 * pt)
                ctx.addPath(Self.squircle(b.insetBy(dx: metal + 0.9 * pt, dy: metal + 0.9 * pt), g.radius + border - metal - 0.9 * pt))
                ctx.strokePath()
            }
        }
    }

    /// A supplied phone image is drawn over the recording so its own bezel and island cover the edges.
    private func frameOverlay(_ p: Project, _ g: Geo) -> CIImage? {
        guard let art = loadFrameArt(p) else { return nil }
        return cached("frameOverlay", "\(p.device.frameImage ?? "")|\(g.sw)x\(g.sh)") {
            Self.draw(g.localSize) { ctx in
                ctx.interpolationQuality = .high
                ctx.draw(art.image, in: g.bodyRect)
            }
        }
    }

    private func cornerMask(_ g: Geo) -> CIImage {
        cached("cornerMask", "\(g.radius)|\(g.sw)x\(g.sh)") {
            Self.draw(CGSize(width: g.sw, height: g.sh)) { ctx in
                ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
                ctx.addPath(Self.squircle(CGRect(x: 0, y: 0, width: g.sw, height: g.sh), g.radius))
                ctx.fillPath()
            }
        }
    }

    /// Dynamic Island with the camera lens, positioned in screen space.
    private func island(_ g: Geo) -> CIImage {
        cached("island", "\(g.sw)x\(g.sh)") {
            let pt = g.pt
            let w = 125 * pt, h = 37 * pt, top = 12.5 * pt
            return Self.draw(CGSize(width: w, height: h)) { ctx in
                ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
                ctx.addPath(Self.rounded(CGRect(x: 0, y: 0, width: w, height: h), h / 2))
                ctx.fillPath()

                let c = CGPoint(x: w - h / 2, y: h / 2), r = 5.6 * pt
                let space = CGColorSpace(name: CGColorSpace.sRGB)!
                if let lens = CGGradient(colorsSpace: space, colors: [
                    CGColor(srgbRed: 0.10, green: 0.12, blue: 0.22, alpha: 1),
                    CGColor(srgbRed: 0.035, green: 0.04, blue: 0.075, alpha: 1),
                    CGColor(srgbRed: 0.01, green: 0.01, blue: 0.015, alpha: 1),
                ] as CFArray, locations: [0, 0.6, 1]) {
                    ctx.saveGState()
                    ctx.addEllipse(in: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r))
                    ctx.clip()
                    ctx.drawRadialGradient(
                        lens, startCenter: CGPoint(x: c.x - r * 0.25, y: c.y + r * 0.25), startRadius: 0,
                        endCenter: c, endRadius: r, options: []
                    )
                    ctx.restoreGState()
                }
                ctx.setFillColor(CGColor(srgbRed: 0.55, green: 0.62, blue: 0.85, alpha: 0.35))
                let glint = 0.9 * pt
                ctx.fillEllipse(in: CGRect(x: c.x - r * 0.4 - glint, y: c.y + r * 0.3 - glint, width: 2 * glint, height: 2 * glint))
            }.transformed(by: CGAffineTransform(translationX: (g.sw - w) / 2, y: g.sh - top - h))
        }
    }

    private func applyHighlights(_ screen: CIImage, _ p: Project, _ g: Geo, _ time: Double) -> CIImage {
        var img = screen
        let full = CGRect(x: 0, y: 0, width: g.sw, height: g.sh)
        for hl in p.highlights {
            let amount = Self.envelope(time, hl.start, hl.end, hl.fade)
            guard amount > 0 else { continue }
            let rect = CGRect(
                x: hl.x * g.sw, y: (1 - hl.y - hl.h) * g.sh, width: hl.w * g.sw, height: hl.h * g.sh
            )
            let radius = CGFloat(hl.cornerRadius) * g.sw
            let geoKey = "\(rect)|\(radius)|\(g.sw)x\(g.sh)"

            if hl.style == "spotlight" || hl.style == "both" {
                let mask = cached("hl-mask-\(hl.id)", geoKey) {
                    Self.draw(full.size) { ctx in
                        ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
                        ctx.fill(full)
                        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
                        ctx.addPath(Self.rounded(rect, radius))
                        ctx.fillPath()
                    }
                    .clampedToExtent()
                    .applyingGaussianBlur(sigma: 0.004 * g.sw)
                    .cropped(to: full)
                }
                let k = 1 - min(max(hl.dim, 0), 1) * amount
                let dimmed = img.applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: k, y: 0, z: 0, w: 0),
                    "inputGVector": CIVector(x: 0, y: k, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: k, w: 0),
                ])
                img = Self.masked(img, by: mask, over: dimmed)
            }
            if hl.style == "outline" || hl.style == "both" {
                let ring = cached("hl-ring-\(hl.id)", geoKey + hl.color) {
                    Self.draw(full.size) { ctx in
                        let lw = 0.009 * g.sw
                        ctx.setStrokeColor(cgColor(hl.color))
                        ctx.setLineWidth(lw)
                        ctx.addPath(Self.rounded(rect.insetBy(dx: -lw / 2, dy: -lw / 2), radius + lw / 2))
                        ctx.strokePath()
                    }
                }
                img = Self.fade(ring, amount).composited(over: img)
            }
        }
        return img.cropped(to: full)
    }

    private func cameraLayer(_ buffer: CVPixelBuffer, _ p: Project, _ canvas: CGSize) -> CIImage {
        let b = p.cameraBubble
        var img = Self.orient(CIImage(cvPixelBuffer: buffer), cameraTransform)
        let e = img.extent
        let short = min(canvas.width, canvas.height)
        let d = (CGFloat(b.size) * short).rounded()
        let k = d / min(e.width, e.height)
        if b.mirror {
            img = img.transformed(by: CGAffineTransform(scaleX: -1, y: 1).translatedBy(x: -e.width, y: 0))
        }
        img = img
            .transformed(by: CGAffineTransform(scaleX: k, y: k))
            .transformed(by: CGAffineTransform(translationX: -(e.width * k - d) / 2, y: -(e.height * k - d) / 2))
            .cropped(to: CGRect(x: 0, y: 0, width: d, height: d))

        let radius = CGFloat(min(max(b.roundness, 0), 0.5)) * d
        let square = CGRect(x: 0, y: 0, width: d, height: d)
        let key = "\(d)|\(radius)"
        let mask = cached("cam-mask", key) {
            Self.draw(square.size) { ctx in
                ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
                ctx.addPath(Self.rounded(square, radius))
                ctx.fillPath()
            }
        }
        let pad = 0.25 * d
        let shadow = cached("cam-shadow", key) {
            Self.draw(CGSize(width: d + 2 * pad, height: d + 2 * pad)) { ctx in
                ctx.setShadow(
                    offset: CGSize(width: 0, height: -0.04 * d), blur: 0.12 * d,
                    color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.5)
                )
                ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
                ctx.addPath(Self.rounded(square.offsetBy(dx: pad, dy: pad), radius))
                ctx.fillPath()
            }.transformed(by: CGAffineTransform(translationX: -pad, y: -pad))
        }
        let ring = cached("cam-ring", key) {
            Self.draw(square.size) { ctx in
                let lw = 0.02 * d
                ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.9))
                ctx.setLineWidth(lw)
                ctx.addPath(Self.rounded(square.insetBy(dx: lw / 2, dy: lw / 2), radius - lw / 2))
                ctx.strokePath()
            }
        }

        let margin = 0.045 * short
        let x = b.position.hasSuffix("Left") ? margin : canvas.width - margin - d
        let y = b.position.hasPrefix("top") ? canvas.height - margin - d : margin
        return ring
            .composited(over: Self.masked(img, by: mask))
            .composited(over: shadow)
            .transformed(by: CGAffineTransform(translationX: x, y: y))
    }

    // MARK: Frame

    private func compose(_ p: Project, screen: CIImage?, camera: CVPixelBuffer?, time: Double, canvas: CGSize) -> CIImage {
        let g = geo(p)
        var out = background(p, canvas)

        if var img = screen {
            let e = img.extent
            if abs(e.width - g.sw) > 0.5 || abs(e.height - g.sh) > 0.5 {
                // A clip shaped like the screen fills it. One of another shape is shown whole on black.
                let kx = g.sw / e.width, ky = g.sh / e.height
                let k = abs(kx / ky - 1) < 0.03 ? max(kx, ky) : min(kx, ky)
                img = img
                    .transformed(by: CGAffineTransform(scaleX: k, y: k))
                    .transformed(by: CGAffineTransform(translationX: (g.sw - e.width * k) / 2, y: (g.sh - e.height * k) / 2))
                    .cropped(to: CGRect(x: 0, y: 0, width: g.sw, height: g.sh))
                    .composited(over: CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: g.sw, height: g.sh)))
            }
            img = applyHighlights(img, p, g, time)
            let overlay = frameOverlay(p, g)
            if overlay == nil, p.device.frame, p.device.island, g.portrait {
                img = island(g).composited(over: img)
            }
            img = Self.masked(img, by: cornerMask(g))
                .transformed(by: CGAffineTransform(translationX: g.screenOrigin.x, y: g.screenOrigin.y))
                .composited(over: body(p, g))
            if let overlay { img = overlay.composited(over: img) }
            out = img
                .transformed(by: deviceTransform(p, g, canvas: canvas, time: time))
                .composited(over: out)
        }
        if let camera, p.cameraBubble.visible {
            out = cameraLayer(camera, p, canvas).composited(over: out)
        }
        return out
    }

    /// `time` is in the project's timeline. `screenTransform` is the orientation of this frame's video,
    /// for a clip that does not come from the screen recording.
    public func render(
        screen: CVPixelBuffer?, camera: CVPixelBuffer?, time: Double, into dst: CVPixelBuffer,
        screenTransform: CGAffineTransform? = nil
    ) {
        lock.lock()
        defer { lock.unlock() }
        let canvas = CGSize(width: CVPixelBufferGetWidth(dst), height: CVPixelBufferGetHeight(dst))
        let out = compose(
            project, screen: screen.map { Self.orient(CIImage(cvPixelBuffer: $0), screenTransform ?? self.screenTransform) },
            camera: camera, time: time, canvas: canvas
        )
        context.render(out, to: dst, bounds: CGRect(origin: .zero, size: canvas), colorSpace: outputSpace)
    }

    /// Renders a screenshot mock-up. Zooms and highlights are left out.
    public func still(screen: CGImage) -> CGImage? {
        lock.lock()
        defer { lock.unlock() }
        var p = project
        p.zooms = []
        p.highlights = []
        let out = compose(p, screen: CIImage(cgImage: screen), camera: nil, time: 0, canvas: p.canvas.size)
        return context.createCGImage(
            out, from: CGRect(origin: .zero, size: p.canvas.size),
            format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!
        )
    }
}
