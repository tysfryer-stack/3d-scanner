import SwiftUI

@MainActor
struct ReconstructionView: View {
    let scan: Scan
    var onDone: () -> Void
    var onClose: () -> Void

    @State private var recon: Reconstructor?
    @State private var started = Date()

    var body: some View {
        VStack(spacing: 24) {
            if let recon {
                content(recon)
            } else {
                ProgressView()
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            if recon == nil {
                let r = Reconstructor()
                recon = r
                r.start(scan: scan)
            }
            UIApplication.shared.isIdleTimerDisabled = true
        }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
        .interactiveDismissDisabled(recon?.isRunning ?? false)
    }

    @ViewBuilder
    private func content(_ r: Reconstructor) -> some View {
        switch r.status {
        case .idle, .running:
            Spacer()
            ZStack {
                Circle().stroke(.white.opacity(0.12), lineWidth: 14)
                Circle()
                    .trim(from: 0, to: r.progress)
                    .stroke(.cyan, style: StrokeStyle(lineWidth: 14, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.easeOut, value: r.progress)
                VStack(spacing: 4) {
                    Text("\(Int(r.progress * 100))%")
                        .font(.system(size: 44, weight: .bold, design: .rounded))
                        .monospacedDigit()
                    Text(r.stage).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .frame(width: 220, height: 220)
            Text("Building your 3D model").font(.title3.bold())
            TimelineView(.periodic(from: started, by: 1)) { context in
                let secs = Int(context.date.timeIntervalSince(started))
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Working · \(secs / 60):\(String(format: "%02d", secs % 60)) elapsed")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            Text(etaText(r.eta) + "The ring can sit at 0% for a few minutes while photos are lined up – that's normal. Keep ProScan open and the screen on.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Spacer()
            Button("Cancel", role: .destructive) {
                r.cancel()
                onClose()
            }
        case .done:
            Spacer()
            Image(systemName: "cube.transparent.fill")
                .font(.system(size: 72))
                .foregroundStyle(.cyan)
            Text("Model ready").font(.title2.bold())
            Spacer()
            PrimaryButton(title: "View & export", systemImage: "arrow.right.circle.fill", action: onDone)
        case .cancelled:
            Text("Cancelled. Your photos are kept – you can build the model later.")
                .multilineTextAlignment(.center)
            PrimaryButton(title: "Close", systemImage: "xmark", action: onClose)
        case .failed(let message):
            FailureView(message: message, close: onClose)
        }
    }

    private func etaText(_ eta: TimeInterval?) -> String {
        guard let eta, eta > 0 else { return "" }
        let minutes = Int((eta / 60).rounded(.up))
        return minutes <= 1 ? "Less than a minute left. " : "About \(minutes) min left. "
    }
}
