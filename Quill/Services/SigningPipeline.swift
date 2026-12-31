import Foundation
import Observation
import SwiftData

/// Womit signiert wird.
enum SigningMethod {
    /// Zertifikat und Profil über die Apple-ID.
    case account
    /// Eigene Identität; `profile == nil` wählt automatisch das beste passende Profil.
    case identity(SigningIdentity, profile: ProfileRecord?)
}

struct SigningInput {
    var source: LibraryApp
    var options: SignOptions
    var method: SigningMethod
    var install = true
}

/// Ein Signiervorgang von der unsignierten IPA bis zur installierten App.
@MainActor
@Observable
final class SigningPipeline {
    nonisolated static let liveContainerBundleID = "com.kdt.livecontainer"

    private(set) var isRunning = false
    private(set) var progress: Double = 0
    private(set) var status = ""
    private(set) var log: [String] = []
    private(set) var failed = false
    /// App in der Bibliothek, um die es gerade oder zuletzt ging.
    private(set) var sourceID: UUID?

    @ObservationIgnored private let device: DeviceLink
    @ObservationIgnored private let account: AppleAccountService
    @ObservationIgnored private let ota: InstallService

    init(device: DeviceLink, account: AppleAccountService, ota: InstallService) {
        self.device = device
        self.account = account
        self.ota = ota
    }

    /// Bevorzugter Weg: Apple-Account, wenn angemeldet; sonst die neueste gültige Identität.
    func defaultMethod(context: ModelContext) -> SigningMethod? {
        if account.isReady { return .account }
        let identities = (try? context.fetch(FetchDescriptor<SigningIdentity>(sortBy: [SortDescriptor(\.addedAt, order: .reverse)]))) ?? []
        return identities.first { !$0.isExpired }.map { .identity($0, profile: nil) }
    }

    // MARK: - Ablauf

    @discardableResult
    func run(_ input: SigningInput, context: ModelContext) async throws -> InstalledApp? {
        guard !isRunning else { throw AppError("Es läuft bereits ein Signiervorgang.") }
        isRunning = true
        failed = false
        progress = 0
        status = ""
        log = []
        sourceID = input.source.id
        defer { isRunning = false }
        do {
            return try await perform(input, context: context)
        } catch {
            failed = true
            status = String(localized: "Fehlgeschlagen: \(error.localizedDescription)")
            log.append(status)
            throw error
        }
    }

    private func perform(_ input: SigningInput, context: ModelContext) async throws -> InstalledApp? {
        let startedAt = Date.now
        let logger: SigningService.Log = { [weak self] line in Task { @MainActor in self?.append(line) } }
        let isLiveContainer = input.source.bundleID == Self.liveContainerBundleID

        step(0.05, String(localized: "Bereite App vor …"))
        let prepared = try await SigningService.prepare(
            PrepareRequest(ipaURL: input.source.ipaURL, options: input.options,
                           libraries: input.source.extras(.libraries),
                           iconData: input.source.extras(.icon).first.flatMap { try? Data(contentsOf: $0) }),
            log: logger
        )
        defer { prepared.cleanup() }

        let signedIPA: URL
        let installTarget: URL
        let expiration: Date
        let teamID: String
        let bundleID: String
        let certificateName: String
        let identityID: UUID?

        switch input.method {
        case .account:
            guard account.isReady else {
                throw AppError("Nicht mit der Apple-ID angemeldet oder kein Team gewählt.", stopsBatch: true)
            }
            guard let udid = device.udid else {
                throw AppError("Quill kennt die UDID dieses iPhones noch nicht. Zuerst das Gerät koppeln.", stopsBatch: true)
            }
            step(0.15, String(localized: "Registriere Gerät …"))
            try await account.registerDevice(udid: udid, name: device.deviceName)
            step(0.2, String(localized: "Signiere mit Apple-Account …"))
            let result = try await account.sign(appURL: prepared.appURL, options: input.options) { [weak self] fraction, message in
                Task { @MainActor in self?.step(0.2 + 0.4 * fraction, message) }
            }
            let signedApp = URL(fileURLWithPath: result.appPath)
            let profile = try ProvisioningProfile(url: signedApp.appendingPathComponent("embedded.mobileprovision"))
            expiration = profile.expirationDate
            teamID = account.team?.id ?? profile.teamID
            bundleID = result.bundleId ?? prepared.bundleID
            certificateName = String(localized: "Apple-Account (\(account.team?.displayName ?? teamID))")
            identityID = nil
            signedIPA = try await SigningService.packInBackground(signedApp, log: logger)
            // Ordner statt IPA installieren: idevice installiert Ordner als Upgrade, die Daten bleiben.
            installTarget = signedApp

        case .identity(let identity, let chosenProfile):
            let profiles = (try? context.fetch(FetchDescriptor<ProfileRecord>())) ?? []
            guard let profile = chosenProfile ?? IdentityStore.bestProfile(
                for: identity, bundleID: prepared.bundleID, udid: device.udid, in: profiles
            ) else {
                throw AppError("Kein gültiges Profil für „\(prepared.bundleID)“ zu diesem Zertifikat gefunden. Passendes .mobileprovision importieren oder die Bundle-ID anpassen.")
            }
            var entitlements = input.source.extras(.entitlements).first
            if isLiveContainer, entitlements == nil {
                entitlements = try Self.liveContainerEntitlements(profile: profile)
            }
            step(0.2, String(localized: "Signiere mit „\(identity.name)“ …"))
            signedIPA = try await SigningService.signWithIdentity(
                prepared, p12URL: identity.p12URL, password: identity.password, profileURL: profile.fileURL,
                entitlementsURL: entitlements, removeProvision: input.options.excludeProvisioningProfile, log: logger
            )
            expiration = min(profile.expirationDate, identity.expirationDate)
            teamID = profile.teamID
            bundleID = prepared.bundleID
            certificateName = identity.name
            identityID = identity.id
            installTarget = input.source.signedURL // Dorthin wird sie unten abgelegt.
        }

        step(0.62, String(localized: "Lege signierte App ab …"))
        try AppLibrary.storeSigned(signedIPA, for: input.source, options: input.options, certificateName: certificateName,
                                   until: expiration, startedAt: startedAt, context: context)
        guard input.install else {
            step(1, String(localized: "Signiert."))
            return nil
        }

        func save() throws -> InstalledApp {
            let installed = try record(
                name: prepared.name, bundleID: bundleID, originalBundleID: input.source.bundleID, version: prepared.version,
                teamID: teamID, method: input.method, identityID: identityID, source: input.source,
                options: input.options, isLiveContainer: isLiveContainer, signedAt: startedAt, expiration: expiration, context: context
            )
            RefreshService.scheduleReminder(for: installed)
            WidgetPublisher.publish()
            return installed
        }
        // Ersetzt Quill sich selbst, beendet iOS Quill dabei: vorher speichern. Scheitert die Installation,
        // gilt er wieder als veraltet; das Ablaufdatum berichtigt `AppServices.updateOwnEntry()`.
        let own = bundleID == Bundle.main.bundleIdentifier ? try save() : nil

        if device.isPaired {
            do {
                try await device.install(installTarget) { [weak self] fraction, message in
                    Task { @MainActor in self?.step(0.65 + 0.35 * fraction, message) }
                }
            } catch {
                own?.refreshedAt = .distantPast
                own?.version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? prepared.version
                try? context.save()
                throw error
            }
        } else if ota.isConfigured {
            // Ohne Kopplung über itms-services. Klappt, wenn dieses iPhone im Profil registriert ist;
            // beim bezahlten Account erledigt das Quill selbst über die UDID.
            step(0.9, String(localized: "Übergebe an iOS …"))
            try ota.install(ipaURL: input.source.signedURL, bundleID: bundleID, version: prepared.version, title: prepared.name)
        } else {
            throw AppError("Zum Installieren entweder über „Koppeln ohne Computer“ koppeln oder unter Einstellungen → „Installation ohne Kopplung“ einrichten. Die signierte IPA liegt in der Bibliothek.")
        }

        let installed = try save()
        step(1, String(localized: "Installiert."))
        return installed
    }

    /// Signiert eine installierte App neu und installiert sie als Upgrade (Daten bleiben).
    /// `interactive == false` für Kurzbefehle und Hintergrund: keine 2FA-Dialoge.
    func refresh(_ app: InstalledApp, context: ModelContext, interactive: Bool = true) async throws {
        guard let sourceID = app.sourceAppID,
              let source = try context.fetch(FetchDescriptor<LibraryApp>(predicate: #Predicate { $0.id == sourceID })).first else {
            throw AppError("Die ursprüngliche IPA von „\(app.name)“ ist nicht mehr in der Bibliothek. Bitte erneut importieren und signieren.")
        }
        try await run(SigningInput(source: source, options: app.nextOptions(from: source), method: method(for: app, context: context, interactive: interactive)),
                      context: context)
    }

    /// Signiert mit den aktuellen Angaben und installiert: eine schon installierte App wie zuletzt, sonst mit dem bevorzugten Weg.
    func install(_ source: LibraryApp, context: ModelContext) async throws {
        let id: UUID? = source.id
        let method: SigningMethod
        if let installed = try context.fetch(FetchDescriptor<InstalledApp>(predicate: #Predicate { $0.sourceAppID == id })).first {
            method = try await self.method(for: installed, context: context, interactive: true)
        } else {
            await account.restoreIfPossible()
            guard let preferred = defaultMethod(context: context) else {
                throw AppError("Noch kein Zertifikat vorhanden. Zuerst mit der Apple-ID anmelden oder ein Zertifikat (.p12) mit Profil importieren.")
            }
            method = preferred
        }
        try await run(SigningInput(source: source, options: source.options, method: method), context: context)
    }

    private func method(for app: InstalledApp, context: ModelContext, interactive: Bool) async throws -> SigningMethod {
        switch app.method {
        case .account:
            await account.restoreIfPossible(interactive: interactive)
            guard account.isReady else {
                throw AppError(verbatim: account.lastError ?? String(localized: "Zum Erneuern bitte mit der Apple-ID anmelden."), stopsBatch: true)
            }
            return .account
        case .identity:
            guard let identityID = app.identityID,
                  let identity = try context.fetch(FetchDescriptor<SigningIdentity>(predicate: #Predicate { $0.id == identityID })).first else {
                throw AppError("Das Zertifikat, mit dem „\(app.name)“ signiert wurde, ist nicht mehr vorhanden.")
            }
            return .identity(identity, profile: nil)
        }
    }

    // MARK: - Hilfen

    private func step(_ fraction: Double, _ message: String) {
        progress = max(progress, min(1, fraction))
        if !message.isEmpty, message != status {
            status = message
            log.append(message)
        }
    }

    private func append(_ line: String) {
        log.append(line)
    }

    private func record(name: String, bundleID: String, originalBundleID: String, version: String, teamID: String,
                        method: SigningMethod, identityID: UUID?, source: LibraryApp, options: SignOptions,
                        isLiveContainer: Bool, signedAt: Date, expiration: Date, context: ModelContext) throws -> InstalledApp {
        let kind: SigningMethodKind
        switch method {
        case .account: kind = .account
        case .identity: kind = .identity
        }
        let existing = try context.fetch(FetchDescriptor<InstalledApp>(predicate: #Predicate { $0.bundleID == bundleID })).first
        let app: InstalledApp
        if let existing {
            app = existing
            app.name = name
            app.version = version
            app.teamID = teamID
            app.methodRaw = kind.rawValue
            app.identityID = identityID
            app.sourceAppID = source.id
            app.optionsData = try? JSONEncoder().encode(options)
            app.expirationDate = expiration
        } else {
            app = InstalledApp(name: name, bundleID: bundleID, originalBundleID: originalBundleID, version: version,
                               teamID: teamID, method: kind, identityID: identityID, sourceAppID: source.id,
                               options: options, isLiveContainer: isLiveContainer, expirationDate: expiration)
            context.insert(app)
        }
        app.refreshedAt = signedAt
        try context.save()
        return app
    }

    /// Entitlements für LiveContainer beim Signieren mit eigener Identität: Profil-Entitlements plus
    /// die Schlüsselbund-Gruppen, die LiveContainer für seine Container braucht.
    static func liveContainerEntitlements(profile: ProfileRecord) throws -> URL {
        let parsed = try ProvisioningProfile(url: profile.fileURL)
        var entitlements = parsed.entitlements
        let team = parsed.teamID
        var groups = ["\(team).com.kdt.livecontainer.shared"]
        groups += (1..<128).map { "\(team).com.kdt.livecontainer.shared.\($0)" }
        entitlements["keychain-access-groups"] = groups
        let data = try PropertyListSerialization.data(fromPropertyList: entitlements, format: .xml, options: 0)
        let url = try Paths.workDirectory("entitlements").appendingPathComponent("LiveContainer.entitlements")
        try data.write(to: url)
        return url
    }
}
