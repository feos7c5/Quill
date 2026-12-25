import Foundation
import Observation
import QuillCore
import UIKit
import UserNotifications

/// Verbindung zu den Gerätediensten dieses iPhones: Remote Pairing über Quills Tunnel.
@MainActor
@Observable
final class DeviceLink {
    enum State: Equatable {
        case unpaired
        case checking
        case ready
        case unreachable(String)
    }

    static let addressKey = "device.address"
    static let defaultHost = "10.7.0.1"
    static let defaultPort = 49152
    private static let lastAddressKey = "device.lastAddress"
    private static let udidKey = "device.udid"
    private static let nameKey = "device.name"

    private(set) var state: State = .unpaired
    private(set) var info: DeviceInfo?
    /// Adresse der letzten erfolgreichen Verbindung.
    @ObservationIgnored private var address: String?
    @ObservationIgnored private var running: Task<Void, Never>?
    @ObservationIgnored private var pausing: Task<Void, Never>?

    init() {
        PairingStore.restore()
        state = isPaired ? .unreachable(String(localized: "Noch nicht geprüft.")) : .unpaired
    }

    var isPaired: Bool { FileManager.default.fileExists(atPath: Paths.pairingFile.path) }
    var isReady: Bool { state == .ready }

    /// UDID aus der letzten Prüfung oder der Kopplung.
    var udid: String? {
        info?.udid ?? UserDefaults.standard.string(forKey: Self.udidKey)
    }

    var deviceName: String { info?.name ?? UserDefaults.standard.string(forKey: Self.nameKey) ?? UIDevice.current.name }
    var developerMode: Bool? { info?.developerMode }

    // MARK: - Status

    /// Stellt die Verbindung her und prüft sie. Gleichzeitige Aufrufe teilen sich eine Prüfung.
    func refresh() async {
        if let running { return await running.value }
        let task = Task { await connect() }
        running = task
        await task.value
        running = nil
    }

    private func connect() async {
        guard isPaired else {
            state = .unpaired
            info = nil
            return
        }
        // Eine stehende Verbindung bleibt während der Prüfung „bereit“, damit die Ansicht nicht flackert.
        if state != .ready { state = .checking }

        let custom = (UserDefaults.standard.string(forKey: Self.addressKey) ?? "").trimmed
        var loopbackProblem: String?
        var tunnelProblem: String?
        var failure: Error?
        var tried: Set<String> = []

        func attempt(_ addresses: [String]) async -> Bool {
            for address in addresses where tried.insert(address).inserted {
                guard await DevicePort.isReachable(address) else { continue }
                do {
                    try await open(address)
                    return true
                } catch {
                    failure = error
                }
            }
            return false
        }

        if custom.isEmpty {
            // Falls stattdessen WireGuard mit Quills Profil verbunden ist: seine Pakete beantworten.
            // Belegt eine andere App den Port, kann sie antworten; deshalb trotzdem weiter probieren.
            await pausing?.value
            do {
                try await Core.perform { sc_loopback_start() }
            } catch {
                loopbackProblem = error.localizedDescription
            }
            tunnelProblem = await TunnelController.ensureRunning()
            // Zuerst die bekannten Adressen, die Bonjour-Suche kostet Zeit.
            let known = [UserDefaults.standard.string(forKey: Self.lastAddressKey), "\(Self.defaultHost):\(Self.defaultPort)"]
            if await attempt(known.compactMap { $0 }) { return }
            if await attempt(DevicePort.discover().map { "\(Self.defaultHost):\($0)" }) { return }
        } else if await attempt([custom]) {
            return
        }
        let reason = failure?.localizedDescription ?? loopbackProblem ?? tunnelProblem
            ?? String(localized: "Das iPhone ist nicht erreichbar. Unter Einstellungen → VPN „Quill Tunnel“ einschalten und erneut versuchen.")
        AppLog.write("Device unreachable, tried \(tried.sorted().joined(separator: ", ")): \(reason)")
        state = .unreachable(reason)
    }

    /// Gibt den Loopback-Port frei, solange Quill im Hintergrund nichts tut.
    func pause() {
        pausing = Task { try? await Core.perform { sc_loopback_stop() } }
    }

    private func open(_ address: String) async throws {
        let path = Paths.pairingFile.path
        let info = try await Core.run(DeviceInfo.self) {
            path.withCString { p in address.withCString { a in sc_device_info(p, a) } }
        }
        self.info = info
        self.address = address
        UserDefaults.standard.set(address, forKey: Self.lastAddressKey)
        if let udid = info.udid { UserDefaults.standard.set(udid, forKey: Self.udidKey) }
        if let name = info.name { UserDefaults.standard.set(name, forKey: Self.nameKey) }
        state = .ready
        AppLog.write("Device ready at \(address)")
    }

    /// Adresse einer funktionierenden Verbindung; verbindet neu, falls der Tunnel inzwischen weg ist.
    private func connectedAddress() async throws -> String {
        if state == .ready, let address, await DevicePort.isReachable(address) { return address }
        await refresh()
        if state == .ready, let address { return address }
        if case .unreachable(let reason) = state { throw AppError(verbatim: reason, stopsBatch: true) }
        throw AppError("Quill ist noch nicht gekoppelt. Unter „Koppeln ohne Computer“ koppeln.", stopsBatch: true)
    }

    // MARK: - Dienste

    func install(_ package: URL, progress: @escaping @Sendable (Double, String) -> Void) async throws {
        let address = try await connectedAddress()
        let path = Paths.pairingFile.path
        let reporter = CoreProgress(progress)
        try await Core.perform {
            withExtendedLifetime(reporter) {
                path.withCString { p in
                    address.withCString { a in
                        package.path.withCString { pkg in
                            sc_device_install(p, a, pkg, CoreProgress.callback, reporter.context)
                        }
                    }
                }
            }
        }
    }

    func uninstall(bundleID: String) async throws {
        let address = try await connectedAddress()
        let path = Paths.pairingFile.path
        try await Core.perform {
            path.withCString { p in address.withCString { a in bundleID.withCString { b in sc_device_uninstall(p, a, b) } } }
        }
    }

    func installedApps() async throws -> [DeviceApp] {
        let address = try await connectedAddress()
        let path = Paths.pairingFile.path
        return try await Core.run([DeviceApp].self) {
            path.withCString { p in address.withCString { a in sc_device_apps(p, a) } }
        }
    }

    // MARK: - Pairing-Datei

    /// Übernimmt eine Remote-Pairing-Datei (z. B. aus StikDebug oder SideStore).
    func importPairingFile(_ data: Data) throws {
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw AppError("Die Datei ist keine Pairing-Datei (.plist).")
        }
        if plist["HostCertificate"] != nil || plist["DeviceCertificate"] != nil {
            throw AppError("Das ist eine Lockdown-Pairing-Datei. Ab iOS 27 nutzt Quill nur Remote Pairing; bitte „Koppeln ohne Computer“ verwenden oder eine Remote-Pairing-Datei wählen.")
        }
        guard plist["identifier"] is String else {
            throw AppError("Die Datei ist keine Remote-Pairing-Datei.")
        }
        try PairingStore.save(data)
        info = nil
        state = .unreachable(String(localized: "Noch nicht geprüft."))
    }

    func didPair(udid: String, name: String?) {
        UserDefaults.standard.set(udid, forKey: Self.udidKey)
        if let name { UserDefaults.standard.set(name, forKey: Self.nameKey) }
        info = nil
        state = .unreachable(String(localized: "Noch nicht geprüft."))
    }

    func unpair() {
        PairingStore.delete()
        UserDefaults.standard.removeObject(forKey: Self.udidKey)
        UserDefaults.standard.removeObject(forKey: Self.nameKey)
        info = nil
        state = .unpaired
    }
}

/// Pairing-Datei mit Sicherung im Schlüsselbund, damit die Kopplung eine Neuinstallation übersteht.
enum PairingStore {
    private static let key = "pairing.file"

    static func save(_ data: Data) throws {
        try Paths.writeProtected(data, to: Paths.pairingFile)
        Keychain.set(data.base64EncodedString(), for: key)
    }

    static func delete() {
        try? FileManager.default.removeItem(at: Paths.pairingFile)
        Keychain.delete(key)
    }

    /// Beim Start: fehlende Datei wiederherstellen oder eine noch nicht gesicherte sichern.
    static func restore() {
        if let data = try? Data(contentsOf: Paths.pairingFile) {
            if Keychain.get(key) == nil { Keychain.set(data.base64EncodedString(), for: key) }
        } else if let text = Keychain.get(key), let data = Data(base64Encoded: text),
                  (try? Paths.writeProtected(data, to: Paths.pairingFile)) != nil {
            AppLog.write("Pairing restored from the keychain")
        }
    }
}

/// Kopplung ab iOS 27: Quill erscheint in Einstellungen → Datenschutz & Sicherheit →
/// Entwicklermodus als Rechner; der Nutzer tippt dort den Code ein, den Quill anzeigt.
///
/// Ablauf wie bei Husk und StikPair: Der Kern öffnet einen TCP-Port, Quill meldet ihn per Bonjour
/// an, die Einstellungen verbinden sich, der Kern liefert den Code. Der Code erscheint im
/// schwebenden Fenster (Bild im Bild) und in der Live-Aktivität.
///
/// Wichtig für den Nutzer: Die erste Abfrage in den Einstellungen ist der Gerätecode des iPhones,
/// erst danach verbindet sich das iPhone und Quill zeigt den 6-stelligen Code.
@MainActor
@Observable
final class PairingService {
    enum Phase: Equatable {
        case idle, listening, connected, pin(String), paired, failed(String), stopped
    }

    private(set) var phase: Phase = .idle
    private(set) var message = ""
    /// Die Freigabe „Lokales Netzwerk“ fehlt; die Ansicht bietet dann den Weg in die Einstellungen an.
    private(set) var needsLocalNetwork = false

    @ObservationIgnored private let advertiser = BonjourAdvertiser()
    @ObservationIgnored private var check: Task<Void, Never>?
    @ObservationIgnored private var poller: Task<Void, Never>?
    @ObservationIgnored private var lastLoggedPhase: String?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored var onPaired: ((PairSnapshot.Peer) -> Void)?

    var isRunning: Bool {
        switch phase {
        case .listening, .connected, .pin: return true
        default: return false
        }
    }

    func start() {
        guard !isRunning else { return }
        // In eine temporäre Datei schreiben; erst bei Erfolg ersetzt sie eine vorhandene Kopplung.
        let pending = Paths.support.appendingPathComponent("pairing.pending.plist")
        try? FileManager.default.removeItem(at: pending)
        // Erscheint in den Einstellungen als „Pair with Quill“.
        let hostName = "Quill"
        let advert: PairAdvert
        do {
            advert = try hostName.withCString { name in
                try pending.path.withCString { path in
                    try Core.now(PairAdvert.self, sc_pair_start(name, path))
                }
            }
        } catch {
            phase = .failed(error.localizedDescription)
            return
        }
        PairingLog.reset()
        PairingLog.write("Start, iOS \(UIDevice.current.systemVersion), port \(advert.port), \(NetworkState.shared.summary)")
        needsLocalNetwork = false
        phase = .listening
        message = String(localized: "Jetzt Einstellungen → Datenschutz & Sicherheit → Entwicklermodus öffnen und „Pair with Quill“ tippen. Zuerst fragt iOS nach dem Gerätecode des iPhones, danach erscheint der Quill-Code im schwebenden Fenster.")

        BonjourAdvertiser.onResult = { [weak self] error, name in
            guard let self, self.isRunning else { return }
            if error == 0 {
                PairingLog.write("Bonjour registered: \(name ?? advert.name)")
            } else if BonjourAdvertiser.isPolicyDenied(error) {
                self.fail(localNetwork: true)
            } else {
                PairingLog.write("Bonjour registration failed: \(error)")
                self.fail(String(localized: "Quill konnte sich nicht im lokalen Netzwerk anmelden. WLAN einschalten und erneut versuchen."))
            }
        }
        let error = advertiser.publish(name: advert.name, type: advert.serviceType, port: advert.port, txt: advert.txt)
        if error != 0 { BonjourAdvertiser.onResult?(error, nil) }

        // Prüfen, ob Quill so sichtbar ist, wie die Einstellungen suchen. Erkennt auch eine
        // verweigerte Freigabe „Lokales Netzwerk“.
        check = Task { [weak self] in
            let outcome = await LocalNetworkProbe.check(type: advert.serviceType, name: advert.name, seconds: 10)
            guard let self, !Task.isCancelled, self.isRunning else { return }
            switch outcome {
            case .visible: PairingLog.write("Quill is visible on the local network")
            case .denied: self.fail(localNetwork: true)
            case .notFound(let reason): PairingLog.write("Quill not found on the local network (\(reason))")
            }
        }

        KeepAlive.shared.begin()
        observeLifecycle()
        PairingActivityController.start()
        CodePictureInPicture.shared.prepare { [weak self] in
            // Fenster geschlossen, bevor die Kopplung fertig war: abbrechen.
            guard let self, self.isRunning else { return }
            PairingLog.write("Floating window closed by the user")
            self.cancel()
        }
        startPolling(pending: pending)
    }

    func cancel() {
        sc_pair_cancel()
    }

    private func fail(_ text: String = "", localNetwork: Bool = false) {
        if localNetwork {
            PairingLog.write("Local Network access denied")
            needsLocalNetwork = true
            phase = .failed(String(localized: "Quill hat keinen Zugriff auf das lokale Netzwerk. Unter Einstellungen → Apps → Quill „Lokales Netzwerk“ einschalten und erneut koppeln."))
        } else {
            phase = .failed(text)
        }
        cancel()
    }

    private func startPolling(pending: URL) {
        poller?.cancel()
        poller = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                guard let snapshot = try? Core.now(PairSnapshot.self, sc_pair_snapshot()) else { break }
                self.apply(snapshot, pending: pending)
                if !snapshot.running { break }
                try? await Task.sleep(for: .milliseconds(400))
            }
        }
    }

    private func apply(_ snapshot: PairSnapshot, pending: URL) {
        if snapshot.phase != lastLoggedPhase {
            lastLoggedPhase = snapshot.phase
            PairingLog.write("Phase \(snapshot.phase): \(snapshot.message)\(snapshot.detail.map { " · \($0)" } ?? "")")
        }
        if isRunning || snapshot.phase == "paired" {
            message = Core.localized(snapshot.message, detail: snapshot.detail)
        }
        switch snapshot.phase {
        case "listening":
            guard isRunning else { return }
            phase = .listening
            show(.waiting)
        case "connected":
            guard isRunning else { return }
            phase = .connected
            show(.connected)
        case "pin":
            guard isRunning, let pin = snapshot.pin else { return }
            phase = .pin(pin)
            show(.code(pin))
        case "paired":
            do {
                let data = try Data(contentsOf: pending)
                try PairingStore.save(data)
                try? FileManager.default.removeItem(at: pending)
                phase = .paired
                message = String(localized: "Gekoppelt. Quill verbindet sich jetzt.")
                if let peer = snapshot.peer { onPaired?(peer) }
            } catch {
                phase = .failed(String(localized: "Die Pairing-Datei konnte nicht gespeichert werden: \(error.localizedDescription)"))
            }
            finish()
        case "error":
            if isRunning { phase = .failed(Core.localized(snapshot.message, detail: snapshot.detail)) }
            finish()
        case "stopped":
            // Eine bereits gemeldete Ursache (z. B. fehlendes „Lokales Netzwerk“) nicht überschreiben.
            if case .failed = phase {} else { phase = .stopped }
            finish()
        default:
            break
        }
    }

    private func show(_ content: CodePictureInPicture.Content) {
        CodePictureInPicture.shared.show(content)
        switch content {
        case .waiting: PairingActivityController.update(.waiting)
        case .connected: PairingActivityController.update(.connected)
        case .code(let pin): PairingActivityController.update(.code, code: pin)
        case .paired, .failed: break
        }
    }

    private func finish() {
        poller?.cancel()
        poller = nil
        check?.cancel()
        check = nil
        advertiser.stop()
        BonjourAdvertiser.onResult = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        lastLoggedPhase = nil
        let paired = phase == .paired
        PairingActivityController.end(paired ? .paired : .failed)
        // Wachhalten erst beenden, wenn das schwebende Fenster zu ist; sonst hält iOS Quill an,
        // bevor es das Fenster schließen kann.
        CodePictureInPicture.shared.finish(paired ? .paired : .failed) {
            KeepAlive.shared.end()
        }
    }

    private func observeLifecycle() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                PairingLog.write("Quill in background · keep-alive \(KeepAlive.shared.isPlaying ? "on" : "off") · \(NetworkState.shared.summary)")
            }
        })
        observers.append(center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { PairingLog.write("Quill back in foreground") }
        })
    }
}
