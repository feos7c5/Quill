import SwiftData
import SwiftUI
import UniformTypeIdentifiers

/// Startseite: der nächste offene Schritt, installierte Apps und solche, die noch zu installieren sind.
struct AppsView: View {
    @Environment(\.modelContext) private var context
    @Environment(DeviceLink.self) private var device
    @Environment(AppleAccountService.self) private var account
    @Environment(SigningPipeline.self) private var pipeline
    @Environment(RefreshService.self) private var refresher
    @Environment(LiveContainerService.self) private var liveContainer

    @Query(sort: \LibraryApp.addedAt, order: .reverse) private var library: [LibraryApp]
    @Query(sort: \InstalledApp.expirationDate) private var installed: [InstalledApp]
    @Query private var identities: [SigningIdentity]

    @State private var sheet: AppsSheet?
    @State private var searchText = ""
    @State private var showImporter = false
    @State private var askURL = false
    @State private var urlText = ""
    @State private var busyText: String?
    @State private var removing: InstalledApp?
    @State private var errorText: String?

    var body: some View {
        List {
            if let step { Section { stepRow(step) } }
            if let busyText {
                HStack(spacing: 12) {
                    ProgressView()
                    Text(busyText)
                }
            }
            if let error = refresher.lastError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.subheadline)
                    .foregroundStyle(.red)
            } else if pipeline.failed {
                Section { PipelineProgressView() }
            }
            if !visibleInstalled.isEmpty { installedSection }
            if !visibleGuests.isEmpty { librarySection("In LiveContainer", visibleGuests) }
            if !visibleNew.isEmpty { librarySection("Noch nicht installiert", visibleNew) }
        }
        .overlay {
            if library.isEmpty && installed.isEmpty && busyText == nil {
                ContentUnavailableView("Keine Apps", systemImage: "square.grid.2x2",
                                       description: Text("Eine IPA über + importieren."))
                    .allowsHitTesting(false)
            }
        }
        .navigationTitle("Apps")
        .searchable(text: $searchText, prompt: "Name oder Bundle-ID")
        .toolbar { toolbar }
        .refreshable { await AppServices.shared.syncWithDevice() }
        .task { await account.restoreIfPossible() }
        .sheet(item: $sheet) { sheet in
            switch sheet {
            case .account: AccountSheet { self.sheet = .login }
            case .login: LoginView()
            case .pairing: PairingView()
            case .liveContainer: LiveContainerView()
            }
        }
        .onChange(of: account.wantsLogin) { _, wants in
            guard wants else { return }
            account.wantsLogin = false
            sheet = .login
        }
        .onChange(of: account.state) { _, state in
            // Eine automatische Anmeldung (App-Start, Refresh) kann nach einem Code fragen.
            if case .needsCode = state, sheet == nil || sheet == .account { sheet = .login }
        }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): Task { await add(urls) }
            case .failure(let error): errorText = error.localizedDescription
            }
        }
        .alert("IPA von URL laden", isPresented: $askURL) {
            TextField("https://…/App.ipa", text: $urlText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
            Button("Laden") { addFromURL() }
            Button("Abbrechen", role: .cancel) {}
        }
        .removeAppAlert($removing, errorText: $errorText)
        .messageAlert(message: $errorText)
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Menu("Hinzufügen", systemImage: "plus") {
                Button("IPA wählen", systemImage: "doc") { showImporter = true }
                Button("Von URL laden", systemImage: "link") {
                    urlText = ""
                    askURL = true
                }
                Button("LiveContainer", systemImage: "square.stack.3d.up") { sheet = .liveContainer }
            }
            .disabled(busyText != nil)
        }
        ToolbarItem(placement: .topBarTrailing) {
            Button { sheet = .account } label: {
                Image(systemName: "person.crop.circle")
                    .overlay(alignment: .topTrailing) {
                        Circle()
                            .fill(step == nil ? Color.green : Color.orange)
                            .frame(width: 8, height: 8)
                            .offset(x: 3, y: -2)
                    }
            }
            .accessibilityLabel("Konto")
            .accessibilityValue(step == nil ? Text("Bereit") : Text("Nicht verbunden"))
        }
    }

    // MARK: - Nächster Schritt

    private var step: SetupStep? {
        SetupStep.next(canSign: account.isReady || identities.contains { !$0.isExpired },
              isPaired: device.isPaired, isConnected: device.isReady)
    }

    /// Eine Zeile für erste Einrichtung und spätere Ausfälle: was fehlt und der Knopf dazu.
    private func stepRow(_ step: SetupStep) -> some View {
        HStack(spacing: 12) {
            switch step {
            case .signIn:
                stepLabel("Nicht angemeldet", symbol: "person.crop.circle")
                stepButton("Anmelden", busy: account.state == .signingIn) { sheet = .login }
            case .pair:
                stepLabel("Nicht gekoppelt", symbol: "iphone")
                stepButton("Koppeln", busy: false) { sheet = .pairing }
            case .connect:
                stepLabel("Nicht verbunden", symbol: "network", detail: unreachableReason)
                stepButton("Verbinden", busy: device.state == .checking) { Task { await device.refresh() } }
            }
        }
    }

    private func stepLabel(_ title: LocalizedStringKey, symbol: String, detail: String? = nil) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let detail {
                    Text(detail).font(.subheadline).foregroundStyle(.secondary)
                }
            }
        } icon: {
            Image(systemName: symbol).foregroundStyle(.orange)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func stepButton(_ title: LocalizedStringKey, busy: Bool, action: @escaping () -> Void) -> some View {
        if busy {
            ProgressView()
        } else {
            Button(title, action: action).buttonStyle(RowActionStyle())
        }
    }

    private var unreachableReason: String? {
        if case .unreachable(let reason) = device.state { return reason }
        return nil
    }

    // MARK: - Listen

    private var visibleInstalled: [InstalledApp] { installed.filter { matches($0.name, $0.bundleID) } }

    /// Apps aus der Bibliothek, die nicht als eigene App installiert sind.
    private var others: [LibraryApp] {
        let used = Set(installed.compactMap(\.sourceAppID))
        return library.filter { !used.contains($0.id) && matches($0.displayName, $0.bundleID) }
    }

    private var visibleGuests: [LibraryApp] { others.filter(isGuest) }
    private var visibleNew: [LibraryApp] { others.filter { !isGuest($0) } }

    private func isGuest(_ app: LibraryApp) -> Bool { app.usesLiveContainer && app.liveContainerStep != .install }

    private func matches(_ name: String, _ bundleID: String) -> Bool {
        searchText.isEmpty || name.localizedCaseInsensitiveContains(searchText)
            || bundleID.localizedCaseInsensitiveContains(searchText)
    }

    private var installedSection: some View {
        Section {
            ForEach(visibleInstalled) { app in
                let source = library.first { $0.id == app.sourceAppID }
                AppRow(name: app.name, iconURL: source?.iconURL, source: source,
                       detail: installedDetail(app, source), warns: isOutdated(app, source) || isDue(app),
                       isBusy: refresher.refreshing.contains(app.id) || isRunning(source),
                       action: installedAction(app, source))
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        // Ohne `role: .destructive`: Damit blendet iOS die Zeile schon vor der Rückfrage aus.
                        Button("Entfernen", systemImage: "trash") { removing = app }
                            .tint(.red)
                    }
                    .swipeActions(edge: .leading) {
                        Button("Erneuern", systemImage: "arrow.clockwise") { refresh(app) }
                            .tint(.blue)
                    }
            }
        } header: {
            HStack {
                Text("Auf dem iPhone")
                Spacer()
                Button("Alle erneuern") {
                    Task { await AppServices.shared.refreshApps(onlyDue: false, interactive: true) }
                }
                .font(.subheadline)
                .disabled(refresher.isRefreshingAll || pipeline.isRunning)
            }
        }
    }

    private func librarySection(_ title: LocalizedStringKey, _ apps: [LibraryApp]) -> some View {
        Section(title) {
            ForEach(apps) { app in
                AppRow(name: app.displayName, iconURL: app.iconURL, source: app, detail: String(localized: "Version \(app.version)"),
                       warns: false, isBusy: isRunning(app), action: AppRow.Action(title: app.usesLiveContainer ? app.liveContainerStep.title : "Installieren") { install(app) })
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button("Löschen", systemImage: "trash", role: .destructive) { AppLibrary.delete(app, context: context) }
                            .tint(.red)
                    }
            }
        }
    }

    private func isRunning(_ source: LibraryApp?) -> Bool {
        pipeline.isRunning && source != nil && pipeline.sourceID == source?.id
    }

    private func isOutdated(_ app: InstalledApp, _ source: LibraryApp?) -> Bool {
        source.map(app.isOutdated) ?? false
    }

    private func isDue(_ app: InstalledApp) -> Bool {
        app.expirationDate < .now.addingTimeInterval(Double(RefreshService.dueWithinDays) * 86_400)
    }

    private func installedDetail(_ app: InstalledApp, _ source: LibraryApp?) -> String {
        if let source, isOutdated(app, source) {
            let next = app.nextOptions(from: source).version.trimmed
            let version = next.isEmpty ? source.version : next
            return version == app.version ? String(localized: "Geändert") : String(localized: "Version \(app.version) → \(version)")
        }
        let rest = app.isExpired ? String(localized: "Abgelaufen") : daysLeftText(app.daysLeft)
        return isDue(app) ? rest : "Version \(app.version) · \(rest)"
    }

    /// Nur was gerade nötig ist; sonst bleibt die Zeile ohne Knopf.
    private func installedAction(_ app: InstalledApp, _ source: LibraryApp?) -> AppRow.Action? {
        if isOutdated(app, source) { return AppRow.Action(title: "Neu signieren") { refresh(app) } }
        return isDue(app) ? AppRow.Action(title: "Erneuern") { refresh(app) } : nil
    }

    // MARK: - Aktionen

    private func refresh(_ app: InstalledApp) {
        Task { await refresher.refresh(app, pipeline: pipeline, context: context) }
    }

    private func install(_ app: LibraryApp) {
        let inLiveContainer = app.usesLiveContainer && !installed.contains { $0.sourceAppID == app.id }
        if inLiveContainer && !liveContainer.isInstalled {
            sheet = .liveContainer
            return
        }
        Task {
            do {
                if inLiveContainer {
                    try await liveContainer.run(app)
                } else {
                    try await pipeline.install(app, context: context)
                }
            } catch {
                errorText = error.localizedDescription
            }
        }
    }

    private func add(_ urls: [URL], move: Bool = false) async {
        defer { busyText = nil }
        for url in urls {
            busyText = String(localized: "Importiere \(url.lastPathComponent) …")
            do {
                try await AppLibrary.importIPA(from: url, move: move, context: context)
            } catch {
                errorText = "\(url.lastPathComponent): \(error.localizedDescription)"
            }
        }
    }

    private func addFromURL() {
        guard let url = URL(string: urlText.trimmed), ["https", "http"].contains(url.scheme?.lowercased() ?? "") else {
            errorText = String(localized: "Bitte eine gültige http(s)-Adresse eingeben.")
            return
        }
        busyText = String(localized: "Lade \(url.lastPathComponent) …")
        Task {
            defer { busyText = nil }
            do {
                let (file, response) = try await URLSession.shared.download(from: url)
                guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                    throw AppError("Der Server hat die IPA nicht geliefert.")
                }
                let name = url.pathExtension.lowercased() == "ipa" ? url.lastPathComponent : "Download.ipa"
                let ipa = try Paths.workDirectory("download").appendingPathComponent(name)
                try FileManager.default.moveItem(at: file, to: ipa)
                await add([ipa], move: true)
            } catch {
                errorText = error.localizedDescription
            }
        }
    }
}

enum AppsSheet: Identifiable {
    case account, login, pairing, liveContainer
    var id: Self { self }
}

/// Eine App in der Liste; mit Quelle führt sie zur Detailansicht.
private struct AppRow: View {
    struct Action {
        let title: LocalizedStringKey
        let run: () -> Void
    }

    let name: String
    let iconURL: URL?
    let source: LibraryApp?
    let detail: String
    let warns: Bool
    let isBusy: Bool
    let action: Action?

    @Environment(SigningPipeline.self) private var pipeline

    var body: some View {
        if let source {
            NavigationLink { AppDetailView(app: source) } label: { content }
                .navigationLinkIndicatorVisibility(isBusy || action != nil ? .hidden : .visible)
        } else {
            content
        }
    }

    private var content: some View {
        HStack(spacing: 12) {
            AppIconView(url: iconURL ?? URL(fileURLWithPath: "/"), size: 46, changedAt: source?.filesChangedAt)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).lineLimit(1)
                Text(isBusy ? pipeline.status : detail)
                    .font(.subheadline)
                    .foregroundStyle(warns && !isBusy ? Color.orange : Color.secondary)
                    .lineLimit(isBusy ? 1 : 2)
            }
            Spacer(minLength: 8)
            if isBusy {
                ProgressView()
            } else if let action {
                Button(action.title, action: action.run)
                    .buttonStyle(RowActionStyle())
                    .disabled(pipeline.isRunning)
            }
        }
    }
}

/// Kleiner grauer Knopf am Zeilenende, wie im App Store.
private struct RowActionStyle: PrimitiveButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button(role: configuration.role, action: configuration.trigger) {
            configuration.label
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .fixedSize()
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
    }
}

extension View {
    /// Rückfrage vor dem Entfernen einer installierten App.
    func removeAppAlert(_ app: Binding<InstalledApp?>, errorText: Binding<String?>) -> some View {
        modifier(RemoveAppAlert(app: app, errorText: errorText))
    }
}

private struct RemoveAppAlert: ViewModifier {
    @Binding var app: InstalledApp?
    @Binding var errorText: String?

    @Environment(\.modelContext) private var context
    @Environment(DeviceLink.self) private var device

    func body(content: Content) -> some View {
        content.alert("App entfernen?", isPresented: Binding(get: { app != nil }, set: { if !$0 { app = nil } }), presenting: app) { app in
            Button("Abbrechen", role: .cancel) {}
            Button("Vom iPhone löschen", role: .destructive) { uninstall(app) }
            Button("Nur aus der Liste entfernen") { RefreshService.forget(app, context: context) }
        } message: { app in
            Text("Beim Löschen vom iPhone gehen die Daten von „\(app.name)“ verloren.")
        }
    }

    private func uninstall(_ app: InstalledApp) {
        Task {
            do {
                try await device.uninstall(bundleID: app.bundleID)
                RefreshService.forget(app, context: context)
            } catch {
                errorText = error.localizedDescription
            }
        }
    }
}
