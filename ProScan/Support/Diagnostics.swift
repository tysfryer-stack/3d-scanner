import AVFoundation
import RealityKit
import SwiftUI
import UIKit

/// Small rolling log of what the scanner did, kept between launches so a
/// failed scan can be diagnosed afterwards.
enum DiagLog {
    private static let key = "diagLog"

    static func add(_ line: String) {
        let stamp = Date().formatted(date: .omitted, time: .standard)
        var lines = UserDefaults.standard.stringArray(forKey: key) ?? []
        lines.append("\(stamp)  \(line)")
        UserDefaults.standard.set(Array(lines.suffix(60)), forKey: key)
    }

    static var lines: [String] { UserDefaults.standard.stringArray(forKey: key) ?? [] }
    static func clear() { UserDefaults.standard.removeObject(forKey: key) }

    static var deviceModel: String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }
}

@MainActor
struct DiagnosticsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    private var rows: [(String, String)] {
        let auth: String = {
            switch AVCaptureDevice.authorizationStatus(for: .video) {
            case .authorized: return "Allowed"
            case .denied: return "Denied"
            case .restricted: return "Restricted"
            case .notDetermined: return "Not asked yet"
            @unknown default: return "Unknown"
            }
        }()
        let lidar = AVCaptureDevice.default(.builtInLiDARDepthCamera, for: .video, position: .back) != nil
        return [
            ("Device", DiagLog.deviceModel),
            ("iOS", UIDevice.current.systemVersion),
            ("LiDAR camera", lidar ? "Yes" : "No"),
            ("Object Capture supported", ObjectCaptureSession.isSupported ? "Yes" : "No"),
            ("On-device model building", PhotogrammetrySession.isSupported ? "Yes" : "No"),
            ("Camera permission", auth),
            ("Free storage", ByteCountFormatter.string(fromByteCount: ScanStore.freeSpace(), countStyle: .file)),
            ("ProScan scans use", ByteCountFormatter.string(fromByteCount: ScanStore.size(of: ScanPaths.root), countStyle: .file)),
            ("App version", Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"),
        ]
    }

    private var report: String {
        (rows.map { "\($0.0): \($0.1)" } + ["", "Log:"] + DiagLog.lines).joined(separator: "\n")
    }

    var body: some View {
        NavigationStack {
            List {
                Section("This phone") {
                    ForEach(rows, id: \.0) { LabeledContent($0.0, value: $0.1) }
                }
                Section("Last scan log") {
                    if DiagLog.lines.isEmpty {
                        Text("Nothing yet – try a scan, then come back.").foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(DiagLog.lines.enumerated()), id: \.offset) { _, line in
                            Text(line).font(.caption.monospaced())
                        }
                    }
                }
                Section {
                    Button(copied ? "Copied ✓" : "Copy report") {
                        UIPasteboard.general.string = report
                        copied = true
                    }
                    Button("Clear log", role: .destructive) { DiagLog.clear(); copied = false }
                } footer: {
                    Text("Paste the report into your chat with Claude to diagnose camera problems.")
                }
            }
            .navigationTitle("Diagnostics")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}
