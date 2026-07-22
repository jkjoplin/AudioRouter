// audio-router
// macOS per-app audio router built on Core Audio process taps (macOS 14.2+).
//
// Entry point only: with arguments we run the CLI (scripting / diagnostics);
// with none we launch the SwiftUI menu-bar app.

import Foundation

@main
struct AudioRouterLauncher {
    static func main() {
        if CommandLine.arguments.count > 1 {
            AudioRouterCLI.main()
        } else {
            AudioRouterUIApp.main()
        }
    }
}
