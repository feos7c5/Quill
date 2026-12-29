import PhotosUI
import SwiftData
import SwiftUI

struct AppIconView: View {
    let url: URL
    var size: CGFloat = 52

    var body: some View {
        Group {
            if let image = UIImage(contentsOfFile: url.path) {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                ZStack {
                    Rectangle().fill(.quaternary)
                    Image(systemName: "app.dashed").font(.system(size: size * 0.45)).foregroundStyle(.secondary)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.225, style: .continuous))
    }
}

struct LibraryView: View {
    @Environment(\.modelContext) private var context
    @Query(sort: \LibraryApp.addedAt, order: .reverse) private var apps: [LibraryApp]

    @State private var searchText = ""
    @State private var showImporter = false
    @State private var isImporting = false
    @State private var errorText: String?

    private var visible: [LibraryApp] {
        apps.filter { app in
            searchText.isEmpty
                || app.displayName.localizedCaseInsensitiveContains(searchText)
                || app.bundleID.localizedCaseInsensitiveContains(searchText)
        }
    }

    var body: some View {
        List {
            ForEach(visible) { app in
                NavigationLink {
                    AppDetailView(app: app)
                } label: {
                    HStack(spacing: 12) {
                        AppIconView(url: app.iconURL)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(app.displayName).font(.headline).lineLimit(1)
                            Text(app.bundleID).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            Text("Version \(app.version) · \(app.size.fileSizeText)")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                        Spacer(minLength: 8)
                        if app.signingState != .unsigned {
                            SigningStateLabel(state: app.signingState).labelStyle(.iconOnly)
                        }
                    }
                }
                .swipeActions(edge: .trailing) {
                    Button("Löschen", systemImage: "trash", role: .destructive) {
                        AppLibrary.delete(app, context: context)
                    }
                    .tint(.red)
                }
            }
        }
        .overlay {
            if isImporting {
                ProgressView("Importiere …").padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            } else if visible.isEmpty {
                ContentUnavailableView("Keine Apps", systemImage: "square.grid.2x2",
                                       description: Text("Eine IPA über + importieren."))
            }
        }
        .navigationTitle("Apps")
        .searchable(text: $searchText, prompt: "Name oder Bundle-ID")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("IPA importieren", systemImage: "plus") { showImporter = true }
            }
        }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { importIPAs(urls) }
        }
        .alert("Import fehlgeschlagen", isPresented: Binding(get: { errorText != nil }, set: { if !$0 { errorText = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorText ?? "")
        }
    }

    private func importIPAs(_ urls: [URL]) {
        isImporting = true
        Task {
            for url in urls {
                do {
                    try await AppLibrary.importIPA(from: url, context: context)
                } catch {
                    errorText = "\(url.lastPathComponent): \(error.localizedDescription)"
                }
            }
            isImporting = false
        }
    }
}

/// Ob die signierte Fassung noch zu IPA und Angaben passt.
struct SigningStateLabel: View {
    let state: SigningState

    var body: some View {
        switch state {
        case .unsigned: Label("Unsigniert", systemImage: "seal").foregroundStyle(.secondary)
        case .current: Label("Signiert", systemImage: "checkmark.seal.fill").foregroundStyle(.green)
        case .changed: Label("Geändert", systemImage: "arrow.triangle.2.circlepath").foregroundStyle(.orange)
        case .expired: Label("Abgelaufen", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
        }
    }
}

/// Name, Bundle-ID, Version und Icon, mit denen die App signiert wird.
struct AppBaseDataSection: View {
    @Bindable var app: LibraryApp

    @State private var iconItem: PhotosPickerItem?
    @State private var errorText: String?

    var body: some View {
        Section {
            LabeledContent("Name") {
                TextField(app.name, text: $app.options.displayName).multilineTextAlignment(.trailing)
            }
            LabeledContent("Bundle-ID") {
                TextField(app.bundleID, text: $app.options.bundleID)
                    .multilineTextAlignment(.trailing)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            LabeledContent("Version") {
                TextField(app.version, text: $app.options.version).multilineTextAlignment(.trailing)
            }
            PhotosPicker(selection: $iconItem, matching: .images) {
                Label("App-Icon ersetzen", systemImage: "photo")
            }
            .onChange(of: iconItem) { _, item in
                guard let item else { return }
                Task {
                    do {
                        guard let data = try await item.loadTransferable(type: Data.self), let image = UIImage(data: data),
                              let png = image.pngData() else {
                            throw AppError("Das gewählte Icon ist kein gültiges Bild.")
                        }
                        let file = try Paths.workDirectory("icon").appendingPathComponent("icon.png")
                        try png.write(to: file)
                        try app.add(.icon, from: file)
                    } catch {
                        errorText = error.localizedDescription
                    }
                    iconItem = nil
                }
            }
            if !app.extras(.icon).isEmpty {
                Button("Originales Icon verwenden", systemImage: "arrow.uturn.backward") {
                    app.removeExtras(app.extras(.icon))
                }
            }
        } header: {
            Text("App")
        } footer: {
            Text("Leere Felder behalten den Originalwert.")
        }
        .messageAlert(message: $errorText)
    }
}

struct AppDetailView: View {
    @Bindable var app: LibraryApp

    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Environment(InstallService.self) private var installer
    @Environment(DeviceLink.self) private var device

    @State private var showSignSheet = false
    @State private var isInstalling = false
    @State private var installProgress = 0.0
    @State private var installStatus = String(localized: "Installiere …")
    @State private var didInstall = false
    @State private var libraries: [String]?
    @State private var isLoadingLibraries = false
    @State private var confirmDelete = false
    @State private var errorText: String?

    var body: some View {
        List {
            Section {
                HStack(spacing: 16) {
                    AppIconView(url: app.iconURL, size: 76)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(app.displayName).font(.title3.weight(.semibold))
                        Text(app.bundleID).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
                        SigningStateLabel(state: app.signingState).font(.caption)
                    }
                }
                .padding(.vertical, 4)
            }

            Section {
                Button(app.signingState == .unsigned ? "Signieren" : "Neu signieren", systemImage: "signature") {
                    showSignSheet = true
                }
                if app.signedAt != nil {
                    if isInstalling {
                        ProgressView(value: installProgress) { Text(installStatus).font(.subheadline) }
                    } else {
                        Button("Installieren", systemImage: "arrow.down.app") { install() }
                    }
                    if didInstall {
                        Label("Installiert.", systemImage: "checkmark.circle.fill")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                if app.signedAt != nil {
                    ShareLink(item: app.signedURL, preview: SharePreview(app.exportFileName(signed: true))) {
                        Label("Signierte IPA teilen", systemImage: "square.and.arrow.up")
                    }
                }
                ShareLink(item: app.ipaURL, preview: SharePreview(app.exportFileName(signed: false))) {
                    Label("Original teilen", systemImage: "square.and.arrow.up")
                }
            }

            AppBaseDataSection(app: app)

            Section("Details") {
                if !app.minimumOS.isEmpty {
                    LabeledContent("Mindestens iOS", value: app.minimumOS)
                }
                LabeledContent("Größe", value: app.size.fileSizeText)
                if let certificateName = app.certificateName {
                    LabeledContent("Zertifikat", value: certificateName)
                }
                if let until = app.signedUntil {
                    LabeledContent("Gültig bis", value: until.formatted(date: .abbreviated, time: .shortened))
                }
                LabeledContent("Hinzugefügt", value: app.addedAt.formatted(date: .abbreviated, time: .shortened))
            }

            Section("Verknüpfte Bibliotheken") {
                if let libraries {
                    if libraries.isEmpty {
                        Text("Keine gefunden").foregroundStyle(.secondary)
                    }
                    ForEach(libraries, id: \.self) { library in
                        Text(library).font(.system(.caption, design: .monospaced))
                    }
                } else if isLoadingLibraries {
                    ProgressView()
                } else {
                    Button("Anzeigen") { loadLibraries() }
                }
            }

            Section {
                Button("Aus Apps löschen", systemImage: "trash", role: .destructive) { confirmDelete = true }
            }
        }
        .navigationTitle(app.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showSignSheet) {
            SignView(app: app)
        }
        .alert("„\(app.name)“ löschen?", isPresented: $confirmDelete) {
            Button("Abbrechen", role: .cancel) {}
            Button("Löschen", role: .destructive) {
                // Erst die Ansicht schließen, dann löschen: die Ansicht darf kein gelöschtes Modell mehr lesen.
                let app = app
                let context = context
                dismiss()
                Task {
                    try? await Task.sleep(for: .milliseconds(500))
                    AppLibrary.delete(app, context: context)
                }
            }
        }
        .alert("Hinweis", isPresented: Binding(get: { errorText != nil }, set: { if !$0 { errorText = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorText ?? "")
        }
    }

    /// Über den Gerätekanal, wenn gekoppelt; sonst über itms-services (Einstellungen → Installation).
    private func install() {
        isInstalling = true
        didInstall = false
        installProgress = 0
        installStatus = String(localized: "Verbinde …")
        Task {
            defer { isInstalling = false }
            do {
                if device.isPaired {
                    try await device.install(app.signedURL) { fraction, message in
                        Task { @MainActor in
                            installProgress = fraction
                            if !message.isEmpty { installStatus = message }
                        }
                    }
                    didInstall = true
                } else {
                    let info = try IPAInspector.inspect(app.signedURL)
                    try installer.install(ipaURL: app.signedURL, bundleID: info.bundleID, version: info.version, title: info.name)
                }
            } catch {
                errorText = error.localizedDescription
            }
        }
    }

    private func loadLibraries() {
        isLoadingLibraries = true
        let url = app.ipaURL
        Task {
            do {
                libraries = try await SigningService.linkedLibraries(inIPA: url)
            } catch {
                errorText = error.localizedDescription
            }
            isLoadingLibraries = false
        }
    }
}
