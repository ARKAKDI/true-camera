import CoreVideo
import Metal
import simd

struct PointStyle: Equatable, Codable {
    var colored = true
    /// Points across the short side of the frame.
    var density: Double = 240
    /// Points farther than this many metres are not drawn.
    var range: Double = 4
    /// The same for the front camera, where the subject is a face at arm's length.
    var frontRange: Double = 1.2

    /// Light and shade on surfaces, 0...1.
    var relief: Double = 1
    /// How strongly the palette is spread over crowded distances, 0...1.
    var contrast: Double = 0.6
    /// Dot size as a share of the gap between dots.
    var pointScale: Double = 0.75
    /// Irregular dots for the front camera, in the manner of the Face ID projector.
    var scattered = true
    /// Steadiness of the picture, 0...1. Files with raw depth are not affected.
    var smoothing: Double = 0.8

    func range(isFront: Bool) -> Double { isFront ? frontRange : range }

    /// Turn of the view, in radians, set by dragging.
    var yaw: Float = 0
    var pitch: Float = 0
    /// Slowly swings the common 3D scene.
    var sway = true
}

/// Pinhole parameters in the pixels of the depth map.
struct DepthIntrinsics: Codable, Equatable {
    var fx: Float
    var fy: Float
    var cx: Float
    var cy: Float

    /// Used when the system delivers no calibration.
    static func fallback(width: Int, height: Int) -> DepthIntrinsics {
        DepthIntrinsics(fx: Float(width) * 0.8, fy: Float(width) * 0.8,
                        cx: Float(width) / 2, cy: Float(height) / 2)
    }
}

/// One depth frame. `depth` must be kCVPixelFormatType_DepthFloat16 and Metal-compatible.
struct DepthFrame {
    var depth: CVPixelBuffer
    var intrinsics: DepthIntrinsics
    var isFront: Bool

    var width: Int { CVPixelBufferGetWidth(depth) }
    var height: Int { CVPixelBufferGetHeight(depth) }
}

/// Draws depth maps as dots on a black background.
/// Not thread-safe: use each instance from one queue.
final class PointRenderer {
    // Layouts must match Points.metal.
    private struct CloudUniforms {
        var transform: simd_float4x4
        var intrinsics: SIMD4<Float>
        var depthSize: SIMD2<Float>
        var grid: SIMD2<UInt32>
        var focalPixels: Float
        var maxZ: Float
        var pointScale: Float
        var relief: Float
        var levels: (SIMD4<Float>, SIMD4<Float>)
        var contrast: Float
        var palette: UInt32
        var scattered: UInt32
        var padding: UInt32 = 0
    }

    private struct LineVertex {
        var position: SIMD4<Float>
        var color: SIMD4<Float>
    }

    /// Filtered depth of one camera. The two textures swap roles every frame.
    private struct History {
        var current: MTLTexture
        var previous: MTLTexture
        var isEmpty = true
    }

    static let sceneSize = (width: 1920, height: 1080)
    private static let near: Float = 0.05
    private static let far: Float = 40

    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pointPipeline: MTLRenderPipelineState
    private let linePipeline: MTLRenderPipelineState
    private let filterPipeline: MTLComputePipelineState
    private let depthState: MTLDepthStencilState
    private let textureCache: CVMetalTextureCache
    private var pool: CVPixelBufferPool?
    private var zBuffer: MTLTexture?
    private var history: [Bool: History] = [:]
    private var pivot: Float = 0
    /// Smoothed distances that split the view into equal shares, by camera, for the palette.
    private var levels: [Bool: SIMD8<Float>] = [:]

    init?() {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let library = device.makeDefaultLibrary() else { return nil }

        func pipeline(_ vertex: String, _ fragment: String) -> MTLRenderPipelineState? {
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: vertex)
            descriptor.fragmentFunction = library.makeFunction(name: fragment)
            descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
            descriptor.depthAttachmentPixelFormat = .depth32Float
            let color = descriptor.colorAttachments[0]!
            color.isBlendingEnabled = true
            color.sourceRGBBlendFactor = .sourceAlpha
            color.destinationRGBBlendFactor = .oneMinusSourceAlpha
            color.sourceAlphaBlendFactor = .one
            color.destinationAlphaBlendFactor = .one
            return try? device.makeRenderPipelineState(descriptor: descriptor)
        }

        let depthDescriptor = MTLDepthStencilDescriptor()
        depthDescriptor.depthCompareFunction = .less
        depthDescriptor.isDepthWriteEnabled = true
        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
        guard let points = pipeline("pointVertex", "pointFragment"),
              let lines = pipeline("lineVertex", "lineFragment"),
              let filterFunction = library.makeFunction(name: "filterDepth"),
              let filter = try? device.makeComputePipelineState(function: filterFunction),
              let depthState = device.makeDepthStencilState(descriptor: depthDescriptor),
              let cache else { return nil }
        self.device = device
        self.queue = queue
        self.pointPipeline = points
        self.linePipeline = lines
        self.filterPipeline = filter
        self.depthState = depthState
        self.textureCache = cache
    }

    /// Portrait output size for a landscape depth map.
    static func outputSize(depthWidth: Int, depthHeight: Int) -> (width: Int, height: Int) {
        (1080, 1080 * depthWidth / depthHeight / 2 * 2)
    }

    /// The cloud as its own camera sees it, turned by the style's yaw and pitch around the subject.
    func renderView(_ frame: DepthFrame, style: PointStyle) -> CVPixelBuffer? {
        let size = Self.outputSize(depthWidth: frame.width, depthHeight: frame.height)
        updatePivot(frame.depth, range: Float(style.range(isFront: frame.isFront)))
        let long = Float(frame.width), short = Float(frame.height)
        let i = frame.intrinsics
        // After the turn to portrait the sensor's rows run right to left and its columns top to bottom.
        let projection = Self.projection(focalX: 2 * i.fy / short, focalY: 2 * i.fx / long,
                                         centerX: 2 * (short - i.cy) / short - 1, centerY: 2 * i.cx / long - 1)
        let turn = Self.translation(0, 0, pivot)
            * Self.rotationX(style.pitch) * Self.rotationY(style.yaw)
            * Self.translation(0, 0, -pivot)
        return draw([(frame, projection * turn)], lines: [], linesTransform: projection,
                    focalPixels: i.fy / short * Float(size.width), size: size, style: style)
    }

    /// Both clouds around the phone, seen from the side, with the outlines of the two cameras.
    func renderScene(_ frames: [DepthFrame], style: PointStyle) -> CVPixelBuffer? {
        let size = Self.sceneSize
        let focal: Float = 1.6  // in half-heights
        let projection = Self.projection(focalX: focal * Float(size.height) / Float(size.width), focalY: focal,
                                         centerX: 0, centerY: 0)
        // Frame what is really there: a face at arm's length would be a speck at the full LiDAR range.
        let rearDepth = levels[false]?[7] ?? Float(style.range)
        let frontDepth = levels[true]?[7] ?? Float(style.frontRange)
        let length = rearDepth + frontDepth
        let view = projection
            * Self.translation(0, 0, max(length * 0.55, 0.6))
            * Self.rotationX(style.pitch - 0.35) * Self.rotationY(style.yaw + .pi / 2)
            * Self.translation(0, 0, (frontDepth - rearDepth) / 2)
        let front = Self.rotationY(.pi)  // the front camera looks the opposite way
        var lines: [LineVertex] = []
        for frame in frames {
            lines += Self.outline(of: frame, model: frame.isFront ? front : matrix_identity_float4x4,
                                  length: length * 0.1)
        }
        return draw(frames.map { ($0, $0.isFront ? view * front : view) }, lines: lines, linesTransform: view,
                    focalPixels: focal * Float(size.height) / 2, size: size, style: style)
    }

    private func draw(_ clouds: [(frame: DepthFrame, transform: simd_float4x4)],
                      lines: [LineVertex], linesTransform: simd_float4x4,
                      focalPixels: Float, size: (width: Int, height: Int), style: PointStyle) -> CVPixelBuffer? {
        guard let output = makeOutput(width: size.width, height: size.height),
              let target = texture(output, format: .bgra8Unorm),
              let targetTexture = CVMetalTextureGetTexture(target),
              let zBuffer = makeZBuffer(width: size.width, height: size.height),
              let commands = queue.makeCommandBuffer() else { return nil }

        var sources: [CVMetalTexture] = []
        var filtered: [MTLTexture?] = []
        for (frame, _) in clouds {
            guard let source = texture(frame.depth, format: .r16Float) else {
                filtered.append(nil)
                continue
            }
            sources.append(source)
            filtered.append(filter(source, isFront: frame.isFront, strength: Float(style.smoothing), commands: commands))
        }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = targetTexture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        pass.depthAttachment.texture = zBuffer
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .dontCare
        pass.depthAttachment.clearDepth = 1
        guard let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return nil }
        encoder.setDepthStencilState(depthState)

        encoder.setRenderPipelineState(pointPipeline)
        for ((frame, transform), depth) in zip(clouds, filtered) {
            guard let depth else { continue }
            let short = min(max(Int(style.density), 20), frame.height)
            let long = short * frame.width / frame.height
            let maxZ = Float(style.range(isFront: frame.isFront))
            let levels = updateLevels(frame, range: maxZ)
            var uniforms = CloudUniforms(
                transform: transform,
                intrinsics: SIMD4(frame.intrinsics.fx, frame.intrinsics.fy, frame.intrinsics.cx, frame.intrinsics.cy),
                depthSize: SIMD2(Float(frame.width), Float(frame.height)),
                grid: SIMD2(UInt32(long), UInt32(short)),
                focalPixels: focalPixels, maxZ: maxZ,
                pointScale: Float(style.pointScale), relief: Float(style.relief),
                levels: (levels.lowHalf, levels.highHalf), contrast: Float(style.contrast),
                palette: style.colored ? (frame.isFront ? 2 : 1) : 0,
                scattered: style.scattered && frame.isFront ? 1 : 0)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<CloudUniforms>.stride, index: 0)
            encoder.setVertexTexture(depth, index: 0)
            encoder.drawPrimitives(type: .point, vertexStart: 0, vertexCount: long * short)
        }
        if !lines.isEmpty {
            var transform = linesTransform
            encoder.setRenderPipelineState(linePipeline)
            encoder.setVertexBytes(lines, length: MemoryLayout<LineVertex>.stride * lines.count, index: 0)
            encoder.setVertexBytes(&transform, length: MemoryLayout<simd_float4x4>.stride, index: 1)
            encoder.drawPrimitives(type: .line, vertexStart: 0, vertexCount: lines.count)
        }
        encoder.endEncoding()
        commands.commit()
        // The textures must outlive the GPU work, and the frame is needed right away.
        withExtendedLifetime(sources) { commands.waitUntilCompleted() }
        return commands.status == .completed ? output : nil
    }

    // MARK: Geometry. Camera space is x right, y down, z forward.

    private static func projection(focalX: Float, focalY: Float, centerX: Float, centerY: Float) -> simd_float4x4 {
        let a = far / (far - near)
        return simd_float4x4(columns: (
            SIMD4(focalX, 0, 0, 0),
            SIMD4(0, -focalY, 0, 0),
            SIMD4(centerX, -centerY, a, 1),
            SIMD4(0, 0, -near * a, 0)))
    }

    private static func translation(_ x: Float, _ y: Float, _ z: Float) -> simd_float4x4 {
        var m = matrix_identity_float4x4
        m.columns.3 = SIMD4(x, y, z, 1)
        return m
    }

    private static func rotationX(_ angle: Float) -> simd_float4x4 {
        simd_float4x4(simd_quatf(angle: angle, axis: SIMD3(1, 0, 0)))
    }

    private static func rotationY(_ angle: Float) -> simd_float4x4 {
        simd_float4x4(simd_quatf(angle: angle, axis: SIMD3(0, 1, 0)))
    }

    private static func outline(of frame: DepthFrame, model: simd_float4x4, length: Float) -> [LineVertex] {
        let x = Float(frame.height) / 2 / frame.intrinsics.fy * length
        let y = Float(frame.width) / 2 / frame.intrinsics.fx * length
        let color: SIMD4<Float> = frame.isFront ? SIMD4(1, 0.55, 0.5, 1) : SIMD4(0.35, 0.9, 0.6, 1)
        let apex = model * SIMD4<Float>(0, 0, 0, 1)
        let corners = [(-x, -y), (x, -y), (x, y), (-x, y)].map { model * SIMD4<Float>($0.0, $0.1, length, 1) }
        var lines: [LineVertex] = []
        for i in 0..<4 {
            for point in [apex, corners[i], corners[i], corners[(i + 1) % 4]] {
                lines.append(LineVertex(position: point, color: color))
            }
        }
        return lines
    }

    /// Follows the median distance in the middle of the frame, so that the view turns around the subject.
    private func updatePivot(_ depth: CVPixelBuffer, range: Float) {
        let samples = Self.samples(depth, inset: 0.25, range: range)
        guard !samples.isEmpty else {
            if pivot == 0 { pivot = range / 2 }
            return
        }
        let median = samples[samples.count / 2]
        pivot = pivot == 0 ? median : pivot + (median - pivot) * 0.1
    }

    /// Fits the palette to what is in view. A face gets the whole palette within a narrow depth.
    private func updateLevels(_ frame: DepthFrame, range: Float) -> SIMD8<Float> {
        var samples = Self.samples(frame.depth, inset: 0.05, range: range)
        if frame.isFront, samples.count > 20 {
            let limit = samples[samples.count / 20] + 0.35
            samples.removeAll { $0 > limit }
        }
        guard samples.count > 20 else {
            return levels[frame.isFront] ?? SIMD8((0..<8).map { 0.2 + (range - 0.2) * Float($0) / 7 })
        }
        var target = SIMD8<Float>()
        for i in 0..<8 {
            let share = 0.04 + 0.92 * Double(i) / 7
            // Rising by at least 2 cm a step keeps a bare wall from flickering through the palette.
            let level = samples[Int(Double(samples.count - 1) * share)]
            target[i] = i == 0 ? level : max(level, target[i - 1] + 0.02)
        }
        let result = levels[frame.isFront].map { $0 + (target - $0) * 0.05 } ?? target
        levels[frame.isFront] = result
        return result
    }

    /// Valid distances on a sparse grid, sorted. `inset` is the share of each edge to skip.
    private static func samples(_ depth: CVPixelBuffer, inset: Double, range: Float) -> [Float] {
        CVPixelBufferLockBaseAddress(depth, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(depth, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(depth) else { return [] }
        let width = CVPixelBufferGetWidth(depth), height = CVPixelBufferGetHeight(depth)
        let rowBytes = CVPixelBufferGetBytesPerRow(depth)
        let steps = 16
        func position(_ i: Int, _ size: Int) -> Int {
            Int(Double(size - 1) * (inset + (1 - 2 * inset) * Double(i) / Double(steps - 1)))
        }
        var samples: [Float] = []
        for i in 0..<steps {
            let row = (base + position(i, height) * rowBytes).assumingMemoryBound(to: Float16.self)
            for j in 0..<steps {
                let z = Float(row[position(j, width)])
                if z.isFinite, z > 0.05, z < range { samples.append(z) }
            }
        }
        return samples.sorted()
    }

    // MARK: Buffers

    private func filter(_ source: CVMetalTexture, isFront: Bool, strength: Float, commands: MTLCommandBuffer) -> MTLTexture? {
        guard let input = CVMetalTextureGetTexture(source) else { return nil }
        var pair: History
        if let known = history[isFront], known.current.width == input.width, known.current.height == input.height {
            pair = known
        } else {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rg16Float, width: input.width, height: input.height, mipmapped: false)
            descriptor.usage = [.shaderRead, .shaderWrite]
            descriptor.storageMode = .private
            guard let first = device.makeTexture(descriptor: descriptor),
                  let second = device.makeTexture(descriptor: descriptor) else { return nil }
            pair = History(current: first, previous: second)
        }
        swap(&pair.current, &pair.previous)
        guard let encoder = commands.makeComputeCommandEncoder() else { return nil }
        var uniforms = SIMD2<Float>(strength, pair.isEmpty ? 0 : 1)
        encoder.setComputePipelineState(filterPipeline)
        encoder.setTexture(input, index: 0)
        encoder.setTexture(pair.previous, index: 1)
        encoder.setTexture(pair.current, index: 2)
        encoder.setBytes(&uniforms, length: MemoryLayout<SIMD2<Float>>.stride, index: 0)
        let side = filterPipeline.threadExecutionWidth
        encoder.dispatchThreads(MTLSize(width: input.width, height: input.height, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: side, height: 8, depth: 1))
        encoder.endEncoding()
        pair.isEmpty = false
        history[isFront] = pair
        return pair.current
    }

    private func texture(_ buffer: CVPixelBuffer, format: MTLPixelFormat) -> CVMetalTexture? {
        var texture: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(nil, textureCache, buffer, nil, format,
                                                  CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer),
                                                  0, &texture)
        return texture
    }

    private func makeZBuffer(width: Int, height: Int) -> MTLTexture? {
        if let zBuffer, zBuffer.width == width, zBuffer.height == height { return zBuffer }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .depth32Float, width: width, height: height, mipmapped: false)
        descriptor.usage = .renderTarget
        descriptor.storageMode = .private
        zBuffer = device.makeTexture(descriptor: descriptor)
        return zBuffer
    }

    /// Every renderer instance produces frames of one size, so one pool is enough.
    private func makeOutput(width: Int, height: Int) -> CVPixelBuffer? {
        if pool == nil {
            let attributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
            ]
            CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
        }
        guard let pool else { return nil }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        return buffer
    }
}
