import Foundation
import WidgetKit

// The widget runs in its own process and cannot see the app's defaults, so
// the address and what it points at are mirrored into the shared group
// whenever they change, and the app nudges the widget when the charger's
// state moves.
enum WidgetBridge {
    static let group = "group.se.mews.wallconnectorlog"
    static let kind = "WallConnectorLogWidget"

    static var serverURL: String {
        UserDefaults(suiteName: group)?.string(forKey: "serverURL") ?? ""
    }

    static var source: Source {
        UserDefaults(suiteName: group)?.string(forKey: "source").flatMap { Source(rawValue: $0) } ?? .server
    }

    // Compared against what the group has on disk: a launch argument would
    // otherwise answer for the suite too and hide that nothing was written.
    static func mirror(serverURL: String, source: Source) {
        guard let shared = UserDefaults(suiteName: group) else { return }
        let stored = shared.persistentDomain(forName: group)
        guard stored?["serverURL"] as? String != serverURL
            || stored?["source"] as? String != source.rawValue else { return }
        shared.set(serverURL, forKey: "serverURL")
        shared.set(source.rawValue, forKey: "source")
        WidgetCenter.shared.reloadTimelines(ofKind: kind)
    }

    // Called after every poll. Reloads asked for while the app is in front
    // are free, but the widget only needs a redraw when its numbers move.
    @MainActor private static var shown = ""

    @MainActor static func refresh(with live: Live) {
        let signature = [
            live.charging ? "c" : live.connected ? "p" : "i",
            "\(Int((live.powerW ?? 0) / 500))",
            "\(Int((live.vitals?.sessionEnergyWh ?? 0) / 100))",
        ].joined(separator: "|")
        guard signature != shown else { return }
        shown = signature
        WidgetCenter.shared.reloadTimelines(ofKind: kind)
    }
}
