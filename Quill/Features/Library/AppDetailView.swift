import PhotosUI
import SwiftData
import SwiftUI

/// App-Icon, einmal gelesen und verkleinert, danach aus dem Speicher.
struct AppIconView: View {
    let url: URL?
    var size: CGFloat = 52
    /// Das Bild kann sich unter gleicher Adresse ändern.
    var changedAt: Date?

    private static let cache = NSCache<NSString, UIImage>()

    private var image: UIImage? {
        guard let url else { return nil }
        let key = "\(url.path)|\(changedAt?.timeIntervalSinceReferenceDate ?? 0)" as NSString
        if let cached = Self.cache.object(forKey: key) { return cached }
        guard let image = UIImage(contentsOfFile: url.path)?.square(228) else { return nil }
        Self.cache.setObject(image, forKey: key)
        return image
    }

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable()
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

extension LiveContainerStep {
    var title: LocalizedStringKey {
        switch self {
        case .install: "Installieren"
        case .update: "Aktualisieren"
        case .open: "Öffnen"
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
    @Environment(SigningPipeline.self) private var pipeline
    @Environment(RefreshService.self) private var refresher
    @Environment(LiveContainerService.self) private var liveContainer
    @Query private var allInstalled: [InstalledApp]

    @State private var showOptions = false
    @State private var showLiveContainer = false
    @State private var libraries: [String]?
    @State private var isLoadingLibraries = false
    @State private var confirmDelete = false
    @State private var removing: InstalledApp?
    @State private var errorText: String?

    /// Die installierte Fassung; bei mehreren die mit der eingestellten Bundle-ID.
    private var installed: InstalledApp? {
        let copies = allInstalled.filter { $0.sourceAppID == app.id }
        return copies.first { $0.options.bundleID == app.options.bundleID } ?? copies.first
    }

    /// Eine andere Bundle-ID ergibt eine zusätzliche App.
    private var installsNewApp: Bool {
        guard let installed else { return true }
        return app.optionsData != nil && installed.options.bundleID != app.options.bundleID
    }

    private var state: SigningState {
        guard let installed, !installsNewApp else { return app.signingState }
        if installed.isOutdated(by: app) { return .changed }
        return installed.isExpired ? .expired : .current
    }

    /// Gelöscht wird erst nach dem Schließen: Die Ansicht darf kein gelöschtes Modell mehr lesen.
    var body: some View {
        List {
            Section {
                HStack(spacing: 16) {
                    AppIconView(url: app.iconURL, size: 76, changedAt: app.filesChangedAt)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(app.displayName).font(.title3.weight(.semibold))
                        Text(app.bundleID).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
                        if !inLiveContainer { SigningStateLabel(state: state).font(.caption) }
                    }
                }
                .padding(.vertical, 4)
            }

            if installed == nil && app.canUseLiveContainer {
                Section {
                    Picker("Installieren als", selection: $app.usesLiveContainer) {
                        Text("Eigene App").tag(false)
                        Text("In LiveContainer").tag(true)
                    }
                    .disabled(pipeline.isRunning)
                }
            }

            if inLiveContainer {
                Section {
                    Button(app.liveContainerStep.title, systemImage: "square.stack.3d.up") { useLiveContainer { try await liveContainer.run(app) } }
                    if app.liveContainerStep == .open {
                        Button("Erneut übergeben", systemImage: "arrow.clockwise") { useLiveContainer { try await liveContainer.handOver(app) } }
                    }
                }
            } else {
                signingSection
                AppBaseDataSection(app: app)
            }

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
                if app.signedAt != nil {
                    ShareLink(item: app.signedURL, preview: SharePreview(app.exportFileName(signed: true))) {
                        Label("Signierte IPA teilen", systemImage: "square.and.arrow.up")
                    }
                }
                ShareLink(item: app.ipaURL, preview: SharePreview(app.exportFileName(signed: false))) {
                    Label("Original teilen", systemImage: "square.and.arrow.up")
                }
                if let installed {
                    Button("Vom iPhone löschen", systemImage: "trash", role: .destructive) { removing = installed }
                        .tint(.red)
                } else {
                    Button("Aus Apps löschen", systemImage: "trash", role: .destructive) { confirmDelete = true }
                        .tint(.red)
                }
            }
        }
        .navigationTitle(app.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showOptions) { SignView(app: app) }
        .sheet(isPresented: $showLiveContainer) { LiveContainerView() }
        .removeAppAlert($removing, errorText: $errorText)
        .alert("„\(app.name)“ löschen?", isPresented: $confirmDelete) {
            Button("Abbrechen", role: .cancel) {}
            Button("Löschen", role: .destructive) {
                let app = app, context = context
                dismiss()
                Task {
                    try? await Task.sleep(for: .milliseconds(500))
                    AppLibrary.delete(app, context: context)
                }
            }
        }
        .messageAlert(message: $errorText)
    }

    private var inLiveContainer: Bool { installed == nil && app.usesLiveContainer }

    private var signingSection: some View {
        Section {
            Button(actionTitle, systemImage: installsNewApp ? "arrow.down.app" : "arrow.clockwise", action: signAndInstall)
                .disabled(pipeline.isRunning)
            if pipeline.sourceID == app.id { PipelineProgressView() }
            Button("Signieroptionen", systemImage: "slider.horizontal.3") { showOptions = true }
                .disabled(pipeline.isRunning)
        }
    }

    private func useLiveContainer(_ action: @escaping () async throws -> Void) {
        guard liveContainer.isInstalled else {
            showLiveContainer = true
            return
        }
        Task {
            do { try await action() } catch { errorText = error.localizedDescription }
        }
    }

    private var actionTitle: LocalizedStringKey {
        if installsNewApp { return "Installieren" }
        return state == .changed ? "Neu signieren" : "Erneuern"
    }

    private func signAndInstall() {
        Task {
            if let installed, !installsNewApp {
                await refresher.refresh(installed, pipeline: pipeline, context: context)
                errorText = refresher.lastError
            } else {
                do {
                    try await pipeline.install(app, context: context)
                } catch {
                    errorText = error.localizedDescription
                }
            }
        }
    }

    private func loadLibraries() {
        isLoadingLibraries = true
        let url = app.ipaURL
        Task {
            do {
                libraries = try await IPAInspector.linkedLibraries(url)
            } catch {
                errorText = error.localizedDescription
            }
            isLoadingLibraries = false
        }
    }
}
