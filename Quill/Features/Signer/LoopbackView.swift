import SwiftUI

/// Tunnel über die WireGuard-App, wenn „Quill Tunnel“ fehlt oder keine VPN-Berechtigung hat.
struct LoopbackView: View {
    @Environment(DeviceLink.self) private var device

    private static let profile = Bundle.main.url(forResource: "Quill-Loopback", withExtension: "conf")!
    private static let appStore = URL(string: "https://apps.apple.com/app/id1441195209")!

    var body: some View {
        Form {
            Section {
                StepRow(number: 1, text: "WireGuard aus dem App Store laden.")
                StepRow(number: 2, text: "Profil in WireGuard öffnen oder in Dateien sichern.")
                StepRow(number: 3, text: "In WireGuard einschalten, dann zurück zu Quill.")
            } footer: {
                Text("Nur im WLAN und solange Quill läuft.")
            }
            Section {
                Link(destination: Self.appStore) { Label("WireGuard laden", systemImage: "arrow.down.app") }
                ShareLink(item: Self.profile) { Label("Profil sichern oder öffnen", systemImage: "square.and.arrow.up") }
                Button("Verbindung prüfen", systemImage: "network") { Task { await device.refresh() } }
                    .disabled(device.state == .checking)
            } footer: {
                switch device.state {
                case .ready: Text("Verbunden.")
                case .checking: Text("Prüfe Verbindung …")
                case .unreachable(let reason): Text(reason)
                case .unpaired: Text("Noch nicht gekoppelt.")
                }
            }
        }
        .navigationTitle("Tunnel über WireGuard")
        .navigationBarTitleDisplayMode(.inline)
    }
}
