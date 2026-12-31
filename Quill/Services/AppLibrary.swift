import Foundation
import SwiftData
import ZIPFoundation

struct IPAInfo {
    var name: String
    var bundleID: String
    var version: String
    var minimumOS: String
    var iconPNG: Data?
    var size: Int64
}

/// Liest Metadaten aus einer IPA, ohne sie vollständig zu entpacken.
enum IPAInspector {
    static func inspect(_ url: URL) throws -> IPAInfo {
        let archive = try Archive(url: url, accessMode: .read)

        var appRoot: String?
        var plistEntry: Entry?
        for entry in archive {
            let parts = entry.path.split(separator: "/")
            if parts.count == 3, parts[0] == "Payload", parts[1].hasSuffix(".app"), parts[2] == "Info.plist" {
                plistEntry = entry
                appRoot = "Payload/\(parts[1])/"
                break
            }
        }
        guard let plistEntry, let appRoot else {
            throw AppError("Die IPA enthält keine App (Payload/*.app/Info.plist fehlt).")
        }

        var plistData = Data()
        _ = try archive.extract(plistEntry) { plistData.append($0) }
        guard let plist = try PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any] else {
            throw AppError("Die Info.plist der App ist nicht lesbar.")
        }

        let name = plist["CFBundleDisplayName"] as? String
            ?? plist["CFBundleName"] as? String
            ?? url.deletingPathExtension().lastPathComponent
        guard let bundleID = plist["CFBundleIdentifier"] as? String else {
            throw AppError("In der Info.plist fehlt der Bundle Identifier.")
        }

        var info = IPAInfo(
            name: name,
            bundleID: bundleID,
            version: plist["CFBundleShortVersionString"] as? String ?? plist["CFBundleVersion"] as? String ?? "–",
            minimumOS: plist["MinimumOSVersion"] as? String ?? "",
            iconPNG: nil,
            size: Paths.size(of: url)
        )

        // Größte PNG-Datei wählen, deren Name mit einem der Icon-Namen beginnt.
        let iconNames = iconFileNames(in: plist)
        var best: Entry?
        for entry in archive where entry.path.hasPrefix(appRoot) && entry.path.lowercased().hasSuffix(".png") {
            let file = String(entry.path.dropFirst(appRoot.count))
            guard !file.contains("/"), iconNames.contains(where: { file.hasPrefix($0) }) else { continue }
            if best == nil || entry.uncompressedSize > best!.uncompressedSize {
                best = entry
            }
        }
        if let best {
            var icon = Data()
            _ = try? archive.extract(best) { icon.append($0) }
            info.iconPNG = icon.isEmpty ? nil : icon
        }
        return info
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
    @MainActor
    @discardableResult
    static func importIPA(from source: URL, move: Bool = false, context: ModelContext) async throws -> LibraryApp {
        let work = try Paths.workDirectory("import")
        defer { try? FileManager.default.removeItem(at: work) }
        let ipa = work.appendingPathComponent("app.ipa")

        let info = try await Task.detached(priority: .userInitiated) { () -> IPAInfo in
            let scoped = source.startAccessingSecurityScopedResource()
            defer { if scoped { source.stopAccessingSecurityScopedResource() } }
            if move {
                try FileManager.default.moveItem(at: source, to: ipa)
            } else {
                try FileManager.default.copyItem(at: source, to: ipa)
            }
            var info = try IPAInspector.inspect(ipa)
            if info.name == "app" { info.name = source.deletingPathExtension().lastPathComponent }
            return info
        }.value

        let bundleID = info.bundleID
        let matches = try context.fetch(FetchDescriptor<LibraryApp>(
            predicate: #Predicate { $0.bundleID == bundleID }, sortBy: [SortDescriptor(\.addedAt, order: .reverse)]
        ))
        // Bei mehreren Einträgen den der installierten App, damit sie die neue IPA bemerkt.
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

    /// Bis Dezember 2026 war jede signierte Fassung ein eigener Eintrag. Legt sie zu ihrer App;
    /// ohne passende App bleibt sie als gewöhnlicher Eintrag erhalten.
    @MainActor
    static func mergeSignedCopies(context: ModelContext) {
        let apps = (try? context.fetch(FetchDescriptor<LibraryApp>(sortBy: [SortDescriptor(\.addedAt)]))) ?? []
        let copies = apps.filter(\.isSigned)
        guard !copies.isEmpty else { return }
        let originals = apps.filter { !$0.isSigned }
        let installed = (try? context.fetch(FetchDescriptor<InstalledApp>())) ?? []
        for copy in copies {
            let entry = installed.first { $0.bundleID == copy.bundleID }
            let source = originals.first { app in
                entry.map { $0.sourceAppID == app.id } ?? (app.bundleID == copy.bundleID)
            }
            copy.isSigned = false
            guard let source else {
                copy.certificateName = nil
                continue
            }
            try? FileManager.default.removeItem(at: source.signedURL)
            guard (try? FileManager.default.moveItem(at: copy.ipaURL, to: source.signedURL)) != nil else { continue }
            source.optionsData = entry?.optionsData
            source.signedOptionsData = entry?.optionsData
            source.certificateName = copy.certificateName
            source.signedAt = copy.addedAt
            source.signedUntil = entry?.expirationDate
            try? FileManager.default.removeItem(at: copy.directory)
            context.delete(copy)
        }
        try? context.save()
    }

    /// Früher bekam jede neue IPA einen eigenen Eintrag, und die installierte App hing am alten.
    /// Übernimmt die neuere IPA in den Eintrag der installierten App.
    @MainActor
    static func adoptNewerDuplicates(context: ModelContext) {
        let apps = (try? context.fetch(FetchDescriptor<LibraryApp>(sortBy: [SortDescriptor(\.addedAt, order: .reverse)]))) ?? []
        var used = Set(((try? context.fetch(FetchDescriptor<InstalledApp>())) ?? []).compactMap(\.sourceAppID))
        for app in apps where used.contains(app.id) {
            guard let newer = apps.first(where: {
                $0.bundleID == app.bundleID && !used.contains($0.id) && !$0.usesLiveContainer && $0.addedAt > app.addedAt
            }) else { continue }
            guard (try? FileManager.default.replaceItemAt(app.ipaURL, withItemAt: newer.ipaURL)) != nil else { continue }
            let icon = "icon.png"
            _ = try? FileManager.default.replaceItemAt(app.directory.appendingPathComponent(icon),
                                                       withItemAt: newer.directory.appendingPathComponent(icon))
            app.name = newer.name
            app.version = newer.version
            app.minimumOS = newer.minimumOS
            app.size = newer.size
            app.addedAt = newer.addedAt
            app.filesChangedAt = .now
            used.insert(newer.id)
            delete(newer, context: context)
        }
    }

    @MainActor
    static func delete(_ app: LibraryApp, context: ModelContext) {
        try? FileManager.default.removeItem(at: app.directory)
        context.delete(app)
        try? context.save()
    }
}
