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

    /// Binary STL, little-endian, millimetres.
    static func writeSTL(_ t: Triangles, to url: URL, header: String = "ProScan 3D export (mm)") throws {
        let count = t.count / 3
        var bytes = [UInt8]()
        bytes.reserveCapacity(84 + count * 50)

        var head = Array(header.utf8.prefix(80))
        head += Array(repeating: 0, count: 80 - head.count)
        bytes += head
        append(UInt32(count), to: &bytes)

        for i in 0..<count {
            let a = t[i * 3], b = t[i * 3 + 1], c = t[i * 3 + 2]
            var n = simd_cross(b - a, c - a)
            let len = simd_length(n)
            n = len > 0 ? n / len : .zero
            for v in [n, a, b, c] {
                append(v.x.bitPattern, to: &bytes)
                append(v.y.bitPattern, to: &bytes)
                append(v.z.bitPattern, to: &bytes)
            }
            append(UInt16(0), to: &bytes)
        }
        try Data(bytes).write(to: url, options: .atomic)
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
