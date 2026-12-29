import CoreImage
import CoreVideo
import Metal

/// Makes small upright copies of camera frames for the screen.
/// Showing the camera's own buffers holds them back from the camera, which has only a few.
final class ColorPreview {
    static let size = (width: 540, height: 720)

    private let context = MTLCreateSystemDefaultDevice().map { CIContext(mtlDevice: $0) } ?? CIContext()
    private var pool: CVPixelBufferPool?

    /// `pixels` is landscape, as the camera delivers it. The copy is portrait and fills the frame.
    func render(_ pixels: CVPixelBuffer) -> CVPixelBuffer? {
        if pool == nil {
            CVPixelBufferPoolCreate(nil, nil, [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: Self.size.width,
                kCVPixelBufferHeightKey as String: Self.size.height,
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
            ] as CFDictionary, &pool)
        }
        guard let pool else { return nil }
        var output: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &output)
        guard let output else { return nil }
        let target = CGRect(x: 0, y: 0, width: Self.size.width, height: Self.size.height)
        let upright = CIImage(cvPixelBuffer: pixels).oriented(.right)
        let scale = max(target.width / upright.extent.width, target.height / upright.extent.height)
        let scaled = upright.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let centred = scaled.transformed(by: CGAffineTransform(translationX: target.midX - scaled.extent.midX,
                                                               y: target.midY - scaled.extent.midY))
        context.render(centred, to: output, bounds: target, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        return output
    }
}
