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

// Keeps BoardServer's TCP listener in step with Tailscale: on every tick (launch + the 30 s
// fallback timer, off the main thread) it reads `tailscale status`, (re)binds when the address
// set changes or nothing is bound yet, and closes the listener when Tailscale stops. It is also
// the server's authorizer for each accepted connection.
final class TailscaleBoardEndpoint {
    let server: BoardServer
    private let queue = DispatchQueue(label: "shepherd.tailscale.endpoint")
    private var listening: [String] = []   // queue-only: the addresses a listener is bound for
    private let lock = NSLock()
    private var selfUser: Int64?           // read by the authorizer on accept threads

    init(server: BoardServer) { self.server = server }

    func tick() {
        queue.async { [self] in
            let me = tailscaleBin.flatMap { runCommand([$0, "status", "--json"], timeout: 5) }.flatMap(parseTailscaleStatus)
            lock.lock(); selfUser = me?.userId; lock.unlock()
            let want = me?.ips ?? []
            guard want != listening else { return }
            server.stopTCP()
            listening = []
            guard !want.isEmpty else { return }
            if server.startTCP(addresses: want, port: boardTCPPort, authorize: { [weak self] ip, port in
                self?.authorize(ip: ip, port: port) ?? false
            }) != nil {
                listening = want
                FileHandle.standardError.write("board: serving on \(want.joined(separator: ", ")) port \(boardTCPPort)\n".data(using: .utf8)!)
            } else {
                FileHandle.standardError.write("board: couldn't listen on \(want.joined(separator: ", ")) port \(boardTCPPort)\n".data(using: .utf8)!)
            }
        }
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
