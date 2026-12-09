import AppKit
import Metal
import simd
import ImageIO

/// The studio the models are lit by: "Studio Small 09" from Poly Haven (CC0), a real
/// photo studio with a white cyclorama and two octabox softboxes, as an HDR panorama.
enum STLStudio {
    /// Degrees to turn the panorama about the vertical, so the softboxes sit front left
    /// of the opening view.
    static let rotation: Float = 300
    static let brightness: Float = 1

    static let url: URL? = {
        let name = "studio_small_09_1k"
        if let u = Bundle.main.url(forResource: name, withExtension: "hdr") { return u }
        // Running from .build: the repo's Resources folder.
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/\(name).hdr")
        return FileManager.default.fileExists(atPath: repo.path) ? repo : nil
    }()

    /// The panorama as a full-range (float) image, for SceneKit.
    static let image: CGImage? = {
        guard let url, let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldAllowFloat: true] as CFDictionary)
    }()

    /// Brightness above which the panorama counts as a light, aimed at directly with shadow rays.
    static let lightThreshold: Float = 1.5

    /// Running totals of each pixel's light (brightness over the threshold, times its
    /// solid angle), to pick pixels in proportion to the light they give.
    static let lightCDF: (cdf: [Float], total: Float)? = {
        guard let (data, w, h) = pixels else { return nil }
        var cdf = [Float](repeating: 0, count: w * h)
        var sum = 0.0
        for y in 0..<h {
            let sinT = sin((Double(y) + 0.5) / Double(h) * .pi)
            for x in 0..<w {
                let i = (y * w + x) * 4
                let lum = 0.2126 * Float(data[i]) + 0.7152 * Float(data[i + 1]) + 0.0722 * Float(data[i + 2])
                sum += Double(max(lum - lightThreshold, 0)) * sinT
                cdf[y * w + x] = Float(sum)
            }
        }
        return sum > 0 ? (cdf, Float(sum)) : nil
    }()

    /// Linear RGBA pixels, brightest spots capped so they don't speckle the picture.
    static let pixels: (data: [Float16], width: Int, height: Int)? = {
        guard let img = image else { return nil }
        let w = img.width, h = img.height
        var px = [Float](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 32, bytesPerRow: w * 16,
                                  space: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents.rawValue
                                      | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        return (px.map { Float16(min(max($0, 0), 64)) }, w, h)
    }()
}

/// What the model is made of, for every look.
struct STLMaterial: Equatable {
    var albedo: SIMD3<Float>
    var roughness: Float
    var metalness: Float
}

/// The "Photo" look: a path tracer on Metal's hardware ray tracing. Soft shadows that
/// blur with distance, light bouncing between surfaces, real reflections. It runs a few
/// samples per pixel per frame and averages them, so the picture sharpens while the
/// model is still.
final class STLPathTracer {
    struct Scene {
        var material: STLMaterial
        var floorY: Float
        var radius: Float
        /// Seamless backdrop: the colour far floor and sky fade into (linear RGB).
        var backdrop: SIMD3<Float>
        var floorAlbedo: SIMD3<Float>
        var lightBackdrop: Bool
    }

    struct Camera: Equatable {
        var transform: simd_float4x4      // camera to world; looks down -Z
        var fovDegrees: Float             // vertical
    }

    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private let accel: MTLAccelerationStructure
    private let normals: MTLBuffer
    private let environment: MTLTexture
    private let lightCDF: MTLBuffer
    private let lightTotal: Float
    var scene: Scene

    private var accum: MTLTexture?
    private(set) var samples = 0

    /// nil when this Mac can't ray trace (Intel Macs without a recent GPU).
    init?(worldVertices: [SIMD3<Float>], scene: Scene) {
        guard let device = MTLCreateSystemDefaultDevice(), device.supportsRaytracing,
              let queue = device.makeCommandQueue(), worldVertices.count >= 3,
              let studio = STLStudio.pixels else { return nil }
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: studio.width,
                                                          height: studio.height, mipmapped: false)
        td.usage = .shaderRead
        guard let env = device.makeTexture(descriptor: td) else { return nil }
        studio.data.withUnsafeBytes {
            env.replace(region: MTLRegionMake2D(0, 0, studio.width, studio.height), mipmapLevel: 0,
                        withBytes: $0.baseAddress!, bytesPerRow: studio.width * 8)
        }
        environment = env
        guard let (cdf, total) = STLStudio.lightCDF,
              let cbuf = device.makeBuffer(bytes: cdf, length: cdf.count * MemoryLayout<Float>.stride) else { return nil }
        lightCDF = cbuf
        lightTotal = total
        self.device = device
        self.queue = queue
        self.scene = scene
        do {
            let options = MTLCompileOptions()
            options.languageVersion = .version3_0
            let library = try device.makeLibrary(source: Self.shader, options: options)
            pipeline = try device.makeComputePipelineState(function: library.makeFunction(name: "trace")!)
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
    }

    func reset() { samples = 0 }

    /// Adds `count` samples per pixel and writes the averaged, tone-mapped picture into `output`.
    func trace(into output: MTLTexture, camera: Camera, count: Int, commandBuffer cb: MTLCommandBuffer) {
        let w = output.width, h = output.height
        if accum == nil || accum!.width != w || accum!.height != h {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: w, height: h, mipmapped: false)
            d.usage = [.shaderRead, .shaderWrite]
            d.storageMode = .private
            accum = device.makeTexture(descriptor: d)
            samples = 0
        }
        var u = uniforms(camera: camera, width: w, height: h, count: count)
        guard let enc = cb.makeComputeCommandEncoder() else { return }
        enc.setComputePipelineState(pipeline)
        enc.setTexture(accum, index: 0)
        enc.setTexture(output, index: 1)
        enc.setBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 0)
        enc.setAccelerationStructure(accel, bufferIndex: 1)
        enc.setBuffer(normals, offset: 0, index: 2)
        enc.setTexture(environment, index: 2)
        enc.setBuffer(lightCDF, offset: 0, index: 3)
        let tg = MTLSize(width: 8, height: 8, depth: 1)
        enc.dispatchThreadgroups(MTLSize(width: (w + 7) / 8, height: (h + 7) / 8, depth: 1), threadsPerThreadgroup: tg)
        enc.endEncoding()
        samples += count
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
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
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
        var floorAlbedo: SIMD4<Float>     // w: 1 = light backdrop
        var backdrop: SIMD4<Float>
        var env: SIMD4<Float>             // panorama turn (radians), brightness, light threshold, light total
        var width: UInt32, height: UInt32, frame: UInt32, count: UInt32
    }

    private func uniforms(camera: Camera, width: Int, height: Int, count: Int) -> Uniforms {
        let m = camera.transform
        let right = simd_normalize(SIMD3(m.columns.0.x, m.columns.0.y, m.columns.0.z))
        let up = simd_normalize(SIMD3(m.columns.1.x, m.columns.1.y, m.columns.1.z))
        let back = simd_normalize(SIMD3(m.columns.2.x, m.columns.2.y, m.columns.2.z))
        let s = scene
        return Uniforms(
            camPos: m.columns.3,
            camRight: SIMD4(right, 0), camUp: SIMD4(up, 0), camForward: SIMD4(-back, 0),
            albedo: SIMD4(s.material.albedo, s.material.metalness),
            params: SIMD4(max(s.material.roughness, 0.02), s.floorY, s.radius, tan(camera.fovDegrees / 2 * .pi / 180)),
            floorAlbedo: SIMD4(s.floorAlbedo, s.lightBackdrop ? 1 : 0),
            backdrop: SIMD4(s.backdrop, 0),
            env: SIMD4(STLStudio.rotation * .pi / 180, STLStudio.brightness, STLStudio.lightThreshold, lightTotal),
            width: UInt32(width), height: UInt32(height), frame: UInt32(samples), count: UInt32(count))
    }

    private static let shader = """
    #include <metal_stdlib>
    #include <metal_raytracing>
    using namespace metal;
    using namespace raytracing;

    struct Uniforms {
        float4 camPos, camRight, camUp, camForward;
        float4 albedo, params, floorAlbedo, backdrop, env;
        uint width, height, frame, count;
    };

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
        float r = sqrt(u), phi = 6.2831853 * v;
        return basisDir(n, r * cos(phi), r * sin(phi), sqrt(max(0.0, 1.0 - u)));
    }
    static float3 coneDir(float3 axis, float cosMax, thread uint &s) {
        float u = rnd(s), v = rnd(s);
        float c = 1.0 - u * (1.0 - cosMax), sn = sqrt(max(0.0, 1.0 - c * c)), phi = 6.2831853 * v;
        return basisDir(axis, sn * cos(phi), sn * sin(phi), c);
    }

    // The studio panorama, turned so its softboxes sit where we want them. Its light is
    // split in two: the bright part (the softboxes) is reached by shadow rays aimed at it
    // (envLight), the rest by rays bouncing off surfaces. A ray after a matte bounce sees
    // only the rest, so nothing is counted twice.
    static float lum(float3 c) { return dot(c, float3(0.2126, 0.7152, 0.0722)); }
    static float3 brightPart(float3 c, float t) { float l = lum(c); return l > t ? c * ((l - t) / l) : float3(0); }

    static float3 studio(float3 d, constant Uniforms &u, texture2d<float> env, bool all) {
        constexpr sampler smp(filter::linear, address::repeat);
        float c = cos(u.env.x), sn = sin(u.env.x);
        float3 r = float3(c * d.x + sn * d.z, d.y, -sn * d.x + c * d.z);
        float2 uv = float2(atan2(r.x, -r.z) / 6.2831853 + 0.5, acos(clamp(r.y, -1.0, 1.0)) / 3.14159265);
        float3 L = env.sample(smp, uv).rgb;
        if (!all) L -= brightPart(L, u.env.z);
        return L * u.env.y;
    }

    struct Hit { float t; float3 n; int kind; };   // kind 0 none, 1 model, 2 floor

    static Hit hitScene(float3 o, float3 d, primitive_acceleration_structure accel, device const float4 *normals,
                        constant Uniforms &u) {
        Hit h; h.t = INFINITY; h.kind = 0; h.n = float3(0, 1, 0);
        intersector<triangle_data> isect;
        isect.assume_geometry_type(geometry_type::triangle);
        ray r(o, d, u.params.z * 1e-4, INFINITY);
        auto res = isect.intersect(r, accel);
        if (res.type == intersection_type::triangle) {
            h.t = res.distance; h.kind = 1;
            float3 n = normals[res.primitive_id].xyz;
            h.n = dot(n, d) > 0 ? -n : n;           // double sided
        }
        if (d.y < 0) {
            float tf = (u.params.y - o.y) / d.y;
            if (tf > u.params.z * 1e-4 && tf < h.t) { h.t = tf; h.kind = 2; h.n = float3(0, 1, 0); }
        }
        return h;
    }

    static bool blocked(float3 o, float3 d, primitive_acceleration_structure accel, constant Uniforms &u) {
        intersector<triangle_data> isect;
        isect.assume_geometry_type(geometry_type::triangle);
        isect.accept_any_intersection(true);
        ray r(o, d, u.params.z * 1e-4, INFINITY);
        return isect.intersect(r, accel).type != intersection_type::none;
    }

    // Light on a matte surface straight from the softboxes: pick a bright pixel of the
    // panorama in proportion to its light, and send a shadow ray towards it.
    static float3 envLight(float3 p, float3 n, constant Uniforms &u, texture2d<float> env, device const float *cdf,
                           primitive_acceleration_structure accel, thread uint &s) {
        uint W = env.get_width(), H = env.get_height(), N = W * H;
        float x = rnd(s) * u.env.w;
        uint lo = 0, hi = N - 1;
        while (lo < hi) { uint mid = (lo + hi) / 2; if (cdf[mid] > x) hi = mid; else lo = mid + 1; }
        uint ix = lo % W, iy = lo / W;
        float3 Lb = brightPart(env.read(uint2(ix, iy)).rgb, u.env.z);
        float bl = lum(Lb);
        if (bl <= 0) return float3(0);
        float th = (float(iy) + rnd(s)) / float(H) * 3.14159265;
        float ph = ((float(ix) + rnd(s)) / float(W) - 0.5) * 6.2831853;
        float3 r = float3(sin(th) * sin(ph), cos(th), -sin(th) * cos(ph));
        float c = cos(u.env.x), sn = sin(u.env.x);
        float3 d = float3(c * r.x - sn * r.z, r.y, sn * r.x + c * r.z);
        float cosv = dot(n, d);
        if (cosv <= 0 || blocked(p, d, accel, u)) return float3(0);
        float pdf = bl * float(N) / (u.env.w * 2.0 * 9.8696044);   // per steradian
        return Lb * u.env.y * cosv / (3.14159265 * pdf);
    }

    // Far floor and sky melt into the backdrop colour, so there's no horizon line.
    static float fade(float3 p, constant Uniforms &u) {
        return smoothstep(1.4 * u.params.z, 4.5 * u.params.z, length(p.xz));
    }

    static float3 radiance(float3 o, float3 d, primitive_acceleration_structure accel, device const float4 *normals,
                           constant Uniforms &u, texture2d<float> env, device const float *cdf, thread uint &s) {
        float3 colour = float3(0), through = float3(1);
        bool matteBefore = false;
        for (int bounce = 0; bounce < 6; bounce++) {
            Hit h = hitScene(o, d, accel, normals, u);
            if (h.kind == 0) {
                colour += through * (bounce == 0 ? u.backdrop.xyz : studio(d, u, env, !matteBefore));
                break;
            }
            float3 p = o + d * h.t + h.n * u.params.z * 2e-4;
            float3 n = h.n;
            if (h.kind == 2) {
                float f = fade(p, u);
                colour += through * f * u.backdrop.xyz;
                if (f >= 0.999) break;
                through *= u.floorAlbedo.xyz * (1.0 - f);
                colour += through * envLight(p, n, u, env, cdf, accel, s);
                d = cosineDir(n, s);
                matteBefore = true;
            } else {
                float3 albedo = u.albedo.xyz;
                float metal = u.albedo.w, rough = u.params.x;
                float cosi = clamp(dot(-d, n), 0.0, 1.0);
                float F = 0.04 + 0.96 * pow(1.0 - cosi, 5.0);
                float pSpec = mix(F, 1.0, metal);
                if (rnd(s) < pSpec) {
                    float3 r = reflect(d, n);
                    float3 g = r + rough * rough * coneDir(r, 0.0, s) * 1.2;
                    d = dot(g, n) > 0 ? normalize(g) : r;
                    through *= mix(float3(1), albedo, metal);
                    // A broad sheen (clay, grey) is lit like a matte surface: aim at the
                    // softboxes rather than hoping to hit them, or they speckle.
                    matteBefore = rough >= 0.45;
                    if (matteBefore) colour += through * envLight(p, n, u, env, cdf, accel, s);
                } else {
                    through *= albedo;
                    colour += through * envLight(p, n, u, env, cdf, accel, s);
                    d = cosineDir(n, s);
                    matteBefore = true;
                }
            }
            o = p;
            if (bounce >= 3) {                       // Russian roulette
                float q = clamp(max(through.x, max(through.y, through.z)), 0.05, 1.0);
                if (rnd(s) > q) break;
                through /= q;
            }
        }
        return colour;
    }

    static float3 aces(float3 x) {
        return clamp((x * (2.51 * x + 0.03)) / (x * (2.43 * x + 0.59) + 0.14), 0.0, 1.0);
    }
    static float3 toSRGB(float3 c) {
        return select(1.055 * pow(c, 1.0 / 2.4) - 0.055, c * 12.92, c <= 0.0031308);
    }

    kernel void trace(texture2d<float, access::read_write> accum [[texture(0)]],
                      texture2d<float, access::write> out [[texture(1)]],
                      constant Uniforms &u [[buffer(0)]],
                      primitive_acceleration_structure accel [[buffer(1)]],
                      device const float4 *normals [[buffer(2)]],
                      texture2d<float> env [[texture(2)]],
                      device const float *cdf [[buffer(3)]],
                      uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= u.width || gid.y >= u.height) return;
        uint s = (gid.x * 1973u + gid.y * 9277u + u.frame * 26699u) | 1u;
        pcg(s);
        float aspect = float(u.width) / float(u.height);
        float3 sum = float3(0);
        for (uint i = 0; i < u.count; i++) {
            float2 j = float2(rnd(s), rnd(s));
            float x = (2.0 * (float(gid.x) + j.x) / float(u.width) - 1.0) * aspect * u.params.w;
            float y = (1.0 - 2.0 * (float(gid.y) + j.y) / float(u.height)) * u.params.w;
            float3 d = normalize(u.camForward.xyz + x * u.camRight.xyz + y * u.camUp.xyz);
            float3 c = radiance(u.camPos.xyz, d, accel, normals, u, env, cdf, s);
            sum += min(c, float3(20));               // tame fireflies
        }
        float4 prev = u.frame == 0 ? float4(0) : accum.read(gid);
        float4 total = prev + float4(sum, float(u.count));
        accum.write(total, gid);
        float3 avg = total.rgb / max(total.w, 1.0);
        out.write(float4(toSRGB(aces(avg)), 1.0), gid);
    }
    """
}
