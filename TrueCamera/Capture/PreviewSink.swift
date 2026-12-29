import AVFoundation
import SwiftUI

/// What a preview tile puts on screen.
protocol PreviewSource: AnyObject {
    var layer: CALayer { get }
    func clear()
}

/// Shows small still pictures one after another.
final class ImageSink: PreviewSource {
    let layer = CALayer()

    init() {
        layer.contentsGravity = .resizeAspectFill
        layer.masksToBounds = true
    }

    func show(_ image: CGImage) { set(image) }
    func clear() { set(nil) }

    private func set(_ image: CGImage?) {
        DispatchQueue.main.async { [layer] in
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.contents = image
            CATransaction.commit()
        }
    }
}

/// Shows pixel buffers on screen as soon as they arrive.
final class PreviewSink: PreviewSource {
    private let display = AVSampleBufferDisplayLayer()
    var layer: CALayer { display }

    init() {
        display.videoGravity = .resizeAspectFill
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
        if display.status == .failed { display.flush() }
        display.enqueue(sample)
    }

    func clear() { display.flushAndRemoveImage() }
}

struct PreviewTile: UIViewRepresentable {
    let sink: any PreviewSource
    var isMirrored = false

    func makeUIView(context: Context) -> Host { Host(sink: sink) }

    func updateUIView(_ view: Host, context: Context) {
        view.isMirrored = isMirrored
        view.setNeedsLayout()
    }

    final class Host: UIView {
        private let display: CALayer
        var isMirrored = false

        init(sink: any PreviewSource) {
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
            display.bounds = CGRect(origin: .zero, size: bounds.size)
            display.position = CGPoint(x: bounds.midX, y: bounds.midY)
            if isMirrored { display.setAffineTransform(CGAffineTransform(scaleX: -1, y: 1)) }
            CATransaction.commit()
        }
    }
}
