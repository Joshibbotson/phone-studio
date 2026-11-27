import AVFoundation
import StudioCore
import SwiftUI

@MainActor
final class RecorderModel: ObservableObject {
    @Published var phones: [AVCaptureDevice] = []
    @Published var cameras: [AVCaptureDevice] = []
    @Published var mics: [AVCaptureDevice] = []
    @Published var phoneID = "" { didSet { if phoneID != oldValue { configurePhone() } } }
    @Published var cameraID = "" { didSet { if cameraID != oldValue { configureCamera() } } }
    @Published var micID = "" { didSet { if micID != oldValue { configureMic() } } }
    @Published var phoneRecorder: TrackRecorder?
    @Published var cameraRecorder: TrackRecorder?
    @Published var isRecording = false
    @Published var isFinishing = false
    @Published var elapsed: Double = 0
    @Published var message: String?

    private var micRecorder: TrackRecorder?
    private var projectDir: URL?
    private var startedAt = Date()
    private var timer: Timer?
    private var refreshTimer: Timer?

    func start() {
        CaptureDevices.allowScreenCaptureDevices()
        Task {
            let video = await AVCaptureDevice.requestAccess(for: .video)
            let audio = await AVCaptureDevice.requestAccess(for: .audio)
            if !video || !audio {
                message = "Camera and microphone access are needed. Allow PhoneStudio in System Settings › Privacy & Security."
            }
            refresh()
        }
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func stop() {
        refreshTimer?.invalidate()
        timer?.invalidate()
        [phoneRecorder, cameraRecorder, micRecorder].forEach { $0?.stopPreview() }
    }

    private func refresh() {
        guard !isRecording else { return }
        let p = CaptureDevices.phones, c = CaptureDevices.cameras, m = CaptureDevices.microphones
        if p.map(\.uniqueID) != phones.map(\.uniqueID) { phones = p }
        if c.map(\.uniqueID) != cameras.map(\.uniqueID) { cameras = c }
        if m.map(\.uniqueID) != mics.map(\.uniqueID) { mics = m }
        if !phones.contains(where: { $0.uniqueID == phoneID }) { phoneID = phones.first?.uniqueID ?? "" }
        if !cameraID.isEmpty, !cameras.contains(where: { $0.uniqueID == cameraID }) { cameraID = "" }
        if !micID.isEmpty, !mics.contains(where: { $0.uniqueID == micID }) { micID = "" }
    }

    private func make(_ id: String, from list: [AVCaptureDevice], video: Bool) -> TrackRecorder? {
        guard let device = list.first(where: { $0.uniqueID == id }) else { return nil }
        do {
            let recorder = try TrackRecorder(device: device, video: video)
            recorder.startPreview()
            return recorder
        } catch {
            message = error.localizedDescription
            return nil
        }
    }

    private func configurePhone() {
        phoneRecorder?.stopPreview()
        phoneRecorder = make(phoneID, from: phones, video: true)
    }

    private func configureCamera() {
        cameraRecorder?.stopPreview()
        cameraRecorder = make(cameraID, from: cameras, video: true)
    }

    private func configureMic() {
        micRecorder?.stopPreview()
        micRecorder = make(micID, from: mics, video: false)
    }

    func record() {
        guard let phoneRecorder else { return }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let dir = AppModel.projectsFolder.appendingPathComponent("Recording \(formatter.string(from: Date())).phonestudio")
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            message = error.localizedDescription
            return
        }
        projectDir = dir
        phoneRecorder.beginRecording(to: dir.appendingPathComponent("screen.mov"))
        cameraRecorder?.beginRecording(to: dir.appendingPathComponent("camera.mov"))
        micRecorder?.beginRecording(to: dir.appendingPathComponent("mic.m4a"))
        startedAt = Date()
        elapsed = 0
        isRecording = true
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.elapsed = Date().timeIntervalSince(self.startedAt)
            }
        }
    }

    /// Finishes the files and returns the new project folder.
    func finish() async -> URL? {
        guard let dir = projectDir, let phoneRecorder else { return nil }
        timer?.invalidate()
        isFinishing = true
        defer {
            isFinishing = false
            isRecording = false
        }
        let screenStart = await phoneRecorder.endRecording()
        let cameraStart = await cameraRecorder?.endRecording()
        let micStart = await micRecorder?.endRecording()
        guard let screenStart else {
            message = "Nothing was captured from the iPhone. Unlock it, keep it connected by cable, and try again."
            return nil
        }
        var project = Project(screen: MediaRef(file: "screen.mov"))
        if let cameraStart { project.camera = MediaRef(file: "camera.mov", offset: cameraStart - screenStart) }
        if let micStart { project.mic = MediaRef(file: "mic.m4a", offset: micStart - screenStart) }
        do {
            try ProjectStore.save(project, to: dir)
        } catch {
            message = error.localizedDescription
            return nil
        }
        return dir
    }
}

struct RecorderView: View {
    @EnvironmentObject var app: AppModel
    @StateObject private var model = RecorderModel()

    var body: some View {
        HStack(spacing: 0) {
            preview
            Divider()
            controls.frame(width: 300)
        }
        .onAppear { model.start() }
        .onDisappear { model.stop() }
    }

    private var preview: some View {
        ZStack(alignment: .bottomTrailing) {
            Color.black
            if let phone = model.phoneRecorder {
                CapturePreview(session: phone.session).padding(24)
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "iphone.slash").font(.system(size: 40))
                    Text("No iPhone found").font(.title3.weight(.semibold))
                    Text("Connect it by cable, unlock it, and tap Trust if asked.\nIt can take a few seconds to appear.")
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                }
                .foregroundStyle(.white)
            }
            if let camera = model.cameraRecorder {
                CapturePreview(session: camera.session, gravity: .resizeAspectFill)
                    .frame(width: 160, height: 160)
                    .clipShape(Circle())
                    .overlay(Circle().stroke(.white.opacity(0.9), lineWidth: 3))
                    .scaleEffect(x: -1)
                    .padding(24)
            }
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("New Recording").font(.title2.weight(.semibold))

            source("iPhone", selection: $model.phoneID, devices: model.phones, none: nil)
            source("Camera", selection: $model.cameraID, devices: model.cameras, none: "No camera")
            source("Microphone", selection: $model.micID, devices: model.mics, none: "No microphone")

            if let message = model.message {
                Text(message).font(.callout).foregroundStyle(.red)
            }
            Spacer()

            if model.isRecording {
                Text(timeString(model.elapsed))
                    .font(.system(size: 34, weight: .medium).monospacedDigit())
                    .frame(maxWidth: .infinity)
            }
            Button {
                if model.isRecording {
                    Task {
                        if let dir = await model.finish() { app.open(dir) }
                    }
                } else {
                    model.record()
                }
            } label: {
                Label(
                    model.isFinishing ? "Saving…" : model.isRecording ? "Stop Recording" : "Start Recording",
                    systemImage: model.isRecording ? "stop.fill" : "record.circle"
                )
                .frame(maxWidth: .infinity)
            }
            .controlSize(.extraLarge)
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .disabled(model.phoneRecorder == nil || model.isFinishing)
            .keyboardShortcut(.return, modifiers: .command)

            Button("Cancel") { app.screen = .home }
                .frame(maxWidth: .infinity)
                .disabled(model.isRecording)
        }
        .padding(20)
    }

    private func source(_ title: String, selection: Binding<String>, devices: [AVCaptureDevice], none: String?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.headline)
            Picker(title, selection: selection) {
                if let none {
                    Text(none).tag("")
                } else if devices.isEmpty {
                    Text("Not connected").tag("")
                }
                ForEach(devices, id: \.uniqueID) { Text($0.localizedName).tag($0.uniqueID) }
            }
            .labelsHidden()
            .disabled(model.isRecording)
        }
    }
}

func timeString(_ t: Double) -> String {
    let s = max(t, 0)
    return String(format: "%d:%04.1f", Int(s) / 60, s.truncatingRemainder(dividingBy: 60))
}
