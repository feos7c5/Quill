import Foundation
import SwiftData
import ZIPFoundation
import Zsign

struct IPAInfo {
    var name: String
    var bundleID: String
    var version: String
    var minimumOS: String
    var iconPNG: Data?
    var size: Int64
}

/// Liest aus einer IPA, ohne sie vollständig zu entpacken.
enum IPAInspector {
    /// Ein Durchgang durchs Archiv: alle Dateien, die direkt im .app-Ordner liegen, nach Name.
    private static func appFiles(in archive: Archive) -> [String: Entry] {
        var files: [String: Entry] = [:]
        for entry in archive where entry.path.hasPrefix("Payload/") {
            let parts = entry.path.split(separator: "/")
            if parts.count == 3, parts[1].hasSuffix(".app") { files[String(parts[2])] = entry }
        }
        return files
    }

    private static func infoPlist(_ files: [String: Entry], in archive: Archive) throws -> [String: Any] {
        guard let entry = files["Info.plist"] else {
            throw AppError("Die IPA enthält keine App (Payload/*.app/Info.plist fehlt).")
        }
        var data = Data()
        _ = try archive.extract(entry) { data.append($0) }
        guard let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw AppError("Die Info.plist der App ist nicht lesbar.")
        }
        return plist
    }

    /// Als Icon gilt die größte PNG-Datei, deren Name mit einem der Icon-Namen beginnt.
    static func inspect(_ url: URL) throws -> IPAInfo {
        let archive = try Archive(url: url, accessMode: .read)
        let files = appFiles(in: archive)
        let plist = try infoPlist(files, in: archive)
        guard let bundleID = plist["CFBundleIdentifier"] as? String else {
            throw AppError("In der Info.plist fehlt der Bundle Identifier.")
        }
        let iconNames = iconFileNames(in: plist)
        let icon = files
            .filter { name, _ in name.lowercased().hasSuffix(".png") && iconNames.contains { name.hasPrefix($0) } }
            .values.max { $0.uncompressedSize < $1.uncompressedSize }
        var iconPNG = Data()
        if let icon { _ = try? archive.extract(icon) { iconPNG.append($0) } }
        return IPAInfo(
            name: plist["CFBundleDisplayName"] as? String ?? plist["CFBundleName"] as? String ?? bundleID,
            bundleID: bundleID,
            version: plist["CFBundleShortVersionString"] as? String ?? plist["CFBundleVersion"] as? String ?? "–",
            minimumOS: plist["MinimumOSVersion"] as? String ?? "",
            iconPNG: iconPNG.isEmpty ? nil : iconPNG,
            size: Paths.size(of: url)
        )
    }

    /// Listet die Ladebefehle (verknüpfte Bibliotheken) der App auf. Entpackt dafür nur die ausführbare Datei.
    static func linkedLibraries(_ url: URL) async throws -> [String] {
        try await Task.detached(priority: .userInitiated) {
            let archive = try Archive(url: url, accessMode: .read)
            let files = appFiles(in: archive)
            guard let name = try infoPlist(files, in: archive)["CFBundleExecutable"] as? String, let entry = files[name] else {
                throw AppError("Die ausführbare Datei der App fehlt.")
            }
            let work = try Paths.workDirectory("inspect")
            defer { try? FileManager.default.removeItem(at: work) }
            let executable = work.appendingPathComponent("executable")
            _ = try archive.extract(entry, to: executable)
            return Zsign.listDylibs(appExecutable: executable.path)
        }.value
    }

    private static func iconFileNames(in plist: [String: Any]) -> [String] {
        var names: [String] = []
        for key in ["CFBundleIcons", "CFBundleIcons~ipad"] {
            if let icons = plist[key] as? [String: Any],
               let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
               let files = primary["CFBundleIconFiles"] as? [String] {
                names.append(contentsOf: files)
            }
        }
        if let files = plist["CFBundleIconFiles"] as? [String] {
            names.append(contentsOf: files)
        }
        return names.isEmpty ? ["AppIcon"] : names
    }
}

enum AppLibrary {
    /// Übernimmt eine IPA in die Bibliothek. Gibt es die App schon, ersetzt sie deren IPA; Angaben und Zusätze bleiben.
    /// Bei mehreren Einträgen gilt der installierte, damit die App die neue IPA bemerkt.
    /// - Parameter expecting: Bundle-ID, die die IPA haben muss.
    @MainActor
    @discardableResult
    static func importIPA(from source: URL, move: Bool = false, expecting: String? = nil, context: ModelContext) async throws -> LibraryApp {
        let work = try Paths.workDirectory("import")
        defer { try? FileManager.default.removeItem(at: work) }
        let ipa = work.appendingPathComponent("app.ipa")

        let info = try await Task.detached(priority: .userInitiated) { () -> IPAInfo in
            try source.withAccess { source in
                if move {
                    try FileManager.default.moveItem(at: source, to: ipa)
                } else {
                    try FileManager.default.copyItem(at: source, to: ipa)
                }
            }
            let info = try IPAInspector.inspect(ipa)
            if let expecting, info.bundleID != expecting {
                throw AppError("Unerwartete App in der IPA: \(info.bundleID).")
            }
            return info
        }.value

        let bundleID = info.bundleID
        let matches = try context.fetch(FetchDescriptor<LibraryApp>(
            predicate: #Predicate { $0.bundleID == bundleID }, sortBy: [SortDescriptor(\.addedAt, order: .reverse)]
        ))
        let used = Set(try context.fetch(FetchDescriptor<InstalledApp>()).compactMap(\.sourceAppID))
        let existing = matches.first { used.contains($0.id) } ?? matches.first
        let app = existing ?? LibraryApp(id: UUID(), info: info)
        let target = app.ipaURL
        if existing != nil {
            let isSame = await Task.detached { FileManager.default.contentsEqual(atPath: ipa.path, andPath: target.path) }.value
            if isSame { return app }
        }

        try FileManager.default.createDirectory(at: app.directory, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: target)
        try FileManager.default.moveItem(at: ipa, to: target)
        let icon = app.directory.appendingPathComponent("icon.png")
        try? FileManager.default.removeItem(at: icon)
        try? info.iconPNG?.write(to: icon)

        app.name = info.name
        app.version = info.version
        app.minimumOS = info.minimumOS
        app.size = info.size
        app.addedAt = .now
        app.filesChangedAt = .now
        if existing == nil { context.insert(app) }
        try context.save()
        return app
    }

    /// Legt die signierte Fassung zur App. `startedAt`: Was sich während des Signierens änderte, gilt als neuer.
    @MainActor
    static func storeSigned(_ ipa: URL, for app: LibraryApp, options: SignOptions, certificateName: String,
                            until: Date, startedAt: Date, context: ModelContext) throws {
        try? FileManager.default.removeItem(at: app.signedURL)
        try FileManager.default.moveItem(at: ipa, to: app.signedURL)
        if app.optionsData == nil { app.options = options }
        app.signedOptionsData = try JSONEncoder().encode(options)
        app.certificateName = certificateName
        app.signedAt = startedAt
        app.signedUntil = until
        try context.save()
    }

    @MainActor
    static func delete(_ app: LibraryApp, context: ModelContext) {
        try? FileManager.default.removeItem(at: app.directory)
        context.delete(app)
        try? context.save()
    }
}
