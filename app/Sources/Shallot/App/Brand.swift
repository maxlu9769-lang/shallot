import Foundation

/// What sets this app apart from the program it is derived from.
enum Brand {
    static let name = "Shallot"
    static let author = "lyu-gd"
    static let source = URL(string: "https://github.com/maxlu9769-lang/shallot")!
    static let issues = source.appendingPathComponent("issues")

    static var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "" }
    static var build: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "" }
}
