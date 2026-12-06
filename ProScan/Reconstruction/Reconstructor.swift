import Foundation
import RealityKit

/// Runs on-device photogrammetry (PhotogrammetrySession) to turn the
/// captured photos into a textured USDZ model.
@MainActor
@Observable
final class Reconstructor {
    enum Status {
        case idle, running, done, cancelled
        case failed(String)
    }

    var status: Status = .idle
    var progress: Double = 0
    var stage = "Preparing"
    var eta: TimeInterval?

    @ObservationIgnored private var session: PhotogrammetrySession?
    @ObservationIgnored private var task: Task<Void, Never>?

    var isRunning: Bool {
        if case .running = status { return true }
        return false
    }

    func start(scan: Scan) {
        guard task == nil else { return }
        status = .running
        task = Task { await self.run(scan) }
    }

    func cancel() {
        session?.cancel()
        task?.cancel()
        status = .cancelled
    }

    private func run(_ scan: Scan) async {
        guard PhotogrammetrySession.isSupported else {
            status = .failed("This device can't build 3D models. Send the photos to a Mac instead.")
            return
        }
        // The capture session is already released; a short beat lets the GPU settle.
        try? await Task.sleep(for: .milliseconds(300))
        MeshExporter.clearCache(scan)

        do {
            try? FileManager.default.createDirectory(at: scan.checkpointURL, withIntermediateDirectories: true)
            var config = PhotogrammetrySession.Configuration()
            config.checkpointDirectory = scan.checkpointURL
            config.isObjectMaskingEnabled = true
            config.sampleOrdering = .sequential
            config.featureSensitivity = .normal

            let session = try PhotogrammetrySession(input: scan.imagesURL, configuration: config)
            self.session = session
            try session.process(requests: [.modelFile(url: scan.modelURL)])

            for try await output in session.outputs {
                switch output {
                case .requestProgress(_, let fraction):
                    progress = fraction
                case .requestProgressInfo(_, let info):
                    eta = info.estimatedRemainingTime
                    let rawStage: Any? = info.processingStage
                    if let rawStage { stage = Self.describe(rawStage) }
                case .requestError(_, let error):
                    status = .failed(error.localizedDescription)
                case .processingCancelled:
                    status = .cancelled
                case .processingComplete:
                    if isRunning {
                        if scan.hasModel {
                            status = .done
                            // Pre-build the print STL now so the scan opens and exports instantly.
                            Task.detached(priority: .utility) { _ = try? MeshExporter.prepare(scan) }
                        } else {
                            status = .failed("No model was produced. Try more photos with better light.")
                        }
                    }
                    // Checkpoints are only needed mid-build; free the space.
                    try? FileManager.default.removeItem(at: scan.checkpointURL)
                default:
                    break
                }
            }
        } catch {
            if isRunning { status = .failed(error.localizedDescription) }
        }
        session = nil
    }

    /// "imageAlignment" → "Image alignment"
    private static func describe(_ value: Any) -> String {
        var raw = String(describing: value)
        if raw.hasPrefix("Optional(") { raw = String(raw.dropFirst(9).dropLast()) }
        var out = ""
        for ch in raw {
            if ch.isUppercase { out += " " + ch.lowercased() } else { out.append(ch) }
        }
        return out.prefix(1).uppercased() + out.dropFirst()
    }
}
