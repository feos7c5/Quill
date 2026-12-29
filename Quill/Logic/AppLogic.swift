import Foundation

// Reine Logik ohne iOS-Abhängigkeiten. `swift test` prüft sie bei jedem Build (siehe Package.swift).

enum RefreshOrder {
    /// Zuerst die am frühesten ablaufende App, Quill selbst zuletzt: iOS beendet Quill, sobald es ersetzt wird.
    static func sorted<App>(_ apps: [App], own: String?, bundleID: KeyPath<App, String>, expiration: KeyPath<App, Date>) -> [App] {
        apps.sorted { a, b in
            let aOwn = a[keyPath: bundleID] == own, bOwn = b[keyPath: bundleID] == own
            return aOwn == bOwn ? a[keyPath: expiration] < b[keyPath: expiration] : bOwn
        }
    }
}

enum DeletedApps {
    /// Bundle-IDs, die Quill kennt, das iPhone aber nicht mehr. Fehlt Quill selbst in der Liste des
    /// iPhones, ist sie unvollständig; dann gilt nichts als gelöscht.
    static func find(known: Set<String>, onDevice: Set<String>, own: String?) -> Set<String> {
        guard let own, onDevice.contains(own) else { return [] }
        return known.subtracting(onDevice)
    }
}

/// Was als Nächstes fehlt, bevor Quill installieren kann. `nil`: alles bereit.
enum SetupStep {
    case signIn, pair, connect

    static func next(canSign: Bool, isPaired: Bool, isConnected: Bool) -> SetupStep? {
        if !canSign { return .signIn }
        if !isPaired { return .pair }
        return isConnected ? nil : .connect
    }
}

/// Was für eine App in LiveContainer ansteht. Ob sie dort noch liegt, erfährt Quill nicht.
enum LiveContainerStep {
    case install, update, open

    static func next(sentAt: Date?, filesChangedAt: Date?) -> LiveContainerStep {
        guard let sentAt else { return .install }
        if let filesChangedAt, filesChangedAt > sentAt { return .update }
        return .open
    }
}

/// Befehle, die LiveContainer über sein URL-Schema annimmt.
enum LiveContainerLink {
    static let app = URL(string: "livecontainer://")!

    /// LiveContainer lädt die IPA von dieser Adresse und installiert sie.
    static func install(from ipa: URL) -> URL { link("install", "url", ipa.absoluteString) }

    /// LiveContainer legt Apps unter `<Bundle-ID>.app` ab und startet sie über diesen Ordnernamen.
    static func open(bundleID: String) -> URL { link("livecontainer-launch", "bundle-name", "\(bundleID).app") }

    private static func link(_ command: String, _ name: String, _ value: String) -> URL {
        var components = URLComponents()
        components.scheme = "livecontainer"
        components.host = command
        components.queryItems = [URLQueryItem(name: name, value: value)]
        return components.url!
    }
}

/// Stand der signierten Fassung einer App in der Bibliothek.
enum SigningState {
    case unsigned
    case current
    /// IPA, Angaben oder Zusätze haben sich seit dem Signieren geändert.
    case changed
    case expired

    static func of(signedAt: Date?, expires: Date?, filesChangedAt: Date?, sameOptions: Bool, now: Date = Date()) -> SigningState {
        guard let signedAt else { return .unsigned }
        if let filesChangedAt, filesChangedAt > signedAt { return .changed }
        guard sameOptions else { return .changed }
        if let expires, expires < now { return .expired }
        return .current
    }
}

enum ErrorDetail {
    /// Kurzfassung für die Anzeige. Fehlerberichte des Kerns enthalten je Ursache eine Zeile mit „●“ und
    /// darunter Quelltextpfade; gezeigt wird nur die eigentliche (letzte) Ursache.
    static func brief(_ detail: String) -> String {
        let lines = detail.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        let cause = lines.last { $0.hasPrefix("●") }?.dropFirst().trimmingCharacters(in: .whitespaces) ?? lines.first ?? ""
        return String((cause.components(separatedBy: " for url (").first ?? cause).prefix(200))
    }
}

/// Apple nennt die Schlüssel-ID nur im Dateinamen: `AuthKey_ABC1234567.p8`, nach erneutem Laden auch `… 2.p8`.
enum APIKeyFile {
    static func keyID(fileName: String) -> String? {
        guard fileName.hasPrefix("AuthKey_") else { return nil }
        let id = fileName.dropFirst("AuthKey_".count).prefix { $0.isASCII && ($0.isLetter || $0.isNumber) }
        return id.count == 10 ? String(id) : nil
    }
}

/// Zugangsschutz der WLAN-Übertragung (HTTP Basic: Benutzername beliebig, Passwort = Code).
enum TransferAccess {
    static func newCode() -> String {
        // Ohne verwechselbare Zeichen (0/o, 1/l/i).
        String((0..<8).map { _ in "abcdefghjkmnpqrstuvwxyz23456789".randomElement()! })
    }

    static func isAllowed(headers: [String: String], code: String) -> Bool {
        // Andere Webseiten dürfen die gemerkte Anmeldung des Browsers nicht mitbenutzen.
        if let origin = headers["origin"], origin != "http://\(headers["host"] ?? "")" { return false }
        guard let value = headers["authorization"], value.lowercased().hasPrefix("basic "),
              let data = Data(base64Encoded: String(value.dropFirst(6))),
              let colon = data.firstIndex(of: UInt8(ascii: ":")) else { return false }
        return data[data.index(after: colon)...].elementsEqual(code.utf8)
    }
}
