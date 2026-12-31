import Foundation
import Observation
import SwiftData
import UIKit

/// LiveContainer laden, signieren und das Zertifikat übergeben.
///
/// Ohne JIT müssen Apps in LiveContainer signiert sein, und zwar mit dem Zertifikat,
/// das auch LiveContainer selbst signiert hat. LiveContainer importiert dieses
/// Zertifikat in seinen Einstellungen („Import Certificate“) als .p12 mit Passwort.
@MainActor
@Observable
final class LiveContainerService {
    struct Release: Equatable {
        let version: String
        let downloadURL: URL
    }

    static let releaseAPI = URL(string: "https://api.github.com/repos/LiveContainer/LiveContainer/releases/latest")!
    static let assetName = "LiveContainer.ipa"

    private(set) var latest: Release?
    private(set) var isLoading = false
    private(set) var downloadProgress: Double?

    private static let port: UInt16 = 8444
    @ObservationIgnored private var server: HTTPServer?
    @ObservationIgnored private var background: BackgroundTime?

    var isInstalled: Bool { UIApplication.shared.canOpenURL(LiveContainerLink.app) }

    /// Führt den anstehenden Schritt aus: an LiveContainer übergeben oder dort öffnen.
    func run(_ app: LibraryApp) async throws {
        if app.liveContainerStep == .open {
            try await open(LiveContainerLink.open(bundleID: app.bundleID))
        } else {
            try await handOver(app)
        }
    }

    /// LiveContainer lädt die IPA von einem kleinen Server in Quill, erreichbar nur auf diesem iPhone.
    /// Dafür läuft Quill im Hintergrund kurz weiter. Der Pfad ist zufällig, damit andere Apps die IPA nicht erraten.
    func handOver(_ app: LibraryApp) async throws {
        stopServer()
        let path = "/\(UUID().uuidString)/App.ipa"
        let server = HTTPServer(port: Self.port, loopbackOnly: true, handler: Self.handler(path: path, ipa: app.ipaURL) {
            Task { @MainActor in
                app.sentToLiveContainerAt = .now
                try? app.modelContext?.save()
            }
        })
        try server.start()
        self.server = server
        background = BackgroundTime(name: "quill.livecontainer") { [weak self] in self?.stopServer() }
        do {
            try await open(LiveContainerLink.install(from: URL(string: "http://127.0.0.1:\(Self.port)\(path)")!))
        } catch {
            stopServer()
            throw error
        }
    }

    /// Läuft auf der Server-Queue und darf deshalb nicht an den Main-Actor gebunden sein.
    private nonisolated static func handler(path: String, ipa: URL, onFetch: @escaping () -> Void) -> HTTPServer.Handler {
        { request in
            guard request.path == path else { return .text("Not found", status: 404) }
            if request.method == "GET" { onFetch() }
            return .file(ipa)
        }
    }

    private func open(_ url: URL) async throws {
        guard await UIApplication.shared.open(url) else {
            throw AppError("LiveContainer ließ sich nicht öffnen. Ist es installiert?")
        }
    }

    private func stopServer() {
        server?.stop()
        server = nil
        background?.end()
        background = nil
    }

    /// Nimmt nur Downloads aus dem offiziellen Repository an.
    func fetchLatest() async throws -> Release {
        isLoading = true
        defer { isLoading = false }
        var request = URLRequest(url: Self.releaseAPI)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw AppError("GitHub hat die Release-Daten nicht geliefert. Später erneut versuchen.")
        }
        struct Payload: Decodable {
            struct Asset: Decodable {
                let name: String
                let browserDownloadUrl: URL
            }
            let tagName: String
            let assets: [Asset]
        }
        let payload = try JSONDecoder.core.decode(Payload.self, from: data)
        guard let asset = payload.assets.first(where: { $0.name == Self.assetName }) else {
            throw AppError("Im aktuellen Release fehlt \(Self.assetName).")
        }
        guard asset.browserDownloadUrl.host == "github.com",
              asset.browserDownloadUrl.path.hasPrefix("/LiveContainer/LiveContainer/") else {
            throw AppError("Unerwartete Download-Adresse für LiveContainer.")
        }
        let release = Release(version: payload.tagName.trimmingCharacters(in: CharacterSet(charactersIn: "v")),
                              downloadURL: asset.browserDownloadUrl)
        latest = release
        return release
    }

    /// Lädt die IPA, prüft die Bundle-ID und legt sie in die Bibliothek.
    func download(_ release: Release, context: ModelContext) async throws -> LibraryApp {
        downloadProgress = 0
        defer { downloadProgress = nil }
        let (temporary, response) = try await URLSession.shared.download(from: release.downloadURL, delegate: ProgressDelegate { [weak self] value in
            Task { @MainActor in self?.downloadProgress = value }
        })
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw AppError("Der Download von LiveContainer ist fehlgeschlagen.")
        }
        return try await AppLibrary.importIPA(from: temporary, move: true, expecting: SigningPipeline.liveContainerBundleID, context: context)
    }
        return try await AppLibrary.importIPA(from: ipa, move: true, context: context)
    }

    /// Übergabe-Adresse von LiveContainer (wie bei SideStore): `livecontainer://certificate?cert=<Base64>&password=<Passwort>`.
    /// LiveContainer speichert Zertifikat und Passwort dann selbst, ohne Dateiauswahl.
    static func importURL(certificate: Data, password: String) -> URL {
        URL(string: "livecontainer://certificate?cert=\(certificate.base64EncodedString().urlEncoded)&password=\(password.urlEncoded)")!
    }

    /// Erzeugt die .p12 für LiveContainer. Beim Apple-Account wird das Zertifikat zusätzlich
    /// als Identität in Quill abgelegt, damit es unter „Export .p12“ erscheint.
    func certificateForLiveContainer(installed: InstalledApp, password: String, account: AppleAccountService,
                                     context: ModelContext) async throws -> URL {
        let data: Data
        switch installed.method {
        case .account:
            data = try await account.exportP12(password: password)
            _ = try? IdentityStore.importP12(data, password: password, origin: .appleAccount, context: context)
        case .identity:
            guard let identityID = installed.identityID,
                  let identity = try context.fetch(FetchDescriptor<SigningIdentity>(predicate: #Predicate { $0.id == identityID })).first else {
                throw AppError("Das Zertifikat, mit dem LiveContainer signiert wurde, fehlt.")
            }
            let url = try IdentityStore.export(identity, password: .new(password), profiles: [])
            data = try Data(contentsOf: url)
        }
        let url = try Paths.workDirectory("livecontainer").appendingPathComponent("LiveContainer-Zertifikat.p12")
        try data.write(to: url, options: .completeFileProtection)
        return url
    }
}

/// Meldet den Download-Fortschritt.
private final class ProgressDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let handler: @Sendable (Double) -> Void
    private var observation: NSKeyValueObservation?

    init(_ handler: @escaping @Sendable (Double) -> Void) {
        self.handler = handler
    }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        observation = task.progress.observe(\.fractionCompleted) { [handler] progress, _ in
            handler(progress.fractionCompleted)
        }
    }
}
