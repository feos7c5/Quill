import Foundation
import QuillCore

/// Dünne Brücke zum Rust-Kern (QuillCore.xcframework).
///
/// Alle Kernfunktionen blockieren; `run` und `perform` laufen deshalb auf einem
/// Hintergrund-Thread. Die Antwort ist immer `{"ok": …, "data"|"error": …}`.
enum Core {
    typealias Pointer = UnsafeMutablePointer<CChar>

    private struct Response<T: Decodable>: Decodable {
        let ok: Bool
        let data: T?
        let error: String?
        let detail: String?
    }

    private struct Ignored: Decodable {
        init(from decoder: Decoder) throws {}
    }

    /// Einmal beim App-Start.
    static func start() {
        CoreVault.restoreIfMissing()
        try? check(Paths.core.path.withCString { sc_init($0) })
    }

    /// Führt einen blockierenden Kernaufruf im Hintergrund aus und dekodiert `data`.
    static func run<T: Decodable & Sendable>(_ type: T.Type = T.self, _ call: @escaping @Sendable () -> Pointer?) async throws -> T {
        try await Task.detached(priority: .userInitiated) { try now(T.self, call()) }.value
    }

    /// Wie `run`, für Aufrufe, deren Ergebnis nicht gebraucht wird.
    static func perform(_ call: @escaping @Sendable () -> Pointer?) async throws {
        try await Task.detached(priority: .userInitiated) { try check(call()) }.value
    }

    /// Synchron, für schnelle Aufrufe ohne Netzwerk (Kopplungsstand, CSR, p12).
    static func now<T: Decodable>(_ type: T.Type = T.self, _ pointer: Pointer?) throws -> T {
        guard let data = try response(T.self, pointer) else { throw AppError("Unlesbare Antwort des Kerns.") }
        return data
    }

    /// Wie `now`, ohne Ergebnis.
    static func check(_ pointer: Pointer?) throws {
        _ = try response(Ignored.self, pointer)
    }

    /// Dekodiert die Antwort und gibt den Zeiger frei.
    private static func response<T: Decodable>(_ type: T.Type, _ pointer: Pointer?) throws -> T? {
        guard let pointer else { throw AppError("Der Kern hat nicht geantwortet.") }
        defer { sc_string_free(pointer) }
        let response: Response<T>
        do {
            response = try JSONDecoder.core.decode(Response<T>.self, from: Data(bytes: pointer, count: strlen(pointer)))
        } catch {
            throw AppError("Unerwartete Antwort des Kerns: \(error.localizedDescription)")
        }
        guard response.ok else {
            let message = response.error ?? "Unknown error."
            AppLog.write("Core error: \(message)\(response.detail.map { " · \($0)" } ?? "")")
            throw AppError(verbatim: localized(message, detail: response.detail))
        }
        return response.data
    }

    /// Meldungen des Kerns sind feste englische Sätze; die Übersetzung steht in `Core.xcstrings`.
    /// Vom technischen Detail erscheint nur die Ursache, der ganze Bericht steht im Protokoll.
    static func localized(_ message: String, detail: String? = nil) -> String {
        let text = Bundle.main.localizedString(forKey: message, value: message, table: "Core")
        guard let detail, !detail.isEmpty else { return text }
        return "\(text) (\(ErrorDetail.brief(detail)))"
    }
}

extension JSONDecoder {
    static let core: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }()
}

/// Hält einen Swift-Closure für den C-Fortschrittsrückruf am Leben.
final class CoreProgress: @unchecked Sendable {
    let handler: @Sendable (Double, String) -> Void

    init(_ handler: @escaping @Sendable (Double, String) -> Void) {
        self.handler = handler
    }

    /// Kontextzeiger für den Kern. Gültig, solange dieses Objekt lebt.
    var context: UnsafeMutableRawPointer { Unmanaged.passUnretained(self).toOpaque() }

    static let callback: sc_progress_cb = { context, fraction, message in
        guard let context else { return }
        let box = Unmanaged<CoreProgress>.fromOpaque(context).takeUnretainedValue()
        box.handler(fraction, message.map { Core.localized(String(cString: $0)) } ?? "")
    }
}

struct PairAdvert: Decodable, Sendable {
    let port: UInt16
    let name: String
    let serviceType: String
    let txt: [String: String]
}

struct PairSnapshot: Decodable, Sendable {
    struct Peer: Decodable, Sendable {
        let udid: String
        let name: String?
    }
    let phase: String
    let message: String
    let detail: String?
    let pin: String?
    let peer: Peer?
    let running: Bool
}

struct DeviceInfo: Decodable, Sendable {
    let udid: String?
    let name: String?
}

struct AccountTeam: Decodable, Sendable, Hashable, Identifiable {
    let id: String
    let name: String?
    let type: String?

    var displayName: String { name ?? id }
}

struct AccountStatus: Decodable, Sendable {
    let loggedIn: Bool
    let email: String?
    /// Gesetzt bei Zugang mit API-Schlüssel statt Apple-ID.
    let keyId: String?
    let name: String?
    let team: AccountTeam?
    let teams: [AccountTeam]?
}

struct AccountSignResult: Decodable, Sendable {
    let bundleId: String
}

struct AppIDQuota: Decodable, Sendable {
    struct Entry: Decodable, Sendable, Identifiable {
        let appIdId: String?
        let identifier: String
        let name: String
        let expires: Double?
        var id: String { identifier }
    }
    let available: Int?
    let max: Int?
    let appIds: [Entry]
}

struct AppleCertificate: Decodable, Sendable, Identifiable {
    let serial: String?
    let name: String?
    let machineName: String?
    let isQuill: Bool
    let expires: Double?
    var id: String { serial ?? name ?? "" }
}

struct CSRResult: Decodable, Sendable {
    let csrPem: String
    let keyPkcs8: String
}

struct P12Data: Decodable, Sendable {
    let p12: String
}

struct CertificateInfo: Decodable, Sendable {
    let commonName: String?
    let teamId: String?
    let organization: String?
    let serial: String
    let notAfter: Double
}
