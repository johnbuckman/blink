import AppKit
import SceneKit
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

/// How an STL model is lit and drawn.
enum STLLook: Int, CaseIterable {
    /// Plain shading, no shadows: instant on any model.
    case fast
    /// Physically based material, image-based light, a soft shadow on the floor and
    /// ambient occlusion, so creases and holes read.
    case shaded
    /// Shaded, plus key, fill and rim lights, crisper shadows and extra anti-aliasing.
    case studio

    var title: String { ["Fast", "Shaded", "Studio"][rawValue] }

    init?(name: String) {
        guard let l = Self.allCases.first(where: { $0.title.lowercased() == name.lowercased() }) else { return nil }
        self = l
    }

    static var saved: STLLook {
        get { STLLook(rawValue: UserDefaults.standard.integer(forKey: "STLLook")) ?? .fast }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "STLLook") }
    }
}

/// An STL model to turn around: drag to rotate, scroll or pinch to zoom, ⌥-drag (or
/// two-finger drag) to move it. Fit (⌘0) puts it back to the opening view. Z is up, as
/// in slicers and CAD. Fast / Shaded / Studio picks how it's lit (remembered).
@objc(BlinkSTLViewer) final class STLViewer: NSObject, BlinkPlugin {
    private let container = NSView()
    private let scnView = SCNView()
    private let info = NSTextField(labelWithString: "")
    private let lookControl = NSSegmentedControl(labels: STLLook.allCases.map(\.title), trackingMode: .selectOne,
                                                 target: nil, action: nil)
    private let scene = SCNScene()
    private let cameraNode = SCNNode()
    private let material = SCNMaterial()
    /// Lights and floor added for the current look, removed when it changes.
    private var lookNodes: [SCNNode] = []
    private var homeTransform = SCNMatrix4Identity
    private var homeFOV: CGFloat = 35
    private var radius: CGFloat = 1
    private var floorY: CGFloat = 0
    private(set) var look = STLLook.fast

    var view: NSView { container }
    var preferredSize: NSSize { NSSize(width: 1000, height: 750) }
    var supportsZoom: Bool { true }

    required init(url: URL) {
        super.init()
        scnView.scene = scene
        scnView.allowsCameraControl = true
        scnView.defaultCameraController.interactionMode = .orbitTurntable
        scnView.defaultCameraController.inertiaEnabled = true
        scnView.backgroundColor = NSColor(white: 0.16, alpha: 1)

        guard let mesh = STLMesh.read(url) else {
            info.stringValue = "Not an STL file Blink can read"
            layout()
            return
        }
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
        floorY = -CGFloat(size.z) / 2

        // A three-quarter view from the front, above, at a distance that fits the whole model.
        radius = max(CGFloat(simd_length(size)) / 2, 0.001)
        let camera = SCNCamera()
        camera.fieldOfView = homeFOV
        camera.zNear = Double(radius) / 100
        camera.zFar = Double(radius) * 100
        cameraNode.camera = camera
        let distance = radius / sin(homeFOV / 2 * .pi / 180) * 0.9
        let dir = simd_normalize(SIMD3<Float>(0.55, 0.45, 0.70))
        cameraNode.position = SCNVector3(CGFloat(dir.x) * distance, CGFloat(dir.y) * distance, CGFloat(dir.z) * distance)
        cameraNode.look(at: SCNVector3Zero)
        scene.rootNode.addChildNode(cameraNode)
        scnView.pointOfView = cameraNode
        homeTransform = cameraNode.transform

        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.maximumFractionDigits = 1
        f.minimumFractionDigits = 0
        func n(_ v: Float) -> String { f.string(from: NSNumber(value: v)) ?? "\(v)" }
        let tris = NumberFormatter.localizedString(from: NSNumber(value: mesh.triangleCount), number: .decimal)
        info.stringValue = "\(n(size.x)) × \(n(size.y)) × \(n(size.z)) mm   ·   \(tris) triangles"
        apply(STLLook.saved)
        layout()
    }

    // MARK: Looks

    func apply(_ newLook: STLLook) {
        look = newLook
        lookControl.selectedSegment = newLook.rawValue
        for n in lookNodes { n.removeFromParentNode() }
        lookNodes = []
        let camera = cameraNode.camera!
        let grey = NSColor(calibratedRed: 0.78, green: 0.80, blue: 0.84, alpha: 1)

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
            material.diffuse.contents = grey
            material.specular.contents = NSColor(white: 0.35, alpha: 1)
            material.shininess = 0.3
            material.roughness.contents = nil
            material.metalness.contents = nil
            scene.lightingEnvironment.contents = nil
            camera.screenSpaceAmbientOcclusionIntensity = 0
            camera.wantsHDR = false
            scnView.antialiasingMode = .multisampling4X
            scnView.isJitteringEnabled = false
            _ = light(.ambient, 350)
            _ = light(.directional, 900, euler: SCNVector3(-0.4, 0.5, 0), parent: cameraNode)   // follows the camera

        case .shaded, .studio:
            let studio = newLook == .studio
            material.lightingModel = .physicallyBased
            material.diffuse.contents = NSColor(calibratedRed: 0.62, green: 0.64, blue: 0.68, alpha: 1)
            material.roughness.contents = 0.5
            material.metalness.contents = 0.0
            scene.lightingEnvironment.contents = Self.studioEnvironment
            scene.lightingEnvironment.intensity = studio ? 0.55 : 0.9
            camera.wantsHDR = true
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

            // A floor that shows only the shadow, just under the model.
            let floor = SCNFloor()
            floor.reflectivity = 0
            let catcher = SCNMaterial()
            catcher.lightingModel = .shadowOnly
            floor.materials = [catcher]
            let floorNode = SCNNode(geometry: floor)
            floorNode.position = SCNVector3(0, floorY - radius * 0.002, 0)
            scene.rootNode.addChildNode(floorNode)
            lookNodes.append(floorNode)
        }
    }

    /// A soft studio light to light the model by: bright overhead, a warm side, a dark floor.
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

    @objc private func lookChanged(_ sender: NSSegmentedControl) {
        guard let l = STLLook(rawValue: sender.selectedSegment) else { return }
        STLLook.saved = l
        apply(l)
    }

    private func layout() {
        info.font = .systemFont(ofSize: 12, weight: .medium)
        info.textColor = NSColor(white: 0.9, alpha: 1)
        info.drawsBackground = true
        info.backgroundColor = NSColor(white: 0, alpha: 0.45)
        info.isBezeled = false
        lookControl.target = self
        lookControl.action = #selector(lookChanged(_:))
        lookControl.controlSize = .small
        lookControl.appearance = NSAppearance(named: .darkAqua)   // readable on the dark scene in light mode too
        lookControl.setToolTip("Fast: plain shading. Shaded: soft shadow and ambient occlusion. Studio: three lights, crisper shadows.",
                               forSegment: 0)
        for v in [scnView, info, lookControl] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(v)
        }
        NSLayoutConstraint.activate([
            scnView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scnView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scnView.topAnchor.constraint(equalTo: container.topAnchor),
            scnView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            info.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 10),
            info.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -10),
            lookControl.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -10),
            lookControl.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -8),
        ])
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
    func tearDown() { scnView.scene = nil }

    // MARK: blink render

    /// Renders off screen with SceneKit's own renderer, in the requested look (or the saved one).
    func renderImage(_ request: any BlinkRenderRequest, completion: @escaping (CGImage?) -> Void) {
        if let name = request.look, let l = STLLook(name: name) { apply(l) }
        let px = request.size(natural: nil)
        let renderer = SCNRenderer(device: MTLCreateSystemDefaultDevice(), options: nil)
        renderer.scene = scene
        renderer.pointOfView = cameraNode
        scene.background.contents = scnView.backgroundColor
        let aa: SCNAntialiasingMode = look == .fast ? .multisampling4X : .multisampling8X
        let image = renderer.snapshot(atTime: 0, with: request.points(px), antialiasingMode: aa)
        completion(cgImage(image, pixels: px))
    }
}
