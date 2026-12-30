import Foundation
import MetricKit
import UIKit

/// What happened in the app, for reports of problems: a short text file that stays on
/// this iPad until its owner shares it. Texts are in English, for whoever reads them later.
final class DebugLog: NSObject, @unchecked Sendable {
    static let shared = DebugLog()

    private let queue = DispatchQueue(label: "debug-log", qos: .utility)
    private let folder = URL.applicationSupportDirectory.appendingPathComponent("Logs", isDirectory: true)
    private var current: URL { folder.appendingPathComponent("current.log") }
    private var previous: URL { folder.appendingPathComponent("previous.log") }
    private static let limit: UInt64 = 256 * 1024
    private static let crashesKept = 3
    private static let inFront = "log.inFront"
    /// Values that must never be in the file, whatever text they turn up in.
    private var secrets: [String: String] = [:]

    private let clock: DateFormatter = {
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX")
        clock.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return clock
    }()

    // MARK: Writing

    static func note(_ area: String, _ text: String) { shared.write(area, text, at: Date()) }

    private func write(_ area: String, _ text: String, at date: Date) {
        queue.async { [self] in
            let line = "\(clock.string(from: date)) [\(area)] \(clean(text))\n"
            if let size = try? FileManager.default.attributesOfItem(atPath: current.path)[.size] as? UInt64, size > Self.limit {
                try? FileManager.default.removeItem(at: previous)
                try? FileManager.default.moveItem(at: current, to: previous)
            }
            if let file = try? FileHandle(forWritingTo: current) {
                defer { try? file.close() }
                _ = try? file.seekToEnd()
                try? file.write(contentsOf: Data(line.utf8))
            } else {
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try? Data(line.utf8).write(to: current)
            }
        }
    }

    /// To be called before the first connection to a printer.
    func hide(_ profile: PrinterProfile) {
        queue.async { [self] in
            secrets = [:]
            for (value, name) in [(profile.host, "<address>"), (profile.serial, "<serial>"), (profile.accessCode, "<access code>")] where !value.isEmpty { secrets[value] = name }
        }
    }

    private func clean(_ text: String) -> String {
        // The longest first: one value can be part of another.
        secrets.sorted { $0.key.count > $1.key.count }.reduce(text) { $0.replacingOccurrences(of: $1.key, with: $1.value) }
            .replacingOccurrences(of: "\n", with: " ⏎ ")
    }

    // MARK: Life of the app

    @MainActor func start() {
        Self.note("app", "started, \(Self.system)")
        // Set while the app is on the screen; still set now means that it did not end in the usual way.
        if UserDefaults.standard.bool(forKey: Self.inFront) { Self.note("app", "the last session ended while the app was in front") }
        MXMetricManager.shared.add(self)
        NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil) { _ in
            Self.note("app", "memory warning, \(os_proc_available_memory() / 1_048_576) MB left")
        }
    }

    func isInFront(_ value: Bool) {
        UserDefaults.standard.set(value, forKey: Self.inFront)
        Self.note("app", value ? "in front" : "in the background")
    }

    @MainActor private static var system: String {
        var info = utsname()
        uname(&info)
        let machine = withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return "\(Brand.name) \(Brand.version) (\(Brand.build)), iPadOS \(UIDevice.current.systemVersion), \(machine), \(Language.current)"
    }

    // MARK: Reading

    private func crashes() -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// The lines of both files, the oldest first.
    func text() async -> String {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                continuation.resume(returning: [previous, current].compactMap { try? String(contentsOf: $0, encoding: .utf8) }.joined())
            }
        }
    }

    /// One file with everything, to be shared.
    func export() async -> URL? {
        let head = await Self.system, log = await text()
        return await withCheckedContinuation { continuation in
            queue.async { [self] in
                var all = head + "\n\n" + log
                for crash in crashes() {
                    guard let report = try? String(contentsOf: crash, encoding: .utf8) else { continue }
                    all += "\n--- \(crash.lastPathComponent)\n\(clean(report))\n"
                }
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("shallot-log.txt")
                continuation.resume(returning: (try? Data(all.utf8).write(to: url)) == nil ? nil : url)
            }
        }
    }

    func clear() async {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                for file in [previous, current] + crashes() { try? FileManager.default.removeItem(at: file) }
                continuation.resume()
            }
        }
    }
}

extension DebugLog: MXMetricManagerSubscriber {
    /// The system hands over the reports of crashes at the next start.
    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for payload in payloads {
            guard let crash = payload.crashDiagnostics?.first else { continue }
            Self.note("crash", "signal \(crash.signal ?? 0), exception \(crash.exceptionType ?? 0), \(crash.terminationReason ?? "no reason given")")
            queue.async { [self] in
                let stamp = Int(payload.timeStampEnd.timeIntervalSince1970)
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try? payload.jsonRepresentation().write(to: folder.appendingPathComponent("crash-\(stamp).json"))
                for old in crashes().dropLast(Self.crashesKept) { try? FileManager.default.removeItem(at: old) }
            }
        }
    }
}
