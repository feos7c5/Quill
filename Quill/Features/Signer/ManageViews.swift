import SwiftData
import SwiftUI
import UniformTypeIdentifiers

/// Konto, iPhone und Zertifikate: alles, was man nach der Einrichtung selten braucht.
struct AccountSheet: View {
    let signIn: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(AppleAccountService.self) private var account
    @Environment(DeviceLink.self) private var device

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if account.isSignedIn {
                        NavigationLink { AccountDetailView() } label: {
                            Label {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Apple-Account")
                                    Text(account.team == nil ? String(localized: "Team wählen") : account.displayName ?? "")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                }
                            } icon: {
                                Image(systemName: "person.crop.circle")
                            }
                        }
                    } else {
                        Button("Anmelden", systemImage: "person.crop.circle", action: signIn)
                    }
                }
                Section {
                    NavigationLink { DeviceView() } label: {
                        LabeledContent {
                            Text(device.isReady ? "Verbunden" : "Nicht verbunden")
                        } label: {
                            Label("Gerät", systemImage: "iphone")
                        }
                    }
                    NavigationLink { AutomationGuideView() } label: {
                        Label("Automatisch erneuern", systemImage: "clock.arrow.2.circlepath")
                    }
                    NavigationLink { CertificatesView() } label: {
                        Label("Eigene Zertifikate", systemImage: "checkmark.seal")
                    }
                }
            }
            .navigationTitle("Konto")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Fertig") { dismiss() } }
            }
        }
    }
}

/// Kopplung, Verbindung und UDID dieses iPhones.
struct DeviceView: View {
    @Environment(DeviceLink.self) private var device

    @State private var showPairing = false
    @State private var showImporter = false
    @State private var errorText: String?

    var body: some View {
        List {
            Section {
                Button { Task { await device.refresh() } } label: {
                    LabeledContent {
                        if device.state == .checking {
                            ProgressView()
                        } else {
                            Text(device.isReady ? "Verbunden" : "Nicht verbunden")
                        }
                    } label: {
                        Label("Verbindung", systemImage: "network")
                    }
                }
                .disabled(!device.isPaired || device.state == .checking)
                if let udid = device.udid {
                    Button { UIPasteboard.general.string = udid } label: {
                        LabeledContent {
                            Image(systemName: "doc.on.doc")
                        } label: {
                            Label(udid.maskedUDID, systemImage: "number")
                        }
                    }
                    .accessibilityLabel("UDID kopieren")
                }
            }
            Section {
                Button(device.isPaired ? "Neu koppeln" : "Koppeln", systemImage: "link") { showPairing = true }
                NavigationLink { LoopbackView() } label: { Label("WireGuard", systemImage: "point.3.connected.trianglepath.dotted") }
                Button("Pairing-Datei importieren", systemImage: "square.and.arrow.down") { showImporter = true }
            }
        }
        .navigationTitle("Gerät")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showPairing) { PairingView() }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.propertyList, .xml, .data]) { result in
            do {
                let url = try result.get()
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                try device.importPairingFile(Data(contentsOf: url))
                Task { await device.refresh() }
            } catch {
                errorText = error.localizedDescription
            }
        }
        .messageAlert(message: $errorText)
    }
}

/// Eigene Zertifikate und Profile, unabhängig vom Apple-Account.
struct CertificatesView: View {
    @Environment(\.modelContext) private var context
    @Environment(\.openURL) private var openURL
    @Environment(DeviceLink.self) private var device
    @Query private var identities: [SigningIdentity]
    @Query private var profiles: [ProfileRecord]

    @State private var showImporter = false
    @State private var importing: IdentifiedBatch?
    @State private var showExport = false
    @State private var showCSR = false
    @State private var confirmReset = false
    @State private var errorText: String?

    var body: some View {
        List {
            Section {
                NavigationLink { IdentitiesView() } label: {
                    LabeledContent {
                        Text("\(identities.count)")
                    } label: {
                        Label("Zertifikate & Profile", systemImage: "checkmark.seal")
                    }
                }
                Button("Importieren", systemImage: "square.and.arrow.down") { showImporter = true }
                Button("Exportieren", systemImage: "square.and.arrow.up") { showExport = true }
                    .disabled(identities.isEmpty)
            }
            Section("Neu erstellen") {
                Button("Zertifikatsanfrage (CSR) erzeugen", systemImage: "doc.badge.plus") { showCSR = true }
                Button("Apple Developer öffnen", systemImage: "safari") {
                    if let udid = device.udid { UIPasteboard.general.string = udid }
                    openURL(URL(string: "https://developer.apple.com/account/resources/certificates/add")!)
                }
            }
            Section {
                Button("Alles löschen", systemImage: "trash", role: .destructive) { confirmReset = true }
                    .disabled(identities.isEmpty && profiles.isEmpty && IdentityStore.pendingCSRDate == nil)
            }
        }
        .navigationTitle("Eigene Zertifikate")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $importing) { IdentityImportView(batch: $0) }
        .sheet(isPresented: $showExport) { ExportIdentityView() }
        .sheet(isPresented: $showCSR) { CSRView() }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            do {
                let batch = try IdentityStore.collect(result.get())
                guard !batch.isEmpty else { throw AppError("Keine .p12, .mobileprovision oder .cer gefunden.") }
                importing = IdentifiedBatch(batch: batch)
            } catch {
                errorText = error.localizedDescription
            }
        }
        .alert("Alle Zertifikate und Profile löschen?", isPresented: $confirmReset) {
            Button("Abbrechen", role: .cancel) {}
            Button("Alles löschen", role: .destructive) {
                do { try IdentityStore.reset(context: context) } catch { errorText = error.localizedDescription }
            }
        } message: {
            Text("Damit signierte Apps lassen sich nicht mehr erneuern.")
        }
        .messageAlert(message: $errorText)
    }
}

struct IdentifiedBatch: Identifiable {
    let id = UUID()
    let batch: ImportBatch
}
