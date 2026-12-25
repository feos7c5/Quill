import SwiftData
import SwiftUI
import UniformTypeIdentifiers

/// Start-Tab: oben, was gerade zu tun ist, dann Installieren und installierte Apps; Seltenes unter „Verwalten“.
struct SignerView: View {
    @Environment(\.modelContext) private var context
    @Environment(DeviceLink.self) private var device
    @Environment(AppleAccountService.self) private var account
    @Environment(SigningPipeline.self) private var pipeline

    @Query(sort: \InstalledApp.expirationDate) private var installed: [InstalledApp]
    @Query(sort: \SigningIdentity.addedAt, order: .reverse) private var identities: [SigningIdentity]

    @State private var sheet: SignerSheet?
    @State private var showImporter = false
    @State private var askURL = false
    @State private var urlText = ""
    @State private var busyText: String?
    @State private var errorText: String?

    var body: some View {
        List {
            statusSection
            signSection
            if !installed.isEmpty { InstalledAppsSection(apps: installed) }
            manageSection
        }
        .navigationTitle("Quill")
        .refreshable { await AppServices.shared.syncWithDevice() }
        .task { await account.restoreIfPossible() }
        .sheet(item: $sheet) { sheet in
            switch sheet {
            case .pairing: PairingView()
            case .login: LoginView()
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
            if case .needsCode = state, sheet == nil { sheet = .login }
        }
        .fileImporter(isPresented: $showImporter,
                      allowedContentTypes: [UTType(filenameExtension: "ipa") ?? .data, .zip, .data]) { result in
            switch result {
            case .success(let url): Task { await importAndSign(url) }
            case .failure(let error): errorText = error.localizedDescription
            }
        }
        .alert("IPA von URL laden", isPresented: $askURL) {
            TextField("https://…/App.ipa", text: $urlText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
            Button("Laden") { signFromURL() }
            Button("Abbrechen", role: .cancel) {}
        }
        .messageAlert(message: $errorText)
    }

    // MARK: - Status

    private var signerName: String? {
        if account.isReady, let team = account.team {
            let who = account.status?.name ?? account.email ?? String(localized: "Apple-ID")
            return "\(who) · \(team.isFree ? String(localized: "7 Tage") : String(localized: "1 Jahr"))"
        }
        return identities.first { !$0.isExpired }?.name
    }

    private var isReady: Bool { signerName != nil && device.udid != nil && device.isReady }

    private var statusSection: some View {
        Section {
            if isReady {
                Label {
                    LabeledContent("Bereit", value: signerName ?? "")
                } icon: {
                    Image(systemName: "checkmark.seal.fill").foregroundStyle(.green)
                }
                if device.developerMode == false {
                    LabeledContent("Entwicklermodus") { Text("Aus").foregroundStyle(.orange) }
                }
            } else {
                setupStep(done: signerName != nil,
                          busy: signerName == nil && account.state == .signingIn,
                          title: "Mit Apple-ID anmelden") {
                    sheet = .login
                }
                setupStep(done: device.isPaired, title: "Gerät koppeln") {
                    sheet = .pairing
                }
                setupStep(done: device.isReady,
                          busy: device.state == .checking,
                          title: "Verbinden",
                          detail: unreachableReason) {
                    Task { await device.refresh() }
                }
                .disabled(!device.isPaired)
                if unreachableReason != nil {
                    NavigationLink { LoopbackView() } label: {
                        Label("Mit WireGuard verbinden", systemImage: "network")
                    }
                }
            }
        } header: {
            if !isReady { Text("Einrichtung") }
        }
    }

    private var unreachableReason: String? {
        if case .unreachable(let reason) = device.state { return reason }
        return nil
    }

    /// Ein Schritt der Einrichtung: erledigt mit Häkchen, offen als antippbare Zeile.
    private func setupStep(done: Bool, busy: Bool = false, title: LocalizedStringKey, detail: String? = nil,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Group {
                    if busy {
                        // Läuft gerade (z. B. automatische Anmeldung beim Start): nicht als „fehlt“ zeigen.
                        ProgressView()
                    } else {
                        Image(systemName: done ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(done ? Color.green : Color.secondary)
                            .imageScale(.large)
                    }
                }
                .frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .foregroundStyle(done ? .secondary : .primary)
                    if let detail {
                        Text(detail)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                if !done && !busy {
                    Image(systemName: "chevron.forward")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(done || busy)
    }

    // MARK: - Signieren

    private var signSection: some View {
        Section {
            Button {
                showImporter = true
            } label: {
                Label("IPA installieren", systemImage: "plus.app")
            }
            .disabled(isBusy)

            Button {
                urlText = ""
                askURL = true
            } label: {
                Label("Von URL laden", systemImage: "link")
            }
            .disabled(isBusy)

            Button {
                sheet = .liveContainer
            } label: {
                Label("LiveContainer", systemImage: "square.stack.3d.up")
            }

            if let busyText {
                HStack(spacing: 12) {
                    ProgressView()
                    Text(busyText).font(.subheadline)
                }
            }
            PipelineProgressView()
        }
    }

    private var isBusy: Bool { busyText != nil || pipeline.isRunning }

    // MARK: - Verwalten

    private var manageSection: some View {
        Section("Verwalten") {
            if account.isSignedIn {
                NavigationLink { AccountDetailView() } label: {
                    LabeledContent {
                        Text(account.team == nil ? "Team wählen" : "")
                    } label: {
                        Label("Apple-Account", systemImage: "person.crop.circle")
                    }
                }
            } else if isReady {
                Button("Mit Apple-ID anmelden", systemImage: "person.crop.circle") { sheet = .login }
            }
            NavigationLink { DeviceView() } label: { Label("Gerät", systemImage: "iphone") }
            NavigationLink { CertificatesView() } label: { Label("Eigene Zertifikate", systemImage: "checkmark.seal") }
        }
    }

    // MARK: - Aktionen

    private func importAndSign(_ url: URL) async {
        do {
            // Vor dem Kopieren prüfen, damit ein fehlendes Zertifikat sofort gemeldet wird.
            let method = try signingMethod()
            busyText = String(localized: "Importiere \(url.lastPathComponent) …")
            let app: LibraryApp
            do {
                app = try await AppLibrary.importIPA(from: url, context: context)
            } catch {
                busyText = nil
                throw error
            }
            busyText = nil
            try await pipeline.run(SigningInput(source: app, options: SignOptions.loadDefaults(), method: method), context: context)
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func signFromURL() {
        guard let url = URL(string: urlText.trimmed), ["https", "http"].contains(url.scheme?.lowercased() ?? "") else {
            errorText = String(localized: "Bitte eine gültige http(s)-Adresse eingeben.")
            return
        }
        Task {
            do {
                let method = try signingMethod()
                busyText = String(localized: "Lade \(url.lastPathComponent) …")
                defer { busyText = nil }
                let (file, response) = try await URLSession.shared.download(from: url)
                guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                    throw AppError("Der Server hat die IPA nicht geliefert.")
                }
                let name = url.pathExtension.lowercased() == "ipa" ? url.lastPathComponent : "Download.ipa"
                let ipa = Paths.temporary.appendingPathComponent("\(UUID().uuidString)-\(name)")
                try FileManager.default.moveItem(at: file, to: ipa)
                busyText = String(localized: "Importiere …")
                let app = try await AppLibrary.importIPA(from: ipa, move: true, context: context)
                busyText = nil
                try await pipeline.run(SigningInput(source: app, options: SignOptions.loadDefaults(), method: method), context: context)
            } catch {
                errorText = error.localizedDescription
            }
        }
    }

    private func signingMethod() throws -> SigningMethod {
        guard let method = pipeline.defaultMethod(context: context) else {
            throw AppError("Noch kein Zertifikat vorhanden. Zuerst mit der Apple-ID anmelden oder ein Zertifikat (.p12) mit Profil importieren.")
        }
        return method
    }
}

enum SignerSheet: Identifiable {
    case pairing, login, liveContainer
    var id: Self { self }
}
