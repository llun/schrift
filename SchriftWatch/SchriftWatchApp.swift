import SchriftCore
import SwiftUI

@main
struct SchriftWatchApp: App {
    @State private var localization = LocalizationStore()

    var body: some Scene {
        WindowGroup {
            ContentUnavailableView {
                Label(localization[.home_empty_title], systemImage: "doc.text")
            } description: {
                Text(localization[.watch_empty_body])
            }
        }
    }
}
