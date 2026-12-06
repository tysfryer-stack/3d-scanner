import RealityKit
import SwiftUI

@MainActor
struct LibraryView: View {
    @Environment(ScanStore.self) private var store
    @State private var path: [UUID] = []
    @State private var capture: CaptureModel?
    @State private var alertText: String?
    @State private var showDiagnostics = false

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if store.scans.isEmpty {
                    ContentUnavailableView {
                        Label("No scans yet", systemImage: "cube.transparent")
                    } description: {
                        Text("Tap New Scan and walk around any object. ProScan uses your iPhone's LiDAR to build a true-to-size 3D model you can print.")
                    }
                } else {
                    List {
                        ForEach(store.scans) { scan in
                            NavigationLink(value: scan.id) { ScanRow(scan: scan) }
                        }
                        .onDelete { offsets in
                            offsets.map { store.scans[$0] }.forEach(store.delete)
                        }
                    }
                    .listStyle(.insetGrouped)
                }
            }
            .navigationTitle("ProScan")
            .navigationDestination(for: UUID.self) { id in
                ScanDetailView(scanID: id)
            }
            .safeAreaInset(edge: .bottom) {
                PrimaryButton(title: "New Scan", systemImage: "viewfinder") { newScan() }
                    .padding(.horizontal, 24)
                    .padding(.bottom, 8)
            }
            .refreshable { store.reload() }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showDiagnostics = true } label: { Image(systemName: "stethoscope") }
                        .accessibilityLabel("Diagnostics")
                }
            }
            .sheet(isPresented: $showDiagnostics) { DiagnosticsView() }
        }
        .fullScreenCover(item: $capture) { model in
            CaptureFlowView(model: model) { finished in
                path = [finished.id]
            }
            .environment(store)
        }
        .alert("Can't scan", isPresented: Binding(
            get: { alertText != nil },
            set: { if !$0 { alertText = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(alertText ?? "")
        }
    }

    private func newScan() {
        guard ObjectCaptureSession.isSupported else {
            alertText = "Object Capture needs an iPhone or iPad with LiDAR (Pro models) running iOS 17 or later."
            return
        }
        do {
            let model = CaptureModel(scan: try store.create())
            model.start()   // warm up the camera + LiDAR right away
            var instant = Transaction()
            instant.disablesAnimations = true
            withTransaction(instant) { capture = model }
        } catch {
            alertText = error.localizedDescription
        }
    }
}

struct ScanRow: View {
    let scan: Scan
    @State private var thumb: UIImage?

    var body: some View {
        HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 10).fill(.white.opacity(0.08))
                if let thumb {
                    Image(uiImage: thumb).resizable().scaledToFill()
                } else {
                    Image(systemName: "cube").foregroundStyle(.secondary)
                }
            }
            .frame(width: 60, height: 60)
            .clipShape(RoundedRectangle(cornerRadius: 10))

            VStack(alignment: .leading, spacing: 4) {
                Text(scan.name).font(.headline)
                Text(scan.created, format: .dateTime.day().month().hour().minute())
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Label(scan.hasModel ? "3D model ready" : "Photos only",
                      systemImage: scan.hasModel ? "cube.fill" : "photo.stack")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(scan.hasModel ? .cyan : .orange)
            }
        }
        .padding(.vertical, 4)
        .task(id: scan.id) { thumb = await Thumbnail.load(for: scan) }
    }
}
