import SliceEngine
import Metal
import MetalKit
import UIKit
import simd

/// One thing to draw: a mesh with its place and look.
struct SceneItem {
    var mesh: MTLMesh
    var model: simd_float4x4
    var color: SIMD4<Float>
    var outside = false
    var lift: Float = 0
    var flat = false
    /// 1 selected, 2 hovered, 0 neither.
    var emphasis = 0
    var castsShadow = true
}

struct MTLMesh {
    var vertices: MTLBuffer
    var indices: MTLBuffer
    var count: Int
}

/// Everything visible in one frame.
struct SceneContent {
    var bed = SIMD2<Float>(256, 256)
    var excluded: [SIMD4<Float>] = []
    var models: [SceneItem] = []
    /// See-through volumes (modifiers, support blockers, ...).
    var ghosts: [SceneItem] = []
    /// Handles; always on top.
    var handles: [SceneItem] = []
    var path: PathContent?
}

struct PathContent {
    var buffer: PathBuffer
    var layer: Int
    var order: UInt32
    var hiddenRoles: UInt32
    var colors: [SIMD4<Float>]
    var mode: UInt32
    var values: MTLBuffer?
    var range: SIMD2<Float>
    var showsTravel: Bool
}

/// GPU copy of a toolpath.
final class PathBuffer {
    struct Layer { var first: Int, outer: Int, extrusions: Int, count: Int, z: Float, seconds: Float }
    let segments: MTLBuffer
    let layers: [Layer]
    private let source: Toolpath
    private let device: MTLDevice
    private var valueCache: (PathColour, MTLBuffer, SIMD2<Float>)?

    /// Matches `Segment` in the shader.
    private struct Packed { var a: (Float, Float, Float), b: (Float, Float, Float), width: Float, height: Float, order: UInt32, bits: UInt32 }

    init?(_ path: Toolpath, device: MTLDevice) {
        let input = path.segments
        guard input.count > 0, let buffer = device.makeBuffer(length: input.count * MemoryLayout<Packed>.stride, options: .storageModeShared) else { return nil }
        let output = buffer.contents().bindMemory(to: Packed.self, capacity: input.count)
        for i in 0..<input.count {
            let s = input[i]
            output[i] = Packed(a: (s.ax, s.ay, s.az), b: (s.bx, s.by, s.bz), width: s.width, height: s.height, order: s.order,
                               bits: UInt32(s.role) | UInt32(s.kind) << 5 | UInt32(s.filament & 31) << 7)
        }
        segments = buffer
        layers = path.layers.map { Layer(first: Int($0.first), outer: Int($0.outer), extrusions: Int($0.extrusions), count: Int($0.count), z: $0.z, seconds: $0.seconds) }
        source = path
        self.device = device
    }

    /// Per-segment numbers for the scalar colour schemes, with their range.
    func values(for scheme: PathColour) -> (MTLBuffer, SIMD2<Float>)? {
        if let cached = valueCache, cached.0 == scheme { return (cached.1, cached.2) }
        let input = source.segments
        guard let buffer = device.makeBuffer(length: max(4, input.count * 4), options: .storageModeShared) else { return nil }
        let output = buffer.contents().bindMemory(to: Float.self, capacity: input.count)
        var low = Float.greatestFiniteMagnitude, high = -Float.greatestFiniteMagnitude
        for i in 0..<input.count {
            let s = input[i]
            let value: Float = switch scheme {
            case .speed: s.feedrate
            case .height: s.height
            case .width: s.width
            case .flow: s.flow
            case .fan: s.fan
            case .temperature: s.temperature
            case .layerTime: layers[Int(s.layer)].seconds
            case .role, .filament: 0
            }
            output[i] = value
            if s.kind == 0, s.role != 19 { low = min(low, value); high = max(high, value) } // 19: start and end G-code
        }
        if low > high { low = 0; high = 1 }
        valueCache = (scheme, buffer, SIMD2(low, high))
        return (buffer, SIMD2(low, high))
    }
}

/// Draws a `SceneContent`. Knows nothing about documents or gestures.
final class SceneRenderer {
    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let modelPipeline, ghostPipeline, shadowPipeline, platePipeline, pathPipeline, handlePipeline, outlinePipeline, maskPipeline: MTLRenderPipelineState
    private let depthWrite, depthRead, depthNone, shadowStencil: MTLDepthStencilState
    private var mask: MTLTexture?

    static let colorFormat = MTLPixelFormat.bgra8Unorm
    static let depthFormat = MTLPixelFormat.depth32Float_stencil8
    static let samples = 4

    private struct Frame {
        var viewProjection: simd_float4x4
        var eye, keyLight, background, accent: SIMD4<Float>
        var viewport: SIMD2<Float>
        var dark, pixelScale: Float
    }
    private struct Draw { var model: simd_float4x4; var color: SIMD4<Float>; var outside, lift, flat, pad: Float }
    private struct Plate { var size: SIMD2<Float>; var radius, below: Float }

    init?() {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { return nil }
        self.device = device
        self.queue = queue
        do {
            let library = try device.makeLibrary(source: Shaders.source, options: nil)
            func pipeline(_ vertex: String, _ fragment: String, blend: Bool = false, samples: Int = SceneRenderer.samples,
                          color: MTLPixelFormat = SceneRenderer.colorFormat, depth: Bool = true) throws -> MTLRenderPipelineState {
                let d = MTLRenderPipelineDescriptor()
                d.vertexFunction = library.makeFunction(name: vertex)
                d.fragmentFunction = library.makeFunction(name: fragment)
                d.rasterSampleCount = samples
                d.colorAttachments[0].pixelFormat = color
                if blend { // premultiplied
                    d.colorAttachments[0].isBlendingEnabled = true
                    d.colorAttachments[0].sourceRGBBlendFactor = .one
                    d.colorAttachments[0].sourceAlphaBlendFactor = .one
                    d.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
                    d.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
                }
                if depth { d.depthAttachmentPixelFormat = SceneRenderer.depthFormat; d.stencilAttachmentPixelFormat = SceneRenderer.depthFormat }
                return try device.makeRenderPipelineState(descriptor: d)
            }
            modelPipeline = try pipeline("model_vertex", "model_fragment")
            ghostPipeline = try pipeline("model_vertex", "model_fragment", blend: true)
            shadowPipeline = try pipeline("shadow_vertex", "shadow_fragment", blend: true)
            platePipeline = try pipeline("plate_vertex", "plate_fragment", blend: true)
            pathPipeline = try pipeline("path_vertex", "path_fragment")
            handlePipeline = try pipeline("model_vertex", "model_fragment", blend: true)
            outlinePipeline = try pipeline("screen_vertex", "outline_fragment", blend: true)
            maskPipeline = try pipeline("model_vertex", "mask_fragment", samples: 1, color: .rg8Unorm, depth: false)
        } catch {
            NSLog("%@", "Metal pipeline failed: \(error)")
            return nil
        }
        func depth(_ compare: MTLCompareFunction, write: Bool, stencil: MTLStencilDescriptor? = nil) -> MTLDepthStencilState? {
            let d = MTLDepthStencilDescriptor()
            d.depthCompareFunction = compare
            d.isDepthWriteEnabled = write
            d.frontFaceStencil = stencil
            d.backFaceStencil = stencil
            return device.makeDepthStencilState(descriptor: d)
        }
        let once = MTLStencilDescriptor() // darken every pixel at most once
        once.stencilCompareFunction = .equal
        once.depthStencilPassOperation = .incrementClamp
        guard let a = depth(.lessEqual, write: true), let b = depth(.lessEqual, write: false), let c = depth(.always, write: false),
              let d = depth(.lessEqual, write: false, stencil: once) else { return nil }
        depthWrite = a; depthRead = b; depthNone = c; shadowStencil = d
    }

    func makeMesh(vertices: UnsafeRawBufferPointer, indices: UnsafeRawBufferPointer) -> MTLMesh? {
        guard let v = vertices.baseAddress, let i = indices.baseAddress, vertices.count > 0, indices.count > 0,
              let vertexBuffer = device.makeBuffer(bytes: v, length: vertices.count, options: .storageModeShared),
              let indexBuffer = device.makeBuffer(bytes: i, length: indices.count, options: .storageModeShared) else { return nil }
        return MTLMesh(vertices: vertexBuffer, indices: indexBuffer, count: indices.count / 4)
    }

    // MARK: - Drawing

    struct Appearance { var dark: Bool; var background: SIMD4<Float>; var accent: SIMD4<Float>; var scale: Float }

    func draw(_ scene: SceneContent, projection: Projection, appearance: Appearance, in view: MTKView) {
        guard let pass = view.currentRenderPassDescriptor, let drawable = view.currentDrawable, let commands = queue.makeCommandBuffer() else { return }
        let size = view.drawableSize
        let hasOutline = scene.models.contains { $0.emphasis > 0 }
        if hasOutline { drawMask(scene, projection: projection, size: size, commands: commands) }
        let c = appearance.background
        pass.colorAttachments[0].clearColor = MTLClearColor(red: Double(c.x), green: Double(c.y), blue: Double(c.z), alpha: 1)
        pass.depthAttachment.clearDepth = 1
        pass.stencilAttachment.clearStencil = 0
        guard let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return }
        encode(scene, projection: projection, appearance: appearance, size: size, showsPlate: true, outline: hasOutline ? mask : nil, encoder: encoder)
        encoder.endEncoding()
        commands.present(drawable)
        commands.commit()
    }

    private func frame(_ projection: Projection, _ appearance: Appearance, _ size: CGSize) -> Frame {
        let camera = projection.camera
        // The key light comes from over the viewer's left shoulder, so visible sides are never black.
        let light = simd_normalize(camera.toEye * 0.55 - camera.right * 0.45 + SIMD3(0, 0, 0.85))
        return Frame(viewProjection: simd_float4x4(projection.matrix), eye: SIMD4(SIMD3<Float>(camera.eye), 1), keyLight: SIMD4(SIMD3<Float>(light), 0),
                     background: appearance.background, accent: appearance.accent, viewport: SIMD2(Float(size.width), Float(size.height)),
                     dark: appearance.dark ? 1 : 0, pixelScale: appearance.scale)
    }

    private func encode(_ scene: SceneContent, projection: Projection, appearance: Appearance, size: CGSize, showsPlate: Bool,
                        outline: MTLTexture?, encoder: MTLRenderCommandEncoder) {
        var frame = frame(projection, appearance, size)
        encoder.setVertexBytes(&frame, length: MemoryLayout<Frame>.stride, index: 1)
        encoder.setFragmentBytes(&frame, length: MemoryLayout<Frame>.stride, index: 1)
        encoder.setCullMode(.none)

        let fromBelow = projection.camera.elevation < 0
        if showsPlate, !fromBelow { drawPlate(scene, below: false, encoder) }

        if let path = scene.path { drawPath(path, encoder) }

        encoder.setRenderPipelineState(modelPipeline)
        encoder.setDepthStencilState(depthWrite)
        for item in scene.models { draw(item, encoder) }

        if showsPlate, !fromBelow {
            encoder.setRenderPipelineState(shadowPipeline)
            encoder.setDepthStencilState(shadowStencil)
            encoder.setStencilReferenceValue(0)
            for item in scene.models where item.castsShadow { draw(item, encoder) }
        }
        if showsPlate, fromBelow { drawPlate(scene, below: true, encoder) }

        if !scene.ghosts.isEmpty {
            encoder.setRenderPipelineState(ghostPipeline)
            encoder.setDepthStencilState(depthRead)
            for item in scene.ghosts { draw(item, encoder) }
        }
        if let outline {
            encoder.setRenderPipelineState(outlinePipeline)
            encoder.setDepthStencilState(depthNone)
            encoder.setFragmentTexture(outline, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }
        if !scene.handles.isEmpty {
            encoder.setRenderPipelineState(handlePipeline)
            encoder.setDepthStencilState(depthNone)
            for item in scene.handles { draw(item, encoder) }
        }
    }

    private func drawPlate(_ scene: SceneContent, below: Bool, _ encoder: MTLRenderCommandEncoder) {
        var plate = Plate(size: scene.bed, radius: 6, below: below ? 1 : 0)
        var excluded = scene.excluded.isEmpty ? [SIMD4<Float>(repeating: -1)] : scene.excluded
        var count = UInt32(scene.excluded.count)
        encoder.setRenderPipelineState(platePipeline)
        encoder.setDepthStencilState(below ? depthRead : depthWrite)
        encoder.setDepthBias(4, slopeScale: 2, clamp: 0.01) // the first layer sits exactly on the plate
        encoder.setVertexBytes(&plate, length: MemoryLayout<Plate>.stride, index: 2)
        encoder.setFragmentBytes(&plate, length: MemoryLayout<Plate>.stride, index: 2)
        encoder.setFragmentBytes(&excluded, length: excluded.count * MemoryLayout<SIMD4<Float>>.stride, index: 3)
        encoder.setFragmentBytes(&count, length: 4, index: 4)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.setDepthBias(0, slopeScale: 0, clamp: 0)
    }

    private func draw(_ item: SceneItem, _ encoder: MTLRenderCommandEncoder) {
        var draw = Draw(model: item.model, color: item.color, outside: item.outside ? 1 : 0, lift: item.lift, flat: item.flat ? 1 : 0, pad: 0)
        encoder.setVertexBuffer(item.mesh.vertices, offset: 0, index: 0)
        encoder.setVertexBytes(&draw, length: MemoryLayout<Draw>.stride, index: 2)
        encoder.setFragmentBytes(&draw, length: MemoryLayout<Draw>.stride, index: 2)
        encoder.drawIndexedPrimitives(type: .triangle, indexCount: item.mesh.count, indexType: .uint32, indexBuffer: item.mesh.indices, indexBufferOffset: 0)
    }

    private struct PathInfo {
        var colors: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>,
                     SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>,
                     SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>,
                     SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>)
        var hidden, order, topLayer, mode: UInt32
        var range, pad: SIMD2<Float>
    }

    private func drawPath(_ path: PathContent, _ encoder: MTLRenderCommandEncoder) {
        let layers = path.buffer.layers
        guard !layers.isEmpty else { return }
        let top = min(max(0, path.layer), layers.count - 1)
        let zero = SIMD4<Float>(0.6, 0.6, 0.6, 1)
        var info = PathInfo(colors: (zero, zero, zero, zero, zero, zero, zero, zero, zero, zero, zero, zero, zero, zero, zero, zero,
                                     zero, zero, zero, zero, zero, zero, zero, zero, zero, zero, zero, zero, zero, zero, zero, zero),
                            hidden: path.hiddenRoles, order: path.order, topLayer: 0, mode: path.mode, range: path.range, pad: .zero)
        withUnsafeMutableBytes(of: &info.colors) { raw in
            let colors = raw.bindMemory(to: SIMD4<Float>.self)
            for (i, color) in path.colors.prefix(32).enumerated() { colors[i] = color }
        }
        encoder.setRenderPipelineState(pathPipeline)
        encoder.setDepthStencilState(depthWrite)
        encoder.setVertexBuffer(path.buffer.segments, offset: 0, index: 0)
        encoder.setVertexBuffer(path.values ?? path.buffer.segments, offset: 0, index: 3)
        func draw(_ first: Int, _ count: Int) {
            guard count > 0 else { return }
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 24, instanceCount: count, baseInstance: first)
        }
        // Inside lines of finished layers cannot be seen unless an outer kind is hidden.
        let showsInside = path.hiddenRoles != 0
        encoder.setVertexBytes(&info, length: MemoryLayout<PathInfo>.stride, index: 2)
        for index in 0..<top {
            let layer = layers[index]
            draw(layer.first, showsInside || index >= top - 3 ? layer.extrusions : layer.outer)
        }
        info.topLayer = 1
        encoder.setVertexBytes(&info, length: MemoryLayout<PathInfo>.stride, index: 2)
        draw(layers[top].first, path.showsTravel ? layers[top].count : layers[top].extrusions)
    }

    private func drawMask(_ scene: SceneContent, projection: Projection, size: CGSize, commands: MTLCommandBuffer) {
        let width = max(1, Int(size.width) / 2), height = max(1, Int(size.height) / 2)
        if mask?.width != width || mask?.height != height {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rg8Unorm, width: width, height: height, mipmapped: false)
            d.usage = [.renderTarget, .shaderRead]
            d.storageMode = .private
            mask = device.makeTexture(descriptor: d)
        }
        guard let mask else { return }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = mask
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        guard let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return }
        var frame = frame(projection, Appearance(dark: false, background: .zero, accent: .zero, scale: 1), size)
        encoder.setRenderPipelineState(maskPipeline)
        encoder.setVertexBytes(&frame, length: MemoryLayout<Frame>.stride, index: 1)
        for item in scene.models.sorted(by: { $0.emphasis > $1.emphasis }) where item.emphasis > 0 {
            var marked = item
            marked.color = item.emphasis == 1 ? SIMD4(1, 0, 0, 1) : SIMD4(0, 1, 0, 1)
            marked.lift = 0
            draw(marked, encoder)
        }
        encoder.endEncoding()
    }

    // MARK: - Pictures

    /// Renders without a view, for plate thumbnails. Rows run bottom-up.
    func image(_ scene: SceneContent, projection: Projection, appearance: Appearance, transparent: Bool, showsPlate: Bool, width: Int, height: Int) -> RenderedImage? {
        func texture(_ format: MTLPixelFormat, samples: Int, usage: MTLTextureUsage, storage: MTLStorageMode) -> MTLTexture? {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
            d.textureType = samples > 1 ? .type2DMultisample : .type2D
            d.sampleCount = samples
            d.usage = usage
            d.storageMode = storage
            return device.makeTexture(descriptor: d)
        }
        guard let color = texture(Self.colorFormat, samples: Self.samples, usage: .renderTarget, storage: .private),
              let depth = texture(Self.depthFormat, samples: Self.samples, usage: .renderTarget, storage: .private),
              let result = texture(Self.colorFormat, samples: 1, usage: [.renderTarget, .shaderRead], storage: .private),
              let readback = device.makeBuffer(length: width * height * 4, options: .storageModeShared),
              let commands = queue.makeCommandBuffer() else { return nil }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = color
        pass.colorAttachments[0].resolveTexture = result
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .multisampleResolve
        let c = transparent ? SIMD4<Float>.zero : appearance.background
        pass.colorAttachments[0].clearColor = MTLClearColor(red: Double(c.x), green: Double(c.y), blue: Double(c.z), alpha: Double(c.w))
        pass.depthAttachment.texture = depth
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .dontCare
        pass.stencilAttachment.texture = depth
        pass.stencilAttachment.loadAction = .clear
        pass.stencilAttachment.storeAction = .dontCare
        guard let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return nil }
        encode(scene, projection: projection, appearance: appearance, size: CGSize(width: width, height: height), showsPlate: showsPlate, outline: nil, encoder: encoder)
        encoder.endEncoding()
        guard let blit = commands.makeBlitCommandEncoder() else { return nil }
        blit.copy(from: result, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(), sourceSize: MTLSize(width: width, height: height, depth: 1),
                  to: readback, destinationOffset: 0, destinationBytesPerRow: width * 4, destinationBytesPerImage: width * height * 4)
        blit.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()

        var pixels = Data(count: width * height * 4)
        let source = readback.contents().assumingMemoryBound(to: UInt8.self)
        pixels.withUnsafeMutableBytes { raw in
            guard let target = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            for y in 0..<height {
                let from = source + (height - 1 - y) * width * 4, to = target + y * width * 4
                for x in 0..<width { // BGRA -> RGBA
                    to[x * 4] = from[x * 4 + 2]; to[x * 4 + 1] = from[x * 4 + 1]; to[x * 4 + 2] = from[x * 4]; to[x * 4 + 3] = from[x * 4 + 3]
                }
            }
        }
        return RenderedImage(width: width, height: height, pixels: pixels)
    }
}

extension simd_float4x4 {
    init(_ m: simd_double4x4) {
        self.init(columns: (SIMD4<Float>(m.columns.0), SIMD4<Float>(m.columns.1), SIMD4<Float>(m.columns.2), SIMD4<Float>(m.columns.3)))
    }
}
