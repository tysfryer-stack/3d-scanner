import Foundation
import simd

/// Removes the background (table, floor, stray bits) from a scanned mesh.
/// Works in print space: millimetres, Z-up, model sitting on the bed (min Z = 0).
enum MeshCleaner {
    typealias Triangles = MeshExporter.Triangles

    struct Options: Equatable {
        /// Everything below this height (mm above the lowest point) is cut off.
        var cutBelow: Float = 0
        /// Only keep geometry within this distance (mm) of the object's centre. nil = no limit.
        var radius: Float? = nil
        /// Keep only the biggest connected piece (drops leftover table bits and floaters).
        var keepLargestPart: Bool = true
    }

    // MARK: Auto-detect the table

    /// Finds the flat surface the object sits on and returns a cut height just above it.
    /// Returns 0 if no clear table/floor is found.
    static func detectTableHeight(_ t: Triangles) -> Float {
        let height = MeshExporter.size(t).z
        guard height > 1, t.count >= 3 else { return 0 }
        let searchTop = height * 0.4       // the table is in the bottom 40%
        let binSize: Float = 1             // 1 mm slices
        let binCount = Int(searchTop / binSize) + 1
        var flatArea = [Float](repeating: 0, count: binCount)
        var totalUp: Float = 0

        for i in Swift.stride(from: 0, to: t.count - 2, by: 3) {
            let a = t[i], b = t[i + 1], c = t[i + 2]
            let cross = simd_cross(b - a, c - a)
            let area2 = simd_length(cross)
            guard area2 > 0 else { continue }
            let n = cross / area2
            guard n.z > 0.85 else { continue }          // facing up = flat surface
            let area = area2 / 2
            totalUp += area
            let z = (a.z + b.z + c.z) / 3
            guard z < searchTop else { continue }
            flatArea[min(binCount - 1, max(0, Int(z / binSize)))] += area
        }
        guard totalUp > 0, let peak = flatArea.indices.max(by: { flatArea[$0] < flatArea[$1] }) else { return 0 }
        // Only a real table if it's a big share of all the up-facing surface.
        let band = flatArea[max(0, peak - 1)...min(binCount - 1, peak + 1)].reduce(0, +)
        guard band > totalUp * 0.2 else { return 0 }
        return Float(peak + 1) * binSize + 1.5  // just above the table surface
    }

    // MARK: Clean

    static func clean(_ t: Triangles, options: Options) -> Triangles {
        guard t.count >= 3 else { return t }
        var kept = Triangles()
        kept.reserveCapacity(t.count)

        // 1. Cut away everything below the table line.
        for i in Swift.stride(from: 0, to: t.count - 2, by: 3) {
            let z = (t[i].z + t[i + 1].z + t[i + 2].z) / 3
            if z >= options.cutBelow {
                kept.append(t[i]); kept.append(t[i + 1]); kept.append(t[i + 2])
            }
        }

        // 2. Trim anything outside a circle around the object.
        if let radius = options.radius, !kept.isEmpty {
            let centre = horizontalCentre(kept)
            let r2 = radius * radius
            var trimmed = Triangles()
            trimmed.reserveCapacity(kept.count)
            for i in Swift.stride(from: 0, to: kept.count - 2, by: 3) {
                let c = (kept[i] + kept[i + 1] + kept[i + 2]) / 3
                let d = SIMD2<Float>(c.x - centre.x, c.y - centre.y)
                if simd_length_squared(d) <= r2 {
                    trimmed.append(kept[i]); trimmed.append(kept[i + 1]); trimmed.append(kept[i + 2])
                }
            }
            kept = trimmed
        }

        // 3. Keep only the biggest connected piece.
        if options.keepLargestPart { kept = largestPart(kept) }

        return kept.count >= 3 ? MeshExporter.placeOnBed(kept) : kept
    }

    /// Centre of the object in X/Y, from the middle 80% of points (ignores far-flung table edges).
    private static func horizontalCentre(_ t: Triangles) -> SIMD2<Float> {
        var xs = t.map(\.x), ys = t.map(\.y)
        xs.sort(); ys.sort()
        return SIMD2(xs[xs.count / 2], ys[ys.count / 2])
    }

    /// Splits the mesh into pieces that share vertices and returns the biggest.
    static func largestPart(_ t: Triangles) -> Triangles {
        let triCount = t.count / 3
        guard triCount > 1 else { return t }

        // Weld identical positions so touching triangles share an index.
        var ids: [SIMD3<Float>: Int32] = [:]
        ids.reserveCapacity(t.count / 2)
        var index = [Int32](repeating: 0, count: t.count)
        for (i, p) in t.enumerated() {
            if let id = ids[p] {
                index[i] = id
            } else {
                let id = Int32(ids.count)
                ids[p] = id
                index[i] = id
            }
        }

        // Union-find over vertices.
        var parent = [Int32](0..<Int32(ids.count))
        func find(_ x: Int32) -> Int32 {
            var x = x
            while parent[Int(x)] != x {
                parent[Int(x)] = parent[Int(parent[Int(x)])]
                x = parent[Int(x)]
            }
            return x
        }
        func union(_ a: Int32, _ b: Int32) {
            let ra = find(a), rb = find(b)
            if ra != rb { parent[Int(ra)] = rb }
        }
        for tri in 0..<triCount {
            union(index[tri * 3], index[tri * 3 + 1])
            union(index[tri * 3], index[tri * 3 + 2])
        }

        // Count triangles per piece; keep the largest.
        var sizes: [Int32: Int] = [:]
        var roots = [Int32](repeating: 0, count: triCount)
        for tri in 0..<triCount {
            let r = find(index[tri * 3])
            roots[tri] = r
            sizes[r, default: 0] += 1
        }
        guard let best = sizes.max(by: { $0.value < $1.value })?.key, sizes.count > 1 else { return t }

        var out = Triangles()
        out.reserveCapacity(sizes[best]! * 3)
        for tri in 0..<triCount where roots[tri] == best {
            out.append(t[tri * 3]); out.append(t[tri * 3 + 1]); out.append(t[tri * 3 + 2])
        }
        return out
    }

    // MARK: Save / restore (the print copy that every export uses)

    static func originalURL(_ scan: Scan) -> URL {
        scan.folder.appendingPathComponent("print-original.stl")
    }

    /// The uncleaned print mesh. Saved once, before the first clean.
    static func loadOriginal(_ scan: Scan) throws -> Triangles {
        try MeshExporter.prepare(scan)
        let fm = FileManager.default
        let original = originalURL(scan)
        if !fm.fileExists(atPath: original.path) {
            try fm.copyItem(at: scan.printSTLURL, to: original)
        }
        return try MeshExporter.readSTL(original)
    }

    @discardableResult
    static func save(_ t: Triangles, for scan: Scan) throws -> MeshExporter.MeshInfo {
        try MeshExporter.writeSTL(t, to: scan.printSTLURL, header: "ProScan: \(scan.name) (mm)")
        let s = MeshExporter.size(t)
        let info = MeshExporter.MeshInfo(width: s.x, depth: s.y, height: s.z, triangles: t.count / 3)
        try JSONEncoder().encode(info).write(to: scan.meshInfoURL, options: .atomic)
        return info
    }

    static func resetToOriginal(_ scan: Scan) throws {
        let original = try loadOriginal(scan)
        try save(original, for: scan)
    }

    /// One-tap clean: cut at the detected table, keep the main piece.
    @discardableResult
    static func autoClean(_ scan: Scan) throws -> Bool {
        let original = try loadOriginal(scan)
        let cut = detectTableHeight(original)
        let cleaned = clean(original, options: Options(cutBelow: cut, radius: nil, keepLargestPart: true))
        guard cleaned.count >= 3 else { return false }
        try save(cleaned, for: scan)
        DiagLog.add("Background auto-removed (cut at \(String(format: "%.1f", cut)) mm, \(original.count / 3) → \(cleaned.count / 3) triangles)")
        return true
    }
}
