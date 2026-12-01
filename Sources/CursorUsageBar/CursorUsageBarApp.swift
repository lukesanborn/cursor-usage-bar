import SwiftUI

@main
struct CursorUsageBarApp: App {
    @StateObject private var store = UsageStore()

    var body: some Scene {
        MenuBarExtra(isInserted: Binding(
            get: { !store.isHiddenForScreenSharing },
            set: { _ in }
        )) {
            UsageMenuView(store: store)
        } label: {
            Text(store.menuBarTitle)
                .monospacedDigit()
        }
        .menuBarExtraStyle(.window)
    }
}
