import Foundation
import Observation

// Every Mac's board, live. One subscription per Mac (BoardLink, callbacks on the main queue),
// driven by ConnectionMachine and a 3 s tick: dial what is due, drop what went silent. The first
// snapshot from a configured Mac also asks it for `peers`, so the other Macs it watches appear
// without being typed in.
@Observable @MainActor
final class BoardStore {
    struct MacBoard: Identifiable {
        let target: BoardTarget
        var machine: ConnectionMachine
        var hostName: String?
        var rows: [BoardRow] = []
        var note: String?
        var address: String?     // the address that answered last

        var id: String { target.key }
        var title: String { hostName.map { $0.replacingOccurrences(of: ".local", with: "") } ?? target.title }
    }

    private(set) var boards: [MacBoard] = []
    @ObservationIgnored private var configured: [HostEndpoint] = []
    @ObservationIgnored private var links: [String: BoardLink] = [:]
    @ObservationIgnored private var peersFrom: [String: [BoardPeer]] = [:]
    @ObservationIgnored private var timer: Timer?

    func configure(_ hosts: [HostEndpoint]) {
        guard hosts != configured else { return }
        configured = hosts
        peersFrom = peersFrom.filter { key, _ in hosts.contains { $0.host == key } }
        retarget()
    }

    private func retarget() {
        let configuredKeys = Set(configured.map(\.host))
        let known = Set(boards.filter { configuredKeys.contains($0.id) }.compactMap(\.hostName))
        let targets = boardTargets(configured: configured, peers: peersFrom.values.flatMap { $0 }, knownHostNames: known)
        let old = Dictionary(uniqueKeysWithValues: boards.map { ($0.id, $0) })
        for key in old.keys where !targets.contains(where: { $0.key == key }) {
            links.removeValue(forKey: key)?.cancel()
        }
        boards = targets.map { t in
            if let b = old[t.key], b.target == t { return b }
            links.removeValue(forKey: t.key)?.cancel()
            return MacBoard(target: t, machine: ConnectionMachine(addressCount: t.addresses.count))
        }
        tick()
    }

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        for i in boards.indices { boards[i].machine.resume() }
        tick()
    }

    // Background: iOS suspends the sockets anyway; close them cleanly and redial on return.
    func stop() {
        timer?.invalidate()
        timer = nil
        for link in links.values { link.cancel() }
    }

    private func tick() {
        let now = Date()
        for i in boards.indices {
            let key = boards[i].id
            if boards[i].machine.shouldDrop(now: now) { links[key]?.cancel() }
            if links[key] == nil, boards[i].machine.shouldConnect(now: now) { connect(i, now: now) }
        }
    }

    private func connect(_ i: Int, now: Date) {
        let board = boards[i], key = board.id
        let address = board.target.addresses[board.machine.addressIndex % board.target.addresses.count]
        boards[i].machine.connecting(now: now)
        links[key] = BoardLink(host: address, port: board.target.port, request: boardRequestLine(op: "subscribe"),
                               queue: .main, onLine: { [weak self] line in
            MainActor.assumeIsolated { self?.handle(line, key: key, address: address) }
        }, onEnd: { [weak self] in
            MainActor.assumeIsolated { self?.ended(key) }
        })
    }

    private func handle(_ line: String, key: String, address: String) {
        guard let i = boards.firstIndex(where: { $0.id == key }), let msg = decodeBoardLine(line) else { return }
        switch msg {
        case .snapshot(let host, _, let rows):
            let first = !boards[i].machine.isLive
            boards[i].rows = rows
            boards[i].hostName = host
            boards[i].note = nil
            boards[i].address = address
            boards[i].machine.heard(now: Date())
            if first, configured.contains(where: { $0.host == key }) { fetchPeers(from: boards[i]) }
        case .heartbeat:
            boards[i].machine.heard(now: Date())
        case .error(let code):
            boards[i].note = sendErrorDescription(code)
        case .result, .peers:
            break
        }
    }

    private func ended(_ key: String) {
        links[key] = nil
        guard let i = boards.firstIndex(where: { $0.id == key }) else { return }
        let heard = boards[i].machine.isLive
        _ = boards[i].machine.ended(now: Date())
        if !heard && boards[i].note == nil {
            boards[i].note = "接続できません — Tailscale と Mac の Shepherd を確認してください"
        }
    }

    private func fetchPeers(from board: MacBoard) {
        guard let address = board.address else { return }
        let key = board.id, port = board.target.port
        Task {
            guard let line = try? await BoardLink.request(boardRequestLine(op: "peers"), host: address, port: port),
                  case .peers(let peers)? = decodeBoardLine(line) else { return }
            peersFrom[key] = peers
            retarget()
        }
    }

    func isStale(_ board: MacBoard) -> Bool { board.machine.isStale(now: Date()) }

    // The write op. nil = delivered; otherwise a sentence for the user.
    func send(_ text: String, to row: BoardRow, on boardKey: String) async -> String? {
        guard let board = boards.first(where: { $0.id == boardKey }) else { return sendErrorDescription("ECONNECT") }
        let address = board.address ?? board.target.addresses[0]
        do {
            let line = try await BoardLink.request(sendRequestLine(id: row.sessionId, text: text), host: address, port: board.target.port)
            switch decodeBoardLine(line) {
            case .result(true, _)?: return nil
            case .result(false, let code)?: return sendErrorDescription(code ?? "")
            case .error(let code)?: return sendErrorDescription(code)
            default: return sendErrorDescription("EPROTO")
            }
        } catch BoardLinkError.code(let code) {
            return sendErrorDescription(code)
        } catch {
            return sendErrorDescription("ECONNECT")
        }
    }
}
