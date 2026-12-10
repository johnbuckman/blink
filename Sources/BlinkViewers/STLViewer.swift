import AppKit
import SceneKit
import MetalKit
import BlinkShared

// MARK: STL

/// Triangles from an STL file, binary or ASCII, in the file's units (normally mm).
struct STLMesh {
    var vertices: [SIMD3<Float>] = []      // three per triangle
    var name = ""
    /// The file was drawn with Y up (as Fusion 360 and SolidWorks do), not Z.
    var yUp = false
    /// Smooth-shading normals, one per corner, when the file has them (OBJ).
    var normals: [SIMD3<Float>]?
    /// The file's own colours and pictures, if it has any (OBJ).
    var appearance: MeshAppearance?

    /// Turned so Y-up becomes Z-up: +90° about X, the front (+Z) ending up at -Y.
    var yUpToZUp: STLMesh {
        var m = self
        m.vertices = vertices.map { SIMD3($0.x, -$0.z, $0.y) }
        m.normals = normals?.map { SIMD3($0.x, -$0.z, $0.y) }
        return m
    }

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
    /// The model for SceneKit. With `appearance`, one part per material, with picture
    /// positions and corner colours; without, one part in one material.
    func geometry(appearance useFile: Bool = false) -> (geometry: SCNGeometry, materials: [Int]) {
        var normals = self.normals ?? []
        if normals.count != vertices.count {
            normals = []
            normals.reserveCapacity(vertices.count)
            for t in 0..<triangleCount {
                let a = vertices[t * 3], b = vertices[t * 3 + 1], c = vertices[t * 3 + 2]
                var n = simd_cross(b - a, c - a)
                let len = simd_length(n)
                n = len > 0 ? n / len : SIMD3(0, 0, 1)
                normals += [n, n, n]
            }
        }
        func source(_ v: [SIMD3<Float>], _ semantic: SCNGeometrySource.Semantic) -> SCNGeometrySource {
            let data = v.withUnsafeBufferPointer { buf in
                Data(bytes: buf.baseAddress!, count: buf.count * MemoryLayout<SIMD3<Float>>.stride)
            }
            return SCNGeometrySource(data: data, semantic: semantic, vectorCount: v.count, usesFloatComponents: true,
                                     componentsPerVector: 3, bytesPerComponent: 4, dataOffset: 0,
                                     dataStride: MemoryLayout<SIMD3<Float>>.stride)
        }
        var sources = [source(vertices, .vertex), source(normals, .normal)]
        guard useFile, let look = appearance else {
            let indices = (0..<UInt32(vertices.count)).map { $0 }
            return (SCNGeometry(sources: sources, elements: [SCNGeometryElement(indices: indices, primitiveType: .triangles)]), [0])
        }
        if let uvs = look.uvs, uvs.count == vertices.count {
            let data = uvs.withUnsafeBufferPointer { Data(buffer: $0) }
            sources.append(SCNGeometrySource(data: data, semantic: .texcoord, vectorCount: uvs.count, usesFloatComponents: true,
                                             componentsPerVector: 2, bytesPerComponent: 4, dataOffset: 0,
                                             dataStride: MemoryLayout<SIMD2<Float>>.stride))
        }
        if let colours = look.colours, colours.count == vertices.count {
            // Linear float colours: SceneKit treats vertex colours as linear.
            let lin = colours.map { c -> SIMD4<Float> in
                func f(_ b: UInt32) -> Float { let x = Float(b & 255) / 255; return x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4) }
                return SIMD4(f(c), f(c >> 8), f(c >> 16), 1)
            }
            let data = lin.withUnsafeBufferPointer { Data(buffer: $0) }
            sources.append(SCNGeometrySource(data: data, semantic: .color, vectorCount: lin.count, usesFloatComponents: true,
                                             componentsPerVector: 4, bytesPerComponent: 4, dataOffset: 0,
                                             dataStride: MemoryLayout<SIMD4<Float>>.stride))
        }
        var groups: [Int: [UInt32]] = [:]
        for t in 0..<triangleCount {
            let m = t < look.triangleMaterial.count ? Int(look.triangleMaterial[t]) : 0
            let b = UInt32(t * 3)
            groups[m, default: []] += [b, b + 1, b + 2]
        }
        let order = groups.keys.sorted()
        let elements = order.map { SCNGeometryElement(indices: groups[$0]!, primitiveType: .triangles) }
        return (SCNGeometry(sources: sources, elements: elements), order)
    }
}

/// Colours and pictures from a model file, shown by the "From the file" finish.
struct MeshAppearance {
    struct Material {
        var name: String
        var colour = SIMD3<Float>(0.8, 0.8, 0.8)      // sRGB, multiplied with the picture
        var texture: URL?
        var shininess: Float = 0                      // OBJ's Ns, 0–1000
    }
    var materials: [Material] = [Material(name: "default")]
    /// Which material each triangle uses.
    var triangleMaterial: [UInt16] = []
    /// Picture position for each corner, (0, 0) at the picture's top left.
    var uvs: [SIMD2<Float>]?
    /// A colour for each corner (RGBA, red in the low byte), as scans have.
    var colours: [UInt32]?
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
    case grey, clay, plastic, rubber, metal, anodised, glass, resin, colour

    var title: String {
        switch self {
        case .grey: "Grey"
        case .clay: "Clay"
        case .plastic: "White plastic"
        case .rubber: "Rubber"
        case .metal: "Metal"
        case .anodised: "Anodised"
        case .glass: "Glass"
        case .resin: "Resin"
        case .colour: "Colour…"
        }
    }

    /// sRGB colour, roughness, metalness, kind. Anodised and Colour use the chosen colour.
    func material(colour: NSColor) -> (NSColor, Float, Float, STLMaterial.Kind) {
        switch self {
        case .grey: (NSColor(srgbRed: 0.62, green: 0.64, blue: 0.68, alpha: 1), 0.5, 0, .opaque)
        case .clay: (NSColor(srgbRed: 0.80, green: 0.73, blue: 0.66, alpha: 1), 0.9, 0, .opaque)
        case .plastic: (NSColor(srgbRed: 0.86, green: 0.86, blue: 0.85, alpha: 1), 0.3, 0, .opaque)
        case .rubber: (NSColor(srgbRed: 0.10, green: 0.10, blue: 0.11, alpha: 1), 0.85, 0, .opaque)
        case .metal: (NSColor(srgbRed: 0.86, green: 0.87, blue: 0.89, alpha: 1), 0.28, 1, .opaque)
        case .anodised: (colour, 0.22, 1, .opaque)
        case .glass: (NSColor(srgbRed: 0.90, green: 0.97, blue: 0.95, alpha: 1), 0.02, 0, .glass)
        case .resin: (NSColor(srgbRed: 0.98, green: 0.82, blue: 0.55, alpha: 1), 0.25, 0, .resin)
        case .colour: (colour, 0.4, 0, .opaque)
        }
    }

    var usesColour: Bool { self == .colour || self == .anodised }
}

/// Where the camera looks from.
enum STLView: String, CaseIterable {
    case threeQuarter = "iso", front, back, left, right, top

    var title: String {
        switch self {
        case .threeQuarter: "Three-quarter"
        case .front: "Front"
        case .back: "Back"
        case .left: "Left"
        case .right: "Right"
        case .top: "Top"
        }
    }

    /// Direction from the model to the camera, in SceneKit's Y-up world (the model's
    /// front, -Y in the file, faces +Z here).
    var direction: SIMD3<Float> {
        switch self {
        case .threeQuarter: simd_normalize(SIMD3(0.55, 0.45, 0.70))
        case .front: SIMD3(0, 0.0001, 1)
        case .back: SIMD3(0, 0.0001, -1)
        case .left: SIMD3(-1, 0.0001, 0)
        case .right: SIMD3(1, 0.0001, 0)
        case .top: SIMD3(0, 1, 0.0001)
        }
    }
}

/// Which way the section cut slices, through the middle of the model.
enum STLSection: String, CaseIterable {
    case off, x, y, z

    var title: String {
        switch self {
        case .off: "No cut"
        case .x: "Cut across X (width)"
        case .y: "Cut across Y (depth)"
        case .z: "Cut across Z (height)"
        }
    }

    /// The half taken away, as a world-space normal: the half facing the opening view.
    var plane: SIMD3<Float> {
        switch self {
        case .off: .zero
        case .x: SIMD3(1, 0, 0)
        case .y: SIMD3(0, 0, 1)
        case .z: SIMD3(0, 1, 0)
        }
    }
}

/// The finish, backdrop, lighting and other choices, remembered between windows.
struct STLStyle {
    var finish = STLFinish.grey
    var colour = NSColor(srgbRed: 0.85, green: 0.3, blue: 0.2, alpha: 1)
    var lightBackdrop = false
    var edges = false
    var lighting = STLLighting.studio
    var ortho = false
    var depthOfField = false
    var glossyFloor = false
    var section = STLSection.off

    static var saved: STLStyle {
        get {
            let d = UserDefaults.standard
            var s = STLStyle()
            s.finish = STLFinish(rawValue: d.string(forKey: "STLFinish") ?? "") ?? .grey
            if let hex = d.string(forKey: "STLColour"), let c = Self.colour(hex: hex) { s.colour = c }
            s.lightBackdrop = d.string(forKey: "STLBackdrop") == "light"
            s.edges = d.bool(forKey: "STLEdges")
            s.lighting = STLLighting(rawValue: d.string(forKey: "STLLighting") ?? "") ?? .studio
            s.ortho = d.bool(forKey: "STLOrtho")
            s.depthOfField = d.bool(forKey: "STLDepthOfField")
            s.glossyFloor = d.bool(forKey: "STLGlossyFloor")
            return s                                 // the section cut isn't remembered
        }
        set {
            let d = UserDefaults.standard
            d.set(newValue.finish.rawValue, forKey: "STLFinish")
            d.set(Self.hex(newValue.colour), forKey: "STLColour")
            d.set(newValue.lightBackdrop ? "light" : "dark", forKey: "STLBackdrop")
            d.set(newValue.edges, forKey: "STLEdges")
            d.set(newValue.lighting.rawValue, forKey: "STLLighting")
            d.set(newValue.ortho, forKey: "STLOrtho")
            d.set(newValue.depthOfField, forKey: "STLDepthOfField")
            d.set(newValue.glossyFloor, forKey: "STLGlossyFloor")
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
/// the options (view, lighting, cut, edges…) and how it's drawn, all remembered.
@objc(BlinkSTLViewer) final class STLViewer: NSObject, BlinkPlugin, MTKViewDelegate, NSMenuDelegate {
    private let container = NSView()
    private let scnView = SCNView()
    private let info = NSTextField(labelWithString: "")
    private let lookControl = NSSegmentedControl(labels: STLLook.allCases.map(\.title), trackingMode: .selectOne,
                                                 target: nil, action: nil)
    private let finishPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let backdropPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let optionsButton = NSPopUpButton(frame: .zero, pullsDown: true)
    private var photoView: PhotoView?
    private let scene = SCNScene()
    private let cameraNode = SCNNode()
    private let material = SCNMaterial()
    private var modelNode: SCNNode?
    private var edgeNode: SCNNode?
    private var mesh: STLMesh?
    private var size = SIMD3<Float>(1, 1, 1)
    /// Models only a unit or so across (common for OBJ) are drawn this many times larger:
    /// SceneKit's shadows and ambient occlusion speckle at that scale. Sizes shown divide it out.
    private var unitScale: Float = 1
    /// Lights and floor added for the current look, removed when it changes.
    private var lookNodes: [SCNNode] = []
    private var homeFOV: CGFloat = 35
    private var homeDistance: CGFloat = 1
    private var view3D = STLView.threeQuarter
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

        layout()
        controlsBar.isHidden = true
        switch STLMesh.source(url) {
        case .ready(let mesh):
            setUp(mesh)
        case .failed(let message):
            info.stringValue = message
        case .convert(let work):
            // STEP: FreeCAD takes a second or more, so the window opens first.
            info.stringValue = "Reading \(url.lastPathComponent)…"
            loading = true
            DispatchQueue.global(qos: .userInitiated).async {
                let result = work()
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.tornDown else { return }
                    self.loading = false
                    switch result {
                    case .success(let mesh): self.setUp(mesh)
                    case .failure(let e): self.info.stringValue = e.message
                    }
                    let waiting = self.pending
                    self.pending = []
                    for w in waiting { w() }
                }
            }
        }
    }

    private var loading = false
    private var tornDown = false
    /// Renders asked for while a STEP file is still being converted.
    private var pending: [() -> Void] = []
    private var controlsBar = NSStackView()

    /// The model in the scene, once its triangles are in.
    private var fileMesh: STLMesh?
    private var yUp = false
    private var modelRoot: SCNNode?
    /// Showing the file's own colours and pictures (the "From the file" finish).
    private var useFile = false
    /// One SceneKit material per part of the file, when useFile.
    private var fileMaterials: [SCNMaterial] = []
    private var pictures: [URL: NSImage] = [:]

    /// The model's SceneKit geometry, in the file's colours or in the chosen finish.
    private func makeGeometry() -> SCNGeometry? {
        guard let mesh else { return nil }
        let (geometry, order) = mesh.geometry(appearance: useFile)
        if useFile, let look = mesh.appearance {
            fileMaterials = order.map { i in
                let m = SCNMaterial()
                m.isDoubleSided = true
                let mat = i < look.materials.count ? look.materials[i] : MeshAppearance.Material(name: "")
                if let url = mat.texture {
                    if pictures[url] == nil { pictures[url] = NSImage(contentsOf: url) }
                    m.diffuse.contents = pictures[url]
                    m.diffuse.wrapS = .repeat
                    m.diffuse.wrapT = .repeat
                } else {
                    m.diffuse.contents = NSColor(srgbRed: CGFloat(mat.colour.x), green: CGFloat(mat.colour.y),
                                                 blue: CGFloat(mat.colour.z), alpha: 1)
                }
                return m
            }
            geometry.materials = fileMaterials
        } else {
            fileMaterials = []
            geometry.materials = [material]
        }
        return geometry
    }

    /// Between the file's colours and a finish: new geometry, and a new Photo tracer.
    private func setUseFile(_ on: Bool) {
        let on = on && mesh?.appearance != nil
        guard on != useFile else { return }
        useFile = on
        modelNode?.geometry = makeGeometry()
        tracer = nil
        tracerFailed = false
        selectFinishItem()
    }

    private func selectFinishItem() {
        let id = useFile ? "file" : style.finish.rawValue
        if let i = finishPopup.itemArray.firstIndex(where: { $0.representedObject as? String == id }) { finishPopup.selectItem(at: i) }
    }

    private func setUp(_ loaded: STLMesh, keepView: Bool = false) {
        if fileMesh == nil {
            fileMesh = loaded
            yUp = loaded.yUp
            useFile = loaded.appearance != nil
            if loaded.appearance != nil {
                finishPopup.insertItem(withTitle: "From the file", at: 0)
                finishPopup.item(at: 0)?.representedObject = "file"
                finishPopup.menu?.insertItem(.separator(), at: 1)
            }
            selectFinishItem()
        }
        modelRoot?.removeFromParentNode()
        edgeNode = nil
        tracer = nil
        tracerFailed = false
        var mesh = yUp ? loaded.yUpToZUp : loaded
        let (lo0, hi0) = mesh.bounds
        let diag = simd_length(hi0 - lo0)
        unitScale = diag > 0 && diag < 60 ? pow(10, ceil(log10(60 / diag))) : 1
        if unitScale != 1 { mesh.vertices = mesh.vertices.map { $0 * unitScale } }
        self.mesh = mesh
        let (lo, hi) = mesh.bounds
        size = hi - lo
        let centre = (lo + hi) / 2

        material.isDoubleSided = true          // open or inside-out meshes still show
        guard let geometry = makeGeometry() else { return }

        // Centred on the origin, Z up turned to SceneKit's Y up.
        let model = SCNNode(geometry: geometry)
        model.position = SCNVector3(-CGFloat(centre.x), -CGFloat(centre.y), -CGFloat(centre.z))
        model.castsShadow = true
        let upright = SCNNode()
        upright.eulerAngles.x = -.pi / 2
        upright.addChildNode(model)
        scene.rootNode.addChildNode(upright)
        modelRoot = upright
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
        if cameraNode.parent == nil { scene.rootNode.addChildNode(cameraNode) }
        scnView.pointOfView = cameraNode
        setView(keepView ? view3D : .threeQuarter)

        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.maximumFractionDigits = 1
        f.minimumFractionDigits = 0
        func n(_ v: Float) -> String { f.string(from: NSNumber(value: v)) ?? "\(v)" }
        let real = size / unitScale
        info.stringValue = "\(n(real.x)) × \(n(real.y)) × \(n(real.z)) mm"
        controlsBar.isHidden = false
        apply(keepView ? look : STLLook.saved)
    }

    // MARK: Camera

    /// The camera transform looking at the model from `v`, at the distance that fits it.
    private func transform(for v: STLView) -> simd_float4x4 {
        let node = SCNNode()
        let d = v.direction * Float(homeDistance)
        node.simdPosition = d
        node.simdLook(at: .zero, up: v == .top ? SIMD3(0, 0, -1) : SIMD3(0, 1, 0), localFront: SIMD3(0, 0, -1))
        return node.simdTransform
    }

    private func setView(_ v: STLView) {
        view3D = v
        scnView.pointOfView = cameraNode
        cameraNode.simdTransform = transform(for: v)
        cameraNode.camera?.fieldOfView = homeFOV
        applyProjection()
    }

    private func applyProjection() {
        guard let camera = cameraNode.camera else { return }
        camera.usesOrthographicProjection = style.ortho
        camera.orthographicScale = Double(radius) * 1.15
    }

    /// The camera as the path tracer sees it.
    private func tracerCamera(_ node: SCNNode) -> STLPathTracer.Camera {
        let cam = node.camera
        let ortho = cam?.usesOrthographicProjection == true ? Float(cam!.orthographicScale) : 0
        return STLPathTracer.Camera(transform: node.presentation.simdWorldTransform,
                                    fovDegrees: Float(cam?.fieldOfView ?? homeFOV), orthoHalfHeight: ortho)
    }

    // MARK: Looks

    /// The material as linear colour, for the path tracer.
    private var tracerMaterial: STLMaterial {
        if useFile { return STLMaterial(albedo: SIMD3(repeating: 0.8), roughness: 0.5, metalness: 0, kind: .opaque) }
        let (c, rough, metal, kind) = style.finish.material(colour: style.colour)
        let s = c.usingColorSpace(.sRGB) ?? c
        func lin(_ v: CGFloat) -> Float { let x = Float(v); return x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4) }
        return STLMaterial(albedo: SIMD3(lin(s.redComponent), lin(s.greenComponent), lin(s.blueComponent)),
                           roughness: rough, metalness: metal, kind: kind)
    }

    private var transparentRender = false

    private var tracerScene: STLPathTracer.Scene {
        var s = STLPathTracer.Scene(material: tracerMaterial, floorY: Float(floorY), radius: Float(radius),
                                    backdrop: style.lightBackdrop ? SIMD3(repeating: 0.68) : SIMD3(repeating: 0.032),
                                    floorAlbedo: style.lightBackdrop ? SIMD3(repeating: 0.8) : SIMD3(repeating: 0.06),
                                    lightBackdrop: style.lightBackdrop)
        s.glossyFloor = style.glossyFloor
        s.section = style.section.plane
        s.transparent = transparentRender
        s.depthOfField = style.depthOfField ? 1 : 0
        return s
    }

    /// Builds the path tracer the first time the Photo look is used.
    private func makeTracer() -> STLPathTracer? {
        if let tracer {
            tracer.scene = tracerScene
            tracer.setLighting(style.lighting)
            return tracer
        }
        guard !tracerFailed, let mesh, let modelNode else { return nil }
        let m = modelNode.simdWorldTransform
        let world = mesh.vertices.map { v -> SIMD3<Float> in
            let p = m * SIMD4(v, 1)
            return SIMD3(p.x, p.y, p.z)
        }
        let rot = simd_float3x3(SIMD3(m.columns.0.x, m.columns.0.y, m.columns.0.z), SIMD3(m.columns.1.x, m.columns.1.y, m.columns.1.z),
                                SIMD3(m.columns.2.x, m.columns.2.y, m.columns.2.z))
        let worldNormals = mesh.normals.map { $0.map { rot * $0 } }
        tracer = STLPathTracer(worldVertices: world, worldNormals: worldNormals, surface: useFile ? tracerSurface(mesh) : nil,
                               scene: tracerScene, lighting: style.lighting)
        tracerFailed = tracer == nil
        return tracer
    }

    /// The file's colours and pictures, as the path tracer takes them.
    private func tracerSurface(_ mesh: STLMesh) -> STLPathTracer.Surface? {
        guard let look = mesh.appearance else { return nil }
        var textures: [CGImage] = []
        var layer: [URL: Int] = [:]
        func lin(_ x: Float) -> Float { x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4) }
        let materials = look.materials.map { m -> STLPathTracer.Surface.Material in
            var t = -1
            if let url = m.texture {
                if let l = layer[url] { t = l } else if textures.count < 32,
                   let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                   let img = CGImageSourceCreateImageAtIndex(src, 0, nil) {
                    t = textures.count
                    layer[url] = t
                    textures.append(img)
                }
            }
            return .init(colour: SIMD3(lin(m.colour.x), lin(m.colour.y), lin(m.colour.z)), texture: t)
        }
        return STLPathTracer.Surface(triangleMaterial: look.triangleMaterial, materials: materials,
                                     uvs: look.uvs, colours: look.colours, textures: textures)
    }

    /// Hides the cut-away half in SceneKit: a fragment shader that drops what's past the plane.
    private static let cutModifier = """
    #pragma arguments
    float4 blinkCut;
    #pragma body
    float4 blinkWorld = scn_frame.inverseViewTransform * float4(_surface.position, 1.0);
    if (blinkCut.w > 0.5 && dot(blinkWorld.xyz, blinkCut.xyz) > 0.0) { discard_fragment(); }
    """

    private func applyCut(_ m: SCNMaterial) {
        let p = style.section.plane
        m.shaderModifiers = [.fragment: Self.cutModifier]
        m.setValue(NSValue(scnVector4: SCNVector4(CGFloat(p.x), CGFloat(p.y), CGFloat(p.z), style.section == .off ? 0 : 1)),
                   forKey: "blinkCut")
    }

    func apply(_ newLook: STLLook) {
        look = newLook
        lookControl.selectedSegment = newLook.rawValue
        for n in lookNodes { n.removeFromParentNode() }
        lookNodes = []
        guard let camera = cameraNode.camera else { return }
        let (colour, rough, metal, kind): (NSColor, Float, Float, STLMaterial.Kind) =
            useFile ? (.white, 0.5, 0, .opaque) : style.finish.material(colour: style.colour)
        scnView.backgroundColor = style.background
        scene.fogColor = style.background
        scene.fogStartDistance = 0
        scene.fogEndDistance = 0
        applyProjection()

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

        material.transparency = 1
        material.transparencyMode = .default
        material.fresnelExponent = 0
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
            if kind != .opaque {
                // SceneKit can't refract: see-through with a strong edge reflection instead.
                material.transparencyMode = .dualLayer
                material.transparency = kind == .glass ? 0.25 : 0.7
                material.fresnelExponent = 2
            }
            // The panorama, as the Photo look uses.
            if let hdr = style.lighting.url ?? STLLighting.studio.url {
                scene.lightingEnvironment.contents = hdr
                scene.lightingEnvironment.contentsTransform = SCNMatrix4Identity
                scene.lightingEnvironment.intensity = CGFloat(style.lighting.brightness) * (studio ? 0.22 : 0.3)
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
            if transparentRender {
                floorMaterial.lightingModel = .shadowOnly
            } else if style.lightBackdrop || style.glossyFloor {
                // A floor that melts into the backdrop: no horizon line.
                floorMaterial.lightingModel = .physicallyBased
                floorMaterial.diffuse.contents = NSColor(white: style.lightBackdrop ? 0.66 : 0.12, alpha: 1)
                floorMaterial.roughness.contents = 1
                if style.glossyFloor {
                    floor.reflectivity = 0.18
                    floor.reflectionFalloffEnd = radius * 0.6
                }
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
        applyCut(material)
        // The file's materials take everything but their colour from the look.
        for m in fileMaterials {
            m.lightingModel = material.lightingModel
            m.specular.contents = material.specular.contents
            m.shininess = material.shininess
            m.roughness.contents = material.roughness.contents
            m.metalness.contents = material.metalness.contents
            applyCut(m)
        }
        applyEdges()
        updatePhoto()
        updateOptionsMenu()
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
        m.diffuse.contents = style.finish == .rubber ? NSColor(white: 0.75, alpha: 0.85) : NSColor(white: 0.08, alpha: 0.85)
        applyCut(m)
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
        }
    }

    // MARK: MTKViewDelegate (the Photo look, live)

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) { tracer?.reset() }

    func draw(in view: MTKView) {
        guard look == .photo, let tracer, let pov = scnView.pointOfView else { return }
        let c = tracerCamera(pov)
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
        if tracer.samples >= 3, view.layer?.opacity == 0 {
            CATransaction.begin()
            CATransaction.setAnimationDuration(0.2)
            view.layer?.opacity = 1
            CATransaction.commit()
        }
    }

    /// Without the panoramas: a soft studio light to light the model by.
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
        image.unlockFocus()
        return image
    }()

    // MARK: Controls

    @objc private func lookChanged(_ sender: NSSegmentedControl) {
        guard let l = STLLook(rawValue: sender.selectedSegment) else { return }
        STLLook.saved = l
        apply(l)
    }

    private func styleChanged() {
        STLStyle.saved = style
        apply(look)
    }

    @objc private func finishChanged(_ sender: NSPopUpButton) {
        let id = sender.selectedItem?.representedObject as? String ?? ""
        if id == "file" {                      // the file's own colours: not remembered as a finish
            setUseFile(true)
            apply(look)
            return
        }
        guard let f = STLFinish(rawValue: id) else { return }
        setUseFile(false)
        style.finish = f
        styleChanged()
        if f.usesColour {
            let panel = NSColorPanel.shared
            panel.color = style.colour
            panel.setTarget(self)
            panel.setAction(#selector(colourPicked(_:)))
            panel.showsAlpha = false
            panel.orderFront(nil)
        }
    }

    @objc private func colourPicked(_ sender: NSColorPanel) {
        guard style.finish.usesColour, !useFile else { return }
        style.colour = sender.color
        styleChanged()
    }

    @objc private func backdropChanged(_ sender: NSPopUpButton) {
        style.lightBackdrop = sender.indexOfSelectedItem == 1
        styleChanged()
    }

    @objc private func optionChosen(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        let parts = id.split(separator: ":").map(String.init)
        switch parts[0] {
        case "view": if let v = STLView(rawValue: parts[1]) { setView(v) }
        case "lighting": if let l = STLLighting(rawValue: parts[1]) { style.lighting = l }
        case "section": if let c = STLSection(rawValue: parts[1]) { style.section = c }
        case "ortho": style.ortho.toggle()
        case "yup":
            yUp.toggle()
            if let fileMesh { setUp(fileMesh, keepView: true) }
            return
        case "dof": style.depthOfField.toggle()
        case "gloss": style.glossyFloor.toggle()
        case "edges": style.edges.toggle()
        default: break
        }
        styleChanged()
    }

    /// The Options menu: view, lighting, cut, and on/off settings, with ticks for what's chosen.
    private func updateOptionsMenu() {
        let menu = NSMenu()
        menu.addItem(withTitle: "Options", action: nil, keyEquivalent: "")     // the pull-down's title
        func item(_ title: String, _ id: String, on: Bool, indent: Bool = true) {
            let i = NSMenuItem(title: title, action: #selector(optionChosen(_:)), keyEquivalent: "")
            i.target = self
            i.representedObject = id
            i.state = on ? .on : .off
            i.indentationLevel = indent ? 1 : 0
            menu.addItem(i)
        }
        func header(_ t: String) {
            if menu.items.count > 1 { menu.addItem(.separator()) }
            let h = NSMenuItem(title: t, action: nil, keyEquivalent: "")
            h.isEnabled = false
            menu.addItem(h)
        }
        header("View")
        for v in STLView.allCases { item(v.title, "view:\(v.rawValue)", on: v == view3D) }
        item("Flat (orthographic)", "ortho", on: style.ortho)
        item("Y is up (as in Fusion, SolidWorks)", "yup", on: yUp)
        header("Lighting")
        for l in STLLighting.allCases { item(l.title, "lighting:\(l.rawValue)", on: l == style.lighting) }
        header("Section")
        for c in STLSection.allCases { item(c.title, "section:\(c.rawValue)", on: c == style.section) }
        header("Show")
        item("Edge lines (not in Photo)", "edges", on: style.edges)
        item("Glossy floor", "gloss", on: style.glossyFloor)
        item("Depth of field (Photo)", "dof", on: style.depthOfField)
        optionsButton.menu = menu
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
        lookControl.setToolTip("Ray traced: real soft shadows, bounced light, reflections, glass. Sharpens in a moment when the model stops moving.",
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
        optionsButton.toolTip = "View, lighting, section cut, edges, glossy floor, depth of field"
        updateOptionsMenu()

        let controls = controlsBar
        controls.setViews([finishPopup, backdropPopup, optionsButton, lookControl], in: .leading)
        controls.spacing = 8
        controls.edgeInsets = NSEdgeInsets(top: 3, left: 8, bottom: 3, right: 6)
        controls.wantsLayer = true
        controls.layer?.backgroundColor = NSColor(white: 0, alpha: 0.45).cgColor
        controls.layer?.cornerRadius = 6
        for c in [lookControl, finishPopup, backdropPopup, optionsButton] as [NSControl] { c.controlSize = .small; c.font = .systemFont(ofSize: 11) }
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
        if camera.usesOrthographicProjection {
            camera.orthographicScale = min(max(camera.orthographicScale * Double(factor), Double(radius) * 0.02), Double(radius) * 20)
        } else {
            camera.fieldOfView = min(max(camera.fieldOfView * factor, 2), 120)
        }
    }

    func zoomToFit() { setView(view3D) }

    func actualSize() { zoomToFit() }
    func didAppear() { scnView.window?.makeFirstResponder(scnView) }
    func tearDown() {
        tornDown = true
        photoView?.isPaused = true
        photoView?.delegate = nil
        scnView.scene = nil
    }

    // MARK: blink render

    /// Renders off screen in the requested look, finish, view and so on (or the saved
    /// ones), turned `request.angle` degrees about the vertical from the chosen view.
    func renderImage(_ request: any BlinkRenderRequest, completion: @escaping (CGImage?) -> Void) {
        guard mesh != nil else {
            if loading { pending.append { [weak self] in self?.renderImage(request, completion: completion) } }
            else { completion(nil) }
            return
        }
        let o = request.options
        if let m = o["material"]?.lowercased() {
            setUseFile(m == "file")
            if let c = STLStyle.colour(hex: m) { style.finish = .colour; style.colour = c }
            else if let f = STLFinish(rawValue: m == "color" ? "colour" : m == "anodized" ? "anodised" : m) { style.finish = f }
        }
        if let c = o["colour"], let col = STLStyle.colour(hex: c) { style.colour = col }
        if let b = o["backdrop"]?.lowercased() { style.lightBackdrop = b == "light" || b == "white" }
        if let e = o["edges"] { style.edges = e == "1" }
        if let l = o["lighting"].flatMap({ STLLighting(rawValue: $0.lowercased()) }) { style.lighting = l }
        if let v = o["ortho"] { style.ortho = v == "1" }
        if let v = o["dof"] { style.depthOfField = v == "1" }
        if let v = o["floor"] { style.glossyFloor = v == "glossy" }
        if let v = o["section"].flatMap({ STLSection(rawValue: $0.lowercased()) }) { style.section = v }
        transparentRender = o["transparent"] == "1"
        if let up = o["up"]?.lowercased(), (up == "y") != yUp, let fileMesh {
            yUp = up == "y"
            setUp(fileMesh, keepView: true)
        }
        let wanted = request.look.flatMap { STLLook(name: $0) } ?? look
        let px = request.size(natural: nil)

        if o["sheet"] == "1" {
            return completion(renderSheet(request, look: wanted, pixels: px))
        }
        let v = o["view"].flatMap { STLView(rawValue: $0.lowercased() == "threequarter" ? "iso" : $0.lowercased()) } ?? .threeQuarter
        var image = renderOne(request, look: wanted, view: v, angle: request.angle, pixels: px)
        if o["dimensions"] == "1", let img = image { image = drawDimensions(on: img, camera: lastRenderCamera) }
        completion(image)
    }

    /// The camera of the last renderOne, for drawing dimensions over it.
    private var lastRenderCamera: STLPathTracer.Camera?

    private func renderOne(_ request: any BlinkRenderRequest, look wanted: STLLook, view v: STLView,
                           angle: Double, pixels px: NSSize) -> CGImage? {
        apply(wanted == .photo ? .shaded : wanted)
        look = wanted
        let turn = simd_quatf(angle: Float(angle * .pi / 180), axis: SIMD3(0, 1, 0))
        view3D = v
        cameraNode.camera?.fieldOfView = homeFOV
        cameraNode.simdTransform = simd_float4x4(turn) * transform(for: v)
        applyProjection()
        let cam = tracerCamera(cameraNode)
        lastRenderCamera = STLPathTracer.Camera(transform: cameraNode.simdWorldTransform, fovDegrees: cam.fovDegrees,
                                                orthoHalfHeight: cam.orthoHalfHeight)

        if wanted == .photo, let tracer = makeTracer() {
            var s = tracerScene
            s.denoise = request.options["denoise"] != "0"
            tracer.scene = s
            let samples = Int(request.options["samples"] ?? "") ?? 384
            return tracer.render(width: Int(px.width), height: Int(px.height), camera: lastRenderCamera!,
                                 total: max(samples, 1), seconds: request.timeout)
        }
        let renderer = SCNRenderer(device: MTLCreateSystemDefaultDevice(), options: nil)
        renderer.scene = scene
        renderer.pointOfView = cameraNode
        scene.background.contents = transparentRender ? NSColor.clear : style.background
        let aa: SCNAntialiasingMode = wanted == .fast ? .multisampling4X : .multisampling8X
        let image = renderer.snapshot(atTime: 0, with: request.points(px), antialiasingMode: aa)
        return cgImage(image, pixels: px)
    }

    // MARK: Dimensions and the four-view sheet

    /// Where a world point lands in a picture of `size` pixels (top-left origin).
    private func project(_ p: SIMD3<Float>, _ c: STLPathTracer.Camera, _ size: CGSize) -> CGPoint? {
        let m = c.transform
        let right = simd_normalize(SIMD3(m.columns.0.x, m.columns.0.y, m.columns.0.z))
        let up = simd_normalize(SIMD3(m.columns.1.x, m.columns.1.y, m.columns.1.z))
        let fwd = -simd_normalize(SIMD3(m.columns.2.x, m.columns.2.y, m.columns.2.z))
        let rel = p - SIMD3(m.columns.3.x, m.columns.3.y, m.columns.3.z)
        let aspect = Float(size.width / size.height)
        var x: Float, y: Float
        if c.orthoHalfHeight > 0 {
            x = simd_dot(rel, right) / (c.orthoHalfHeight * aspect)
            y = simd_dot(rel, up) / c.orthoHalfHeight
        } else {
            let z = simd_dot(rel, fwd)
            guard z > 0 else { return nil }
            let t = tan(c.fovDegrees / 2 * .pi / 180)
            x = simd_dot(rel, right) / z / (t * aspect)
            y = simd_dot(rel, up) / z / t
        }
        return CGPoint(x: CGFloat(x + 1) / 2 * size.width, y: CGFloat(1 - y) / 2 * size.height)
    }

    private func mm(_ v: Float) -> String {
        let f = NumberFormatter()
        f.maximumFractionDigits = v < 10 ? 1 : 0
        return (f.string(from: NSNumber(value: v)) ?? "\(v)") + " mm"
    }

    /// Width, depth and height drawn on the picture as dimension lines along the bottom
    /// edges of the model's box nearest the camera, and a vertical one at the side.
    private func drawDimensions(on image: CGImage, camera c: STLPathTracer.Camera?) -> CGImage {
        guard let c else { return image }
        let size = CGSize(width: image.width, height: image.height)
        let hx = self.size.x / 2, hy = self.size.z / 2, hz = self.size.y / 2          // half extents in the Y-up world
        let camPos = SIMD3(c.transform.columns.3.x, c.transform.columns.3.y, c.transform.columns.3.z)
        // The bottom corner nearest the camera, and its neighbours along X and along depth.
        let sx: Float = camPos.x >= 0 ? 1 : -1, sz: Float = camPos.z >= 0 ? 1 : -1
        let corner = SIMD3(sx * hx, -hy, sz * hz)
        let alongX = SIMD3(-sx * hx, -hy, sz * hz)
        let alongZ = SIMD3(sx * hx, -hy, -sz * hz)
        let top = SIMD3(sx * hx, hy, sz * hz)
        guard let ctx = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return image }
        ctx.draw(image, in: CGRect(origin: .zero, size: size))
        let ns = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ns
        let scale = max(size.width, size.height) / 1200
        let ink = style.lightBackdrop || transparentRender ? NSColor(white: 0.12, alpha: 1) : NSColor(white: 0.93, alpha: 1)
        let font = NSFont.systemFont(ofSize: 26 * scale, weight: .semibold)

        // Lines are pushed away from the model, in the picture, by a fixed number of pixels.
        let centre = project(.zero, c, size) ?? CGPoint(x: size.width / 2, y: size.height / 2)
        func flip(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x, y: size.height - p.y) }
        func dimension(_ a3: SIMD3<Float>, _ b3: SIMD3<Float>, _ label: String) {
            guard let a = project(a3, c, size), let b = project(b3, c, size) else { return }
            let len = hypot(b.x - a.x, b.y - a.y)
            guard len > 20 * scale else { return }       // seen end on
            let mid = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
            var nx = -(b.y - a.y) / len, ny = (b.x - a.x) / len
            if (mid.x - centre.x) * nx + (mid.y - centre.y) * ny < 0 { nx = -nx; ny = -ny }
            let off = 28 * scale
            let a2 = CGPoint(x: a.x + nx * off, y: a.y + ny * off), b2 = CGPoint(x: b.x + nx * off, y: b.y + ny * off)
            ink.setStroke()
            let path = NSBezierPath()
            path.lineWidth = 2 * scale
            // Extension lines from the corners, then the dimension line with arrow heads.
            for (p, q) in [(a, a2), (b, b2)] {
                path.move(to: flip(CGPoint(x: p.x + nx * 6 * scale, y: p.y + ny * 6 * scale)))
                path.line(to: flip(CGPoint(x: q.x + nx * 8 * scale, y: q.y + ny * 8 * scale)))
            }
            path.move(to: flip(a2)); path.line(to: flip(b2))
            path.stroke()
            let ux = (b2.x - a2.x) / len, uy = (b2.y - a2.y) / len, ah = 12 * scale
            ink.setFill()
            for (tip, dir) in [(a2, CGFloat(1)), (b2, CGFloat(-1))] {
                let head = NSBezierPath()
                head.move(to: flip(tip))
                head.line(to: flip(CGPoint(x: tip.x + dir * ux * ah - uy * ah * 0.4, y: tip.y + dir * uy * ah + ux * ah * 0.4)))
                head.line(to: flip(CGPoint(x: tip.x + dir * ux * ah + uy * ah * 0.4, y: tip.y + dir * uy * ah - ux * ah * 0.4)))
                head.close()
                head.fill()
            }
            let text = NSAttributedString(string: label, attributes: [.font: font, .foregroundColor: ink])
            let ts = text.size()
            let clear = abs(nx) * ts.width / 2 + abs(ny) * ts.height / 2 + 10 * scale
            let tp = CGPoint(x: mid.x + nx * (off + clear), y: mid.y + ny * (off + clear))
            text.draw(at: flip(CGPoint(x: tp.x - ts.width / 2, y: tp.y + ts.height / 2)))
        }
        dimension(corner, alongX, mm(self.size.x / unitScale))
        dimension(corner, alongZ, mm(self.size.y / unitScale))
        // Height at whichever side corner sits further out in the picture.
        let other = SIMD3(-sx * hx, -hy, sz * hz)
        let pc = project(corner, c, size), po = project(other, c, size)
        if let pc, let po, abs(po.x - centre.x) > abs(pc.x - centre.x) {
            dimension(other, SIMD3(-sx * hx, hy, sz * hz), mm(self.size.z / unitScale))
        } else {
            dimension(corner, top, mm(self.size.z / unitScale))
        }
        NSGraphicsContext.restoreGraphicsState()
        return ctx.makeImage() ?? image
    }

    /// Front, top, right and three-quarter views on one sheet, flat views orthographic,
    /// each with its dimensions, plus the overall size.
    private func renderSheet(_ request: any BlinkRenderRequest, look wanted: STLLook, pixels px: NSSize) -> CGImage? {
        let cellW = Int(px.width) / 2, cellH = (Int(px.height) - Int(px.height) / 14) / 2
        let titleH = Int(px.height) - cellH * 2
        let cellSize = NSSize(width: cellW, height: cellH)
        let savedOrtho = style.ortho
        var cells: [(STLView, CGImage?)] = []
        let savedTransparent = transparentRender
        for v in [STLView.front, .top, .right, .threeQuarter] {
            style.ortho = v != .threeQuarter
            // Flat views without the floor: its shadow seen from above reads as a ghost.
            transparentRender = savedTransparent || v != .threeQuarter
            var img = renderOne(request, look: wanted, view: v, angle: 0, pixels: cellSize)
            transparentRender = savedTransparent
            if let i = img { img = drawDimensions(on: i, camera: lastRenderCamera) }
            cells.append((v, img))
        }
        style.ortho = savedOrtho
        let W = cellW * 2, H = cellH * 2 + titleH
        guard let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let bg = transparentRender ? NSColor.clear : style.background
        ctx.setFillColor(bg.usingColorSpace(.sRGB)?.cgColor ?? .black)
        ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
        for (i, (_, img)) in cells.enumerated() {
            guard let img else { continue }
            let x = (i % 2) * cellW, y = (1 - i / 2) * cellH
            ctx.draw(img, in: CGRect(x: x, y: y, width: cellW, height: cellH))
        }
        let ns = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ns
        let scale = CGFloat(max(W, H)) / 1600
        let ink = style.lightBackdrop || transparentRender ? NSColor(white: 0.15, alpha: 1) : NSColor(white: 0.9, alpha: 1)
        let line = ink.withAlphaComponent(0.25)
        line.setStroke()
        let grid = NSBezierPath()
        grid.lineWidth = 1.5 * scale
        grid.move(to: NSPoint(x: CGFloat(cellW), y: 0)); grid.line(to: NSPoint(x: CGFloat(cellW), y: CGFloat(cellH * 2)))
        grid.move(to: NSPoint(x: 0, y: CGFloat(cellH))); grid.line(to: NSPoint(x: CGFloat(W), y: CGFloat(cellH)))
        grid.stroke()
        let labelFont = NSFont.systemFont(ofSize: 24 * scale, weight: .semibold)
        for (i, (v, _)) in cells.enumerated() {
            let x = CGFloat((i % 2) * cellW) + 16 * scale, y = CGFloat((2 - i / 2) * cellH) - 40 * scale
            NSAttributedString(string: v.title, attributes: [.font: labelFont, .foregroundColor: ink])
                .draw(at: NSPoint(x: x, y: y))
        }
        let real = size / unitScale
        let title = "\(mm(real.x).dropLast(3)) × \(mm(real.y).dropLast(3)) × \(mm(real.z))   (width × depth × height)"
        let tFont = NSFont.systemFont(ofSize: 26 * scale, weight: .medium)
        let t = NSAttributedString(string: title, attributes: [.font: tFont, .foregroundColor: ink])
        let ts = t.size()
        t.draw(at: NSPoint(x: (CGFloat(W) - ts.width) / 2, y: CGFloat(cellH * 2) + (CGFloat(titleH) - ts.height) / 2))
        NSGraphicsContext.restoreGraphicsState()
        return ctx.makeImage()
    }
}
