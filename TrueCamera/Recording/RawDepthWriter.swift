import CoreVideo
import Foundation

/// Stores untouched depth values, in metres, next to the videos.
///
/// Little-endian layout: "TCDEPTH1", UInt32 width, UInt32 height, then for every frame
/// Float64 seconds from the first frame, UInt32 byte count, raw-deflate data of width*height Float16.
/// `tools/read_depth.py` reads it.
final class RawDepthWriter {
    private let handle: FileHandle
    private let queue = DispatchQueue(label: "truecamera.rawdepth", qos: .utility)
    private let slots = DispatchSemaphore(value: 45)
    private let lock = NSLock()
    private var failure: Error?
    private(set) var frames = 0
    private(set) var droppedFrames = 0

    private var error: Error? {
        get { lock.withLock { failure } }
        set { lock.withLock { failure = newValue } }
    }

    init(url: URL, width: Int, height: Int) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = try FileHandle(forWritingTo: url)
        var header = Data("TCDEPTH1".utf8)
        header.appendLittleEndian(UInt32(width))
        header.appendLittleEndian(UInt32(height))
        try handle.write(contentsOf: header)
    }

    /// `depth` must be kCVPixelFormatType_DepthFloat16 and of the size given at creation.
    /// Throws once the file can no longer be written.
    func append(_ depth: CVPixelBuffer, seconds: Double) throws {
        if let error { throw error }
        // Drop frames rather than run out of memory when the disk cannot keep up.
        guard slots.wait(timeout: .now()) == .success else {
            droppedFrames += 1
            return
        }
        frames += 1
        let pixels = Self.packed(depth)
        queue.async { [self] in
            defer { slots.signal() }
            guard error == nil else { return }
            do {
                let body = try (pixels as NSData).compressed(using: .zlib) as Data
                var record = Data(capacity: body.count + 12)
                record.appendLittleEndian(seconds.bitPattern)
                record.appendLittleEndian(UInt32(body.count))
                record.append(body)
                try handle.write(contentsOf: record)
            } catch {
                self.error = error
            }
        }
    }

    func finish(_ completion: @escaping (Error?) -> Void) {
        queue.async { [self] in
            try? handle.close()
            completion(error)
        }
    }

    private static func packed(_ buffer: CVPixelBuffer) -> Data {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let rowBytes = CVPixelBufferGetWidth(buffer) * MemoryLayout<Float16>.size
        let height = CVPixelBufferGetHeight(buffer)
        var data = Data(capacity: rowBytes * height)
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return data }
        for y in 0..<height {
            data.append((base + y * CVPixelBufferGetBytesPerRow(buffer)).assumingMemoryBound(to: UInt8.self),
                        count: rowBytes)
        }
        return data
    }
}

private extension Data {
    mutating func appendLittleEndian<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}
