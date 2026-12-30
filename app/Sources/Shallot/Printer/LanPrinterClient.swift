import Foundation
import Network

/// One AMS slot as reported by the printer.
struct AmsSlot: Codable, Equatable, Identifiable {
    var unit: Int = 0      // AMS unit id (0 = AMS 1, 1 = AMS 2, ...)
    var id: Int
    var material: String
    var color: String
    var remaining: Int
    /// What is left on the spool, if the printer can tell: only for spools with a tag.
    var grams: Int?
    var active: Bool

    /// As on the printer's screen: A1...A4 on the first unit, B1...B4 on the second.
    var displayName: String {
        guard (0..<26).contains(unit), let letter = UnicodeScalar(65 + unit) else { return "\(unit)-\(id + 1)" } // single-slot units have ids from 128
        return "\(Character(letter))\(id + 1)"
    }
    /// Unique across all units, unlike `id`. Lists must use it instead of positions: the slots
    /// disappear when the connection ends, and SwiftUI may still ask for one of them once more.
    var key: String { "\(unit)-\(id)" }
    /// The printer also reports empty slots, without material and colour.
    var isEmpty: Bool { material.isEmpty && color.isEmpty }
    var remainingText: String {
        if let grams { return loc("约 \(grams) g") }
        return remaining < 0 ? "—" : "\(remaining)%"
    }

    /// Like `DevAmsTray::get_filament_remain_weight`: the printer's own number, or else a share
    /// of the full spool. Nothing or zero means that it does not know.
    static func grams(_ tray: [String: Any]) -> Int? {
        if let exact = tray["remain_g"] as? Int, exact >= 0 { return exact > 0 ? exact : nil }
        guard let full = (tray["tray_weight"] as? String).flatMap(Int.init), let percent = tray["remain"] as? Int else { return nil }
        let left = full * percent / 100
        return left > 0 ? left : nil
    }
    var materialText: String { isEmpty ? loc("空槽") : material }
    var trayLabel: String {
        loc("AMS \(unit + 1) · 槽 \(id + 1)")
    }
}

/// A snapshot of the printer's reported state (LAN MQTT `push_status`).
struct PrinterSnapshot: Codable, Equatable {
    var serial: String = ""
    var name: String = ""
    /// Model id as in the presets, e.g. "C12" for a P1S; empty while unknown.
    var model: String = ""
    /// Diameter of the installed nozzle in millimetres, e.g. "0.4".
    var nozzle: String = ""
    var online: Bool = false
    var state: String = ""          // gcode_state: IDLE / RUNNING / PAUSE / FINISH / FAILED ...
    var progress: Int = 0
    var layerCurrent: Int = 0
    var layerTotal: Int = 0
    var nozzleTemp: Double = 0
    var nozzleTarget: Double = 0
    var bedTemp: Double = 0
    var bedTarget: Double = 0
    var chamberTemp: Double = 0
    var fanSpeed: Int = 0
    var remainingMinutes: Int = 0
    var speedLevel: Int = 2
    var jobName: String = ""
    var ams: [AmsSlot] = []
    var printError: Int = 0
    var lightOn = false
    var updatedAt: Date = .distantPast
}

/// Model ids of the official presets.
enum PrinterModels {
    static let names = [
        "BL-P001": "X1 Carbon", "BL-P002": "X1", "C13": "X1E", "C11": "P1P", "C12": "P1S", "N7": "P2S", "N11": "P3C", "N1": "A1 mini", "N2S": "A1", "N9": "A2L",
        "O1D": "H2D", "O1E": "H2D Pro", "O1S": "H2S", "O1C2": "H2C", "N10": "H3C", "N6": "X2D",
    ]
}

/// Minimal MQTT 3.1.1 client for the Bambu Lab LAN protocol.
///
/// Bambu printers expose an MQTT-over-TLS broker on port 8883 with a
/// self-signed certificate. Credentials are the account `bblp` and the
/// printer's own access code (shown on the printer screen / stored by Bambu
/// Studio), and the serial number forms the topic prefix.
///
/// This intentionally implements only what the device page needs:
/// CONNECT, SUBSCRIBE, PUBLISH (QoS 0) and PINGREQ.
final class LanPrinterClient {
    enum ConnectionState: Equatable {
        case idle
        case connecting
        case connected
        case failed(String)
    }

    private let host: String
    private let port: UInt16
    private let serial: String
    private let accessCode: String
    private let queue = DispatchQueue(label: "lan-printer")

    private var connection: NWConnection?
    private var buffer = Data()
    private var pingTimer: DispatchSourceTimer?
    private var state: ConnectionState = .idle

    private(set) var snapshot = PrinterSnapshot()
    private var hasStatus = false
    /// The setting "estimate remaining capacity".
    private var measuresFilament = true

    var onState: ((ConnectionState) -> Void)?
    var onSnapshot: ((PrinterSnapshot) -> Void)?

    init(host: String, port: UInt16 = 8883, serial: String, accessCode: String) {
        self.host = host
        self.port = port
        self.serial = serial
        self.accessCode = accessCode
        self.snapshot.serial = serial
    }

    static let wrongCode = loc("访问码不正确")
    private var lastReceived = Date()

    // MARK: - Lifecycle

    func start() {
        guard connection == nil else { return }
        setState(.connecting)

        let tls = NWProtocolTLS.Options()
        // The printer's certificate is self-signed by Bambu's own CA; pinning it
        // would break on firmware updates, so accept the peer certificate.
        sec_protocol_options_set_verify_block(
            tls.securityProtocolOptions,
            { _, _, complete in complete(true) },
            queue)

        let params = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        let conn = NWConnection(host: NWEndpoint.Host(host),
                                port: NWEndpoint.Port(rawValue: port)!,
                                using: params)
        connection = conn
        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.queue.async {
                    self.buffer.removeAll()
                    self.lastReceived = Date()
                    self.sendConnect()
                    self.sendSubscribe()
                    self.requestVersion()
                    self.requestPushAll()
                    self.startPing()
                }
            case .failed(let error):
                self.setState(.failed(Self.reason(error)))
                self.stop()
            case .waiting(let error):
                self.setState(.failed(Self.reason(error)))
            case .cancelled:
                break
            default:
                break
            }
        }
        conn.start(queue: queue)
        receive()
    }

    func stop() {
        pingTimer?.cancel()
        pingTimer = nil
        connection?.cancel()
        connection = nil
        buffer.removeAll()
        snapshot.online = false
    }

    // MARK: - Commands

    /// Requests a full status push (`pushall`).
    func requestPushAll() {
        publish(topic: "device/\(serial)/request",
                json: ["pushing": ["sequence_id": "1", "command": "pushall"]])
    }

    /// Asks which modules the printer has; the main ones name its model.
    private func requestVersion() {
        publish(topic: "device/\(serial)/request", json: ["info": ["sequence_id": "2", "command": "get_version"]])
    }

    /// Sends a raw Bambu `print` command, e.g. `pause`, `resume`, `stop`.
    func send(printCommand: String, params: [String: Any] = [:], sequence: Int = 100) {
        var body: [String: Any] = params
        body["sequence_id"] = "\(sequence)"
        body["command"] = printCommand
        publish(topic: "device/\(serial)/request", json: ["print": body])
    }

    /// Sends one or more G-code lines through the printer's MQTT `gcode_line`
    /// command (adds the trailing newline the firmware expects).
    func sendGcode(_ lines: String, sequence: Int = 300) {
        var text = lines
        if !text.hasSuffix("\n") { text += "\n" }
        publish(topic: "device/\(serial)/request",
                json: ["print": ["sequence_id": "\(sequence)",
                                 "command": "gcode_line",
                                 "param": text]])
    }

    /// Chamber light / other `system` commands.
    func sendSystem(command: String, params: [String: Any] = [:], sequence: Int = 400) {
        var body: [String: Any] = params
        body["sequence_id"] = "\(sequence)"
        body["command"] = command
        publish(topic: "device/\(serial)/request", json: ["system": body])
    }

    /// AMS load / unload (`ams_change_filament`): `load=true` feeds the given
    /// tray to the nozzle, `load=false` retracts (`target/slot = 255`).
    func amsChangeFilament(load: Bool, amsId: Int, slotId: Int,
                           oldTemp: Int = 220, newTemp: Int = 220) {
        let tray = amsId < 16 ? amsId * 4 + slotId : 0 // single-slot units go by their id
        var body: [String: Any] = [
            "sequence_id": "\(Int(Date().timeIntervalSince1970))",
            "command": "ams_change_filament",
            "curr_temp": oldTemp,
            "tar_temp": newTemp,
            "ams_id": amsId
        ]
        if load {
            body["target"] = tray == 0 ? amsId : tray
            body["slot_id"] = slotId
        } else {
            body["target"] = 255
            body["slot_id"] = 255
        }
        publish(topic: "device/\(serial)/request", json: ["print": body])
    }

    /// The message that starts an uploaded file.
    nonisolated static func projectFilePayload(sequence: String,
                                               projectName: String,
                                               fileName: String,
                                               md5: String,
                                               options: PrintOptions,
                                               plateIndex: Int) -> [String: Any] {
        var amsMapping: [Any] = options.useAMS ? options.amsMapping : []
        var mapping2: [[String: Any]] = []
        if options.useAMS {
            mapping2 = options.amsMapping2.map { ["ams_id": $0.ams, "slot_id": $0.slot] }
            while amsMapping.count < 8 { amsMapping.append(-1) }
            while mapping2.count < 8 { mapping2.append(["ams_id": 255, "slot_id": 255]) }
        }
        return [
            "sequence_id": sequence,
            "command": "project_file",
            "param": "Metadata/plate_\(plateIndex + 1).gcode",
            "url": "ftp:///\(fileName)",
            "file": fileName,
            "subtask_name": projectName,
            "profile_id": "0",
            "project_id": "0",
            "task_id": "0",
            "subtask_id": "0",
            "md5": md5.uppercased(),
            "bed_type": options.bedType,
            "bed_leveling": options.bedLeveling,
            "auto_bed_leveling": options.bedLeveling ? 1 : 0,
            "nozzle_offset_cali": 0,
            "flow_cali": options.flowCali,
            "vibration_cali": options.vibrationCali,
            "layer_inspect": false,
            "timelapse": options.timelapse,
            "use_ams": options.useAMS,
            "ams_mapping": amsMapping,
            "ams_mapping2": mapping2,
            "cfg": "0",
            "extrude_cali_flag": options.flowCali ? 1 : 0,
        ]
    }

    /// Starts a print job that was just uploaded over FTPS.
    func publishProjectFile(projectName: String,
                            fileName: String,
                            md5: String,
                            options: PrintOptions,
                            plateIndex: Int = 0) {
        let sequence = nextSequence()
        let body = Self.projectFilePayload(sequence: sequence,
                                           projectName: projectName,
                                           fileName: fileName,
                                           md5: md5,
                                           options: options,
                                           plateIndex: plateIndex)
        publish(topic: "device/\(serial)/request", json: ["print": body])
    }

    // MARK: - MQTT packets

    /// The broker drops an older connection with the same id, so two iPads (or an iPad
    /// and a simulator) must not share one.
    private static let clientID = "shallot-" + UUID().uuidString.prefix(8).lowercased()

    private func sendConnect() {
        var payload = Data()
        payload.append(mqttString("MQTT"))          // protocol name
        payload.append(4)                            // protocol level
        payload.append(0xC2)                         // clean session + user + pass
        payload.append(contentsOf: [0x00, 60])       // keep alive 60s
        payload.append(mqttString(Self.clientID))    // client id
        payload.append(mqttString("bblp"))           // username
        payload.append(mqttString(accessCode))       // password
        send(packet: mqttPacket(type: 0x10, body: payload))
    }

    private func sendSubscribe() {
        var body = Data([0x00, 0x01])                 // packet identifier
        body.append(mqttString("device/\(serial)/report"))
        body.append(0)                                // requested QoS 0
        send(packet: mqttPacket(type: 0x82, body: body))
    }

    private func publish(topic: String, json: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: json) else { return }
        var body = mqttString(topic)
        body.append(data)
        send(packet: mqttPacket(type: 0x30, body: body))
    }

    private func startPing() {
        pingTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 30, repeating: 30)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            // Every ping is answered; silence means that the other side is gone.
            if Date().timeIntervalSince(self.lastReceived) > 75 {
                self.setState(.failed(loc("连接中断")))
                self.stop()
                return
            }
            self.send(packet: Data([0xC0, 0x00]))
        }
        timer.resume()
        pingTimer = timer
    }

    private func mqttString(_ s: String) -> Data {
        var data = Data([UInt8((s.utf8.count >> 8) & 0xFF), UInt8(s.utf8.count & 0xFF)])
        data.append(contentsOf: Array(s.utf8))
        return data
    }

    private func mqttPacket(type: UInt8, body: Data) -> Data {
        var packet = Data([type])
        var length = body.count
        repeat {
            var byte = UInt8(length % 128)
            length /= 128
            if length > 0 { byte |= 0x80 }
            packet.append(byte)
        } while length > 0
        packet.append(body)
        return packet
    }

    private func send(packet: Data) {
        connection?.send(content: packet, completion: .contentProcessed { _ in })
    }

    // MARK: - Receiving

    private func receive() {
        guard let connection else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) {
            [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.lastReceived = Date()
                self.buffer.append(data)
                self.drainPackets()
            }
            // After `stop` the pending read reports an error of its own; that is no news.
            guard self.connection != nil else { return }
            if let error {
                self.setState(.failed(Self.reason(error)))
                self.stop()
                return
            }
            guard !isComplete else {
                self.setState(.failed(loc("打印机断开了连接")))
                self.stop()
                return
            }
            self.receive()
        }
    }

    /// Parses as many complete MQTT packets as the buffer holds.
    private func drainPackets() {
        while buffer.count >= 2 {
            guard let (type, bodyStart, remaining) = readFixedHeader(buffer) else { return }
            let totalLength = bodyStart + remaining
            guard buffer.count >= totalLength else { return }

            let body = buffer.subdata(in: bodyStart..<totalLength)
            buffer.removeSubrange(0..<totalLength)

            switch type {
            case 0x20: // CONNACK: the second byte says whether the login was accepted
                if body.count >= 2, body[body.startIndex + 1] != 0 {
                    setState(.failed(Self.wrongCode))
                    stop()
                    return
                }
                setState(.connected)
            case 0x30, 0x32: // PUBLISH
                handlePublish(packetType: type, body: body)
            case 0x90, 0xD0, 0xE0:
                break // SUBACK / PINGRESP / DISCONNECT
            default:
                break
            }
        }
    }

    /// Returns (type, byte index where the body starts, remaining length).
    private func readFixedHeader(_ data: Data) -> (UInt8, Int, Int)? {
        guard !data.isEmpty else { return nil }
        let type = data[0] & 0xF0
        var multiplier = 1
        var value = 0
        var index = 1
        while index < data.count {
            let byte = data[index]
            value += Int(byte & 0x7F) * multiplier
            multiplier *= 128
            index += 1
            if byte & 0x80 == 0 {
                return (type, index, value)
            }
            if index > 4 { return nil }
        }
        return nil
    }

    private func handlePublish(packetType: UInt8, body: Data) {
        var index = 0
        let qos = (packetType >> 1) & 0x03
        guard body.count >= 2 else { return }
        let topicLength = Int(body[0]) << 8 | Int(body[1])
        index = 2
        guard body.count >= index + topicLength else { return }
        let topic = String(decoding: body[index..<index + topicLength], as: UTF8.self)
        index += topicLength
        if qos > 0 { index += 2 } // packet id
        guard body.count >= index else { return }
        let payload = body.subdata(in: index..<body.count)
        _ = topic
        handleReport(payload)
    }

    /// Counts up with every command, starting where the desktop program does.
    private var sequenceCounter = 20001
    private func nextSequence() -> String {
        sequenceCounter += 1
        return String(sequenceCounter)
    }

    /// The printer's answer to a print command: sequence id and error code.
    var onProjectFileAck: ((String, Int) -> Void)?

    private func handleReport(_ data: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }

        if let info = object["info"] as? [String: Any] {
            // "ota" and the main board carry the model id; sub-boards only the family.
            let modules = info["module"] as? [[String: Any]] ?? []
            if let id = modules.compactMap({ $0["project_name"] as? String }).first(where: { PrinterModels.names[$0] != nil }) { snapshot.model = id }
            snapshot.online = true
            snapshot.updatedAt = Date()
            if hasStatus { onSnapshot?(snapshot) }
        }

        guard let print = object["print"] as? [String: Any] else { return }
        snapshot.online = true
        snapshot.updatedAt = Date()
        snapshot.state = print["gcode_state"] as? String ?? snapshot.state
        // Changes can arrive before the first complete report. Until then the last known
        // state stays on the screen, instead of a printer without filaments.
        if print["gcode_state"] != nil { hasStatus = true }
        if let error = print["print_error"] as? Int {
            snapshot.printError = error
        } else if let errorString = print["print_error"] as? String, let error = Int(errorString) {
            snapshot.printError = error
        } else if let error = print["mc_err"] as? Int {
            snapshot.printError = error
        } else if let errorString = print["mc_print_error_code"] as? String, let error = Int(errorString) {
            snapshot.printError = error
        }
        if (print["command"] as? String) == "project_file" {
            let seq = print["sequence_id"] as? String ?? ""
            let err = print["err_code"] as? Int
                ?? (print["err_code"] as? String).flatMap(Int.init) ?? 0
            onProjectFileAck?(seq, err)
        }
        snapshot.jobName = print["subtask_name"] as? String ?? snapshot.jobName
        snapshot.progress = Int(print["mc_percent"] as? Int ?? snapshot.progress)
        let remaining = (print["mc_remaining_time"] as? Int) ?? Int(print["mc_remaining_time"] as? Double ?? Double(snapshot.remainingMinutes))
        snapshot.remainingMinutes = remaining

        if let nozzle = print["nozzle_diameter"] as? String { snapshot.nozzle = nozzle }
        else if let nozzle = print["nozzle_diameter"] as? Double { snapshot.nozzle = String(nozzle) }
        snapshot.nozzleTemp = print["nozzle_temper"] as? Double ?? snapshot.nozzleTemp
        snapshot.nozzleTarget = print["nozzle_target_temper"] as? Double ?? snapshot.nozzleTarget
        snapshot.bedTemp = print["bed_temper"] as? Double ?? snapshot.bedTemp
        snapshot.bedTarget = print["bed_target_temper"] as? Double ?? snapshot.bedTarget
        snapshot.chamberTemp = print["chamber_temper"] as? Double ?? snapshot.chamberTemp
        // The firmware reports the fan in steps of 0...15.
        if let gear = (print["cooling_fan_speed"] as? String).flatMap(Double.init) { snapshot.fanSpeed = Int((gear / 15 * 10).rounded()) * 10 }
        snapshot.speedLevel = print["spd_lvl"] as? Int ?? snapshot.speedLevel
        if let lights = print["lights_report"] as? [[String: Any]],
           let chamber = lights.first(where: { $0["node"] as? String == "chamber_light" }) { snapshot.lightOn = chamber["mode"] as? String == "on" }

        if let layerNum = print["layer_num"] as? Int {
            snapshot.layerCurrent = layerNum
        }
        if let total = print["total_layer_num"] as? Int {
            snapshot.layerTotal = total
        }

        // Without this setting of the printer the numbers are old ones.
        if let flags = print["home_flag"] as? Int { measuresFilament = flags >> 7 & 1 == 1 }
        if let flag = (print["ams"] as? [String: Any])?["calibrate_remain_flag"] as? Bool { measuresFilament = flag }
        if let flags = (print["cfg"] as? String).flatMap({ UInt64($0, radix: 16) }) { measuresFilament = flags >> 17 & 1 == 1 }

        if let amsRoot = print["ams"] as? [String: Any],
           let units = amsRoot["ams"] as? [[String: Any]] {
            var slots: [AmsSlot] = []
            for unit in units {
                let unitId = Int(unit["id"] as? String ?? "0") ?? 0
                guard let trays = unit["tray"] as? [[String: Any]] else { continue }
                for tray in trays {
                    guard let trayId = tray["id"] as? String else { continue }
                    slots.append(AmsSlot(
                        unit: unitId,
                        id: Int(trayId) ?? 0,
                        material: tray["tray_type"] as? String ?? "",
                        color: tray["tray_color"] as? String ?? "",
                        remaining: measuresFilament ? tray["remain"] as? Int ?? -1 : -1,
                        grams: measuresFilament ? AmsSlot.grams(tray) : nil,
                        active: (tray["tray_id"] as? Int ?? -1) >= 0))
                }
            }
            if !slots.isEmpty { snapshot.ams = slots }
        }
        if hasStatus { onSnapshot?(snapshot) }
    }

    private static func reason(_ error: NWError) -> String {
        switch error {
        case .dns: loc("找不到这个地址，请检查 IP 地址")
        case .posix(.ECONNREFUSED): loc("这个地址上没有打印机，请检查 IP 地址")
        case .posix(.ETIMEDOUT), .posix(.EHOSTUNREACH), .posix(.EHOSTDOWN), .posix(.ENETUNREACH), .posix(.ENETDOWN):
            loc("打印机没有回应，请确认它已开机，并且和 iPad 在同一个网络")
        default: error.localizedDescription
        }
    }

    private func setState(_ newState: ConnectionState) {
        state = newState
        DispatchQueue.main.async { [weak self] in
            self?.onState?(newState)
        }
    }
}
