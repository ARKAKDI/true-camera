import AVFoundation

/// Writes one .mov file. Call every method on the same queue.
final class MovieWriter {
    private let writer: AVAssetWriter
    private let video: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let audio: AVAssetWriterInput?
    private let startTime: CMTime
    private(set) var frames = 0
    private(set) var droppedFrames = 0

    init(url: URL, width: Int, height: Int, rotationDegrees: CGFloat, bitRate: Int,
         startTime: CMTime, audioSettings: [String: Any]? = nil) throws {
        self.startTime = startTime
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        // Keeps the file readable if the app is killed while recording.
        writer.initialMovieFragmentInterval = CMTime(value: 1, timescale: 1)
        writer.movieFragmentInterval = CMTime(value: 2, timescale: 1)
        video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: bitRate]
        ])
        video.expectsMediaDataInRealTime = true
        video.transform = Self.transform(width: width, height: height, degrees: rotationDegrees)
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: nil)
        writer.add(video)
        if let audioSettings {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            input.expectsMediaDataInRealTime = true
            if writer.canAdd(input) {
                writer.add(input)
                audio = input
            } else {
                audio = nil
            }
        } else {
            audio = nil
        }
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        // One start time for all files of a clip keeps them in sync on an editing timeline.
        writer.startSession(atSourceTime: startTime)
    }

    /// Rotates clockwise and moves the result back to the origin.
    static func transform(width: Int, height: Int, degrees: CGFloat) -> CGAffineTransform {
        let rotation = CGAffineTransform(rotationAngle: degrees * .pi / 180)
        let box = CGRect(x: 0, y: 0, width: width, height: height).applying(rotation)
        return rotation.concatenating(CGAffineTransform(translationX: -box.minX, y: -box.minY))
    }

    /// Throws once the file can no longer be written.
    func append(_ pixels: CVPixelBuffer, at time: CMTime) throws {
        if writer.status == .failed { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        guard writer.status == .writing, time >= startTime else { return }
        if video.isReadyForMoreMediaData, adaptor.append(pixels, withPresentationTime: time) {
            frames += 1
        } else {
            droppedFrames += 1
        }
    }

    func appendAudio(_ sample: CMSampleBuffer) {
        guard let audio, writer.status == .writing, audio.isReadyForMoreMediaData,
              CMSampleBufferGetPresentationTimeStamp(sample) >= startTime else { return }
        audio.append(sample)
    }

    /// Calls back with an error if the file could not be completed.
    func finish(_ completion: @escaping (Error?) -> Void) {
        guard writer.status == .writing else {
            completion(writer.error)
            return
        }
        video.markAsFinished()
        audio?.markAsFinished()
        writer.finishWriting { [writer] in
            completion(writer.status == .completed ? nil : writer.error)
        }
    }
}
