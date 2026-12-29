import AVFoundation
import SwiftUI

/// Shows pixel buffers on screen as soon as they arrive.
final class PreviewSink {
    let layer = AVSampleBufferDisplayLayer()

    init() {
        layer.videoGravity = .resizeAspectFill
    }

    func show(_ pixels: CVPixelBuffer) {
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixels, formatDescriptionOut: &format)
        guard let format else { return }
        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pixels, formatDescription: format,
                                                 sampleTiming: &timing, sampleBufferOut: &sample)
        guard let sample else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary] {
            attachments.first?[kCMSampleAttachmentKey_DisplayImmediately] = true
        }
        if layer.status == .failed { layer.flush() }
        layer.enqueue(sample)
    }

    func clear() { layer.flushAndRemoveImage() }
}

struct PreviewTile: UIViewRepresentable {
    let sink: PreviewSink
    /// True for frames in the camera's native landscape orientation.
    var isSideways = false
    var isMirrored = false

    func makeUIView(context: Context) -> Host { Host(sink: sink) }

    func updateUIView(_ view: Host, context: Context) {
        view.isSideways = isSideways
        view.isMirrored = isMirrored
        view.setNeedsLayout()
    }

    final class Host: UIView {
        private let display: AVSampleBufferDisplayLayer
        var isSideways = false
        var isMirrored = false

        init(sink: PreviewSink) {
            display = sink.layer
            super.init(frame: .zero)
            backgroundColor = .black
            clipsToBounds = true
            layer.addSublayer(display)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            display.setAffineTransform(.identity)
            display.bounds = CGRect(origin: .zero, size: isSideways
                                    ? CGSize(width: bounds.height, height: bounds.width) : bounds.size)
            display.position = CGPoint(x: bounds.midX, y: bounds.midY)
            var transform = CGAffineTransform(rotationAngle: isSideways ? .pi / 2 : 0)
            if isMirrored { transform = transform.concatenating(CGAffineTransform(scaleX: -1, y: 1)) }
            display.setAffineTransform(transform)
            CATransaction.commit()
        }
    }
}
