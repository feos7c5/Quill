import SwiftData
import UIKit

/// Alle Dienste der App an einer Stelle. Die Oberfläche, Kurzbefehle (App Intents),
/// Widget-Links und die Hintergrundaufgabe greifen auf dieselben Objekte zu.
@MainActor
final class AppServices {
    static let shared = AppServices()

    let container: ModelContainer
    let downloads = DownloadManager()
    let installer = InstallService()
    let transfer = WiFiTransferService()
    let clipboard = FileClipboard()
    let device = DeviceLink()
    let pairing = PairingService()
    let account = AppleAccountService()
    let refresher = RefreshService()
    let liveContainer = LiveContainerService()
    let pipeline: SigningPipeline

    private init() {
        // Reste abgebrochener Vorgänge, z. B. nachdem Quill sich selbst ersetzt hat.
        try? FileManager.default.removeItem(at: Paths.temporary)
        Core.start()
        do {
            container = try ModelContainer(for: SigningIdentity.self, ProfileRecord.self, LibraryApp.self,
                                           InstalledApp.self, AppSource.self)
        } catch {
            fatalError("Datenbank konnte nicht geöffnet werden: \(error)")
        }
        pipeline = SigningPipeline(device: device, account: account, ota: installer)
        AppLibrary.mergeSignedCopies(context: container.mainContext)
        AppLibrary.adoptNewerDuplicates(context: container.mainContext)
    }

    var context: ModelContext { container.mainContext }

    struct RefreshSummary: Sendable {
        let total: Int
        let refreshed: Int
        let failures: [String]
        let nextExpiry: Date?

        var text: String {
            if total == 0 {
                if let nextExpiry {
                    return String(localized: "Nichts fällig. Nächster Ablauf: \(nextExpiry.formatted(date: .abbreviated, time: .shortened)).")
                }
                return String(localized: "Keine Apps zum Erneuern.")
            }
            var text = String(localized: "Erneuert: \(refreshed) von \(total)")
            if !failures.isEmpty { text += "\n" + failures.joined(separator: "\n") }
            return text
        }
    }

    /// Installierte Apps, die als nächste ablaufende zuerst.
    private func installedApps() -> [InstalledApp] {
        (try? context.fetch(FetchDescriptor<InstalledApp>(sortBy: [SortDescriptor(\.expirationDate)]))) ?? []
    }

    /// Verbindet sich mit dem iPhone und nimmt Apps aus der Liste, die dort gelöscht wurden.
    func syncWithDevice() async {
        updateOwnEntry()
        await device.refresh()
        defer { WidgetPublisher.publish() }
        // Nur Einträge prüfen, die es vor der Abfrage schon gab; während einer Installation gar nicht.
        let known = Set(installedApps().map(\.bundleID))
        guard device.isReady, !known.isEmpty, !pipeline.isRunning else { return }
        do {
            let onDevice = Set(try await device.installedApps().map(\.bundleId))
            guard !pipeline.isRunning else { return }
            let deleted = DeletedApps.find(known: known, onDevice: onDevice, own: Bundle.main.bundleIdentifier)
            for app in installedApps() where deleted.contains(app.bundleID) {
                AppLog.write("Removed from the list, no longer on the iPhone: \(app.bundleID)")
                RefreshService.forget(app, context: context)
            }
        } catch {
            AppLog.write("App list could not be compared: \(error.localizedDescription)")
        }
    }

    /// Quills eigener Eintrag folgt dem Profil, mit dem Quill gerade läuft.
    private func updateOwnEntry() {
        guard !pipeline.isRunning,
              let own = installedApps().first(where: { $0.bundleID == Bundle.main.bundleIdentifier }),
              let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let profile = try? ProvisioningProfile(url: url), own.expirationDate != profile.expirationDate else { return }
        own.expirationDate = profile.expirationDate
        try? context.save()
        RefreshService.scheduleReminder(for: own)
    }

    /// Erneuert Apps für die Oberfläche, Kurzbefehle, Widget und Hintergrund.
    /// - Parameters:
    ///   - onlyDue: nur Apps, die innerhalb von `withinDays` Tagen ablaufen
    ///   - interactive: false = keine 2FA-Dialoge, bei Bedarf sofort abbrechen
    @discardableResult
    func refreshApps(onlyDue: Bool, withinDays: Int = RefreshService.dueWithinDays,
                     interactive: Bool) async -> RefreshSummary {
        // Zusätzliche Hintergrundzeit, falls der Kurzbefehl Quill nicht in den Vordergrund holt.
        let background = BackgroundTime(name: "Quill-Refresh")
        defer { background.end() }

        let limit = Date.now.addingTimeInterval(Double(withinDays) * 86_400)
        func due() -> [InstalledApp] { installedApps().filter { !onlyDue || $0.expirationDate < limit } }

        // Erst abgleichen, damit Quill keine gelöschte App neu installiert.
        if !due().isEmpty { await syncWithDevice() }
        let apps = due()
        guard !apps.isEmpty else {
            WidgetPublisher.publish()
            return RefreshSummary(total: 0, refreshed: 0, failures: [], nextExpiry: installedApps().first?.expirationDate)
        }
        let result = await refresher.refreshAll(apps, pipeline: pipeline, context: context, interactive: interactive)
        return RefreshSummary(total: apps.count, refreshed: result.refreshed, failures: result.failures,
                              nextExpiry: installedApps().first?.expirationDate)
    }

    /// Kurzer Status für Kurzbefehle.
    func statusText() async -> String {
        await syncWithDevice()
        var lines = installedApps().map { app in
            app.isExpired ? String(localized: "\(app.name): abgelaufen") : "\(app.name): \(daysLeftText(app.daysLeft))"
        }
        if lines.isEmpty { lines.append(String(localized: "Keine Apps über Quill installiert.")) }
        switch device.state {
        case .ready: lines.append(String(localized: "Gekoppelt und verbunden."))
        case .unpaired: lines.append(String(localized: "Nicht gekoppelt."))
        case .unreachable: lines.append(String(localized: "Gekoppelt, aber nicht erreichbar."))
        case .checking: break
        }
        return lines.joined(separator: "\n")
    }
}

/// Bittet iOS um zusätzliche Laufzeit im Hintergrund und gibt sie sicher wieder frei.
@MainActor
final class BackgroundTime {
    private var identifier: UIBackgroundTaskIdentifier = .invalid

    init(name: String) {
        identifier = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            MainActor.assumeIsolated { self?.end() }
        }
    }

    func end() {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
    }
}
