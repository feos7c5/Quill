import SwiftUI

/// Kopplung ohne Rechner (iOS 27): Quill erscheint in den Entwicklermodus-Einstellungen als Rechner.
struct PairingView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(PairingService.self) private var pairing
    @Environment(DeviceLink.self) private var device

    @State private var confirmUnpair = false

    /// Der Tunnel startet vor der Kopplung, und die Prüfung danach wartet sechs Sekunden: Ein VPN-Wechsel währenddessen
    /// trennt die Verbindung, und iOS verwirft die Kopplung („Connection was invalidated“).
    var body: some View {
        NavigationStack {
            List {
                if device.isPaired && !pairing.isRunning && pairing.phase != .paired {
                    Section {
                        Label("Quill ist bereits gekoppelt.", systemImage: "checkmark.seal.fill")
                            .foregroundStyle(.green)
                        Button("Kopplung entfernen", role: .destructive) { confirmUnpair = true }
                    }
                }

                Section {
                    phaseView
                }

                if pairing.isRunning && CodePictureInPicture.isSupported {
                    Section {
                        CodePictureInPicturePreview()
                            .aspectRatio(1.8, contentMode: .fit)
                            .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                        Button("Als schwebendes Fenster zeigen", systemImage: "pip.enter") {
                            CodePictureInPicture.shared.start()
                        }
                    }
                }

                Section("So geht’s") {
                    StepRow(number: 1, text: "„Kopplung starten“ tippen.")
                    StepRow(number: 2, text: "Einstellungen → Datenschutz & Sicherheit → Entwicklermodus → „Pair with Quill“")
                    StepRow(number: 3, text: "Erst den Gerätecode eingeben, dann den Quill-Code.")
                    StepRow(number: 4, text: "VPN erlauben, falls iOS fragt.")
                }

                Section {
                    if pairing.isRunning {
                        Button("Kopplung abbrechen", role: .destructive) { pairing.cancel() }
                    } else {
                        Button {
                            Task {
                                _ = await TunnelController.ensureRunning()
                                pairing.start()
                            }
                        } label: {
                            Label("Kopplung starten", systemImage: "link")
                        }
                    }
                    Button("Einstellungen öffnen", systemImage: "gear") {
                        SystemSettings.open()
                    }
                    if pairing.phase != .idle {
                        NavigationLink("Protokoll") { LogFileView(url: PairingLog.url, title: "Kopplung") }
                    }
                    ShareLink(item: LogBundle(), preview: SharePreview("Quill-logs.txt")) {
                        Label("Protokolle teilen", systemImage: "square.and.arrow.up")
                    }
                }
            }
            .navigationTitle("Koppeln")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Fertig") { dismiss() }
                }
            }
            .onAppear {
                pairing.onPaired = { peer in
                    device.didPair(udid: peer.udid, name: peer.name)
                    Task {
                        try? await Task.sleep(for: .seconds(6))
                        await device.refresh()
                    }
                }
            }
            .alert("Kopplung entfernen?", isPresented: $confirmUnpair) {
                Button("Abbrechen", role: .cancel) {}
                Button("Entfernen", role: .destructive) { device.unpair() }
            } message: {
                Text("Quill kann danach keine Apps mehr installieren.")
            }
        }
    }

    @ViewBuilder
    private var phaseView: some View {
        switch pairing.phase {
        case .idle, .stopped:
            Label(pairing.phase == .stopped ? "Abgebrochen." : "Bereit.", systemImage: "antenna.radiowaves.left.and.right")
        case .listening:
            HStack(spacing: 12) {
                ProgressView()
                Text(pairing.message)
            }
        case .connected:
            HStack(spacing: 12) {
                ProgressView()
                Text("iPhone verbunden, der Quill-Code erscheint gleich")
            }
        case .pin(let pin):
            VStack(spacing: 8) {
                Text("Code in den Einstellungen eingeben").font(.footnote).foregroundStyle(.secondary)
                Text(pin.groupedCode)
                    .font(.system(size: 44, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .textSelection(.enabled)
                    .accessibilityLabel("Kopplungscode \(pin.map(String.init).joined(separator: " "))")
                Button("Code kopieren", systemImage: "doc.on.doc") { UIPasteboard.general.string = pin }
                    .font(.footnote)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
        case .paired:
            VStack(alignment: .leading, spacing: 6) {
                Label("Gekoppelt.", systemImage: "checkmark.seal.fill").foregroundStyle(.green)
                switch device.state {
                case .ready: Label("Verbindung geprüft.", systemImage: "checkmark").foregroundStyle(.green)
                case .checking: Label("Prüfe Verbindung …", systemImage: "hourglass")
                case .unreachable(let reason): Text(reason).font(.footnote).foregroundStyle(.orange)
                case .unpaired: EmptyView()
                }
                if device.state != .ready {
                    Button("Verbindung erneut prüfen") { Task { await device.refresh() } }
                }
            }
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
            if pairing.needsLocalNetwork {
                Button("Lokales Netzwerk erlauben", systemImage: "network") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                }
            }
        }
    }
}
