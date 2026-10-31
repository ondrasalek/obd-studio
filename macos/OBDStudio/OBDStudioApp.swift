import SwiftUI

@main
struct OBDStudioApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup("OBD Studio") {
            ContentView().environment(model).frame(minWidth: 960, minHeight: 640)
        }
    }
}
