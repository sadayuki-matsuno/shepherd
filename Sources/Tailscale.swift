import Foundation

// MARK: - Tailscale endpoint of the board (Rex stage 2, #39)
//
// Other Macs read this Mac's board straight over the tailnet: BoardServer also listens on TCP
// boardTCPPort, bound to this node's Tailscale addresses only (never a wildcard). There is no
// secret to share or rotate — every accepted connection is identified with
// `tailscale whois --json <peer ip:port>` and kept only when the peer is a node of the SAME
// tailnet user as this one (`tailscale status --json` → Self.UserID). Tagged nodes are refused
// on either side: their user is the shared "tagged-devices" user, which says nothing about who
// is on the other end. Fail closed throughout: no CLI, Tailscale not running, anything
// unparseable → no listener, or the connection is dropped. The endpoint is read-only: the
// protocol only has list / subscribe (parseBoardRequest).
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

// `tailscale status --json` → this node's user and Tailscale addresses. nil (= don't listen)
// unless the backend is Running, Self has a numeric UserID, Self is untagged, and at least one
// address is a Tailscale one.
func parseTailscaleStatus(_ out: String) -> (userId: Int64, ips: [String])? {
    guard let d = out.data(using: .utf8),
          let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
          obj["BackendState"] as? String == "Running",
          let me = obj["Self"] as? [String: Any],
          let user = jsonInt64(me["UserID"]),
          (me["Tags"] as? [Any] ?? []).isEmpty else { return nil }
    let ips = (me["TailscaleIPs"] as? [String] ?? []).filter(isTailscaleIP)
    return ips.isEmpty ? nil : (user, ips)
}

// `tailscale whois --json <ip:port>` → the peer node's user, and whether the node is tagged.
func parseTailscaleWhois(_ out: String) -> (userId: Int64, tagged: Bool)? {
    guard let d = out.data(using: .utf8),
          let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
          let profile = obj["UserProfile"] as? [String: Any],
          let user = jsonInt64(profile["ID"]) else { return nil }
    let node = obj["Node"] as? [String: Any] ?? [:]
    return (user, !(node["Tags"] as? [Any] ?? []).isEmpty)
}

func tailscalePeerAllowed(_ peer: (userId: Int64, tagged: Bool)?, selfUser: Int64?) -> Bool {
    guard let peer, let selfUser else { return false }
    return !peer.tagged && peer.userId == selfUser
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
// fallback timer, off the main thread) it reads `tailscale status`, (re)binds when the address
// set changes or nothing is bound yet, and closes the listener when Tailscale stops. Whenever a
// listener is up it keeps board-endpoint.json in step (rewritten if the addresses or our user
// change, or the file went missing; removed when the listener stops). It is also the server's
// authorizer for each accepted connection.
final class TailscaleBoardEndpoint {
    let server: BoardServer
    private let queue = DispatchQueue(label: "shepherd.tailscale.endpoint")
    private var listening: [String] = []   // queue-only: the addresses a listener is bound for
    private var published: Int64?          // queue-only: the user id board-endpoint.json was last written with
    private let lock = NSLock()
    private var selfUser: Int64?           // read by the authorizer on accept threads

    init(server: BoardServer) { self.server = server }

    // Our own Tailscale user as of the last tick (nil = Tailscale not running / unknown).
    var selfUserId: Int64? { lock.lock(); defer { lock.unlock() }; return selfUser }

    func tick() {
        queue.async { [self] in
            let me = tailscaleBin.flatMap { runCommand([$0, "status", "--json"], timeout: 5) }.flatMap(parseTailscaleStatus)
            lock.lock(); selfUser = me?.userId; lock.unlock()
            let want = me?.ips ?? []
            guard want != listening || (me.map { $0.userId != published } ?? false)
                    || (!listening.isEmpty && !FileManager.default.fileExists(atPath: boardEndpointPath)) else { return }
            if want != listening {
                server.stopTCP()
                listening = []
                removeBoardEndpointFile(at: boardEndpointPath)
                published = nil
                guard !want.isEmpty else { return }
                guard server.startTCP(addresses: want, port: boardTCPPort, authorize: { [weak self] ip, port in
                    self?.authorize(ip: ip, port: port) ?? false
                }) != nil else {
                    FileHandle.standardError.write("board: couldn't listen on \(want.joined(separator: ", ")) port \(boardTCPPort)\n".data(using: .utf8)!)
                    return
                }
                listening = want
                FileHandle.standardError.write("board: serving on \(want.joined(separator: ", ")) port \(boardTCPPort)\n".data(using: .utf8)!)
            }
            // Tell the other Macs where to dial (they can't derive it — see board-endpoint.json above).
            guard let me else { return }
            if writeBoardEndpointFile(boardEndpointJSON(port: boardTCPPort, addresses: listening, userId: me.userId), to: boardEndpointPath) {
                published = me.userId
            } else {
                FileHandle.standardError.write("board: couldn't write \(boardEndpointPath)\n".data(using: .utf8)!)
            }
        }
    }

    // App quit: the listener dies with the process, so its address file must not outlive it.
    func stop() {
        removeBoardEndpointFile(at: boardEndpointPath)
    }

    // Called on a background thread for every accepted TCP connection, before anything is read.
    private func authorize(ip: String, port: UInt16) -> Bool {
        lock.lock(); let me = selfUser; lock.unlock()
        guard let bin = tailscaleBin, me != nil else { return false }
        let target = ip.contains(":") ? "[\(ip)]:\(port)" : "\(ip):\(port)"
        let peer = runCommand([bin, "whois", "--json", target], timeout: 3).flatMap(parseTailscaleWhois)
        let ok = tailscalePeerAllowed(peer, selfUser: me)
        if !ok { FileHandle.standardError.write("board: refused \(target) (not this tailnet user)\n".data(using: .utf8)!) }
        return ok
    }
}

