import Foundation
import Network

/// Findet und prüft die Adresse des Remote-Pairing-Dienstes dieses iPhones.
@MainActor
enum DevicePort {
    /// Antwortet unter `host:port` ein Dienst?
    static func isReachable(_ address: String) async -> Bool {
        guard let colon = address.lastIndex(of: ":"),
              let port = NWEndpoint.Port(String(address[address.index(after: colon)...])) else { return false }
        let host = address[..<colon].trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return await withCheckedContinuation { continuation in
            let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp)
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
            DispatchQueue.global().asyncAfter(deadline: .now() + 2.5) { finish(false) }
        }
    }

    /// iOS vergibt den Port dynamisch und meldet ihn per Bonjour als `_remotepairing._tcp`. Dauert 3 Sekunden.
    static func discover() async -> [Int] {
        await BonjourPorts().run(seconds: 3)
    }
}

/// Sucht `_remotepairing._tcp` im lokalen Netz und sammelt die Ports.
@MainActor
private final class BonjourPorts: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    private let browser = NetServiceBrowser()
    private var services: [NetService] = []
    private var ports: [Int] = []

    func run(seconds: Double) async -> [Int] {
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
        if !ports.contains(sender.port) { ports.append(sender.port) }
    }
}
