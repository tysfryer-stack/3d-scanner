import SceneKit
import simd
import SwiftUI

/// "Remove background": cut off the table, trim the surroundings, keep the object.
@MainActor
struct CleanupView: View {
    let scan: Scan
    var onSaved: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var original: MeshExporter.Triangles?
    @State private var cleaned: MeshExporter.Triangles?
    @State private var options = MeshCleaner.Options()
    @State private var useRadius = false
    @State private var radius: Float = 100
    @State private var maxHeight: Float = 100
    @State private var maxRadius: Float = 200
    @State private var working = false
    @State private var errorText: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ZStack {
                    Color.black
                    if let cleaned, cleaned.count >= 3 {
                        MeshPreview(triangles: cleaned)
                    } else if original != nil {
                        Text("Nothing left – ease off the settings").foregroundStyle(.secondary)
                    } else {
                        ProgressView("Loading model…")
                    }
                    if working {
                        ProgressView().padding().background(.ultraThinMaterial, in: Circle())
                    }
                }
                .frame(maxHeight: .infinity)

                Form {
                    Section {
                        Button {
                            guard let original else { return }
                            options.cutBelow = MeshCleaner.detectTableHeight(original)
                            options.keepLargestPart = true
                        } label: {
                            Label("Auto-detect table", systemImage: "wand.and.stars")
                        }
                        .disabled(original == nil)

                        VStack(alignment: .leading) {
                            HStack {
                                Text("Cut off below")
                                Spacer()
                                Text("\(options.cutBelow, specifier: "%.1f") mm").monospacedDigit().foregroundStyle(.secondary)
                            }
                            Slider(value: $options.cutBelow, in: 0...max(1, maxHeight * 0.6), step: 0.5)
                        }

                        Toggle("Trim around the object", isOn: $useRadius)
                        if useRadius {
                            VStack(alignment: .leading) {
                                HStack {
                                    Text("Keep within")
                                    Spacer()
                                    Text("\(radius, specifier: "%.0f") mm").monospacedDigit().foregroundStyle(.secondary)
                                }
                                Slider(value: $radius, in: 5...max(10, maxRadius), step: 1)
                            }
                        }

                        Toggle("Keep only the main object", isOn: $options.keepLargestPart)
                    } footer: {
                        if let cleaned, let original {
                            Text("\(cleaned.count / 3) of \(original.count / 3) triangles kept. Drag the preview to spin it.")
                        }
                    }

                    Section {
                        Button("Reset to original", role: .destructive) {
                            options = MeshCleaner.Options()
                            useRadius = false
                        }
                    }
                }
                .frame(height: 330)
            }
            .navigationTitle("Remove background")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .disabled(cleaned == nil || (cleaned?.count ?? 0) < 3 || working)
                }
            }
            .alert("Couldn't clean model", isPresented: Binding(get: { errorText != nil }, set: { if !$0 { errorText = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(errorText ?? "") }
        }
        .task { await loadOriginal() }
        .task(id: currentOptions) { await recompute() }
    }

    private var currentOptions: MeshCleaner.Options {
        var o = options
        o.radius = useRadius ? radius : nil
        return o
    }

    private func loadOriginal() async {
        let scan = scan
        let result = await Task.detached(priority: .userInitiated) { () -> Result<MeshExporter.Triangles, Error> in
            Result { try MeshCleaner.loadOriginal(scan) }
        }.value
        switch result {
        case .success(let t):
            let size = MeshExporter.size(t)
            maxHeight = size.z
            maxRadius = max(size.x, size.y) / 2
            radius = maxRadius
            original = t
            // Start from the automatic guess.
            options.cutBelow = MeshCleaner.detectTableHeight(t)
            await recompute()
        case .failure(let error):
            errorText = error.localizedDescription
        }
    }

    private func recompute() async {
        guard let original else { return }
        try? await Task.sleep(for: .milliseconds(150))   // debounce slider drags
        guard !Task.isCancelled else { return }
        working = true
        let opts = currentOptions
        let result = await Task.detached(priority: .userInitiated) {
            MeshCleaner.clean(original, options: opts)
        }.value
        guard !Task.isCancelled else { return }
        cleaned = result
        working = false
    }

    private func save() {
        guard let cleaned else { return }
        let scan = scan
        working = true
        Task {
            let result = await Task.detached(priority: .userInitiated) { () -> Result<Void, Error> in
                Result { try MeshCleaner.save(cleaned, for: scan) }
            }.value
            working = false
            switch result {
            case .success:
                DiagLog.add("Background removed by hand (\(cleaned.count / 3) triangles kept)")
                onSaved()
                dismiss()
            case .failure(let error):
                errorText = error.localizedDescription
            }
        }
    }
}

/// Spinnable grey preview of a triangle mesh (SceneKit, Z-up shown upright).
struct MeshPreview: UIViewRepresentable {
    let triangles: MeshExporter.Triangles

    final class Coordinator { var shownCount = -1 }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> SCNView {
        let view = SCNView()
        view.backgroundColor = .black
        view.allowsCameraControl = true
        view.autoenablesDefaultLighting = true
        view.antialiasingMode = .multisampling4X
        update(view, context: context)
        return view
    }

    func updateUIView(_ view: SCNView, context: Context) {
        update(view, context: context)
    }

    private func update(_ view: SCNView, context: Context) {
        guard context.coordinator.shownCount != triangles.count else { return }
        context.coordinator.shownCount = triangles.count
        var positions = [SCNVector3]()
        var normals = [SCNVector3]()
        positions.reserveCapacity(triangles.count)
        normals.reserveCapacity(triangles.count)
        for i in Swift.stride(from: 0, to: triangles.count - 2, by: 3) {
            let a = triangles[i], b = triangles[i + 1], c = triangles[i + 2]
            var n = simd_cross(b - a, c - a)
            let len = simd_length(n)
            n = len > 0 ? n / len : SIMD3(0, 0, 1)
            for p in [a, b, c] {
                positions.append(SCNVector3(p.x, p.y, p.z))
                normals.append(SCNVector3(n.x, n.y, n.z))
            }
        }
        let indices = (0..<Int32(positions.count)).map { $0 }
        let geometry = SCNGeometry(
            sources: [SCNGeometrySource(vertices: positions), SCNGeometrySource(normals: normals)],
            elements: [SCNGeometryElement(indices: indices, primitiveType: .triangles)]
        )
        let material = SCNMaterial()
        material.diffuse.contents = UIColor(white: 0.8, alpha: 1)
        material.isDoubleSided = true
        geometry.materials = [material]

        let node = SCNNode(geometry: geometry)
        node.eulerAngles.x = -.pi / 2   // print space is Z-up; SceneKit is Y-up
        let scene = SCNScene()
        scene.rootNode.addChildNode(node)
        view.scene = scene
    }
}
