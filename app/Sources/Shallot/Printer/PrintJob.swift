import CryptoKit
import Foundation
import Observation

/// Choices of the "send" sheet, in the printer's terms.
struct PrintOptions: Equatable {
    struct Tray: Equatable {
        var ams: Int
        var slot: Int
        /// Position across all units. Units with a single slot have ids from 128, which already count slots.
        var index: Int { ams < 128 ? ams * 4 + slot : ams + slot }
    }

    var timelapse = true
    var bedLeveling = true
    var flowCali = false
    var vibrationCali = false
    var useAMS = false
    /// One entry per project filament; nil where the plate does not use it.
    var trays: [Tray?] = []
    /// Name the firmware uses, e.g. "textured_plate".
    var bedType = "auto"
    /// 0-based.
    var plateIndex = 0

    var amsMapping: [Int] { trays.map { $0.map { $0.index } ?? -1 } }
    var amsMapping2: [(ams: Int, slot: Int)] { trays.map { $0.map { ($0.ams, $0.slot) } ?? (255, 255) } }
}

/// Exports, uploads and starts one plate.
@Observable
@MainActor
final class PrintJob {
    enum Stage: Equatable { case idle, packing, uploading, starting, done, failed(String) }

    private(set) var stage = Stage.idle { didSet { if stage != oldValue { DebugLog.note("print", "\(stage)") } } }
    private(set) var progress = 0.0

    var isRunning: Bool { stage == .packing || stage == .uploading || stage == .starting }

    var text: String {
        switch stage {
        case .idle: ""
        case .packing: loc("正在生成打印文件")
        case .uploading: loc("正在上传 \(Int(progress * 100))%")
        case .starting: loc("等待打印机确认")
        case .done: loc("打印机已开始任务")
        case .failed(let reason): reason
        }
    }

    func send(_ document: SliceDocument, to printer: PrinterStore, name: String, options: PrintOptions) async {
        guard !isRunning else { return }
        guard printer.isLive else { stage = .failed(loc("打印机没有连接")); return }
        guard !printer.isJobActive else { stage = .failed(loc("打印机正在工作，请等当前任务结束")); return }
        if let reason = printer.mismatch(with: document.state.presets.printer) { stage = .failed(reason); return }
        stage = .packing
        progress = 0
        let file = Self.remoteName(name)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(file)
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            try await document.exportPrint(plate: options.plateIndex, to: url)
            let data = try Data(contentsOf: url)
            let md5 = Insecure.MD5.hash(data: data).map { String(format: "%02X", $0) }.joined()
            stage = .uploading
            let profile = printer.profile
            try await Task.detached(priority: .userInitiated) {
                let client = try FTPSClient(.init(host: profile.host, password: profile.accessCode))
                try client.upload(data: data, remotePath: "/\(file)") { value in Task { @MainActor in self.progress = value } }
            }.value
            stage = .starting
            switch await printer.startPrint(name: name, file: file, md5: md5, options: options) {
            case 0?: stage = .done
            case let code?: stage = .failed(loc("打印机拒绝了任务（\(code)）。请在打印机上确认已开启局域网模式和开发者模式"))
            case nil: stage = .failed(loc("文件已上传，但打印机没有回应"))
            }
        } catch {
            stage = .failed(error.localizedDescription)
        }
    }

    /// FTP on the printer is happiest with short names without spaces.
    private static func remoteName(_ name: String) -> String {
        let clean = name.map { $0.isLetter || $0.isNumber || "-_.()".contains($0) ? $0 : "_" }
        return String(clean.prefix(60)) + ".gcode.3mf"
    }
}
