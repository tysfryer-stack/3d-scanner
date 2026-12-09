import ARKit
import RealityKit
import SwiftUI
import simd

/// Small-object scanning on a turntable with the LiDAR depth camera.
/// Phone on a stand, object spinning: depth frames are rotated back by the
/// plate's angle and fused into one volume.
@MainActor
@Observable
final class TurntableModel: Identifiable {
    enum Size: String, CaseIterable, Identifiable {
        case small = "Small", medium = "Medium", large = "Large"
        var id: String { rawValue }
        /// Scan volume edge length (m) and grid resolution.
        var side: Float { switch self { case .small: return 0.10; case .medium: return 0.18; case .large: return 0.28 } }
        var resolution: Int { switch self { case .small: return 128; case .medium: return 144; case .large: return 160 } }
        var label: String { "\(Int(side * 100)) cm" }
    }

    enum Mode: String, CaseIterable, Identifiable {
        case motor = "Motorised", steps = "Turn by hand"
        var id: String { rawValue }
    }

    enum Phase { case placing, ready, scanning, processing, done, failed(String) }

    let scan: Scan
    nonisolated var id: UUID { scan.id }

    var phase: Phase = .placing
    var size: Size = .small
    var mode: Mode = .motor
    /// Seconds for one full turn of a motorised turntable.
    var secondsPerTurn: Double = 30
    var clockwise = false
    var framesCaptured = 0
    var turnedFraction: Double = 0
    var trackingMessage: String?
    var depthAvailable = true

    /// Hand mode: 24 stops of 15°.
    let stepCount = 24
    var stepIndex = 0

    @ObservationIgnored let arView = ARView(frame: .zero)
    @ObservationIgnored private var config = ARWorldTrackingConfiguration()
    @ObservationIgnored private var fusion: TurntableFusion?
    @ObservationIgnored private var plateAnchor: AnchorEntity?
    @ObservationIgnored private var poller: Task<Void, Never>?
    @ObservationIgnored private var startTime: TimeInterval = 0
    @ObservationIgnored private var nextAngle: Double = 0
    @ObservationIgnored private var centre = SIMD3<Float>(repeating: 0)
    @ObservationIgnored private var up = SIMD3<Float>(0, 1, 0)
    @ObservationIgnored private var pending = 0

    init(scan: Scan) { self.scan = scan }

    static var isSupported: Bool {
        ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth)
    }

    // MARK: Session

    func prepare() {
        arView.automaticallyConfigureSession = false
        config = ARWorldTrackingConfiguration()
        config.planeDetection = [.horizontal]
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.smoothedSceneDepth) {
            config.frameSemantics.insert(.smoothedSceneDepth)
        } else if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
            config.frameSemantics.insert(.sceneDepth)
        }
        arView.session.run(config, options: [.resetTracking, .removeExistingAnchors])
        DiagLog.add("Turntable ready · \(DiagLog.deviceModel) · iOS \(UIDevice.current.systemVersion)")
        startPolling()
    }

    func stop() {
        poller?.cancel()
        poller = nil
        arView.session.pause()
    }

    /// The user tapped the middle of the turntable.
    func setCentre(at point: CGPoint) {
        guard !phase.isScanningOrLater else { return }
        let hits = arView.raycast(from: point, allowing: .estimatedPlane, alignment: .horizontal)
        guard let hit = hits.first else {
            trackingMessage = "Couldn't find the turntable there – move the phone a little and tap again"
            return
        }
        let t = hit.worldTransform
        centre = SIMD3(t.columns.3.x, t.columns.3.y, t.columns.3.z)
        let normal = SIMD3(t.columns.1.x, t.columns.1.y, t.columns.1.z)
        up = simd_length(normal) > 0.5 ? simd_normalize(normal) : SIMD3(0, 1, 0)
        showVolume()
        phase = .ready
    }

    func changeSize(_ newSize: Size) {
        size = newSize
        if case .ready = phase { showVolume() }
    }

    /// Draws the scan volume as a see-through box on the plate.
    private func showVolume() {
        if let old = plateAnchor { arView.scene.removeAnchor(old) }
        let anchor = AnchorEntity(world: centre)
        let s = size.side
        let box = ModelEntity(
            mesh: .generateBox(size: SIMD3(s, s, s)),
            materials: [UnlitMaterial(color: UIColor.cyan.withAlphaComponent(0.18))])
        box.position = up * (s / 2)
        let disc = ModelEntity(
            mesh: .generatePlane(width: 0.02, depth: 0.02, cornerRadius: 0.01),
            materials: [UnlitMaterial(color: .white)])
        disc.position = up * 0.001
        anchor.addChild(box)
        anchor.addChild(disc)
        arView.scene.addAnchor(anchor)
        plateAnchor = anchor
    }

    func resetPlacement() {
        if let old = plateAnchor { arView.scene.removeAnchor(old) }
        plateAnchor = nil
        phase = .placing
    }

    // MARK: Scanning

    func start() {
        guard case .ready = phase, let frame = arView.session.currentFrame else { return }
        let camRight = SIMD3(frame.camera.transform.columns.0.x, frame.camera.transform.columns.0.y,
                             frame.camera.transform.columns.0.z)
        fusion = TurntableFusion(centre: centre, up: up, cameraRight: camRight,
                                 side: size.side, resolution: size.resolution)
        framesCaptured = 0
        turnedFraction = 0
        stepIndex = 0
        nextAngle = 0
        startTime = frame.timestamp
        plateAnchor?.isEnabled = false   // keep the box out of the way while scanning
        phase = .scanning
        DiagLog.add("Turntable scan started (\(size.label), \(mode.rawValue), \(Int(secondsPerTurn)) s/turn)")
        if mode == .steps { captureStep() }
    }

    /// Hand mode: capture this stop, then ask for the next 15° turn.
    func captureStep() {
        guard case .scanning = phase, mode == .steps, let frame = arView.session.currentFrame else { return }
        let angle = Double(stepIndex) / Double(stepCount) * 2 * .pi
        capture(frame, angle: angle)
        stepIndex += 1
        turnedFraction = Double(stepIndex) / Double(stepCount)
        if stepIndex >= stepCount { finish() }
    }

    private func startPolling() {
        poller?.cancel()
        poller = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if let frame = self.arView.session.currentFrame {
                    self.trackingMessage = Self.message(for: frame)
                    self.depthAvailable = (frame.smoothedSceneDepth ?? frame.sceneDepth) != nil
                    if case .scanning = self.phase, self.mode == .motor {
                        let elapsed = frame.timestamp - self.startTime
                        let angle = elapsed / self.secondsPerTurn * 2 * .pi
                        self.turnedFraction = min(1, angle / (2 * .pi))
                        if angle >= self.nextAngle {
                            self.capture(frame, angle: angle)
                            self.nextAngle += 2 * .pi / 36   // a frame every 10°
                        }
                        if angle >= 2 * .pi + 0.05 { self.finish() }
                    }
                }
                try? await Task.sleep(for: .milliseconds(30))
            }
        }
    }

    private static func message(for frame: ARFrame) -> String? {
        switch frame.camera.trackingState {
        case .normal: return nil
        case .notAvailable: return "Tracking unavailable"
        case .limited(let reason):
            switch reason {
            case .excessiveMotion: return "Keep the phone still"
            case .insufficientFeatures: return "Needs more visible detail around the turntable"
            default: return "Hold still while tracking starts"
            }
        }
    }

    /// Copies one depth frame out of ARKit and hands it to the fusion volume.
    private func capture(_ frame: ARFrame, angle: Double) {
        guard let fusion, let depthData = frame.smoothedSceneDepth ?? frame.sceneDepth else { return }
        let depthMap = depthData.depthMap
        let width = CVPixelBufferGetWidth(depthMap), height = CVPixelBufferGetHeight(depthMap)
        let depth = Self.copyFloats(depthMap, width: width, height: height)
        let confidence = depthData.confidenceMap.map { Self.copyBytes($0, width: width, height: height) }
            ?? [UInt8](repeating: 2, count: width * height)

        let K = frame.camera.intrinsics
        let scale = Float(width) / Float(frame.camera.imageResolution.width)
        let signedAngle = Float(clockwise ? -angle : angle)
        let df = DepthFrame(width: width, height: height, depth: depth, confidence: confidence,
                            fx: K[0][0] * scale, fy: K[1][1] * scale,
                            cx: K[2][0] * scale, cy: K[2][1] * scale,
                            worldToCamera: frame.camera.transform.inverse,
                            theta: signedAngle)
        framesCaptured += 1
        pending += 1
        Task.detached(priority: .userInitiated) { [weak self] in
            await fusion.integrate(df)
            await self?.frameIntegrated()
        }
    }

    private func frameIntegrated() { pending -= 1 }

    // MARK: Finish

    func finish() {
        guard case .scanning = phase, let fusion else { return }
        phase = .processing
        let scan = scan
        let frames = framesCaptured
        Task {
            // Let in-flight frames land first.
            while pending > 0 { try? await Task.sleep(for: .milliseconds(100)) }
            let mesh = await fusion.extract()
            let result = await Task.detached(priority: .userInitiated) { () -> Result<Int, Error> in
                Result {
                    var t = MeshCleaner.largestPart(mesh)
                    guard t.count >= 3 else { throw MeshExporter.ExportError.noGeometry }
                    t = MeshExporter.placeOnBed(t)
                    try MeshCleaner.save(t, for: scan)
                    return t.count / 3
                }
            }.value
            switch result {
            case .success(let count):
                DiagLog.add("Turntable scan saved: \(frames) frames, \(count) triangles")
                self.saveThumbnail()
                self.stop()
                self.phase = .done
            case .failure:
                DiagLog.add("Turntable scan produced no surface (\(frames) frames)")
                self.phase = .failed("No object surface was found inside the scan box. Make sure the object sits fully inside the box, the phone is 25–40 cm away, and the turntable completes a full turn.")
            }
        }
    }

    func restart() {
        fusion = nil
        framesCaptured = 0
        turnedFraction = 0
        plateAnchor?.isEnabled = true
        phase = plateAnchor == nil ? .placing : .ready
    }

    private func saveThumbnail() {
        let url = scan.thumbURL
        arView.snapshot(saveToHDR: false) { image in
            if let data = image?.jpegData(compressionQuality: 0.8) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    // MARK: Pixel buffers

    private static func copyFloats(_ buffer: CVPixelBuffer, width: Int, height: Int) -> [Float] {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        var out = [Float](repeating: 0, count: width * height)
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return out }
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<height {
            let row = base.advanced(by: y * rowBytes).assumingMemoryBound(to: Float32.self)
            for x in 0..<width { out[y * width + x] = row[x] }
        }
        return out
    }

    private static func copyBytes(_ buffer: CVPixelBuffer, width: Int, height: Int) -> [UInt8] {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        var out = [UInt8](repeating: 0, count: width * height)
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return out }
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<height {
            let row = base.advanced(by: y * rowBytes).assumingMemoryBound(to: UInt8.self)
            for x in 0..<width { out[y * width + x] = row[x] }
        }
        return out
    }
}

private extension TurntableModel.Phase {
    var isScanningOrLater: Bool {
        switch self {
        case .placing, .ready: return false
        default: return true
        }
    }
}
