import SwiftUI
import AVFoundation
import os

/// One video frame: upright portrait buffer, capture time on the host clock.
nonisolated struct CameraFrame: @unchecked Sendable {
    let pixelBuffer: CVPixelBuffer
    let timestamp: CMTime
}

final class Camera: NSObject {
    let session = AVCaptureSession()
    private let videoOutput = AVCaptureVideoDataOutput()
    private let videoQueue = DispatchQueue(label: "Camera.video")
    // Written from the main actor (frames()), read on videoQueue (delegate).
    nonisolated private let frameContinuation = OSAllocatedUnfairLock<AsyncStream<CameraFrame>.Continuation?>(initialState: nil)

    override init() {
        super.init()
        configureSession()
    }

    private func configureSession() {
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input),
              session.canAddOutput(videoOutput)
        else { return }

        session.beginConfiguration()
        session.addInput(input)
        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.setSampleBufferDelegate(self, queue: videoQueue)
        session.addOutput(videoOutput)
        // Upright portrait buffers, same field of view as the preview (no preset or stabilization change).
        if let connection = videoOutput.connection(with: .video),
           connection.isVideoRotationAngleSupported(90) {
            connection.videoRotationAngle = 90
        }
        session.commitConfiguration()

        Task.detached { [session] in
            session.startRunning()
        }
    }

    func stopSession() {
        Task.detached { [session] in
            session.stopRunning()
        }
    }

    /// A new stream of video frames, newest only. A later call finishes the previous stream.
    func frames() -> AsyncStream<CameraFrame> {
        let (stream, continuation) = AsyncStream.makeStream(of: CameraFrame.self, bufferingPolicy: .bufferingNewest(1))
        frameContinuation.withLock { current in
            current?.finish()
            current = continuation
        }
        return stream
    }
}

extension Camera: AVCaptureVideoDataOutputSampleBufferDelegate {
    nonisolated func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        var time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        // Buffer timestamps use the input port's clock; convert to the host clock.
        if let clock = connection.inputPorts.first?.clock {
            time = CMSyncConvertTime(time, from: clock, to: CMClockGetHostTimeClock())
        }
        let frame = CameraFrame(pixelBuffer: pixelBuffer, timestamp: time)
        frameContinuation.withLock { _ = $0?.yield(frame) }
    }
}

final class CameraPreviewUIView: UIView {
    private let previewLayer: AVCaptureVideoPreviewLayer

    init(camera: Camera) {
        previewLayer = AVCaptureVideoPreviewLayer(session: camera.session)
        super.init(frame: .zero)
        previewLayer.videoGravity = .resizeAspectFill
        layer.addSublayer(previewLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        previewLayer.frame = bounds
    }
}

struct CameraPreview: UIViewRepresentable {
    let camera: Camera

    func makeUIView(context: Context) -> CameraPreviewUIView {
        CameraPreviewUIView(camera: camera)
    }

    func updateUIView(_ uiView: CameraPreviewUIView, context: Context) {}
}
