import Foundation
import Observation

/// Where every scan lives: Documents/Scans/<uuid>/ (also visible in the Files app).
enum ScanPaths {
    static let root: URL = {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let url = docs.appendingPathComponent("Scans", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()
}

struct Scan: Identifiable, Hashable, Codable {
    let id: UUID
    var name: String
    let created: Date

    var folder: URL { ScanPaths.root.appendingPathComponent(id.uuidString, isDirectory: true) }
    var imagesURL: URL { folder.appendingPathComponent("Images", isDirectory: true) }
    var checkpointURL: URL { folder.appendingPathComponent("Checkpoint", isDirectory: true) }
    var modelURL: URL { folder.appendingPathComponent("model.usdz") }
    var metaURL: URL { folder.appendingPathComponent("scan.json") }
    /// Cached print-ready mesh (mm, Z-up, on the bed) so exports are instant.
    var printSTLURL: URL { folder.appendingPathComponent("print.stl") }
    var meshInfoURL: URL { folder.appendingPathComponent("mesh.json") }
    var thumbURL: URL { folder.appendingPathComponent("thumb.jpg") }

    /// A printable model exists: a photo-built USDZ, or a walk-around LiDAR mesh.
    var hasModel: Bool { hasTexturedModel || FileManager.default.fileExists(atPath: printSTLURL.path) }
    /// The full-colour USDZ from a detailed photo scan.
    var hasTexturedModel: Bool { FileManager.default.fileExists(atPath: modelURL.path) }

    var imageURLs: [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: imagesURL, includingPropertiesForKeys: nil)) ?? []
        return files
            .filter { ["heic", "jpg", "jpeg", "png"].contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
}

@Observable
final class ScanStore {
    private(set) var scans: [Scan] = []

    init() { reload() }

    func reload() {
        let dirs = (try? FileManager.default.contentsOfDirectory(
            at: ScanPaths.root, includingPropertiesForKeys: nil)) ?? []
        scans = dirs.compactMap { dir -> Scan? in
            guard let data = try? Data(contentsOf: dir.appendingPathComponent("scan.json")) else { return nil }
            return try? JSONDecoder().decode(Scan.self, from: data)
        }
        .sorted { $0.created > $1.created }
    }

    func scan(id: UUID) -> Scan? { scans.first { $0.id == id } }

    func create() throws -> Scan {
        let scan = Scan(id: UUID(), name: "Scan \(scans.count + 1)", created: Date())
        let fm = FileManager.default
        try fm.createDirectory(at: scan.imagesURL, withIntermediateDirectories: true)
        try fm.createDirectory(at: scan.checkpointURL, withIntermediateDirectories: true)
        try save(scan)
        reload()
        return scan
    }

    func save(_ scan: Scan) throws {
        let data = try JSONEncoder().encode(scan)
        try data.write(to: scan.metaURL, options: .atomic)
    }

    func rename(_ scan: Scan, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var updated = scan
        updated.name = trimmed
        try? save(updated)
        reload()
    }

    func delete(_ scan: Scan) {
        try? FileManager.default.removeItem(at: scan.folder)
        reload()
    }
}
