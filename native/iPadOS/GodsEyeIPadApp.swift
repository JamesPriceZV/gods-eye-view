import SwiftUI

@main
struct GodsEyeIPadApp: App {
    var body: some Scene {
        WindowGroup {
            FlightMapScreen()
        }
        .windowResizability(.contentMinSize)
    }
}
