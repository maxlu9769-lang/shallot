import Foundation
import Observation
import Security

/// How to reach one printer on the local network. The access code is a
/// password: it is kept apart from the rest, see `Secrets`, and never in the source.
struct PrinterProfile: Equatable, Codable {
    var name = ""
    var host = ""
    var serial = ""
    var accessCode = ""

    private enum CodingKeys: String, CodingKey { case name, host, serial }
    private static let key = "printer_profile_v2"

    var isConfigured: Bool { !host.isEmpty && !serial.isEmpty && !accessCode.isEmpty }
    var displayName: String { name.isEmpty ? loc("Bambu Lab 打印机") : name }

    static func load() -> PrinterProfile {
        guard let data = UserDefaults.standard.data(forKey: key), var profile = try? JSONDecoder().decode(PrinterProfile.self, from: data) else { return PrinterProfile() }
        profile.accessCode = Secrets.read(profile.serial) ?? ""
        return profile
    }

    func save() {
        UserDefaults.standard.set(try? JSONEncoder().encode(self), forKey: Self.key)
        Secrets.write(accessCode, account: serial)
    }
}

/// Keeps access codes in the keychain. Without the matching entitlement, which some
/// signing tools drop, the keychain refuses every write; then a protected file in the
/// app's private folder takes over, so that the printer is not forgotten at each start.
private enum Secrets {
    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "printer-access-code", kSecAttrAccount as String: account]
    }

    private static func file(_ account: String) -> URL {
        URL.applicationSupportDirectory.appendingPathComponent("printer-\(account.filter { $0.isLetter || $0.isNumber })")
    }

    static func read(_ account: String) -> String? {
        var item: CFTypeRef?
        let query = query(account).merging([kSecReturnData as String: true]) { $1 }
        if SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data { return String(decoding: data, as: UTF8.self) }
        return (try? Data(contentsOf: file(account))).map { String(decoding: $0, as: UTF8.self) }
    }

    static func write(_ value: String, account: String) {
        delete(account)
        guard !value.isEmpty else { return }
        let data = Data(value.utf8)
        let status = SecItemAdd(query(account).merging([kSecValueData as String: data]) { $1 } as CFDictionary, nil)
        guard status != errSecSuccess else { return }
        NSLog("Keychain unavailable (%d), using a protected file", Int(status))
        try? FileManager.default.createDirectory(at: .applicationSupportDirectory, withIntermediateDirectories: true)
        var url = file(account)
        try? data.write(to: url, options: [.atomic, .completeFileProtection])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    static func delete(_ account: String) {
        SecItemDelete(query(account) as CFDictionary)
        try? FileManager.default.removeItem(at: file(account))
    }
}

/// The LAN connection to the printer and its last reported state.
@Observable
@MainActor
final class PrinterStore {
    private(set) var profile = PrinterProfile.load()
    private(set) var link = LanPrinterClient.ConnectionState.idle
    private(set) var snapshot = PrinterSnapshot()
    /// Problem with the last command, shown on the device page.
    private(set) var message: String?

    @ObservationIgnored private var client: LanPrinterClient?
    /// Whether the connection is to be kept up; false after the user disconnected.
    @ObservationIgnored private var keepsConnected = false
    @ObservationIgnored private var retry: Task<Void, Never>?
    @ObservationIgnored private var attempts = 0
    @ObservationIgnored private var leftAt: Date?
    @ObservationIgnored private var acknowledgement: CheckedContinuation<Int?, Never>?

    var isLive: Bool { link == .connected }

    /// The name given by the user, or else the model the printer reports.
    var displayName: String {
        if profile.name.isEmpty, let model = PrinterModels.names[snapshot.model] { return "Bambu Lab \(model)" }
        return profile.displayName
    }

    var linkText: String {
        switch link {
        case .idle: profile.isConfigured ? loc("未连接") : loc("还没有添加打印机")
        case .connecting: attempts > 0 ? loc("正在重新连接…") : loc("正在连接…")
        case .connected: loc("已连接")
        case .failed(let reason): loc("连接失败：\(reason)")
        }
    }

    var stateText: String {
        guard isLive else { return linkText }
        return switch snapshot.state {
        case "RUNNING": loc("打印中")
        case "PAUSE": loc("已暂停")
        case "FINISH": loc("已完成")
        case "FAILED": loc("已失败")
        case "PREPARE", "SLICING": loc("准备中")
        default: loc("空闲")
        }
    }

    /// Pause and stop make sense only while a job runs.
    var isJobActive: Bool { isLive && ["RUNNING", "PAUSE", "PREPARE", "SLICING"].contains(snapshot.state) }
    var isPaused: Bool { isLive && snapshot.state == "PAUSE" }
    var errorText: String? { isLive && snapshot.printError != 0 ? Self.errorText(for: snapshot.printError) : nil }

    /// Texts for the printer's `print_error` codes, after the tables in resources/hms of Bambu Studio.
    static func errorText(for code: Int) -> String {
        switch code {
        // 0x0300xxxx · 任务类
        case 0x03004000: return loc("Z 轴回零失败，任务已停止")
        case 0x03004006: return loc("喷嘴堵塞")
        case 0x03004008: return loc("AMS 换料失败，请检查耗材路径")
        case 0x0300400B: return loc("打印机内部通信异常")
        case 0x0300400C: return loc("任务已被取消")
        case 0x03004010: return loc("喷嘴偏移校准失败")
        case 0x03004011: return loc("流量动态校准失败")
        case 0x03004057: return loc("Z 步进丢失，任务已停止")
        // 0x0300xxxx · 暂停/检测类
        case 0x03008000: return loc("打印被暂停（原因未知），可点击继续")
        case 0x03008001: return loc("打印已被用户暂停")
        case 0x03008003: return loc("AI 检测到打印缺陷（炒面），请检查模型后继续")
        case 0x03008005: return loc("工具头前盖脱落，请装回前盖后点击继续")
        case 0x0300800A: return loc("AI 检测到耗材堆积（pile-up）")
        case 0x0300800B: return loc("切刀卡住")
        case 0x0300800C: return loc("检测到跳步，已自动恢复，请继续并检查层移")
        case 0x0300800D: return loc("挤出机不出料，请检查喷嘴/耗材")
        case 0x0300800E: return loc("打印文件不可用")
        case 0x03008013: return loc("文件内 pause 指令触发暂停")
        case 0x03008015: return loc("外挂耗材用尽")
        case 0x03008017: return loc("热床检出异物，请清理后继续")
        case 0x03008019: return loc("未检测到打印板，请放好打印板")
        case 0x03008021: return loc("喷嘴未安装或安装不到位，请检查喷嘴")
        // 0x0500xxxx · 文件/网络/检测类
        case 0x0500403F: return loc("下载打印任务失败（检查网络 / md5 是否匹配）")
        case 0x05004037: return loc("切片文件与机型不匹配")
        case 0x05004038: return loc("喷嘴直径不匹配")
        case 0x05004046: return loc("3MF 文件无效，打印已停止")
        case 0x05004070: return loc("安装了激光/切割模块，无法开始 3D 打印")
        case 0x05008013: return loc("打印文件不可用，请检查存储介质")
        case 0x05008040: return loc("工具头前盖未安装到位，移动工具头可能损坏打印机")
        case 0x05008051: return loc("检测到的打印板与 G-code 不一致")
        case 0x05008061: return loc("未检测到打印板")
        case 0x0500806E: return loc("热床检出异物")
        case 0x05008089: return loc("异物检测触发暂停")
        case 0x05008099: return loc("AI 检测疑似层移/塌陷")
        default: return loc("打印机报告错误 \(String(format: "0x%08X", code))")
        }
    }

    /// Why G-code made for these presets must not run on this printer. Moves and
    /// temperatures differ between models, so this is never only a warning.
    func mismatch(with sliced: PresetsState.Printer) -> String? {
        guard isLive else { return nil }
        if let actual = PrinterModels.names[snapshot.model], !sliced.modelID.isEmpty, sliced.modelID != snapshot.model {
            return loc("切片用的是 \(sliced.model)，连接的是 \(actual)。请换成对应的打印机预设后重新切片")
        }
        if let actual = Double(snapshot.nozzle), let wanted = Double(sliced.nozzle), abs(actual - wanted) > 0.01 {
            return loc("切片用的是 \(sliced.nozzle) mm 喷嘴，打印机上装的是 \(snapshot.nozzle) mm")
        }
        return nil
    }

    // MARK: - Connection

    func connectIfConfigured() { if profile.isConfigured, link == .idle { connect() } }

    /// Connects and stays connected: a lost connection is restored by itself.
    func connect() {
        guard profile.isConfigured else { return }
        keepsConnected = true
        attempts = 0
        open()
    }

    private func open() {
        retry?.cancel()
        client?.stop()
        let client = LanPrinterClient(host: profile.host, serial: profile.serial, accessCode: profile.accessCode)
        client.onState = { [weak self, weak client] state in
            Task { @MainActor in
                guard let self, self.client === client else { return }
                if self.link != state { DebugLog.note("printer", "\(state)") }
                self.link = state
                self.linkChanged()
            }
        }
        client.onSnapshot = { [weak self, weak client] snapshot in
            Task { @MainActor in
                guard let self, self.client === client else { return }
                self.noteChanges(from: self.snapshot, to: snapshot)
                self.snapshot = snapshot
            }
        }
        client.onProjectFileAck = { [weak self] _, code in
            Task { @MainActor in self?.finishAcknowledgement(code) }
        }
        self.client = client
        client.start()
    }

    private func noteChanges(from old: PrinterSnapshot, to new: PrinterSnapshot) {
        if old.state != new.state { DebugLog.note("printer", "state \(new.state)") }
        if old.printError != new.printError { DebugLog.note("printer", "error " + String(format: "0x%08X", new.printError)) }
        if old.model != new.model || old.nozzle != new.nozzle { DebugLog.note("printer", "model \(new.model), nozzle \(new.nozzle)") }
        if old.ams.count != new.ams.count { DebugLog.note("printer", "\(new.ams.count) AMS slots") }
    }

    private func linkChanged() {
        switch link {
        case .connected:
            attempts = 0
            retry?.cancel()
        // A wrong code stays wrong; asking again would only lock the printer out.
        case .failed(let reason) where keepsConnected && reason != LanPrinterClient.wrongCode:
            let delay = min(30, 2 << min(attempts, 4)) // 2, 4, 8, 16, then every 30 s
            attempts += 1
            retry?.cancel()
            retry = Task { [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, let self, self.keepsConnected, !self.isLive else { return }
                self.open()
            }
        default: break
        }
    }

    // iPadOS freezes an app in the background and its connections die unnoticed.

    func appLeft() {
        leftAt = Date()
        retry?.cancel()
    }

    func appReturned() {
        defer { leftAt = nil }
        guard keepsConnected else { return }
        let away = leftAt.map { Date().timeIntervalSince($0) } ?? 0
        guard !isLive || away > 5 else { return }
        attempts = 0
        open()
    }

    /// Gives a connection that is being restored a moment to come back.
    private func waitUntilLive() async {
        for _ in 0..<40 where !isLive && keepsConnected { try? await Task.sleep(for: .milliseconds(250)) }
    }

    func disconnect() {
        keepsConnected = false
        retry?.cancel()
        attempts = 0
        client?.stop()
        client = nil
        link = .idle
        snapshot = PrinterSnapshot()
    }

    func update(_ profile: PrinterProfile) {
        var profile = profile
        // Pasted text often brings a space or a line break along.
        for path in [\PrinterProfile.host, \.serial, \.accessCode] { profile[keyPath: path] = profile[keyPath: path].trimmingCharacters(in: .whitespacesAndNewlines) }
        if profile.serial != self.profile.serial { Secrets.delete(self.profile.serial) }
        self.profile = profile
        DebugLog.shared.hide(profile)
        profile.save()
        connect()
    }

    func forget() {
        disconnect()
        Secrets.delete(profile.serial)
        PrinterProfile().save()
        profile = PrinterProfile()
    }

    // MARK: - Print job

    /// Starts an uploaded file and waits for the printer's answer.
    /// Returns its error code, or nil when it stays silent.
    func startPrint(name: String, file: String, md5: String, options: PrintOptions) async -> Int? {
        await waitUntilLive()
        guard let client, isLive else { return nil }
        finishAcknowledgement(nil)
        return await withCheckedContinuation { continuation in
            acknowledgement = continuation // before sending: the answer may be quick
            client.publishProjectFile(projectName: name, fileName: file, md5: md5, options: options, plateIndex: options.plateIndex)
            Task {
                try? await Task.sleep(for: .seconds(15))
                finishAcknowledgement(nil)
            }
        }
    }

    private func finishAcknowledgement(_ code: Int?) {
        acknowledgement?.resume(returning: code)
        acknowledgement = nil
    }

    // MARK: - Controls

    func pause() { client?.send(printCommand: "pause") }
    func resume() { client?.send(printCommand: "resume") }
    func stopJob() { client?.send(printCommand: "stop") }

    func setNozzle(_ celsius: Int) { client?.sendGcode("M104 S\(min(300, max(0, celsius)))") }
    func setBed(_ celsius: Int) { client?.sendGcode("M140 S\(min(110, max(0, celsius)))") }
    func setFan(_ percent: Int) { client?.sendGcode("M106 P1 S\(Int((Double(percent) * 2.55).rounded()))") }
    func setSpeed(_ level: Int) { client?.send(printCommand: "print_speed", params: ["param": "\(level)"]) }

    /// Moving the head while a job runs would ruin the print.
    var canMove: Bool { isLive && !isJobActive }
    func home() { if canMove { client?.sendGcode("G28") } }
    func jog(_ axis: String, _ millimetres: Double) {
        guard canMove else { return }
        client?.sendGcode("M211 S \nM211 X1 Y1 Z1\nM1002 push_ref_mode\nG91\nG1 \(axis)\(millimetres) F\(axis == "Z" ? 900 : 3000)\nM1002 pop_ref_mode\nM211 R")
    }

    func setLight(_ on: Bool) {
        client?.sendSystem(command: "ledctrl", params: ["led_node": "chamber_light", "led_mode": on ? "on" : "off", "led_on_time": 500, "led_off_time": 500, "loop_times": 0, "interval_time": 0])
    }

    func changeFilament(load: Bool, tray: AmsSlot) {
        guard canMove else { message = loc("打印时不能换料"); return }
        let temperature = Int(snapshot.nozzleTarget > 0 ? snapshot.nozzleTarget : 220)
        client?.amsChangeFilament(load: load, amsId: tray.unit, slotId: tray.id, oldTemp: temperature, newTemp: temperature)
        message = nil
    }
}
