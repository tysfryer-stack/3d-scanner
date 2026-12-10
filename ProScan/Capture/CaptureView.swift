import RealityKit
import SwiftUI

/// Full-screen flow: capture → (optionally) build model → done.
@MainActor
struct CaptureFlowView: View {
    @Environment(ScanStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    /// Created and started by the caller the moment "New Scan" is tapped,
    /// so the camera warms up while this screen is appearing.
    let model: CaptureModel
    var onFinished: (Scan) -> Void

    private var scan: Scan { model.scan }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            switch model.phase {
            case .capturing:
                CaptureView(model: model, onCancel: cancel)
            case .needsCameraAccess:
                CameraAccessView(onClose: cancel)
            case .captureComplete:
                CaptureCompleteView(
                    shots: scan.imageURLs.count,
                    buildNow: { model.phase = .reconstructing },
                    later: { close(showing: true) }
                )
            case .reconstructing:
                ReconstructionView(
                    scan: scan,
                    onDone: { close(showing: true) },
                    onClose: { close(showing: true) }
                )
            case .failed(let message):
                FailureView(message: message) { close(showing: !scan.imageURLs.isEmpty) }
            }
        }
        .onAppear {
            model.start()   // no-op if already started
            UIApplication.shared.isIdleTimerDisabled = true
        }
        .onDisappear {
            model.teardown()
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    private func cancel() {
        model.cancel()
        store.delete(scan)
        dismiss()
    }

    private func close(showing: Bool) {
        store.reload()
        dismiss()
        if showing { onFinished(scan) }
    }
}

// MARK: - Live capture screen

@MainActor
struct CaptureView: View {
    @Bindable var model: CaptureModel
    var onCancel: () -> Void

    var body: some View {
        ZStack {
            if let session = model.session {
                Group {
                    if model.passCompleted {
                        ObjectCapturePointCloudView(session: session)
                    } else {
                        ObjectCaptureView(session: session)
                    }
                }
                .ignoresSafeArea()
            }

            VStack(spacing: 12) {
                topBar
                Spacer()
                if let message = model.feedbackMessage, !model.passCompleted {
                    Text(message)
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                        .transition(.opacity)
                }
                bottomPanel
            }
            .padding()
            .animation(.easeInOut(duration: 0.2), value: model.feedbackMessage)
        }
        .overlay(alignment: .top) {
            if model.showTips {
                TipsCard { model.dismissTips() }
                    .padding(.top, 64)
                    .padding(.horizontal)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.25), value: model.showTips)
    }

    private var topBar: some View {
        HStack {
            Button(action: onCancel) {
                Image(systemName: "xmark")
                    .font(.headline)
                    .frame(width: 40, height: 40)
                    .background(.ultraThinMaterial, in: Circle())
            }
            Spacer()
            HStack(spacing: 10) {
                Label("Pass \(model.passNumber)", systemImage: "arrow.triangle.2.circlepath")
                Divider().frame(height: 14)
                Label("\(model.shots)", systemImage: "camera.fill")
            }
            .font(.footnote.weight(.semibold))
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(.ultraThinMaterial, in: Capsule())
            Spacer()
            Button { model.showTips.toggle() } label: {
                Image(systemName: "questionmark")
                    .font(.headline)
                    .frame(width: 40, height: 40)
                    .background(.ultraThinMaterial, in: Circle())
            }
        }
        .foregroundStyle(.white)
    }

    @ViewBuilder
    private var bottomPanel: some View {
        VStack(spacing: 14) {
            if model.passCompleted {
                passCompletePanel
            } else {
                switch model.state {
                case .initializing:
                    VStack(spacing: 10) {
                        ProgressView("Starting LiDAR camera…")
                        if model.slowStart {
                            // Safety net: the camera may already be ready even if the
                            // state hasn't come through – let the user carry on.
                            Text("Point at your object, then tap Continue.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            PrimaryButton(title: "Continue", systemImage: "viewfinder") {
                                model.continueToDetection()
                            }
                        }
                        if model.looksStuck {
                            Text("Still starting (status: \(model.stateName)).")
                                .font(.caption)
                                .foregroundStyle(.orange)
                            SecondaryButton(title: "Restart camera", systemImage: "arrow.clockwise") {
                                model.restartCamera()
                            }
                        }
                    }
                case .ready:
                    hint("Point at your object so the dot sits on it.")
                    PrimaryButton(title: "Continue", systemImage: "viewfinder") {
                        model.continueToDetection()
                    }
                case .detecting:
                    hint("Drag the box edges until it hugs the object.")
                    HStack {
                        SecondaryButton(title: "Reset", systemImage: "arrow.counterclockwise") { model.resetBox() }
                        PrimaryButton(title: "Start capture", systemImage: "record.circle") { model.startCapturing() }
                    }
                case .capturing:
                    hint(model.canFinish
                         ? (model.shots >= 100
                            ? "Plenty of photos – tap Finish."
                            : "Keep circling at this height until the ring fills, or tap Finish.")
                         : "Walk slowly all the way round until the ring around the object is full. Photos fire as you move (\(model.shots) so far).")
                    HStack(alignment: .center) {
                        SecondaryButton(title: "Finish", systemImage: "checkmark") { model.finish() }
                            .disabled(!model.canFinish)
                        Spacer()
                        Button { model.manualShot() } label: {
                            ZStack {
                                Circle().stroke(.white, lineWidth: 4).frame(width: 68, height: 68)
                                Circle().fill(.white).frame(width: 54, height: 54)
                            }
                        }
                        .disabled(!model.canManualShot)
                        .opacity(model.canManualShot ? 1 : 0.4)
                        .accessibilityLabel("Take a photo")
                        Spacer()
                        Color.clear.frame(width: 100, height: 1)
                    }
                case .finishing:
                    ProgressView("Saving photos…")
                default:
                    EmptyView()
                }
            }
        }
        .padding()
        .frame(maxWidth: .infinity)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private var passCompletePanel: some View {
        VStack(spacing: 12) {
            Text("Pass \(model.passNumber) done · \(model.shots) photos")
                .font(.headline)
            if model.passNumber == 1 {
                Text("One more lap from higher up, looking down, makes the build far more likely to work.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                PrimaryButton(title: "Scan again from higher up", systemImage: "arrow.up.and.down") {
                    model.nextPass(flip: false)
                }
                HStack {
                    SecondaryButton(title: "Flip object", systemImage: "arrow.uturn.down") { model.nextPass(flip: true) }
                        .opacity(model.flipLooksRisky ? 0.5 : 1)
                    SecondaryButton(title: "Finish", systemImage: "checkmark") { model.finish() }
                }
            } else {
                Text("Good coverage. Flip the object for a third pass to capture the underside, or finish now.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                PrimaryButton(title: "Finish & save", systemImage: "checkmark.circle.fill") { model.finish() }
                HStack {
                    SecondaryButton(title: "New height", systemImage: "arrow.up.and.down") { model.nextPass(flip: false) }
                    SecondaryButton(title: "Flip object", systemImage: "arrow.uturn.down") { model.nextPass(flip: true) }
                        .opacity(model.flipLooksRisky ? 0.5 : 1)
                }
            }
        }
    }

    private func hint(_ text: String) -> some View {
        Text(text)
            .font(.subheadline)
            .multilineTextAlignment(.center)
            .foregroundStyle(.white.opacity(0.9))
    }
}

// MARK: - Supporting screens

struct CaptureCompleteView: View {
    let shots: Int
    var buildNow: () -> Void
    var later: () -> Void

    var body: some View {
        VStack(spacing: 20) {
            Spacer()
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 64))
                .foregroundStyle(.cyan)
            Text("Capture saved").font(.title2.bold())
            Text("\(shots) photos with LiDAR depth.\nBuilding the model takes a few minutes – keep the app open.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            Spacer()
            PrimaryButton(title: "Build 3D model now", systemImage: "cube.fill", action: buildNow)
            Button("Do it later", action: later)
                .padding(.bottom)
        }
        .padding(24)
    }
}

struct FailureView: View {
    let message: String
    var close: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 48))
                .foregroundStyle(.orange)
            Text("Something went wrong").font(.title3.bold())
            Text(message).multilineTextAlignment(.center).foregroundStyle(.secondary)
            PrimaryButton(title: "Close", systemImage: "xmark", action: close)
        }
        .padding(24)
    }
}

struct TipsView: View {
    var done: () -> Void

    private let tips: [(String, String, String)] = [
        ("lightbulb.max", "Soft, even light", "Bright room, no harsh shadows or direct sun."),
        ("square.on.square.dashed", "Contrasting background", "Put the object on a plain surface with space to walk around it."),
        ("hand.raised", "Don't move the object", "Move yourself, not the object – except when flipping between passes."),
        ("figure.walk.circle", "Slow full circles", "Keep 30–60 cm away. Go round once low, once high."),
        ("sparkles", "Avoid shiny & clear", "Glossy, mirrored or see-through surfaces scan badly. A light dusting of matte spray helps."),
    ]

    var body: some View {
        NavigationStack {
            List(tips, id: \.1) { tip in
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(tip.1).font(.headline)
                        Text(tip.2).font(.subheadline).foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: tip.0).foregroundStyle(.cyan)
                }
                .padding(.vertical, 4)
            }
            .navigationTitle("Scan like a pro")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Got it", action: done) }
            }
        }
    }
}

struct TipsCard: View {
    var done: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Scan like a pro").font(.headline)
            Group {
                Label("Soft, even light – no harsh shadows", systemImage: "lightbulb.max")
                Label("Plain surface, room to walk around", systemImage: "square.on.square.dashed")
                Label("Move yourself, not the object", systemImage: "hand.raised")
                Label("Slow circles, 30–60 cm away", systemImage: "figure.walk.circle")
                Label("Shiny or clear things scan badly", systemImage: "sparkles")
            }
            .font(.footnote)
            Button("Got it", action: done)
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding()
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .foregroundStyle(.white)
    }
}

struct CameraAccessView: View {
    var onClose: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "camera.fill")
                .font(.system(size: 48))
                .foregroundStyle(.orange)
            Text("Camera access is off").font(.title3.bold())
            Text("ProScan needs the camera to scan. Turn it on in Settings → ProScan → Camera.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            PrimaryButton(title: "Open Settings", systemImage: "gear") {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
            Button("Close", action: onClose)
        }
        .padding(24)
    }
}

// MARK: - Buttons

struct PrimaryButton: View {
    let title: String
    let systemImage: String
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.headline)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
        }
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.capsule)
    }
}

struct SecondaryButton: View {
    let title: String
    let systemImage: String
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
        .frame(minWidth: 100)
    }
}
