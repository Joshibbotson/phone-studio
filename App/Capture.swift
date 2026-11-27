import AVFoundation
import CoreMediaIO
import SwiftUI

enum CaptureDevices {
    /// A connected iPhone only shows up as a capture device after this opt-in.
    static func allowScreenCaptureDevices() {
        var address = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyAllowScreenCaptureDevices),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        var allow: UInt32 = 1
        CMIOObjectSetPropertyData(
            CMIOObjectID(kCMIOObjectSystemObject), &address, 0, nil,
            UInt32(MemoryLayout<UInt32>.size), &allow
        )
    }

    static var phones: [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.external], mediaType: .muxed, position: .unspecified).devices
    }

    static var cameras: [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
            mediaType: .video, position: .unspecified
        ).devices
    }

    static var microphones: [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone], mediaType: .audio, position: .unspecified).devices
    }
}

/// One capture device with a live preview session, recorded to its own file.
final class TrackRecorder: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    let session = AVCaptureSession()
    let isVideo: Bool
    private let queue = DispatchQueue(label: "phonestudio.capture")
    private var url: URL?
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var recording = false
    /// Host-clock time of the first recorded sample, used to line tracks up.
    private var startHostTime: Double?

    init(device: AVCaptureDevice, video: Bool) throws {
        isVideo = video
        super.init()
        let deviceInput = try AVCaptureDeviceInput(device: device)
        session.beginConfiguration()
        guard session.canAddInput(deviceInput) else { throw CaptureError.cannotUse(device.localizedName) }
        session.addInput(deviceInput)
        if video {
            let out = AVCaptureVideoDataOutput()
            out.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            ]
            out.alwaysDiscardsLateVideoFrames = false
            out.setSampleBufferDelegate(self, queue: queue)
            guard session.canAddOutput(out) else { throw CaptureError.cannotUse(device.localizedName) }
            session.addOutput(out)
        } else {
            let out = AVCaptureAudioDataOutput()
            out.setSampleBufferDelegate(self, queue: queue)
            guard session.canAddOutput(out) else { throw CaptureError.cannotUse(device.localizedName) }
            session.addOutput(out)
        }
        session.commitConfiguration()
    }

    enum CaptureError: LocalizedError {
        case cannotUse(String)
        var errorDescription: String? {
            if case .cannotUse(let name) = self { return "Could not capture from \(name)" }
            return nil
        }
    }

    func startPreview() {
        queue.async { if !self.session.isRunning { self.session.startRunning() } }
    }

    func stopPreview() {
        queue.async { if self.session.isRunning { self.session.stopRunning() } }
    }

    func beginRecording(to url: URL) {
        queue.async {
            try? FileManager.default.removeItem(at: url)
            self.url = url
            self.writer = nil
            self.input = nil
            self.startHostTime = nil
            self.recording = true
        }
    }

    /// Returns the host-clock start time, or nil if nothing was captured.
    func endRecording() async -> Double? {
        await withCheckedContinuation { continuation in
            queue.async {
                self.recording = false
                guard let writer = self.writer, writer.status == .writing else {
                    continuation.resume(returning: nil)
                    return
                }
                let start = self.startHostTime
                self.input?.markAsFinished()
                writer.finishWriting {
                    continuation.resume(returning: writer.status == .completed ? start : nil)
                }
                self.writer = nil
                self.input = nil
            }
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard recording, let url, CMSampleBufferDataIsReady(sampleBuffer),
              let format = CMSampleBufferGetFormatDescription(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)

        if writer == nil {
            do {
                let w = try AVAssetWriter(outputURL: url, fileType: isVideo ? .mov : .m4a)
                let i: AVAssetWriterInput
                if isVideo {
                    let dims = CMVideoFormatDescriptionGetDimensions(format)
                    i = AVAssetWriterInput(mediaType: .video, outputSettings: [
                        AVVideoCodecKey: AVVideoCodecType.h264,
                        AVVideoWidthKey: Int(dims.width),
                        AVVideoHeightKey: Int(dims.height),
                        AVVideoCompressionPropertiesKey: [
                            AVVideoAverageBitRateKey: 16_000_000,
                            AVVideoExpectedSourceFrameRateKey: 60,
                        ],
                    ])
                } else {
                    let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee
                    i = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                        AVFormatIDKey: kAudioFormatMPEG4AAC,
                        AVSampleRateKey: asbd?.mSampleRate ?? 48_000,
                        AVNumberOfChannelsKey: min(Int(asbd?.mChannelsPerFrame ?? 1), 2),
                        AVEncoderBitRateKey: 160_000,
                    ])
                }
                i.expectsMediaDataInRealTime = true
                guard w.canAdd(i) else { recording = false; return }
                w.add(i)
                guard w.startWriting() else { recording = false; return }
                w.startSession(atSourceTime: pts)
                writer = w
                input = i
                let clock = session.synchronizationClock ?? CMClockGetHostTimeClock()
                startHostTime = CMSyncConvertTime(pts, from: clock, to: CMClockGetHostTimeClock()).seconds
            } catch {
                recording = false
                return
            }
        }
        if let input, input.isReadyForMoreMediaData {
            input.append(sampleBuffer)
        }
    }
}

/// Live camera or phone preview.
struct CapturePreview: NSViewRepresentable {
    let session: AVCaptureSession
    var gravity: AVLayerVideoGravity = .resizeAspect

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = gravity
        view.layer = layer
        view.wantsLayer = true
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        guard let layer = view.layer as? AVCaptureVideoPreviewLayer else { return }
        if layer.session !== session { layer.session = session }
        layer.videoGravity = gravity
    }
}
