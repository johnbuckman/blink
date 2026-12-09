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

/// An STL model to turn around: drag to rotate, scroll or pinch to zoom, ⌥-drag (or
/// two-finger drag) to move it. Fit (⌘0) puts it back to the opening view. Z is up, as
/// in slicers and CAD.
@objc(BlinkSTLViewer) final class STLViewer: NSObject, BlinkPlugin {
    private let container = NSView()
    private let scnView = SCNView()
    private let info = NSTextField(labelWithString: "")
    private let cameraNode = SCNNode()
    private var homeTransform = SCNMatrix4Identity
    private var homeFOV: CGFloat = 35

    var view: NSView { container }
    var preferredSize: NSSize { NSSize(width: 1000, height: 750) }
    var supportsZoom: Bool { true }

    required init(url: URL) {
        super.init()
        let scene = SCNScene()
        scnView.scene = scene
        scnView.allowsCameraControl = true
        scnView.defaultCameraController.interactionMode = .orbitTurntable
        scnView.defaultCameraController.inertiaEnabled = true
        scnView.antialiasingMode = .multisampling4X
        scnView.backgroundColor = NSColor(white: 0.16, alpha: 1)

        guard let mesh = STLMesh.read(url) else {
            info.stringValue = "Not an STL file Blink can read"
            layout()
            return
        }
        let (lo, hi) = mesh.bounds
        let size = hi - lo
        let centre = (lo + hi) / 2

        let material = SCNMaterial()
        material.lightingModel = .blinn
        material.diffuse.contents = NSColor(calibratedRed: 0.78, green: 0.80, blue: 0.84, alpha: 1)
        material.specular.contents = NSColor(white: 0.35, alpha: 1)
        material.shininess = 0.3
        material.isDoubleSided = true          // open or inside-out meshes still show
        let geometry = mesh.geometry()
        geometry.materials = [material]

        // Centred on the origin, Z up turned to SceneKit's Y up.
        let model = SCNNode(geometry: geometry)
        model.position = SCNVector3(-CGFloat(centre.x), -CGFloat(centre.y), -CGFloat(centre.z))
        let upright = SCNNode()
        upright.eulerAngles.x = -.pi / 2
        upright.addChildNode(model)
        scene.rootNode.addChildNode(upright)

        // Soft light all round, plus a key light that travels with the camera.
        let ambient = SCNNode()
        ambient.light = SCNLight()
        ambient.light?.type = .ambient
        ambient.light?.intensity = 350
        scene.rootNode.addChildNode(ambient)
        let key = SCNNode()
        key.light = SCNLight()
        key.light?.type = .directional
        key.light?.intensity = 900
        key.eulerAngles = SCNVector3(-0.4, 0.5, 0)

        // A three-quarter view from the front, above, at a distance that fits the whole model.
        let radius = max(CGFloat(simd_length(size)) / 2, 0.001)
        let camera = SCNCamera()
        camera.fieldOfView = homeFOV
        camera.zNear = Double(radius) / 100
        camera.zFar = Double(radius) * 100
        cameraNode.camera = camera
        cameraNode.addChildNode(key)
        let distance = radius / sin(homeFOV / 2 * .pi / 180) * 1.1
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
        layout()
    }

    private func layout() {
        info.font = .systemFont(ofSize: 12, weight: .medium)
        info.textColor = NSColor(white: 0.9, alpha: 1)
        info.drawsBackground = true
        info.backgroundColor = NSColor(white: 0, alpha: 0.45)
        info.isBezeled = false
        for v in [scnView, info] as [NSView] {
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
}
