import UserNotifications
import SwiftData
import SwiftUI

@main
struct QuillApp: App {
    private let services = AppServices.shared

    init() {
        RefreshService.registerBackgroundTask()
        UNUserNotificationCenter.current().delegate = NotificationPresenter.shared
    }

    /// Knöpfe in Listen stehen in Textfarbe statt Blau, Schalter bleiben grün.
    var body: some Scene {
        WindowGroup {
            RootView()
                .tint(.primary)
                .toggleStyle(QuillSwitchStyle())
                .environment(services.downloads)
                .environment(services.transfer)
                .environment(services.clipboard)
                .environment(services.device)
                .environment(services.pairing)
                .environment(services.account)
                .environment(services.pipeline)
                .environment(services.refresher)
                .environment(services.liveContainer)
        }
        .modelContainer(services.container)
    }
}

enum AppTab: Hashable {
    case apps, sources, settings
}

struct RootView: View {
    @Environment(\.modelContext) private var context
    @Environment(\.scenePhase) private var scenePhase
    @Environment(DownloadManager.self) private var downloads
    @Environment(DeviceLink.self) private var device
    @AppStorage("downloads.autoImport") private var autoImport = true

    @State private var selection: AppTab = .apps
    @State private var sourcesPath: [SourcesPage] = []
    @State private var errorMessage: String?
    @State private var identityImport: IdentifiedBatch?
    @State private var pendingPairing: Data?
    @State private var askPairing = false
    /// Beim Start und nach jeder Rückkehr aus dem Hintergrund einmal mit dem iPhone abgleichen.
    @State private var needsSync = true

    var body: some View {
        TabView(selection: $selection) {
            NavigationStack { AppsView() }
                .tabItem { Label("Apps", systemImage: "square.grid.2x2") }
                .tag(AppTab.apps)

            NavigationStack(path: $sourcesPath) { SourcesView() }
                .tabItem { Label("Quellen", systemImage: "arrow.down.circle") }
                .tag(AppTab.sources)

            NavigationStack { SettingsView() }
                .tabItem { Label("Einstellungen", systemImage: "gearshape") }
                .tag(AppTab.settings)
        }
        .onOpenURL { url in handleIncoming(url) }
        .onAppear {
            downloads.onFinished = { url in
                guard autoImport, url.pathExtension.lowercased() == "ipa" else { return }
                importIPA(url)
            }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            switch phase {
            case .background:
                needsSync = true
                if !AppServices.shared.pipeline.isRunning { AppServices.shared.device.pause() }
                RefreshService.scheduleBackgroundRefresh()
                WidgetPublisher.publish()
            case .active:
                guard needsSync, !AppServices.shared.pairing.isRunning else { return }
                needsSync = false
                Task { await AppServices.shared.syncWithDevice() }
            default:
                break
            }
        }
        .sheet(item: $identityImport) { batch in
            IdentityImportView(batch: batch)
        }
        .alert("Pairing-Datei übernehmen?", isPresented: $askPairing) {
            Button("Übernehmen") { acceptPairing() }
            Button("Abbrechen", role: .cancel) {}
        } message: {
            Text("Sie gibt Quill Zugriff auf dieses iPhone. Nur annehmen, wenn du das selbst ausgelöst hast.")
        }
        .messageAlert(message: $errorMessage)
    }

    /// Dateien über „Öffnen mit“/AirDrop und Links wie `quill://refresh?bundle=…` oder `quill://pairing?data=<Base64>`.
    private func handleIncoming(_ url: URL) {
        if url.isFileURL { return open(url) }
        let value = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value
        selection = .apps
        switch url.host {
        case "refresh-all":
            startRefresh(bundleID: nil)
        case "refresh":
            startRefresh(bundleID: value)
        case "pairing":
            pendingPairing = value.flatMap { Data(base64Encoded: $0.replacingOccurrences(of: " ", with: "+")) }
            askPairing = pendingPairing != nil
            if !askPairing { errorMessage = String(localized: "Unbekannter Link.") }
        default:
            errorMessage = String(localized: "Unbekannter Link.")
        }
    }

    private func open(_ url: URL) {
        switch url.pathExtension.lowercased() {
        case "ipa":
            selection = .apps
            importIPA(url)
        case "p12", "pfx", "mobileprovision", "cer":
            do {
                identityImport = IdentifiedBatch(batch: try IdentityStore.collect([url]))
            } catch {
                errorMessage = error.localizedDescription
            }
        default:
            copyToDocuments(url)
        }
    }

    private func copyToDocuments(_ url: URL) {
        do {
            if !url.standardizedFileURL.path.hasPrefix(Paths.documents.standardizedFileURL.path) {
                let destination = Paths.uniqueURL(for: Paths.documents.appendingPathComponent(url.lastPathComponent))
                try url.withAccess { try FileManager.default.copyItem(at: $0, to: destination) }
            }
            sourcesPath = [.files]
            selection = .sources
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Vom Widget oder der Steuerzentrale: eine App oder alle erneuern.
    private func startRefresh(bundleID: String?) {
        let services = AppServices.shared
        Task {
            if let bundleID,
               let app = try? context.fetch(FetchDescriptor<InstalledApp>(predicate: #Predicate { $0.bundleID == bundleID })).first {
                await services.refresher.refresh(app, pipeline: services.pipeline, context: context)
            } else {
                await services.refreshApps(onlyDue: false, interactive: true)
            }
        }
    }

    private func acceptPairing() {
        guard let data = pendingPairing else { return }
        do {
            try device.importPairingFile(data)
            Task { await device.refresh() }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func importIPA(_ url: URL) {
        Task {
            do {
                try await AppLibrary.importIPA(from: url, context: context)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

/// Zeigt Mitteilungen auch, während Quill offen ist.
final class NotificationPresenter: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationPresenter()

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound, .list]
    }
}

/// Systemschalter mit grüner Farbe, unabhängig vom App-weiten Farbton.
struct QuillSwitchStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Toggle(configuration)
            .toggleStyle(.switch)
            .tint(.green)
    }
}
