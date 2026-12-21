import Foundation

// MARK: - Board socket IO (Rex stage 2, #39)
//
// BoardServer serves this Mac's board on an owner-only Unix socket; BoardClient subscribes to
// another Mac's board through the local end of a `rex forward` (RexRelay) and keeps what it hears in
// a RemoteBoardStore. The wire format is BoardProtocol.swift. Nothing here runs on the main thread:
// the server owns one serial queue (all subscriber state + writes), each client one reader thread.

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
    private let queue = DispatchQueue(label: "shepherd.board.server")
    private var listenSource: DispatchSourceRead?
    private var subscribers: [Int32: DispatchSourceRead] = [:]
    private var rows: [AgentRow] = []
    private var questionRecheckPending = false
    private var payload: [[String: Any]] = []
    private var payloadKey = ""
    private var lastSentAt = Date.distantPast

    init(path: String, hostName: String) {
        self.path = path
        self.hostName = hostName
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
        src.setEventHandler { [weak self] in self?.acceptPending(fd) }
        src.setCancelHandler { close(fd) }
        src.resume()
        listenSource = src
        return true
    }

    func stop() {
        queue.sync {
            listenSource?.cancel()
            listenSource = nil
            for fd in Array(subscribers.keys) { drop(fd) }
        }
        unlink(path)
    }

    // Latest local rows. An unchanged board sends nothing but a heartbeat, at most every 20 s — the
    // viewer's staleness clock (remoteBoardStaleAfter).
    //
    // A blocked row whose question is still nil gets one re-read of its transcript a few seconds
    // later (on this queue — file IO stays off the main thread): the registry flips to `waiting`
    // a moment before the AskUserQuestion record is flushed, and the next refresh can be up to 30 s
    // away. A permission prompt never has a question; its re-read just finds nothing, once per publish.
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
                    self.rows[i].question = blockedPromptFromTranscript(cwd: self.rows[i].cwd, sessionId: self.rows[i].sessionId)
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
        boardLine(["proto": boardProtocolVersion, "type": "snapshot", "host": hostName,
                   "at": at.timeIntervalSince1970, "rows": payload])
    }

    private func broadcast(_ line: String) {
        lastSentAt = Date()
        for fd in Array(subscribers.keys) where !writeLine(fd, line) { drop(fd) }
    }

    private func drop(_ fd: Int32) {
        subscribers.removeValue(forKey: fd)?.cancel()   // its cancel handler closes the fd
    }

    private func acceptPending(_ listenFD: Int32) {
        while true {
            let fd = accept(listenFD, nil, nil)
            if fd < 0 { return }   // EAGAIN: drained
            var uid: uid_t = 0, gid: gid_t = 0
            guard getpeereid(fd, &uid, &gid) == 0, uid == getuid() else { close(fd); continue }
            // BSD hands the accepted socket the listener's O_NONBLOCK; this side wants blocking IO
            // (bounded by the timeouts below).
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
            var on: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            setTimeout(fd, SO_SNDTIMEO, seconds: 2)
            setTimeout(fd, SO_RCVTIMEO, seconds: 5)
            // The request line is read off the server queue (a slow client must not stall pushes).
            DispatchQueue.global(qos: .utility).async { [weak self] in self?.handle(fd) }
        }
    }

    private func handle(_ fd: Int32) {
        var buf = [UInt8]()
        var byte: UInt8 = 0
        while buf.count < 4096, read(fd, &byte, 1) == 1, byte != 10 { buf.append(byte) }
        let request = parseBoardRequest(String(decoding: buf, as: UTF8.self))
        queue.async { [self] in
            switch request {
            case .invalid(let code):
                _ = writeLine(fd, boardErrorLine(code))
                close(fd)
            case .list:
                _ = writeLine(fd, self.snapshotLine(Date()))
                close(fd)
            case .subscribe:
                guard writeLine(fd, self.snapshotLine(Date())) else { close(fd); return }
                // Watch for the peer going away (EOF / error); anything it sends is ignored.
                let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: self.queue)
                src.setEventHandler { [weak self = self] in
                    var sink = [UInt8](repeating: 0, count: 512)
                    let n = read(fd, &sink, sink.count)
                    if n <= 0 && !(n < 0 && (errno == EAGAIN || errno == EINTR)) { self?.drop(fd) }
                }
                src.setCancelHandler { close(fd) }
                self.subscribers[fd] = src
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
    var note: String?              // why there's nothing to show (relay / reachability), for the bar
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

    // For a client's reader: write only into a host the relay still holds. A reader outlives its
    // host's removal by a moment (its exit, an in-flight line) and must not resurrect the section.
    func updateIfPresent(_ host: String, _ change: (inout RemoteBoardState) -> Void) {
        lock.lock()
        let had = states[host] != nil
        if had { change(&states[host]!) }
        lock.unlock()
        if had { onChange?() }
    }

    // Drop every host not in `keep` (the relay's wanted + still-unreachable labels).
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

// One subscription to a host's forwarded board socket. connect() is a no-op while one is open; a
// drop just marks the host disconnected — the relay's 30 s tick reconnects (a fresh subscribe
// begins with the same snapshot `list` returns). Rows are kept across a drop and dim once stale.
final class BoardClient {
    let host: String
    let socketPath: String
    let store: RemoteBoardStore
    private let lock = NSLock()
    private var fd: Int32 = -1
    private var active = false

    init(host: String, socketPath: String, store: RemoteBoardStore) {
        self.host = host
        self.socketPath = socketPath
        self.store = store
    }

    var isActive: Bool { lock.lock(); defer { lock.unlock() }; return active }

    // The host's entry is made here, by the relay's call; the reader only updates it while present.
    func connect() {
        lock.lock()
        if active { lock.unlock(); return }
        active = true
        lock.unlock()
        store.update(host) { _ in }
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

    private func run() {
        defer {
            lock.lock()
            if fd >= 0 { close(fd); fd = -1 }
            active = false
            lock.unlock()
            store.updateIfPresent(host) { $0.connected = false }
        }
        guard var addr = unixAddress(socketPath) else { return }
        let s = socket(AF_UNIX, SOCK_STREAM, 0)
        guard s >= 0 else { return }
        var on: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        lock.lock(); fd = s; lock.unlock()
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard ok == 0, writeLine(s, boardLine(["proto": boardProtocolVersion, "op": "subscribe"])) else { return }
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
                apply(line)
            }
            if pending.count > 16 << 20 { return }   // a runaway line: not our protocol
        }
    }

    private func apply(_ line: String) {
        guard let msg = parseBoardLine(line, via: host) else { return }
        let now = Date()
        switch msg {
        case .snapshot(let name, _, let rows):
            store.updateIfPresent(host) {
                $0.rows = rows; $0.hostName = name; $0.lastHeard = now; $0.connected = true; $0.note = nil
            }
        case .heartbeat:
            store.updateIfPresent(host) { $0.lastHeard = now; $0.connected = true }
        case .error(let code):
            store.updateIfPresent(host) { $0.note = L("相手の Shepherd が要求を拒否（\(code)）", "the remote Shepherd refused (\(code))") }
        }
    }
}
