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
    @State private var showPrintGuide = false
    @State private var thumb: UIImage?
    @State private var showCleanup = false
    @State private var showViewer = false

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
                    if scan.hasTexturedModel {
                        Button {
                            preview = scan.modelURL
                        } label: {
                            Label("View in 3D & AR", systemImage: "arkit")
                        }
                    } else {
                        Button {
                            showViewer = true
                        } label: {
                            Label("View in 3D", systemImage: "cube.transparent")
                        }
                    }
                    Button {
                        showCleanup = true
                    } label: {
                        Label("Remove background", systemImage: "scissors")
                    }
                    .disabled(info == nil)
                    Button {
                        if UserDefaults.standard.bool(forKey: "printGuideSeen") {
                            sendToPrinter(scan)
                        } else {
                            showPrintGuide = true
                        }
                    } label: {
                        Label("Send to Bambu printer", systemImage: "printer.fill")
                            .font(.headline)
                    }
                    .disabled(info == nil)
                    if let warning = bedWarning {
                        Label(warning, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(.orange)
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
                        Label("Send photos to PC or Mac", systemImage: "desktopcomputer")
                    }
                } header: {
                    Text("Pro: full-detail build")
                } footer: {
                    Text("If the phone can't build a scan, send the \(photoCount) photos to a computer. Windows: open them in RealityScan (free, by Epic). Mac: run mac/reconstruct.swift for full detail.")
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
        .sheet(isPresented: $showPrintGuide) {
            PrintGuideView {
                UserDefaults.standard.set(true, forKey: "printGuideSeen")
                showPrintGuide = false
                // Let the guide close before the share sheet opens.
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(400))
                    sendToPrinter(scan)
                }
            }
            .presentationDetents([.large])
        }
        .sheet(item: $share) { item in
            ShareSheet(items: [item.url]).ignoresSafeArea()
        }
        .fullScreenCover(isPresented: $showViewer) {
            MeshViewerView(scan: scan)
        }
        .sheet(isPresented: $showCleanup) {
            CleanupView(scan: scan) { refresh = UUID() }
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

            if scan.hasTexturedModel {
                ShareLink(item: scan.modelURL) {
                    Label("USDZ – full colour textured model", systemImage: "paintpalette.fill")
                }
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

    /// Bambu build plates: X1/P1/A1 are 256 mm, A1 mini 180 mm.
    private var bedWarning: String? {
        guard let info else { return nil }
        let k: Float = (sizeMode == .fit && info.size.z > 0) ? Float(targetHeight) / info.size.z : 1
        let biggest = max(info.size.x, info.size.y, info.size.z) * k
        if biggest > 256 {
            return String(format: "%.0f mm – too big for a Bambu plate (256 mm). Use Fit height below.", biggest)
        }
        if biggest > 180 {
            return String(format: "%.0f mm – fits X1/P1/A1, too big for an A1 mini (180 mm).", biggest)
        }
        if biggest < 5 {
            return "Under 5 mm – very small. Use Fit height to scale it up."
        }
        return nil
    }

    /// Print-ready STL (current size setting) handed to the share sheet,
    /// ready to send to the computer running Bambu Studio.
    private func sendToPrinter(_ scan: Scan) {
        export(.stl, scan: scan)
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

// MARK: - Printing guide

struct PrintGuideView: View {
    var onContinue: () -> Void

    private let steps: [(String, String, String)] = [
        ("square.and.arrow.up", "Send the file to your computer",
         "Next, the share sheet opens. Pick OneDrive, Google Drive or Mail to yourself – anything you can open on the PC with Bambu Studio."),
        ("desktopcomputer", "Open it in Bambu Studio",
         "Drag the STL into Bambu Studio. It's already in millimetres, the right way up and sitting flat."),
        ("slider.horizontal.3", "Pick filament, then Slice plate",
         "Choose your filament and plate. Add supports if the scan has overhangs."),
        ("printer.fill", "Print",
         "Press Print – it goes to your printer over Wi-Fi. Watch it in Bambu Handy."),
    ]

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                        HStack(alignment: .top, spacing: 14) {
                            Text("\(index + 1)")
                                .font(.headline)
                                .frame(width: 28, height: 28)
                                .background(.cyan.opacity(0.25), in: Circle())
                            VStack(alignment: .leading, spacing: 4) {
                                Label(step.1, systemImage: step.0).font(.headline)
                                Text(step.2).font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                } footer: {
                    Text("Why not straight to the printer? Bambu printers only print files sliced in Bambu Studio, and Bambu Studio only runs on a computer. Bambu Handy can't open an STL yet.")
                }
            }
            .navigationTitle("Printing on a Bambu")
            .navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .bottom) {
                PrimaryButton(title: "Got it – send the STL", systemImage: "printer.fill", action: onContinue)
                    .padding()
            }
        }
    }
}
