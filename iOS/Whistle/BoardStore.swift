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
        var hostName: String?    // the snapshot's `host` — peer de-dup keys on it
        var displayName: String? // the snapshot's `name` (Computer Name) — what the section shows
        var rows: [BoardRow] = []
        var note: String?
        var address: String?     // the address that answered last

        var id: String { target.key }
        var title: String { displayName ?? hostName.map { $0.replacingOccurrences(of: ".local", with: "") } ?? target.title }
    }

    private(set) var boards: [MacBoard] = []
    // Hands-free mode is on: keep the subscriptions through the background (the app stays alive on
    // its audio session), so the watched session's changes still arrive with the screen locked.
    @ObservationIgnored var keepAlive = false
    @ObservationIgnored private var configured: [HostEndpoint] = []
    // The live link per board key, with the generation it was dialed under: a link's callbacks act
    // only while it is still the current one — an old link's late onEnd after a retarget or redial
    // must not end the new attempt (and leak its connection).
    @ObservationIgnored private var links: [String: (link: BoardLink, gen: Int)] = [:]
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var peersFrom: [String: [BoardPeer]] = [:]
    @ObservationIgnored private var timer: Timer?

    func configure(_ hosts: [HostEndpoint]) {
        guard hosts != configured else { return }
        configured = hosts
        peersFrom = peersFrom.filter { key, _ in hosts.contains { $0.display == key } }
        retarget()
    }

    private func retarget() {
        let configuredKeys = Set(configured.map(\.display))
        let known = Set(boards.filter { configuredKeys.contains($0.id) }.compactMap(\.hostName))
        let targets = boardTargets(configured: configured, peers: peersFrom.values.flatMap { $0 }, knownHostNames: known)
        let old = Dictionary(boards.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for key in old.keys where !targets.contains(where: { $0.key == key }) {
            links.removeValue(forKey: key)?.link.cancel()
        }
        boards = targets.map { t in
            if let b = old[t.key], b.target == t { return b }
            links.removeValue(forKey: t.key)?.link.cancel()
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
        for entry in links.values { entry.link.cancel() }
    }

    private func tick() {
        let now = Date()
        for i in boards.indices {
            let key = boards[i].id
            if boards[i].machine.shouldDrop(now: now) { links[key]?.link.cancel() }
            if links[key] == nil, boards[i].machine.shouldConnect(now: now) { connect(i, now: now) }
        }
    }

    private func connect(_ i: Int, now: Date) {
        let board = boards[i], key = board.id
        let address = board.target.addresses[board.machine.addressIndex % board.target.addresses.count]
        boards[i].machine.connecting(now: now)
        generation += 1
        let gen = generation
        let link = BoardLink(host: address, port: board.target.port, request: boardRequestLine(op: "subscribe"),
                             queue: .main, onLine: { [weak self] line in
            MainActor.assumeIsolated {
                guard let self, self.links[key]?.gen == gen else { return }
                self.handle(line, key: key, address: address)
            }
        }, onEnd: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.links[key]?.gen == gen else { return }
                self.ended(key)
            }
        })
        links[key] = (link, gen)
    }

    private func handle(_ line: String, key: String, address: String) {
        guard let i = boards.firstIndex(where: { $0.id == key }), let msg = decodeBoardLine(line) else { return }
        switch msg {
        case .snapshot(let host, let name, _, let rows):
            let first = !boards[i].machine.isLive
            let named = boards[i].hostName == nil && host != nil
            boards[i].rows = rows
            boards[i].hostName = host
            boards[i].displayName = name
            boards[i].note = nil
            boards[i].address = address
            boards[i].machine.heard(now: Date())
            let isConfigured = configured.contains { $0.display == key }
            if first, isConfigured { fetchPeers(from: boards[i]) }
            // A peers answer can land before this board's first snapshot; now that it has a name,
            // drop the peer target that is the same Mac (boardTargets' knownHostNames).
            if named, isConfigured { retarget() }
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
            let line = try await BoardLink.request(sendRequestLine(id: row.sessionId, text: text), host: address,
                                                   port: board.target.port, timeout: sendRequestTimeout)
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
