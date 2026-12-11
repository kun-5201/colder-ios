import SwiftUI

@main
struct ColderApp: App {
    @StateObject private var state = ColderState()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(state)
        }
    }
}
