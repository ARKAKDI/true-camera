import AVFoundation
import SwiftUI

enum CaptureMode: String, CaseIterable, Identifiable {
    case both, lidar, trueDepth

    var id: String { rawValue }

    var title: String {
        switch self {
        case .both: "Обе стороны"
        case .lidar: "LiDAR"
        case .trueDepth: "Face ID"
        }
    }

    var sensors: [SensorKind] {
        switch self {
        case .both: [.lidar, .trueDepth]
        case .lidar: [.lidar]
        case .trueDepth: [.trueDepth]
        }
    }
}

/// Owns the capture session. Published values change on the main queue only.
final class CaptureController: NSObject, ObservableObject {
    @Published private(set) var mode: CaptureMode = .lidar
    @Published private(set) var modes: [CaptureMode] = []
    @Published private(set) var isReady = false
    @Published private(set) var isRecording = false
    @Published private(set) var isSaving = false
    @Published private(set) var recordingSince: Date?
    @Published private(set) var isHot = false
    @Published private(set) var diagnostics = ""
    @Published var message: String?
    @Published var style = PointStyle() {
        didSet {
            let style = style
            UserDefaults.standard.set(try? JSONEncoder().encode(style), forKey: Self.styleKey)
            dataQueue.async { self.liveStyle = style }
        }
    }

    let colorSinks: [SensorKind: PreviewSink] = [.lidar: PreviewSink(), .trueDepth: PreviewSink()]
    let pointSinks: [SensorKind: PreviewSink] = [.lidar: PreviewSink(), .trueDepth: PreviewSink()]
    let sceneSink = PreviewSink()

    private static let styleKey = "pointStyle"
    private static let minimumFreeBytes: Int64 = 1_000_000_000

    private let sessionQueue = DispatchQueue(label: "truecamera.session")
    private let dataQueue = DispatchQueue(label: "truecamera.data", qos: .userInitiated,
                                          autoreleaseFrequency: .workItem)

    // Session queue only.
    private var session: AVCaptureSession?
    private var streams: [SensorStream] = []
    private var rotations: [SensorKind: AVCaptureDevice.RotationCoordinator] = [:]
    private var audioOutput: AVCaptureAudioDataOutput?
    private var activeMode: CaptureMode?
    private var report = ""
    private var wantsRunning = false
    private var failures = 0

    // Main queue only.
    private var afterSaving: [() -> Void] = []

    // Data queue only.
    private var liveStyle = PointStyle()
    private var recorder: ClipRecorder?
    private var latest: [SensorKind: DepthFrame] = [:]
    private var sceneRenderer: PointRenderer?
    private var lastSpaceCheck = Date.distantPast
    private var reported: Set<SensorKind> = []

    override init() {
        super.init()
        if let data = UserDefaults.standard.data(forKey: Self.styleKey),
           var saved = try? JSONDecoder().decode(PointStyle.self, from: data) {
            saved.yaw = 0
            saved.pitch = 0
            style = saved
            dataQueue.async { self.liveStyle = saved }
        }
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(sessionFailed), name: AVCaptureSession.runtimeErrorNotification, object: nil)
        center.addObserver(self, selector: #selector(sessionInterrupted), name: AVCaptureSession.wasInterruptedNotification, object: nil)
        center.addObserver(self, selector: #selector(thermalStateChanged), name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
    }

    // MARK: Session

    /// Safe to call every time the app becomes active.
    func activate() {
        // Unit tests run inside the app, and a permission prompt would get in their way.
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        AVCaptureDevice.requestAccess(for: .video) { allowed in
            guard allowed else {
                DispatchQueue.main.async {
                    self.message = "Нет доступа к камере. Включите его в Настройках iPhone, раздел True Camera."
                }
                return
            }
            AVCaptureDevice.requestAccess(for: .audio) { _ in
                self.sessionQueue.async { self.resume() }
            }
        }
    }

    func deactivate() {
        sessionQueue.async { self.wantsRunning = false }
        stopRecording {
            self.sessionQueue.async {
                // The person may have come back while the files were being closed.
                if !self.wantsRunning { self.session?.stopRunning() }
            }
        }
    }

    func select(_ mode: CaptureMode) {
        guard mode != self.mode, !isRecording, !isSaving else { return }
        self.mode = mode
        isReady = false
        sessionQueue.async { self.open(mode) }
    }

    private func resume() {
        wantsRunning = true
        if let session {
            if !session.isRunning { session.startRunning() }
            return
        }
        let modes = availableModes()
        guard let first = modes.first else {
            publish { $0.message = "На этом iPhone нет ни LiDAR, ни датчика Face ID." }
            return
        }
        publish {
            $0.modes = modes
            $0.mode = first
        }
        open(first)
    }

    private func availableModes() -> [CaptureMode] {
        let lidar = SensorKind.lidar.device, front = SensorKind.trueDepth.device
        var modes: [CaptureMode] = []
        var lines = ["iOS \(ProcessInfo.processInfo.operatingSystemVersionString)",
                     "LiDAR: \(lidar == nil ? "нет" : "есть"), TrueDepth: \(front == nil ? "нет" : "есть")",
                     "Несколько камер сразу: \(AVCaptureMultiCamSession.isMultiCamSupported ? "да" : "нет")"]
        if let lidar, let front, AVCaptureMultiCamSession.isMultiCamSupported {
            let discovery = AVCaptureDevice.DiscoverySession(
                deviceTypes: SensorKind.allCases.map(\.deviceType), mediaType: .video, position: .unspecified)
            let paired = discovery.supportedMultiCamDeviceSets.contains { $0.isSuperset(of: [lidar, front]) }
            let depth = [lidar, front].map { SensorStream.bestFormat($0, multiCam: true, maxWidth: 1920) != nil }
            lines.append("LiDAR вместе с TrueDepth: \(paired ? "да" : "нет")")
            lines.append("Глубина при съёмке двумя камерами: LiDAR \(depth[0] ? "да" : "нет"), TrueDepth \(depth[1] ? "да" : "нет")")
            if paired, depth[0], depth[1] { modes.append(.both) }
        }
        if lidar != nil { modes.append(.lidar) }
        if front != nil { modes.append(.trueDepth) }
        report = lines.joined(separator: "\n")
        return modes
    }

    private func open(_ mode: CaptureMode) {
        publish { $0.isReady = false }
        session?.stopRunning()
        session = nil
        streams = []
        rotations = [:]
        audioOutput = nil
        dataQueue.sync {
            latest = [:]
            reported = []
            sceneRenderer = mode == .both ? PointRenderer() : nil
        }
        for sink in Array(colorSinks.values) + Array(pointSinks.values) + [sceneSink] { sink.clear() }
        if activeMode != mode { failures = 0 }
        activeMode = mode
        do {
            // A camera that keeps failing is treated like one that cannot be opened.
            if failures > 2 { throw CaptureError("Камера несколько раз остановилась с ошибкой.") }
            try build(mode)
            session?.startRunning()
            let summary = streams.map {
                let video = $0.format.video.formatDescription.dimensions, depth = $0.format.depth.formatDescription.dimensions
                return "\($0.kind.fileName): видео \(video.width)×\(video.height), глубина \(depth.width)×\(depth.height)"
            }
            let cost = (session as? AVCaptureMultiCamSession).map { "\nНагрузка: \($0.hardwareCost), нагрев \($0.systemPressureCost)" } ?? ""
            let text = "\(report)\nРежим: \(mode.title)\n\(summary.joined(separator: "\n"))\(cost)"
            publish {
                $0.diagnostics = text
                $0.isReady = true
            }
        } catch {
            session = nil
            report += "\n\(mode.title): \(error.localizedDescription)"
            let text = report
            publish {
                $0.diagnostics = text
                let controller = $0
                controller.modes.removeAll { $0 == mode }
                controller.message = "Режим «\(mode.title)» недоступен. \(error.localizedDescription)"
                if let next = controller.modes.first {
                    controller.mode = next
                    controller.sessionQueue.async { controller.open(next) }
                }
            }
        }
    }

    private func build(_ mode: CaptureMode) throws {
        let multiCam = mode.sensors.count > 1
        // Two cameras share one hardware budget, so step the video size down until they fit.
        for maxWidth in multiCam ? [1920, 1280, 640] : [1920] {
            let session = multiCam ? AVCaptureMultiCamSession() : AVCaptureSession()
            session.beginConfiguration()
            var streams: [SensorStream] = []
            do {
                if !multiCam { session.sessionPreset = .inputPriority }
                for kind in mode.sensors {
                    let stream = try SensorStream(kind: kind, multiCam: multiCam, maxWidth: maxWidth)
                    try stream.attach(to: session, queue: dataQueue)
                    stream.onColor = { [weak self] in self?.received(color: $1, from: $0, at: $2) }
                    stream.onDepth = { [weak self] in self?.received(depth: $1, meta: $2, from: $0, at: $3) }
                    streams.append(stream)
                }
                audioOutput = addMicrophone(to: session)
                session.commitConfiguration()
            } catch {
                session.commitConfiguration()
                throw error
            }
            if let multi = session as? AVCaptureMultiCamSession, multi.hardwareCost > 1 { continue }
            self.session = session
            self.streams = streams
            for stream in streams {
                rotations[stream.kind] = AVCaptureDevice.RotationCoordinator(device: stream.device, previewLayer: nil)
            }
            return
        }
        throw CaptureError("Обе камеры вместе превышают возможности этого iPhone.")
    }

    /// Recording works without sound when there is no microphone access.
    private func addMicrophone(to session: AVCaptureSession) -> AVCaptureAudioDataOutput? {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
              let device = AVCaptureDevice.default(for: .audio),
              let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else { return nil }
        session.addInputWithNoConnections(input)
        let output = AVCaptureAudioDataOutput()
        guard session.canAddOutput(output), let port = input.ports.first(where: { $0.mediaType == .audio }) else { return nil }
        session.addOutputWithNoConnections(output)
        let connection = AVCaptureConnection(inputPorts: [port], output: output)
        guard session.canAddConnection(connection) else { return nil }
        session.addConnection(connection)
        output.setSampleBufferDelegate(self, queue: dataQueue)
        return output
    }

    // MARK: Frames, on the data queue

    private func received(color pixels: CVPixelBuffer, from stream: SensorStream, at time: CMTime) {
        if let preview = stream.colorPreview.render(pixels) { colorSinks[stream.kind]?.show(preview) }
        recorder?.addColor(pixels, from: stream.kind, at: time)
        checkRecording()
    }

    private func received(depth frame: DepthFrame, meta: ClipRecorder.FrameMeta, from stream: SensorStream, at time: CMTime) {
        var style = liveStyle
        if sceneRenderer != nil {
            // With two cameras, dragging turns the common scene and the tiles stay straight.
            style.yaw = 0
            style.pitch = 0
        }
        let points = stream.renderer.renderView(frame, style: style)
        if let points { pointSinks[stream.kind]?.show(points) }
        recorder?.addDepth(frame, points: points, meta: meta, from: stream.kind, at: time)
        checkRecording()
        if let text = stream.frameReport, reported.insert(stream.kind).inserted {
            publish { $0.diagnostics += "\n" + text }
        }
        // Once, a few seconds in: tells apart "no frames" from "frames not shown".
        if stream.depthFrames == 150 {
            let text = "\(stream.kind.fileName): за 150 кадров глубины пришло \(stream.colorFrames) кадров видео, "
                + "пропуски: \(stream.dropped), экран: \(colorSinks[stream.kind]?.state ?? "")"
            publish { $0.diagnostics += "\n" + text }
        }

        guard let sceneRenderer else { return }
        latest[stream.kind] = frame
        // The rear camera sets the pace of the scene.
        guard stream.kind == .lidar else { return }
        var sceneStyle = liveStyle
        if sceneStyle.sway { sceneStyle.yaw += Float(sin(time.seconds * 0.4)) * 0.5 }
        if let scene = sceneRenderer.renderScene(Array(latest.values), style: sceneStyle) {
            sceneSink.show(scene)
            recorder?.addScene(scene, at: time)
        }
    }

    private func checkRecording() {
        guard let recorder else { return }
        if let error = recorder.error {
            stop(because: "Запись остановлена: \(error.localizedDescription)")
        } else if Date.now.timeIntervalSince(lastSpaceCheck) > 3 {
            lastSpaceCheck = .now
            if ClipStore.freeBytes < Self.minimumFreeBytes {
                stop(because: "Запись остановлена: на iPhone почти не осталось места.")
            }
        }
    }

    // MARK: Recording

    func startRecording() {
        guard isReady, !isRecording, !isSaving else { return }
        guard ClipStore.freeBytes > Self.minimumFreeBytes else {
            message = "Мало свободного места. Освободите хотя бы 1 ГБ."
            return
        }
        isRecording = true
        recordingSince = .now
        // iOS gives a short time to close the files if the app leaves the screen.
        var task = UIBackgroundTaskIdentifier.invalid
        let end = {
            guard task != .invalid else { return }
            UIApplication.shared.endBackgroundTask(task)
            task = .invalid
        }
        task = UIApplication.shared.beginBackgroundTask(expirationHandler: end)
        afterSaving = [end]
        UIApplication.shared.isIdleTimerDisabled = true
        sessionQueue.async {
            var rotation: [SensorKind: CGFloat] = [:]
            for stream in self.streams {
                let angle = self.rotations[stream.kind]?.videoRotationAngleForHorizonLevelCapture ?? 90
                rotation[stream.kind] = (angle - stream.bufferAngle + 360).truncatingRemainder(dividingBy: 360)
            }
            let audio = self.audioOutput?.recommendedAudioSettingsForAssetWriter(writingTo: .mov)
            do {
                let recorder = try ClipRecorder(rotation: rotation, audioSettings: audio)
                self.dataQueue.async { self.recorder = recorder }
            } catch {
                self.publish {
                    $0.recordingEnded()
                    $0.message = "Не удалось начать запись: \(error.localizedDescription)"
                }
            }
        }
    }

    /// Runs `completion` once the files are closed, or at once when nothing is being recorded.
    func stopRecording(then completion: (() -> Void)? = nil) {
        guard isRecording else {
            completion?()
            return
        }
        if let completion { afterSaving.append(completion) }
        guard !isSaving else { return }
        isSaving = true
        // Passing through the session queue keeps a stop behind the start that came before it.
        sessionQueue.async {
            self.dataQueue.async {
                guard let recorder = self.recorder else {
                    self.publish { $0.recordingEnded() }
                    return
                }
                self.recorder = nil
                recorder.finish { error in
                    self.publish {
                        if let error { $0.message = "Запись сохранена не полностью: \(error.localizedDescription)" }
                        $0.recordingEnded()
                    }
                }
            }
        }
    }

    private func recordingEnded() {
        guard isRecording else { return }
        isRecording = false
        isSaving = false
        recordingSince = nil
        UIApplication.shared.isIdleTimerDisabled = false
        let actions = afterSaving
        afterSaving = []
        actions.forEach { $0() }
    }

    private func stop(because reason: String) {
        publish {
            guard $0.isRecording, !$0.isSaving else { return }
            $0.message = reason
            $0.stopRecording()
        }
    }

    // MARK: System events

    @objc private func sessionFailed(_ note: Notification) {
        let error = note.userInfo?[AVCaptureSessionErrorKey] as? Error
        stop(because: "Камера остановилась: \(error?.localizedDescription ?? "неизвестная ошибка")")
        sessionQueue.async {
            guard let failed = note.object as? AVCaptureSession, failed === self.session, let mode = self.activeMode else { return }
            self.failures += 1
            self.open(mode)
        }
    }

    @objc private func sessionInterrupted(_ note: Notification) {
        let reason = (note.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int)
            .flatMap(AVCaptureSession.InterruptionReason.init(rawValue:))
        let text = switch reason {
        case .videoDeviceNotAvailableInBackground: "приложение было свёрнуто"
        case .audioDeviceInUseByAnotherClient: "микрофон занят звонком или другим приложением"
        case .videoDeviceInUseByAnotherClient: "камеру заняло другое приложение"
        case .videoDeviceNotAvailableDueToSystemPressure: "iPhone перегрелся"
        default: "камера стала недоступна"
        }
        stop(because: "Запись остановлена: \(text).")
    }

    @objc private func thermalStateChanged() {
        let state = ProcessInfo.processInfo.thermalState
        publish { $0.isHot = state == .serious || state == .critical }
        if state == .critical { stop(because: "Запись остановлена: iPhone перегрелся.") }
    }

    private func publish(_ change: @escaping (CaptureController) -> Void) {
        DispatchQueue.main.async { change(self) }
    }
}

extension CaptureController: AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        recorder?.addAudio(sampleBuffer)
    }
}
