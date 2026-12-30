import Foundation
import ThrushCore
import ThrushProtocol

/// Connects a client to a protocol server over a WebSocket on its client actor. It opens a socket for each
/// attachment, turns each message into an event and writes the client's input and controls in order.
final class WebSocketConnection: ClientActor.Connection {
    /// Opens a socket at a grid.
    typealias Factory = @Sendable (Terminal.Size) throws -> URLSessionWebSocketTask

    private struct ServerControl: Decodable {
        let type: String
        let resumed: Bool?
        let history: Int?
        let cols: Int?
        let rows: Int?
        let name: String?
    }

    private let makeSocket: Factory
    fileprivate var socket: URLSessionWebSocketTask?
    /// Reads the socket until it closes.
    private var reader: Task<Void, Never>?
    fileprivate var attachment = 0
    /// Set once the client sends exit, so letting go of the socket waits for that write.
    private var exiting = false

    /// Whether the client names its shell. A shell with no ID ends with its socket, so there's none to come back to.
    let canReattach: Bool

    init(hasID: Bool = true, makeSocket: @escaping Factory) {
        canReattach = hasID
        self.makeSocket = makeSocket
    }

    deinit { socket?.cancel(with: .goingAway, reason: nil) }

    func connect(attachment: Int, at size: Terminal.Size, in client: isolated ClientActor) {
        client.socketAttempts += 1
        self.attachment = attachment
        exiting = false
        let next: URLSessionWebSocketTask
        do { next = try makeSocket(size) } catch {
            client.handle(.dropped(attachment: attachment, code: 1006))
            return
        }
        // A replay of a thousand rows of styled history can exceed URLSession's 1 MiB default.
        next.maximumMessageSize = max(next.maximumMessageSize, 64 * 1024 * 1024)
        socket = next
        next.resume()
        // A suspended read must not retain the client and its screen.
        reader = Task { [weak client] in
            while let message = try? await next.receive() { await client?.received(message, on: next) }
            await client?.lost(next)
        }
        client.handle(.opened(attachment: attachment))
    }

    func disconnect(in client: isolated ClientActor) -> Task<Void, Error>? {
        guard let current = socket, let reader else { return nil }
        socket = nil
        guard exiting else {
            current.cancel(with: .normalClosure, reason: nil)
            return nil
        }
        // Once the exit goes out, the socket stays open until the server, having ended the shell, closes it. A server
        // that writes to a socket the client already let go of can fail before it reads the exit, and keep the shell.
        return client.orderWrite { _ in
            let limit = Task {
                try await Task.sleep(for: ClientActor.closeLimit)
                current.cancel(with: .normalClosure, reason: nil)
            }
            await reader.value
            limit.cancel()
            current.cancel(with: .normalClosure, reason: nil)
        }
    }

    func write(_ write: ClientActor.Write, in client: isolated ClientActor) -> Task<Void, Error>? {
        guard let current = socket else { return nil }
        let isExit = if case .exit = write { true } else { false }
        if isExit { exiting = true }
        let message: URLSessionWebSocketTask.Message = switch write {
        case .input(let bytes), .reply(let bytes): .data(Data(bytes))
        case .resize(let size): .string(#"{"type":"resize","cols":\#(size.columns),"rows":\#(size.rows)}"#)
        case .exit: .string(#"{"type":"exit"}"#)
        }
        return client.orderWrite { client in
            // The exit goes out on the socket the client lets go of as it closes.
            guard isExit || client.webSocket?.socket === current else { throw CancellationError() }
            if case .input(let bytes) = write { client.inputTrace?(bytes) }
            do {
                try await current.send(message)
            } catch {
                client.lost(current)
                throw error
            }
        }
    }

    /// The event a control makes, or nil for one that only changes what the app hears, or that this client doesn't
    /// know, which a newer server may send.
    fileprivate func event(for json: String, in client: isolated ClientActor) -> ClientState.Event? {
        guard let control = try? JSONDecoder().decode(ServerControl.self, from: Data(json.utf8)) else {
            return .malformed(attachment: attachment)
        }
        switch control.type {
        case "ready":
            guard let resumed = control.resumed else { return .malformed(attachment: attachment) }
            // A fresh shell runs no program yet, and a resumed one's server says which runs after the replay.
            if !resumed { client.program = nil }
            if let history = control.history {
                client.serverHistoryLimit = min(max(history, Terminal.historyLimits.lowerBound),
                                                 Terminal.historyLimits.upperBound)
            }
            return .ready(attachment: attachment, resumed: resumed)
        case "resize":
            guard let columns = control.cols, let rows = control.rows, columns > 0, rows > 0 else {
                return .malformed(attachment: attachment)
            }
            return .answer(attachment: attachment, .init(columns: columns, rows: rows))
        case "program":
            client.program = control.name
            return nil
        case "exit": return .exit(attachment: attachment)
        default: return nil
        }
    }
}

extension ClientActor {
    /// Opens a WebSocket client for tests and tools that script the server. A sized client attaches at once.
    nonisolated package init(size: Terminal.Size?, palette: Terminal.Palette = .default, command: String? = nil,
                             sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
                             makeSocket: @escaping @Sendable (Terminal.Size) throws -> URLSessionWebSocketTask) async {
        self.init(connection: WebSocketConnection(makeSocket: makeSocket), size: size, palette: palette,
                  command: command, sleep: sleep)
        guard let size else { return }
        await handle(.fit(size))
        await attach()
    }

    fileprivate var webSocket: WebSocketConnection? { connection as? WebSocketConnection }

    /// Takes what the server sent on `socket`, unless the client let go of it.
    fileprivate func received(_ message: URLSessionWebSocketTask.Message, on socket: URLSessionWebSocketTask) async {
        guard let webSocket, webSocket.socket === socket else { return }
        let attachment = webSocket.attachment
        switch message {
        case .data(let bytes): await respond(to: .binary(attachment: attachment), bytes: bytes)
        case .string(let json):
            if let event = webSocket.event(for: json, in: self) { await respond(to: event) } else { updateApp() }
        @unknown default: await respond(to: .malformed(attachment: attachment))
        }
    }

    /// Lets go of a socket that closed or failed.
    fileprivate func lost(_ socket: URLSessionWebSocketTask) {
        guard let webSocket, webSocket.socket === socket else { return }
        webSocket.socket = nil
        socket.cancel(with: .normalClosure, reason: nil)
        handle(.dropped(attachment: webSocket.attachment, code: socket.closeCode.rawValue))
    }
}
