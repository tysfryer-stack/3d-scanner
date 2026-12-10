import AVFoundation
import RealityKit
import SwiftUI

/// Drives Apple's ObjectCaptureSession (guided, LiDAR-assisted capture).
@MainActor
@Observable
final class CaptureModel: Identifiable {
    enum Phase {
        case capturing
        case needsCameraAccess
        case captureComplete
        case reconstructing
        case failed(String)
    }

    let scan: Scan
    nonisolated var id: UUID { scan.id }
    private(set) var session: ObjectCaptureSession?

    var phase: Phase = .capturing
    var state: ObjectCaptureSession.CaptureState = .initializing
    var feedback: Set<ObjectCaptureSession.Feedback> = []
    var shots = 0
    var canManualShot = false
    var passCompleted = false
    /// Apple's capture ring has been filled at least once (full coverage of one orbit).
    var anyPassCompleted = false
    /// The object was flipped between passes (the background no longer matches).
    var flipped = false
    var passNumber = 1
    /// Tips pop up automatically only on the very first scan; "?" brings them back.
    var showTips = !UserDefaults.standard.bool(forKey: "tipsSeen")
    /// True if the camera/LiDAR is still warming up after a few seconds.
    var slowStart = false
    /// True if it has been stuck long enough to offer a restart.
    var looksStuck = false

    @ObservationIgnored private var tasks: [Task<Void, Never>] = []
    @ObservationIgnored private var userCancelled = false

    init(scan: Scan) {
        self.scan = scan
    }

    func dismissTips() {
        showTips = false
        UserDefaults.standard.set(true, forKey: "tipsSeen")
    }

    // MARK: - Lifecycle

    /// Checks camera permission first, then starts the LiDAR capture session.
    func start() {
        guard session == nil else { return }
        DiagLog.add("New scan · \(DiagLog.deviceModel) · iOS \(UIDevice.current.systemVersion)")
        DiagLog.add("Camera permission: \(AVCaptureDevice.authorizationStatus(for: .video).rawValue) (3 = allowed)")
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            beginSession()
        case .notDetermined:
            Task { [weak self] in
                let granted = await AVCaptureDevice.requestAccess(for: .video)
                guard let self else { return }
                if granted { self.beginSession() } else { self.phase = .needsCameraAccess }
            }
        default:
            phase = .needsCameraAccess
        }
    }

    /// Throws away a stuck session and starts a fresh one.
    func restartCamera() {
        teardown()
        state = .initializing
        feedback = []
        slowStart = false
        looksStuck = false
        beginSession()
    }

    private func beginSession() {
        guard session == nil else { return }
        let session = ObjectCaptureSession()
        self.session = session

        var config = ObjectCaptureSession.Configuration()
        config.checkpointDirectory = scan.checkpointURL
        session.start(imagesDirectory: scan.imagesURL, configuration: config)
        DiagLog.add("Object Capture session started")

        tasks.append(Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            guard let self, case .initializing = self.state else { return }
            self.slowStart = true
            try? await Task.sleep(for: .seconds(6))
            guard case .initializing = self.state else { return }
            self.looksStuck = true
        })

        tasks.append(Task { [weak self] in
            for await newState in session.stateUpdates {
                self?.handle(newState)
            }
        })
        tasks.append(Task { [weak self] in
            for await newFeedback in session.feedbackUpdates {
                self?.feedback = newFeedback
            }
        })
        // Also read the session directly: a state change that happens before the
        // stream is listened to would otherwise be missed, leaving the UI stuck
        // on "Starting camera" even though the camera is ready.
        tasks.append(Task { [weak self] in
            while !Task.isCancelled {
                guard let self, let s = self.session else { return }
                let current = s.state
                if String(describing: current) != String(describing: self.state) {
                    self.handle(current)
                    if self.session == nil { return }
                }
                if self.shots != s.numberOfShotsTaken {
                    if self.shots == 0 { DiagLog.add("First photo captured") }
                    self.shots = s.numberOfShotsTaken
                }
                if self.canManualShot != s.canRequestImageCapture { self.canManualShot = s.canRequestImageCapture }
                if self.passCompleted != s.userCompletedScanPass {
                    self.passCompleted = s.userCompletedScanPass
                    if self.passCompleted {
                        self.anyPassCompleted = true
                        DiagLog.add("Pass \(self.passNumber) ring complete at \(s.numberOfShotsTaken) photos")
                    }
                }
                try? await Task.sleep(for: .milliseconds(200))
            }
        })
    }

    /// Short name of the current state, shown while starting up to help diagnose.
    var stateName: String {
        let raw = String(describing: state)
        return raw.split(separator: "(").first.map(String.init) ?? raw
    }

    private func handle(_ newState: ObjectCaptureSession.CaptureState) {
        if case .capturing = phase {} else { return }
        state = newState
        DiagLog.add("State → \(String(describing: newState))")
        switch newState {
        case .completed:
            teardown()
            phase = .captureComplete
        case .failed(let error):
            teardown()
            if !userCancelled {
                let detail = String(describing: error)
                if detail.contains("insufficientStorage") {
                    phase = .failed("Not enough free storage. A detailed photo scan needs 4 GB free on your iPhone.\n\nOn the scan list, start a new detailed scan to free up space from old scan photos, or use Walk-around scan, which needs almost no space.")
                    return
                }
                let tip = detail.contains("sensorFailed")
                    ? "\n\nThe camera sensor failed to start. This is a known Apple bug with Object Capture on some newer iPhones (e.g. iPhone 17 Pro on iOS 26). Check for an iOS update."
                    : ""
                phase = .failed("\(error.localizedDescription)\n(\(detail))\(tip)")
            }
        default:
            break
        }
    }

    /// Releases the capture session. Must happen before photogrammetry starts:
    /// the two sessions can't run at the same time.
    func teardown() {
        tasks.forEach { $0.cancel() }
        tasks.removeAll()
        session = nil
    }

    // MARK: - User actions

    func continueToDetection() {
        let ok = session?.startDetecting()
        DiagLog.add("Continue tapped → startDetecting \(String(describing: ok)), state \(stateName), session state \(session.map { String(describing: $0.state) } ?? "none")")
        if let s = session, String(describing: s.state) != String(describing: state) { handle(s.state) }
    }
    func resetBox() { session?.resetDetection() }
    func startCapturing() {
        DiagLog.add("Start capture tapped")
        session?.startCapturing()
        if let s = session, String(describing: s.state) != String(describing: state) { handle(s.state) }
    }
    func manualShot() {
        DiagLog.add("Manual shot requested (shots so far: \(shots))")
        session?.requestImageCapture()
    }
    func finish() { session?.finish() }

    /// Finishing before the ring is full is the main cause of failed builds.
    var canFinish: Bool { anyPassCompleted || shots >= 80 }

    func nextPass(flip: Bool) {
        if flip {
            flipped = true
            // Tell the model builder: background-free settings only from now on.
            FileManager.default.createFile(atPath: scan.folder.appendingPathComponent("flipped").path, contents: nil)
            session?.beginNewScanPassAfterFlip()
        } else {
            session?.beginNewScanPass()
        }
        DiagLog.add(flip ? "New pass after flipping the object" : "New pass from a different height")
        passNumber += 1
        passCompleted = false
    }

    func cancel() {
        userCancelled = true
        session?.cancel()
        teardown()
    }

    // MARK: - Guidance text

    /// Feedback keys are matched by name so the app tolerates SDK additions.
    var feedbackMessage: String? {
        let keys = Set(feedback.map { String(describing: $0) })
        let ordered: [(String, String)] = [
            ("environmentTooDark", "Too dark – add light"),
            ("environmentLowLight", "Low light – brighter is better"),
            ("movingTooFast", "Slow down"),
            ("objectTooClose", "Move back a little"),
            ("objectTooFar", "Move closer"),
            ("outOfFieldOfView", "Keep the object in view"),
            ("objectNotDetected", "Object not detected"),
            ("overCapturing", "Plenty of photos – you can finish"),
            ("objectNotFlippable", "This object may not be flippable"),
        ]
        return ordered.first { keys.contains($0.0) }?.1
    }

    var flipLooksRisky: Bool {
        feedback.contains { String(describing: $0) == "objectNotFlippable" }
    }
}
