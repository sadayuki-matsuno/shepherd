import Foundation

// MARK: - Tailscale endpoint of the board (Rex stage 2, #39)
//
// Other Macs read this Mac's board straight over the tailnet: BoardServer also listens on TCP
// boardTCPPort, bound to this node's Tailscale addresses only (never a wildcard). There is no
// secret to share or rotate — every accepted connection is identified with
// `tailscale whois --json <peer ip:port>` and kept only when the peer is a node of the SAME
// tailnet user as this one (`tailscale status --json` → Self.UserID) and is NOT this node itself
// (another local macOS user can dial our own 100.x address and would pass whois as us — see
// tailscaleBoardPeerAllowed). Tagged nodes are refused on either side: their user is the shared
// "tagged-devices" user, which says nothing about who is on the other end. At most a few
// authorizations (whois subprocesses) run at once; extra connections are closed. Fail closed throughout: no CLI, Tailscale not running, anything
// unparseable → no listener, or the connection is dropped. The same decision admits the
// write op (`send`, from the iPhone app — stage 3): a node of this tailnet user may type into this Mac's
// sessions, as the user decided (no per-device approval). The ops are in BoardProtocol.swift.
//
// Why not `rex forward` (the first stage-2 transport): a forward is a tunnel BLOCK on the remote
// Rex server, and a block has to live in some session — Shepherd had to create and keep a
// dedicated "shepherd-relay" session on every other Mac, which the user did not want.

let boardTCPPort: UInt16 = 47619

// The CLI: the /usr/local/bin wrapper the app installs, else the app binary itself (it doubles
// as the CLI). nil = no Tailscale here: the board is not served over TCP.
let tailscaleBin: String? = ["/usr/local/bin/tailscale", "/Applications/Tailscale.app/Contents/MacOS/Tailscale"]
    .first { FileManager.default.isExecutableFile(atPath: $0) }

// A Tailscale address: IPv4 in the CGNAT range 100.64.0.0/10 or IPv6 in fd7a:115c:a1e0::/48.
// The listener binds only these — the guarantee that the board never goes out on another network.
func isTailscaleIP(_ s: String) -> Bool {
    var v4 = in_addr()
    if inet_pton(AF_INET, s, &v4) == 1 {
        let a = UInt32(bigEndian: v4.s_addr)
        return a & 0xFFC0_0000 == 0x6440_0000   // 100.64.0.0/10
    }
    var v6 = in6_addr()
    guard inet_pton(AF_INET6, s, &v6) == 1 else { return false }
    let b = withUnsafeBytes(of: &v6) { Array($0.prefix(6)) }
    return b == [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0]
}

// A JSON integer id (Tailscale user ids are numbers). A bool is an NSNumber too — refused.
private func jsonInt64(_ v: Any?) -> Int64? {
    guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
    return n.int64Value
}

// `tailscale status --json` → this node's user, Tailscale addresses and StableID (Self.ID — the
// authorizer refuses a peer that is this node). nil (= don't listen) unless the backend is Running,
// Self has a numeric UserID, Self is untagged, and at least one address is a Tailscale one.
func parseTailscaleStatus(_ out: String) -> (userId: Int64, ips: [String], nodeId: String?)? {
    guard let d = out.data(using: .utf8),
          let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
          obj["BackendState"] as? String == "Running",
          let me = obj["Self"] as? [String: Any],
          let user = jsonInt64(me["UserID"]),
          (me["Tags"] as? [Any] ?? []).isEmpty else { return nil }
    let ips = (me["TailscaleIPs"] as? [String] ?? []).filter(isTailscaleIP)
    return ips.isEmpty ? nil : (user, ips, me["ID"] as? String)
}

// `tailscale whois --json <ip:port>` → the peer node's user, whether it is tagged, its StableID and
// its addresses (Node.Addresses, prefix length stripped).
struct TailscaleWhoisPeer {
    let userId: Int64
    let tagged: Bool
    let nodeId: String?
    let addresses: [String]
}

func parseTailscaleWhois(_ out: String) -> TailscaleWhoisPeer? {
    guard let d = out.data(using: .utf8),
          let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
          let profile = obj["UserProfile"] as? [String: Any],
          let user = jsonInt64(profile["ID"]) else { return nil }
    let node = obj["Node"] as? [String: Any] ?? [:]
    let addrs = (node["Addresses"] as? [Any] ?? []).compactMap { ($0 as? String)?.split(separator: "/").first.map(String.init) }
    return TailscaleWhoisPeer(userId: user, tagged: !(node["Tags"] as? [Any] ?? []).isEmpty,
                              nodeId: node["StableID"] as? String, addresses: addrs)
}

func tailscalePeerAllowed(_ peer: TailscaleWhoisPeer?, selfUser: Int64?) -> Bool {
    guard let peer, let selfUser else { return false }
    return !peer.tagged && peer.userId == selfUser
}

// The board's TCP authorizer: the same-user rule above, and never this node itself. Any local
// process can dial this Mac's own 100.x address — including another macOS user's — and whois
// resolves that to our node and our user, so it would pass while skipping the uid check that
// guards board.sock. Local viewers use board.sock; nothing legitimate loops back over TCP.
// Refused when the peer address is one of ours, whois names our node (StableID) or a node holding
// one of our addresses, or our own StableID is unknown (fail closed).
func tailscaleBoardPeerAllowed(_ peer: TailscaleWhoisPeer?, peerIP: String, selfUser: Int64?,
                               selfIPs: [String], selfNodeId: String?) -> Bool {
    guard let peer, let selfNodeId, tailscalePeerAllowed(peer, selfUser: selfUser),
          peer.nodeId != selfNodeId else { return false }
    // Compare addresses as bytes, not text (IPv6 has many spellings).
    func bytes(_ s: String) -> [UInt8]? {
        var v4 = in_addr(), v6 = in6_addr()
        if inet_pton(AF_INET, s, &v4) == 1 { return withUnsafeBytes(of: &v4) { Array($0) } }
        if inet_pton(AF_INET6, s, &v6) == 1 { return withUnsafeBytes(of: &v6) { Array($0) } }
        return nil
    }
    let mine = Set(selfIPs.compactMap(bytes))
    return !([peerIP] + peer.addresses).compactMap(bytes).contains(where: mine.contains)
}

// What one `tailscale status --json` read amounted to. A timeout or unparseable output says nothing
// about Tailscale (`unreadable`); anything parsed — stopped, tagged, no addresses, running — is an answer.
enum TailscaleStatusRead: Equatable { case unreadable, answered }

func tailscaleStatusRead(_ out: String?) -> TailscaleStatusRead {
    guard let out, let d = out.data(using: .utf8),
          let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
          obj["BackendState"] is String else { return .unreadable }
    return .answered
}

// How a tick treats its read: `keep` leaves the listeners and board-endpoint.json as they are (one
// flaky read must not drop every TCP subscriber); `apply` acts on the answer. After
// `boardStatusFailureLimit` unreadable reads in a row the silence itself is treated as "down".
let boardStatusFailureLimit = 3
enum BoardTickDecision: Equatable { case keep(failures: Int), apply(failures: Int) }

func boardTickDecision(read: TailscaleStatusRead, failures: Int) -> BoardTickDecision {
    guard read == .unreadable else { return .apply(failures: 0) }
    return failures + 1 >= boardStatusFailureLimit ? .apply(failures: failures + 1) : .keep(failures: failures + 1)
}

// One tick of the listener: which wanted addresses to bind, and whether the live listeners must be
// closed first (one of them is no longer wanted). An address that failed to bind last time is
// simply still missing, so it is retried here without dropping the listeners that work.
struct BoardListenPlan: Equatable {
    let restart: Bool
    let bind: [String]
}

func boardListenPlan(want: [String], listening: [String]) -> BoardListenPlan {
    let restart = !Set(listening).isSubset(of: Set(want))
    return BoardListenPlan(restart: restart, bind: restart ? want : want.filter { !listening.contains($0) })
}

// What board-endpoint.json advertises: the bound addresses only, in the wanted (dial) order.
func boardPublishedAddresses(want: [String], bound: [String]) -> [String] {
    want.filter(bound.contains)
}

// MARK: board-endpoint.json — where this Mac's board can be dialed
//
// The other Macs can't work out this Mac's Tailscale address on their own: the endpoint in
// `rex hosts` is the Rex server's OWN tailnet node (a separate MagicDNS name and IP on the same
// Mac), not the OS Tailscale node the board listens on (CLAUDE.md landmine, 2026-12-21). So the
// serving side writes down what it actually bound, and the other Macs read the file with
// `rex -S <label> cp` (RemoteBoardWatcher). Removed when the listener stops.

struct BoardEndpoint: Equatable {
    let port: UInt16
    let addresses: [String]   // Tailscale IPs only, IPv4 first (the dial order)
    let userId: Int64?        // the serving node's Tailscale user (Self.UserID); nil in a file without it
}

var boardEndpointPath: String { (shepherdSupportDir as NSString).appendingPathComponent("board-endpoint.json") }
// The same file as the other Mac's `rex cp` names it: a server path relative to the remote home.
let boardEndpointRemotePath = ":Library/Application Support/Shepherd/board-endpoint.json"

func boardEndpointJSON(port: UInt16, addresses: [String], userId: Int64) -> Data {
    let obj: [String: Any] = ["proto": boardProtocolVersion, "port": Int(port), "addresses": addresses, "user_id": userId]
    return (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data()
}

// nil (= "not listening on Tailscale") unless it is our proto, a real port, and at least one
// Tailscale address. Anything else in `addresses` is dropped — the client never dials off the tailnet.
func parseBoardEndpoint(_ data: Data) -> BoardEndpoint? {
    guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          jsonInt64(obj["proto"]) == Int64(boardProtocolVersion),
          let port = jsonInt64(obj["port"]), port > 0, port <= 65535 else { return nil }
    let ips = (obj["addresses"] as? [Any] ?? []).compactMap { $0 as? String }.filter(isTailscaleIP)
    guard !ips.isEmpty else { return nil }
    let v4 = ips.filter { !$0.contains(":") }
    return BoardEndpoint(port: UInt16(port), addresses: v4 + ips.filter { $0.contains(":") }, userId: jsonInt64(obj["user_id"]))
}

// Temp file (0600 from creation) in the same directory, then rename over the target: a reader
// never sees a half-written file. false = couldn't write.
func writeBoardEndpointFile(_ data: Data, to path: String) -> Bool {
    let dir = (path as NSString).deletingLastPathComponent
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let tmp = (dir as NSString).appendingPathComponent(".board-endpoint.\(getpid()).\(UUID().uuidString).tmp")
    guard FileManager.default.createFile(atPath: tmp, contents: data, attributes: [.posixPermissions: 0o600]) else { return false }
    if rename(tmp, path) != 0 {
        unlink(tmp)
        return false
    }
    return true
}

func removeBoardEndpointFile(at path: String) {
    unlink(path)
}

// Client side: fetch the other Mac's file again? A found endpoint holds 10 min (fetchedAt is reset
// to distantPast after a failed connect, forcing a refetch); a missing / invalid one is retried
// once its backoff (notBefore) has passed.
func boardEndpointFetchDue(fetchedAt: Date?, found: Bool, notBefore: Date, now: Date) -> Bool {
    guard let fetchedAt else { return true }
    if found { return now.timeIntervalSince(fetchedAt) >= 600 }
    return now >= notBefore
}

// The file names another Tailscale user: the server would refuse us anyway (whois), this only
// gives the clearer reason before dialing. Unknown on either side = no verdict.
func boardEndpointUserMismatch(_ ep: BoardEndpoint, selfUser: Int64?) -> Bool {
    guard let theirs = ep.userId, let selfUser else { return false }
    return theirs != selfUser
}

// Keeps BoardServer's TCP listener in step with Tailscale: on every tick (launch + the 30 s
// fallback timer, off the main thread) it reads `tailscale status`, binds the wanted addresses that
// aren't bound yet (boardListenPlan — a failed address is retried on the next tick), closes and
// rebinds everything when a bound address goes away, and closes the listener when Tailscale stops.
// Whenever a listener is up it keeps board-endpoint.json in step with the addresses ACTUALLY bound
// (rewritten if they or our user change, or the file went missing; removed when nothing is bound).
// It is also the server's authorizer for each accepted connection.
final class TailscaleBoardEndpoint {
    let server: BoardServer
    private let queue = DispatchQueue(label: "shepherd.tailscale.endpoint")
    private var listening: [String] = []          // queue-only: the addresses a listener is bound on
    private var statusFailures = 0                // queue-only: consecutive unreadable status reads
    private var published: (userId: Int64, addresses: [String])?   // queue-only: what board-endpoint.json says
    private let lock = NSLock()
    private var selfInfo: (userId: Int64, ips: [String], nodeId: String?)?   // read by the authorizer on accept threads

    init(server: BoardServer) { self.server = server }

    // Our own Tailscale user as of the last tick (nil = Tailscale not running / unknown).
    var selfUserId: Int64? { lock.lock(); defer { lock.unlock() }; return selfInfo?.userId }

    func tick() {
        queue.async { [self] in
            let out = tailscaleBin.flatMap { runCommand([$0, "status", "--json"], timeout: 5) }
            let decision = boardTickDecision(read: tailscaleStatusRead(out), failures: statusFailures)
            switch decision {
            case .keep(let failures):
                statusFailures = failures
                return   // can't tell: leave the listeners, selfInfo and board-endpoint.json alone
            case .apply(let failures):
                statusFailures = failures
            }
            let me = out.flatMap(parseTailscaleStatus)
            lock.lock(); selfInfo = me; lock.unlock()
            let want = me?.ips ?? []
            let plan = boardListenPlan(want: want, listening: listening)
            if plan.restart {
                server.stopTCP()   // returns once the listening fds are closed — the rebind below can't hit EADDRINUSE
                listening = []
            }
            if !plan.bind.isEmpty {
                let bound = server.startTCP(addresses: plan.bind, port: boardTCPPort, authorize: { [weak self] ip, port in
                    self?.authorize(ip: ip, port: port) ?? false
                })?.addresses ?? []
                listening = boardPublishedAddresses(want: want, bound: listening + bound)
                if !bound.isEmpty {
                    FileHandle.standardError.write("board: serving on \(bound.joined(separator: ", ")) port \(boardTCPPort)\n".data(using: .utf8)!)
                }
                let failed = plan.bind.filter { !bound.contains($0) }
                if !failed.isEmpty {
                    FileHandle.standardError.write("board: couldn't listen on \(failed.joined(separator: ", ")) port \(boardTCPPort) — retrying next tick\n".data(using: .utf8)!)
                }
            }
            // Tell the other Macs where to dial (they can't derive it — see board-endpoint.json above).
            guard let me, !listening.isEmpty else {
                if published != nil || FileManager.default.fileExists(atPath: boardEndpointPath) {
                    removeBoardEndpointFile(at: boardEndpointPath)
                    published = nil
                }
                return
            }
            guard published?.userId != me.userId || published?.addresses != listening
                    || !FileManager.default.fileExists(atPath: boardEndpointPath) else { return }
            if writeBoardEndpointFile(boardEndpointJSON(port: boardTCPPort, addresses: listening, userId: me.userId), to: boardEndpointPath) {
                published = (me.userId, listening)
            } else {
                FileHandle.standardError.write("board: couldn't write \(boardEndpointPath)\n".data(using: .utf8)!)
            }
        }
    }

    // App quit: the listener dies with the process, so its address file must not outlive it.
    func stop() {
        removeBoardEndpointFile(at: boardEndpointPath)
    }

    // Called on a background thread for every accepted TCP connection, before anything is read
    // (BoardServer caps how many run at once).
    private func authorize(ip: String, port: UInt16) -> Bool {
        lock.lock(); let me = selfInfo; lock.unlock()
        guard let bin = tailscaleBin, let me else { return false }
        let target = ip.contains(":") ? "[\(ip)]:\(port)" : "\(ip):\(port)"
        let peer = runCommand([bin, "whois", "--json", target], timeout: 3).flatMap(parseTailscaleWhois)
        let ok = tailscaleBoardPeerAllowed(peer, peerIP: ip, selfUser: me.userId, selfIPs: me.ips, selfNodeId: me.nodeId)
        if !ok { FileHandle.standardError.write("board: refused \(target) (not another node of this tailnet user)\n".data(using: .utf8)!) }
        return ok
    }
}
