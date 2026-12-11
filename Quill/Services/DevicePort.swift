import Foundation
import Network

/// Findet den Port des Remote-Pairing-Dienstes dieses iPhones.
///
/// iOS vergibt den Port dynamisch und meldet ihn per Bonjour als `_remotepairing._tcp`
/// (so macht es auch SideStore). Über LocalDevVPN ist er dann unter `10.7.0.1:<Port>` erreichbar.
@MainActor
enum DevicePort {
    private static let lastKey = "device.lastPort"

    /// Liefert `host:port`: bevorzugt einen Port, der über das VPN antwortet.
    static func resolve(host: String, fallbackPort: UInt16) async -> String {
        var candidates: [UInt16] = await BonjourPorts.discover(seconds: 3)
        if let last = UserDefaults.standard.object(forKey: lastKey) as? Int, let port = UInt16(exactly: last) {
            candidates.append(port)
        }
        candidates.append(fallbackPort)
        var seen = Set<UInt16>()
        for port in candidates where seen.insert(port).inserted {
            if await reachable(host: host, port: port) {
                UserDefaults.standard.set(Int(port), forKey: lastKey)
                AppLog.write("Remote pairing port \(port) reachable at \(host)")
                return "\(host):\(port)"
            }
        }
        AppLog.write("No remote pairing port reachable at \(host); tried \(candidates.map(String.init).joined(separator: ", "))")
        return "\(host):\(UserDefaults.standard.object(forKey: lastKey) as? Int ?? Int(fallbackPort))"
    }

    private static func reachable(host: String, port: UInt16) async -> Bool {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return false }
        return await withCheckedContinuation { continuation in
            let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
            let once = OnceFlag()
            let finish: @Sendable (Bool) -> Void = { ok in
                guard once.set() else { return }
                connection.cancel()
                continuation.resume(returning: ok)
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: finish(true)
                case .failed, .cancelled: finish(false)
                default: break
                }
            }
            connection.start(queue: .global())
            DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) { finish(false) }
        }
    }
}

/// Sucht `_remotepairing._tcp` im lokalen Netz und sammelt die Ports.
@MainActor
private final class BonjourPorts: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    private let browser = NetServiceBrowser()
    private var services: [NetService] = []
    private var ports: [UInt16] = []

    static func discover(seconds: Double) async -> [UInt16] {
        let finder = BonjourPorts()
        return await finder.run(seconds: seconds)
    }

    private func run(seconds: Double) async -> [UInt16] {
        browser.delegate = self
        browser.searchForServices(ofType: "_remotepairing._tcp.", inDomain: "local.")
        try? await Task.sleep(for: .seconds(seconds))
        browser.stop()
        services.forEach { $0.stop() }
        return ports
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        services.append(service)
        service.delegate = self
        service.resolve(withTimeout: 2)
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        if let port = UInt16(exactly: sender.port), !ports.contains(port) { ports.append(port) }
    }
}
