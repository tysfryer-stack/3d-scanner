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

        let photos = scan.imageURLs.count
        DiagLog.add("Build started with \(photos) photos")

        // Attempt 1: Apple's recommended settings for Object Capture photos.
        // Attempt 2 (if the photos won't line up): no background masking,
        // high feature sensitivity, any photo order – rescues many scans.
        let attempts: [(name: String, masking: Bool, sensitivity: PhotogrammetrySession.Configuration.FeatureSensitivity, ordering: PhotogrammetrySession.Configuration.SampleOrdering)] = [
            ("standard", true, .normal, .sequential),
            ("rescue", false, .high, .unordered),
        ]

        var lastError: Error?
        for (index, attempt) in attempts.enumerated() {
            guard isRunning else { break }
            if index > 0 {
                stage = "Retrying with extra detail"
                progress = 0
                eta = nil
                DiagLog.add("Retrying build (\(attempt.name) settings)")
            }
            // Attempt 1 reuses the checkpoint Object Capture wrote during the scan
            // (camera poses + LiDAR point cloud) – that skips most of the slow
            // photo-alignment work. The rescue attempt starts clean in its own folder.
            let checkpoint = index == 0 ? scan.checkpointURL : rescueCheckpoint(scan)
            if index > 0 { try? FileManager.default.removeItem(at: checkpoint) }
            try? FileManager.default.createDirectory(at: checkpoint, withIntermediateDirectories: true)
            if index == 0 {
                let items = (try? FileManager.default.contentsOfDirectory(atPath: checkpoint.path))?.count ?? 0
                DiagLog.add("Capture checkpoint: \(items) item(s) \(items > 0 ? "– fast path" : "– none, full alignment")")
            }

            var config = PhotogrammetrySession.Configuration()
            config.checkpointDirectory = checkpoint
            config.isObjectMaskingEnabled = attempt.masking
            config.sampleOrdering = attempt.ordering
            config.featureSensitivity = attempt.sensitivity

            lastError = await runOnce(scan: scan, config: config)
            if lastError == nil { break }
            DiagLog.add("Build attempt \(attempt.name) failed: \(String(describing: lastError!))")
        }

        if isRunning {
            if scan.hasModel {
                status = .done
                DiagLog.add("Model built")
                // Pre-build the print STL now so the scan opens and exports instantly.
                Task.detached(priority: .utility) { _ = try? MeshExporter.prepare(scan) }
            } else {
                status = .failed(Self.explain(lastError, photos: photos))
            }
        }
        // Keep the capture checkpoint after a failure so a retry stays fast;
        // free the space once the model exists.
        if scan.hasModel { try? FileManager.default.removeItem(at: scan.checkpointURL) }
        try? FileManager.default.removeItem(at: rescueCheckpoint(scan))
        session = nil
    }

    private func rescueCheckpoint(_ scan: Scan) -> URL {
        scan.folder.appendingPathComponent("CheckpointRescue", isDirectory: true)
    }

    /// Runs one reconstruction pass. Returns nil on success.
    private func runOnce(scan: Scan, config: PhotogrammetrySession.Configuration) async -> Error? {
        let input = scan.imagesURL
        let output = scan.modelURL

        // Creating the session reads and checks every photo – heavy work that
        // froze the screen when it ran on the main thread. Do it in the background.
        let session: PhotogrammetrySession
        do {
            session = try await Task.detached(priority: .userInitiated) { () throws -> PhotogrammetrySession in
                let s = try PhotogrammetrySession(input: input, configuration: config)
                try s.process(requests: [.modelFile(url: output)])
                return s
            }.value
        } catch {
            return error
        }
        self.session = session
        DiagLog.add("Photogrammetry running")

        // Read Apple's progress stream in the background too; only UI updates hop to main.
        let failure: Error? = await Task.detached(priority: .userInitiated) { [weak self] () -> Error? in
            var failure: Error?
            var lastStage = ""
            do {
                // Apple's output stream doesn't necessarily end after the work is done,
                // so stop listening as soon as processing completes or is cancelled.
                listening: for try await event in session.outputs {
                    switch event {
                    case .requestProgress(_, let fraction):
                        await self?.update(progress: fraction)
                    case .requestProgressInfo(_, let info):
                        let rawStage: Any? = info.processingStage
                        let stage = rawStage.map { Reconstructor.describe($0) }
                        if let stage, stage != lastStage {
                            lastStage = stage
                            DiagLog.add("Stage: \(stage)")
                        }
                        await self?.update(eta: info.estimatedRemainingTime, stage: stage)
                    case .requestError(_, let error):
                        failure = error
                    case .requestComplete:
                        // Only one request (the model), so this means we're done.
                        DiagLog.add("Model file written")
                        break listening
                    case .processingComplete:
                        DiagLog.add("Processing complete")
                        break listening
                    case .processingCancelled:
                        await self?.markCancelled()
                        break listening
                    default:
                        break
                    }
                }
            } catch {
                failure = error
            }
            return failure
        }.value

        self.session = nil
        if failure == nil && !scan.hasModel { return CocoaError(.fileNoSuchFile) }
        return failure
    }

    private func update(progress fraction: Double) {
        if fraction > progress || fraction == 0 { progress = fraction }
    }

    private func update(eta: TimeInterval?, stage: String?) {
        self.eta = eta
        if let stage { self.stage = stage }
    }

    private func markCancelled() { status = .cancelled }

    /// Turns Apple's numbered errors into something a person can act on.
    private static func explain(_ error: Error?, photos: Int) -> String {
        let code = error.map { (($0 as NSError).code, String(describing: $0)) }
        let fewPhotos = photos < 30
        var text: String
        if let code, code.0 == 6 || code.1.contains("4004") {
            text = "The photos couldn't be lined up into a 3D shape."
        } else {
            text = "The model couldn't be built."
        }
        text += fewPhotos
            ? "\n\nOnly \(photos) photos were taken – aim for 60–120. Walk a full slow circle, then another from higher up."
            : "\n\nUsually this means the object is plain, shiny or see-through, or the phone moved too fast. Pick something with texture and detail, use even light, and walk slowly."
        if let code { text += "\n\n(Code: \(code.1))" }
        return text
    }

    /// "imageAlignment" → "Image alignment"
    nonisolated static func describe(_ value: Any) -> String {
        var raw = String(describing: value)
        if raw.hasPrefix("Optional(") { raw = String(raw.dropFirst(9).dropLast()) }
        var out = ""
        for ch in raw {
            if ch.isUppercase { out += " " + ch.lowercased() } else { out.append(ch) }
        }
        return out.prefix(1).uppercased() + out.dropFirst()
    }
}
