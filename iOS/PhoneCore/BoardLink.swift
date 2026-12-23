import Foundation
import Network

// MARK: - TCP to a Mac's board (Network.framework — the same on iOS and macOS)
//
// The phone reaches each Mac's Shepherd directly at <Tailscale address>:47619 over the Tailscale
// VPN; that Mac admits it by `tailscale whois` (same tailnet user, untagged — the phone is its own
// node, so the "not this node" rule doesn't block it). One request line per connection, as the
// Mac's BoardServer expects: `subscribe` keeps the connection and streams lines; `send` / `peers`
// get one line back and the Mac closes.

// All mutable state lives on `queue` (callbacks, timers), hence the unchecked Sendable.
final class BoardLink: @unchecked Sendable {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private var buffer = LineBuffer()
    private var finished = false
    private let onLine: (String) -> Void
    private let onEnd: () -> Void

    // `onLine` / `onEnd` run on `queue`. onEnd is called exactly once (closed, failed, cancelled,
    // or not connected within `connectTimeout` — a sleeping Mac's address otherwise waits forever).
    init(host: String, port: UInt16, request: String, queue: DispatchQueue, connectTimeout: TimeInterval = 6,
         onLine: @escaping (String) -> Void, onEnd: @escaping () -> Void) {
        let params = NWParameters.tcp
        if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.enableKeepalive = true
            tcp.keepaliveIdle = 30
        }
        connection = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port) ?? 47619, using: params)
        self.queue = queue
        self.onLine = onLine
        self.onEnd = onEnd
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.connection.send(content: Data(request.utf8), completion: .contentProcessed { _ in })
                self.receive()
            case .failed, .cancelled: self.finish()
            case .waiting: self.finish()   // no route (Tailscale off / Mac asleep): end, the store backs off
            default: break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + connectTimeout) { [weak self] in
            guard let self, !self.finished, self.connection.state != .ready else { return }
            self.finish()
        }
    }

    func cancel() { queue.async { self.finish() } }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self, !self.finished else { return }
            if let data, !data.isEmpty {
                for line in self.buffer.append(data) { self.onLine(line) }
                if self.buffer.overflowed { self.finish(); return }
            }
            if isComplete || error != nil { self.finish() } else { self.receive() }
        }
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        connection.cancel()
        onEnd()
    }

    // One request, its first line back. Throws BoardLinkError.code("ECONNECT" / "ETIMEOUT").
    static func request(_ line: String, host: String, port: UInt16, timeout: TimeInterval = 12) async throws -> String {
        let queue = DispatchQueue(label: "shepherd.phone.board.request")
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<String, Error>) in
            var answered = false
            var link: BoardLink?
            link = BoardLink(host: host, port: port, request: line, queue: queue, onLine: { reply in
                guard !answered else { return }
                answered = true
                cont.resume(returning: reply)
                link?.cancel()
            }, onEnd: {
                guard !answered else { return }
                answered = true
                cont.resume(throwing: BoardLinkError.code("ECONNECT"))
                link = nil
            })
            queue.asyncAfter(deadline: .now() + timeout) {
                guard !answered else { return }
                answered = true
                cont.resume(throwing: BoardLinkError.code("ETIMEOUT"))
                link?.cancel()
                link = nil
            }
        }
    }
}

enum BoardLinkError: Error, Equatable { case code(String) }
