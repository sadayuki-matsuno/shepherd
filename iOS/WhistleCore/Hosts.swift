import Foundation

// MARK: - Which Macs to dial
//
// The user types one or more Macs in Settings — a Tailscale MagicDNS name or a 100.x / fd7a: IP,
// optionally with :port (default 47619, Shepherd's boardTCPPort). Every Mac's Shepherd also
// answers `peers` with the other Macs it watches, so one entry is enough to find the rest.

let defaultBoardPort: UInt16 = 47619

struct HostEndpoint: Hashable, Codable {
    let host: String
    let port: UInt16

    var display: String {
        let h = host.contains(":") ? "[\(host)]" : host
        return port == defaultBoardPort ? h : "\(h):\(port)"
    }
}

// Entries are separated by newlines, commas or spaces. Accepted: name, name:port, IPv4[:port],
// bare IPv6, [IPv6]:port. Duplicates keep their first position; anything else is reported back.
func parseHostList(_ text: String, defaultPort: UInt16 = defaultBoardPort) -> (hosts: [HostEndpoint], invalid: [String]) {
    var hosts: [HostEndpoint] = [], invalid: [String] = []
    for token in text.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init) {
        guard let ep = parseHostEntry(token, defaultPort: defaultPort) else { invalid.append(token); continue }
        if !hosts.contains(ep) { hosts.append(ep) }
    }
    return (hosts, invalid)
}

private func parseHostEntry(_ s: String, defaultPort: UInt16) -> HostEndpoint? {
    var host = s, portText: String?
    if s.hasPrefix("[") {   // [IPv6]:port
        guard let close = s.firstIndex(of: "]") else { return nil }
        host = String(s[s.index(after: s.startIndex)..<close])
        let rest = s[s.index(after: close)...]
        if !rest.isEmpty {
            guard rest.hasPrefix(":") else { return nil }
            portText = String(rest.dropFirst())
        }
        guard host.contains(":") else { return nil }
    } else if s.filter({ $0 == ":" }).count == 1 {   // name:port / IPv4:port
        let parts = s.split(separator: ":", omittingEmptySubsequences: false)
        host = String(parts[0]); portText = String(parts[1])
    }
    var port = defaultPort
    if let portText {
        guard let p = UInt16(portText), p > 0 else { return nil }
        port = p
    }
    if host.contains(":") {   // IPv6: hex digits, colons, at most one "::"
        let ok = host.allSatisfy { $0.isHexDigit || $0 == ":" || $0 == "." } && host.filter { $0 == ":" }.count >= 2
        return ok ? HostEndpoint(host: host.lowercased(), port: port) : nil
    }
    // A DNS name or IPv4: letters, digits, hyphens, dots; no empty label, no leading/trailing hyphen.
    let labels = host.split(separator: ".", omittingEmptySubsequences: false)
    guard !host.isEmpty, host.count <= 253, labels.allSatisfy({ l in
        !l.isEmpty && l.count <= 63 && !l.hasPrefix("-") && !l.hasSuffix("-")
            && l.allSatisfy { ($0.isASCII && ($0.isLetter || $0.isNumber)) || $0 == "-" }
    }) else { return nil }
    return HostEndpoint(host: host.lowercased(), port: port)
}

// One Mac to subscribe to: a configured host (key = its display form, host or host:port — the same
// host on two ports is two targets), or a peer another Mac
// told us about (key "peer:<label>", its Tailscale addresses tried in order).
struct BoardTarget: Equatable {
    let key: String
    let title: String
    let addresses: [String]
    let port: UInt16
}

// Configured hosts first, in the user's order; then every peer that isn't one of them — not dialed
// by one of its addresses, and not already on screen under its own hostname (a MagicDNS name and
// a Rex label can name the same Mac; the snapshot's `host` is what tells — so the store retargets
// when a configured board first reports its hostname, in case a peers answer came first).
func boardTargets(configured: [HostEndpoint], peers: [BoardPeer], knownHostNames: Set<String>) -> [BoardTarget] {
    var out = configured.map { BoardTarget(key: $0.display, title: $0.display, addresses: [$0.host], port: $0.port) }
    let dialed = Set(configured.map(\.host))
    for p in peers where !p.addresses.contains(where: dialed.contains) && !(p.hostName.map(knownHostNames.contains) ?? false) {
        let key = "peer:\(p.host)"
        if !out.contains(where: { $0.key == key }) {
            out.append(BoardTarget(key: key, title: p.host, addresses: p.addresses, port: p.port))
        }
    }
    return out
}
