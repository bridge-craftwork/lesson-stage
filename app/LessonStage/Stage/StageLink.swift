import Foundation
import Observation
import os

/// The connection to a class session's stage on bridge-table-service: pair with
/// the six-digit code from the Bridge Classroom teacher console, upload the
/// lesson PDF once, then send pages, ink and zoom as small JSON messages.
/// Protocol: bridge-table-service `docs/stage-protocol.md`.
@MainActor
@Observable
final class StageLink {
    enum Status: Equatable {
        case idle
        case connecting
        case live
        case failed(String)
    }

    static let logger = Logger(subsystem: "com.popperbiz.LessonStage", category: "stage")
    static let defaultServer = "wss://tables.bridge-craftwork.com/ws"
    private static let serverKey = "stageServerURL"

    private(set) var status: Status = .idle
    private(set) var code = ""

    /// The service's WebSocket URL. Settable for a local service in development.
    var server: String {
        didSet { UserDefaults.standard.set(server, forKey: Self.serverKey) }
    }

    /// The stage as the service had it when we joined (its `stage` snapshot).
    var onWelcome: (([String: Any]) -> Void)?
    /// The connection ended (the class session closed, or the network dropped).
    var onClosed: (() -> Void)?

    private var task: URLSessionWebSocketTask?
    private var receiver: Task<Void, Never>?

    init() {
        server = UserDefaults.standard.string(forKey: Self.serverKey) ?? Self.defaultServer
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if let flag = arguments.firstIndex(of: "-stageURL"), let url = arguments[safe: flag + 1] {
            server = url
        }
        #endif
    }

    var isLive: Bool { status == .live }

    func connect(code: String) {
        close()
        let code = code.filter(\.isNumber)
        guard code.count == 6, let url = URL(string: server) else {
            status = .failed("Enter the six-digit code from the teacher console.")
            return
        }
        self.code = code
        status = .connecting
        let task = URLSession.shared.webSocketTask(with: url)
        self.task = task
        task.resume()
        send(["t": "hello", "stage_code": code])
        receiver = Task { [weak self] in await self?.receiveLoop(task) }
    }

    private func receiveLoop(_ task: URLSessionWebSocketTask) async {
        while true {
            let message: URLSessionWebSocketTask.Message
            do {
                message = try await task.receive()
            } catch {
                guard self.task === task else { return }
                let wasLive = status == .live
                self.task = nil
                if case .failed = status {} else {
                    status = .failed(wasLive ? "Disconnected from the class." : "Couldn’t reach the class: \(error.localizedDescription)")
                }
                onClosed?()
                return
            }
            guard case .string(let text) = message,
                  let data = text.data(using: .utf8),
                  let m = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let t = m["t"] as? String else { continue }
            switch t {
            case "stage_welcome":
                status = .live
                onWelcome?(m["stage"] as? [String: Any] ?? [:])
            case "ping":
                send(["t": "pong"])
            case "error":
                let text = m["msg"] as? String ?? m["code"] as? String ?? "error"
                if status == .live {
                    Self.logger.warning("stage rejected a message: \(text, privacy: .public)")
                } else {
                    status = .failed(text)
                }
            case "event" where m["kind"] as? String == "session_closed":
                status = .failed("The class session has ended.")
            default:
                break
            }
        }
    }

    func send(_ message: [String: Any]) {
        guard let task,
              let data = try? JSONSerialization.data(withJSONObject: message),
              let text = String(data: data, encoding: .utf8) else { return }
        task.send(.string(text)) { error in
            if let error { Self.logger.warning("stage send failed: \(error.localizedDescription, privacy: .public)") }
        }
    }

    /// Upload a PDF (once per document per class; the service keys it by its
    /// SHA-256). Returns the hash to name it by.
    func upload(_ data: Data) async throws -> String {
        guard var parts = URLComponents(string: server) else { throw URLError(.badURL) }
        parts.scheme = parts.scheme == "ws" ? "http" : "https"
        parts.path = "/stage/blob"
        guard let url = parts.url else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(code, forHTTPHeaderField: "x-stage-code")
        request.setValue("application/pdf", forHTTPHeaderField: "content-type")
        let (body, response) = try await URLSession.shared.upload(for: request, from: data)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200,
              let json = try JSONSerialization.jsonObject(with: body) as? [String: Any],
              let hash = json["hash"] as? String else {
            throw NSError(domain: "Stage", code: status, userInfo: [
                NSLocalizedDescriptionKey: status == 403 ? "The pairing code isn’t current." : "Upload failed (\(status)).",
            ])
        }
        return hash
    }

    /// Take the stage down for the class and disconnect.
    func stop() {
        guard let task else { status = .idle; return }
        receiver?.cancel()
        receiver = nil
        self.task = nil
        status = .idle
        // Close only once the message is out, or it can be cut off.
        task.send(.string(#"{"t":"stage_end"}"#)) { _ in
            task.cancel(with: .goingAway, reason: nil)
        }
    }

    /// Disconnect, leaving what's on stage for the class (they see "presenter
    /// left"). Reconnecting with the same code picks it up again.
    func close() {
        receiver?.cancel()
        receiver = nil
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        if status != .idle { status = .idle }
    }
}
