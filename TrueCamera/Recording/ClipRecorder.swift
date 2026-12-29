import AVFoundation

/// Writes every file of one recording. Call every method on the capture data queue.
final class ClipRecorder {
    struct FrameMeta {
        var intrinsics: DepthIntrinsics
        var isAbsolute: Bool
    }

    private final class SensorFiles {
        var color: MovieWriter?
        var points: MovieWriter?
        var raw: RawDepthWriter?
        var meta: FrameMeta?
        var depthSize = (width: 0, height: 0)
        var depthFrames = 0
    }

    let folder: URL
    private let date: Date
    /// Clockwise turn that makes each camera's native frame upright.
    private let rotation: [SensorKind: CGFloat]
    private let audioSettings: [String: Any]?
    private var sensors: [SensorKind: SensorFiles] = [:]
    private var scene: MovieWriter?
    private var start: CMTime?
    private var last: CMTime = .zero
    private(set) var error: Error?

    init(rotation: [SensorKind: CGFloat], audioSettings: [String: Any]?) throws {
        date = .now
        folder = try ClipStore.makeFolder(date: date)
        self.rotation = rotation
        self.audioSettings = audioSettings
    }

    func addColor(_ pixels: CVPixelBuffer, from kind: SensorKind, at time: CMTime) {
        attempt {
            let files = self.files(kind)
            if files.color == nil {
                files.color = try movie("\(kind.fileName)_color", pixels, rotation: rotation[kind] ?? 90,
                                        bitRate: 16_000_000, at: time, audio: audioSettings)
            }
            files.color?.append(pixels, at: time)
        }
    }

    func addDepth(_ frame: DepthFrame, points: CVPixelBuffer?, meta: FrameMeta, from kind: SensorKind, at time: CMTime) {
        attempt {
            let files = self.files(kind)
            let start = begin(at: time)
            guard time >= start else { return }
            if files.raw == nil {
                files.raw = try RawDepthWriter(url: url("\(kind.fileName)_depth", "tcd"),
                                               width: frame.width, height: frame.height)
                files.depthSize = (frame.width, frame.height)
                files.meta = meta
            }
            files.raw?.append(frame.depth, seconds: (time - start).seconds)
            files.depthFrames += 1
            guard let points else { return }
            if files.points == nil {
                // The dots are drawn upright for portrait already.
                files.points = try movie("\(kind.fileName)_points", points, rotation: (rotation[kind] ?? 90) - 90,
                                         bitRate: 24_000_000, at: time)
            }
            files.points?.append(points, at: time)
        }
    }

    func addScene(_ pixels: CVPixelBuffer, at time: CMTime) {
        attempt {
            if scene == nil {
                scene = try movie("scene_points", pixels, rotation: 0, bitRate: 24_000_000, at: time)
            }
            scene?.append(pixels, at: time)
        }
    }

    func addAudio(_ sample: CMSampleBuffer) {
        for files in sensors.values { files.color?.appendAudio(sample) }
    }

    /// Calls back on a private queue once every file is closed.
    func finish(_ completion: @escaping (Error?) -> Void) {
        let group = DispatchGroup()
        let lock = NSLock()
        var firstError = error
        let done: (Error?) -> Void = { error in
            lock.lock()
            if firstError == nil { firstError = error }
            lock.unlock()
            group.leave()
        }
        for files in sensors.values {
            for movie in [files.color, files.points].compactMap({ $0 }) {
                group.enter()
                movie.finish(done)
            }
            if let raw = files.raw {
                group.enter()
                raw.finish(done)
            }
        }
        if let scene {
            group.enter()
            scene.finish(done)
        }
        group.notify(queue: .global(qos: .userInitiated)) { [self] in
            do {
                if start == nil {
                    // Not a single frame arrived.
                    try FileManager.default.removeItem(at: folder)
                } else {
                    try ClipStore.save(info(), in: folder)
                }
            } catch {
                if firstError == nil { firstError = error }
            }
            completion(firstError)
        }
    }

    private func info() -> ClipInfo {
        let sensorInfo = sensors.sorted { $0.key.rawValue < $1.key.rawValue }.compactMap { kind, files -> SensorInfo? in
            guard let meta = files.meta else { return nil }
            let dropped = (files.color?.droppedFrames ?? 0) + (files.points?.droppedFrames ?? 0)
                + (files.raw?.droppedFrames ?? 0)
            return SensorInfo(sensor: kind.fileName, depthWidth: files.depthSize.width,
                              depthHeight: files.depthSize.height, intrinsics: meta.intrinsics,
                              depthIsAbsolute: meta.isAbsolute, colorFrames: files.color?.frames ?? 0,
                              depthFrames: files.depthFrames, droppedFrames: dropped)
        }
        return ClipInfo(date: date, duration: start.map { (last - $0).seconds } ?? 0, sensors: sensorInfo)
    }

    private func begin(at time: CMTime) -> CMTime {
        last = max(last, time)
        if let start { return start }
        start = time
        return time
    }

    private func files(_ kind: SensorKind) -> SensorFiles {
        if let files = sensors[kind] { return files }
        let files = SensorFiles()
        sensors[kind] = files
        return files
    }

    private func url(_ name: String, _ type: String) -> URL {
        folder.appendingPathComponent(name).appendingPathExtension(type)
    }

    private func movie(_ name: String, _ pixels: CVPixelBuffer, rotation: CGFloat, bitRate: Int,
                       at time: CMTime, audio: [String: Any]? = nil) throws -> MovieWriter {
        try MovieWriter(url: url(name, "mov"), width: CVPixelBufferGetWidth(pixels),
                        height: CVPixelBufferGetHeight(pixels), rotationDegrees: rotation, bitRate: bitRate,
                        startTime: begin(at: time), audioSettings: audio)
    }

    private func attempt(_ work: () throws -> Void) {
        guard error == nil else { return }
        do { try work() } catch { self.error = error }
    }
}
