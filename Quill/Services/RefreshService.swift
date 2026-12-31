import BackgroundTasks
import Foundation
import Observation
import SwiftData
import UserNotifications

/// Erneuert installierte Apps, bevor ihr Profil abläuft (kostenlose Accounts: 7 Tage).
@MainActor
@Observable
final class RefreshService {
    private(set) var refreshing: Set<UUID> = []
    private(set) var isRefreshingAll = false
    private(set) var lastError: String?

    /// Fester Name: Nach dem Signieren mit anderer Bundle-ID muss er weiter zur Info.plist passen.
    nonisolated static let taskIdentifier = "quill.refresh"
    /// Ab so vielen Tagen Restlaufzeit gilt eine App als „bald ablaufend“.
    nonisolated static let dueWithinDays = 3

    func refresh(_ app: InstalledApp, pipeline: SigningPipeline, context: ModelContext, interactive: Bool = true) async {
        guard !refreshing.contains(app.id) else { return }
        refreshing.insert(app.id)
        defer { refreshing.remove(app.id) }
        lastError = nil
        do {
            try await pipeline.refresh(app, context: context, interactive: interactive)
        } catch {
            lastError = "\(app.name): \(error.localizedDescription)"
        }
        WidgetPublisher.publish()
    }

    /// Erneuert die Apps nacheinander, die am frühesten ablaufende zuerst und Quill selbst zuletzt.
    /// Ein Anmelde- oder Verbindungsfehler beendet den Durchlauf, weil er jede weitere App ebenso träfe.
    func refreshAll(_ apps: [InstalledApp], pipeline: SigningPipeline, context: ModelContext,
                    interactive: Bool) async -> (refreshed: Int, failures: [String]) {
        guard !isRefreshingAll else { return (0, [String(localized: "Das Erneuern läuft bereits.")]) }
        isRefreshingAll = true
        defer { isRefreshingAll = false }
        lastError = nil
        var refreshed = 0
        var failures: [String] = []
        for app in RefreshOrder.sorted(apps, own: Bundle.main.bundleIdentifier, bundleID: \.bundleID, expiration: \.expirationDate) {
            refreshing.insert(app.id)
            defer { refreshing.remove(app.id) }
            do {
                try Task.checkCancellation()
                try await pipeline.refresh(app, context: context, interactive: interactive)
                refreshed += 1
            } catch {
                failures.append("\(app.name): \(error.localizedDescription)")
                if error is CancellationError || (error as? AppError)?.stopsBatch == true { break }
            }
        }
        if !failures.isEmpty { lastError = failures.joined(separator: "\n") }
        WidgetPublisher.publish()
        return (refreshed, failures)
    }

    /// Nimmt eine App aus der Liste, samt Erinnerung. Die IPA bleibt in der Bibliothek.
    static func forget(_ app: InstalledApp, context: ModelContext) {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ["refresh-\(app.bundleID)"])
        context.delete(app)
        try? context.save()
        WidgetPublisher.publish()
    }

    /// Mitteilung 24 Stunden vor Ablauf.
    static func scheduleReminder(for app: InstalledApp) {
        let center = UNUserNotificationCenter.current()
        let identifier = "refresh-\(app.bundleID)"
        center.removePendingNotificationRequests(withIdentifiers: [identifier])
        let fireDate = app.expirationDate.addingTimeInterval(-24 * 3600)
        guard fireDate > .now else { return }
        let content = UNMutableNotificationContent()
        content.title = String(localized: "„\(app.name)“ läuft morgen ab")
        content.body = String(localized: "In Quill auf „Erneuern“ tippen, damit die App weiter startet. Die Daten bleiben erhalten.")
        content.sound = .default
        let components = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: fireDate)
        let trigger = UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
        center.add(UNNotificationRequest(identifier: identifier, content: content, trigger: trigger))
    }

    /// Registriert die Hintergrundaufgabe. Muss vor dem Ende des App-Starts laufen.
    ///
    /// iOS entscheidet selbst, wann sie läuft. Erfolg ist nur möglich, wenn der
    /// Tunnel startet und (beim Apple-Account) ohne 2FA angemeldet werden kann. Verlässlicher
    /// ist eine tägliche Kurzbefehl-Automation mit „Apps erneuern“.
    ///
    /// Der nächste Lauf wird zuerst geplant: iOS kann diesen abbrechen, und Quill endet, wenn es sich selbst erneuert.
    static func registerBackgroundTask() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: taskIdentifier, using: nil) { task in
            let work = Task { @MainActor in
                scheduleBackgroundRefresh()
                let summary = await AppServices.shared.refreshApps(onlyDue: true, interactive: false)
                if !Task.isCancelled { task.setTaskCompleted(success: summary.failures.isEmpty) }
            }
            task.expirationHandler = {
                work.cancel()
                task.setTaskCompleted(success: false)
            }
        }
    }

    static func scheduleBackgroundRefresh() {
        let request = BGProcessingTaskRequest(identifier: taskIdentifier)
        request.requiresNetworkConnectivity = true
        request.earliestBeginDate = .now.addingTimeInterval(12 * 3600)
        Task { try? await BGTaskScheduler.shared.submitTaskRequest(request) }
    }
}
