import Foundation
import simd

/// One LiDAR depth frame, copied out of ARKit, plus where the turntable was.
struct DepthFrame: Sendable {
    let width: Int
    let height: Int
    let depth: [Float]          // metres, row-major
    let confidence: [UInt8]     // 0 low, 1 medium, 2 high
    let fx: Float, fy: Float, cx: Float, cy: Float   // at depth-map resolution
    let worldToCamera: simd_float4x4
    /// Turntable angle in radians (counter-clockwise seen from above is positive).
    let theta: Float
}

/// Fuses depth frames of an object spinning on a turntable into one volume
/// (truncated signed distance field), then extracts a surface (naive surface nets).
///
/// The volume is a cube standing on the turntable, in the turntable's own frame:
/// x and y across the plate, z up the spin axis. Each voxel is rotated by the
/// plate's angle before being projected into that frame's depth map, so every
/// frame lines up with the object at its starting position.
actor TurntableFusion {
    let n: Int
    let side: Float
    let voxel: Float
    let trunc: Float
    /// Start the volume just above the plate so the turntable itself is left out.
    let lift: Float = 0.003

    private let centre: SIMD3<Float>
    private let up: SIMD3<Float>
    private let xAxis: SIMD3<Float>
    private let yAxis: SIMD3<Float>
    private var tsdf: [Float]
    private var weight: [Float]
    private(set) var frameCount = 0

    init(centre: SIMD3<Float>, up: SIMD3<Float>, cameraRight: SIMD3<Float>, side: Float, resolution: Int) {
        self.n = resolution
        self.side = side
        self.voxel = side / Float(resolution)
        self.trunc = max(4 * side / Float(resolution), 0.006)
        self.centre = centre
        let u = simd_normalize(up)
        self.up = u
        var x = cameraRight - u * simd_dot(cameraRight, u)
        if simd_length(x) < 1e-4 { x = simd_cross(u, SIMD3(0, 0, 1)) }
        x = simd_normalize(x)
        self.xAxis = x
        self.yAxis = simd_cross(u, x)            // right-handed: x × y = up
        let count = resolution * resolution * resolution
        self.tsdf = [Float](repeating: 1, count: count)
        self.weight = [Float](repeating: 0, count: count)
    }

    // MARK: Integrate

    func integrate(_ f: DepthFrame) {
        let c = cos(f.theta), s = sin(f.theta)
        // Plate rotation applied to the horizontal axes (up stays up).
        let rx = xAxis * c + yAxis * s
        let ry = yAxis * c - xAxis * s
        let m = f.worldToCamera
        func toCam(_ w: SIMD3<Float>) -> SIMD3<Float> {
            let r = m * SIMD4<Float>(w, 1)
            return SIMD3(r.x, r.y, r.z)
        }
        func dirToCam(_ d: SIMD3<Float>) -> SIMD3<Float> {
            let r = m * SIMD4<Float>(d, 0)
            return SIMD3(r.x, r.y, r.z)
        }
        let half = side / 2
        let firstWorld = centre + rx * (-half + voxel / 2) + ry * (-half + voxel / 2) + up * (lift + voxel / 2)
        let origin = toCam(firstWorld)
        let ex = dirToCam(rx * voxel), ey = dirToCam(ry * voxel), ez = dirToCam(up * voxel)

        let n = self.n, trunc = self.trunc
        let w = f.width, h = f.height
        let fx = f.fx, fy = f.fy, cx = f.cx, cy = f.cy

        f.depth.withUnsafeBufferPointer { depth in
            f.confidence.withUnsafeBufferPointer { conf in
                tsdf.withUnsafeMutableBufferPointer { T in
                    weight.withUnsafeMutableBufferPointer { W in
                        for i in 0..<n {
                            let pi = origin + ex * Float(i)
                            for j in 0..<n {
                                var p = pi + ey * Float(j)
                                let rowBase = (i * n + j) * n
                                for k in 0..<n {
                                    defer { p += ez }
                                    let d = -p.z
                                    if d < 0.05 { continue }
                                    let u = fx * p.x / d + cx
                                    let v = fy * (-p.y) / d + cy
                                    if u < 0 || v < 0 { continue }
                                    let ui = Int(u), vi = Int(v)
                                    if ui >= w || vi >= h { continue }
                                    let pix = vi * w + ui
                                    if conf[pix] < 1 { continue }
                                    let dm = depth[pix]
                                    if !(dm > 0) { continue }
                                    let sdf = dm - d
                                    if sdf < -trunc { continue }
                                    let t = min(1, sdf / trunc)
                                    let idx = rowBase + k
                                    let w0 = W[idx]
                                    T[idx] = (T[idx] * w0 + t) / (w0 + 1)
                                    W[idx] = min(w0 + 1, 64)
                                }
                            }
                        }
                    }
                }
            }
        }
        frameCount += 1
    }

    // MARK: Extract

    /// Surface as print-space triangles: millimetres, Z-up, on the plate.
    func extract() -> MeshExporter.Triangles {
        let n = self.n
        let cells = n - 1
        let T = tsdf, W = weight
        @inline(__always) func at(_ i: Int, _ j: Int, _ k: Int) -> Int { (i * n + j) * n + k }

        // Corner offsets and the 12 cube edges.
        let corners: [SIMD3<Int>] = [
            .init(0, 0, 0), .init(0, 0, 1), .init(0, 1, 0), .init(0, 1, 1),
            .init(1, 0, 0), .init(1, 0, 1), .init(1, 1, 0), .init(1, 1, 1),
        ]
        var edges: [(Int, Int)] = []
        for a in 0..<8 {
            for b in (a + 1)..<8 {
                let d = corners[a] &- corners[b]
                if abs(d.x) + abs(d.y) + abs(d.z) == 1 { edges.append((a, b)) }
            }
        }

        // 1. One vertex per cell that the surface passes through.
        var cellVertex = [Int32](repeating: -1, count: cells * cells * cells)
        var verts: [SIMD3<Float>] = []
        @inline(__always) func cellIndex(_ i: Int, _ j: Int, _ k: Int) -> Int { (i * cells + j) * cells + k }

        var vals = [Float](repeating: 0, count: 8)
        for i in 0..<cells {
            for j in 0..<cells {
                for k in 0..<cells {
                    var observed = true
                    var inside = 0
                    for (ci, c) in corners.enumerated() {
                        let idx = at(i + c.x, j + c.y, k + c.z)
                        if W[idx] <= 0 { observed = false; break }
                        vals[ci] = T[idx]
                        if vals[ci] < 0 { inside += 1 }
                    }
                    if !observed || inside == 0 || inside == 8 { continue }
                    var acc = SIMD3<Float>(repeating: 0)
                    var count: Float = 0
                    for (a, b) in edges where (vals[a] < 0) != (vals[b] < 0) {
                        let t = vals[a] / (vals[a] - vals[b])
                        let pa = SIMD3<Float>(Float(corners[a].x), Float(corners[a].y), Float(corners[a].z))
                        let pb = SIMD3<Float>(Float(corners[b].x), Float(corners[b].y), Float(corners[b].z))
                        acc += pa + (pb - pa) * t
                        count += 1
                    }
                    cellVertex[cellIndex(i, j, k)] = Int32(verts.count)
                    verts.append(SIMD3(Float(i), Float(j), Float(k)) + acc / count)
                }
            }
        }

        // Grid units → print millimetres.
        let half = side / 2
        let toPrint: (SIMD3<Float>) -> SIMD3<Float> = { g in
            let lx = g.x * self.voxel - half + self.voxel / 2
            let ly = g.y * self.voxel - half + self.voxel / 2
            let lz = g.z * self.voxel + self.lift + self.voxel / 2
            return SIMD3(lx, ly, lz) * 1000
        }

        // 2. Two triangles across every grid edge where the sign flips.
        var out = MeshExporter.Triangles()
        func cell(_ i: Int, _ j: Int, _ k: Int) -> Int32 {
            guard i >= 0, j >= 0, k >= 0, i < cells, j < cells, k < cells else { return -1 }
            return cellVertex[cellIndex(i, j, k)]
        }
        for i in 0..<n {
            for j in 0..<n {
                for k in 0..<n {
                    let a = at(i, j, k)
                    if W[a] <= 0 { continue }
                    for axis in 0..<3 {
                        var o2 = SIMD3(i, j, k)
                        o2[axis] += 1
                        if o2[axis] >= n { continue }
                        let b = at(o2.x, o2.y, o2.z)
                        if W[b] <= 0 { continue }
                        let va = T[a], vb = T[b]
                        if (va < 0) == (vb < 0) { continue }
                        // The four cells sharing this edge.
                        let (uAxis, vAxis) = axis == 0 ? (1, 2) : (axis == 1 ? (0, 2) : (0, 1))
                        func shifted(_ du: Int, _ dv: Int) -> Int32 {
                            var p = SIMD3(i, j, k)
                            p[uAxis] -= du
                            p[vAxis] -= dv
                            return cell(p.x, p.y, p.z)
                        }
                        var q = [shifted(1, 1), shifted(0, 1), shifted(0, 0), shifted(1, 0)]
                        if q.contains(where: { $0 < 0 }) { continue }
                        // Wind so normals face outward (checked against a simulated scan).
                        var flip = !(va < 0)
                        if axis == 1 { flip.toggle() }
                        if flip { q.reverse() }
                        let p0 = toPrint(verts[Int(q[0])]), p1 = toPrint(verts[Int(q[1])])
                        let p2 = toPrint(verts[Int(q[2])]), p3 = toPrint(verts[Int(q[3])])
                        out += [p0, p1, p2, p0, p2, p3]
                    }
                }
            }
        }
        return out
    }
}
