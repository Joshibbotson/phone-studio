import Foundation
import StudioCore

let usage = """
studio — command line for PhoneStudio projects (a folder ending in .phonestudio)

  studio new <project> --screen <video> [--camera <video>] [--mic <audio>]
        Create a project from existing media (files are copied in).
  studio sim start <project> [--udid <udid>]
        Start recording the booted simulator into the project. Returns once recording is live.
  studio sim mark <project> <label>
        Note the current recording time under a label (use before each tap or screen change).
  studio sim stop <project>
        Stop the simulator recording and write project.json.
  studio info <project>
        Print size, durations, marks and the current project.json.
  studio frame <project> --time <seconds> [-o <png|jpg|webp>]
        Render a single frame so the edit can be checked.
  studio render <project> [-o <mp4>]
        Export the finished video at full quality.
  studio render <project> --web [--size <long side px, default 1280>] [--fps <default 30>] [--audio] [-o <mp4>]
        Export a small, sharp file for a web page (H.264 .mp4; transparent projects give .webm + .mov).
  studio still <project> [-o <png|jpg|webp>] [--quality <0-1>]
        Export a screenshot mock-up. The project's screen is an image (studio new <project> --screen shot.png).
  studio open <project>
        Open the project in the PhoneStudio app.

Edit <project>/project.json to change background, device, clips, zooms and highlights.
"""

func fail(_ message: String) -> Never {
    FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
    exit(1)
}

var args = Array(CommandLine.arguments.dropFirst())

func option(_ names: String...) -> String? {
    for name in names {
        if let i = args.firstIndex(of: name), i + 1 < args.count {
            let v = args[i + 1]
            args.removeSubrange(i...i + 1)
            return v
        }
    }
    return nil
}

func flag(_ name: String) -> Bool {
    guard let i = args.firstIndex(of: name) else { return false }
    args.remove(at: i)
    return true
}

func projectDir(_ path: String?) -> URL {
    guard let path else { fail(usage) }
    return URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL
}

struct SimState: Codable {
    var pid: Int32
    var startedAt: Double
    var udid: String
}

struct Mark: Codable {
    var label: String
    var t: Double
}

func readJSON<T: Decodable>(_ type: T.Type, _ url: URL) -> T? {
    (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
}

func writeJSON<T: Encodable>(_ value: T, _ url: URL) throws {
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    try enc.encode(value).write(to: url, options: .atomic)
}

func round2(_ v: Double) -> Double { (v * 100).rounded() / 100 }

func run() async throws {
    guard let command = args.first else { print(usage); return }
    args.removeFirst()
    let fm = FileManager.default

    switch command {
    case "new":
        guard let screen = option("--screen") else { fail("--screen <video> is required") }
        let camera = option("--camera"), mic = option("--mic")
        let dir = projectDir(args.first)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        func copyIn(_ path: String, as name: String) throws -> String {
            let src = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            let dstName = name + "." + (src.pathExtension.isEmpty ? "mov" : src.pathExtension)
            let dst = dir.appendingPathComponent(dstName)
            try? fm.removeItem(at: dst)
            try fm.copyItem(at: src, to: dst)
            return dstName
        }
        var project = Project(screen: MediaRef(file: try copyIn(screen, as: "screen")))
        if let camera { project.camera = MediaRef(file: try copyIn(camera, as: "camera")) }
        if let mic { project.mic = MediaRef(file: try copyIn(mic, as: "mic")) }
        try ProjectStore.save(project, to: dir)
        print("Created \(dir.path)")

    case "sim":
        guard let sub = args.first else { fail(usage) }
        args.removeFirst()
        let udid = option("--udid") ?? "booted"
        let dir = projectDir(args.first)
        let stateURL = dir.appendingPathComponent(".sim-recording.json")
        let marksURL = dir.appendingPathComponent("marks.json")
        let logURL = dir.appendingPathComponent(".sim-recording.log")
        let movie = dir.appendingPathComponent("screen.mov")

        switch sub {
        case "start":
            if let old = readJSON(SimState.self, stateURL), kill(old.pid, 0) == 0 {
                fail("A recording is already running for this project (pid \(old.pid)). Run: studio sim stop \(dir.path)")
            }
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try? fm.removeItem(at: marksURL)
            fm.createFile(atPath: logURL.path, contents: nil)
            let log = try FileHandle(forWritingTo: logURL)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            p.arguments = ["simctl", "io", udid, "recordVideo", "--codec", "h264", "--mask", "ignored", "--force", movie.path]
            p.standardInput = FileHandle.nullDevice
            p.standardOutput = log
            p.standardError = log
            try p.run()

            // simctl prints "Recording started" once frames are flowing.
            var started = false
            for _ in 0..<150 {
                try await Task.sleep(nanoseconds: 100_000_000)
                if !p.isRunning { break }
                if let text = try? String(contentsOf: logURL, encoding: .utf8), text.contains("Recording started") {
                    started = true
                    break
                }
            }
            guard started else {
                if p.isRunning { p.terminate() }
                let text = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
                fail("Simulator recording did not start. \(text)")
            }
            try writeJSON(SimState(pid: p.processIdentifier, startedAt: Date().timeIntervalSince1970, udid: udid), stateURL)
            print("Recording the simulator into \(movie.path)")

        case "mark":
            guard let state = readJSON(SimState.self, stateURL) else { fail("No recording is running for this project") }
            let label = args.dropFirst().joined(separator: " ")
            var marks = readJSON([Mark].self, marksURL) ?? []
            let t = round2(Date().timeIntervalSince1970 - state.startedAt)
            marks.append(Mark(label: label.isEmpty ? "mark \(marks.count + 1)" : label, t: t))
            try writeJSON(marks, marksURL)
            print("\(t)s  \(marks.last!.label)")

        case "stop":
            guard let state = readJSON(SimState.self, stateURL) else { fail("No recording is running for this project") }
            kill(state.pid, SIGINT)
            for _ in 0..<200 where kill(state.pid, 0) == 0 {
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            try? fm.removeItem(at: stateURL)
            guard fm.fileExists(atPath: movie.path) else { fail("The recording was not written") }
            if !fm.fileExists(atPath: dir.appendingPathComponent(ProjectStore.fileName).path) {
                try ProjectStore.save(Project(screen: MediaRef(file: "screen.mov")), to: dir)
            }
            let session = try await SessionBuilder.build(projectDir: dir, project: try ProjectStore.load(dir))
            print("Stopped. \(round2(session.screenDuration))s recorded, screen \(Int(session.renderer.screenSize.width))x\(Int(session.renderer.screenSize.height))")
            print("Project: \(dir.path)")

        default:
            fail(usage)
        }

    case "info":
        let dir = projectDir(args.first)
        let project = try ProjectStore.load(dir)
        if project.isStill {
            let (renderer, _) = try StillRenderer.load(projectDir: dir, project: project)
            print("screenshot: \(Int(renderer.screenSize.width))x\(Int(renderer.screenSize.height))")
            print("output: \(project.canvas.width)x\(project.canvas.height)")
            print("project.json:")
            print(try String(contentsOf: dir.appendingPathComponent(ProjectStore.fileName), encoding: .utf8))
            return
        }
        let session = try await SessionBuilder.build(projectDir: dir, project: project)
        print("screen: \(Int(session.renderer.screenSize.width))x\(Int(session.renderer.screenSize.height)), \(round2(session.screenDuration))s")
        print("output: \(project.canvas.width)x\(project.canvas.height) @ \(project.canvas.fps)fps, \(round2(session.duration))s after cuts")
        if !project.clips.isEmpty {
            print("clips (zoom and highlight times are on this edited timeline):")
            for s in session.spans {
                print("  \(round2(s.start))s to \(round2(s.end))s  \(s.file ?? project.screen.file) from \(round2(s.sourceStart))s")
            }
        }
        if let marks = readJSON([Mark].self, dir.appendingPathComponent("marks.json")), !marks.isEmpty {
            print("marks:")
            for m in marks { print("  \(m.t)s  \(m.label)") }
        }
        print("project.json:")
        print(try String(contentsOf: dir.appendingPathComponent(ProjectStore.fileName), encoding: .utf8))

    case "frame":
        guard let time = option("--time", "-t").flatMap(Double.init) else { fail("--time <seconds> is required") }
        let out = option("-o", "--out")
        let dir = projectDir(args.first)
        let session = try await SessionBuilder.build(projectDir: dir, project: try ProjectStore.load(dir))
        let url = out.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            ?? dir.appendingPathComponent("frame-\(time).png")
        try ImageWriter.write(try await Exporter.frame(session, at: time), to: url)
        print(url.path)

    case "still":
        let out = option("-o", "--out")
        let quality = option("--quality").flatMap(Double.init) ?? 0.9
        let dir = projectDir(args.first)
        let project = try ProjectStore.load(dir)
        guard project.isStill else { fail("This project is a video. Use: studio frame or studio render") }
        let url = out.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            ?? dir.appendingPathComponent("mockup.png")
        // A set of screenshots gives one file each: mockup-1.png, mockup-2.png and so on.
        let files = project.screenshotFiles
        for (i, file) in files.enumerated() {
            let dst = files.count == 1 ? url : url.deletingPathExtension().deletingLastPathComponent()
                .appendingPathComponent("\(url.deletingPathExtension().lastPathComponent)-\(i + 1).\(url.pathExtension)")
            try ImageWriter.write(try StillRenderer.render(projectDir: dir, project: project, file: file), to: dst, quality: quality)
            print(dst.path)
        }

    case "render":
        let out = option("-o", "--out")
        let web = flag("--web"), audio = flag("--audio")
        let size = option("--size").flatMap(Int.init), fps = option("--fps").flatMap(Int.init)
        let dir = projectDir(args.first)
        let loaded = try ProjectStore.load(dir)
        guard !loaded.isStill else { fail("This project is a screenshot. Use: studio still") }
        if web {
            let url = out.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
                ?? dir.appendingPathComponent("web.mp4")
            let files = try await WebExporter.export(
                projectDir: dir, project: loaded, to: url,
                options: .init(longSide: size ?? 1280, fps: fps ?? 30, audio: audio)
            )
            files.forEach { print($0.path) }
            return
        }
        let session = try await SessionBuilder.build(projectDir: dir, project: loaded)
        let url = out.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            ?? dir.appendingPathComponent("export.\(session.fileExtension)")
        if url.pathExtension.lowercased() != session.fileExtension {
            fail("This project exports as .\(session.fileExtension). Change the output name to end in .\(session.fileExtension)")
        }
        var last = -1
        try await Exporter.export(session, to: url) { p in
            let pct = Int(p * 10) * 10
            if pct != last {
                last = pct
                FileHandle.standardError.write("\(pct)%\n".data(using: .utf8)!)
            }
        }
        print(url.path)

    case "open":
        let dir = projectDir(args.first)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = ["-a", "PhoneStudio", dir.path]
        try p.run()
        p.waitUntilExit()
        if p.terminationStatus != 0 { fail("Could not open PhoneStudio. Build it first with ./build.sh") }

    default:
        print(usage)
    }
}

do {
    try await run()
} catch {
    fail("Error: \(error.localizedDescription)")
}
