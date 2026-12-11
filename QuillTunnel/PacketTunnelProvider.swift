import NetworkExtension

/// Quills eigener Tunnel, wie LocalDevVPN: Pakete an 10.7.0.1 kommen mit vertauschter
/// Quell- und Zieladresse zurück. So landet Quill bei den Gerätediensten dieses iPhones.
final class PacketTunnelProvider: NEPacketTunnelProvider {
    static let interfaceAddress = "10.7.1.1"
    static let deviceAddress = "10.7.0.1"

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        let ipv4 = NEIPv4Settings(addresses: [Self.interfaceAddress], subnetMasks: ["255.255.255.255"])
        ipv4.includedRoutes = [NEIPv4Route(destinationAddress: Self.deviceAddress, subnetMask: "255.255.255.255")]
        ipv4.excludedRoutes = [.default()]
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: Self.deviceAddress)
        settings.ipv4Settings = ipv4
        setTunnelNetworkSettings(settings) { [weak self] error in
            if error == nil { self?.loop() }
            completionHandler(error)
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        completionHandler()
    }

    private func loop() {
        packetFlow.readPackets { [weak self] packets, protocols in
            guard let self else { return }
            var reflected = packets
            for index in reflected.indices where protocols[index].int32Value == AF_INET && reflected[index].count >= 20 {
                reflected[index].withUnsafeMutableBytes { bytes in
                    // IPv4-Kopf: Quelle ab Byte 12, Ziel ab Byte 16.
                    for offset in 12..<16 { bytes.swapAt(offset, offset + 4) }
                }
            }
            packetFlow.writePackets(reflected, withProtocols: protocols)
            loop()
        }
    }
}
