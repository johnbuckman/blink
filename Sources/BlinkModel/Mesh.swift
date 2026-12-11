import Foundation
#if canImport(simd)
import simd
#endif

// MARK: STL

package struct STLMesh {
    package init() {}
    package var vertices: [SIMD3<Float>] = []      // three per triangle
    package var name = ""
    /// The file was drawn with Y up (as Fusion 360 and SolidWorks do), not Z.
    package var yUp = false
    /// Smooth-shading normals, one per corner, when the file has them (OBJ).
    package var normals: [SIMD3<Float>]?
    /// The file's own colours and pictures, if it has any (OBJ).
    package var appearance: MeshAppearance?

    /// Turned so Y-up becomes Z-up: +90° about X, the front (+Z) ending up at -Y.
    package var yUpToZUp: STLMesh {
        var m = self
        m.vertices = vertices.map { SIMD3($0.x, -$0.z, $0.y) }
        m.normals = normals?.map { SIMD3($0.x, -$0.z, $0.y) }
        return m
    }

    package var triangleCount: Int { vertices.count / 3 }

    package var bounds: (min: SIMD3<Float>, max: SIMD3<Float>) {
        guard var lo = vertices.first else { return (.zero, .zero) }
        var hi = lo
        for v in vertices { lo = simd_min(lo, v); hi = simd_max(hi, v) }
        return (lo, hi)
    }

    package static func read(_ url: URL) -> STLMesh? {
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
}

package struct MeshAppearance {
    package struct Material {
        package var name: String
        package var colour = SIMD3<Float>(0.8, 0.8, 0.8)      // sRGB, multiplied with the picture
        package var texture: URL?
        package var shininess: Float = 0                      // OBJ's Ns, 0–1000
        package init(name: String, colour: SIMD3<Float> = SIMD3(0.8, 0.8, 0.8), texture: URL? = nil, shininess: Float = 0) {
            self.name = name; self.colour = colour; self.texture = texture; self.shininess = shininess
        }
    }
    package var materials: [Material] = [Material(name: "default")]
    /// Which material each triangle uses.
    package var triangleMaterial: [UInt16] = []
    package init() {}
    /// Picture position for each corner, (0, 0) at the picture's top left.
    package var uvs: [SIMD2<Float>]?
    /// A colour for each corner (RGBA, red in the low byte), as scans have.
    package var colours: [UInt32]?
}

// MARK: Edges

extension STLMesh {
    /// Sharp edges (faces meeting at more than `degrees`) and open edges, as line segments:
    /// two points each, nudged a hair outwards so they draw on top of the faces.
    package func sharpEdges(degrees: Float = 30, nudge: Float) -> [SIMD3<Float>] {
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
