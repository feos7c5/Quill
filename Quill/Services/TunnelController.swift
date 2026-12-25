import Foundation
import NetworkExtension

/// Startet Quills eigenen Tunnel („Quill Tunnel“ unter Einstellungen → VPN), damit keine
/// weitere App nötig ist. iOS erlaubt nur ein VPN gleichzeitig; Quills Tunnel ersetzt also ein anderes.
/// Fehlt die VPN-Berechtigung, übernimmt die WireGuard-App (siehe `LoopbackView` und `loopback.rs`).
@MainActor
enum TunnelController {
    static let name = "Quill Tunnel"

    /// Bundle-ID der eingebetteten Tunnel-Erweiterung; sie ändert sich beim Umsignieren mit.
    private static var providerBundleID: String? {
        guard let plugIns = Bundle.main.builtInPlugInsURL,
              let items = try? FileManager.default.contentsOfDirectory(at: plugIns, includingPropertiesForKeys: nil) else { return nil }
        for url in items where url.pathExtension == "appex" {
            guard let bundle = Bundle(url: url),
                  let ext = bundle.object(forInfoDictionaryKey: "NSExtension") as? [String: Any],
                  ext["NSExtensionPointIdentifier"] as? String == "com.apple.networkextension.packet-tunnel" else { continue }
            return bundle.bundleIdentifier
        }
        return nil
    }

    /// Hat Apple dieser Installation die VPN-Berechtigung gegeben? (Für das Protokoll.)
    private static var profileAllowsTunnel: Bool {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url) else { return false }
        return data.range(of: Data("packet-tunnel-provider".utf8)) != nil
    }

    /// Stellt sicher, dass ein Tunnel läuft. Liefert eine verständliche Meldung, wenn das nicht geht.
    static func ensureRunning() async -> String? {
        guard let providerID = providerBundleID else {
            AppLog.write("Tunnel: extension missing in this installation")
            return String(localized: "Kein eigener Tunnel. „Tunnel über WireGuard“ nutzen.")
        }
        do {
            let managers = try await NETunnelProviderManager.loadAllFromPreferences()
            let manager = managers.first {
                ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == providerID
            } ?? NETunnelProviderManager()
            AppLog.write("Tunnel: \(providerID) status \(manager.connection.status.rawValue)")
            // „Bei Bedarf verbinden“: iOS hält den Tunnel selbst am Laufen und startet ihn nach
            // einem Abbruch (Netzwechsel, Neustart, Speicherdruck) wieder.
            let needsSetup = manager.protocolConfiguration == nil || !manager.isEnabled || !manager.isOnDemandEnabled
            if needsSetup {
                let proto = NETunnelProviderProtocol()
                proto.providerBundleIdentifier = providerID
                proto.serverAddress = "10.7.0.1"
                manager.protocolConfiguration = proto
                manager.localizedDescription = name
                manager.isEnabled = true
                let rule = NEOnDemandRuleConnect()
                rule.interfaceTypeMatch = .any
                manager.onDemandRules = [rule]
                manager.isOnDemandEnabled = true
                try await manager.saveToPreferences()
                try await manager.loadFromPreferences()
                AppLog.write("Tunnel: configured with connect on demand")
            }
            if manager.connection.status == .connected { return nil }
            try manager.connection.startVPNTunnel()
            for _ in 0..<40 where manager.connection.status != .connected {
                try await Task.sleep(for: .milliseconds(200))
            }
            AppLog.write("Tunnel: status \(manager.connection.status.rawValue)")
            return manager.connection.status == .connected
                ? nil
                : String(localized: "Quill Tunnel hat sich nicht verbunden.")
        } catch {
            AppLog.write("Tunnel: \(error) · VPN entitlement in profile: \(profileAllowsTunnel ? "yes" : "no")")
            return String(localized: "Keine VPN-Berechtigung. „Tunnel über WireGuard“ nutzen.")
        }
    }
}
