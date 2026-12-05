import SwiftUI

@main
struct ProScanApp: App {
    @State private var store = ScanStore()

    var body: some Scene {
        WindowGroup {
            LibraryView()
                .environment(store)
                .tint(.cyan)
                .preferredColorScheme(.dark)
        }
    }
}
