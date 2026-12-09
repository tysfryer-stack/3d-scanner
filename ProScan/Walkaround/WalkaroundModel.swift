import ARKit
import RealityKit
import SwiftUI
import simd

/// Live LiDAR "walk-around" scanning: the mesh builds on screen as you walk,
/// with no photos and no separate model-building step.
@MainActor
@Observable
final class WalkaroundModel: Identifiable {
    enum Size: String, CaseIterable, Identifiable {
        case object = "Object"
        case large = "Large"
        case room = "Room"
        var id: String { rawValue }
        /// Keep geometry within this distance (m) of where you aimed. nil = everything.
        var radius: Float? {
            switch self {
            case .object: return 0.6
            case .large: return 1.5
            case .room: return nil
            }
        }
    }

    enum Phase { case aiming, scanning, saving, done, failed(String) }

    let scan: Scan
    nonisolated var id: UUID { scan.id }

    var phase: Phase = .aiming
    var size: Size = .object
    /// Drop floor, walls, ceiling and table using LiDAR's scene classification.
    var removeSurroundings = true
    var triangleCount = 0
    var trackingMessage: String?

    @ObservationIgnored let arView = ARView(frame: .zero)
    @ObservationIgnored private var config = ARWorldTrackingConfiguration()
    @ObservationIgnored private var focus: SIMD3<Float>?
    @ObservationIgnored private var poller: Task<Void, Never>?

    init(scan: Scan) {
        self.scan = scan
    }

    static var isSupported: Bool {
        ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh)
    }

    // MARK: Session

    func prepare() {
        arView.automaticallyConfigureSession = false
        arView.renderOptions.insert(.disableMotionBlur)
        config = ARWorldTrackingConfiguration()
        config.sceneReconstruction = ARWorldTrackingConfiguration.supportsSceneReconstruction(.meshWithClassification)
            ? .meshWithClassification : .mesh
        config.planeDetection = [.horizontal]
        config.environmentTexturing = .none
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
            config.frameSemantics.insert(.sceneDepth)
        }
        arView.session.run(config, options: [.resetTracking, .removeExistingAnchors])
        DiagLog.add("Walkaround ready · \(DiagLog.deviceModel) · iOS \(UIDevice.current.systemVersion)")
        startPolling()
    }

    func start() {
        focus = aimPoint()
        // Throw away anything meshed while aiming, then show the live mesh.
        arView.session.run(config, options: [.resetSceneReconstruction])
        arView.debugOptions.insert(.showSceneUnderstanding)
        triangleCount = 0
        phase = .scanning
        DiagLog.add("Walkaround started (\(size.rawValue))")
    }

    func restart() {
        arView.debugOptions.remove(.showSceneUnderstanding)
        arView.session.run(config, options: [.resetSceneReconstruction])
        triangleCount = 0
        phase = .aiming
    }

    func stop() {
        poller?.cancel()
        poller = nil
        arView.session.pause()
    }

    private func startPolling() {
        poller?.cancel()
        poller = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                guard let frame = self.arView.session.currentFrame else {
                    try? await Task.sleep(for: .milliseconds(400))
                    continue
                }
                if case .scanning = self.phase {
                    self.triangleCount = frame.anchors.reduce(0) { sum, anchor in
                        sum + ((anchor as? ARMeshAnchor)?.geometry.faces.count ?? 0)
                    }
                }
                self.trackingMessage = Self.message(for: frame.camera.trackingState)
                try? await Task.sleep(for: .milliseconds(400))
            }
        }
    }

    private static func message(for state: ARCamera.TrackingState) -> String? {
        switch state {
        case .normal: return nil
        case .notAvailable: return "Tracking unavailable"
        case .limited(let reason):
            switch reason {
            case .excessiveMotion: return "Slow down"
            case .insufficientFeatures: return "Point at something with more detail"
            case .initializing, .relocalizing: return "Move the phone slowly to start"
            @unknown default: return "Tracking limited"
            }
        }
    }

    /// The point in the middle of the screen, on whatever surface is there.
    private func aimPoint() -> SIMD3<Float> {
        let centre = CGPoint(x: arView.bounds.midX, y: arView.bounds.midY)
        if let hit = arView.raycast(from: centre, allowing: .estimatedPlane, alignment: .any).first {
            let c = hit.worldTransform.columns.3
            return SIMD3(c.x, c.y, c.z)
        }
        // Fall back to half a metre in front of the camera.
        let cam = arView.cameraTransform.matrix
        let pos = SIMD3(cam.columns.3.x, cam.columns.3.y, cam.columns.3.z)
        let forward = -SIMD3(cam.columns.2.x, cam.columns.2.y, cam.columns.2.z)
        return pos + forward * 0.5
    }

    // MARK: Finish

    func finish(onSaved: @escaping () -> Void) {
        guard case .scanning = phase, let frame = arView.session.currentFrame else { return }
        let anchors = frame.anchors.compactMap { $0 as? ARMeshAnchor }
        guard !anchors.isEmpty else {
            phase = .failed("No 3D data yet. Walk slowly around the object with the mesh showing, then tap Done.")
            return
        }
        phase = .saving
        arView.debugOptions.remove(.showSceneUnderstanding)

        // Thumbnail from the live camera view.
        let thumbURL = scan.thumbURL
        arView.snapshot(saveToHDR: false) { image in
            if let data = image?.jpegData(compressionQuality: 0.8) {
                try? data.write(to: thumbURL, options: .atomic)
            }
        }

        let scan = scan
        let focus = focus ?? .zero
        let radius = size.radius
        let dropSurroundings = removeSurroundings
        Task {
            let result = await Task.detached(priority: .userInitiated) { () -> Result<Int, Error> in
                Result {
                    var t = Self.triangles(from: anchors, focus: focus, radius: radius,
                                           dropSurroundings: dropSurroundings)
                    if dropSurroundings { t = MeshCleaner.largestPart(t) }
                    guard t.count >= 3 else { throw MeshExporter.ExportError.noGeometry }
                    t = MeshExporter.placeOnBed(t)
                    try MeshCleaner.save(t, for: scan)
                    return t.count / 3
                }
            }.value
            self.stop()
            switch result {
            case .success(let count):
                DiagLog.add("Walkaround saved: \(count) triangles")
                self.phase = .done
                onSaved()
            case .failure:
                DiagLog.add("Walkaround: nothing left after cropping")
                self.phase = .failed("Nothing was captured near where you aimed. Try again: aim the centre dot at the object, tap Start, and walk slowly all the way around it. Or pick Large or Room.")
            }
        }
    }

    /// Reads ARKit's mesh anchors into print-space triangles (mm, Z-up).
    nonisolated static func triangles(from anchors: [ARMeshAnchor], focus: SIMD3<Float>,
                                      radius: Float?, dropSurroundings: Bool) -> MeshExporter.Triangles {
        // ARMeshClassification raw values: 0 none, 1 wall, 2 floor, 3 ceiling,
        // 4 table, 5 seat, 6 window, 7 door.
        let dropped: Set<UInt8> = [1, 2, 3, 4, 6, 7]
        var out = MeshExporter.Triangles()

        for anchor in anchors {
            let g = anchor.geometry
            let vs = g.vertices, fs = g.faces
            let vBase = vs.buffer.contents().advanced(by: vs.offset)
            let fBase = fs.buffer.contents()
            let cls = g.classification
            let transform = anchor.transform

            func vertex(_ i: Int) -> SIMD3<Float> {
                let p = vBase.advanced(by: vs.stride * i).assumingMemoryBound(to: Float.self)
                let w = transform * SIMD4<Float>(p[0], p[1], p[2], 1)
                return SIMD3(w.x, w.y, w.z)
            }
            func index(_ face: Int, _ k: Int) -> Int {
                let ptr = fBase.advanced(by: (face * fs.indexCountPerPrimitive + k) * fs.bytesPerIndex)
                return fs.bytesPerIndex == 4
                    ? Int(ptr.loadUnaligned(as: UInt32.self))
                    : Int(ptr.loadUnaligned(as: UInt16.self))
            }

            out.reserveCapacity(out.count + fs.count * 3)
            for face in 0..<fs.count {
                if dropSurroundings, let cls {
                    let c = cls.buffer.contents().advanced(by: cls.offset + cls.stride * face).load(as: UInt8.self)
                    if dropped.contains(c) { continue }
                }
                let a = vertex(index(face, 0)), b = vertex(index(face, 1)), c = vertex(index(face, 2))
                if let radius {
                    let centre = (a + b + c) / 3
                    let flat = SIMD2(centre.x - focus.x, centre.z - focus.z)   // world is Y-up
                    if simd_length(flat) > radius { continue }
                    if abs(centre.y - focus.y) > max(radius * 2, 1) { continue }
                }
                // metres Y-up → millimetres Z-up (same as photo scans)
                for p in [a, b, c] { out.append(SIMD3(p.x, -p.z, p.y) * 1000) }
            }
        }
        return out
    }
}
