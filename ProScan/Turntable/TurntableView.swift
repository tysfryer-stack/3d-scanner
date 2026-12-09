import RealityKit
import SwiftUI

/// Turntable scan screen: place → set up → spin → saved.
@MainActor
struct TurntableFlowView: View {
    @Environment(ScanStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let model: TurntableModel
    var onFinished: (Scan) -> Void

    var body: some View {
        ZStack {
            ARViewContainer(arView: model.arView)
                .ignoresSafeArea()
                .onTapGesture { location in model.setCentre(at: location) }

            VStack(spacing: 12) {
                topBar
                Spacer()
                if let msg = model.trackingMessage {
                    Text(msg)
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                }
                panel
            }
            .padding()
        }
        .onAppear {
            model.prepare()
            UIApplication.shared.isIdleTimerDisabled = true
        }
        .onDisappear {
            model.stop()
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    private var topBar: some View {
        HStack {
            Button {
                model.stop()
                if !model.scan.hasModel { store.delete(model.scan) }
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.headline)
                    .frame(width: 40, height: 40)
                    .background(.ultraThinMaterial, in: Circle())
            }
            Spacer()
            if case .scanning = model.phase {
                Label("\(model.framesCaptured) depth frames", systemImage: "rotate.3d")
                    .font(.footnote.weight(.semibold).monospacedDigit())
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: Capsule())
            }
            Spacer()
            Color.clear.frame(width: 40, height: 40)
        }
        .foregroundStyle(.white)
    }

    @ViewBuilder
    private var panel: some View {
        VStack(spacing: 14) {
            switch model.phase {
            case .placing:
                Text("Turntable scan").font(.headline)
                VStack(alignment: .leading, spacing: 6) {
                    Label("Put the phone on a stand 25–40 cm away, looking down at about 30°", systemImage: "iphone.gen3")
                    Label("Put the object in the middle of the turntable", systemImage: "circle.dotted")
                    Label("Tap the centre of the turntable on screen", systemImage: "hand.tap")
                }
                .font(.footnote)
                if !model.depthAvailable {
                    Text("Waiting for LiDAR depth…").font(.caption).foregroundStyle(.orange)
                }

            case .ready:
                Picker("Size", selection: Binding(get: { model.size }, set: { model.changeSize($0) })) {
                    ForEach(TurntableModel.Size.allCases) { Text("\($0.rawValue) · \($0.label)").tag($0) }
                }
                .pickerStyle(.segmented)
                Text("The object must fit inside the blue box. Tap again to move it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Picker("Turntable", selection: Binding(get: { model.mode }, set: { model.mode = $0 })) {
                    ForEach(TurntableModel.Mode.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                if model.mode == .motor {
                    Stepper(value: Binding(get: { model.secondsPerTurn }, set: { model.secondsPerTurn = $0 }),
                            in: 10...120, step: 5) {
                        Text("One turn takes \(Int(model.secondsPerTurn)) s").font(.subheadline)
                    }
                }
                Toggle("Turns clockwise (seen from above)", isOn: Binding(
                    get: { model.clockwise }, set: { model.clockwise = $0 }))
                    .font(.subheadline)
                HStack {
                    SecondaryButton(title: "Move", systemImage: "scope") { model.resetPlacement() }
                    PrimaryButton(title: model.mode == .motor ? "Start as it spins" : "Start",
                                  systemImage: "record.circle") { model.start() }
                }

            case .scanning:
                ProgressView(value: model.turnedFraction) {
                    Text(model.mode == .motor
                         ? "Keep the phone still while the turntable makes one full turn"
                         : "Stop \(model.stepIndex) of \(model.stepCount): turn the plate 15°, let it settle, then tap Capture")
                        .font(.subheadline)
                        .multilineTextAlignment(.center)
                }
                .tint(.cyan)
                HStack {
                    SecondaryButton(title: "Restart", systemImage: "arrow.counterclockwise") { model.restart() }
                    if model.mode == .steps {
                        PrimaryButton(title: "Capture", systemImage: "camera.fill") { model.captureStep() }
                    } else {
                        PrimaryButton(title: "Finish now", systemImage: "checkmark") { model.finish() }
                            .disabled(model.framesCaptured < 8)
                    }
                }

            case .processing:
                ProgressView("Building the model from \(model.framesCaptured) depth frames…")

            case .done:
                Image(systemName: "checkmark.seal.fill")
                    .font(.system(size: 44))
                    .foregroundStyle(.cyan)
                Text("Scan saved").font(.headline)
                PrimaryButton(title: "View & export", systemImage: "arrow.right.circle.fill") {
                    store.reload()
                    dismiss()
                    onFinished(model.scan)
                }

            case .failed(let message):
                Text(message)
                    .font(.subheadline)
                    .multilineTextAlignment(.center)
                PrimaryButton(title: "Try again", systemImage: "arrow.counterclockwise") { model.restart() }
            }
        }
        .padding()
        .frame(maxWidth: .infinity)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }
}
