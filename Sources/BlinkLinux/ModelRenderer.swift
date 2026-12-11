import Foundation
import BlinkModel
import CBlinkRender
#if canImport(simd)
import simd
#endif

/// A 3D model ready to render, set up exactly as STLViewer sets up its SceneKit scene:
/// centred over the origin, Z up turned to SceneKit's Y up, a camera at the distance that
/// fits it, the floor under it. Then the looks, the sheet, the dimensions and turntables.
final class ModelRenderer {
    let fileMesh: STLMesh
    private(set) var yUp: Bool
    private var mesh = STLMesh()
    private var unitScale: Float = 1
    private var size = SIMD3<Float>(1, 1, 1)
    private var centre = SIMD3<Float>(0, 0, 0)
    private var radius: Float = 1
    private var floorY: Float = 0
    private var homeDistance: Float = 1
    private let homeFOV: Float = 35
    private var scene: OpaquePointer?
    private var sceneUsesFile = false
    private var edgeSegments: [Float]?
    private static var envs: [STLLighting: OpaquePointer] = [:]

    // The choices, as STLStyle.
    var finish = STLFinish.grey
    var colour = SIMD3<Float>(0.85, 0.3, 0.2)
    var lightBackdrop = false
    var edges = false
    var lighting = STLLighting.studio
    var ortho = false
    var depthOfField = false
    var glossyFloor = false
    var section = STLSection.off
    var transparent = false
    var useFile: Bool

    init(_ mesh: STLMesh) {
        fileMesh = mesh
        yUp = mesh.yUp
        useFile = mesh.appearance != nil
        setUp()
    }

    deinit { if let scene { br_scene_free(scene) } }

    private func setUp() {
        if let scene { br_scene_free(scene) }
        scene = nil
        edgeSegments = nil
        var m = yUp ? fileMesh.yUpToZUp : fileMesh
        let (lo0, hi0) = m.bounds
        let diag = simd_length(hi0 - lo0)
        unitScale = diag > 0 && diag < 60 ? pow(10, ceil(log10(60 / diag))) : 1
        if unitScale != 1 { m.vertices = m.vertices.map { $0 * unitScale } }
        mesh = m
        let (lo, hi) = m.bounds
        size = hi - lo
        centre = (lo + hi) / 2
        floorY = -size.z / 2
        radius = max(simd_length(size) / 2, 0.001)
        homeDistance = radius / sin(homeFOV / 2 * .pi / 180) * 0.9
    }

    /// The file's point p in SceneKit's world: centred, then turned -90° about X (Z up to Y up).
    @inline(__always) private func world(_ p: SIMD3<Float>) -> SIMD3<Float> {
        let q = p - centre
        return SIMD3(q.x, q.z, -q.y)
    }

    private func buildScene() -> OpaquePointer? {
        if let scene, sceneUsesFile == useFile { return scene }
        if let scene { br_scene_free(scene) }
        let worldVerts = mesh.vertices.flatMap { v -> [Float] in let w = world(v); return [w.x, w.y, w.z] }
        let worldNormals = mesh.normals.flatMap { n -> [Float]? in
            n.count == mesh.vertices.count ? n.flatMap { [$0.x, $0.z, -$0.y] } : nil
        }
        let look = useFile ? mesh.appearance : nil
        let n = mesh.vertices.count
        var materials: [Float] = []
        var pictures: [(URL, Int)] = []
        if let look {
            func lin(_ x: Float) -> Float { x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4) }
            for m in look.materials {
                var t = -1
                if let url = m.texture {
                    if let k = pictures.first(where: { $0.0 == url }) { t = k.1 } else if pictures.count < 32 { t = pictures.count; pictures.append((url, t)) }
                }
                materials += [lin(m.colour.x), lin(m.colour.y), lin(m.colour.z), Float(t)]
            }
        }
        let triCount = n / 3
        var triMat = look?.triangleMaterial ?? []
        if look != nil, triMat.count < triCount { triMat += [UInt16](repeating: 0, count: triCount - triMat.count) }
        let uvs = look?.uvs.flatMap { $0.count == n ? $0.flatMap { [$0.x, $0.y] } : nil }
        let colours = look?.colours.flatMap { $0.count == n ? $0 : nil }
        let s: OpaquePointer? = worldVerts.withUnsafeBufferPointer { vb in
            func opt<T>(_ a: [T]?, _ body: (UnsafePointer<T>?) -> OpaquePointer?) -> OpaquePointer? {
                guard let a, !a.isEmpty else { return body(nil) }
                return a.withUnsafeBufferPointer { body($0.baseAddress) }
            }
            return opt(worldNormals) { nb in opt(look != nil ? triMat : nil) { tb in opt(materials) { mb in opt(uvs) { ub in opt(colours) { cb in
                var d = BRMeshDesc(verts: vb.baseAddress, triangles: Int32(triCount), cornerNormals: nb, triMaterial: tb,
                                   materials: mb, materialCount: Int32(materials.count / 4), uvs: ub, colours: cb)
                return br_scene_create(&d)
            } } } } }
        }
        guard let s else { return nil }
        for (url, _) in pictures.sorted(by: { $0.1 < $1.1 }) {
            var w: Int32 = 0, h: Int32 = 0, c: Int32 = 0
            if let px = stbi_load(url.path, &w, &h, &c, 4) {
                br_scene_add_picture(s, px, w, h)
                stbi_image_free(px)
            } else {
                var white: [UInt8] = [255, 255, 255, 255]
                br_scene_add_picture(s, &white, 1, 1)
            }
        }
        scene = s
        sceneUsesFile = useFile
        return s
    }

    private static func env(_ l: STLLighting) -> OpaquePointer? {
        if let e = envs[l] { return e }
        guard let url = Resources.url(l.file + ".hdr") else { return nil }
        var w: Int32 = 0, h: Int32 = 0, c: Int32 = 0
        guard let px = stbi_loadf(url.path, &w, &h, &c, 3) else { return nil }
        defer { stbi_image_free(px) }
        guard let e = br_env_create(px, w, h) else { return nil }
        envs[l] = e
        return e
    }

    // MARK: Options

    /// The command line's choices, as STLViewer.renderImage reads them.
    func apply(_ o: [String: String]) {
        if let m = o["material"]?.lowercased() {
            useFile = m == "file" && fileMesh.appearance != nil
            if let c = Self.colour(hex: m) { finish = .colour; colour = c }
            else if let f = STLFinish(rawValue: m == "color" ? "colour" : m == "anodized" ? "anodised" : m) { finish = f }
        }
        if let c = o["colour"], let col = Self.colour(hex: c) { colour = col }
        if let b = o["backdrop"]?.lowercased() { lightBackdrop = b == "light" || b == "white" }
        if let e = o["edges"] { edges = e == "1" }
        if let l = o["lighting"].flatMap({ STLLighting(rawValue: $0.lowercased()) }) { lighting = l }
        if let v = o["ortho"] { ortho = v == "1" }
        if let v = o["dof"] { depthOfField = v == "1" }
        if let v = o["floor"] { glossyFloor = v == "glossy" }
        if let v = o["section"].flatMap({ STLSection(rawValue: $0.lowercased()) }) { section = v }
        transparent = o["transparent"] == "1"
        if let up = o["up"]?.lowercased(), (up == "y") != yUp {
            yUp = up == "y"
            setUp()
        }
    }

    static func colour(hex: String) -> SIMD3<Float>? {
        var h = hex.trimmingCharacters(in: .whitespaces)
        if h.hasPrefix("#") { h.removeFirst() }
        guard h.count == 6, let v = UInt32(h, radix: 16) else { return nil }
        return SIMD3(Float((v >> 16) & 255) / 255, Float((v >> 8) & 255) / 255, Float(v & 255) / 255)
    }

    // MARK: Camera

    struct Camera {
        var position: SIMD3<Float>
        var right: SIMD3<Float>, up: SIMD3<Float>, forward: SIMD3<Float>
        var fovDegrees: Float
        var orthoHalfHeight: Float
    }

    /// Looking at the model from view v, turned `angle` degrees about the vertical.
    func camera(_ v: STLView, angle: Double, ortho: Bool) -> Camera {
        let pos = v.direction * homeDistance
        let f = simd_normalize(-pos)
        let upHint = v == .top ? SIMD3<Float>(0, 0, -1) : SIMD3<Float>(0, 1, 0)
        let r = simd_normalize(simd_cross(f, upHint))
        let u = simd_cross(r, f)
        let a = Float(angle * .pi / 180), c = cos(a), s = sin(a)
        func turn(_ p: SIMD3<Float>) -> SIMD3<Float> { SIMD3(c * p.x + s * p.z, p.y, -s * p.x + c * p.z) }
        return Camera(position: turn(pos), right: turn(r), up: turn(u), forward: turn(f), fovDegrees: homeFOV,
                      orthoHalfHeight: ortho ? radius * 1.15 : 0)
    }

    private func brCamera(_ c: Camera, _ w: Int, _ h: Int) -> BRCamera {
        var b = BRCamera()
        b.pos = (c.position.x, c.position.y, c.position.z)
        b.right = (c.right.x, c.right.y, c.right.z)
        b.up = (c.up.x, c.up.y, c.up.z)
        b.fwd = (c.forward.x, c.forward.y, c.forward.z)
        b.tanHalfFov = tan(c.fovDegrees / 2 * .pi / 180)
        b.orthoHalf = c.orthoHalfHeight
        b.width = Int32(w); b.height = Int32(h)
        return b
    }

    // MARK: Rendering

    /// SceneKit's Euler angles (pitch x, yaw y) to the direction a light shines (its -Z).
    private static func shine(_ pitch: Float, _ yaw: Float) -> SIMD3<Float> {
        let d = SIMD3<Float>(0, sin(pitch), -cos(pitch))                         // pitched about X
        return SIMD3(cos(yaw) * d.x + sin(yaw) * d.z, d.y, -sin(yaw) * d.x + cos(yaw) * d.z)   // then yawed about Y
    }

    private static func lin(_ x: Float) -> Float { x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4) }

    private func params(_ look: STLLook, camera c: Camera, samples: Int) -> BRParams {
        var p = BRParams()
        p.look = Int32(look.rawValue)
        let v = finish.values(colour: colour)
        let alb = SIMD3(Self.lin(v.srgb.x), Self.lin(v.srgb.y), Self.lin(v.srgb.z))
        var rough = v.roughness, metal = v.metalness, kind = v.kind
        if useFile { rough = 0.5; metal = 0; kind = .opaque }
        p.albedo = useFile ? (look == .photo ? (0.8, 0.8, 0.8) : (1, 1, 1)) : (alb.x, alb.y, alb.z)
        p.roughness = look == .photo ? max(rough, 0.02) : rough
        p.metalness = metal
        p.kind = Int32(kind.rawValue)
        p.useFile = useFile ? 1 : 0
        p.floorY = floorY
        p.radius = radius
        p.homeDistance = homeDistance
        p.lightBackdrop = lightBackdrop ? 1 : 0
        p.glossyFloor = glossyFloor ? 1 : 0
        p.transparent = transparent ? 1 : 0
        let plane = section.plane
        p.section = section == .off ? (0, 0, 0, 0) : (plane.x, plane.y, plane.z, 1)
        let bg = Self.lin(lightBackdrop ? 0.86 : 0.16)
        p.background = (bg, bg, bg)
        p.backdrop = lightBackdrop ? (0.68, 0.68, 0.68) : (0.032, 0.032, 0.032)
        p.floorAlbedo = lightBackdrop ? (0.8, 0.8, 0.8) : (0.06, 0.06, 0.06)
        p.aperture = c.orthoHalfHeight > 0 ? 0 : (depthOfField ? 1 : 0) * radius * 0.08
        p.focus = max(simd_dot(-c.position, c.forward), radius * 0.1)
        let l = lighting
        p.envRotation = look == .photo ? l.rotation * .pi / 180 : 0
        p.envBrightness = l.brightness
        p.envLift = look == .photo ? l.lift / 180 : 0
        p.envGain = l.lightGain
        let studio = look == .studio
        var lights: [(SIMD3<Float>, Float)] = []
        switch look {
        case .fast:
            // Follows the camera: Euler (-0.4, 0.5, 0) in the camera's frame.
            let d = Self.shine(-0.4, 0.5)
            let world = c.right * d.x + c.up * d.y - c.forward * d.z
            lights = [(world, 0.9)]
            p.ambient = 0.35
            p.specular = metal > 0 ? 0.8 : 0.35
            p.shininess = metal > 0 ? 0.6 : 0.3
        default:
            lights = [(Self.shine(-1.05, -0.6), studio ? 1.1 : 1.2)]
            if studio { lights += [(Self.shine(-0.35, 1.9), 0.3), (Self.shine(-0.25, 3.4), 0.7)] }
            p.keyShadow = 1
            p.shadowAlpha = studio ? 0.55 : 0.45
            p.shadowRadius = studio ? 3 : 10
            p.iblIntensity = l.brightness * (studio ? 0.22 : 0.3)
        }
        withUnsafeMutableBytes(of: &p.lights) { raw in
            let f = raw.bindMemory(to: Float.self)
            for (i, (d, intensity)) in lights.enumerated() { f[i * 4] = d.x; f[i * 4 + 1] = d.y; f[i * 4 + 2] = d.z; f[i * 4 + 3] = intensity }
        }
        p.lightCount = Int32(lights.count)
        p.samples = Int32(samples)
        p.seed = 1
        withUnsafeMutableBytes(of: &p.tune) { raw in
            let t = raw.bindMemory(to: Float.self)
            br_tune_defaults(t.baseAddress)
            Self.applyTune(t)
        }
        return p
    }

    /// BLINK_TUNE=name=value,name=value overrides the SceneKit-imitation constants.
    private static func applyTune(_ t: UnsafeMutableBufferPointer<Float>) {
        guard let spec = ProcessInfo.processInfo.environment["BLINK_TUNE"] else { return }
        for pair in spec.split(separator: ",") {
            let kv = pair.split(separator: "=")
            guard kv.count == 2, let v = Float(kv[1]) else { continue }
            for i in 0..<Int(BR_TUNE_COUNT) where String(cString: br_tune_name(Int32(i))) == kv[0] { t[i] = v }
        }
    }

    /// The camera of the last render, for drawing dimensions over it.
    private(set) var lastCamera: Camera?

    /// One picture of the model in `look` from view v, turned `angle` degrees.
    func render(look: STLLook, view v: STLView, angle: Double, width: Int, height: Int,
                samples: Int, denoise: Bool, seconds: Double) -> Canvas? {
        guard let s = buildScene() else { return nil }
        Trace.mark("scene (BVH)")
        let cam = camera(v, angle: angle, ortho: ortho)
        lastCamera = cam
        let bc = brCamera(cam, width, height)
        let wantLighting = Self.env(lighting) ?? Self.env(.studio)
        guard let env = wantLighting else {
            FileHandle.standardError.write(Data("blink render: can't find the lighting panoramas (\(lighting.file).hdr)\n".utf8))
            return nil
        }
        Trace.mark("lighting")
        let rows = 4, chunks = (height + rows - 1) / rows
        if look == .photo {
            var p = params(.photo, camera: cam, samples: 1)
            return trace(s, env, &p, bc, total: samples, denoise: denoise, seconds: seconds)
        }
        var p = params(look, camera: cam, samples: look == .studio ? 8 : 4)
        var rgba = [Float](repeating: 0, count: width * height * 4)
        var depth = [Float](repeating: 1e30, count: width * height)
        rgba.withUnsafeMutableBufferPointer { rb in
            depth.withUnsafeMutableBufferPointer { db in
                let r = rb.baseAddress!, d = db.baseAddress!
                withUnsafePointer(to: &p) { pp in
                    withUnsafePointer(to: bc) { cp in
                        DispatchQueue.concurrentPerform(iterations: chunks) { i in
                            let y0 = i * rows, y1 = min(height, y0 + rows)
                            br_shade_rows(s, env, pp, cp, Int32(y0), Int32(y1), r, d)
                        }
                    }
                }
            }
        }
        Trace.mark("shading")
        if edges, look != .photo { drawEdges(&rgba, depth, bc) }
        var out = [UInt8](repeating: 0, count: width * height * 4)
        br_to_srgb8(rgba, &out, Int32(width * height))
        return Canvas(width: width, height: height, pixels: out)
    }

    private func drawEdges(_ rgba: inout [Float], _ depth: [Float], _ bc: BRCamera) {
        if edgeSegments == nil {
            edgeSegments = mesh.sharpEdges(nudge: radius * 0.0015).flatMap { v -> [Float] in let w = world(v); return [w.x, w.y, w.z] }
        }
        guard let seg = edgeSegments, !seg.isEmpty else { return }
        let ink = finish == .rubber && !useFile ? Self.lin(0.75) : Self.lin(0.08)
        var colour: [Float] = [ink, ink, ink, 0.85]
        var cut: [Float] = section == .off ? [0, 0, 0, 0] : [section.plane.x, section.plane.y, section.plane.z, 1]
        var cam = bc
        rgba.withUnsafeMutableBufferPointer { rb in
            br_draw_lines(rb.baseAddress, depth, &cam, seg, Int32(seg.count / 6), &colour, &cut, radius * 0.01,
                          max(1, Float(bc.height) / 1200) * (Self.tune("edgewidth") ?? 1))
        }
    }

    private static func tune(_ name: String) -> Float? {
        guard let spec = ProcessInfo.processInfo.environment["BLINK_TUNE"] else { return nil }
        for pair in spec.split(separator: ",") {
            let kv = pair.split(separator: "=")
            if kv.count == 2, kv[0] == name { return Float(kv[1]) }
        }
        return nil
    }

    /// The Photo look: samples added in batches over all cores until `total` or `seconds`,
    /// then the edge-aware denoiser (when the samples are few) and tone mapping.
    private func trace(_ s: OpaquePointer, _ env: OpaquePointer, _ p: inout BRParams, _ bc: BRCamera,
                       total: Int, denoise: Bool, seconds: Double) -> Canvas {
        let w = Int(bc.width), h = Int(bc.height), n = w * h * 4
        var accum = [Float](repeating: 0, count: n), gbuf = [Float](repeating: 0, count: n), albedo = [Float](repeating: 0, count: n)
        var work0 = [Float](repeating: 0, count: n), work1 = [Float](repeating: 0, count: n)
        var out = [UInt8](repeating: 0, count: n)
        let rows = 2, chunks = (h + rows - 1) / rows
        let start = Date()
        var frames = 0
        let perBatch = max(1, min(16, 1_000_000 * 4 / max(w * h, 1)))
        var cam = bc
        accum.withUnsafeMutableBufferPointer { ab in gbuf.withUnsafeMutableBufferPointer { gb in albedo.withUnsafeMutableBufferPointer { lb in
            let a = ab.baseAddress!, g = gb.baseAddress!, l = lb.baseAddress!
            while frames < total {
                let count = min(perBatch, total - frames)
                let f = UInt32(frames)
                withUnsafePointer(to: &p) { pp in withUnsafePointer(to: &cam) { cp in
                    DispatchQueue.concurrentPerform(iterations: chunks) { i in
                        let y0 = i * rows, y1 = min(h, y0 + rows)
                        br_trace_rows(s, env, pp, cp, Int32(y0), Int32(y1), f, Int32(count), a, g, l)
                    }
                } }
                frames += count
                if Date().timeIntervalSince(start) > seconds { break }
            }
        } } }
        let strength: Float = denoise ? min(1, 48 / Float(frames)) : 0
        let fr = UInt32(frames)
        work0.withUnsafeMutableBufferPointer { w0 in work1.withUnsafeMutableBufferPointer { w1 in
            let bufs = [w0.baseAddress!, w1.baseAddress!]
            DispatchQueue.concurrentPerform(iterations: chunks) { i in
                br_resolve_rows(accum, bufs[0], Int32(w), Int32(i * rows), Int32(min(h, i * rows + rows)), fr)
            }
            var src = 0
            if strength > 0.01 {
                for pass in 0..<5 {
                    let from = bufs[src], to = bufs[1 - src]
                    DispatchQueue.concurrentPerform(iterations: chunks) { i in
                        br_atrous_rows(from, to, gbuf, albedo, Int32(w), Int32(h), Int32(1 << pass), Int32(i * rows), Int32(min(h, i * rows + rows)))
                    }
                    src = 1 - src
                }
            }
            let den = bufs[src]
            out.withUnsafeMutableBufferPointer { ob in
                let o = ob.baseAddress!
                DispatchQueue.concurrentPerform(iterations: chunks) { i in
                    br_finish_rows(accum, den, o, Int32(w), Int32(i * rows), Int32(min(h, i * rows + rows)), fr, strength, p.transparent)
                }
            }
        } }
        if ProcessInfo.processInfo.environment["BLINK_VERBOSE"] != nil {
            FileHandle.standardError.write(Data(String(format: "blink render: %d samples in %.1f s\n", frames, Date().timeIntervalSince(start)).utf8))
        }
        return Canvas(width: w, height: h, pixels: out)
    }

    // MARK: Dimensions and the four-view sheet

    private func project(_ p: SIMD3<Float>, _ c: Camera, _ w: Double, _ h: Double) -> (Double, Double)? {
        let rel = p - c.position
        let aspect = Float(w / h)
        var x: Float, y: Float
        if c.orthoHalfHeight > 0 {
            x = simd_dot(rel, c.right) / (c.orthoHalfHeight * aspect)
            y = simd_dot(rel, c.up) / c.orthoHalfHeight
        } else {
            let z = simd_dot(rel, c.forward)
            guard z > 0 else { return nil }
            let t = tan(c.fovDegrees / 2 * .pi / 180)
            x = simd_dot(rel, c.right) / z / (t * aspect)
            y = simd_dot(rel, c.up) / z / t
        }
        return (Double(x + 1) / 2 * w, Double(1 - y) / 2 * h)
    }

    private func mm(_ v: Float) -> String {
        let digits = v < 10 ? 1 : 0
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.maximumFractionDigits = digits
        f.minimumFractionDigits = 0
        f.locale = Locale(identifier: "en_US")
        return (f.string(from: NSNumber(value: v)) ?? "\(v)") + " mm"
    }

    /// Width, depth and height as dimension lines along the bottom edges of the model's box
    /// nearest the camera, and a vertical one at the side (as STLViewer.drawDimensions).
    func drawDimensions(on img: Canvas) {
        guard let c = lastCamera else { return }
        let W = Double(img.width), H = Double(img.height)
        let hx = size.x / 2, hy = size.z / 2, hz = size.y / 2
        let sx: Float = c.position.x >= 0 ? 1 : -1, sz: Float = c.position.z >= 0 ? 1 : -1
        let corner = SIMD3(sx * hx, -hy, sz * hz)
        let alongX = SIMD3(-sx * hx, -hy, sz * hz)
        let alongZ = SIMD3(sx * hx, -hy, -sz * hz)
        let top = SIMD3(sx * hx, hy, sz * hz)
        let scale = max(W, H) / 1200
        let inkV: Float = lightBackdrop || transparent ? 0.12 : 0.93
        let ink = (inkV, inkV, inkV)
        let fontSize = 26 * scale
        let centre = project(.zero, c, W, H) ?? (W / 2, H / 2)
        func dimension(_ a3: SIMD3<Float>, _ b3: SIMD3<Float>, _ label: String) {
            guard let a = project(a3, c, W, H), let b = project(b3, c, W, H) else { return }
            let len = hypot(b.0 - a.0, b.1 - a.1)
            guard len > 20 * scale else { return }
            let mid = ((a.0 + b.0) / 2, (a.1 + b.1) / 2)
            var nx = -(b.1 - a.1) / len, ny = (b.0 - a.0) / len
            if (mid.0 - centre.0) * nx + (mid.1 - centre.1) * ny < 0 { nx = -nx; ny = -ny }
            let off = 28 * scale
            let a2 = (a.0 + nx * off, a.1 + ny * off), b2 = (b.0 + nx * off, b.1 + ny * off)
            for (p, q) in [(a, a2), (b, b2)] {
                img.line((p.0 + nx * 6 * scale, p.1 + ny * 6 * scale), (q.0 + nx * 8 * scale, q.1 + ny * 8 * scale), width: 2 * scale, ink)
            }
            img.line(a2, b2, width: 2 * scale, ink)
            let ux = (b2.0 - a2.0) / len, uy = (b2.1 - a2.1) / len, ah = 12 * scale
            for (tip, dir) in [(a2, 1.0), (b2, -1.0)] {
                img.fill([tip,
                          (tip.0 + dir * ux * ah - uy * ah * 0.4, tip.1 + dir * uy * ah + ux * ah * 0.4),
                          (tip.0 + dir * ux * ah + uy * ah * 0.4, tip.1 + dir * uy * ah - ux * ah * 0.4)], ink)
            }
            let ts = img.measure(label, size: fontSize)
            let clear = abs(nx) * ts.0 / 2 + abs(ny) * ts.1 / 2 + 10 * scale
            let tp = (mid.0 + nx * (off + clear), mid.1 + ny * (off + clear))
            img.text(label, x: tp.0 - ts.0 / 2, y: tp.1 - ts.1 / 2, size: fontSize, ink)
        }
        dimension(corner, alongX, mm(size.x / unitScale))
        dimension(corner, alongZ, mm(size.y / unitScale))
        let other = SIMD3(-sx * hx, -hy, sz * hz)
        if let pc = project(corner, c, W, H), let po = project(other, c, W, H), abs(po.0 - centre.0) > abs(pc.0 - centre.0) {
            dimension(other, SIMD3(-sx * hx, hy, sz * hz), mm(size.z / unitScale))
        } else {
            dimension(corner, top, mm(size.z / unitScale))
        }
    }

    /// Front, top, right and three-quarter views on one sheet, flat views orthographic,
    /// each with its dimensions, plus the overall size (as STLViewer.renderSheet).
    func renderSheet(look: STLLook, width: Int, height: Int, samples: Int, denoise: Bool, seconds: Double) -> Canvas? {
        let cellW = width / 2, cellH = (height - height / 14) / 2
        let titleH = height - cellH * 2
        let savedOrtho = ortho, savedTransparent = transparent
        var cells: [(STLView, Canvas?)] = []
        for v in [STLView.front, .top, .right, .threeQuarter] {
            ortho = v != .threeQuarter
            transparent = savedTransparent || v != .threeQuarter
            let img = render(look: look, view: v, angle: 0, width: cellW, height: cellH, samples: samples, denoise: denoise, seconds: seconds)
            if let img { drawDimensions(on: img) }
            transparent = savedTransparent
            cells.append((v, img))
        }
        ortho = savedOrtho
        let W = cellW * 2, H = cellH * 2 + titleH
        let bgV: Float = lightBackdrop ? 0.86 : 0.16
        let sheet = Canvas(width: W, height: H, fill: transparent ? (0, 0, 0, 0) : (bgV, bgV, bgV, 1))
        // Cells sit below the title band (the Mac draws with y up, title at the top).
        for (i, (_, img)) in cells.enumerated() {
            guard let img else { continue }
            sheet.draw(img, x: (i % 2) * cellW, y: titleH + (i / 2) * cellH)
        }
        let scale = Double(max(W, H)) / 1600
        let inkV: Float = lightBackdrop || transparent ? 0.15 : 0.9
        let ink = (inkV, inkV, inkV)
        sheet.line((Double(cellW), Double(titleH)), (Double(cellW), Double(H)), width: 1.5 * scale, ink, alpha: 0.25)
        sheet.line((0, Double(titleH + cellH)), (Double(W), Double(titleH + cellH)), width: 1.5 * scale, ink, alpha: 0.25)
        let labelSize = 24 * scale
        for (i, (v, _)) in cells.enumerated() {
            // The Mac puts the label's baseline box 40 * scale below the cell's top.
            let x = Double((i % 2) * cellW) + 16 * scale
            let cellTop = Double(titleH + (i / 2) * cellH)
            let lh = sheet.measure(v.title, size: labelSize).1
            sheet.text(v.title, x: x, y: cellTop + 40 * scale - lh, size: labelSize, ink)
        }
        let real = size / unitScale
        let title = "\(mm(real.x).dropLast(3)) × \(mm(real.y).dropLast(3)) × \(mm(real.z))   (width × depth × height)"
        let tSize = 26 * scale
        let ts = sheet.measure(title, size: tSize)
        sheet.text(title, x: (Double(W) - ts.0) / 2, y: (Double(titleH) - ts.1) / 2, size: tSize, ink)
        return sheet
    }
}
