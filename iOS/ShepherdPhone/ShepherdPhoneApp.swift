import SwiftUI

// Shepherd for iPhone — talk to the Claude Code sessions on your Macs from an iPhone. Reads each Mac's
// Shepherd board over Tailscale and sends dictated instructions with the board's `send` op.
@main
struct ShepherdPhoneApp: App {
    @State private var store = BoardStore()
    @State private var speaker = Speaker()
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(SettingsKey.hosts) private var hostsText = ""
    @AppStorage(SettingsKey.port) private var port = Int(defaultBoardPort)

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(store)
                .environment(speaker)
                .onAppear { configure() }
                .onChange(of: hostsText) { configure() }
                .onChange(of: port) { configure() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { store.start() } else if phase == .background, !store.keepAlive { store.stop(); speaker.stop() }
        }
    }

    private func configure() {
        store.configure(parseHostList(hostsText, defaultPort: UInt16(clamping: port)).hosts)
        store.start()
    }
}

enum SettingsKey {
    static let hosts = "hosts"            // one Mac per line: MagicDNS name or Tailscale IP, optional :port
    static let port = "port"              // default port (Shepherd's boardTCPPort)
    static let locale = "locale"          // speech recognition + read-aloud voice
    static let useOnDeviceAI = "useOnDeviceAI"
}
