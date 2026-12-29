import SwiftUI
import SwiftData

/// Signier-Dialog: Weg wählen (Apple-Account oder Zertifikat), Optionen setzen, signieren, installieren.
struct SignView: View {
    @Bindable var app: LibraryApp

    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Environment(AppleAccountService.self) private var account
    @Environment(SigningPipeline.self) private var pipeline
    @Environment(DeviceLink.self) private var device
    @Query(sort: \SigningIdentity.addedAt, order: .reverse) private var identities: [SigningIdentity]
    @Query private var profiles: [ProfileRecord]

    /// nil = Apple-Account, sonst die gewählte Identität.
    @State private var identityID: UUID?
    @State private var useAccount = true
    @State private var picker: PickerKind?
    @State private var showPicker = false

    @State private var errorText: String?
    @State private var isDone = false
    @State private var installedApp: InstalledApp?

    private enum PickerKind: Identifiable {
        case libraries, entitlements
        var id: Self { self }
    }

    private var identity: SigningIdentity? {
        identities.first { $0.id == identityID } ?? identities.first { !$0.isExpired } ?? identities.first
    }

    private var method: SigningMethod? {
        if useAccount && account.isReady { return .account }
        return identity.map { .identity($0, profile: nil) }
    }

    private var isSigning: Bool { pipeline.isRunning }

    var body: some View {
        NavigationStack {
            Form {
                if isSigning || isDone || errorText != nil {
                    progressSection
                }
                if !isDone {
                    methodSection
                    AppBaseDataSection(app: app)
                    modificationSection
                    librarySection
                    advancedSection
                }
            }
            .navigationTitle("Signieren")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(isDone ? "Fertig" : "Schließen") { dismiss() }
                        .disabled(isSigning)
                }
                if !isDone {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Signieren") { startSigning() }
                            .disabled(method == nil || isSigning)
                    }
                }
            }
            .interactiveDismissDisabled(isSigning)
            .fileImporter(isPresented: $showPicker,
                          allowedContentTypes: [.item],
                          allowsMultipleSelection: picker == .libraries) { result in
                guard case .success(let urls) = result else { return }
                do {
                    if picker == .entitlements {
                        if let url = urls.first { try app.add(.entitlements, from: url) }
                    } else {
                        for url in urls where ["dylib", "framework"].contains(url.pathExtension.lowercased()) {
                            try app.add(.libraries, from: url)
                        }
                    }
                } catch {
                    errorText = error.localizedDescription
                }
            }
        }
    }

    // MARK: - Abschnitte

    private var progressSection: some View {
        Section {
            if isSigning || !pipeline.log.isEmpty {
                PipelineProgressView()
            }
            if let errorText {
                Label(errorText, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
            }
            if isDone {
                if let installedApp {
                    Label("„\(installedApp.name)“ ist installiert, gültig bis \(installedApp.expirationDate.formatted(date: .abbreviated, time: .shortened)).",
                          systemImage: "checkmark.seal.fill").foregroundStyle(.green)
                } else {
                    Label("„\(app.displayName)“ wurde signiert.", systemImage: "checkmark.seal.fill").foregroundStyle(.green)
                }
                ShareLink(item: app.signedURL, preview: SharePreview(app.exportFileName(signed: true))) {
                    Label("IPA teilen", systemImage: "square.and.arrow.up")
                }
            }
        }
    }

    private var methodSection: some View {
        Section {
            if account.isReady {
                Picker("Signieren mit", selection: $useAccount) {
                    Text("Apple-Account").tag(true)
                    Text("Zertifikat").tag(false)
                }
                .pickerStyle(.segmented)
            }
            if useAccount && account.isReady {
                LabeledContent("Team", value: account.team.map { "\($0.displayName) (\($0.id))" } ?? "–")
                Toggle("Mehr Arbeitsspeicher (+RAM)", isOn: $app.options.increasedMemoryLimit)
                Toggle("Erweiterungen mit eigener App-ID", isOn: $app.options.registerExtensions)
            } else if identities.isEmpty {
                Label("Kein Zertifikat vorhanden. Im Tab „Signieren“ mit der Apple-ID anmelden oder ein .p12 mit Profil importieren.",
                      systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            } else {
                Picker("Zertifikat", selection: Binding(get: { identity?.id }, set: { identityID = $0 })) {
                    ForEach(identities) { identity in
                        Text(identity.name).tag(Optional(identity.id))
                    }
                }
                if let identity {
                    let bundleID = app.options.bundleID.trimmed.isEmpty ? app.bundleID : app.options.bundleID.trimmed
                    if let profile = IdentityStore.bestProfile(for: identity, bundleID: bundleID, udid: device.udid, in: profiles) {
                        LabeledContent("Profil", value: profile.name)
                        LabeledContent("Gültig bis", value: min(profile.expirationDate, identity.expirationDate).formatted(date: .abbreviated, time: .omitted))
                    } else {
                        Label("Kein gültiges Profil für „\(bundleID)“ und dieses iPhone. Profil importieren oder Bundle-ID anpassen.",
                              systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                    if identity.isExpired {
                        Label("Das Zertifikat ist abgelaufen.", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                    }
                }
            }
        } header: {
            Text("Signieren mit")
        }
    }

    private var modificationSection: some View {
        Section("Anpassungen") {
            Toggle("App-Erweiterungen entfernen", isOn: $app.options.removePlugIns)
            Toggle("Watch-App entfernen", isOn: $app.options.removeWatchApp)
            Toggle("Gerätebeschränkung entfernen", isOn: $app.options.removeSupportedDevices)
            Toggle("URL-Schemata entfernen", isOn: $app.options.removeURLSchemes)
            Toggle("Dateifreigabe aktivieren", isOn: $app.options.enableFileSharing)
            LabeledContent("Mindest-iOS") {
                TextField("unverändert", text: $app.options.minimumOSVersion)
                    .multilineTextAlignment(.trailing)
                    .keyboardType(.decimalPad)
            }
        }
    }

    private var librarySection: some View {
        Section {
            ForEach(app.extras(.libraries), id: \.self) { url in
                Label(url.lastPathComponent, systemImage: "shippingbox")
            }
            .onDelete { offsets in
                let libraries = app.extras(.libraries)
                app.removeExtras(offsets.map { libraries[$0] })
            }
            Button("Bibliothek hinzufügen", systemImage: "plus") { picker = .libraries; showPicker = true }
        } header: {
            Text("Zusätzliche Bibliotheken")
        }
    }

    private var advancedSection: some View {
        Section("Erweitert") {
            Button {
                picker = .entitlements
                showPicker = true
            } label: {
                LabeledContent("Eigene Entitlements", value: app.extras(.entitlements).first?.lastPathComponent ?? String(localized: "aus Profil"))
            }
            if !app.extras(.entitlements).isEmpty {
                Button("Eigene Entitlements entfernen", role: .destructive) { app.removeExtras(app.extras(.entitlements)) }
            }
            if !(useAccount && account.isReady) {
                Toggle("embedded.mobileprovision weglassen", isOn: $app.options.excludeProvisioningProfile)
            }
            Toggle("Nach dem Signieren installieren", isOn: $app.options.installAfterSigning)
            Button("Anpassungen als Standard sichern") { app.options.saveAsDefaults() }
        }
    }

    // MARK: - Ablauf

    private func startSigning() {
        guard let method else { return }
        errorText = nil
        let options = app.options
        Task {
            do {
                installedApp = try await pipeline.run(
                    SigningInput(source: app, options: options, method: method, install: options.installAfterSigning), context: context
                )
                isDone = true
            } catch {
                errorText = error.localizedDescription
            }
        }
    }
}
