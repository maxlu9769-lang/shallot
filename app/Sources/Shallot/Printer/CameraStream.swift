import Foundation
import UIKit
import Observation

/// Chamber camera for A1 / P1 / P1S printers.
///
/// The printer exposes an implicit-TLS service on TCP :6000. After the TLS
/// handshake the client sends an 80-byte auth payload, then the printer
/// streams repeating frames: 16-byte little-endian header (payload length at
/// offset 0) followed by a JPEG payload.
///
/// Note: the firmware allows a single camera connection at a time, so the
/// stream must be stopped before another client (Bambu Studio) connects.
@Observable
@MainActor
final class CameraStream: NSObject, URLSessionStreamDelegate {
    private(set) var frame: UIImage?
    private(set) var isRunning = false
    private(set) var message: String?

    @ObservationIgnored private var session: URLSession?
    @ObservationIgnored private var task: URLSessionStreamTask?
    @ObservationIgnored private var reading = false
    @ObservationIgnored private var generation = 0

    
    func start(_ profile: PrinterProfile) {
        guard !isRunning else { return }
        guard profile.isConfigured else {
            message = loc("请先在设备页连接打印机")
            return
        }
        generation += 1
        let gen = generation
        isRunning = true
        message = loc("正在连接摄像头…")

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        self.session = session
        let task = session.streamTask(withHostName: profile.host, port: 6000)
        self.task = task
        task.resume()
        task.startSecureConnection()

        Task { [weak self] in
            await self?.run(gen: gen, task: task,
                            accessCode: profile.accessCode)
        }
    }

    func stop() {
        generation += 1
        reading = false
        task?.cancel()
        session?.invalidateAndCancel()
        task = nil
        session = nil
        isRunning = false
        message = nil
        frame = nil
    }

    private func run(gen: Int, task: URLSessionStreamTask, accessCode: String) async {
        // Give the TLS handshake a moment before the first write.
        try? await Task.sleep(nanoseconds: 600_000_000)
        guard gen == generation else { return }

        let auth = Self.authPayload(accessCode: accessCode)
        task.write(auth, timeout: 10) { [weak self] error in
            if let error {
                Task { @MainActor in
                    self?.message = loc("鉴权失败：\(error.localizedDescription)")
                    self?.stop()
                }
            }
        }
        reading = true

        while reading, gen == generation {
            do {
                let header = try await task.readData(minLength: 16, maxLength: 16, timeout: 15)
                guard header.count == 16, gen == generation else { break }
                let size = Int(header.withUnsafeBytes { $0.load(as: UInt32.self) })
                guard size > 100, size < 10_000_000 else {
                    message = loc("帧长度异常：\(size)")
                    break
                }
                let jpeg = try await task.readData(minLength: size, maxLength: size, timeout: 15)
                guard jpeg.count == size, gen == generation else { break }
                if let image = UIImage(data: jpeg) {
                    frame = image
                    message = nil
                }
            } catch {
                if gen == generation {
                    message = loc("摄像头连接断开：\(error.localizedDescription)")
                }
                break
            }
        }
        if gen == generation {
            isRunning = false
        }
    }

    /// 80-byte chamber auth: magic 0x40 | command 0x3000 | 8 bytes padding |
    /// user "bblp" (32 bytes) | access code (32 bytes).
    static func authPayload(accessCode: String) -> Data {
        var data = Data()
        data.append(contentsOf: [0x40, 0x00, 0x00, 0x00])   // magic
        data.append(contentsOf: [0x00, 0x30, 0x00, 0x00])   // command 0x3000
        data.append(Data(repeating: 0, count: 8))           // padding
        data.append(Self.padded("bblp", to: 32))
        data.append(Self.padded(accessCode, to: 32))
        return data
    }

    private static func padded(_ text: String, to length: Int) -> Data {
        var bytes = Array(text.utf8.prefix(length))
        while bytes.count < length { bytes.append(0) }
        return Data(bytes)
    }

    // MARK: - URLSessionStreamDelegate

    nonisolated func urlSession(_ session: URLSession,
                                task: URLSessionTask,
                                didReceive challenge: URLAuthenticationChallenge,
                                completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        // The printer presents a self-signed certificate (CN = serial).
        if let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }
}

private extension URLSessionStreamTask {
    func readData(minLength: Int, maxLength: Int, timeout: TimeInterval) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            readData(ofMinLength: minLength, maxLength: maxLength, timeout: timeout) { data, _, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: data ?? Data())
                }
            }
        }
    }
}
