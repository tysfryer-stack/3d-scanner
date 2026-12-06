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
            try? FileManager.default.removeItem(at: scan.checkpointURL)
            try? FileManager.default.createDirectory(at: scan.checkpointURL, withIntermediateDirectories: true)

            var config = PhotogrammetrySession.Configuration()
            config.checkpointDirectory = scan.checkpointURL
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
        try? FileManager.default.removeItem(at: scan.checkpointURL)
        session = nil
    }

    /// Runs one reconstruction pass. Returns nil on success.
    private func runOnce(scan: Scan, config: PhotogrammetrySession.Configuration) async -> Error? {
        do {
            let session = try PhotogrammetrySession(input: scan.imagesURL, configuration: config)
            self.session = session
            try session.process(requests: [.modelFile(url: scan.modelURL)])
            var failure: Error?
            for try await output in session.outputs {
                switch output {
                case .requestProgress(_, let fraction):
                    progress = fraction
                case .requestProgressInfo(_, let info):
                    eta = info.estimatedRemainingTime
                    let rawStage: Any? = info.processingStage
                    if let rawStage { stage = Self.describe(rawStage) }
                case .requestError(_, let error):
                    failure = error
                case .processingCancelled:
                    status = .cancelled
                default:
                    break
                }
            }
            self.session = nil
            if failure == nil && !scan.hasModel { failure = CocoaError(.fileNoSuchFile) }
            return failure
        } catch {
            self.session = nil
            return error
        }
    }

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
