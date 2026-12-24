import Observation
import SwiftUI
import UIKit

/// The colours to choose from. Each has an icon of its own, drawn by scripts/make-icons.py.
enum Theme: String, CaseIterable, Identifiable {
    case purple, green, blue, orange, pink, graphite

    var id: String { rawValue }

    var title: String {
        switch self {
        case .purple: loc("红葱紫")
        case .green: loc("葱叶绿")
        case .blue: loc("海蓝")
        case .orange: loc("暖橙")
        case .pink: loc("玫红")
        case .graphite: loc("石墨")
        }
    }

    /// For buttons and selections; white text stays readable on it.
    var accent: UIColor {
        let (light, dark): (UInt32, UInt32) = switch self {
        case .purple: (0x7A4FCF, 0x9270E3)
        case .green: (0x4B9929, 0x5CAB38)
        case .blue: (0x2F6FDE, 0x4F88EC)
        case .orange: (0xD2611C, 0xE87A33)
        case .pink: (0xCB3C75, 0xE0608F)
        case .graphite: (0x525A64, 0x7D8794)
        }
        return UIColor { Self.color($0.userInterfaceStyle == .dark ? dark : light) }
    }

    var color: Color { Color(accent) }
    var preview: UIImage? { UIImage(named: "Preview-\(rawValue)") }
    /// Name of the alternate icon; the first theme has the app's own.
    fileprivate var iconName: String? { self == Self.allCases.first ? nil : rawValue }

    private static func color(_ hex: UInt32) -> UIColor {
        UIColor(red: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: 1)
    }
}

/// The user's choice of colour and icon.
@Observable
@MainActor
final class Appearance {
    private(set) var theme = UserDefaults.standard.string(forKey: "appearance.theme").flatMap(Theme.init) ?? .purple
    /// The system remembers the icon, so it is asked rather than stored twice.
    private(set) var icon = UIApplication.shared.alternateIconName.flatMap(Theme.init) ?? .purple
    private(set) var problem: String?

    var iconFollowsTheme = UserDefaults.standard.object(forKey: "appearance.iconFollowsTheme") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(iconFollowsTheme, forKey: "appearance.iconFollowsTheme")
            if iconFollowsTheme { choose(icon: theme) }
        }
    }

    func choose(_ theme: Theme) {
        self.theme = theme
        UserDefaults.standard.set(theme.rawValue, forKey: "appearance.theme")
        if iconFollowsTheme { choose(icon: theme) }
    }

    func choose(icon: Theme) {
        guard icon != self.icon else { return }
        let old = self.icon
        self.icon = icon
        problem = nil
        Task {
            do { try await UIApplication.shared.setAlternateIconName(icon.iconName) }
            catch { self.icon = old; problem = loc("图标没有换成：\(error.localizedDescription)") }
        }
    }
}
