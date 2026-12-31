import Foundation
import SwiftData

/// Ein Signierzertifikat mit privatem Schlüssel (.p12).
/// Datei: Application Support/Identities/<id>/identity.p12, Passwort im Schlüsselbund.
@Model
final class SigningIdentity {
    @Attribute(.unique) var id: UUID
    var name: String
    var teamID: String
    var teamName: String
    /// Seriennummer in Großbuchstaben-Hex ohne führende Nullen (wie Apple sie anzeigt).
    var serial: String
    /// SHA-256 des Zertifikats (DER), um passende Profile zu finden.
    var certificateHash: String
    var expirationDate: Date
    var originRaw: String
    var addedAt: Date
    /// 0 = gültig, 1 = widerrufen, 2 = unbekannt, nil = nie geprüft
    var revocationStatus: Int?

    init(id: UUID = UUID(), name: String, teamID: String, teamName: String, serial: String,
         certificateHash: String, expirationDate: Date, origin: IdentityOrigin) {
        self.id = id
        self.name = name
        self.teamID = teamID
        self.teamName = teamName
        self.serial = serial
        self.certificateHash = certificateHash
        self.expirationDate = expirationDate
        self.originRaw = origin.rawValue
        self.addedAt = .now
    }

    var origin: IdentityOrigin { IdentityOrigin(rawValue: originRaw) ?? .imported }
    var isExpired: Bool { expirationDate < .now }
    var directory: URL { Paths.identities.appendingPathComponent(id.uuidString, isDirectory: true) }
    var p12URL: URL { directory.appendingPathComponent("identity.p12") }
    var keychainKey: String { "identity-\(id.uuidString)" }
    var password: String { Keychain.get(keychainKey) ?? "" }
}

enum IdentityOrigin: String {
    case imported, appleAccount, csr

    var label: String {
        switch self {
        case .imported: return String(localized: "Importiert")
        case .appleAccount: return String(localized: "Apple-Account")
        case .csr: return String(localized: "Eigene CSR")
        }
    }
}

/// Ein Provisioning Profile. Datei: Application Support/Profiles/<id>.mobileprovision.
@Model
final class ProfileRecord {
    @Attribute(.unique) var id: UUID
    var name: String
    var uuid: String
    var teamID: String
    var teamName: String
    var applicationIdentifier: String
    var expirationDate: Date
    var deviceCount: Int
    var devices: [String]
    var kindRaw: String
    /// SHA-256 aller enthaltenen Entwicklerzertifikate.
    var certificateHashes: [String]
    var addedAt: Date

    init(id: UUID = UUID(), profile: ProvisioningProfile) {
        self.id = id
        self.name = profile.name
        self.uuid = profile.uuid
        self.teamID = profile.teamID
        self.teamName = profile.teamName
        self.applicationIdentifier = profile.applicationIdentifier
        self.expirationDate = profile.expirationDate
        self.deviceCount = profile.devices.count
        self.devices = profile.devices
        self.kindRaw = profile.kind.rawValue
        self.certificateHashes = profile.developerCertificates.map(\.sha256)
        self.addedAt = .now
    }

    var kind: ProfileKind { ProfileKind(rawValue: kindRaw) ?? .development }
    var isExpired: Bool { expirationDate < .now }
    var fileURL: URL { Paths.profiles.appendingPathComponent("\(id.uuidString).mobileprovision") }

    /// App-ID ohne Team-Präfix, z. B. `com.example.*`.
    var bundlePattern: String {
        guard let dot = applicationIdentifier.firstIndex(of: ".") else { return applicationIdentifier }
        return String(applicationIdentifier[applicationIdentifier.index(after: dot)...])
    }

    func matches(bundleID: String) -> Bool {
        let pattern = bundlePattern
        if pattern == "*" { return true }
        if pattern.hasSuffix(".*") { return bundleID.hasPrefix(String(pattern.dropLast(1))) }
        return pattern == bundleID
    }

    func includes(device udid: String) -> Bool {
        kind == .enterprise || devices.contains { $0.caseInsensitiveCompare(udid) == .orderedSame }
    }
}

/// Eine App in der Bibliothek: die ursprüngliche IPA, die Angaben zum Signieren und die zuletzt signierte Fassung.
/// Dateien: Application Support/Library/<id>/
@Model
final class LibraryApp {
    @Attribute(.unique) var id: UUID
    var name: String
    var bundleID: String
    var version: String
    var minimumOS: String
    var size: Int64
    /// Nur noch für `AppLibrary.mergeSignedCopies`: Früher war die signierte Fassung ein eigener Eintrag.
    var isSigned: Bool = false
    var certificateName: String?
    var addedAt: Date
    var optionsData: Data?
    var signedOptionsData: Data?
    var signedAt: Date?
    var signedUntil: Date?
    /// Letzte Änderung an IPA, Icon, Bibliotheken oder Entitlements.
    var filesChangedAt: Date?
    /// In LiveContainer statt als eigene App installieren.
    var usesLiveContainer: Bool = false
    /// Wann LiveContainer die IPA zuletzt abgeholt hat.
    var sentToLiveContainerAt: Date?

    init(id: UUID, info: IPAInfo) {
        self.id = id
        self.name = info.name
        self.bundleID = info.bundleID
        self.version = info.version
        self.minimumOS = info.minimumOS
        self.size = info.size
        self.addedAt = .now
    }

    /// Angaben für das nächste Signieren.
    var options: SignOptions {
        get { optionsData.flatMap { try? JSONDecoder().decode(SignOptions.self, from: $0) } ?? .loadDefaults() }
        set { optionsData = try? JSONEncoder().encode(newValue) }
    }

    var signingState: SigningState {
        let signed = signedOptionsData.flatMap { try? JSONDecoder().decode(SignOptions.self, from: $0) }
        return .of(signedAt: signedAt, expires: signedUntil, filesChangedAt: filesChangedAt,
                   sameOptions: signed.map { $0.signsLike(options) } ?? true)
    }

    var liveContainerStep: LiveContainerStep {
        .next(sentAt: sentToLiveContainerAt, filesChangedAt: filesChangedAt)
    }

    /// LiveContainer und Quill selbst laufen nur als eigene App.
    var canUseLiveContainer: Bool {
        bundleID != SigningPipeline.liveContainerBundleID && Bundle.main.bundleIdentifier?.hasPrefix(bundleID) != true
    }

    var displayName: String {
        if usesLiveContainer { return self.name } // LiveContainer bekommt die unveränderte IPA.
        let name = options.displayName.trimmed
        return name.isEmpty ? self.name : name
    }

    // MARK: Dateien

    enum Extra: String {
        case icon = "Icon", libraries = "Libraries", entitlements = "Entitlements"
    }

    static func directory(_ id: UUID) -> URL { Paths.library.appendingPathComponent(id.uuidString, isDirectory: true) }

    /// Eigenes Icon, sonst das der IPA.
    static func iconURL(_ id: UUID) -> URL {
        extras(.icon, of: id).first ?? directory(id).appendingPathComponent("icon.png")
    }

    private static func extras(_ kind: Extra, of id: UUID) -> [URL] {
        let folder = directory(id).appendingPathComponent(kind.rawValue, isDirectory: true)
        return ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    var directory: URL { Self.directory(id) }
    var ipaURL: URL { directory.appendingPathComponent("app.ipa") }
    var signedURL: URL { directory.appendingPathComponent("signed.ipa") }
    var iconURL: URL {
        _ = filesChangedAt // Ansichten laden neu, sobald sich eine Datei ändert.
        return Self.iconURL(id)
    }

    /// Zusätze fürs Signieren. Sie liegen bei der App, damit auch das Erneuern sie verwendet.
    func extras(_ kind: Extra) -> [URL] {
        _ = filesChangedAt
        return Self.extras(kind, of: id)
    }

    /// Legt einen Zusatz ab; Icon und Entitlements gibt es nur einmal.
    func add(_ kind: Extra, from url: URL) throws {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        // Erst lesen, dann ersetzen: Bei einem Fehler bleibt der bisherige Zusatz erhalten.
        let copy = try Paths.workDirectory("extra").appendingPathComponent(url.lastPathComponent)
        try FileManager.default.copyItem(at: url, to: copy)
        let folder = directory.appendingPathComponent(kind.rawValue, isDirectory: true)
        let target = folder.appendingPathComponent(url.lastPathComponent)
        try? FileManager.default.removeItem(at: kind == .libraries ? target : folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: copy, to: target)
        filesChangedAt = .now
    }

    func removeExtras(_ urls: [URL]) {
        for url in urls { try? FileManager.default.removeItem(at: url) }
        filesChangedAt = .now
    }

    /// Dateiname für Teilen und Export.
    func exportFileName(signed: Bool) -> String {
        "\(displayName.replacingOccurrences(of: "/", with: "-"))_\(version)\(signed ? "_signed" : "").ipa"
    }
}

/// Eine von Quill auf diesem Gerät installierte App. Grundlage für den Refresh.
@Model
final class InstalledApp {
    @Attribute(.unique) var id: UUID
    var name: String
    /// Bundle-ID der installierten App (beim Apple-Account mit Team-ID-Suffix).
    var bundleID: String
    var originalBundleID: String
    var version: String
    var teamID: String
    var methodRaw: String
    var identityID: UUID?
    /// Unsignierte Quelle in der Bibliothek; ohne sie ist kein Refresh möglich.
    var sourceAppID: UUID?
    /// Signieroptionen als JSON, damit der Refresh dieselbe App erzeugt.
    var optionsData: Data?
    var isLiveContainer: Bool
    var installedAt: Date
    /// Beginn des Signierens der installierten Fassung.
    var refreshedAt: Date
    var expirationDate: Date

    init(name: String, bundleID: String, originalBundleID: String, version: String, teamID: String,
         method: SigningMethodKind, identityID: UUID?, sourceAppID: UUID?, options: SignOptions,
         isLiveContainer: Bool, expirationDate: Date) {
        self.id = UUID()
        self.name = name
        self.bundleID = bundleID
        self.originalBundleID = originalBundleID
        self.version = version
        self.teamID = teamID
        self.methodRaw = method.rawValue
        self.identityID = identityID
        self.sourceAppID = sourceAppID
        self.optionsData = try? JSONEncoder().encode(options)
        self.isLiveContainer = isLiveContainer
        self.installedAt = .now
        self.refreshedAt = .now
        self.expirationDate = expirationDate
    }

    var method: SigningMethodKind { SigningMethodKind(rawValue: methodRaw) ?? .identity }
    var options: SignOptions {
        optionsData.flatMap { try? JSONDecoder().decode(SignOptions.self, from: $0) } ?? SignOptions()
    }
    var daysLeft: Int {
        max(0, Calendar.current.dateComponents([.day], from: .now, to: expirationDate).day ?? 0)
    }
    var isExpired: Bool { expirationDate < .now }

    /// Angaben für das nächste Signieren: die aktuellen aus der Bibliothek. Mit anderer Bundle-ID entstünde
    /// eine zweite App; dann gelten weiter die, mit denen diese hier installiert wurde.
    func nextOptions(from source: LibraryApp) -> SignOptions {
        source.optionsData != nil && source.options.bundleID == options.bundleID ? source.options : options
    }

    /// Weicht die App auf dem iPhone von IPA oder Angaben in der Bibliothek ab?
    func isOutdated(by source: LibraryApp) -> Bool {
        SigningState.of(signedAt: refreshedAt, expires: nil, filesChangedAt: source.filesChangedAt,
                        sameOptions: options.signsLike(nextOptions(from: source))) == .changed
    }

    var iconURL: URL? {
        sourceAppID.map(LibraryApp.iconURL)
    }
}

enum SigningMethodKind: String, Codable {
    /// Zertifikat und Profil kommen über die Apple-ID (isideload).
    case account
    /// Importierte oder per CSR erstellte Identität plus passendes Profil (zsign).
    case identity
}

/// Eine App-Quelle im AltStore-Quellenformat (JSON-URL).
@Model
final class AppSource {
    @Attribute(.unique) var id: UUID
    var name: String
    var urlString: String
    var addedAt: Date

    init(name: String, urlString: String) {
        self.id = UUID()
        self.name = name
        self.urlString = urlString
        self.addedAt = .now
    }

    var url: URL? { URL(string: urlString) }
}

enum ProfileKind: String {
    case development, adHoc, enterprise, appStore

    var label: String {
        switch self {
        case .development: return "Development"
        case .adHoc: return "Ad Hoc"
        case .enterprise: return "Enterprise"
        case .appStore: return "App Store"
        }
    }
}

/// Optionen für einen Signiervorgang. Leere Strings bedeuten „Original beibehalten“.
struct SignOptions: Codable, Equatable {
    var displayName = ""
    var bundleID = ""
    var version = ""
    var minimumOSVersion = ""
    var removePlugIns = false
    var removeWatchApp = true
    var removeSupportedDevices = true
    var removeURLSchemes = false
    var enableFileSharing = false
    var excludeProvisioningProfile = false
    var installAfterSigning = true
    /// Apple-Account: Berechtigung für mehr Arbeitsspeicher anfragen („+RAM“).
    var increasedMemoryLimit = false
    /// Apple-Account: Erweiterungen bekommen eigene App-IDs. Aus: sie teilen das Profil der Haupt-App.
    var registerExtensions = true

    private static let defaultsKey = "sign.defaultOptions"

    init() {}

    // Eigene Dekodierung, damit ältere gespeicherte Voreinstellungen ohne neue Felder lesbar bleiben.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let fallback = SignOptions()
        displayName = try c.decodeIfPresent(String.self, forKey: .displayName) ?? fallback.displayName
        bundleID = try c.decodeIfPresent(String.self, forKey: .bundleID) ?? fallback.bundleID
        version = try c.decodeIfPresent(String.self, forKey: .version) ?? fallback.version
        minimumOSVersion = try c.decodeIfPresent(String.self, forKey: .minimumOSVersion) ?? fallback.minimumOSVersion
        removePlugIns = try c.decodeIfPresent(Bool.self, forKey: .removePlugIns) ?? fallback.removePlugIns
        removeWatchApp = try c.decodeIfPresent(Bool.self, forKey: .removeWatchApp) ?? fallback.removeWatchApp
        removeSupportedDevices = try c.decodeIfPresent(Bool.self, forKey: .removeSupportedDevices) ?? fallback.removeSupportedDevices
        removeURLSchemes = try c.decodeIfPresent(Bool.self, forKey: .removeURLSchemes) ?? fallback.removeURLSchemes
        enableFileSharing = try c.decodeIfPresent(Bool.self, forKey: .enableFileSharing) ?? fallback.enableFileSharing
        excludeProvisioningProfile = try c.decodeIfPresent(Bool.self, forKey: .excludeProvisioningProfile) ?? fallback.excludeProvisioningProfile
        installAfterSigning = try c.decodeIfPresent(Bool.self, forKey: .installAfterSigning) ?? fallback.installAfterSigning
        increasedMemoryLimit = try c.decodeIfPresent(Bool.self, forKey: .increasedMemoryLimit) ?? fallback.increasedMemoryLimit
        registerExtensions = try c.decodeIfPresent(Bool.self, forKey: .registerExtensions) ?? fallback.registerExtensions
    }

    /// Gespeicherte Voreinstellungen; Name, Bundle-ID und Version sind nie Teil davon.
    static func loadDefaults() -> SignOptions {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let options = try? JSONDecoder().decode(SignOptions.self, from: data) else {
            return SignOptions()
        }
        return options
    }

    /// Gleiches Ergebnis beim Signieren; was danach geschieht, zählt nicht.
    func signsLike(_ other: SignOptions) -> Bool {
        var other = other
        other.installAfterSigning = installAfterSigning
        return self == other
    }

    func saveAsDefaults() {
        var copy = self
        copy.displayName = ""
        copy.bundleID = ""
        copy.version = ""
        if let data = try? JSONEncoder().encode(copy) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }
}
