import Foundation
import Observation
import QuillCore

/// Anmeldung mit der Apple-ID. Quill holt damit Zertifikat, App-IDs und Profile selbst.
///
/// Die Anmeldung läuft direkt gegen Apple. Zusätzlich braucht Apple Gerätekenndaten
/// („Anisette“), die eine App nicht selbst erzeugen kann; sie kommen von einem
/// Anisette-Server, dessen Adresse in den Einstellungen steht.
@MainActor
@Observable
final class AppleAccountService {
    struct TwoFactorRequest: Decodable, Equatable, Sendable {
        struct Number: Decodable, Equatable, Identifiable {
            let id: UInt32
            let number: String
        }
        let sms: Bool
        let unknown: Bool
        let lastError: String?
        let numbers: [Number]
        let selectedNumberId: UInt32?
    }

    enum State: Equatable {
        case signedOut
        case signingIn
        case needsCode(TwoFactorRequest)
        case signedIn
    }

    static let anisetteKey = "account.anisetteURL"
    static let defaultAnisette = "https://ani.iloader.app"
    private static let teamKey = "account.team"
    /// Apple-ID und Passwort liegen nur im Schlüsselbund; er übersteht eine Neuinstallation. Ohne „merken“ fehlt das Passwort.
    private static let emailKey = "account.email"
    private static let passwordKey = "account-password"
    private static let apiKeyKey = "account.apiKey"
    /// "1": Quill meldet sich mit dem API-Schlüssel an, nicht mit der Apple-ID. Die letzte Anmeldung entscheidet.
    private static let usesAPIKeyKey = "account.usesAPIKey"

    private(set) var state: State = .signedOut
    /// Bittet die Signieren-Ansicht, die Anmeldung zu öffnen (z. B. nach „Account wechseln“).
    var wantsLogin = false
    private(set) var status: AccountStatus?
    private(set) var lastError: String?

    @ObservationIgnored private var restoring: Task<Void, Never>?

    var email: String? { status?.email ?? Keychain.get(Self.emailKey) }
    /// Wer angemeldet ist, für die Anzeige: Name, Team beim API-Schlüssel oder Apple-ID.
    var displayName: String? { status?.name ?? (status?.keyId != nil ? team?.displayName : email) }

    var team: AccountTeam? { status?.team }
    var teams: [AccountTeam] { status?.teams ?? [] }
    var isSignedIn: Bool { state == .signedIn && status?.loggedIn == true }
    /// Angemeldet und Team gewählt: bereit zum Signieren.
    var isReady: Bool { isSignedIn && team != nil }

    private var anisetteURL: String {
        let value = (UserDefaults.standard.string(forKey: Self.anisetteKey) ?? "").trimmed
        return value.isEmpty ? Self.defaultAnisette : value
    }

    /// `interactive == false` (Kurzbefehl, Hintergrund): Verlangt Apple einen Code, bricht Quill sofort ab,
    /// statt zehn Minuten auf eine Eingabe zu warten, die niemand machen kann. Diese Meldung hat Vorrang vor der
    /// allgemeinen. Nach der Anmeldung sichert Quill die Kerndateien: So erkennt Apple dasselbe „Gerät“ nach einer
    /// Neuinstallation wieder und verlangt keinen neuen Code.
    func signIn(email: String, password: String, remember: Bool, interactive: Bool = true) async {
        lastError = nil
        state = .signingIn
        let anisette = anisetteURL
        let bridge = TwoFactorBridge { [weak self] request in
            Task { @MainActor in
                guard let self else { return }
                if interactive {
                    self.state = .needsCode(request)
                } else {
                    self.abortSignIn()
                    self.lastError = String(localized: "Apple verlangt einen Bestätigungscode. Bitte Quill öffnen und anmelden.")
                }
            }
        }
        do {
            let status = try await Core.run(AccountStatus.self) {
                withExtendedLifetime(bridge) {
                    email.withCString { e in
                        password.withCString { p in
                            anisette.withCString { a in
                                sc_account_login(e, p, a, TwoFactorBridge.callback, bridge.context)
                            }
                        }
                    }
                }
            }
            Keychain.set(email, for: Self.emailKey)
            if remember {
                Keychain.set(password, for: Self.passwordKey)
            } else {
                Keychain.delete(Self.passwordKey)
            }
            Keychain.delete(Self.usesAPIKeyKey)
            CoreVault.backup()
            self.status = status
            state = .signedIn
            await restoreTeamChoice()
        } catch {
            if interactive || lastError == nil { lastError = error.localizedDescription }
            state = .signedOut
        }
    }

    /// Der gespeicherte API-Schlüssel, auch wenn gerade die Apple-ID benutzt wird: Apple gibt ihn nur einmal heraus.
    var savedAPIKey: APIKey? {
        Keychain.get(Self.apiKeyKey).flatMap { try? JSONDecoder().decode(APIKey.self, from: Data($0.utf8)) }
    }

    /// Zugang mit App-Store-Connect-API-Schlüssel: ohne Passwort, Bestätigungscode und Anisette.
    func signIn(with key: APIKey) async {
        lastError = nil
        state = .signingIn
        do {
            let json = String(decoding: try JSONEncoder().encode(key), as: UTF8.self)
            status = try await Core.run(AccountStatus.self) { json.withCString { sc_account_login_key($0) } }
            Keychain.set(json, for: Self.apiKeyKey)
            Keychain.set("1", for: Self.usesAPIKeyKey)
            state = .signedIn
        } catch {
            lastError = error.localizedDescription
            state = .signedOut
        }
    }

    /// Meldet mit gespeichertem Zugang an, z. B. beim App-Start oder vor einem Refresh. Läuft das schon,
    /// warten weitere Aufrufe auf dasselbe Ergebnis.
    func restoreIfPossible(interactive: Bool = true) async {
        if restoring == nil, state == .signedOut {
            restoring = Task { await restore(interactive: interactive) }
        }
        await restoring?.value
        restoring = nil
    }

    private func restore(interactive: Bool) async {
        if Keychain.get(Self.usesAPIKeyKey) != nil, let key = savedAPIKey {
            await signIn(with: key)
        } else if let email = Keychain.get(Self.emailKey), let password = Keychain.get(Self.passwordKey) {
            await signIn(email: email, password: password, remember: true, interactive: interactive)
        }
    }

    func submitCode(_ code: String) { respond(["code": code]) }
    func sendSMS(to id: UInt32) { respond(["sms": id]) }
    func sendToDevices() { respond(["devices": true]) }
    func resendCode() { respond(["resend": true]) }

    func abortSignIn() {
        respond(["abort": true])
    }

    private func respond(_ answer: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: answer) else { return }
        let text = String(decoding: data, as: UTF8.self)
        try? Core.check(text.withCString { sc_account_two_factor_respond($0) })
        state = .signingIn
    }

    func select(team: AccountTeam) async {
        do {
            status = try await Core.run(AccountStatus.self) { team.id.withCString { sc_account_select_team($0) } }
            UserDefaults.standard.set(team.id, forKey: Self.teamKey)
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func restoreTeamChoice() async {
        guard team == nil, let saved = UserDefaults.standard.string(forKey: Self.teamKey),
              let match = teams.first(where: { $0.id == saved }) else { return }
        await select(team: match)
    }

    /// `forget`: auch Passwort, Account-Schlüssel und Anisette-Zustand löschen.
    func signOut(forget: Bool) async {
        if forget {
            try? await Core.perform { sc_account_forget() }
            Keychain.delete(Self.passwordKey)
            Keychain.delete(Self.emailKey)
            Keychain.delete(Self.apiKeyKey)
            Keychain.delete(Self.usesAPIKeyKey)
            CoreVault.clear()
            UserDefaults.standard.removeObject(forKey: Self.teamKey)
        } else {
            try? await Core.perform { sc_account_logout() }
        }
        status = nil
        state = .signedOut
    }

    func registerDevice(udid: String, name: String) async throws {
        try await Core.perform { udid.withCString { u in name.withCString { n in sc_account_register_device(u, n) } } }
    }

    func appIDQuota() async throws -> AppIDQuota {
        try await Core.run(AppIDQuota.self) { sc_account_app_ids() }
    }

    func deleteAppID(_ appIdId: String) async throws {
        try await Core.perform { appIdId.withCString { sc_account_delete_app_id($0) } }
    }

    func certificates() async throws -> [AppleCertificate] {
        try await Core.run([AppleCertificate].self) { sc_account_certificates() }
    }

    func revoke(serial: String) async throws {
        try await Core.perform { serial.withCString { sc_account_revoke_certificate($0) } }
    }

    /// Signiert einen vorbereiteten `.app`-Ordner an Ort und Stelle. Dabei kann der Kern den Account-Schlüssel anlegen;
    /// er wird sofort gesichert, sonst müsste Apple nach einer Neuinstallation ein weiteres Zertifikat ausstellen.
    func sign(appURL: URL, options: SignOptions, progress: @escaping @Sendable (Double, String) -> Void) async throws -> AccountSignResult {
        let optionsJSON = """
        {"increased_memory_limit":\(options.increasedMemoryLimit),"register_extensions":\(options.registerExtensions)}
        """
        let reporter = CoreProgress(progress)
        defer { CoreVault.backup() }
        return try await Core.run(AccountSignResult.self) {
            withExtendedLifetime(reporter) {
                appURL.path.withCString { path in
                    optionsJSON.withCString { opts in
                        sc_account_sign(path, opts, CoreProgress.callback, reporter.context)
                    }
                }
            }
        }
    }

    /// Exportiert das Account-Zertifikat als .p12 mit dem angegebenen Passwort.
    func exportP12(password: String) async throws -> Data {
        defer { CoreVault.backup() }
        let result = try await Core.run(P12Data.self) { password.withCString { sc_account_export_p12($0) } }
        guard let data = Data(base64Encoded: result.p12) else { throw AppError("Ungültige .p12 vom Kern.") }
        return data
    }
}

/// App-Store-Connect-API-Schlüssel; die Feldnamen erwartet der Kern.
struct APIKey: Codable, Sendable {
    var keyID: String
    var issuerID: String
    /// Inhalt der Datei `AuthKey_….p8`.
    var privateKey: String
    /// Unter diesem Namen liegt der Schlüssel des Zertifikats. Er bleibt fest, sonst entstünde ein zweites.
    var account: String

    enum CodingKeys: String, CodingKey {
        case keyID = "key_id", issuerID = "issuer_id", privateKey = "private_key", account
    }
}

/// Reicht die 2FA-Anfrage des Kerns an Swift weiter.
final class TwoFactorBridge: @unchecked Sendable {
    let handler: @Sendable (AppleAccountService.TwoFactorRequest) -> Void

    init(_ handler: @escaping @Sendable (AppleAccountService.TwoFactorRequest) -> Void) {
        self.handler = handler
    }

    var context: UnsafeMutableRawPointer { Unmanaged.passUnretained(self).toOpaque() }

    static let callback: sc_two_factor_cb = { context, json in
        guard let context, let json else { return }
        let bridge = Unmanaged<TwoFactorBridge>.fromOpaque(context).takeUnretainedValue()
        let data = Data(String(cString: json).utf8)
        guard let request = try? JSONDecoder.core.decode(AppleAccountService.TwoFactorRequest.self, from: data) else { return }
        bridge.handler(request)
    }
}

/// Sichert die kleinen Anmeldedateien des Kerns (Anisette-Zustand, Account-Schlüssel) im Schlüsselbund
/// und stellt sie nach einer Neuinstallation wieder her. Der Schlüsselbund bleibt bei Neuinstallation
/// erhalten, der App-Ordner nicht.
enum CoreVault {
    private static let key = "core.vault"
    private static let folders = ["anisette", "account"]
    /// Schutz gegen Ausreißer: Der Schlüsselbund ist nicht für große Daten gedacht.
    private static let maxBytes = 256 * 1024

    static func backup() {
        var files: [String: String] = [:]
        var total = 0
        for folder in folders {
            let root = Paths.core.appendingPathComponent(folder, isDirectory: true)
            guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]) else { continue }
            for case let url as URL in enumerator {
                guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                      let data = try? Data(contentsOf: url) else { continue }
                total += data.count
                guard total <= maxBytes else {
                    AppLog.write("Vault: backup skipped, \(total) bytes is too large")
                    return
                }
                let relative = folder + "/" + url.path.replacingOccurrences(of: root.path + "/", with: "")
                files[relative] = data.base64EncodedString()
            }
        }
        guard !files.isEmpty, let json = try? JSONEncoder().encode(files) else {
            AppLog.write("Vault: nothing to back up")
            return
        }
        Keychain.set(String(decoding: json, as: UTF8.self), for: key)
        AppLog.write("Vault: backed up \(files.count) files (\(total) bytes), stored: \(Keychain.get(key) != nil)")
    }

    /// Vor dem Start des Kerns aufrufen. Überschreibt nichts, was schon da ist.
    static func restoreIfMissing() {
        guard let text = Keychain.get(key),
              let files = try? JSONDecoder().decode([String: String].self, from: Data(text.utf8)) else {
            AppLog.write("Vault: no backup in the keychain")
            return
        }
        var restored = 0
        defer { AppLog.write("Vault: \(files.count) files in backup, \(restored) restored") }
        for (relative, base64) in files {
            guard !relative.contains(".."), let data = Data(base64Encoded: base64) else { continue }
            let url = Paths.core.appendingPathComponent(relative)
            guard !FileManager.default.fileExists(atPath: url.path) else { continue }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if (try? Paths.writeProtected(data, to: url)) != nil { restored += 1 }
        }
    }

    static func clear() { Keychain.delete(key) }
}
