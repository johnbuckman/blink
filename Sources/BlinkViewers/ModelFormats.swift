import Foundation
import AppKit
import CryptoKit
import simd

// MARK: 3MF and STEP, read into the same triangle list as STL

extension STLMesh {
    /// What opening a model file gives: the triangles at once, a reason it can't be
    /// read, or (for STEP) a slower conversion to run off the main thread.
    enum Source {
        case ready(STLMesh)
        case failed(String)
        case convert(() -> Result<STLMesh, ModelError>)
    }

    struct ModelError: Error { let message: String }

    static func isSTEP(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return ext == "step" || ext == "stp" || ext == "p21"
    }

    static func source(_ url: URL) -> Source {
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

    /// A Wavefront OBJ file: `v` lines are points, `f` lines faces (any number of corners,
    /// each `v`, `v/vt`, `v//vn` or `v/vt/vn`, counted from 1, or from the end when negative).
    /// Faces with more than three corners are fanned into triangles. Materials and textures
    /// are left out. OBJ has no units and no fixed up axis: most programs write Y up, but
    /// 3D-printing and CAD tools write Z up, and the comment at the top usually names the tool.
    static func readOBJ(_ url: URL) -> STLMesh? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), !data.isEmpty else { return nil }
        var points: [SIMD3<Float>] = []
        var mesh = STLMesh()
        var corners: [Int] = []
        let ok: Bool = data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: CChar.self) else { return false }
            let n = raw.count
            // Compiled Windows .obj files share the extension: give up on anything binary.
            for i in 0..<min(n, 512) where base[i] == 0 { return false }
            var i = 0
            func skipSpaces() { while i < n, base[i] == 32 || base[i] == 9 { i += 1 } }
            func endOfLine() { while i < n, base[i] != 10, base[i] != 13 { i += 1 } }
            func number() -> Float? {
                skipSpaces()
                var end: UnsafeMutablePointer<CChar>?
                let start = UnsafeMutablePointer(mutating: base + i)
                let v = strtof(start, &end)
                guard let end, end > start else { return nil }
                i += end - start
                return v
            }
            while i < n {
                skipSpaces()
                if i + 1 < n, base[i] == 118, base[i + 1] == 32 || base[i + 1] == 9 {           // "v "
                    i += 2
                    if let x = number(), let y = number(), let z = number() { points.append(SIMD3(x, y, z)) }
                } else if i + 1 < n, base[i] == 102, base[i + 1] == 32 || base[i + 1] == 9 {    // "f "
                    i += 2
                    corners.removeAll(keepingCapacity: true)
                    while true {
                        skipSpaces()
                        guard i < n, base[i] != 10, base[i] != 13, base[i] != 35 else { break }
                        var end: UnsafeMutablePointer<CChar>?
                        let start = UnsafeMutablePointer(mutating: base + i)
                        let v = strtol(start, &end, 10)
                        guard let end, end > start else { break }
                        i += end - start
                        while i < n, base[i] == 47 || (base[i] >= 48 && base[i] <= 57) || base[i] == 45 { i += 1 }  // "/vt/vn"
                        let index = v < 0 ? points.count + v : v - 1
                        if index >= 0, index < points.count { corners.append(index) }
                    }
                    if corners.count >= 3 {
                        for k in 1..<(corners.count - 1) {
                            mesh.vertices.append(points[corners[0]])
                            mesh.vertices.append(points[corners[k]])
                            mesh.vertices.append(points[corners[k + 1]])
                        }
                    }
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
        return mesh
    }

    // MARK: 3MF

    /// The build items of a 3MF file (a zip of XML), with their components and transforms
    /// applied, in millimetres. Handles slicer files that keep each object in its own part
    /// of the zip (Bambu Studio, PrusaSlicer).
    static func read3MF(_ url: URL) -> STLMesh? {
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
    struct Component { let objectID: String; let transform: simd_float4x4; let path: String? }
    struct Object { var vertices: [SIMD3<Float>] = []; var triangles: [(Int, Int, Int)] = []; var components: [Component] = [] }
    struct Item { let objectID: String; let transform: simd_float4x4 }

    var objects: [String: Object] = [:]
    var items: [Item] = []
    var unitScale: Float = 1
    var title = ""
    private var current: String?
    private var object = Object()
    private var inTitle = false

    init(_ data: Data) {
        super.init()
        let parser = XMLParser(data: data)
        parser.delegate = self
        parser.parse()
    }

    /// 3MF's transform: twelve numbers, a 4×3 matrix applied to row vectors.
    static func matrix(_ s: String?) -> simd_float4x4 {
        guard let s else { return matrix_identity_float4x4 }
        let n = s.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" }).compactMap { Float($0) }
        guard n.count == 12 else { return matrix_identity_float4x4 }
        return simd_float4x4(columns: (SIMD4(n[0], n[1], n[2], 0), SIMD4(n[3], n[4], n[5], 0),
                                       SIMD4(n[6], n[7], n[8], 0), SIMD4(n[9], n[10], n[11], 1)))
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName q: String?,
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

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inTitle { title += string }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName q: String?) {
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
enum STEPConverter {
    static var freecad: URL? {
        var apps: [URL] = []
        if let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "org.freecad.FreeCAD") { apps.append(u) }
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
        let hash = SHA256.hash(data: Data(key.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        return cacheDir.appendingPathComponent(hash + ".stl")
    }

    /// Fusion 360 and SolidWorks model with Y up; most others (and 3D printing) with Z up.
    /// The header's originating system says which program wrote the file.
    static func yUp(_ url: URL) -> Bool {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? fh.close() }
        let head = String(decoding: (try? fh.read(upToCount: 4096)) ?? Data(), as: UTF8.self).lowercased()
        guard let end = head.range(of: "endsec") else { return false }
        let header = head[..<end.lowerBound]
        return ["autodesk", "fusion", "solidworks", "inventor"].contains { header.contains($0) }
    }

    static func cached(_ url: URL) -> URL? {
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
    static var helper: URL? {
        let candidates = [
            Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/blink-step"),
            Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("blink-step"),
        ].compactMap { $0 }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// Either way of reading STEP is there.
    static var available: Bool { helper != nil || freecad != nil }

    static func convert(_ url: URL) -> Result<STLMesh, STLMesh.ModelError> {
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
