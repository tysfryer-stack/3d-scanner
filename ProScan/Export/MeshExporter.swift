import Foundation
import ModelIO
import simd

/// Converts the scanned USDZ into print-ready geometry.
///
/// Print space: millimetres, Z-up, centred on X/Y, sitting on the bed (min Z = 0).
/// Object Capture models are real-world scale in metres with Y-up.
enum MeshExporter {
    enum ExportError: LocalizedError {
        case noGeometry
        var errorDescription: String? { "The model contains no triangle geometry." }
    }

    /// Flat triangle list: every 3 points form one triangle.
    typealias Triangles = [SIMD3<Float>]

    // MARK: Load

    static func loadPrintMesh(from url: URL) throws -> Triangles {
        let asset = MDLAsset(url: url)
        let meshes = asset.childObjects(of: MDLMesh.self).compactMap { $0 as? MDLMesh }
        var tris: Triangles = []

        for mesh in meshes {
            let world = MDLTransform.globalTransform(with: mesh, atTime: 0)
            guard let positions = mesh.vertexAttributeData(
                forAttributeNamed: MDLVertexAttributePosition, as: .float3) else { continue }
            let base = positions.dataStart
            let stride = positions.stride

            func vertex(_ i: Int) -> SIMD3<Float> {
                let p = base.advanced(by: i * stride).assumingMemoryBound(to: Float.self)
                let w = world * SIMD4<Float>(p[0], p[1], p[2], 1)
                // metres Y-up → millimetres Z-up (rotate +90° about X: keeps winding)
                return SIMD3<Float>(w.x, -w.z, w.y) * 1000
            }

            let submeshes = (mesh.submeshes as? [MDLSubmesh]) ?? []
            for sub in submeshes where sub.geometryType == .triangles {
                let buffer = sub.indexBuffer(asIndexType: .uInt32)
                let map = buffer.map()
                let indices = map.bytes.assumingMemoryBound(to: UInt32.self)
                tris.reserveCapacity(tris.count + sub.indexCount)
                for i in 0..<sub.indexCount {
                    tris.append(vertex(Int(indices[i])))
                }
            }
        }

        guard tris.count >= 3 else { throw ExportError.noGeometry }
        return placeOnBed(tris)
    }

    // MARK: Transform

    static func bounds(_ t: Triangles) -> (min: SIMD3<Float>, max: SIMD3<Float>) {
        var lo = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var hi = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        for p in t {
            lo = simd_min(lo, p)
            hi = simd_max(hi, p)
        }
        return (lo, hi)
    }

    static func size(_ t: Triangles) -> SIMD3<Float> {
        let b = bounds(t)
        return b.max - b.min
    }

    static func placeOnBed(_ t: Triangles) -> Triangles {
        let b = bounds(t)
        let offset = SIMD3<Float>((b.min.x + b.max.x) / 2, (b.min.y + b.max.y) / 2, b.min.z)
        return t.map { $0 - offset }
    }

    /// Uniformly scales so the model is `height` mm tall (stays on the bed).
    static func scaled(_ t: Triangles, toHeight height: Float) -> Triangles {
        let h = size(t).z
        guard h > 0, height > 0 else { return t }
        let k = height / h
        return placeOnBed(t.map { $0 * k })
    }

    // MARK: Write

    static func exportURL(name: String, ext: String) -> URL {
        let safe = name.components(separatedBy: CharacterSet.alphanumerics.union(.init(charactersIn: " -_")).inverted)
            .joined()
            .trimmingCharacters(in: .whitespaces)
        let file = (safe.isEmpty ? "scan" : safe) + "." + ext
        return FileManager.default.temporaryDirectory.appendingPathComponent(file)
    }

    /// Binary STL, little-endian, millimetres. Writes straight into one buffer.
    static func writeSTL(_ t: Triangles, to url: URL, header: String = "ProScan 3D export (mm)") throws {
        let count = t.count / 3
        var data = Data(count: 84 + count * 50)
        data.withUnsafeMutableBytes { raw in
            for (i, byte) in header.utf8.prefix(80).enumerated() { raw[i] = byte }
            raw.storeBytes(of: UInt32(count).littleEndian, toByteOffset: 80, as: UInt32.self)
            var o = 84
            func put(_ v: SIMD3<Float>) {
                raw.storeBytes(of: v.x.bitPattern.littleEndian, toByteOffset: o, as: UInt32.self)
                raw.storeBytes(of: v.y.bitPattern.littleEndian, toByteOffset: o + 4, as: UInt32.self)
                raw.storeBytes(of: v.z.bitPattern.littleEndian, toByteOffset: o + 8, as: UInt32.self)
                o += 12
            }
            for i in 0..<count {
                let a = t[i * 3], b = t[i * 3 + 1], c = t[i * 3 + 2]
                let n = simd_cross(b - a, c - a)
                let len = simd_length(n)
                put(len > 0 ? n / len : .zero)
                put(a); put(b); put(c)
                o += 2 // attribute bytes, already zero
            }
        }
        try data.write(to: url, options: .atomic)
    }

    /// Reads a binary STL back into a triangle list (much faster than reloading the USDZ).
    static func readSTL(_ url: URL) throws -> Triangles {
        let data = try Data(contentsOf: url, options: .alwaysMapped)
        guard data.count >= 84 else { throw ExportError.noGeometry }
        let tris: Triangles = data.withUnsafeBytes { raw in
            func float(_ o: Int) -> Float {
                Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: o, as: UInt32.self)))
            }
            let count = Int(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 80, as: UInt32.self)))
            guard raw.count >= 84 + count * 50 else { return [] }
            var t = Triangles()
            t.reserveCapacity(count * 3)
            for i in 0..<count {
                var o = 84 + i * 50 + 12 // skip the normal
                for _ in 0..<3 {
                    t.append(SIMD3<Float>(float(o), float(o + 4), float(o + 8)))
                    o += 12
                }
            }
            return t
        }
        guard tris.count >= 3 else { throw ExportError.noGeometry }
        return tris
    }

    // MARK: Cache

    struct MeshInfo: Codable {
        var width: Float
        var depth: Float
        var height: Float
        var triangles: Int
        var size: SIMD3<Float> { SIMD3(width, depth, height) }
    }

    /// Builds the print-ready STL + size info once per model, then reuses it.
    @discardableResult
    static func prepare(_ scan: Scan) throws -> MeshInfo {
        if FileManager.default.fileExists(atPath: scan.printSTLURL.path),
           let data = try? Data(contentsOf: scan.meshInfoURL),
           let info = try? JSONDecoder().decode(MeshInfo.self, from: data) {
            return info
        }
        let tris = try loadPrintMesh(from: scan.modelURL)
        try writeSTL(tris, to: scan.printSTLURL, header: "ProScan: \(scan.name) (mm)")
        let s = size(tris)
        let info = MeshInfo(width: s.x, depth: s.y, height: s.z, triangles: tris.count / 3)
        try JSONEncoder().encode(info).write(to: scan.meshInfoURL, options: .atomic)
        return info
    }

    static func clearCache(_ scan: Scan) {
        try? FileManager.default.removeItem(at: scan.printSTLURL)
        try? FileManager.default.removeItem(at: scan.meshInfoURL)
        try? FileManager.default.removeItem(at: scan.folder.appendingPathComponent("print-original.stl"))
    }

    /// Geometry-only OBJ with shared vertices, millimetres, Z-up.
    static func writeOBJ(_ t: Triangles, to url: URL) throws {
        var index: [SIMD3<Float>: Int] = [:]
        var verts: [SIMD3<Float>] = []
        var faces: [Int] = []
        faces.reserveCapacity(t.count)
        for p in t {
            if let i = index[p] {
                faces.append(i)
            } else {
                index[p] = verts.count
                faces.append(verts.count)
                verts.append(p)
            }
        }
        var s = "# ProScan 3D export – units: mm, Z-up\n"
        s.reserveCapacity(verts.count * 32 + faces.count * 8)
        for v in verts {
            s += "v \(v.x) \(v.y) \(v.z)\n"
        }
        for f in Swift.stride(from: 0, to: faces.count, by: 3) {
            s += "f \(faces[f] + 1) \(faces[f + 1] + 1) \(faces[f + 2] + 1)\n"
        }
        try s.write(to: url, atomically: true, encoding: .utf8)
    }

    /// Zips a folder (e.g. the capture photos) using the system's built-in zipper.
    static func zipFolder(_ folder: URL, name: String) throws -> URL {
        var coordError: NSError?
        var copyError: Error?
        var result: URL?
        NSFileCoordinator().coordinate(readingItemAt: folder, options: .forUploading, error: &coordError) { zipped in
            let dest = exportURL(name: name, ext: "zip")
            try? FileManager.default.removeItem(at: dest)
            do {
                try FileManager.default.copyItem(at: zipped, to: dest)
                result = dest
            } catch {
                copyError = error
            }
        }
        if let coordError { throw coordError }
        if let copyError { throw copyError }
        guard let result else { throw CocoaError(.fileWriteUnknown) }
        return result
    }

    private static func append<T: FixedWidthInteger>(_ value: T, to bytes: inout [UInt8]) {
        withUnsafeBytes(of: value.littleEndian) { bytes += $0 }
    }
}
