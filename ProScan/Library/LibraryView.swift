import RealityKit
import SwiftUI

@MainActor
struct LibraryView: View {
    @Environment(ScanStore.self) private var store
    @State private var path: [UUID] = []
    @State private var capture: CaptureModel?
    @State private var walkaround: WalkaroundModel?
    @State private var turntable: TurntableModel?
    @State private var alertText: String?
    @State private var storagePrompt: (free: Int64, reclaimable: Int64)?
    @State private var showDiagnostics = false

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if store.scans.isEmpty {
                    ContentUnavailableView {
                        Label("No scans yet", systemImage: "cube.transparent")
                    } description: {
                        Text("Tap Walk-around scan and walk round any object – the 3D model builds live as you go. Small object? Put it on a turntable and use Turntable. Detailed photo gives the finest detail.")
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
                VStack(spacing: 8) {
                    PrimaryButton(title: "Walk-around scan", systemImage: "figure.walk.motion") { newWalkaround() }
                    HStack(spacing: 10) {
                        SecondaryButton(title: "Turntable", systemImage: "rotate.3d") { newTurntable() }
                        SecondaryButton(title: "Detailed photo", systemImage: "camera.aperture") { newScan() }
                    }
                }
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
        .fullScreenCover(item: $turntable) { model in
            TurntableFlowView(model: model) { finished in
                path = [finished.id]
            }
            .environment(store)
        }
        .fullScreenCover(item: $walkaround) { model in
            WalkaroundFlowView(model: model) { finished in
                path = [finished.id]
            }
            .environment(store)
        }
        .fullScreenCover(item: $capture) { model in
            CaptureFlowView(model: model) { finished in
                path = [finished.id]
            }
            .environment(store)
        }
        .confirmationDialog(storageTitle, isPresented: Binding(
            get: { storagePrompt != nil },
            set: { if !$0 { storagePrompt = nil } }
        ), titleVisibility: .visible) {
            if let prompt = storagePrompt, prompt.reclaimable > 0 {
                Button("Free up \(ByteCountFormatter.string(fromByteCount: prompt.reclaimable, countStyle: .file)) (old scan photos)") {
                    store.freeUpSpace()
                    if ScanStore.freeSpace() >= ScanStore.photoScanBytesNeeded {
                        newScan()
                    } else {
                        alertText = "Still not enough room. A detailed photo scan needs 4 GB free – delete some photos, videos or apps in iPhone Settings → General → iPhone Storage, or use Walk-around scan."
                    }
                }
            }
            Button("Use Walk-around scan instead") { newWalkaround() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("A detailed photo scan needs 4 GB of free storage. Freeing space only deletes the photos of scans that already have a model – your models stay. Walk-around scans need almost no space.")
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

    private var storageTitle: String {
        guard let prompt = storagePrompt else { return "Not enough storage" }
        return "Only \(ByteCountFormatter.string(fromByteCount: prompt.free, countStyle: .file)) free"
    }

    private func newTurntable() {
        guard TurntableModel.isSupported else {
            alertText = "Turntable scanning needs an iPhone or iPad with LiDAR (Pro models)."
            return
        }
        do {
            let model = TurntableModel(scan: try store.create())
            var instant = Transaction()
            instant.disablesAnimations = true
            withTransaction(instant) { turntable = model }
        } catch {
            alertText = error.localizedDescription
        }
    }

    private func newWalkaround() {
        guard WalkaroundModel.isSupported else {
            alertText = "Walk-around scanning needs an iPhone or iPad with LiDAR (Pro models)."
            return
        }
        do {
            let model = WalkaroundModel(scan: try store.create())
            var instant = Transaction()
            instant.disablesAnimations = true
            withTransaction(instant) { walkaround = model }
        } catch {
            alertText = error.localizedDescription
        }
    }

    private func newScan() {
        let free = ScanStore.freeSpace()
        if free > 0 && free < ScanStore.photoScanBytesNeeded {
            storagePrompt = (free, store.reclaimableBytes())
            return
        }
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
                Label(scan.hasModel ? (scan.hasTexturedModel ? "Full-colour model" : "LiDAR model") : "Photos only",
                      systemImage: scan.hasModel ? "cube.fill" : "photo.stack")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(scan.hasModel ? .cyan : .orange)
            }
        }
        .padding(.vertical, 4)
        .task(id: scan.id) { thumb = await Thumbnail.load(for: scan) }
    }
}
