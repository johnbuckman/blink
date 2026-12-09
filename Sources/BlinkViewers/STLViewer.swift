import AppKit
import SceneKit
import MetalKit
import BlinkShared

// MARK: STL

/// Triangles from an STL file, binary or ASCII, in the file's units (normally mm).
struct STLMesh {
    var vertices: [SIMD3<Float>] = []      // three per triangle
    var name = ""

    var triangleCount: Int { vertices.count / 3 }

    var bounds: (min: SIMD3<Float>, max: SIMD3<Float>) {
        guard var lo = vertices.first else { return (.zero, .zero) }
        var hi = lo
        for v in vertices { lo = simd_min(lo, v); hi = simd_max(hi, v) }
        return (lo, hi)
    }

    static func read(_ url: URL) -> STLMesh? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count >= 15 else { return nil }
        // Binary: 80-byte header, a triangle count, then 50 bytes per triangle. Some binary
        // files start "solid" too, so the size decides.
        if data.count >= 84 {
            let count = data.withUnsafeBytes { Int($0.loadUnaligned(fromByteOffset: 80, as: UInt32.self).littleEndian) }
            if 84 + count * 50 == data.count { return binary(data, count: count) }
        }
        return ascii(data)
    }

    private static func binary(_ data: Data, count: Int) -> STLMesh {
        var mesh = STLMesh()
        mesh.vertices.reserveCapacity(count * 3)
        data.withUnsafeBytes { raw in
            for t in 0..<count {
                let base = 84 + t * 50 + 12          // skip the stored normal
                for k in 0..<3 {
                    let o = base + k * 12
                    mesh.vertices.append(SIMD3(
                        Float(bitPattern: raw.loadUnaligned(fromByteOffset: o, as: UInt32.self).littleEndian),
                        Float(bitPattern: raw.loadUnaligned(fromByteOffset: o + 4, as: UInt32.self).littleEndian),
                        Float(bitPattern: raw.loadUnaligned(fromByteOffset: o + 8, as: UInt32.self).littleEndian)))
                }
            }
        }
        let header = String(decoding: data.prefix(80), as: UTF8.self)
        mesh.name = header.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
        return mesh
    }

    private static func ascii(_ data: Data) -> STLMesh? {
        var mesh = STLMesh()
        let text = String(decoding: data, as: UTF8.self)
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard let first = parts.first else { continue }
            if first == "vertex", parts.count >= 4,
               let x = Float(parts[1]), let y = Float(parts[2]), let z = Float(parts[3]) {
                mesh.vertices.append(SIMD3(x, y, z))
            } else if first == "solid", mesh.name.isEmpty {
                mesh.name = parts.dropFirst().joined(separator: " ")
            }
        }
        mesh.vertices.removeLast(mesh.vertices.count % 3)
        return mesh.vertices.isEmpty ? nil : mesh
    }

    /// SceneKit geometry with flat shading: each triangle's normal worked out from its
    /// corners (the stored normals are often zero or wrong).
    func geometry() -> SCNGeometry {
        var normals = [SIMD3<Float>]()
        normals.reserveCapacity(vertices.count)
        for t in 0..<triangleCount {
            let a = vertices[t * 3], b = vertices[t * 3 + 1], c = vertices[t * 3 + 2]
            var n = simd_cross(b - a, c - a)
            let len = simd_length(n)
            n = len > 0 ? n / len : SIMD3(0, 0, 1)
            normals += [n, n, n]
        }
        func source(_ v: [SIMD3<Float>], _ semantic: SCNGeometrySource.Semantic) -> SCNGeometrySource {
            let data = v.withUnsafeBufferPointer { buf in
                Data(bytes: buf.baseAddress!, count: buf.count * MemoryLayout<SIMD3<Float>>.stride)
            }
            return SCNGeometrySource(data: data, semantic: semantic, vectorCount: v.count, usesFloatComponents: true,
                                     componentsPerVector: 3, bytesPerComponent: 4, dataOffset: 0,
                                     dataStride: MemoryLayout<SIMD3<Float>>.stride)
        }
        let indices = (0..<UInt32(vertices.count)).map { $0 }
        let element = SCNGeometryElement(indices: indices, primitiveType: .triangles)
        return SCNGeometry(sources: [source(vertices, .vertex), source(normals, .normal)], elements: [element])
    }
}

// MARK: Edges

extension STLMesh {
    /// Sharp edges (faces meeting at more than `degrees`) and open edges, as line segments:
    /// two points each, nudged a hair outwards so they draw on top of the faces.
    func sharpEdges(degrees: Float = 30, nudge: Float) -> [SIMD3<Float>] {
        let (lo, hi) = bounds
        let grid = max(simd_length(hi - lo) * 1e-5, 1e-6)
        func key(_ v: SIMD3<Float>) -> SIMD3<Int32> { SIMD3(Int32((v.x / grid).rounded()), Int32((v.y / grid).rounded()), Int32((v.z / grid).rounded())) }
        struct EdgeKey: Hashable { let a: SIMD3<Int32>, b: SIMD3<Int32> }
        var edges: [EdgeKey: (p: SIMD3<Float>, q: SIMD3<Float>, n1: SIMD3<Float>, n2: SIMD3<Float>?, count: Int)] = [:]
        for t in 0..<triangleCount {
            let v = [vertices[t * 3], vertices[t * 3 + 1], vertices[t * 3 + 2]]
            var n = simd_cross(v[1] - v[0], v[2] - v[0])
            let len = simd_length(n)
            guard len > 0 else { continue }
            n /= len
            for k in 0..<3 {
                let p = v[k], q = v[(k + 1) % 3]
                var ka = key(p), kb = key(q)
                if (ka.x, ka.y, ka.z) > (kb.x, kb.y, kb.z) { swap(&ka, &kb) }
                let ek = EdgeKey(a: ka, b: kb)
                if var e = edges[ek] {
                    if e.n2 == nil { e.n2 = n }
                    e.count += 1
                    edges[ek] = e
                } else {
                    edges[ek] = (p, q, n, nil, 1)
                }
            }
        }
        let limit = cos(degrees * .pi / 180)
        var out: [SIMD3<Float>] = []
        for e in edges.values {
            let sharp: Bool
            var push = e.n1
            if let n2 = e.n2, e.count == 2 {
                sharp = simd_dot(e.n1, n2) < limit
                let sum = e.n1 + n2
                push = simd_length(sum) > 1e-4 ? simd_normalize(sum) : e.n1
            } else {
                sharp = true                      // open edge, or more than two faces
            }
            if sharp { out += [e.p + push * nudge, e.q + push * nudge] }
        }
        return out
    }
}

// MARK: Looks and options

/// How an STL model is lit and drawn.
enum STLLook: Int, CaseIterable {
    /// Plain shading, no shadows: instant on any model.
    case fast
    /// Physically based material, image-based light, a soft shadow on the floor and
    /// ambient occlusion, so creases and holes read.
    case shaded
    /// Shaded, plus key, fill and rim lights, crisper shadows and extra anti-aliasing.
    case studio
    /// Ray traced (STLPathTracer): soft shadows, bounced light, reflections. Sharpens
    /// over a second or two each time the model stops moving.
    case photo

    var title: String { ["Fast", "Shaded", "Studio", "Photo"][rawValue] }

    init?(name: String) {
        guard let l = Self.allCases.first(where: { $0.title.lowercased() == name.lowercased() }) else { return nil }
        self = l
    }

    static var saved: STLLook {
        get { STLLook(rawValue: UserDefaults.standard.integer(forKey: "STLLook")) ?? .fast }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "STLLook") }
    }
}

/// What the model looks made of.
enum STLFinish: String, CaseIterable {
    case grey, clay, plastic, metal, colour

    var title: String {
        switch self {
        case .grey: "Grey"
        case .clay: "Clay"
        case .plastic: "White plastic"
        case .metal: "Metal"
        case .colour: "Colour…"
        }
    }

    /// sRGB colour, roughness, metalness.
    func material(colour: NSColor) -> (NSColor, Float, Float) {
        switch self {
        case .grey: (NSColor(srgbRed: 0.62, green: 0.64, blue: 0.68, alpha: 1), 0.5, 0)
        case .clay: (NSColor(srgbRed: 0.80, green: 0.73, blue: 0.66, alpha: 1), 0.9, 0)
        case .plastic: (NSColor(srgbRed: 0.86, green: 0.86, blue: 0.85, alpha: 1), 0.3, 0)
        case .metal: (NSColor(srgbRed: 0.86, green: 0.87, blue: 0.89, alpha: 1), 0.28, 1)
        case .colour: (colour, 0.4, 0)
        }
    }
}

/// The finish, backdrop and edge lines, remembered between windows.
struct STLStyle {
    var finish = STLFinish.grey
    var colour = NSColor(srgbRed: 0.85, green: 0.3, blue: 0.2, alpha: 1)
    var lightBackdrop = false
    var edges = false

    static var saved: STLStyle {
        get {
            let d = UserDefaults.standard
            var s = STLStyle()
            s.finish = STLFinish(rawValue: d.string(forKey: "STLFinish") ?? "") ?? .grey
            if let hex = d.string(forKey: "STLColour"), let c = Self.colour(hex: hex) { s.colour = c }
            s.lightBackdrop = d.string(forKey: "STLBackdrop") == "light"
            s.edges = d.bool(forKey: "STLEdges")
            return s
        }
        set {
            let d = UserDefaults.standard
            d.set(newValue.finish.rawValue, forKey: "STLFinish")
            d.set(Self.hex(newValue.colour), forKey: "STLColour")
            d.set(newValue.lightBackdrop ? "light" : "dark", forKey: "STLBackdrop")
            d.set(newValue.edges, forKey: "STLEdges")
        }
    }

    static func colour(hex: String) -> NSColor? {
        var h = hex.trimmingCharacters(in: .whitespaces)
        if h.hasPrefix("#") { h.removeFirst() }
        guard h.count == 6, let v = UInt32(h, radix: 16) else { return nil }
        return NSColor(srgbRed: CGFloat((v >> 16) & 255) / 255, green: CGFloat((v >> 8) & 255) / 255,
                       blue: CGFloat(v & 255) / 255, alpha: 1)
    }

    static func hex(_ c: NSColor) -> String {
        let s = c.usingColorSpace(.sRGB) ?? c
        return String(format: "#%02X%02X%02X", Int(s.redComponent * 255), Int(s.greenComponent * 255), Int(s.blueComponent * 255))
    }

    var background: NSColor { lightBackdrop ? NSColor(white: 0.86, alpha: 1) : NSColor(white: 0.16, alpha: 1) }
}

/// The ray-traced picture, drawn over the SceneKit view. Clicks and drags go through to
/// SceneKit, which still moves the camera.
private final class PhotoView: MTKView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// An STL model to turn around: drag to rotate, scroll or pinch to zoom, ⌥-drag (or
/// two-finger drag) to move it. Fit (⌘0) puts it back to the opening view. Z is up, as
/// in slicers and CAD. The controls at the bottom right pick the finish, the backdrop,
/// edge lines and how it's lit (all remembered).
@objc(BlinkSTLViewer) final class STLViewer: NSObject, BlinkPlugin, MTKViewDelegate {
    private let container = NSView()
    private let scnView = SCNView()
    private let info = NSTextField(labelWithString: "")
    private let lookControl = NSSegmentedControl(labels: STLLook.allCases.map(\.title), trackingMode: .selectOne,
                                                 target: nil, action: nil)
    private let finishPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let backdropPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let edgesBox = NSButton(checkboxWithTitle: "Edges", target: nil, action: nil)
    private var photoView: PhotoView?
    private let scene = SCNScene()
    private let cameraNode = SCNNode()
    private let material = SCNMaterial()
    private var modelNode: SCNNode?
    private var edgeNode: SCNNode?
    private var mesh: STLMesh?
    /// Lights and floor added for the current look, removed when it changes.
    private var lookNodes: [SCNNode] = []
    private var homeTransform = SCNMatrix4Identity
    private var homeFOV: CGFloat = 35
    private var homeDistance: CGFloat = 1
    private var radius: CGFloat = 1
    private var floorY: CGFloat = 0
    private(set) var look = STLLook.fast
    private var style = STLStyle.saved
    private var tracer: STLPathTracer?
    private var tracerFailed = false
    private var lastCamera: STLPathTracer.Camera?
    private var lastDrawable = CGSize.zero

    var view: NSView { container }
    var preferredSize: NSSize { NSSize(width: 1000, height: 750) }
    var supportsZoom: Bool { true }

    required init(url: URL) {
        super.init()
        scnView.scene = scene
        scnView.allowsCameraControl = true
        scnView.defaultCameraController.interactionMode = .orbitTurntable
        scnView.defaultCameraController.inertiaEnabled = true
        scnView.backgroundColor = style.background

        guard let mesh = STLMesh.read(url) else {
            info.stringValue = "Not an STL file Blink can read"
            layout()
            return
        }
        self.mesh = mesh
        let (lo, hi) = mesh.bounds
        let size = hi - lo
        let centre = (lo + hi) / 2

        material.isDoubleSided = true          // open or inside-out meshes still show
        let geometry = mesh.geometry()
        geometry.materials = [material]

        // Centred on the origin, Z up turned to SceneKit's Y up.
        let model = SCNNode(geometry: geometry)
        model.position = SCNVector3(-CGFloat(centre.x), -CGFloat(centre.y), -CGFloat(centre.z))
        model.castsShadow = true
        let upright = SCNNode()
        upright.eulerAngles.x = -.pi / 2
        upright.addChildNode(model)
        scene.rootNode.addChildNode(upright)
        modelNode = model
        floorY = -CGFloat(size.z) / 2

        // A three-quarter view from the front, above, at a distance that fits the whole model.
        radius = max(CGFloat(simd_length(size)) / 2, 0.001)
        let camera = SCNCamera()
        camera.fieldOfView = homeFOV
        camera.zNear = Double(radius) / 100
        camera.zFar = Double(radius) * 100
        cameraNode.camera = camera
        homeDistance = radius / sin(homeFOV / 2 * .pi / 180) * 0.9
        let dir = simd_normalize(SIMD3<Float>(0.55, 0.45, 0.70))
        cameraNode.position = SCNVector3(CGFloat(dir.x) * homeDistance, CGFloat(dir.y) * homeDistance, CGFloat(dir.z) * homeDistance)
        cameraNode.look(at: SCNVector3Zero)
        scene.rootNode.addChildNode(cameraNode)
        scnView.pointOfView = cameraNode
        homeTransform = cameraNode.transform

        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.maximumFractionDigits = 1
        f.minimumFractionDigits = 0
        func n(_ v: Float) -> String { f.string(from: NSNumber(value: v)) ?? "\(v)" }
        info.stringValue = "\(n(size.x)) × \(n(size.y)) × \(n(size.z)) mm"
        layout()
        apply(STLLook.saved)
    }

    // MARK: Looks

    /// The material as linear colour, for the path tracer.
    private var tracerMaterial: STLMaterial {
        let (c, rough, metal) = style.finish.material(colour: style.colour)
        let s = c.usingColorSpace(.sRGB) ?? c
        func lin(_ v: CGFloat) -> Float { let x = Float(v); return x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4) }
        return STLMaterial(albedo: SIMD3(lin(s.redComponent), lin(s.greenComponent), lin(s.blueComponent)),
                           roughness: rough, metalness: metal)
    }

    private var tracerScene: STLPathTracer.Scene {
        STLPathTracer.Scene(material: tracerMaterial, floorY: Float(floorY), radius: Float(radius),
                            backdrop: style.lightBackdrop ? SIMD3(repeating: 0.68) : SIMD3(repeating: 0.032),
                            floorAlbedo: style.lightBackdrop ? SIMD3(repeating: 0.8) : SIMD3(repeating: 0.06),
                            lightBackdrop: style.lightBackdrop)
    }

    /// Builds the path tracer the first time the Photo look is used.
    private func makeTracer() -> STLPathTracer? {
        if let tracer { tracer.scene = tracerScene; return tracer }
        guard !tracerFailed, let mesh, let modelNode else { return nil }
        let m = modelNode.simdWorldTransform
        let world = mesh.vertices.map { v -> SIMD3<Float> in
            let p = m * SIMD4(v, 1)
            return SIMD3(p.x, p.y, p.z)
        }
        tracer = STLPathTracer(worldVertices: world, scene: tracerScene)
        tracerFailed = tracer == nil
        return tracer
    }

    func apply(_ newLook: STLLook) {
        look = newLook
        lookControl.selectedSegment = newLook.rawValue
        for n in lookNodes { n.removeFromParentNode() }
        lookNodes = []
        guard let camera = cameraNode.camera else { return }
        let (colour, rough, metal) = style.finish.material(colour: style.colour)
        scnView.backgroundColor = style.background
        scene.fogColor = style.background
        scene.fogStartDistance = 0
        scene.fogEndDistance = 0

        func light(_ type: SCNLight.LightType, _ intensity: CGFloat, euler: SCNVector3 = SCNVector3Zero,
                   parent: SCNNode? = nil) -> SCNNode {
            let node = SCNNode()
            node.light = SCNLight()
            node.light!.type = type
            node.light!.intensity = intensity
            node.eulerAngles = euler
            (parent ?? scene.rootNode).addChildNode(node)
            lookNodes.append(node)
            return node
        }

        switch newLook {
        case .fast:
            material.lightingModel = .blinn
            material.diffuse.contents = colour
            material.specular.contents = NSColor(white: metal > 0 ? 0.8 : 0.35, alpha: 1)
            material.shininess = metal > 0 ? 0.6 : 0.3
            material.roughness.contents = nil
            material.metalness.contents = nil
            scene.lightingEnvironment.contents = nil
            camera.screenSpaceAmbientOcclusionIntensity = 0
            camera.wantsHDR = false
            scnView.antialiasingMode = .multisampling4X
            scnView.isJitteringEnabled = false
            _ = light(.ambient, 350)
            _ = light(.directional, 900, euler: SCNVector3(-0.4, 0.5, 0), parent: cameraNode)   // follows the camera

        case .shaded, .studio, .photo:
            // Photo shows Shaded underneath while the model moves.
            let studio = newLook == .studio
            material.lightingModel = .physicallyBased
            material.diffuse.contents = colour
            material.roughness.contents = NSNumber(value: rough)
            material.metalness.contents = NSNumber(value: metal)
            // The real studio panorama (Poly Haven).
            if let hdr = STLStudio.url {
                scene.lightingEnvironment.contents = hdr
                scene.lightingEnvironment.contentsTransform = SCNMatrix4Identity
                scene.lightingEnvironment.intensity = studio ? 0.22 : 0.3     // it's far brighter than the generated one
            } else {
                scene.lightingEnvironment.contents = Self.studioEnvironment
                scene.lightingEnvironment.contentsTransform = SCNMatrix4Identity
                scene.lightingEnvironment.intensity = studio ? 0.55 : 0.9
            }
            camera.wantsHDR = true
            camera.wantsExposureAdaptation = false   // or a light backdrop goes pure white
            camera.exposureOffset = 0
            camera.screenSpaceAmbientOcclusionIntensity = 1.2
            camera.screenSpaceAmbientOcclusionRadius = radius * 0.08
            camera.screenSpaceAmbientOcclusionBias = radius * 0.002
            camera.screenSpaceAmbientOcclusionDepthThreshold = radius * 0.05
            camera.screenSpaceAmbientOcclusionNormalThreshold = 0.3
            scnView.antialiasingMode = studio ? .multisampling8X : .multisampling4X
            scnView.isJitteringEnabled = studio     // supersampled once the model stops moving

            // The key light stays put above the model, so its shadow sits on the floor.
            let key = light(.directional, studio ? 1100 : 1200, euler: SCNVector3(-1.05, -0.6, 0))
            key.light!.castsShadow = true
            key.light!.shadowMode = .deferred
            key.light!.shadowColor = NSColor(white: 0, alpha: studio ? 0.55 : 0.45)
            key.light!.shadowRadius = studio ? 3 : 10
            key.light!.shadowSampleCount = studio ? 32 : 16
            key.light!.shadowMapSize = CGSize(width: 4096, height: 4096)
            key.light!.automaticallyAdjustsShadowProjection = true
            key.light!.maximumShadowDistance = radius * 8
            if studio {
                _ = light(.directional, 300, euler: SCNVector3(-0.35, 1.9, 0))      // fill, from the other side
                _ = light(.directional, 700, euler: SCNVector3(-0.25, 3.4, 0))      // rim, from behind
            }

            let floor = SCNFloor()
            floor.reflectivity = 0
            let floorMaterial = SCNMaterial()
            if style.lightBackdrop {
                // A pale studio floor that melts into the backdrop: no horizon line.
                floorMaterial.lightingModel = .physicallyBased
                floorMaterial.diffuse.contents = NSColor(white: 0.66, alpha: 1)
                floorMaterial.roughness.contents = 1
                scene.fogStartDistance = homeDistance + radius * 1.5
                scene.fogEndDistance = homeDistance + radius * 7
            } else {
                floorMaterial.lightingModel = .shadowOnly      // just the shadow, on the dark background
            }
            floor.materials = [floorMaterial]
            let floorNode = SCNNode(geometry: floor)
            floorNode.position = SCNVector3(0, floorY - radius * 0.002, 0)
            scene.rootNode.addChildNode(floorNode)
            lookNodes.append(floorNode)
        }
        applyEdges()
        updatePhoto()
    }

    /// Thin lines on sharp edges, like a technical drawing.
    private func applyEdges() {
        edgeNode?.removeFromParentNode()
        edgeNode = nil
        guard style.edges, let mesh, let modelNode else { return }
        let points = mesh.sharpEdges(nudge: Float(radius) * 0.0015)
        guard !points.isEmpty else { return }
        let data = points.withUnsafeBufferPointer { Data(buffer: $0) }
        let source = SCNGeometrySource(data: data, semantic: .vertex, vectorCount: points.count, usesFloatComponents: true,
                                       componentsPerVector: 3, bytesPerComponent: 4, dataOffset: 0,
                                       dataStride: MemoryLayout<SIMD3<Float>>.stride)
        let element = SCNGeometryElement(indices: (0..<UInt32(points.count)).map { $0 }, primitiveType: .line)
        let lines = SCNGeometry(sources: [source], elements: [element])
        let m = SCNMaterial()
        m.lightingModel = .constant
        let dark = style.finish == .metal || style.finish == .plastic || style.finish == .clay
        m.diffuse.contents = NSColor(white: dark ? 0.15 : 0.05, alpha: 0.85)
        lines.materials = [m]
        let node = SCNNode(geometry: lines)
        node.castsShadow = false
        modelNode.addChildNode(node)
        edgeNode = node
    }

    private func updatePhoto() {
        guard let photoView else { return }
        if look == .photo, let tracer = makeTracer() {
            tracer.scene = tracerScene
            tracer.reset()
            lastCamera = nil
            photoView.layer?.opacity = 0
            photoView.isPaused = false
        } else {
            photoView.isPaused = true
            photoView.layer?.opacity = 0
            if look == .photo { info.stringValue += "   ·   Photo needs a Mac with ray tracing" }
        }
    }

    // MARK: MTKViewDelegate (the Photo look, live)

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) { tracer?.reset() }

    func draw(in view: MTKView) {
        guard look == .photo, let tracer, let pov = scnView.pointOfView, let cam = pov.camera else { return }
        let c = STLPathTracer.Camera(transform: pov.presentation.simdWorldTransform, fovDegrees: Float(cam.fieldOfView))
        if c != lastCamera || view.drawableSize != lastDrawable {
            // Moving: show SceneKit's Shaded picture until the model is still again.
            lastCamera = c
            lastDrawable = view.drawableSize
            tracer.reset()
            view.layer?.opacity = 0
        }
        guard tracer.samples < 2048, let drawable = view.currentDrawable,
              let cb = tracer.commandQueue.makeCommandBuffer() else { return }
        tracer.trace(into: drawable.texture, camera: c, count: 1, commandBuffer: cb)
        cb.present(drawable)
        cb.commit()
        if tracer.samples >= 6, view.layer?.opacity == 0 {
            CATransaction.begin()
            CATransaction.setAnimationDuration(0.25)
            view.layer?.opacity = 1
            CATransaction.commit()
        }
    }

    /// Without the studio panorama: a soft studio light to light the model by: bright overhead, a warm side, a dark floor.
    private static let studioEnvironment: NSImage = {
        let size = NSSize(width: 512, height: 256)       // equirectangular: 360° × 180°
        let image = NSImage(size: size)
        image.lockFocus()
        let sky = NSGradient(colorsAndLocations:
            (NSColor(white: 0.08, alpha: 1), 0.0),          // floor
            (NSColor(white: 0.30, alpha: 1), 0.45),
            (NSColor(white: 0.85, alpha: 1), 0.6),          // horizon
            (NSColor(white: 1.0, alpha: 1), 1.0))!          // overhead
        sky.draw(in: NSRect(origin: .zero, size: size), angle: 90)
        // Two soft boxes, like studio lights.
        NSColor(calibratedRed: 1, green: 0.96, blue: 0.9, alpha: 0.9).setFill()
        NSBezierPath(roundedRect: NSRect(x: 60, y: 150, width: 90, height: 60), xRadius: 20, yRadius: 20).fill()
        NSColor(calibratedRed: 0.9, green: 0.95, blue: 1, alpha: 0.7).setFill()
        NSBezierPath(roundedRect: NSRect(x: 320, y: 140, width: 110, height: 50), xRadius: 20, yRadius: 20).fill()
        image.unlockFocus()
        return image
    }()

    // MARK: Controls

    @objc private func lookChanged(_ sender: NSSegmentedControl) {
        guard let l = STLLook(rawValue: sender.selectedSegment) else { return }
        STLLook.saved = l
        apply(l)
    }

    @objc private func finishChanged(_ sender: NSPopUpButton) {
        guard let f = STLFinish(rawValue: sender.selectedItem?.representedObject as? String ?? "") else { return }
        style.finish = f
        STLStyle.saved = style
        apply(look)
        if f == .colour {
            let panel = NSColorPanel.shared
            panel.color = style.colour
            panel.setTarget(self)
            panel.setAction(#selector(colourPicked(_:)))
            panel.showsAlpha = false
            panel.orderFront(nil)
        }
    }

    @objc private func colourPicked(_ sender: NSColorPanel) {
        guard style.finish == .colour else { return }
        style.colour = sender.color
        STLStyle.saved = style
        apply(look)
    }

    @objc private func backdropChanged(_ sender: NSPopUpButton) {
        style.lightBackdrop = sender.indexOfSelectedItem == 1
        STLStyle.saved = style
        apply(look)
    }

    @objc private func edgesChanged(_ sender: NSButton) {
        style.edges = sender.state == .on
        STLStyle.saved = style
        apply(look)
    }

    private func layout() {
        info.font = .systemFont(ofSize: 12, weight: .medium)
        info.textColor = NSColor(white: 0.9, alpha: 1)
        info.drawsBackground = true
        info.backgroundColor = NSColor(white: 0, alpha: 0.45)
        info.isBezeled = false
        lookControl.target = self
        lookControl.action = #selector(lookChanged(_:))
        lookControl.setToolTip("Plain shading, no shadows: instant.", forSegment: 0)
        lookControl.setToolTip("Soft shadow on the floor and ambient occlusion.", forSegment: 1)
        lookControl.setToolTip("Three lights, crisper shadows.", forSegment: 2)
        lookControl.setToolTip("Ray traced: real soft shadows, bounced light, reflections. Sharpens over a second or two when the model stops moving. No edge lines.",
                               forSegment: 3)

        for f in STLFinish.allCases {
            finishPopup.addItem(withTitle: f.title)
            finishPopup.lastItem?.representedObject = f.rawValue
        }
        finishPopup.selectItem(at: STLFinish.allCases.firstIndex(of: style.finish) ?? 0)
        finishPopup.target = self
        finishPopup.action = #selector(finishChanged(_:))
        finishPopup.toolTip = "What the model looks made of"
        backdropPopup.addItems(withTitles: ["Dark", "Light"])
        backdropPopup.selectItem(at: style.lightBackdrop ? 1 : 0)
        backdropPopup.target = self
        backdropPopup.action = #selector(backdropChanged(_:))
        backdropPopup.toolTip = "Background: dark, or a pale studio floor with no horizon"
        edgesBox.state = style.edges ? .on : .off
        edgesBox.target = self
        edgesBox.action = #selector(edgesChanged(_:))
        edgesBox.toolTip = "Thin lines on sharp edges"

        let controls = NSStackView(views: [finishPopup, backdropPopup, edgesBox, lookControl])
        controls.spacing = 8
        controls.edgeInsets = NSEdgeInsets(top: 3, left: 8, bottom: 3, right: 6)
        controls.wantsLayer = true
        controls.layer?.backgroundColor = NSColor(white: 0, alpha: 0.45).cgColor
        controls.layer?.cornerRadius = 6
        for c in [lookControl, finishPopup, backdropPopup, edgesBox] as [NSControl] { c.controlSize = .small; c.font = .systemFont(ofSize: 11) }
        controls.appearance = NSAppearance(named: .darkAqua)   // readable on any backdrop, in light mode too

        var views: [NSView] = [scnView]
        if let device = MTLCreateSystemDefaultDevice(), device.supportsRaytracing {
            let pv = PhotoView(frame: .zero, device: device)
            pv.framebufferOnly = false
            pv.colorPixelFormat = .bgra8Unorm
            pv.delegate = self
            pv.isPaused = true
            pv.enableSetNeedsDisplay = false
            pv.preferredFramesPerSecond = 60
            pv.wantsLayer = true
            pv.layer?.opacity = 0
            photoView = pv
            views.append(pv)
        }
        views += [info, controls]
        for v in views {
            v.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(v)
        }
        var constraints = [
            scnView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scnView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scnView.topAnchor.constraint(equalTo: container.topAnchor),
            scnView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            info.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 10),
            info.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -10),
            controls.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),
            controls.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -6),
        ]
        if let pv = photoView {
            constraints += [
                pv.leadingAnchor.constraint(equalTo: scnView.leadingAnchor),
                pv.trailingAnchor.constraint(equalTo: scnView.trailingAnchor),
                pv.topAnchor.constraint(equalTo: scnView.topAnchor),
                pv.bottomAnchor.constraint(equalTo: scnView.bottomAnchor),
            ]
        }
        NSLayoutConstraint.activate(constraints)
    }

    private var camera: SCNCamera? { scnView.pointOfView?.camera }

    func zoomIn() { zoom(by: 1 / 1.25) }
    func zoomOut() { zoom(by: 1.25) }
    private func zoom(by factor: CGFloat) {
        guard let camera else { return }
        camera.fieldOfView = min(max(camera.fieldOfView * factor, 2), 120)
    }

    func zoomToFit() {
        scnView.pointOfView = cameraNode
        cameraNode.transform = homeTransform
        cameraNode.camera?.fieldOfView = homeFOV
    }

    func actualSize() { zoomToFit() }
    func didAppear() { scnView.window?.makeFirstResponder(scnView) }
    func tearDown() {
        photoView?.isPaused = true
        photoView?.delegate = nil
        scnView.scene = nil
    }

    // MARK: blink render

    /// Renders off screen in the requested look, finish and backdrop (or the saved ones),
    /// turned `request.angle` degrees from the opening view.
    func renderImage(_ request: any BlinkRenderRequest, completion: @escaping (CGImage?) -> Void) {
        let o = request.options
        if let m = o["material"]?.lowercased() {
            if let c = STLStyle.colour(hex: m) { style.finish = .colour; style.colour = c }
            else if let f = STLFinish(rawValue: m == "color" ? "colour" : m) { style.finish = f }
        }
        if let b = o["backdrop"]?.lowercased() { style.lightBackdrop = b == "light" || b == "white" }
        if let e = o["edges"] { style.edges = e == "1" }
        let wanted = request.look.flatMap { STLLook(name: $0) } ?? look
        apply(wanted == .photo ? .shaded : wanted)
        look = wanted

        let px = request.size(natural: nil)
        let turn = simd_quatf(angle: Float(request.angle * .pi / 180), axis: SIMD3(0, 1, 0))
        cameraNode.camera?.fieldOfView = homeFOV
        cameraNode.simdTransform = simd_float4x4(turn) * simd_float4x4(homeTransform)

        if wanted == .photo, let tracer = makeTracer() {
            tracer.scene = tracerScene
            let cam = STLPathTracer.Camera(transform: cameraNode.simdWorldTransform, fovDegrees: Float(homeFOV))
            let samples = Int(o["samples"] ?? "") ?? 256
            return completion(tracer.render(width: Int(px.width), height: Int(px.height), camera: cam,
                                            total: max(samples, 1), seconds: request.timeout))
        }
        let renderer = SCNRenderer(device: MTLCreateSystemDefaultDevice(), options: nil)
        renderer.scene = scene
        renderer.pointOfView = cameraNode
        scene.background.contents = style.background
        let aa: SCNAntialiasingMode = wanted == .fast ? .multisampling4X : .multisampling8X
        let image = renderer.snapshot(atTime: 0, with: request.points(px), antialiasingMode: aa)
        completion(cgImage(image, pixels: px))
    }
}
