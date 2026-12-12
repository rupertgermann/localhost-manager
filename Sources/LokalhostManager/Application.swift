import SwiftUI
import ManagedLogCapture

@main
enum Application {
    static let captureArgument = "--capture-managed-output"

    static func main() {
        let arguments = CommandLine.arguments
        if arguments.dropFirst().first == captureArgument {
            guard arguments.count == 5 else { exit(125) }
            exit(capture_managed_command(arguments[2], arguments[3], arguments[4]))
        }
        LokalhostManagerApp.main()
    }
}

struct LokalhostManagerApp: App {
    @StateObject private var store = AppStore()
    var body: some Scene {
        Window("Localhost Manager", id: "overview") {
            Dashboard().environmentObject(store)
        }.defaultSize(width: 1000, height: 680)
    }
}
