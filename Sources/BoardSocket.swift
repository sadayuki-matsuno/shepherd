import Foundation

// MARK: - Board socket IO (Rex stage 2, #39)
//
// BoardServer serves this Mac's board on an owner-only Unix socket and, for the other Macs, on TCP
// bound to this node's Tailscale addresses (TailscaleBoardEndpoint decides where, and authorizes each
// peer). BoardClient subscribes to another Mac's board over TCP (the addresses / port of its board-endpoint.json)
// and keeps what it hears in a RemoteBoardStore. The wire format is BoardProtocol.swift. Nothing here
// runs on the main thread: the server owns one serial queue (all subscriber state + writes), each
// client one reader thread.

private func unixAddress(_ path: String) -> sockaddr_un? {
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8)
    guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return nil }   // 104 on macOS
    withUnsafeMutableBytes(of: &addr.sun_path) { raw in
        for (i, b) in bytes.enumerated() { raw[i] = b }
    }
    return addr
}

// Write a whole line (+ "\n"); false on any failure (a gone or stuck peer — SO_SNDTIMEO bounds it).
private func writeLine(_ fd: Int32, _ line: String) -> Bool {
    let bytes = Array((line + "\n").utf8)
    var off = 0
    while off < bytes.count {
        let n = bytes.withUnsafeBytes { write(fd, $0.baseAddress! + off, bytes.count - off) }
        if n < 0 && errno == EINTR { continue }
        if n <= 0 { return false }
        off += n
    }
    return true
}

private func setTimeout(_ fd: Int32, _ option: Int32, seconds: Int) {
    var tv = timeval(tv_sec: seconds, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, option, &tv, socklen_t(MemoryLayout<timeval>.size))
}

final class BoardServer {
    let path: String
    let hostName: String
    let displayName: String?   // the Computer Name, sent as the snapshot's `name`
    private let queue = DispatchQueue(label: "shepherd.board.server")
    private var listenSource: DispatchSourceRead?
    private var tcpSources: [DispatchSourceRead] = []
    // One enter per open TCP listener, left by its cancel handler after close(fd): stopTCP waits on
    // it so the address:port is free before the caller rebinds.
    private let tcpListeners = DispatchGroup()
    // TCP connections whose authorization (a `tailscale whois` subprocess) is running. Queue-only.
    // Past maxPendingAuth a new connection is closed unanswered — a flood can't spawn unbounded whois.
    private let maxPendingAuth: Int
    private var pendingAuth = 0
    private var subscribers: [Int32: (source: DispatchSourceRead, tcp: Bool)] = [:]
    private var rows: [AgentRow] = []
    private var questionRecheckPending = false
    private var payload: [[String: Any]] = []
    private var payloadKey = ""
    private var lastSentAt = Date.distantPast
    // The write op (`send`, from the iPhone app): types the planned text into a local row, true = delivered.
    // Called on sendQueue — one send at a time, so two phones (or a phone and a retry) never
    // interleave keystrokes in a pane. nil = no sender wired: every send is EUNSUPPORTED.
    var sender: ((AgentRow, BoardSendRoute, String) -> Bool)?
    // The `peers` answer (boardPeersPayload of what this Mac watches). nil = an empty list.
    var peers: (() -> [[String: Any]])?
    private let sendQueue = DispatchQueue(label: "shepherd.board.send")

    init(path: String, hostName: String, displayName: String? = nil, maxPendingAuth: Int = 4) {
        self.path = path
        self.hostName = hostName
        self.displayName = displayName
        self.maxPendingAuth = maxPendingAuth
    }

    // Bind + listen. A leftover socket file from an earlier run is replaced (the single-instance
    // guard in main.swift means nothing else serves it). Owner-only twice over: the file is chmod
    // 0600, and every accepted peer must be our uid (getpeereid) — ~/Library is 0700 besides.
    func start() -> Bool {
        guard listenSource == nil, var addr = unixAddress(path) else { return false }
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                 withIntermediateDirectories: true)
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, chmod(path, 0o600) == 0, listen(fd, 16) == 0 else { close(fd); unlink(path); return false }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        src.setEventHandler { [weak self] in self?.acceptPending(fd, authorize: nil) }
        src.setCancelHandler { close(fd) }
        src.resume()
        listenSource = src
        return true
    }

    // Listen on TCP at each address (numeric IPv4 / IPv6; a wildcard is refused — the caller passes
    // Tailscale addresses only). port 0 = an ephemeral port, shared by every address after the
    // first. `authorize(peerIP, peerPort)` runs off the queue for every accepted connection before
    // anything is read; a refused peer gets one EPERM line and is closed. Returns the bound port and
    // the addresses actually bound (a subset of `addresses`, same order); nil when none could be bound.
    func startTCP(addresses: [String], port: UInt16,
                  authorize: @escaping (String, UInt16) -> Bool) -> (port: UInt16, addresses: [String])? {
        var port = port
        var bound: [String] = []
        for a in addresses {
            var v4 = sockaddr_in(), v6 = sockaddr_in6()
            let isV4 = inet_pton(AF_INET, a, &v4.sin_addr) == 1
            guard isV4 || inet_pton(AF_INET6, a, &v6.sin6_addr) == 1 else { continue }
            let wildcard = isV4 ? v4.sin_addr.s_addr == 0 : withUnsafeBytes(of: &v6.sin6_addr) { $0.allSatisfy { $0 == 0 } }
            if wildcard { continue }
            let fd = socket(isV4 ? AF_INET : AF_INET6, SOCK_STREAM, 0)
            guard fd >= 0 else { continue }
            var on: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
            if !isV4 { setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &on, socklen_t(MemoryLayout<Int32>.size)) }
            let ok: Int32
            if isV4 {
                v4.sin_family = sa_family_t(AF_INET); v4.sin_port = port.bigEndian
                v4.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                ok = withUnsafePointer(to: &v4) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
            } else {
                v6.sin6_family = sa_family_t(AF_INET6); v6.sin6_port = port.bigEndian
                v6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
                ok = withUnsafePointer(to: &v6) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) } }
            }
            guard ok == 0, listen(fd, 16) == 0 else { close(fd); continue }
            if port == 0 {   // the ephemeral port the kernel picked, for the next address and the caller
                var ss = sockaddr_storage()
                var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
                _ = withUnsafeMutablePointer(to: &ss) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
                port = withUnsafeBytes(of: &ss) { UInt16(bigEndian: $0.load(fromByteOffset: 2, as: UInt16.self)) }
            }
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
            let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            src.setEventHandler { [weak self] in self?.acceptPending(fd, authorize: authorize) }
            let group = tcpListeners
            group.enter()
            src.setCancelHandler { close(fd); group.leave() }
            queue.sync { tcpSources.append(src) }
            src.resume()
            bound.append(a)
        }
        return bound.isEmpty ? nil : (port, bound)
    }

    // Close the TCP listeners and every TCP subscriber (Tailscale went away / its addresses changed).
    // Returns once the listening fds are actually closed (their cancel handlers ran on the queue), so
    // the caller can bind the same address:port again right away. Not to be called on the queue.
    func stopTCP() {
        queue.sync { stopTCPOnQueue() }
        _ = tcpListeners.wait(timeout: .now() + 2)
    }

    private func stopTCPOnQueue() {
        tcpSources.forEach { $0.cancel() }
        tcpSources = []
        for (fd, sub) in subscribers where sub.tcp { drop(fd) }
    }

    func stop() {
        queue.sync {
            listenSource?.cancel()
            listenSource = nil
            stopTCPOnQueue()
            for fd in Array(subscribers.keys) { drop(fd) }
        }
        unlink(path)
    }

    // Latest local rows. An unchanged board sends nothing but a heartbeat, at most every 20 s — the
    // viewer's staleness clock (remoteBoardStaleAfter).
    //
    // A blocked row whose question is still nil gets one re-read a few seconds later (on this queue —
    // file / subprocess IO stays off the main thread): the registry flips to `waiting` a moment
    // before the dialog is drawn, and the next refresh can be up to 30 s away. The re-read is
    // blockedQuestion — transcript, then a Rex pane's screen — and lands in its per-episode cache, so
    // the next refresh's rows keep it. A row with no readable source just finds nothing, once per publish.
    func publish(rows: [AgentRow]) {
        queue.async {
            self.rows = rows
            self.push()
            guard !self.questionRecheckPending,
                  rows.contains(where: { $0.status == "blocked" && $0.question == nil && $0.remoteHost == nil }) else { return }
            self.questionRecheckPending = true
            self.queue.asyncAfter(deadline: .now() + 3) {
                self.questionRecheckPending = false
                for i in self.rows.indices where self.rows[i].status == "blocked" && self.rows[i].question == nil
                    && self.rows[i].remoteHost == nil {
                    let r = self.rows[i]
                    self.rows[i].question = blockedQuestion(sessionId: r.sessionId, cwd: r.cwd, since: r.statusSince,
                                                            screen: { r.rexPane.flatMap(rexPaneScreen) })
                }
                self.push()
            }
        }
    }

    private func push() {
        let payload = boardRowsPayload(rows)
        let key = boardLine(["rows": payload])
        let now = Date()
        if key != payloadKey {
            self.payload = payload
            payloadKey = key
            broadcast(snapshotLine(now))
        } else if now.timeIntervalSince(lastSentAt) >= 20 {
            broadcast(boardHeartbeatLine(at: now))
        }
    }

    private func snapshotLine(_ at: Date) -> String {
        boardSnapshotLine(host: hostName, name: displayName, at: at, rows: payload)
    }

    private func broadcast(_ line: String) {
        lastSentAt = Date()
        for fd in Array(subscribers.keys) where !writeLine(fd, line) { drop(fd) }
    }

    private func drop(_ fd: Int32) {
        subscribers.removeValue(forKey: fd)?.source.cancel()   // its cancel handler closes the fd
    }

    // `authorize` nil = the Unix socket (owner-only by uid); set = a TCP listener.
    private func acceptPending(_ listenFD: Int32, authorize: ((String, UInt16) -> Bool)?) {
        while true {
            var ss = sockaddr_storage()
            var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let fd = withUnsafeMutablePointer(to: &ss) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(listenFD, $0, &len) }
            }
            if fd < 0 { return }   // EAGAIN: drained
            if authorize != nil && pendingAuth >= maxPendingAuth { close(fd); continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST)), serv = [CChar](repeating: 0, count: Int(NI_MAXSERV))
            if authorize != nil {
                let named = withUnsafePointer(to: &ss) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        getnameinfo($0, len, &host, socklen_t(host.count), &serv, socklen_t(serv.count), NI_NUMERICHOST | NI_NUMERICSERV)
                    }
                }
                guard named == 0 else { close(fd); continue }
            } else {
                var uid: uid_t = 0, gid: gid_t = 0
                guard getpeereid(fd, &uid, &gid) == 0, uid == getuid() else { close(fd); continue }
            }
            // BSD hands the accepted socket the listener's O_NONBLOCK; this side wants blocking IO
            // (bounded by the timeouts below).
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
            var on: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            setTimeout(fd, SO_SNDTIMEO, seconds: 2)
            setTimeout(fd, SO_RCVTIMEO, seconds: 5)
            // The peer check (a `tailscale whois` for TCP) and the request line run off the server
            // queue — a slow peer must not stall pushes.
            let peerIP = String(cString: host), peerPort = UInt16(String(cString: serv)) ?? 0
            if authorize != nil { pendingAuth += 1 }
            DispatchQueue.global(qos: .utility).async { [weak self] in
                if let authorize {
                    let ok = authorize(peerIP, peerPort)
                    self?.queue.async { self?.pendingAuth -= 1 }
                    if !ok {
                        _ = writeLine(fd, boardErrorLine("EPERM"))
                        close(fd)
                        return
                    }
                }
                self?.handle(fd, tcp: authorize != nil, peer: authorize != nil ? peerIP : "board.sock")
            }
        }
    }

    private func handle(_ fd: Int32, tcp: Bool, peer: String) {
        var buf = [UInt8]()
        var byte: UInt8 = 0
        // 64 KB: a send of boardSendTextLimit characters is up to 16 KB of UTF-8 (+ JSON escapes).
        while buf.count < 65536, read(fd, &byte, 1) == 1, byte != 10 { buf.append(byte) }
        let request = parseBoardRequest(String(decoding: buf, as: UTF8.self))
        queue.async { [self] in
            switch request {
            case .invalid(let code):
                _ = writeLine(fd, boardErrorLine(code))
                close(fd)
            case .list:
                _ = writeLine(fd, self.snapshotLine(Date()))
                close(fd)
            case .peers:
                _ = writeLine(fd, boardLine(["proto": boardProtocolVersion, "type": "peers", "peers": self.peers?() ?? []]))
                close(fd)
            case .send(let id, let text):
                // Planned against the rows as published (queue state); delivered on sendQueue —
                // the backends are subprocesses / socket round trips that must not stall pushes.
                let decision = planBoardSend(id: id, text: text, rows: self.rows)
                let sender = self.sender
                self.sendQueue.async {
                    let error: String?
                    var how = "-"
                    switch decision {
                    case .refuse(let code): error = code
                    case .deliver(let row, let route, let text):
                        how = "\(route)"
                        error = sender == nil ? "EUNSUPPORTED" : sender!(row, route, text) ? nil : "ESEND"
                    }
                    // Who, which row, how long — never the text itself.
                    FileHandle.standardError.write(("board: send from \(peer) to \(id.prefix(8)) via \(how)"
                        + " len=\(text.count) → \(error ?? "ok")\n").data(using: .utf8)!)
                    _ = writeLine(fd, boardResultLine(error: error))
                    close(fd)
                }
            case .subscribe:
                // (A TCP peer authorized while the listener was being closed isn't kept.)
                guard !(tcp && self.tcpSources.isEmpty), writeLine(fd, self.snapshotLine(Date())) else { close(fd); return }
                // Watch for the peer going away (EOF / error); anything it sends is ignored.
                let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: self.queue)
                src.setEventHandler { [weak self = self] in
                    var sink = [UInt8](repeating: 0, count: 512)
                    let n = read(fd, &sink, sink.count)
                    if n <= 0 && !(n < 0 && (errno == EAGAIN || errno == EINTR)) { self?.drop(fd) }
                }
                src.setCancelHandler { close(fd) }
                self.subscribers[fd] = (src, tcp)
                src.resume()
            }
        }
    }
}

// What this Mac knows about one remote host's board.
struct RemoteBoardState {
    var rows: [AgentRow] = []
    var hostName: String?          // the remote's own hostname, from its snapshot
    var lastHeard: Date?           // last line of any kind (snapshot / heartbeat)
    var connected = false          // a subscription is open right now
    var note: String?              // why there's nothing to show (reachability / refusal), for the bar
    var addresses: [String] = []   // where its board is dialed (its board-endpoint.json) — the `peers` op
    var port: UInt16?
}

// Shared between the clients' reader threads (writers) and the main thread (reader). onChange is
// called after every update, on the writer's thread.
final class RemoteBoardStore {
    static let shared = RemoteBoardStore()
    private let lock = NSLock()
    private var states: [String: RemoteBoardState] = [:]
    var onChange: (() -> Void)?

    func state(for host: String) -> RemoteBoardState? {
        lock.lock(); defer { lock.unlock() }
        return states[host]
    }

    func all() -> [String: RemoteBoardState] {
        lock.lock(); defer { lock.unlock() }
        return states
    }

    func update(_ host: String, _ change: (inout RemoteBoardState) -> Void) {
        lock.lock()
        change(&states[host, default: RemoteBoardState()])
        lock.unlock()
        onChange?()
    }

    // For a client's reader: write only into a host the watcher still holds. A reader outlives its
    // host's removal by a moment (its exit, an in-flight line) and must not resurrect the section.
    func updateIfPresent(_ host: String, _ change: (inout RemoteBoardState) -> Void) {
        lock.lock()
        let had = states[host] != nil
        if had { change(&states[host]!) }
        lock.unlock()
        if had { onChange?() }
    }

    // Drop every host not in `keep` (the watcher's wanted + still-unreachable labels).
    func retain(_ keep: Set<String>) {
        lock.lock()
        let before = states.count
        states = states.filter { keep.contains($0.key) }
        let changed = states.count != before
        lock.unlock()
        if changed { onChange?() }
    }

    func remove(_ host: String) {
        lock.lock()
        let had = states.removeValue(forKey: host) != nil
        lock.unlock()
        if had { onChange?() }
    }
}

// One subscription to a host's board over the tailnet. connect() is a no-op while one is open; a
// drop marks the host disconnected and reports through onEnd (the watcher's backoff) — the 30 s tick
// reconnects (a fresh subscribe begins with the same snapshot `list` returns). Rows are kept across
// a drop and dim once stale.
final class BoardClient {
    let host: String       // the Rex host label: the store key, and how its panes are addressed
    let addresses: [String]   // where the board is reached, tried in order (the host's board-endpoint.json)
    let port: UInt16
    let store: RemoteBoardStore
    // Called on the reader thread when an attempt ends: true = it heard the board (a snapshot or
    // heartbeat), false = it never got that far (unreachable, refused, rejected).
    var onEnd: ((Bool) -> Void)?
    private let lock = NSLock()
    private var fd: Int32 = -1
    private var active = false
    // Blocked episodes already logged with no question (remoteQuestionGaps). Reader thread only.
    private var questionGapsSeen = Set<String>()

    init(host: String, addresses: [String], port: UInt16, store: RemoteBoardStore) {
        self.host = host
        self.addresses = addresses
        self.port = port
        self.store = store
    }

    convenience init(host: String, address: String, port: UInt16, store: RemoteBoardStore) {
        self.init(host: host, addresses: [address], port: port, store: store)
    }

    var isActive: Bool { lock.lock(); defer { lock.unlock() }; return active }

    // The host's entry is made here, by the watcher's call; the reader only updates it while present.
    func connect() {
        lock.lock()
        if active { lock.unlock(); return }
        active = true
        lock.unlock()
        store.update(host) { [addresses, port] in $0.addresses = addresses; $0.port = port }
        let t = Thread { [self] in run() }
        t.name = "shepherd.board.client.\(host)"
        t.start()
    }

    // Wake the reader (shutdown makes its blocking read return) so a wedged subscription — the
    // remote went to sleep mid-stream — can be replaced on the next tick.
    func disconnect() {
        lock.lock()
        if fd >= 0 { shutdown(fd, SHUT_RDWR) }
        lock.unlock()
    }

    // A TCP connection to the first of `addresses` that answers on port — each address (and each
    // of its resolutions) bounded to 5 s, so a sleeping Mac's address times out instead of hanging
    // the reader for a minute.
    private func open() -> Int32? {
        for address in addresses {
            if let s = open(address) { return s }
        }
        return nil
    }

    private func open(_ address: String) -> Int32? {
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(address, String(port), &hints, &list) == 0, let first = list else { return nil }
        defer { freeaddrinfo(list) }
        var ai: UnsafeMutablePointer<addrinfo>? = first
        while let a = ai {
            ai = a.pointee.ai_next
            let s = socket(a.pointee.ai_family, a.pointee.ai_socktype, a.pointee.ai_protocol)
            guard s >= 0 else { continue }
            lock.lock(); fd = s; lock.unlock()
            let flags = fcntl(s, F_GETFL)
            _ = fcntl(s, F_SETFL, flags | O_NONBLOCK)
            var ok = Darwin.connect(s, a.pointee.ai_addr, a.pointee.ai_addrlen) == 0
            if !ok && errno == EINPROGRESS {
                var p = pollfd(fd: s, events: Int16(POLLOUT), revents: 0)
                var err: Int32 = 0
                var len = socklen_t(MemoryLayout<Int32>.size)
                ok = poll(&p, 1, 5000) == 1 && getsockopt(s, SOL_SOCKET, SO_ERROR, &err, &len) == 0 && err == 0
            }
            if ok {
                _ = fcntl(s, F_SETFL, flags)
                var on: Int32 = 1
                setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                setsockopt(s, SOL_SOCKET, SO_KEEPALIVE, &on, socklen_t(MemoryLayout<Int32>.size))
                return s
            }
            lock.lock(); fd = -1; lock.unlock()
            close(s)
        }
        return nil
    }

    private func run() {
        var heard = false
        defer {
            lock.lock()
            if fd >= 0 { close(fd); fd = -1 }
            active = false
            lock.unlock()
            store.updateIfPresent(host) { $0.connected = false }
            onEnd?(heard)
        }
        guard let s = open(), writeLine(s, boardLine(["proto": boardProtocolVersion, "op": "subscribe"])) else { return }
        var pending = Data()
        var chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = read(s, &chunk, chunk.count)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return }
            pending.append(contentsOf: chunk[0..<n])
            while let nl = pending.firstIndex(of: 10) {
                let line = String(decoding: pending[pending.startIndex..<nl], as: UTF8.self)
                pending.removeSubrange(pending.startIndex...nl)
                if apply(line) { heard = true }
            }
            if pending.count > 16 << 20 { return }   // a runaway line: not our protocol
        }
    }

    // true = the board was heard (snapshot / heartbeat).
    private func apply(_ line: String) -> Bool {
        guard let msg = parseBoardLine(line, via: host) else { return false }
        let now = Date()
        switch msg {
        case .snapshot(let name, _, let rows):
            // Which path a "question with no options" took: a blocked row with no question here means
            // the serving Mac had none (transcript unwritten, no Rex pane, or no dialog on its screen).
            for r in remoteQuestionGaps(rows, seen: &questionGapsSeen) {
                FileHandle.standardError.write(("remote \(host): blocked \(r.sessionId.prefix(8)) arrived with no question"
                    + " (needs=\(r.needs == nil ? "nil" : "set") lastMessage=\(r.lastMessage == nil ? "nil" : "set")"
                    + " backend=\(r.backend))\n").data(using: .utf8)!)
            }
            store.updateIfPresent(host) {
                $0.rows = rows; $0.hostName = name; $0.lastHeard = now; $0.connected = true; $0.note = nil
            }
            return true
        case .heartbeat:
            store.updateIfPresent(host) { $0.lastHeard = now; $0.connected = true }
            return true
        case .error(let code):
            store.updateIfPresent(host) {
                $0.note = code == "EPERM"
                    ? L("相手の Shepherd が拒否（Tailscale の同じユーザーではない）", "the remote Shepherd refused (not the same Tailscale user)")
                    : L("相手の Shepherd が要求を拒否（\(code)）", "the remote Shepherd refused (\(code))")
            }
            return false
        }
    }
}
