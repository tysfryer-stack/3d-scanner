import ARKit
import RealityKit
import SwiftUI

/// Full-screen walk-around scan: aim → Start → walk around → Done.
@MainActor
struct WalkaroundFlowView: View {
    @Environment(ScanStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let model: WalkaroundModel
    var onFinished: (Scan) -> Void

    var body: some View {
        ZStack {
            ARViewContainer(arView: model.arView).ignoresSafeArea()

            if case .aiming = model.phase {
                Image(systemName: "plus.circle")
                    .font(.system(size: 44, weight: .light))
                    .foregroundStyle(.white.opacity(0.9))
            }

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
                Label("\(model.triangleCount.formatted()) triangles", systemImage: "cube.transparent")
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
            case .aiming:
                Text("Aim the + at your object")
                    .font(.headline)
                Picker("Size", selection: Binding(get: { model.size }, set: { model.size = $0 })) {
                    ForEach(WalkaroundModel.Size.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                Toggle("Remove floor, walls & table", isOn: Binding(
                    get: { model.removeSurroundings }, set: { model.removeSurroundings = $0 }))
                    .font(.subheadline)
                PrimaryButton(title: "Start", systemImage: "record.circle") { model.start() }

            case .scanning:
                Text("Walk slowly all the way around. Fill in the gaps until the object is fully covered by the mesh.")
                    .font(.subheadline)
                    .multilineTextAlignment(.center)
                HStack {
                    SecondaryButton(title: "Restart", systemImage: "arrow.counterclockwise") { model.restart() }
                    PrimaryButton(title: "Done", systemImage: "checkmark") {
                        model.finish { store.reload() }
                    }
                    .disabled(model.triangleCount < 50)
                }

            case .saving:
                ProgressView("Saving your scan…")

            case .done:
                Image(systemName: "checkmark.seal.fill")
                    .font(.system(size: 44))
                    .foregroundStyle(.cyan)
                Text("Scan saved").font(.headline)
                PrimaryButton(title: "View & export", systemImage: "arrow.right.circle.fill") {
                    dismiss()
                    onFinished(model.scan)
                }

            case .failed(let message):
                Text(message)
                    .font(.subheadline)
                    .multilineTextAlignment(.center)
                PrimaryButton(title: "Try again", systemImage: "arrow.counterclockwise") {
                    model.prepare()
                    model.phase = .aiming
                }
            }
        }
        .padding()
        .frame(maxWidth: .infinity)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }
}

struct ARViewContainer: UIViewRepresentable {
    let arView: ARView
    func makeUIView(context: Context) -> ARView { arView }
    func updateUIView(_ uiView: ARView, context: Context) {}
}

/// Full-screen spinnable preview of the print mesh (used for walk-around scans,
/// which have no textured USDZ for AR Quick Look).
@MainActor
struct MeshViewerView: View {
    let scan: Scan
    @Environment(\.dismiss) private var dismiss
    @State private var triangles: MeshExporter.Triangles?

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                if let triangles {
                    MeshPreview(triangles: triangles).ignoresSafeArea(edges: .bottom)
                } else {
                    ProgressView()
                }
            }
            .navigationTitle(scan.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .task {
            let url = scan.printSTLURL
            triangles = await Task.detached { try? MeshExporter.readSTL(url) }.value
        }
    }
}
