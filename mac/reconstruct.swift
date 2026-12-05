#!/usr/bin/env swift
// ProScan – full-detail reconstruction on a Mac (Apple silicon or a Mac with a capable GPU).
//
//   swift reconstruct.swift <photos-folder> <output.usdz> [preview|reduced|medium|full|raw] [--stl]
//
// Example:
//   swift reconstruct.swift ~/Downloads/"Mug photos" ~/Desktop/mug.usdz full --stl
//
// --stl also writes <output>.stl in millimetres, Z-up, sitting on the bed.
// "raw" detail needs an output FOLDER instead of a .usdz file.

import Foundation
import ModelIO
import RealityKit
import simd

let args = CommandLine.arguments.filter { $0 != "--stl" }
let wantSTL = CommandLine.arguments.contains("--stl")

guard args.count >= 3 else {
    print("Usage: swift reconstruct.swift <photos-folder> <output.usdz> [preview|reduced|medium|full|raw] [--stl]")
    exit(1)
}

let input = URL(fileURLWithPath: (args[1] as NSString).expandingTildeInPath, isDirectory: true)
let output = URL(fileURLWithPath: (args[2] as NSString).expandingTildeInPath)
let detailName = args.count > 3 ? args[3].lowercased() : "full"
let details: [String: PhotogrammetrySession.Request.Detail] = [
    "preview": .preview, "reduced": .reduced, "medium": .medium, "full": .full, "raw": .raw,
]
guard let detail = details[detailName] else {
    print("Unknown detail '\(detailName)'. Use preview, reduced, medium, full or raw.")
    exit(1)
}
guard PhotogrammetrySession.isSupported else {
    print("This Mac doesn't support Object Capture photogrammetry.")
    exit(1)
}

var config = PhotogrammetrySession.Configuration()
config.featureSensitivity = .high
config.isObjectMaskingEnabled = true
config.sampleOrdering = .sequential

print("📷  \(input.path)\n🧊  detail: \(detailName)\n")
let session = try PhotogrammetrySession(input: input, configuration: config)
try session.process(requests: [.modelFile(url: output, detail: detail)])

func writeSTL(from usdz: URL) throws {
    let asset = MDLAsset(url: usdz)
    var tris: [SIMD3<Float>] = []
    for case let mesh as MDLMesh in asset.childObjects(of: MDLMesh.self) {
        let world = MDLTransform.globalTransform(with: mesh, atTime: 0)
        guard let pos = mesh.vertexAttributeData(forAttributeNamed: MDLVertexAttributePosition, as: .float3) else { continue }
        for case let sub as MDLSubmesh in mesh.submeshes ?? [] where sub.geometryType == .triangles {
            let idx = sub.indexBuffer(asIndexType: .uInt32).map().bytes.assumingMemoryBound(to: UInt32.self)
            for i in 0..<sub.indexCount {
                let p = pos.dataStart.advanced(by: Int(idx[i]) * pos.stride).assumingMemoryBound(to: Float.self)
                let w = world * SIMD4<Float>(p[0], p[1], p[2], 1)
                tris.append(SIMD3<Float>(w.x, -w.z, w.y) * 1000)
            }
        }
    }
    guard !tris.isEmpty else { print("No geometry for STL."); return }
    var lo = SIMD3<Float>(repeating: .greatestFiniteMagnitude), hi = -lo
    for p in tris { lo = simd_min(lo, p); hi = simd_max(hi, p) }
    let offset = SIMD3<Float>((lo.x + hi.x) / 2, (lo.y + hi.y) / 2, lo.z)

    var bytes = [UInt8](repeating: 0, count: 80)
    func put<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { bytes += $0 } }
    put(UInt32(tris.count / 3))
    for i in Swift.stride(from: 0, to: tris.count, by: 3) {
        let a = tris[i] - offset, b = tris[i + 1] - offset, c = tris[i + 2] - offset
        let n = simd_cross(b - a, c - a), len = simd_length(n)
        for v in [len > 0 ? n / len : .zero, a, b, c] { put(v.x.bitPattern); put(v.y.bitPattern); put(v.z.bitPattern) }
        put(UInt16(0))
    }
    let stlURL = output.deletingPathExtension().appendingPathExtension("stl")
    try Data(bytes).write(to: stlURL)
    let size = hi - lo
    print(String(format: "🖨  STL: %@  (%.1f × %.1f × %.1f mm, %d triangles)",
                 stlURL.path, size.x, size.y, size.z, tris.count / 3))
}

for try await out in session.outputs {
    switch out {
    case .requestProgress(_, let fraction):
        print(String(format: "\r⏳  %3.0f%%", fraction * 100), terminator: "")
        fflush(stdout)
    case .requestComplete:
        print("\n✅  Model: \(output.path)")
        if wantSTL && output.pathExtension.lowercased() == "usdz" { try writeSTL(from: output) }
    case .requestError(_, let error):
        print("\n❌  \(error.localizedDescription)")
        exit(1)
    case .invalidSample(let id, let reason):
        print("\n⚠️  Skipped photo \(id): \(reason)")
    case .processingComplete:
        exit(0)
    case .processingCancelled:
        print("\nCancelled.")
        exit(1)
    default:
        break
    }
}
