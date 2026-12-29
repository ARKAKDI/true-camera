import CoreImage
import CoreVideo
import Metal

/// Makes small upright pictures of camera frames for the screen.
/// Showing the camera's own buffers holds them back from the camera, which has only a few.
final class ColorPreview {
    static let size = CGSize(width: 540, height: 720)

    private let context = MTLCreateSystemDefaultDevice().map { CIContext(mtlDevice: $0) } ?? CIContext()

    /// `pixels` is landscape, as the camera delivers it. The picture is portrait and fills the frame.
    func image(_ pixels: CVPixelBuffer) -> CGImage? {
        let target = CGRect(origin: .zero, size: Self.size)
        let upright = CIImage(cvPixelBuffer: pixels).oriented(.right)
        let scale = max(target.width / upright.extent.width, target.height / upright.extent.height)
        let scaled = upright.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let centred = scaled.transformed(by: CGAffineTransform(translationX: target.midX - scaled.extent.midX,
                                                               y: target.midY - scaled.extent.midY))
        return context.createCGImage(centred, from: target)
    }

    /// Average brightness of a camera frame, 0...255, from a sparse grid. For the diagnostics screen.
    static func brightness(_ pixels: CVPixelBuffer) -> Int {
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(pixels, 0)?.assumingMemoryBound(to: UInt8.self) else { return -1 }
        let rowBytes = CVPixelBufferGetBytesPerRowOfPlane(pixels, 0)
        let width = CVPixelBufferGetWidth(pixels), height = CVPixelBufferGetHeight(pixels)
        var sum = 0
        for y in 0..<16 {
            for x in 0..<16 { sum += Int(base[y * height / 16 * rowBytes + x * width / 16]) }
        }
        return sum / 256
    }
}
