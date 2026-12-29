import AVFoundation
import UIKit
import XCTest
@testable import TrueCamera

/// Files land in $OUT_DIR when CI sets it, so that a person can look at the pictures.
final class RenderTests: XCTestCase {
    private var folder: URL {
        ProcessInfo.processInfo.environment["OUT_DIR"].map { URL(fileURLWithPath: $0) } ?? FileManager.default.temporaryDirectory
    }

    /// A ball 0.6 m away in front of a wall, off-centre so that a wrong turn or flip is visible.
    /// Sensor space is landscape; +x there is down in portrait and +y is left.
    private func ball(wall: Float, isFront: Bool, noise: Float = 0, centerY: Int = 160) throws -> DepthFrame {
        let width = 640, height = 480
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_DepthFloat16, [
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
        ] as CFDictionary, &buffer)
        let depth = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(depth, [])
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(depth))
        for y in 0..<height {
            let row = (base + y * CVPixelBufferGetBytesPerRow(depth)).assumingMemoryBound(to: Float16.self)
            for x in 0..<width {
                let dx = Float(x - 160) / 120, dy = Float(y - centerY) / 120
                let r = dx * dx + dy * dy
                // Right quarter of the sensor (bottom of the portrait frame) has no data.
                let z = r < 1 ? 0.6 - 0.12 * (1 - r).squareRoot() : wall
                row[x] = x > 560 ? .nan : Float16(z + (noise > 0 ? .random(in: -noise...noise) : 0))
            }
        }
        CVPixelBufferUnlockBaseAddress(depth, [])
        return DepthFrame(depth: depth, intrinsics: DepthIntrinsics(fx: 560, fy: 560, cx: 320, cy: 240), isFront: isFront)
    }

    private func brightness(_ buffer: CVPixelBuffer, x: ClosedRange<Double>, y: ClosedRange<Double>) -> Double {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let width = Double(CVPixelBufferGetWidth(buffer)), height = Double(CVPixelBufferGetHeight(buffer))
        let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        var sum = 0.0, count = 0.0
        for py in Int(y.lowerBound * height)..<Int(y.upperBound * height) {
            for px in Int(x.lowerBound * width)..<Int(x.upperBound * width) {
                sum += Double(base[py * CVPixelBufferGetBytesPerRow(buffer) + px * 4 + 1])
                count += 1
            }
        }
        return sum / count
    }

    private func save(_ buffer: CVPixelBuffer, _ name: String) throws {
        let image = CIImage(cvPixelBuffer: buffer)
        let cg = try XCTUnwrap(CIContext().createCGImage(image, from: image.extent))
        try XCTUnwrap(UIImage(cgImage: cg).pngData()).write(to: folder.appendingPathComponent(name))
    }

    func testViewIsUprightDotsOnBlack() throws {
        let renderer = try XCTUnwrap(PointRenderer())
        var style = PointStyle()
        style.colored = false
        style.frontRange = 3
        let image = try XCTUnwrap(renderer.renderView(ball(wall: 2, isFront: true), style: style))
        try save(image, "view_white.png")
        XCTAssertEqual(CVPixelBufferGetWidth(image), 1080)
        XCTAssertEqual(CVPixelBufferGetHeight(image), 1440)
        // The ball at sensor (160, 160) of 640x480 belongs at the upper right in portrait.
        let ballLight = brightness(image, x: 0.6...0.73, y: 0.2...0.3)
        let wallLight = brightness(image, x: 0.05...0.2, y: 0.5...0.6)
        XCTAssertGreaterThan(ballLight, wallLight + 10)
        XCTAssertGreaterThan(wallLight, 10)
        XCTAssertLessThan(ballLight, 200, "dots must not merge into a solid shape")
        XCTAssertEqual(brightness(image, x: 0...1, y: 0.9...1), 0, "no data must stay black")

        // Light comes from the upper left, so the ball must not look flat.
        let lit = brightness(image, x: 0.5...0.56, y: 0.13...0.17)
        let shaded = brightness(image, x: 0.77...0.83, y: 0.33...0.37)
        XCTAssertGreaterThan(lit, shaded * 1.5)

        style.frontRange = 1.2
        try save(XCTUnwrap(renderer.renderView(ball(wall: 2, isFront: true), style: style)), "view_faceid.png")
        style.colored = true
        try save(XCTUnwrap(renderer.renderView(ball(wall: 2, isFront: true), style: style)), "view_front.png")
        style.yaw = 0.5
        // The turning point follows the subject over about a second.
        for _ in 0..<60 { _ = try renderer.renderView(ball(wall: 2, isFront: true), style: style) }
        try save(XCTUnwrap(renderer.renderView(ball(wall: 2, isFront: true), style: style)), "view_turned.png")
    }

    /// Mean brightness change between consecutive frames of a still scene with sensor noise.
    private func flicker(smoothing: Double) throws -> Double {
        let renderer = try XCTUnwrap(PointRenderer())
        var style = PointStyle()
        style.smoothing = smoothing
        var last: [UInt8] = []
        var sum = 0.0, count = 0.0
        for frame in 0..<14 {
            let image = try XCTUnwrap(renderer.renderView(ball(wall: 2, isFront: true, noise: 0.002), style: style))
            CVPixelBufferLockBaseAddress(image, .readOnly)
            let base = CVPixelBufferGetBaseAddress(image)!.assumingMemoryBound(to: UInt8.self)
            let rowBytes = CVPixelBufferGetBytesPerRow(image)
            // The ball only, green channel.
            var now: [UInt8] = []
            for y in stride(from: 200, to: 520, by: 3) {
                for x in stride(from: 560, to: 880, by: 3) { now.append(base[y * rowBytes + x * 4 + 1]) }
            }
            CVPixelBufferUnlockBaseAddress(image, .readOnly)
            if frame > 6 {
                for (a, b) in zip(last, now) { sum += abs(Double(a) - Double(b)) }
                count += Double(now.count)
            }
            last = now
            if frame == 13 { try save(image, "noise_smoothing_\(Int(smoothing * 100)).png") }
        }
        return sum / count
    }

    func testSmoothingStopsFlicker() throws {
        let raw = try flicker(smoothing: 0), smooth = try flicker(smoothing: PointStyle().smoothing)
        print("flicker raw \(raw), smooth \(smooth)")
        XCTAssertLessThan(smooth, raw / 3)
    }

    func testMotionLeavesNoTrail() throws {
        let renderer = try XCTUnwrap(PointRenderer())
        for _ in 0..<10 { _ = try renderer.renderView(ball(wall: 2, isFront: true), style: PointStyle()) }
        // The ball jumps from the right of the portrait frame to the left; its old place is now beyond the range.
        let image = try XCTUnwrap(renderer.renderView(ball(wall: 2, isFront: true, centerY: 420), style: PointStyle()))
        XCTAssertEqual(brightness(image, x: 0.6...0.73, y: 0.2...0.3), 0)
        XCTAssertGreaterThan(brightness(image, x: 0.1...0.2, y: 0.2...0.3), 10)
    }

    func testCameraPreviewIsUpright() throws {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 1920, 1440, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, [
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
        ] as CFDictionary, &buffer)
        let frame = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(frame, [])
        let luma = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(frame, 0))
        let rowBytes = CVPixelBufferGetBytesPerRowOfPlane(frame, 0)
        for y in 0..<1440 {
            memset(luma + y * rowBytes, 0, 1920)
            // Top left of the sensor is the top right of the portrait frame.
            if y < 480 { memset(luma + y * rowBytes, 255, 640) }
        }
        memset(try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(frame, 1)), 128,
               CVPixelBufferGetBytesPerRowOfPlane(frame, 1) * 720)
        CVPixelBufferUnlockBaseAddress(frame, [])
        let picture = try XCTUnwrap(ColorPreview().image(frame))
        XCTAssertEqual(ColorPreview.brightness(frame), 30, accuracy: 6)
        CVPixelBufferCreate(nil, picture.width, picture.height, kCVPixelFormatType_32BGRA, [
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
        ] as CFDictionary, &buffer)
        let image = try XCTUnwrap(buffer)
        CIContext().render(CIImage(cgImage: picture), to: image)
        XCTAssertGreaterThan(brightness(image, x: 0.75...0.95, y: 0.05...0.25), 200)
        XCTAssertLessThan(brightness(image, x: 0.05...0.5, y: 0.05...0.9), 20)
        XCTAssertLessThan(brightness(image, x: 0.5...0.95, y: 0.45...0.9), 20)
    }

    func testSceneShowsBothSides() throws {
        let renderer = try XCTUnwrap(PointRenderer())
        let frames = [try ball(wall: 2, isFront: false), try ball(wall: 1, isFront: true)]
        // The first frame measures the distances, the second one is framed by them.
        _ = renderer.renderScene(frames, style: PointStyle())
        let image = try XCTUnwrap(renderer.renderScene(frames, style: PointStyle()))
        try save(image, "scene.png")
        XCTAssertGreaterThan(brightness(image, x: 0...0.45, y: 0...1), 1)
        XCTAssertGreaterThan(brightness(image, x: 0.55...1, y: 0...1), 1)
    }

    func testRecordingWritesReadableFiles() async throws {
        let renderer = try XCTUnwrap(PointRenderer())
        let frame = try ball(wall: 2, isFront: false)
        let recorder = try ClipRecorder(rotation: [.lidar: 90], audioSettings: nil)
        for i in 0..<30 {
            let points = try XCTUnwrap(renderer.renderView(frame, style: PointStyle()))
            recorder.addDepth(frame, points: points, meta: .init(intrinsics: frame.intrinsics, isAbsolute: true),
                              from: .lidar, at: CMTime(value: CMTimeValue(300 + i), timescale: 30))
            try await Task.sleep(for: .milliseconds(40))
        }
        let error: Error? = await withCheckedContinuation { done in recorder.finish { done.resume(returning: $0) } }
        XCTAssertNil(error)

        let clip = try XCTUnwrap(ClipStore.all().first { $0.folder.lastPathComponent == recorder.folder.lastPathComponent })
        XCTAssertEqual(clip.duration, 29.0 / 30, accuracy: 0.01)
        let movie = try XCTUnwrap(clip.movies.first)
        let track = try await AVURLAsset(url: movie).loadTracks(withMediaType: .video).first
        let size = try await XCTUnwrap(track).load(.naturalSize)
        XCTAssertEqual(size, CGSize(width: 1080, height: 1440))
        for file in clip.files {
            let target = folder.appendingPathComponent(file.lastPathComponent)
            try? FileManager.default.removeItem(at: target)
            try FileManager.default.copyItem(at: file, to: target)
        }
        try ClipStore.delete(clip)
    }

    func testRotationKeepsTheFrameInPlace() {
        let transform = MovieWriter.transform(width: 1920, height: 1080, degrees: 90)
        let box = CGRect(x: 0, y: 0, width: 1920, height: 1080).applying(transform)
        XCTAssertEqual(box.minX, 0, accuracy: 0.001)
        XCTAssertEqual(box.minY, 0, accuracy: 0.001)
        XCTAssertEqual(box.width, 1080, accuracy: 0.001)
        XCTAssertEqual(CGPoint.zero.applying(transform).x, 1080, accuracy: 0.001)
    }
}
