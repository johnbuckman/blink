import Foundation
#if canImport(AppKit)
import AppKit
#endif
#if canImport(CryptoKit)
import CryptoKit
#endif
#if canImport(simd)
import simd
#endif
#if canImport(FoundationXML)
import FoundationXML
#endif

// MARK: 3MF and STEP, read into the same triangle list as STL

extension STLMesh {
    /// What opening a model file gives: the triangles at once, a reason it can't be
    /// read, or (for STEP) a slower conversion to run off the main thread.
    package enum Source {
        case ready(STLMesh)
        case failed(String)
        case convert(() -> Result<STLMesh, ModelError>)
    }

    package struct ModelError: Error {
        package let message: String
        package init(message: String) { self.message = message }
    }

    package static func isSTEP(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return ext == "step" || ext == "stp" || ext == "p21"
    }

    package static func source(_ url: URL) -> Source {
        if isSTEP(url) {
            if let cached = STEPConverter.cached(url), var mesh = read(cached) {
                mesh.yUp = STEPConverter.yUp(url)
                return .ready(mesh)
            }
            guard STEPConverter.available else {
                return .failed("This copy of Blink has no STEP reader (build it with tools/build-occt.sh, or install FreeCAD)")
            }
            return .convert { STEPConverter.convert(url) }
        }
        if url.pathExtension.lowercased() == "obj" {
            return readOBJ(url).map(Source.ready) ?? .failed("Not an OBJ model Blink can read")
        }
        if url.pathExtension.lowercased() == "3mf" {
            return read3MF(url).map(Source.ready) ?? .failed("Not a 3MF file Blink can read")
        }
        return read(url).map(Source.ready) ?? .failed("Not an STL file Blink can read")
    }

    // MARK: OBJ

    /// A Wavefront OBJ file: `v` lines are points (optionally with an RGB colour after
    /// them, as scanners write), `vt` texture positions, `vn` normals, `f` faces (any number
    /// of corners, each `v`, `v/vt`, `v//vn` or `v/vt/vn`, counted from 1, or from the end
    /// when negative), fanned into triangles. `usemtl` picks a material from the `.mtl`
    /// files named by `mtllib`: its colour (Kd) and picture (map_Kd). OBJ has no units and
    /// no fixed up axis: most programs write Y up, but 3D-printing and CAD tools write Z up,
    /// and the comment at the top usually names the tool.
    package static func readOBJ(_ url: URL) -> STLMesh? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), !data.isEmpty else { return nil }
        var points: [SIMD3<Float>] = []
        var pointColours: [UInt32] = []
        var texPoints: [SIMD2<Float>] = []
        var normalList: [SIMD3<Float>] = []
        var mesh = STLMesh()
        var cornerUV: [SIMD2<Float>] = []
        var cornerN: [SIMD3<Float>] = []
        var cornerC: [UInt32] = []
        var triMaterial: [UInt16] = []
        var usedUV = false, usedN = false, missingN = false
        var materialNames: [String] = ["default"]
        var materialIndex: [String: Int] = ["default": 0]
        var current = 0
        var libraries: [String] = []
        var corners: [(Int, Int, Int)] = []
        let ok: Bool = data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: CChar.self) else { return false }
            let n = raw.count
            // Compiled Windows .obj files share the extension: give up on anything binary.
            for i in 0..<min(n, 512) where base[i] == 0 { return false }
            var i = 0
            func isSpace(_ c: CChar) -> Bool { c == 32 || c == 9 }
            func skipSpaces() { while i < n, isSpace(base[i]) { i += 1 } }
            func endOfLine() { while i < n, base[i] != 10, base[i] != 13 { i += 1 } }
            func atEnd() -> Bool { i >= n || base[i] == 10 || base[i] == 13 || base[i] == 35 }
            func number() -> Float? {
                skipSpaces()
                guard !atEnd() else { return nil }
                var end: UnsafeMutablePointer<CChar>?
                let start = UnsafeMutablePointer(mutating: base + i)
                let v = strtof(start, &end)
                guard let end, end > start else { return nil }
                i += end - start
                return v
            }
            func integer() -> Int? {
                var end: UnsafeMutablePointer<CChar>?
                let start = UnsafeMutablePointer(mutating: base + i)
                let v = strtol(start, &end, 10)
                guard let end, end > start else { return nil }
                i += end - start
                return v
            }
            func restOfLine() -> String {
                skipSpaces()
                let s = i
                endOfLine()
                return String(decoding: UnsafeRawBufferPointer(start: base + s, count: i - s), as: UTF8.self)
                    .trimmingCharacters(in: .whitespaces)
            }
            func word(_ w: StaticString) -> Bool {     // the keyword at i, followed by a space
                let len = w.utf8CodeUnitCount
                guard i + len < n, isSpace(base[i + len]) else { return false }
                let p = w.utf8Start
                for k in 0..<len where UInt8(bitPattern: base[i + k]) != p[k] { return false }
                i += len
                return true
            }
            func resolve(_ v: Int, _ count: Int) -> Int { v < 0 ? count + v : v - 1 }
            while i < n {
                skipSpaces()
                if word("v") {
                    if let x = number(), let y = number(), let z = number() {
                        points.append(SIMD3(x, y, z))
                        if let r = number(), let g = number(), let b = number() {
                            let scale: Float = max(r, g, b) > 1.001 ? 1 : 255
                            func byte(_ f: Float) -> UInt32 { UInt32(min(max(f * scale, 0), 255).rounded()) }
                            while pointColours.count < points.count - 1 { pointColours.append(0xFFFF_FFFF) }
                            pointColours.append(byte(r) | byte(g) << 8 | byte(b) << 16 | 0xFF00_0000)
                        }
                    }
                } else if word("vt") {
                    if let u = number() { texPoints.append(SIMD2(u, number() ?? 0)) }
                } else if word("vn") {
                    if let x = number(), let y = number(), let z = number() { normalList.append(SIMD3(x, y, z)) }
                } else if word("f") {
                    corners.removeAll(keepingCapacity: true)
                    while true {
                        skipSpaces()
                        guard !atEnd(), let v = integer() else { break }
                        var t = 0, nn = 0
                        if i < n, base[i] == 47 {                      // "/"
                            i += 1
                            if i < n, base[i] != 47, let tv = integer() { t = tv }
                            if i < n, base[i] == 47 { i += 1; if let nv = integer() { nn = nv } }
                        }
                        while i < n, !isSpace(base[i]), base[i] != 10, base[i] != 13 { i += 1 }
                        let pi = resolve(v, points.count)
                        guard pi >= 0, pi < points.count else { continue }
                        corners.append((pi, t == 0 ? -1 : resolve(t, texPoints.count), nn == 0 ? -1 : resolve(nn, normalList.count)))
                    }
                    if corners.count >= 3 {
                        for k in 1..<(corners.count - 1) {
                            for c in [corners[0], corners[k], corners[k + 1]] {
                                mesh.vertices.append(points[c.0])
                                cornerC.append(c.0 < pointColours.count ? pointColours[c.0] : 0xFFFF_FFFF)
                                if c.1 >= 0, c.1 < texPoints.count {
                                    let t = texPoints[c.1]
                                    cornerUV.append(SIMD2(t.x, 1 - t.y))       // pictures run top down
                                    usedUV = true
                                } else { cornerUV.append(.zero) }
                                if c.2 >= 0, c.2 < normalList.count {
                                    cornerN.append(normalList[c.2])
                                    usedN = true
                                } else { cornerN.append(.zero); missingN = true }
                            }
                            triMaterial.append(UInt16(min(current, Int(UInt16.max))))
                        }
                    }
                } else if word("usemtl") {
                    let name = restOfLine()
                    if let m = materialIndex[name] { current = m } else {
                        current = materialNames.count
                        materialIndex[name] = current
                        materialNames.append(name)
                    }
                } else if word("mtllib") {
                    libraries.append(restOfLine())
                }
                endOfLine()
                while i < n, base[i] == 10 || base[i] == 13 { i += 1 }
            }
            return true
        }
        guard ok, mesh.vertices.count >= 3 else { return nil }
        let head = String(decoding: data.prefix(2048), as: UTF8.self).lowercased()
        let zUpTools = ["openscad", "prusaslicer", "slic3r", "bambu", "orcaslicer", "cura", "freecad", "solidworks", "rhino"]
        let comments = head.split(separator: "\n").filter { $0.hasPrefix("#") }.joined(separator: " ")
        mesh.yUp = !zUpTools.contains { comments.contains($0) }
        mesh.name = url.deletingPathExtension().lastPathComponent

        // Smooth shading only where the file gives every corner a normal.
        if usedN, !missingN { mesh.normals = cornerN.map { simd_length($0) > 0 ? simd_normalize($0) : $0 } }

        // Colours and pictures, if the file has any worth showing.
        let library = OBJMaterials(libraries: libraries, relativeTo: url.deletingLastPathComponent())
        var appearance = MeshAppearance()
        appearance.materials = materialNames.map { library.materials[$0] ?? MeshAppearance.Material(name: $0) }
        appearance.triangleMaterial = triMaterial
        let hasColours = !pointColours.isEmpty
        if hasColours { appearance.colours = cornerC }
        let textured = appearance.materials.contains { $0.texture != nil }
        if textured, usedUV { appearance.uvs = cornerUV }
        else { for k in appearance.materials.indices { appearance.materials[k].texture = nil } }
        let coloured = appearance.materials.contains { library.materials[$0.name] != nil }
        if hasColours || coloured || (textured && usedUV) { mesh.appearance = appearance }
        return mesh
    }

    // MARK: 3MF

    /// The build items of a 3MF file (a zip of XML), with their components and transforms
    /// applied, in millimetres. Handles slicer files that keep each object in its own part
    /// of the zip (Bambu Studio, PrusaSlicer).
    package static func read3MF(_ url: URL) -> STLMesh? {
        let rels = unzip(url, "_rels/.rels").map { String(decoding: $0, as: UTF8.self) } ?? ""
        var root = "3D/3dmodel.model"
        if let r = rels.range(of: #"Target="/?([^"]+\.model)""#, options: [.regularExpression, .caseInsensitive]) {
            root = String(rels[r]).replacingOccurrences(of: #"^Target="/?|"$"#, with: "", options: .regularExpression)
        }
        var parts: [String: ThreeMFPart] = [:]
        func part(_ path: String) -> ThreeMFPart? {
            let key = path.hasPrefix("/") ? String(path.dropFirst()) : path
            if let p = parts[key] { return p }
            guard let data = unzip(url, key) else { return nil }
            let p = ThreeMFPart(data)
            parts[key] = p
            return p
        }
        guard let main = part(root) else { return nil }
        var mesh = STLMesh()
        mesh.name = main.title

        func add(_ id: String, in p: ThreeMFPart, path: String, _ m: simd_float4x4, depth: Int) {
            guard depth < 16, let object = p.objects[id] else { return }
            let s = p.unitScale
            if !object.triangles.isEmpty {
                let v = object.vertices
                for t in object.triangles {
                    for i in [t.0, t.1, t.2] where i < v.count {
                        let q = m * SIMD4(v[i] * s, 1)
                        mesh.vertices.append(SIMD3(q.x, q.y, q.z))
                    }
                }
            }
            for c in object.components {
                let cPath = c.path ?? path
                guard let target = c.path.flatMap({ part($0) }) ?? (c.path == nil ? p : nil) else { continue }
                var t = c.transform
                t.columns.3 = SIMD4(t.columns.3.x * s, t.columns.3.y * s, t.columns.3.z * s, 1)
                add(c.objectID, in: target, path: cPath, m * t, depth: depth + 1)
            }
        }
        let items = main.items.isEmpty ? main.objects.keys.sorted().map { ThreeMFPart.Item(objectID: $0, transform: matrix_identity_float4x4) } : main.items
        for item in items {
            var t = item.transform
            let s = main.unitScale
            t.columns.3 = SIMD4(t.columns.3.x * s, t.columns.3.y * s, t.columns.3.z * s, 1)
            add(item.objectID, in: main, path: root, t, depth: 0)
        }
        return mesh.vertices.count >= 3 ? mesh : nil
    }

    /// One file from a zip, with the system's unzip (as the Excel reader does).
    private static func unzip(_ url: URL, _ entry: String) -> Data? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        p.arguments = ["-p", url.path, entry]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return p.terminationStatus == 0 && !data.isEmpty ? data : nil
    }
}

/// One .model part of a 3MF file: its objects (meshes or groups of components) and build items.
private final class ThreeMFPart: NSObject, XMLParserDelegate {
    package struct Component { let objectID: String; let transform: simd_float4x4; let path: String? }
    package struct Object { var vertices: [SIMD3<Float>] = []; var triangles: [(Int, Int, Int)] = []; var components: [Component] = [] }
    package struct Item { let objectID: String; let transform: simd_float4x4 }

    package var objects: [String: Object] = [:]
    package var items: [Item] = []
    package var unitScale: Float = 1
    package var title = ""
    private var current: String?
    private var object = Object()
    private var inTitle = false

    package init(_ data: Data) {
        super.init()
        let parser = XMLParser(data: data)
        parser.delegate = self
        parser.parse()
    }

    /// 3MF's transform: twelve numbers, a 4×3 matrix applied to row vectors.
    package static func matrix(_ s: String?) -> simd_float4x4 {
        guard let s else { return matrix_identity_float4x4 }
        let n = s.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" }).compactMap { Float($0) }
        guard n.count == 12 else { return matrix_identity_float4x4 }
        return simd_float4x4(columns: (SIMD4(n[0], n[1], n[2], 0), SIMD4(n[3], n[4], n[5], 0),
                                       SIMD4(n[6], n[7], n[8], 0), SIMD4(n[9], n[10], n[11], 1)))
    }

    package func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName q: String?,
                attributes a: [String: String] = [:]) {
        let local = name.split(separator: ":").last.map(String.init) ?? name
        switch local {
        case "model":
            switch a["unit"]?.lowercased() {
            case "micron": unitScale = 0.001
            case "centimeter": unitScale = 10
            case "inch": unitScale = 25.4
            case "foot": unitScale = 304.8
            case "meter": unitScale = 1000
            default: unitScale = 1
            }
        case "object":
            current = a["id"]
            object = Object()
        case "vertex":
            if let x = Float(a["x"] ?? ""), let y = Float(a["y"] ?? ""), let z = Float(a["z"] ?? "") {
                object.vertices.append(SIMD3(x, y, z))
            }
        case "triangle":
            if let a1 = Int(a["v1"] ?? ""), let a2 = Int(a["v2"] ?? ""), let a3 = Int(a["v3"] ?? "") {
                object.triangles.append((a1, a2, a3))
            }
        case "component":
            if let id = a["objectid"] {
                let path = a.first(where: { $0.key == "p:path" || $0.key.hasSuffix(":path") || $0.key == "path" })?.value
                object.components.append(Component(objectID: id, transform: Self.matrix(a["transform"]), path: path))
            }
        case "item":
            if let id = a["objectid"] { items.append(Item(objectID: id, transform: Self.matrix(a["transform"]))) }
        case "metadata":
            inTitle = a["name"] == "Title"
        default: break
        }
    }

    package func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inTitle { title += string }
    }

    package func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName q: String?) {
        let local = name.split(separator: ":").last.map(String.init) ?? name
        if local == "object", let id = current {
            objects[id] = object
            current = nil
        } else if local == "metadata" {
            inTitle = false
        }
    }
}

// MARK: STEP, by way of FreeCAD

/// STEP holds exact CAD surfaces, not triangles. FreeCAD (if installed) turns them into
/// a fine STL, kept in Blink's cache so the next opening is instant.
package enum STEPConverter {
    package static var freecad: URL? {
        var apps: [URL] = []
        #if canImport(AppKit)
        if let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "org.freecad.FreeCAD") { apps.append(u) }
        #else
        for dir in (ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/usr/local/bin").split(separator: ":") {
            let exe = URL(fileURLWithPath: String(dir)).appendingPathComponent("freecadcmd")
            if FileManager.default.isExecutableFile(atPath: exe.path) { return exe }
        }
        #endif
        apps += ["/Applications/FreeCAD.app", NSHomeDirectory() + "/Applications/FreeCAD.app"].map { URL(fileURLWithPath: $0) }
        for app in apps {
            for name in ["freecadcmd", "FreeCADCmd"] {
                let exe = app.appendingPathComponent("Contents/Resources/bin/\(name)")
                if FileManager.default.isExecutableFile(atPath: exe.path) { return exe }
            }
        }
        return nil
    }

    private static var cacheDir: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("com.decentespresso.blink/step", isDirectory: true)
    }

    /// The cache file for this STEP file as it is now (path, size and modification date).
    private static func cacheURL(_ url: URL) -> URL? {
        guard let a = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = a[.size] as? Int, let date = a[.modificationDate] as? Date else { return nil }
        let key = "\(url.standardizedFileURL.path)|\(size)|\(date.timeIntervalSince1970)|\(helper != nil ? "occt1" : "fc1")"
        #if canImport(CryptoKit)
        let hash = SHA256.hash(data: Data(key.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        #else
        var h: UInt64 = 0xcbf29ce484222325, h2: UInt64 = 0x84222325cbf29ce4     // two FNV-1a passes
        for b in key.utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3; h2 = (h2 ^ UInt64(b)) &* 0x100000001b3 }
        let hash = String(h, radix: 16) + String(h2 & 0xffffff, radix: 16)
        #endif
        return cacheDir.appendingPathComponent(hash + ".stl")
    }

    /// Fusion 360 and SolidWorks model with Y up; most others (and 3D printing) with Z up.
    /// The header's originating system says which program wrote the file.
    package static func yUp(_ url: URL) -> Bool {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? fh.close() }
        let head = String(decoding: (try? fh.read(upToCount: 4096)) ?? Data(), as: UTF8.self).lowercased()
        guard let end = head.range(of: "endsec") else { return false }
        let header = head[..<end.lowerBound]
        return ["autodesk", "fusion", "solidworks", "inventor"].contains { header.contains($0) }
    }

    package static func cached(_ url: URL) -> URL? {
        guard let c = cacheURL(url), FileManager.default.fileExists(atPath: c.path) else { return nil }
        return c
    }

    private static let script = """
    import os, Part, MeshPart
    src = os.environ["BLINK_STEP_IN"]; dst = os.environ["BLINK_STEP_OUT"]
    shape = Part.read(src)
    diag = shape.BoundBox.DiagonalLength or 1.0
    mesh = MeshPart.meshFromShape(Shape=shape, LinearDeflection=diag * 0.0003, AngularDeflection=0.1, Relative=False)
    mesh.write(dst)
    print("BLINK-OK", mesh.CountFacets)
    """

    /// Blink's own STEP reader, built from OpenCASCADE (tools/blink-step.cpp), in
    /// Contents/Helpers; or next to the executable in a development build.
    package static var helper: URL? {
        let candidates = [
            Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/blink-step"),
            Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("blink-step"),
            // Linux: next to the real executable (a symlink in ~/bin points at it).
            URL(fileURLWithPath: "/proc/self/exe").resolvingSymlinksInPath().deletingLastPathComponent().appendingPathComponent("blink-step"),
        ].compactMap { $0 }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// Either way of reading STEP is there.
    package static var available: Bool { helper != nil || freecad != nil }

    package static func convert(_ url: URL) -> Result<STLMesh, STLMesh.ModelError> {
        guard let out = cacheURL(url) else { return .failure(.init(message: "Can't read the STEP file")) }
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let tmp = out.deletingPathExtension().appendingPathExtension("tmp.stl")
        let p = Process()
        let who: String
        if let helper {
            who = "Blink"
            p.executableURL = helper
            p.arguments = [url.path, tmp.path]
        } else if let exe = freecad {
            who = "FreeCAD"
            let scriptURL = cacheDir.appendingPathComponent("step2stl.py")
            try? script.write(to: scriptURL, atomically: true, encoding: .utf8)
            p.executableURL = exe
            p.arguments = [scriptURL.path]
            var env = ProcessInfo.processInfo.environment
            env["BLINK_STEP_IN"] = url.path
            env["BLINK_STEP_OUT"] = tmp.path
            p.environment = env
        } else {
            return .failure(.init(message: "Blink's STEP reader is missing"))
        }
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return .failure(.init(message: "Couldn't run \(who == "Blink" ? "the STEP reader" : "FreeCAD")")) }
        let log = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        guard log.contains("BLINK-OK"), var mesh = STLMesh.read(tmp) else {
            try? FileManager.default.removeItem(at: tmp)
            return .failure(.init(message: "\(who == "Blink" ? "Blink" : "FreeCAD") couldn't read this STEP file"))
        }
        try? FileManager.default.removeItem(at: out)
        try? FileManager.default.moveItem(at: tmp, to: out)
        mesh.yUp = yUp(url)
        return .success(mesh)
    }
}

// MARK: OBJ materials

/// The materials in an OBJ file's `.mtl` libraries: colour (Kd), picture (map_Kd), shine (Ns).
package struct OBJMaterials {
    package var materials: [String: MeshAppearance.Material] = [:]

    package init(libraries: [String], relativeTo dir: URL) {
        for lib in libraries {
            guard let url = Self.find(lib, in: dir),
                  let text = (try? String(contentsOf: url, encoding: .utf8)) ?? (try? String(contentsOf: url, encoding: .isoLatin1))
            else { continue }
            var current: MeshAppearance.Material?
            func finish() { if let c = current { materials[c.name] = c } }
            for raw in text.split(whereSeparator: \.isNewline) {
                let line = raw.trimmingCharacters(in: .whitespaces)
                guard !line.hasPrefix("#"), let key = line.split(separator: " ", maxSplits: 1).first else { continue }
                let rest = line.dropFirst(key.count).trimmingCharacters(in: .whitespaces)
                let nums = rest.split(whereSeparator: { $0 == " " || $0 == "\t" }).compactMap { Float($0) }
                switch key.lowercased() {
                case "newmtl":
                    finish()
                    current = MeshAppearance.Material(name: rest)
                case "kd" where nums.count >= 3:
                    current?.colour = SIMD3(nums[0], nums[1], nums[2])
                case "ns" where !nums.isEmpty:
                    current?.shininess = nums[0]
                case "map_kd":
                    current?.texture = Self.find(Self.fileName(rest), in: url.deletingLastPathComponent())
                default: break
                }
            }
            finish()
        }
        // A picture carries the colour: OBJ exporters often write a grey Kd beside it.
        for (k, m) in materials where m.texture != nil { materials[k]?.colour = SIMD3(repeating: 1) }
    }

    /// The file name at the end of a map_Kd line, after any options (-s 1 1 1, -clamp on…).
    package static func fileName(_ rest: String) -> String {
        var tokens = rest.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        while let t = tokens.first, t.hasPrefix("-"), tokens.count > 1 {
            tokens.removeFirst()
            while let a = tokens.first, tokens.count > 1, Float(a) != nil || a == "on" || a == "off" { tokens.removeFirst() }
        }
        return tokens.joined(separator: " ")
    }

    /// A file named in an OBJ or MTL file: relative to it, Windows paths allowed, and failing
    /// that, a file of the same name (any case) in the same folder.
    package static func find(_ name: String, in dir: URL) -> URL? {
        let clean = name.replacingOccurrences(of: "\\", with: "/").trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
        guard !clean.isEmpty else { return nil }
        let fm = FileManager.default
        let direct = clean.hasPrefix("/") ? URL(fileURLWithPath: clean) : dir.appendingPathComponent(clean)
        if fm.fileExists(atPath: direct.path) { return direct }
        let base = (clean as NSString).lastPathComponent.lowercased()
        let files = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
        return files.first { $0.lowercased() == base }.map { dir.appendingPathComponent($0) }
    }
}
