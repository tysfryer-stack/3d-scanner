import QuickLook
import SwiftUI

@MainActor
struct ScanDetailView: View {
    @Environment(ScanStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let scanID: UUID

    enum SizeMode: String, CaseIterable, Identifiable {
        case real = "Real size"
        case fit = "Fit height"
        var id: String { rawValue }
    }

    enum Format { case stl, obj }

    @State private var preview: URL?
    @State private var info: MeshExporter.MeshInfo?
    @State private var loadError: String?
    @State private var sizeMode: SizeMode = .real
    @State private var targetHeight: Double = 100
    @State private var share: ShareItem?
    @State private var busy: String?
    @State private var showBuild = false
    @State private var confirmDelete = false
    @State private var renaming = false
    @State private var newName = ""
    @State private var refresh = UUID()
    @State private var thumb: UIImage?

    var body: some View {
        if let scan = store.scan(id: scanID) {
            content(scan)
        } else {
            ContentUnavailableView("Scan not found", systemImage: "cube.transparent")
        }
    }

    private func content(_ scan: Scan) -> some View {
        let hasModel = scan.hasModel
        let photoCount = scan.imageURLs.count

        return List {
            Section {
                ZStack {
                    if let thumb {
                        Image(uiImage: thumb).resizable().scaledToFill()
                    } else {
                        Color.white.opacity(0.06)
                        Image(systemName: "cube.transparent").font(.largeTitle).foregroundStyle(.secondary)
                    }
                }
                .frame(height: 220)
                .clipped()
                .listRowInsets(EdgeInsets())

                if hasModel {
                    Button {
                        preview = scan.modelURL
                    } label: {
                        Label("View in 3D & AR", systemImage: "arkit")
                    }
                } else if photoCount > 0 {
                    Button {
                        showBuild = true
                    } label: {
                        Label("Build 3D model (\(photoCount) photos)", systemImage: "cube.fill")
                    }
                }
            }

            if hasModel {
                sizeSection
                exportSection(scan)
            }

            if photoCount > 0 {
                Section {
                    Button {
                        run("Zipping photos…") {
                            try MeshExporter.zipFolder(scan.imagesURL, name: scan.name + " photos")
                        }
                    } label: {
                        Label("Send photos to Mac", systemImage: "desktopcomputer")
                    }
                } header: {
                    Text("Pro: full-detail build")
                } footer: {
                    Text("AirDrop the \(photoCount) photos (with LiDAR depth) to your Mac and run mac/reconstruct.swift for full or raw detail – far finer than the phone can build.")
                }
            }

            Section {
                Button("Delete scan", role: .destructive) { confirmDelete = true }
            }
        }
        .navigationTitle(scan.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    newName = scan.name
                    renaming = true
                } label: {
                    Image(systemName: "pencil")
                }
            }
        }
        .overlay {
            if let busy {
                ProgressView(busy)
                    .padding(24)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
            }
        }
        .quickLookPreview($preview)
        .sheet(item: $share) { item in
            ShareSheet(items: [item.url]).ignoresSafeArea()
        }
        .fullScreenCover(isPresented: $showBuild) {
            ReconstructionView(
                scan: scan,
                onDone: { showBuild = false; refresh = UUID() },
                onClose: { showBuild = false; refresh = UUID() }
            )
        }
        .alert("Rename scan", isPresented: $renaming) {
            TextField("Name", text: $newName)
            Button("Save") { store.rename(scan, to: newName) }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Delete \(scan.name)?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete photos and model", role: .destructive) {
                store.delete(scan)
                dismiss()
            }
        }
        .alert("Error", isPresented: Binding(
            get: { loadError != nil },
            set: { if !$0 { loadError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(loadError ?? "")
        }
        .task(id: refresh) { await load(scan) }
    }

    // MARK: Sections

    @ViewBuilder
    private var sizeSection: some View {
        Section("Size") {
            if let info {
                let real = info.size
                let k: Float = (sizeMode == .fit && real.z > 0) ? Float(targetHeight) / real.z : 1
                let s = real * k
                LabeledContent("W × D × H", value: String(format: "%.1f × %.1f × %.1f mm", s.x, s.y, s.z))
                LabeledContent("Triangles", value: info.triangles.formatted())

                Picker("Size", selection: $sizeMode) {
                    ForEach(SizeMode.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)

                if sizeMode == .fit {
                    HStack {
                        Text("Height")
                        Spacer()
                        TextField("mm", value: $targetHeight, format: .number)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 80)
                        Text("mm").foregroundStyle(.secondary)
                    }
                }
            } else {
                HStack {
                    ProgressView()
                    Text("Measuring model…").foregroundStyle(.secondary)
                }
            }
        }
    }

    private func exportSection(_ scan: Scan) -> some View {
        Section {
            Button {
                export(.stl, scan: scan)
            } label: {
                Label("STL – for 3D printing", systemImage: "printer.fill")
            }
            .disabled(info == nil)

            Button {
                export(.obj, scan: scan)
            } label: {
                Label("OBJ – for CAD / Blender", systemImage: "square.stack.3d.up")
            }
            .disabled(info == nil)

            ShareLink(item: scan.modelURL) {
                Label("USDZ – full colour textured model", systemImage: "paintpalette.fill")
            }
        } header: {
            Text("Export")
        } footer: {
            Text("STL and OBJ are in millimetres, Z-up and sitting flat on the bed – drop straight into your slicer.")
        }
    }

    // MARK: Work

    private func load(_ scan: Scan) async {
        guard scan.hasModel else { info = nil; thumb = await Thumbnail.load(for: scan); return }
        // Size info comes from the cache instantly after the first open.
        let result = await Task.detached(priority: .userInitiated) { () -> Result<MeshExporter.MeshInfo, Error> in
            Result { try MeshExporter.prepare(scan) }
        }.value
        switch result {
        case .success(let value): info = value
        case .failure(let error): loadError = error.localizedDescription
        }
        thumb = await Thumbnail.load(for: scan)
    }

    private func export(_ format: Format, scan: Scan) {
        guard info != nil else { return }
        let height: Float? = sizeMode == .fit ? Float(targetHeight) : nil
        let name = scan.name
        run("Exporting…") {
            let cached = scan.printSTLURL
            // Real-size STL is already built: just hand over a named copy.
            if format == .stl && height == nil {
                let url = MeshExporter.exportURL(name: name, ext: "stl")
                try? FileManager.default.removeItem(at: url)
                try FileManager.default.copyItem(at: cached, to: url)
                return url
            }
            var t = try MeshExporter.readSTL(cached)
            if let height { t = MeshExporter.scaled(t, toHeight: height) }
            switch format {
            case .stl:
                let url = MeshExporter.exportURL(name: name, ext: "stl")
                try MeshExporter.writeSTL(t, to: url, header: "ProScan: \(name) (mm)")
                return url
            case .obj:
                let url = MeshExporter.exportURL(name: name, ext: "obj")
                try MeshExporter.writeOBJ(t, to: url)
                return url
            }
        }
    }

    /// Runs file work off the main thread, then opens the share sheet.
    private func run(_ label: String, _ work: @escaping @Sendable () throws -> URL) {
        busy = label
        Task {
            let result = await Task.detached(priority: .userInitiated) { Result { try work() } }.value
            busy = nil
            switch result {
            case .success(let url): share = ShareItem(url: url)
            case .failure(let error): loadError = error.localizedDescription
            }
        }
    }
}
