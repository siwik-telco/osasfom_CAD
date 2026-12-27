import AppKit
import SwiftUI

/// Light, dark, or whatever macOS is set to.
enum AppAppearance: String, CaseIterable, Identifiable {
    case system = "System"
    case light = "Light"
    case dark = "Dark"

    static let storageKey = "osasfom_cad.appearance"

    var id: String { rawValue }

    static var stored: AppAppearance {
        UserDefaults.standard.string(forKey: storageKey).flatMap(AppAppearance.init) ?? .system
    }

    /// Set on the application and not on the window's content, so that open
    /// panels and alerts match it too.
    @MainActor
    func apply() {
        switch self {
        case .system: NSApp.appearance = nil
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }
}

extension Color {
    /// Bars and side panels set back from the content next to them.
    ///
    /// The system's under-page colour is that in dark mode. In light mode it
    /// is a mid grey, too dark for the secondary text these carry.
    static let recessedPanel = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? .underPageBackgroundColor
            : NSColor(white: 0.92, alpha: 1)
    })
}
