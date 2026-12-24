import Foundation

/// A text for places that take a `String`. Views translate their literals themselves.
///
/// Texts are written in Chinese in the code; `Languages/<language>.lproj` holds the
/// others. `scripts/check-languages.py` finds what is missing there.
func loc(_ text: String.LocalizationValue) -> String { String(localized: text) }

/// The language iPadOS chose for this app: Settings › Apps › Shallot › Language.
enum Language {
    /// Name of the .lproj folder, e.g. "zh-Hans".
    static let current = Bundle.main.preferredLocalizations.first ?? "en"
    /// How Bambu Lab's websites call it. Like the desktop app: without the region.
    static let site = String(current.prefix { $0 != "-" })
}
