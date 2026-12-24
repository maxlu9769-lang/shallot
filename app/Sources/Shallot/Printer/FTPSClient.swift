import Foundation
import Network

/// Minimal implicit-FTPS client for Bambu Lab printers (port 990).
///
/// Bambu Studio uploads the print file (`<name>.gcode.3mf`) to the printer's
/// FTP root and then starts the job over MQTT. The printer's certificate is
/// self-signed, so it cannot be verified; the access code is the credential.
///
/// The client is synchronous; call it from a background queue.
final class FTPSClient {
    struct Configuration {
        var host: String
        var port: UInt16 = 990
        var username: String = "bblp"
        var password: String
        var timeout: TimeInterval = 25
    }

    enum FTPSError: LocalizedError {
        case connect(String)
        case tls(String)
        case protocolError(String)
        case uploadFailed(String)

        var errorDescription: String? {
            switch self {
            case .connect(let s): return loc("FTP 连接失败：\(s)")
            case .tls(let s): return loc("FTP TLS 握手失败：\(s)")
            case .protocolError(let s): return loc("FTP 协议错误：\(s)")
            case .uploadFailed(let s): return loc("FTP 上传失败：\(s)")
            }
        }
    }

    private let config: Configuration
    private let queue = DispatchQueue(label: "shallot.ftps")
    private let control: NWConnection
    private var buffer = Data()
    private var replyWaiters: [DispatchSemaphore] = []

    init(_ config: Configuration) throws {
        self.config = config
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, _, complete in
            complete(true)   // self-signed certificate: access code is the credential
        }, queue)
        let params = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        control = NWConnection(host: NWEndpoint.Host(config.host),
                               port: NWEndpoint.Port(rawValue: config.port)!,
                               using: params)
    }

    // MARK: - Public API

    /// Uploads `data` as `remotePath` (e.g. `/cube.gcode.3mf`).
    func upload(data: Data, remotePath: String, progress: ((Double) -> Void)? = nil) throws {
        try open()
        defer { close() }
        try expect(220)
        try command("USER \(config.username)", expect: 331)
        try command("PASS \(config.password)", expect: 230)
        try command("TYPE I", expect: 200)
        try command("PBSZ 0", expect: 200)
        try command("PROT P", expect: 200)
        let dataPort = try passivePort()
        try command("STOR \(remotePath)", expect: 150)

        let dataConn = try openDataConnection(port: dataPort)
        try sendData(data, on: dataConn, progress: progress)
        dataConn.cancel()
        try expect(226)
        _ = try? command("QUIT", expect: 221)
    }

    // MARK: - Control channel

    private func open() throws {
        let ready = DispatchSemaphore(value: 0)
        control.stateUpdateHandler = { state in
            switch state {
            case .ready: ready.signal()
            case .failed(let error):
                self.lastError = error.localizedDescription
                ready.signal()
            case .waiting(let error):
                self.lastError = error.localizedDescription
                ready.signal()
            default: break
            }
        }
        control.start(queue: queue)
        if ready.wait(timeout: .now() + config.timeout) == .timedOut {
            throw FTPSError.connect(loc("连接 \(config.host):\(String(config.port)) 超时"))
        }
        if let error = lastError, control.state != .ready {
            throw FTPSError.connect(error)
        }
    }

    private var lastError: String?

    private func close() {
        control.cancel()
    }

    /// Sends one command line and checks the reply code.
    private func command(_ line: String, expect code: Int) throws {
        try writeLine(line)
        try expect(code)
    }

    private func writeLine(_ line: String) throws {
        let data = Data((line + "\r\n").utf8)
        let sem = DispatchSemaphore(value: 0)
        var failure: String?
        control.send(content: data, completion: .contentProcessed { error in
            if let error { failure = error.localizedDescription }
            sem.signal()
        })
        sem.wait()
        if let failure { throw FTPSError.protocolError(failure) }
    }

    /// Waits for the next complete reply (handles multi-line replies) and
    /// verifies its numeric code.
    private func expect(_ expected: Int) throws {
        while true {
            let line = try nextReplyLine()
            guard line.count >= 3, let code = Int(line.prefix(3)) else { continue }
            if line.count > 3, line[line.index(line.startIndex, offsetBy: 3)] == "-" {
                continue // multi-line reply header: wait for the terminating line
            }
            guard code == expected else {
                throw FTPSError.protocolError(loc("期望 \(expected)，收到 \(line)"))
            }
            return
        }
    }

    private func nextReplyLine() throws -> String {
        let deadline = Date().addingTimeInterval(config.timeout)
        while true {
            if let range = buffer.range(of: Data("\r\n".utf8)) {
                let lineData = buffer.subdata(in: buffer.startIndex..<range.lowerBound)
                buffer.removeSubrange(buffer.startIndex..<range.upperBound)
                if let line = String(data: lineData, encoding: .utf8) { return line }
                continue
            }
            if Date() > deadline { throw FTPSError.protocolError(loc("等待回应超时")) }
            try receiveChunk()
        }
    }

    private func receiveChunk() throws {
        let sem = DispatchSemaphore(value: 0)
        var failure: String?
        var chunk = Data()
        control.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, isComplete, error in
            if let data { chunk = data }
            if let error { failure = error.localizedDescription }
            if isComplete && chunk.isEmpty { failure = failure ?? loc("连接已关闭") }
            sem.signal()
        }
        sem.wait()
        if let failure { throw FTPSError.connect(failure) }
        buffer.append(chunk)
    }

    // MARK: - Passive data channel

    private func passivePort() throws -> UInt16 {
        try writeLine("PASV")
        let line = try nextReplyLine()
        guard line.hasPrefix("227") else { throw FTPSError.protocolError("PASV: \(line)") }
        guard let open = line.firstIndex(of: "("), let close = line.firstIndex(of: ")") else {
            throw FTPSError.protocolError(loc("PASV 解析失败: \(line)"))
        }
        let parts = line[line.index(after: open)..<close].split(separator: ",")
        guard parts.count == 6,
              let p1 = UInt16(parts[4]), let p2 = UInt16(parts[5]) else {
            throw FTPSError.protocolError(loc("PASV 地址解析失败: \(line)"))
        }
        return p1 * 256 + p2
    }

    private func openDataConnection(port: UInt16) throws -> NWConnection {
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, _, complete in
            complete(true)
        }, queue)
        let params = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        let conn = NWConnection(host: NWEndpoint.Host(config.host),
                                port: NWEndpoint.Port(rawValue: port)!,
                                using: params)
        let ready = DispatchSemaphore(value: 0)
        var failure: String?
        conn.stateUpdateHandler = { state in
            switch state {
            case .ready: ready.signal()
            case .failed(let error), .waiting(let error):
                failure = error.localizedDescription
                ready.signal()
            default: break
            }
        }
        conn.start(queue: queue)
        if ready.wait(timeout: .now() + config.timeout) == .timedOut {
            conn.cancel()
            throw FTPSError.tls(loc("数据连接超时"))
        }
        if let failure {
            conn.cancel()
            throw FTPSError.tls(failure)
        }
        return conn
    }

    private func sendData(_ data: Data, on conn: NWConnection, progress: ((Double) -> Void)?) throws {
        let chunkSize = 64 * 1024
        var offset = 0
        while offset < data.count {
            let end = min(offset + chunkSize, data.count)
            let chunk = data.subdata(in: offset..<end)
            let sem = DispatchSemaphore(value: 0)
            var failure: String?
            conn.send(content: chunk, completion: .contentProcessed { error in
                if let error { failure = error.localizedDescription }
                sem.signal()
            })
            sem.wait()
            if let failure { throw FTPSError.uploadFailed(failure) }
            offset = end
            progress?(Double(offset) / Double(data.count))
        }
        // half-close the data channel so the server sees EOF
        let sem = DispatchSemaphore(value: 0)
        conn.send(content: nil, contentContext: .defaultMessage, isComplete: true,
                  completion: .contentProcessed { _ in sem.signal() })
        sem.wait()
    }
}
