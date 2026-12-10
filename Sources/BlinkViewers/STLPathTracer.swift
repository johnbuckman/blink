import AppKit
import Metal
import simd
import ImageIO

// MARK: Lighting

/// The places the models can be lit in: real HDR panoramas from Poly Haven (CC0), bundled
/// in the app. See Resources/CREDITS.md.
enum STLLighting: String, CaseIterable {
    /// A photo studio: white cyclorama, two octabox softboxes.
    case studio
    /// A loft with big windows: soft daylight from one side.
    case window
    /// An open overcast sky: shadowless and even, good for seeing shape.
    case overcast
    /// Low warm sun over water: long shadows, golden light.
    case sunset

    var title: String {
        switch self {
        case .studio: "Studio"
        case .window: "Window"
        case .overcast: "Overcast"
        case .sunset: "Sunset"
        }
    }

    var file: String {
        switch self {
        case .studio: "studio_small_09_1k"
        case .window: "photo_studio_loft_hall_1k"
        case .overcast: "kloofendal_overcast_puresky_1k"
        case .sunset: "venice_sunset_1k"
        }
    }

    /// Degrees the panorama is turned, so its main light falls well on the opening view.
    var rotation: Float {
        switch self {
        case .studio: 300
        case .window: 240
        case .overcast: 0
        case .sunset: 200
        }
    }

    /// How much stronger its bright part (sun, softboxes) is made: a 1k panorama's sun is
    /// blurred and clipped, far weaker than the real one.
    var lightGain: Float {
        switch self {
        case .sunset: 20
        default: 1
        }
    }

    /// Degrees the panorama is raised, for skies whose sun sits right on the horizon.
    var lift: Float {
        switch self {
        case .sunset: 12
        default: 0
        }
    }

    var brightness: Float {
        switch self {
        case .studio: 1
        case .window: 1.3
        case .overcast: 0.9
        case .sunset: 1.0
        }
    }

    var url: URL? {
        if let u = Bundle.main.url(forResource: file, withExtension: "hdr") { return u }
        // Running from .build: the repo's Resources folder.
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/\(file).hdr")
        return FileManager.default.fileExists(atPath: repo.path) ? repo : nil
    }

    /// The panorama, read once: linear RGBA (brightest spots capped so they don't speckle),
    /// and running totals of each pixel's light above `lightThreshold` times its solid angle,
    /// to aim shadow rays at the bright parts in proportion to the light they give.
    final class Panorama {
        let data: [Float16]
        let width: Int, height: Int
        let cdf: [Float]
        let total: Float
        init?(url: URL) {
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let img = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldAllowFloat: true] as CFDictionary)
            else { return nil }
            let w = img.width, h = img.height
            var px = [Float](repeating: 0, count: w * h * 4)
            guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 32, bytesPerRow: w * 16,
                                      space: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents.rawValue
                                          | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            var cdf = [Float](repeating: 0, count: w * h)
            var sum = 0.0
            var half = [Float16](repeating: 0, count: w * h * 4)
            for y in 0..<h {
                let sinT = sin((Double(y) + 0.5) / Double(h) * .pi)
                for x in 0..<w {
                    let i = (y * w + x) * 4
                    for c in 0..<4 { px[i + c] = min(max(px[i + c], 0), 2000); half[i + c] = Float16(px[i + c]) }
                    let lum = 0.2126 * px[i] + 0.7152 * px[i + 1] + 0.0722 * px[i + 2]
                    sum += Double(max(lum - STLLighting.lightThreshold, 0)) * sinT
                    cdf[y * w + x] = Float(sum)
                }
            }
            guard sum > 0 else { return nil }
            data = half; width = w; height = h; self.cdf = cdf; total = Float(sum)
        }
    }

    /// Brightness above which a panorama pixel counts as a light, aimed at directly.
    static let lightThreshold: Float = 1.5

    private static var loaded: [STLLighting: Panorama] = [:]
    var panorama: Panorama? {
        if let p = Self.loaded[self] { return p }
        guard let url, let p = Panorama(url: url) else { return nil }
        Self.loaded[self] = p
        return p
    }
}

// MARK: Scene description

/// What the model is made of, for every look.
struct STLMaterial: Equatable {
    enum Kind: Int { case opaque = 0, glass = 1, resin = 2 }
    var albedo: SIMD3<Float>
    var roughness: Float
    var metalness: Float
    var kind = Kind.opaque
}

/// The "Photo" look: a path tracer on Metal's hardware ray tracing. Soft shadows that
/// blur with distance, light bouncing between surfaces, real reflections and refraction.
/// It adds a few samples per pixel at a time and averages them, with an edge-aware
/// denoiser smoothing the early, grainy frames.
final class STLPathTracer {
    struct Scene {
        var material: STLMaterial
        var floorY: Float
        var radius: Float
        /// Seamless backdrop: the colour far floor and sky fade into (linear RGB).
        var backdrop: SIMD3<Float>
        var floorAlbedo: SIMD3<Float>
        var lightBackdrop: Bool
        var glossyFloor = false
        /// Cut away everything on the positive side of this plane through the centre
        /// (world axis); zero = no cut.
        var section = SIMD3<Float>(0, 0, 0)
        /// Only the model and its shadow, on transparency.
        var transparent = false
        /// 0 = everything sharp; 1 = a strong blur in front of and behind the model.
        var depthOfField: Float = 0
        var denoise = true
    }

    /// A model's own colours: one material per triangle (a colour, maybe a picture),
    /// picture positions and colours per corner.
    struct Surface {
        struct Material { var colour: SIMD3<Float>; var texture: Int }   // linear colour; picture layer or -1
        var triangleMaterial: [UInt16]
        var materials: [Material]
        var uvs: [SIMD2<Float>]?
        var colours: [UInt32]?
        var textures: [CGImage]
    }

    struct Camera: Equatable {
        var transform: simd_float4x4      // camera to world; looks down -Z
        var fovDegrees: Float             // vertical
        /// Orthographic: half the visible height, in world units; 0 = perspective.
        var orthoHalfHeight: Float = 0
    }

    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let tracePipeline: MTLComputePipelineState
    private let resolvePipeline: MTLComputePipelineState
    private let atrousPipeline: MTLComputePipelineState
    private let finishPipeline: MTLComputePipelineState
    private let accel: MTLAccelerationStructure
    private let normals: MTLBuffer
    private let cornerNormals: MTLBuffer
    private let triMaterials: MTLBuffer
    private let materialTable: MTLBuffer
    private let cornerUVs: MTLBuffer
    private let cornerColours: MTLBuffer
    private let pictures: MTLTexture
    /// x: per-triangle materials, y: smooth normals, z: picture positions, w: corner colours.
    private let surfaceFlags: SIMD4<Float>
    private var environment: MTLTexture?
    private var lightCDF: MTLBuffer?
    private var lightTotal: Float = 1
    private(set) var lighting: STLLighting?
    var scene: Scene

    private var accum: MTLTexture?        // running sums: rgb, alpha
    private var gbuffer: MTLTexture?      // first hit: normal, distance
    private var albedoBuffer: MTLTexture? // first hit: surface colour, so the denoiser keeps pictures sharp
    private var work: [MTLTexture] = []   // denoiser ping-pong
    private(set) var samples = 0

    /// nil when this Mac can't ray trace (Intel Macs without a recent GPU).
    init?(worldVertices: [SIMD3<Float>], worldNormals: [SIMD3<Float>]? = nil, surface: Surface? = nil,
          scene: Scene, lighting: STLLighting) {
        guard let device = MTLCreateSystemDefaultDevice(), device.supportsRaytracing,
              let queue = device.makeCommandQueue(), worldVertices.count >= 3 else { return nil }
        self.device = device
        self.queue = queue
        self.scene = scene
        do {
            let options = MTLCompileOptions()
            options.languageVersion = .version3_0
            let library = try device.makeLibrary(source: Self.shader, options: options)
            func pipe(_ name: String) throws -> MTLComputePipelineState {
                try device.makeComputePipelineState(function: library.makeFunction(name: name)!)
            }
            tracePipeline = try pipe("trace")
            resolvePipeline = try pipe("resolve")
            atrousPipeline = try pipe("atrous")
            finishPipeline = try pipe("finish")
        } catch {
            NSLog("Blink: Photo look shader failed: \(error)")
            return nil
        }

        // Face normals, one per triangle.
        let triCount = worldVertices.count / 3
        var faceNormals = [SIMD4<Float>](repeating: .zero, count: triCount)
        for t in 0..<triCount {
            let a = worldVertices[t * 3], b = worldVertices[t * 3 + 1], c = worldVertices[t * 3 + 2]
            let n = simd_cross(b - a, c - a)
            let len = simd_length(n)
            faceNormals[t] = SIMD4(len > 0 ? n / len : SIMD3(0, 1, 0), 0)
        }
        guard let vbuf = device.makeBuffer(bytes: worldVertices, length: worldVertices.count * MemoryLayout<SIMD3<Float>>.stride),
              let nbuf = device.makeBuffer(bytes: faceNormals, length: faceNormals.count * MemoryLayout<SIMD4<Float>>.stride)
        else { return nil }
        normals = nbuf

        // The file's own look. Absent parts get a tiny placeholder, so every slot is bound.
        func buffer<T>(_ a: [T]?) -> MTLBuffer? {
            guard let a, !a.isEmpty else { return device.makeBuffer(length: 16) }
            return a.withUnsafeBytes { device.makeBuffer(bytes: $0.baseAddress!, length: max($0.count, 16)) }
        }
        let n = worldVertices.count
        let smooth = worldNormals.flatMap { $0.count == n ? $0.map { SIMD4($0, 0) } : nil }
        let uvs = surface?.uvs.flatMap { $0.count == n ? $0 : nil }
        let colours = surface?.colours.flatMap { $0.count == n ? $0 : nil }
        var triMat = surface?.triangleMaterial ?? []
        if surface != nil, triMat.count < triCount { triMat += [UInt16](repeating: 0, count: triCount - triMat.count) }
        let table = (surface?.materials ?? []).map { SIMD4($0.colour, Float($0.texture)) }
        guard let cn = buffer(smooth), let tm = buffer(triMat), let mt = buffer(table.isEmpty ? nil : table),
              let ub = buffer(uvs), let cb = buffer(colours),
              let pics = Self.pictureArray(device: device, images: surface?.textures ?? [])
        else { return nil }
        cornerNormals = cn; triMaterials = tm; materialTable = mt; cornerUVs = ub; cornerColours = cb; pictures = pics
        surfaceFlags = SIMD4(surface != nil && !table.isEmpty ? 1 : 0, smooth != nil ? 1 : 0,
                             uvs != nil && !(surface?.textures.isEmpty ?? true) ? 1 : 0, colours != nil ? 1 : 0)

        let geo = MTLAccelerationStructureTriangleGeometryDescriptor()
        geo.vertexBuffer = vbuf
        geo.vertexStride = MemoryLayout<SIMD3<Float>>.stride
        geo.vertexFormat = .float3
        geo.triangleCount = triCount
        geo.opaque = true
        let desc = MTLPrimitiveAccelerationStructureDescriptor()
        desc.geometryDescriptors = [geo]
        let sizes = device.accelerationStructureSizes(descriptor: desc)
        guard let accel = device.makeAccelerationStructure(size: sizes.accelerationStructureSize),
              let scratch = device.makeBuffer(length: max(sizes.buildScratchBufferSize, 16), options: .storageModePrivate),
              let cb = queue.makeCommandBuffer(), let enc = cb.makeAccelerationStructureCommandEncoder() else { return nil }
        enc.build(accelerationStructure: accel, descriptor: desc, scratchBuffer: scratch, scratchBufferOffset: 0)
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        self.accel = accel
        guard setLighting(lighting) || setLighting(.studio) else { return nil }
    }

    /// The model's pictures as layers of one texture array, all at one size (sRGB, so
    /// sampling gives linear colour).
    private static func pictureArray(device: MTLDevice, images: [CGImage]) -> MTLTexture? {
        let biggest = images.map { max($0.width, $0.height) }.max() ?? 1
        let cap = images.count > 8 ? 1024 : 2048
        var side = 1
        while side < min(biggest, cap) { side *= 2 }
        let d = MTLTextureDescriptor()
        d.textureType = .type2DArray
        d.pixelFormat = .rgba8Unorm_srgb
        d.width = side; d.height = side
        d.arrayLength = max(images.count, 1)
        d.mipmapLevelCount = images.isEmpty ? 1 : Int(log2(Double(side))) + 1
        d.usage = .shaderRead
        guard let tex = device.makeTexture(descriptor: d) else { return nil }
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        var bytes = [UInt8](repeating: 255, count: side * side * 4)
        for (layer, img) in images.enumerated() {
            bytes.withUnsafeMutableBytes { raw in
                guard let ctx = CGContext(data: raw.baseAddress, width: side, height: side, bitsPerComponent: 8,
                                          bytesPerRow: side * 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return }
                ctx.interpolationQuality = .high
                ctx.draw(img, in: CGRect(x: 0, y: 0, width: side, height: side))
            }
            tex.replace(region: MTLRegionMake2D(0, 0, side, side), mipmapLevel: 0, slice: layer,
                        withBytes: bytes, bytesPerRow: side * 4, bytesPerImage: side * side * 4)
        }
        if images.isEmpty {
            tex.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, slice: 0,
                        withBytes: bytes, bytesPerRow: 4, bytesPerImage: 4)
        } else if let q = device.makeCommandQueue(), let cb = q.makeCommandBuffer(), let blit = cb.makeBlitCommandEncoder() {
            blit.generateMipmaps(for: tex)
            blit.endEncoding()
            cb.commit()
            cb.waitUntilCompleted()
        }
        return tex
    }

    /// Switches the panorama the model is lit by. False if it can't be read.
    @discardableResult func setLighting(_ l: STLLighting) -> Bool {
        if l == lighting { return true }
        guard let p = l.panorama else { return false }
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: p.width, height: p.height,
                                                          mipmapped: false)
        td.usage = .shaderRead
        guard let env = device.makeTexture(descriptor: td),
              let cbuf = device.makeBuffer(bytes: p.cdf, length: p.cdf.count * MemoryLayout<Float>.stride) else { return false }
        p.data.withUnsafeBytes {
            env.replace(region: MTLRegionMake2D(0, 0, p.width, p.height), mipmapLevel: 0,
                        withBytes: $0.baseAddress!, bytesPerRow: p.width * 8)
        }
        environment = env
        lightCDF = cbuf
        lightTotal = p.total
        lighting = l
        samples = 0
        return true
    }

    func reset() { samples = 0 }

    private func texture(_ format: MTLPixelFormat, _ w: Int, _ h: Int) -> MTLTexture? {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: w, height: h, mipmapped: false)
        d.usage = [.shaderRead, .shaderWrite]
        d.storageMode = .private
        return device.makeTexture(descriptor: d)
    }

    /// Adds `count` samples per pixel and writes the averaged, denoised, tone-mapped picture into `output`.
    func trace(into output: MTLTexture, camera: Camera, count: Int, commandBuffer cb: MTLCommandBuffer) {
        let w = output.width, h = output.height
        if accum == nil || accum!.width != w || accum!.height != h {
            accum = texture(.rgba32Float, w, h)
            gbuffer = texture(.rgba32Float, w, h)
            albedoBuffer = texture(.rgba16Float, w, h)
            work = [texture(.rgba16Float, w, h), texture(.rgba16Float, w, h)].compactMap { $0 }
            samples = 0
        }
        guard let environment, let lightCDF, let accum, let gbuffer, let albedoBuffer, work.count == 2 else { return }
        var u = uniforms(camera: camera, width: w, height: h, count: count)
        guard let enc = cb.makeComputeCommandEncoder() else { return }
        let tg = MTLSize(width: 8, height: 8, depth: 1)
        let groups = MTLSize(width: (w + 7) / 8, height: (h + 7) / 8, depth: 1)

        enc.setComputePipelineState(tracePipeline)
        enc.setTexture(accum, index: 0)
        enc.setTexture(gbuffer, index: 1)
        enc.setTexture(environment, index: 2)
        enc.setTexture(albedoBuffer, index: 3)
        enc.setTexture(pictures, index: 4)
        enc.setBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 0)
        enc.setAccelerationStructure(accel, bufferIndex: 1)
        enc.setBuffer(normals, offset: 0, index: 2)
        enc.setBuffer(lightCDF, offset: 0, index: 3)
        enc.setBuffer(cornerNormals, offset: 0, index: 4)
        enc.setBuffer(triMaterials, offset: 0, index: 5)
        enc.setBuffer(materialTable, offset: 0, index: 6)
        enc.setBuffer(cornerUVs, offset: 0, index: 7)
        enc.setBuffer(cornerColours, offset: 0, index: 8)
        enc.dispatchThreadgroups(groups, threadsPerThreadgroup: tg)
        samples += count
        u.frame = UInt32(samples)            // resolve and finish divide by the new total

        // The average, then five passes of an edge-aware (à-trous) blur guided by the
        // first hit's normal and distance, then tone mapping.
        enc.setComputePipelineState(resolvePipeline)
        enc.setTexture(accum, index: 0)
        enc.setTexture(work[0], index: 1)
        enc.setBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 0)
        enc.dispatchThreadgroups(groups, threadsPerThreadgroup: tg)
        let strength = scene.denoise ? min(1, 48 / Float(samples)) : 0
        var src = 0
        if strength > 0.01 {
            for pass in 0..<5 {
                var step = Int32(1 << pass)
                enc.setComputePipelineState(atrousPipeline)
                enc.setTexture(work[src], index: 0)
                enc.setTexture(work[1 - src], index: 1)
                enc.setTexture(gbuffer, index: 2)
                enc.setTexture(albedoBuffer, index: 3)
                enc.setBytes(&step, length: 4, index: 0)
                enc.dispatchThreadgroups(groups, threadsPerThreadgroup: tg)
                src = 1 - src
            }
        }
        var blend = strength
        enc.setComputePipelineState(finishPipeline)
        enc.setTexture(accum, index: 0)
        enc.setTexture(work[src], index: 1)
        enc.setTexture(output, index: 2)
        enc.setBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 0)
        enc.setBytes(&blend, length: 4, index: 1)
        enc.dispatchThreadgroups(groups, threadsPerThreadgroup: tg)
        enc.endEncoding()
    }

    /// A finished picture, off screen: `total` samples per pixel, or as many as fit in `seconds`.
    func render(width: Int, height: Int, camera: Camera, total: Int, seconds: Double) -> CGImage? {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false)
        d.usage = [.shaderWrite, .shaderRead]
        d.storageMode = .shared
        guard let out = device.makeTexture(descriptor: d) else { return nil }
        reset()
        let start = Date()
        // Small batches, so no single GPU job runs long enough to trip the watchdog.
        let perBatch = max(1, min(16, 4_000_000 * 4 / max(width * height, 1)))
        while samples < total {
            guard let cb = queue.makeCommandBuffer() else { return nil }
            trace(into: out, camera: camera, count: min(perBatch, total - samples), commandBuffer: cb)
            cb.commit()
            cb.waitUntilCompleted()
            if Date().timeIntervalSince(start) > seconds { break }
        }
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        out.getBytes(&bytes, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        let alpha: CGImageAlphaInfo = scene.transparent ? .premultipliedLast : .noneSkipLast
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: alpha.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    var commandQueue: MTLCommandQueue { queue }

    // MARK: Shader

    private struct Uniforms {
        var camPos: SIMD4<Float>
        var camRight: SIMD4<Float>
        var camUp: SIMD4<Float>
        var camForward: SIMD4<Float>
        var albedo: SIMD4<Float>          // w: metalness
        var params: SIMD4<Float>          // roughness, floorY, radius, tan(fov/2)
        var floorAlbedo: SIMD4<Float>     // w: glossy floor
        var backdrop: SIMD4<Float>        // w: transparent
        var env: SIMD4<Float>             // panorama turn (radians), brightness, light threshold, light total
        var section: SIMD4<Float>         // plane normal, w: 1 = cut
        var lens: SIMD4<Float>            // aperture radius, focus distance, ortho half-height (0 = perspective), material kind
        var extra: SIMD4<Float>           // panorama lift (fraction of its height)
        var surface: SIMD4<Float>         // the file's look: materials, smooth normals, pictures, corner colours
        var width: UInt32, height: UInt32, frame: UInt32, count: UInt32
    }

    private func uniforms(camera: Camera, width: Int, height: Int, count: Int) -> Uniforms {
        let m = camera.transform
        let right = simd_normalize(SIMD3(m.columns.0.x, m.columns.0.y, m.columns.0.z))
        let up = simd_normalize(SIMD3(m.columns.1.x, m.columns.1.y, m.columns.1.z))
        let back = simd_normalize(SIMD3(m.columns.2.x, m.columns.2.y, m.columns.2.z))
        let pos = SIMD3(m.columns.3.x, m.columns.3.y, m.columns.3.z)
        let s = scene
        let l = lighting ?? .studio
        let focus = max(simd_dot(-pos, -back), s.radius * 0.1)      // the model's centre
        let cut = simd_length(s.section) > 0
        return Uniforms(
            camPos: SIMD4(pos, 1),
            camRight: SIMD4(right, 0), camUp: SIMD4(up, 0), camForward: SIMD4(-back, 0),
            albedo: SIMD4(s.material.albedo, s.material.metalness),
            params: SIMD4(max(s.material.roughness, 0.02), s.floorY, s.radius, tan(camera.fovDegrees / 2 * .pi / 180)),
            floorAlbedo: SIMD4(s.floorAlbedo, s.glossyFloor ? 1 : 0),
            backdrop: SIMD4(s.backdrop, s.transparent ? 1 : 0),
            env: SIMD4(l.rotation * .pi / 180, l.brightness, STLLighting.lightThreshold, lightTotal),
            section: SIMD4(cut ? simd_normalize(s.section) : .zero, cut ? 1 : 0),
            lens: SIMD4(camera.orthoHalfHeight > 0 ? 0 : s.depthOfField * s.radius * 0.08, focus,
                        camera.orthoHalfHeight, Float(s.material.kind.rawValue)),
            extra: SIMD4(l.lift / 180, l.lightGain, 0, 0),
            surface: surfaceFlags,
            width: UInt32(width), height: UInt32(height), frame: UInt32(samples), count: UInt32(count))
    }

    private static let shader = """
    #include <metal_stdlib>
    #include <metal_raytracing>
    using namespace metal;
    using namespace raytracing;

    struct Uniforms {
        float4 camPos, camRight, camUp, camForward;
        float4 albedo, params, floorAlbedo, backdrop, env, section, lens, extra, surface;
        uint width, height, frame, count;
    };

    constant float PI = 3.14159265;

    // PCG hash random numbers.
    static uint pcg(thread uint &s) { s = s * 747796405u + 2891336453u; uint w = ((s >> ((s >> 28u) + 4u)) ^ s) * 277803737u; return (w >> 22u) ^ w; }
    static float rnd(thread uint &s) { return float(pcg(s)) * (1.0 / 4294967296.0); }

    static float3 basisDir(float3 n, float a, float b, float c) {   // local (a,b,c) around n
        float3 t = abs(n.y) < 0.99 ? normalize(cross(n, float3(0, 1, 0))) : normalize(cross(n, float3(1, 0, 0)));
        float3 bt = cross(n, t);
        return normalize(t * a + bt * b + n * c);
    }
    static float3 cosineDir(float3 n, thread uint &s) {
        float u = rnd(s), v = rnd(s);
        float r = sqrt(u), phi = 2.0 * PI * v;
        return basisDir(n, r * cos(phi), r * sin(phi), sqrt(max(0.0, 1.0 - u)));
    }
    static float3 sphereDir(thread uint &s) {
        float z = 1.0 - 2.0 * rnd(s), phi = 2.0 * PI * rnd(s), r = sqrt(max(0.0, 1.0 - z * z));
        return float3(r * cos(phi), r * sin(phi), z);
    }

    // The panorama. Its light is split in two: the bright part (softboxes, sun, windows)
    // is reached by shadow rays aimed at it (envLight), the rest by rays bouncing off
    // surfaces. A ray after a matte bounce sees only the rest, so nothing counts twice.
    static float lum(float3 c) { return dot(c, float3(0.2126, 0.7152, 0.0722)); }
    static float3 brightPart(float3 c, float t) { float l = lum(c); return l > t ? c * ((l - t) / l) : float3(0); }

    static float3 sky(float3 d, constant Uniforms &u, texture2d<float> env, bool all) {
        constexpr sampler smp(filter::linear, address::repeat);
        float c = cos(u.env.x), sn = sin(u.env.x);
        float3 r = float3(c * d.x + sn * d.z, d.y, -sn * d.x + c * d.z);
        float2 uv = float2(atan2(r.x, -r.z) / (2.0 * PI) + 0.5, clamp(acos(clamp(r.y, -1.0, 1.0)) / PI + u.extra.x, 0.0, 1.0));
        float3 L = env.sample(smp, uv).rgb;
        float3 b = brightPart(L, u.env.z);
        L = all ? L + brightPart(L, 50.0) * (u.extra.y - 1.0) : L - b;
        return L * u.env.y;
    }

    struct Hit { float t; float3 n; int kind; bool front; uint prim; float2 bary; };   // kind 0 none, 1 model, 2 floor, 3 cut face

    // The file's own look, for the triangle a ray hit.
    struct Look {
        device const float4 *normals;      // per corner
        device const ushort *triMaterial;
        device const float4 *materials;    // linear colour, picture layer (-1 none)
        device const float2 *uvs;          // per corner
        device const uint *colours;        // per corner, sRGB bytes
        texture2d_array<float> pictures;
    };

    static float3 srgbToLinear(float3 c) { return select(pow((c + 0.055) / 1.055, 2.4), c / 12.92, c <= 0.04045); }

    // The surface colour where the ray hit: the material's colour, times its picture, times
    // the corner colours, or the chosen finish's colour.
    static float3 surfaceColour(Hit h, constant Uniforms &u, thread const Look &look) {
        if (u.surface.x < 0.5 && u.surface.w < 0.5) return u.albedo.xyz;
        float3 w = float3(1.0 - h.bary.x - h.bary.y, h.bary.x, h.bary.y);
        uint c0 = h.prim * 3;
        float3 c = float3(1);
        if (u.surface.x > 0.5) {
            float4 m = look.materials[look.triMaterial[h.prim]];
            c = m.xyz;
            if (m.w >= 0 && u.surface.z > 0.5) {
                constexpr sampler smp(filter::linear, mip_filter::linear, address::repeat);
                float2 uv = look.uvs[c0] * w.x + look.uvs[c0 + 1] * w.y + look.uvs[c0 + 2] * w.z;
                c *= look.pictures.sample(smp, uv, uint(m.w), level(0.0)).rgb;
            }
        } else c = u.albedo.xyz;
        if (u.surface.w > 0.5) {
            float3 vc = unpack_unorm4x8_to_float(look.colours[c0]).rgb * w.x
                      + unpack_unorm4x8_to_float(look.colours[c0 + 1]).rgb * w.y
                      + unpack_unorm4x8_to_float(look.colours[c0 + 2]).rgb * w.z;
            c *= srgbToLinear(vc);
        }
        return min(c, float3(0.95));      // nothing reflects all light: keeps bounces finite
    }

    // Smooth shading: the file's corner normals blended across the triangle, kept on the
    // side of the surface the ray sees.
    static float3 shadingNormal(Hit h, constant Uniforms &u, thread const Look &look) {
        if (u.surface.y < 0.5 || h.kind != 1) return h.n;
        float3 w = float3(1.0 - h.bary.x - h.bary.y, h.bary.x, h.bary.y);
        uint c0 = h.prim * 3;
        float3 ns = look.normals[c0].xyz * w.x + look.normals[c0 + 1].xyz * w.y + look.normals[c0 + 2].xyz * w.z;
        float len = length(ns);
        if (len < 1e-6) return h.n;
        ns /= len;
        if (dot(ns, h.n) < 0) ns = -ns;
        return dot(ns, h.n) > 0.2 ? ns : h.n;
    }

    static bool isCut(float3 p, constant Uniforms &u) { return u.section.w > 0.5 && dot(p, u.section.xyz) > 0.0; }

    // The nearest model triangle, skipping any part the section cut takes away.
    static Hit hitModel(float3 o, float3 d, float tmax, primitive_acceleration_structure accel,
                        device const float4 *normals, constant Uniforms &u) {
        Hit h; h.t = INFINITY; h.kind = 0; h.n = float3(0, 1, 0); h.front = true; h.prim = 0; h.bary = float2(0);
        intersector<triangle_data> isect;
        isect.assume_geometry_type(geometry_type::triangle);
        float eps = u.params.z * 1e-4, start = eps;
        for (int i = 0; i < 24; i++) {
            ray r(o, d, start, tmax);
            auto res = isect.intersect(r, accel);
            if (res.type != intersection_type::triangle) return h;
            float3 p = o + d * res.distance;
            if (isCut(p, u)) { start = res.distance + eps; continue; }
            float3 n = normals[res.primitive_id].xyz;
            h.t = res.distance; h.front = dot(n, d) < 0;
            h.prim = res.primitive_id; h.bary = res.triangle_barycentric_coord;
            h.n = h.front ? n : -n;                 // double sided: faces the ray
            // An inside face seen through the cut: the section's cut surface.
            h.kind = (u.section.w > 0.5 && !h.front && u.lens.w < 0.5) ? 3 : 1;
            return h;
        }
        return h;
    }

    static Hit hitScene(float3 o, float3 d, primitive_acceleration_structure accel, device const float4 *normals,
                        constant Uniforms &u) {
        Hit h = hitModel(o, d, INFINITY, accel, normals, u);
        if (d.y < 0) {
            float tf = (u.params.y - o.y) / d.y;
            if (tf > u.params.z * 1e-4 && tf < h.t) { h.t = tf; h.kind = 2; h.n = float3(0, 1, 0); h.front = true; }
        }
        return h;
    }

    // How much light gets through to a point along d: 0 behind an opaque model, some
    // (tinted) through glass or resin.
    static float3 passes(float3 o, float3 d, primitive_acceleration_structure accel, device const float4 *normals,
                         constant Uniforms &u) {
        Hit h = hitModel(o, d, INFINITY, accel, normals, u);
        if (h.kind == 0) return float3(1);
        int kind = int(u.lens.w + 0.5);
        if (kind == 1) return u.albedo.xyz * 0.75;
        if (kind == 2) return u.albedo.xyz * 0.3;
        return float3(0);
    }

    // Pick a bright pixel of the panorama in proportion to its light: its direction,
    // radiance and probability per steradian.
    static float3 pickLight(constant Uniforms &u, texture2d<float> env, device const float *cdf, thread uint &s,
                            thread float3 &dir, thread float &pdf) {
        uint W = env.get_width(), H = env.get_height(), N = W * H;
        float x = rnd(s) * u.env.w;
        uint lo = 0, hi = N - 1;
        while (lo < hi) { uint mid = (lo + hi) / 2; if (cdf[mid] > x) hi = mid; else lo = mid + 1; }
        uint ix = lo % W, iy = lo / W;
        float3 raw = env.read(uint2(ix, iy)).rgb;
        float3 Lb = brightPart(raw, u.env.z);
        float bl = lum(Lb);
        Lb += brightPart(raw, 50.0) * (u.extra.y - 1.0);     // a boosted sun core
        float th = ((float(iy) + rnd(s)) / float(H) - u.extra.x) * PI;
        if (th <= 0.0) { pdf = 0; dir = float3(0, 1, 0); return float3(0); }
        float ph = ((float(ix) + rnd(s)) / float(W) - 0.5) * 2.0 * PI;
        float3 r = float3(sin(th) * sin(ph), cos(th), -sin(th) * cos(ph));
        float c = cos(u.env.x), sn = sin(u.env.x);
        dir = float3(c * r.x - sn * r.z, r.y, sn * r.x + c * r.z);
        pdf = bl * float(N) / (u.env.w * 2.0 * PI * PI);
        return Lb * u.env.y;
    }

    // Light on a matte surface straight from the panorama's bright parts.
    static float3 envLight(float3 p, float3 n, constant Uniforms &u, texture2d<float> env, device const float *cdf,
                           primitive_acceleration_structure accel, device const float4 *normals, thread uint &s) {
        float3 d; float pdf;
        float3 L = pickLight(u, env, cdf, s, d, pdf);
        float cosv = dot(n, d);
        if (cosv <= 0 || pdf <= 0) return float3(0);
        float3 t = passes(p, d, accel, normals, u);
        if (lum(t) <= 0) return float3(0);
        return L * t * cosv / (PI * pdf);
    }

    // Far floor and sky melt into the backdrop colour, so there's no horizon line.
    static float fade(float3 p, constant Uniforms &u) {
        return smoothstep(1.4 * u.params.z, 4.5 * u.params.z, length(p.xz));
    }

    static float fresnel(float cosi, float f0) { return f0 + (1.0 - f0) * pow(1.0 - clamp(cosi, 0.0, 1.0), 5.0); }

    // A glossy direction around the mirror direction r: wider the rougher.
    static float3 glossy(float3 r, float3 n, float rough, thread uint &s) {
        float3 g = r + rough * rough * sphereDir(s) * 1.2;
        return dot(g, n) > 0 ? normalize(g) : r;
    }

    // One path from the camera: premultiplied colour and coverage (alpha).
    static float4 radiance(float3 o, float3 d, primitive_acceleration_structure accel, device const float4 *normals,
                           constant Uniforms &u, texture2d<float> env, device const float *cdf, thread uint &s,
                           thread float4 &firstHit, thread float3 &firstColour, thread const Look &look) {
        float3 colour = float3(0), through = float3(1);
        float alpha = 1.0;
        bool transparent = u.backdrop.w > 0.5;
        bool matteBefore = false, inside = false, anyMatte = false, floorMirror = false;
        int kind = int(u.lens.w + 0.5);
        float radius = u.params.z;
        int surfaces = 0;
        for (int step = 0; step < 64 && surfaces < 8; step++) {
            Hit h = hitScene(o, d, accel, normals, u);
            if (step == 0) {
                firstHit = float4(h.n, h.kind == 0 ? 1e9 : h.t);
                firstColour = h.kind == 1 ? surfaceColour(h, u, look) : float3(h.kind == 3 ? 0.5 : 1.0);
            }

            // Inside resin: light scatters around in the material before it gets out.
            if (inside && kind == 2) {
                float sigma = 25.0 / radius;
                float ts = -log(max(rnd(s), 1e-7)) / sigma;
                if (ts < h.t) {
                    o = o + d * ts;
                    through *= u.albedo.xyz * 0.12 + 0.88 * sqrt(u.albedo.xyz);
                    // Light from the bright parts reaching this point straight through the
                    // material (ignoring the bend at the surface): aimed at, not hoped for.
                    float3 ld; float pdf;
                    float3 L = pickLight(u, env, cdf, s, ld, pdf);
                    if (pdf > 0) {
                        Hit out = hitModel(o, ld, INFINITY, accel, normals, u);
                        if (out.kind != 0) {
                            float3 exitP = o + ld * out.t + ld * radius * 2e-4;
                            Hit beyond = hitModel(exitP, ld, INFINITY, accel, normals, u);
                            if (beyond.kind == 0)
                                colour += through * L * exp(-sigma * out.t) * 0.96 / (4.0 * PI * pdf);
                        }
                    }
                    d = sphereDir(s);
                    matteBefore = true;
                    if (lum(through) < 0.02) break;
                    continue;
                }
            }
            surfaces++;
            anyMatte = anyMatte || matteBefore;

            if (h.kind == 0) {
                if (step == 0) {
                    if (transparent) return float4(0);
                    colour += u.backdrop.xyz;
                } else {
                    // The glossy floor mirrors the model, not the room around it.
                    colour += through * (floorMirror ? u.backdrop.xyz * 0.9 : sky(d, u, env, !matteBefore && !anyMatte));
                }
                break;
            }
            if (inside && kind == 1) through *= exp(-(1.0 - u.albedo.xyz) * 4.0 / radius * h.t);   // tinted glass
            float3 hp = o + d * h.t;
            float3 n = h.n;
            float3 p = hp + n * radius * 2e-4;

            if (h.kind == 2) {                                         // the floor
                float f = fade(hp, u);
                if (step == 0 && transparent) {
                    // Only the shadow: how much of the light and sky the model hides here.
                    float3 ld; float pdf;
                    pickLight(u, env, cdf, s, ld, pdf);
                    float shadow = (ld.y > 0 && lum(passes(p, ld, accel, normals, u)) < 0.5) ? 1.0 : 0.0;
                    float3 ad = cosineDir(n, s);
                    Hit occ = hitModel(p, ad, radius * 2.0, accel, normals, u);
                    float ao = occ.kind != 0 ? 1.0 : 0.0;
                    return float4(0, 0, 0, (0.55 * shadow + 0.35 * ao) * (1.0 - f));
                }
                colour += through * f * u.backdrop.xyz;
                if (f >= 0.999) break;
                through *= (1.0 - f);
                bool gloss = u.floorAlbedo.w > 0.5;
                if (gloss && rnd(s) < fresnel(dot(-d, n), 0.06) + 0.1) {
                    d = glossy(reflect(d, n), n, 0.12, s);
                    matteBefore = false;
                    floorMirror = true;
                } else {
                    through *= u.floorAlbedo.xyz;
                    colour += through * envLight(p, n, u, env, cdf, accel, normals, s);
                    d = cosineDir(n, s);
                    matteBefore = true;
                }
                o = p;
            } else if (h.kind == 3) {                                  // the cut face: matte red
                through *= float3(0.75, 0.16, 0.12);
                colour += through * envLight(p, n, u, env, cdf, accel, normals, s);
                d = cosineDir(n, s);
                matteBefore = true;
                o = p;
            } else if (kind == 1 || kind == 2) {                       // glass and resin
                float eta = h.front ? 1.0 / 1.5 : 1.5;
                float cosi = dot(-d, n);
                float F = fresnel(cosi, 0.04);
                float3 t = refract(d, n, eta);
                if (rnd(s) < F || length(t) < 0.01) {
                    d = reflect(d, n);
                    o = p;
                } else {
                    d = normalize(t);
                    o = hp - n * radius * 2e-4;
                    inside = h.front;
                }
                // Glass, and resin before any scattering, show the lights sharply;
                // resin light that has scattered was already aimed at them.
                if (!(kind == 2 && matteBefore && !h.front)) matteBefore = false;
            } else {                                                   // opaque
                float3 albedo = surfaceColour(h, u, look);
                n = shadingNormal(h, u, look);
                float metal = u.albedo.w, rough = u.params.x;
                float F = fresnel(dot(-d, n), 0.04);
                float pSpec = mix(F, 1.0, metal);
                if (rnd(s) < pSpec) {
                    d = glossy(reflect(d, n), n, rough, s);
                    through *= mix(float3(1), albedo, metal);
                    // A broad sheen is lit like a matte surface: aim at the lights rather
                    // than hoping to hit them, or they speckle.
                    matteBefore = rough >= 0.35;
                    if (matteBefore) colour += through * envLight(p, n, u, env, cdf, accel, normals, s);
                } else {
                    through *= albedo;
                    colour += through * envLight(p, n, u, env, cdf, accel, normals, s);
                    d = cosineDir(n, s);
                    matteBefore = true;
                }
                o = p;
            }
            if (surfaces >= 4) {                                       // Russian roulette
                float q = clamp(max(through.x, max(through.y, through.z)), 0.05, 1.0);
                if (rnd(s) > q) break;
                through /= q;
            }
        }
        return float4(colour, alpha);
    }

    kernel void trace(texture2d<float, access::read_write> accum [[texture(0)]],
                      texture2d<float, access::write> gbuf [[texture(1)]],
                      texture2d<float> env [[texture(2)]],
                      constant Uniforms &u [[buffer(0)]],
                      primitive_acceleration_structure accel [[buffer(1)]],
                      device const float4 *normals [[buffer(2)]],
                      device const float *cdf [[buffer(3)]],
                      texture2d<float, access::write> albedoOut [[texture(3)]],
                      texture2d_array<float> pictures [[texture(4)]],
                      device const float4 *cornerNormals [[buffer(4)]],
                      device const ushort *triMaterial [[buffer(5)]],
                      device const float4 *materials [[buffer(6)]],
                      device const float2 *uvs [[buffer(7)]],
                      device const uint *colours [[buffer(8)]],
                      uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= u.width || gid.y >= u.height) return;
        Look look = { cornerNormals, triMaterial, materials, uvs, colours, pictures };
        uint s = (gid.x * 1973u + gid.y * 9277u + u.frame * 26699u) | 1u;
        pcg(s);
        float aspect = float(u.width) / float(u.height);
        float4 sum = float4(0);
        for (uint i = 0; i < u.count; i++) {
            float2 j = (u.frame == 0 && i == 0) ? float2(0.5) : float2(rnd(s), rnd(s));
            float x = 2.0 * (float(gid.x) + j.x) / float(u.width) - 1.0;
            float y = 1.0 - 2.0 * (float(gid.y) + j.y) / float(u.height);
            float3 o, d;
            if (u.lens.z > 0) {                                        // orthographic
                o = u.camPos.xyz + (x * aspect * u.camRight.xyz + y * u.camUp.xyz) * u.lens.z;
                d = u.camForward.xyz;
            } else {
                d = normalize(u.camForward.xyz + (x * aspect * u.camRight.xyz + y * u.camUp.xyz) * u.params.w);
                o = u.camPos.xyz;
                if (u.lens.x > 0) {                                    // thin lens: depth of field
                    float3 focal = o + d * (u.lens.y / dot(d, u.camForward.xyz));
                    float r = sqrt(rnd(s)) * u.lens.x, a = 2.0 * PI * rnd(s);
                    o += (u.camRight.xyz * cos(a) + u.camUp.xyz * sin(a)) * r;
                    d = normalize(focal - o);
                }
            }
            float4 first = float4(0, 1, 0, 1e9);
            float3 firstColour = float3(1);
            float4 c = radiance(o, d, accel, normals, u, env, cdf, s, first, firstColour, look);
            if (u.frame == 0 && i == 0) { gbuf.write(first, gid); albedoOut.write(float4(firstColour, 1), gid); }
            sum += float4(min(c.rgb, float3(20)), c.a);                // tame fireflies
        }
        float4 prev = u.frame == 0 ? float4(0) : accum.read(gid);
        accum.write(prev + sum, gid);
    }

    // The running average (premultiplied colour, alpha).
    kernel void resolve(texture2d<float, access::read> accum [[texture(0)]],
                        texture2d<float, access::write> out [[texture(1)]],
                        constant Uniforms &u [[buffer(0)]],
                        uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= u.width || gid.y >= u.height) return;
        out.write(accum.read(gid) / float(max(u.frame, 1u)), gid);
    }

    // One pass of the edge-aware à-trous wavelet filter: a 5×5 blur with holes `step`
    // pixels apart, that doesn't blur across a change of surface (normal, distance) or a
    // big change of brightness.
    kernel void atrous(texture2d<float, access::read> src [[texture(0)]],
                       texture2d<float, access::write> dst [[texture(1)]],
                       texture2d<float, access::read> gbuf [[texture(2)]],
                       texture2d<float, access::read> albedo [[texture(3)]],
                       constant int &stepSize [[buffer(0)]],
                       uint2 gid [[thread_position_in_grid]]) {
        int w = src.get_width(), h = src.get_height();
        if (int(gid.x) >= w || int(gid.y) >= h) return;
        const float k[5] = { 1.0 / 16.0, 1.0 / 4.0, 3.0 / 8.0, 1.0 / 4.0, 1.0 / 16.0 };
        float4 c0 = src.read(gid);
        float4 g0 = gbuf.read(gid);
        float3 a0 = albedo.read(gid).rgb;
        float l0 = lum(c0.rgb);
        float sigmaL = 0.6 * (l0 + 0.03) / sqrt(float(stepSize));
        float4 sum = float4(0); float wsum = 0;
        for (int j = -2; j <= 2; j++) {
            for (int i = -2; i <= 2; i++) {
                int2 q = int2(gid) + int2(i, j) * stepSize;
                if (q.x < 0 || q.y < 0 || q.x >= w || q.y >= h) continue;
                float4 c = src.read(uint2(q));
                float4 g = gbuf.read(uint2(q));
                float wn = pow(max(dot(g0.xyz, g.xyz), 0.0), 32.0);
                float wz = exp(-abs(g0.w - g.w) / (0.02 * min(g0.w, 1e6) + 1e-4));
                if (g0.w > 1e8 && g.w > 1e8) { wn = 1.0; wz = 1.0; }
                float wl = exp(-abs(lum(c.rgb) - l0) / sigmaL);
                float wa = exp(-length(albedo.read(uint2(q)).rgb - a0) * 12.0);   // picture detail stays
                float wt = k[i + 2] * k[j + 2] * wn * wz * wl * wa;
                sum += c * wt; wsum += wt;
            }
        }
        dst.write(wsum > 0 ? sum / wsum : c0, gid);
    }

    static float3 aces(float3 x) {
        return clamp((x * (2.51 * x + 0.03)) / (x * (2.43 * x + 0.59) + 0.14), 0.0, 1.0);
    }
    static float3 toSRGB(float3 c) {
        return select(1.055 * pow(c, 1.0 / 2.4) - 0.055, c * 12.92, c <= 0.0031308);
    }

    // Raw average blended with the denoised one (more denoising while samples are few),
    // tone mapped. Colour stays premultiplied by alpha for transparent pictures.
    kernel void finish(texture2d<float, access::read> accum [[texture(0)]],
                       texture2d<float, access::read> denoised [[texture(1)]],
                       texture2d<float, access::write> out [[texture(2)]],
                       constant Uniforms &u [[buffer(0)]],
                       constant float &blend [[buffer(1)]],
                       uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= u.width || gid.y >= u.height) return;
        float4 raw = accum.read(gid) / float(max(u.frame, 1u));
        float4 c = blend > 0 ? mix(raw, denoised.read(gid), blend) : raw;
        float a = clamp(c.a, 0.0, 1.0);
        if (u.backdrop.w < 0.5) { out.write(float4(toSRGB(aces(c.rgb)), 1.0), gid); return; }
        float3 straight = a > 1e-4 ? c.rgb / a : float3(0);
        out.write(float4(toSRGB(aces(straight)) * a, a), gid);
    }
    """
}
