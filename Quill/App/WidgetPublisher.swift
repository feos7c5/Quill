import SwiftData
import UIKit
import WidgetKit

/// Schreibt den Stand für Widget und Steuerzentrale und lässt sie neu zeichnen, sobald sich etwas geändert hat.
@MainActor
enum WidgetPublisher {
    /// Kantenlänge der Icons im App-Group-Container. Widgets haben wenig Speicher; klein halten.
    private static let iconSize: CGFloat = 96

    static func publish() {
        guard let directory = WidgetSnapshot.directory else { return }
        let services = AppServices.shared
        let apps = (try? services.context.fetch(FetchDescriptor<InstalledApp>(sortBy: [SortDescriptor(\.expirationDate)]))) ?? []
        let old = WidgetSnapshot.load()
        let snapshot = WidgetSnapshot(
            apps: apps.map { .init(name: $0.name, bundleID: $0.bundleID, expiration: $0.expirationDate, iconDate: $0.iconURL.flatMap(modified)) },
            deviceReady: services.device.isReady
        )
        guard snapshot != old else { return }

        let icons = directory.appendingPathComponent("icons", isDirectory: true)
        try? FileManager.default.createDirectory(at: icons, withIntermediateDirectories: true)
        let written = Dictionary((old?.apps ?? []).map { ($0.bundleID, $0.iconDate) }, uniquingKeysWith: { $1 })
        for app in apps {
            guard let source = app.iconURL, let date = modified(source), written[app.bundleID] != date,
                  let target = WidgetSnapshot.iconURL(for: app.bundleID), let image = UIImage(contentsOfFile: source.path) else { continue }
            try? image.square(iconSize).pngData()?.write(to: target, options: .atomic)
        }

        try? snapshot.save()
        WidgetCenter.shared.reloadAllTimelines()
        ControlCenter.shared.reloadAllControls()
    }

    private static func modified(_ url: URL) -> Date? {
        try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
    }
}
