import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    var onTerminate: (() -> Void)?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Keep app out of the Dock (menu bar accessory only)
        NSApp.setActivationPolicy(.accessory)
    }

    func applicationWillTerminate(_ notification: Notification) {
        onTerminate?()
    }
}

@main
struct NowPlayingAMZApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var client = AlexaBridgeClient()

    var body: some Scene {
        MenuBarExtra {
            PopoverView(client: client)
        } label: {
            MenuBarLabelView(client: client)
                .task {
                    let bridgeClient = client
                    appDelegate.onTerminate = {
                        MainActor.assumeIsolated {
                            bridgeClient.shutdown()
                        }
                    }
                    bridgeClient.start()
                }
        }
        .menuBarExtraStyle(.window)
    }
}

private struct MenuBarLabelView: View {
    @ObservedObject var client: AlexaBridgeClient

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: client.menuBarSymbolName)
            if let text = client.menuBarLabel {
                Text(text)
            }
        }
    }
}
