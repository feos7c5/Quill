import SwiftUI

/// Tunnel über die WireGuard-App, wenn „Quill Tunnel“ fehlt oder keine VPN-Berechtigung hat.
struct LoopbackView: View {
    @Environment(DeviceLink.self) private var device

    private static let profile = Bundle.main.url(forResource: "Quill-Loopback", withExtension: "conf")!
    private static let appStore = URL(string: "https://apps.apple.com/app/id1441195209")!

    var body: some View {
        List {
            Section {
                Link(destination: Self.appStore) { Label("App laden", systemImage: "1.circle.fill") }
                ShareLink(item: Self.profile) { Label("Profil in WireGuard öffnen", systemImage: "2.circle.fill") }
                Label("In WireGuard einschalten", systemImage: "3.circle.fill")
                Button { Task { await device.refresh() } } label: {
                    LabeledContent {
                        switch device.state {
                        case .checking: ProgressView()
                        case .ready: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        case .unpaired, .unreachable: EmptyView()
                        }
                    } label: {
                        Label("Verbinden", systemImage: "4.circle.fill")
                    }
                }
                .disabled(!device.isPaired || device.state == .checking)
            } footer: {
                if case .unreachable(let reason) = device.state { Text(reason) }
            }
        }
        .navigationTitle("WireGuard")
        .navigationBarTitleDisplayMode(.inline)
    }
}
