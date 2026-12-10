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

        // Each attempt either reuses the scan's own capture data (camera poses +
        // LiDAR points that Object Capture saved) or starts from scratch.
        //  1. capture data, background masking on   – Apple's default
        //  2. capture data, masking off              – masking often removes the
        //     background detail needed to place the cameras
        //  3. from scratch, masking off, high sensitivity, any order – last resort
        let attempts: [(name: String, useCapture: Bool, masking: Bool, sensitivity: PhotogrammetrySession.Configuration.FeatureSensitivity, ordering: PhotogrammetrySession.Configuration.SampleOrdering)] = [
            ("standard", true, true, .normal, .sequential),
            ("no-mask", true, false, .normal, .sequential),
            ("rescue", false, false, .high, .unordered),
        ]

        // Keep a pristine copy of the capture data: a failed attempt may change it.
        let fm = FileManager.default
        let original = scan.folder.appendingPathComponent("CheckpointOriginal", isDirectory: true)
        let captureItems = (try? fm.contentsOfDirectory(atPath: scan.checkpointURL.path))?.count ?? 0
        if captureItems > 0 && !fm.fileExists(atPath: original.path) {
            try? fm.copyItem(at: scan.checkpointURL, to: original)
        }
        let hasCaptureData = fm.fileExists(atPath: original.path)
        DiagLog.add("Capture data: \(hasCaptureData ? "yes (\(captureItems) item(s))" : "none – full alignment only")")

        // After a flip the background no longer lines up between passes, so the
        // no-mask settings would only confuse it: skip that attempt.
        let flipped = fm.fileExists(atPath: scan.folder.appendingPathComponent("flipped").path)
        if flipped { DiagLog.add("Object was flipped – keeping background masking on") }

        var lastError: Error?
        var winningMasking = true
        var tried = 0
        for attempt in attempts {
            guard isRunning else { break }
            if attempt.useCapture && !hasCaptureData { continue }
            if flipped && attempt.name == "no-mask" { continue }
            if tried > 0 {
                stage = "Retrying (\(tried + 1) of 3)"
                progress = 0
                eta = nil
                DiagLog.add("Retrying build (\(attempt.name) settings)")
            }
            tried += 1

            let checkpoint = attempt.useCapture ? scan.checkpointURL : rescueCheckpoint(scan)
            try? fm.removeItem(at: checkpoint)
            if attempt.useCapture {
                try? fm.copyItem(at: original, to: checkpoint)
            } else {
                try? fm.createDirectory(at: checkpoint, withIntermediateDirectories: true)
            }

            var config = PhotogrammetrySession.Configuration()
            config.checkpointDirectory = checkpoint
            config.isObjectMaskingEnabled = attempt.masking || flipped
            config.sampleOrdering = attempt.ordering
            config.featureSensitivity = attempt.sensitivity

            lastError = await runOnce(scan: scan, config: config)
            if lastError == nil { winningMasking = attempt.masking || flipped; break }
            DiagLog.add("Build attempt \(attempt.name) failed: \(String(describing: lastError!))")
        }

        if isRunning {
            if scan.hasTexturedModel {
                status = .done
                DiagLog.add("Model built")
                // Pre-build the print STL now so the scan opens and exports instantly.
                // Built without background masking? Then the table came along too –
                // cut it off automatically (the user can fine-tune in Remove background).
                let removeBackground = !winningMasking
                Task.detached(priority: .utility) {
                    _ = try? MeshExporter.prepare(scan)
                    if removeBackground { _ = try? MeshCleaner.autoClean(scan) }
                }
            } else {
                status = .failed(Self.explain(lastError, photos: photos))
            }
        }
        // Keep the capture checkpoint after a failure so a retry stays fast;
        // free the space once the model exists.
        if scan.hasTexturedModel {
            try? FileManager.default.removeItem(at: scan.checkpointURL)
            try? FileManager.default.removeItem(at: scan.folder.appendingPathComponent("CheckpointOriginal", isDirectory: true))
        }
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
                    case .invalidSample(let id, let reason):
                        DiagLog.add("Photo \(id) rejected: \(reason)")
                    case .skippedSample(let id):
                        DiagLog.add("Photo \(id) skipped")
                    case .stitchingIncomplete:
                        DiagLog.add("Warning: not all photos could be joined together")
                    case .automaticDownsampling:
                        DiagLog.add("Warning: photos downsampled to fit memory")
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
        if failure == nil && !scan.hasTexturedModel { return CocoaError(.fileNoSuchFile) }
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
