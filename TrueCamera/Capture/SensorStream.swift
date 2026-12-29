import AVFoundation

enum SensorKind: String, CaseIterable {
    case lidar, trueDepth

    var deviceType: AVCaptureDevice.DeviceType {
        self == .lidar ? .builtInLiDARDepthCamera : .builtInTrueDepthCamera
    }

    var position: AVCaptureDevice.Position { self == .lidar ? .back : .front }
    var fileName: String { self == .lidar ? "lidar" : "truedepth" }

    var device: AVCaptureDevice? { AVCaptureDevice.default(deviceType, for: .video, position: position) }
}

struct CaptureError: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

/// One depth camera in a capture session: its input, synchronized colour and depth outputs, and dot renderer.
final class SensorStream: NSObject, AVCaptureDataOutputSynchronizerDelegate {
    struct Format {
        let video: AVCaptureDevice.Format
        let depth: AVCaptureDevice.Format

        var videoWidth: Int { Int(video.formatDescription.dimensions.width) }
        var depthWidth: Int { Int(depth.formatDescription.dimensions.width) }
    }

    static let frameRate = 30.0

    let kind: SensorKind
    let device: AVCaptureDevice
    let format: Format
    let renderer: PointRenderer

    /// Both are called on the queue given to `attach`.
    var onColor: ((SensorStream, CVPixelBuffer, CMTime) -> Void)?
    var onDepth: ((SensorStream, DepthFrame, ClipRecorder.FrameMeta, CMTime) -> Void)?

    private let videoOutput = AVCaptureVideoDataOutput()
    private let depthOutput = AVCaptureDepthDataOutput()
    private var synchronizer: AVCaptureDataOutputSynchronizer?

    init(kind: SensorKind, multiCam: Bool, maxWidth: Int) throws {
        guard let device = kind.device else {
            throw CaptureError(kind == .lidar ? "На этом iPhone нет LiDAR." : "На этом iPhone нет датчика Face ID.")
        }
        guard let format = Self.bestFormat(device, multiCam: multiCam, maxWidth: maxWidth) else {
            throw CaptureError("Камера не отдаёт глубину в этом режиме.")
        }
        guard let renderer = PointRenderer() else { throw CaptureError("Не удалось запустить графику Metal.") }
        self.kind = kind
        self.device = device
        self.format = format
        self.renderer = renderer
    }

    /// The most detailed depth first, then the largest video within `maxWidth`.
    static func bestFormat(_ device: AVCaptureDevice, multiCam: Bool, maxWidth: Int) -> Format? {
        func supportsRate(_ format: AVCaptureDevice.Format) -> Bool {
            format.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= frameRate && $0.maxFrameRate >= frameRate }
        }
        let videoTypes = [kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        let depthTypes = [kCVPixelFormatType_DepthFloat16, kCVPixelFormatType_DepthFloat32]
        var best: Format?
        for video in device.formats where supportsRate(video) {
            guard videoTypes.contains(video.formatDescription.mediaSubType.rawValue),
                  Int(video.formatDescription.dimensions.width) <= maxWidth,
                  !multiCam || video.isMultiCamSupported else { continue }
            for depth in video.supportedDepthDataFormats where supportsRate(depth) {
                guard depthTypes.contains(depth.formatDescription.mediaSubType.rawValue) else { continue }
                let candidate = Format(video: video, depth: depth)
                if let current = best,
                   (current.depthWidth, current.videoWidth) >= (candidate.depthWidth, candidate.videoWidth) { continue }
                best = candidate
            }
        }
        return best
    }

    /// Call between beginConfiguration and commitConfiguration.
    func attach(to session: AVCaptureSession, queue: DispatchQueue) throws {
        try device.lockForConfiguration()
        device.activeFormat = format.video
        device.activeDepthDataFormat = format.depth
        let duration = CMTime(value: 1, timescale: CMTimeScale(Self.frameRate))
        device.activeVideoMinFrameDuration = duration
        device.activeVideoMaxFrameDuration = duration
        device.unlockForConfiguration()

        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else { throw CaptureError("Не удалось подключить камеру.") }
        session.addInputWithNoConnections(input)

        videoOutput.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        ]
        videoOutput.alwaysDiscardsLateVideoFrames = true
        // Unfiltered depth keeps object edges sharp and leaves holes where the sensor saw nothing.
        depthOutput.isFilteringEnabled = false
        depthOutput.alwaysDiscardsLateDepthData = true

        for (output, type) in [(videoOutput, AVMediaType.video), (depthOutput, .depthData)] as [(AVCaptureOutput, AVMediaType)] {
            guard session.canAddOutput(output) else { throw CaptureError("Не удалось подключить поток камеры.") }
            session.addOutputWithNoConnections(output)
            guard let port = input.ports.first(where: { $0.mediaType == type }) else {
                throw CaptureError("Камера не отдаёт глубину в этом режиме.")
            }
            let connection = AVCaptureConnection(inputPorts: [port], output: output)
            guard session.canAddConnection(connection) else {
                throw CaptureError("Эти камеры не работают вместе на этом iPhone.")
            }
            session.addConnection(connection)
            // Files hold what the lens saw. Only the on-screen preview is mirrored.
            if connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = false
            }
        }

        let synchronizer = AVCaptureDataOutputSynchronizer(dataOutputs: [videoOutput, depthOutput])
        synchronizer.setDelegate(self, queue: queue)
        self.synchronizer = synchronizer
    }

    func dataOutputSynchronizer(_ synchronizer: AVCaptureDataOutputSynchronizer,
                                didOutput collection: AVCaptureSynchronizedDataCollection) {
        if let video = collection.synchronizedData(for: videoOutput) as? AVCaptureSynchronizedSampleBufferData,
           !video.sampleBufferWasDropped, let pixels = CMSampleBufferGetImageBuffer(video.sampleBuffer) {
            onColor?(self, pixels, video.timestamp)
        }
        if let synced = collection.synchronizedData(for: depthOutput) as? AVCaptureSynchronizedDepthData,
           !synced.depthDataWasDropped {
            let data = synced.depthData.depthDataType == kCVPixelFormatType_DepthFloat16
                ? synced.depthData : synced.depthData.converting(toDepthDataType: kCVPixelFormatType_DepthFloat16)
            let map = data.depthDataMap
            let intrinsics = Self.intrinsics(data, width: CVPixelBufferGetWidth(map), height: CVPixelBufferGetHeight(map))
            onDepth?(self, DepthFrame(depth: map, intrinsics: intrinsics, isFront: kind == .trueDepth),
                     .init(intrinsics: intrinsics, isAbsolute: data.depthDataAccuracy == .absolute), synced.timestamp)
        }
    }

    private static func intrinsics(_ data: AVDepthData, width: Int, height: Int) -> DepthIntrinsics {
        guard let calibration = data.cameraCalibrationData else { return .fallback(width: width, height: height) }
        let m = calibration.intrinsicMatrix
        let reference = calibration.intrinsicMatrixReferenceDimensions
        let sx = Float(width) / Float(reference.width), sy = Float(height) / Float(reference.height)
        return DepthIntrinsics(fx: m.columns.0.x * sx, fy: m.columns.1.y * sy,
                               cx: m.columns.2.x * sx, cy: m.columns.2.y * sy)
    }
}
