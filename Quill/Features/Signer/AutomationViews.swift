import SwiftData
import SwiftUI

/// Anleitung für das automatische Erneuern über eine Kurzbefehl-Automation.
struct AutomationGuideView: View {
    @Environment(\.openURL) private var openURL
    @Query(sort: \InstalledApp.expirationDate) private var installed: [InstalledApp]

    var body: some View {
        List {
            Section("Einrichten (einmal)") {
                StepRow(number: 1, text: "Kurzbefehle → Automation → „Tageszeit“ → „Sofort ausführen“")
                StepRow(number: 2, text: "Aktion „Apps erneuern“ wählen.")
                Button("Kurzbefehle öffnen", systemImage: "square.2.layers.3d") {
                    openURL(URL(string: "shortcuts://")!)
                }
            }

            Section {
                Label("Passwort zum Erneuern merken (Apple-ID-Anmeldung)", systemImage: "key")
                Label("Quill gekoppelt", systemImage: "link")
                Label("Die ursprüngliche IPA bleibt in der Bibliothek", systemImage: "square.grid.2x2")
            } header: {
                Text("Voraussetzungen")
            }

            Section {
                LabeledContent("Apps erneuern", value: "im Hintergrund")
                LabeledContent("Quill öffnen und Apps erneuern", value: "im Vordergrund")
                LabeledContent("Quill-Status", value: "Text")
                LabeledContent("Tage bis zum nächsten Ablauf", value: "Zahl")
            } header: {
                Text("Aktionen von Quill")
            } footer: {
                Text("Bei Zeitüberschreitung „Quill öffnen und Apps erneuern“ nehmen.")
            }

            if let next = installed.first {
                Section("Jetzt") {
                    LabeledContent("Nächster Ablauf", value: "\(next.name), \(next.expirationDate.formatted(date: .abbreviated, time: .shortened))")
                }
            }
        }
        .navigationTitle("Automatisch erneuern")
        .navigationBarTitleDisplayMode(.inline)
    }
}
