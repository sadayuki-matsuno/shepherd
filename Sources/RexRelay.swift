import Foundation

// MARK: - Rex relay (Rex stage 2, #39)
//
// Brings every other Mac's board (BoardServer on that Mac) to this one. For each host in
// `rex hosts` (all of them, automatically) Shepherd keeps a child process
//   rex -S <host> forward new -s <shepherd-relay session> -L <local sock>:'~/Library/Application Support/Shepherd/board.sock'
// running: a local socket here (~/Library/Application Support/Shepherd/remote/<host>.sock) whose
// connections the remote server makes to that Mac's board socket. A BoardClient subscribes to it.
// `rex forward new` reconnects on its own when the link drops; if the process itself exits, it is
// restarted with backoff. Its tunnel block lives in a dedicated session on the remote host
// ("shepherd-relay", created when missing) so it doesn't land in the user's working session.
// Every remote call uses `-S <host label>` — never REX_SERVER, which falls back to the local server
// when unreachable (rex skill pitfall).

let relaySessionLabel = "shepherd-relay"
// The remote end, as rex expects it: a server path starting with ~/ is that account's home.
let boardSocketRemotePath = "~/Library/Application Support/Shepherd/board.sock"

var shepherdSupportDir: String {
    let base = NSSearchPathForDirectoriesInDomains(.applicationSupportDirectory, .userDomainMask, true).first
        ?? (NSHomeDirectory() as NSString).appendingPathComponent("Library/Application Support")
    return (base as NSString).appendingPathComponent("Shepherd")
}

// `rex hosts --json` → host labels (measured 2026-12-21: {"home":…,"hosts":[{"host":{"label",…},
// "from":…}]}). Unlabelled hosts are skipped — the label is how every later call addresses one.
func parseRexHosts(_ out: String) -> [String]? {
    guard let d = out.data(using: .utf8),
          let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
          let hosts = obj["hosts"] as? [[String: Any]] else { return nil }
    return hosts.compactMap { ($0["host"] as? [String: Any])?["label"] as? String }.filter { !$0.isEmpty }
}

// `rex ls --json` → the id of the session with this label, if any.
func rexSessionId(labeled label: String, in out: String) -> String? {
    guard let d = out.data(using: .utf8),
          let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
          let sessions = obj["sessions"] as? [[String: Any]] else { return nil }
    return sessions.first { $0["label"] as? String == label }?["session_id"] as? String
}

func relayForwardArgs(host: String, session: String, localSocket: String) -> [String] {
    ["--autostart=false", "-S", host, "forward", "new", "-s", session, "-L", "\(localSocket):\(boardSocketRemotePath)"]
}

// The local socket for a host: its label made file-safe (rex forbids ':' in a forward path, and a
// '/' would escape the directory). sun_path holds 103 bytes on macOS, so an overlong label keeps a
// prefix plus a stable hash.
func relaySocketPath(dir: String, host: String) -> String {
    let safe = String(host.map { $0.isLetter || $0.isNumber || "._-".contains($0) ? $0 : "-" })
    let path = (dir as NSString).appendingPathComponent(safe + ".sock")
    if path.utf8.count <= 103 { return path }
    var hash: UInt64 = 0xcbf29ce484222325   // FNV-1a
    for b in host.utf8 { hash = (hash ^ UInt64(b)) &* 0x100000001b3 }
    let tag = String(hash, radix: 16)
    let room = max(0, 103 - dir.utf8.count - 1 - ".sock".count - tag.count - 1)
    return (dir as NSString).appendingPathComponent(String(decoding: safe.utf8.prefix(room), as: UTF8.self) + "-" + tag + ".sock")
}

func relayHostPlan(wanted: [String], running: [String]) -> (start: [String], stop: [String]) {
    (wanted.filter { !running.contains($0) }, running.filter { !wanted.contains($0) }.sorted())
}

// After a forward process exits: how many failures in a row, and how long to wait before the next
// start (5 s doubling, capped at 5 min). One that ran a minute or more was healthy — it starts the
// count over instead of inheriting a long wait.
func relayAfterExit(previousFailures: Int, ranFor: TimeInterval) -> (failures: Int, delay: TimeInterval) {
    let failures = ranFor >= 60 ? 1 : previousFailures + 1
    return (failures, min(300, 5 * pow(2, Double(failures - 1))))
}

// A `rex forward new` an earlier Shepherd left running for this local socket (Shepherd was killed
// before it could stop its children). It holds the socket, so a new forward would fail; killing it
// lets the new one take over its tunnel block (re-running the same forward adopts the block).
func orphanForwardPids(_ psOut: String, localSocket: String) -> [Int32] {
    psOut.split(separator: "\n").compactMap { line in
        let t = line.trimmingCharacters(in: .whitespaces)
        guard let sp = t.firstIndex(of: " "), let pid = Int32(t[..<sp]) else { return nil }
        let cmd = t[sp...]
        return cmd.contains(" forward new ") && cmd.contains("-L \(localSocket):") ? pid : nil
    }
}

// Is a host label this Mac? nil = can't tell (our own `rex whoami` gave neither host id nor
// instance id): the caller must neither decide nor cache — treating it as "not self" would relay
// this Mac to itself and show every local card twice. The host id is the identity; an older rex
// without one is compared by server instance id instead. A host that reports no id while we have
// one isn't us.
func relaySelfDecision(remoteHostId: String?, localHostId: String?,
                       remoteInstanceId: String? = nil, localInstanceId: String? = nil) -> Bool? {
    if let localHostId { return remoteHostId == localHostId }
    if let localInstanceId { return remoteInstanceId == localInstanceId }
    return nil
}

// How long a host check holds: a decided self / not-self answer 10 min; an unreachable host
// (isSelf nil) 90 s — each retry is a `rex -S <host> whoami` that can take its full 5 s timeout.
func relayCheckFresh(isSelf: Bool?, at: Date, now: Date) -> Bool {
    now.timeIntervalSince(at) < (isSelf == nil ? 90 : 600)
}

// The relay's state that must be reachable without its serial queue — that queue can be busy for
// tens of seconds with `rex` calls, and the app's quit must not wait behind it. Lock-guarded:
// shutting down, whether a reconcile is queued or running (ticks coalesce into it), and the forward
// processes alive right now (so quit can terminate them directly).
final class RelayControl {
    private let lock = NSLock()
    private var shuttingDown = false
    private var reconcileClaimed = false
    private var rerunRequested = false
    private var children: [Process] = []

    var isShuttingDown: Bool { lock.lock(); defer { lock.unlock() }; return shuttingDown }

    // true = the caller enqueues a reconcile; false = one is already pending/running (a rerun is
    // remembered, so the request isn't lost), or we're quitting.
    func claimReconcile() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if shuttingDown { return false }
        if reconcileClaimed { rerunRequested = true; return false }
        reconcileClaimed = true
        return true
    }

    // true = a tick arrived meanwhile: run exactly one more reconcile (the claim stays held, so
    // further ticks coalesce into that one). Never after shutdown.
    func finishReconcile() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if rerunRequested && !shuttingDown { rerunRequested = false; return true }
        rerunRequested = false
        reconcileClaimed = false
        return false
    }

    // Track a started child. false = quit already began: the caller terminates it itself.
    func adopt(_ p: Process) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if shuttingDown { return false }
        children.append(p)
        return true
    }

    func release(_ p: Process) { lock.lock(); children.removeAll { $0 === p }; lock.unlock() }

    // Begin quitting; returns the children to terminate.
    func shutDown() -> [Process] {
        lock.lock(); defer { lock.unlock() }
        shuttingDown = true
        let all = children
        children = []
        return all
    }
}

final class RexRelay {
    let store: RemoteBoardStore
    let socketDir: String
    private let queue = DispatchQueue(label: "shepherd.relay")
    private struct Forward {
        var process: Process?
        var startedAt = Date.distantPast
        var failures = 0
        var notBefore = Date.distantPast
        let client: BoardClient
    }
    private var forwards: [String: Forward] = [:]
    private var hosts: (labels: [String], at: Date)?
    private var localHostId: String?
    private var localInstanceId: String?   // fallback self identity for a rex whoami without host_id
    private var loggedNoIdentity = false
    // host label → (is it this Mac?, when checked); isSelf nil = unreachable then (negative cache,
    // relayCheckFresh). A label can point back at this Mac when Macs share a Rex home (every device
    // following it sees the same host list).
    private var selfCheck: [String: (isSelf: Bool?, at: Date)] = [:]
    private let control = RelayControl()

    init(store: RemoteBoardStore, socketDir: String) {
        self.store = store
        self.socketDir = socketDir
    }

    // Called from the 30 s fallback timer, at launch and after a forward fails. All work on the relay
    // queue; a tick while a reconcile is pending or running isn't queued behind it, but asks for one
    // follow-up run after it (coalesced) — a backoff retry that fires mid-reconcile isn't lost.
    func tick() {
        guard control.claimReconcile() else { return }
        queue.async {
            repeat { self.reconcile() } while self.control.finishReconcile()
        }
    }

    // App quit, on the main thread: never touches the relay queue (a reconcile may be mid-`rex` call
    // for many seconds). Flags the shutdown, SIGTERMs every forward (rex closes its blocks) and waits
    // briefly — bounded, so a forward that ignores the signal can't hang the quit (it is an orphan the
    // next launch kills). A forward the running reconcile starts after this is killed by start().
    func stopAll() {
        let children = control.shutDown()
        for p in children { p.terminate() }
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline, children.contains(where: { $0.isRunning }) { usleep(50_000) }
    }

    private func reconcile() {
        guard !control.isShuttingDown, rexBin != nil else { return }
        let now = Date()
        if hosts == nil || now.timeIntervalSince(hosts!.at) > 120 {
            if let out = rexCommand(["hosts", "--json"], server: nil, timeout: 10), let labels = parseRexHosts(out) {
                hosts = (labels, now)
            } else if hosts == nil {
                return   // rex not answering yet — try again next tick
            }
        }
        if localHostId == nil && localInstanceId == nil,
           let me = rexCommand(["whoami", "--json"], server: nil, timeout: 5).flatMap(parseRexWhoami) {
            localHostId = me.hostId
            localInstanceId = me.instanceId
        }
        // Without our own host id (or the instance id of an older rex) no label can be told from
        // this Mac: decide nothing and start nothing, but still stop / clean up below.
        let identityKnown = localHostId != nil || localInstanceId != nil
        if !identityKnown && !loggedNoIdentity {
            loggedNoIdentity = true
            FileHandle.standardError.write("relay: local rex whoami has no host_id / instance_id — self-detection unavailable, not starting forwards\n".data(using: .utf8)!)
        }
        let labels = hosts?.labels ?? []
        // Whoami every host whose check is stale, concurrently: one unreachable host costs its 5 s
        // timeout once, not once per host in a row.
        let due = !identityKnown ? [] : labels.filter { l in selfCheck[l].map { !relayCheckFresh(isSelf: $0.isSelf, at: $0.at, now: now) } ?? true }
        var answers = [(hostId: String?, instanceId: String?)?](repeating: nil, count: due.count)
        let answersLock = NSLock()
        DispatchQueue.concurrentPerform(iterations: due.count) { i in
            let id = rexCommand(["whoami", "--json"], server: nil, host: due[i], timeout: 5)
                .flatMap(parseRexWhoami).map { (hostId: $0.hostId, instanceId: $0.instanceId) }   // nil = unreachable
            answersLock.lock(); answers[i] = id; answersLock.unlock()
        }
        for (i, label) in due.enumerated() {
            let isSelf = answers[i].flatMap {
                relaySelfDecision(remoteHostId: $0.hostId, localHostId: localHostId,
                                  remoteInstanceId: $0.instanceId, localInstanceId: localInstanceId)
            }
            selfCheck[label] = (isSelf, now)
        }
        var wanted: [String] = []
        var keep = Set<String>()   // store entries to keep: wanted + never-reached unreachable labels
        for label in labels {
            switch selfCheck[label]?.isSelf {
            case false?: wanted.append(label)
            case true?: break
            case nil:
                // Unreachable. A running forward keeps running (it reconnects by itself); a host
                // never reached yet gets its section with the reason, and is retried once the
                // negative cache lapses.
                if forwards[label] != nil { wanted.append(label) }
                else {
                    store.update(label) {
                        $0.note = identityKnown ? L("Rex で接続できません", "unreachable over Rex")
                                                : L("自分の Mac か判別できません", "can't tell if this is this Mac")
                    }
                    keep.insert(label)
                }
            }
        }
        keep.formUnion(wanted)
        let plan = relayHostPlan(wanted: wanted, running: Array(forwards.keys))
        for host in plan.stop {
            forwards[host]?.client.disconnect()
            forwards[host]?.process?.terminate()
            forwards[host] = nil
        }
        // Everything else goes: a stopped host, a label gone from rex hosts, and a label that once
        // showed "unreachable" but turned out to be this Mac.
        store.retain(keep)
        for host in wanted {
            if forwards[host] == nil {
                forwards[host] = Forward(client: BoardClient(host: host, socketPath: relaySocketPath(dir: socketDir, host: host),
                                                             store: store))
            }
            guard let f = forwards[host] else { continue }
            if f.process == nil {
                if Date() >= f.notBefore { start(host) }   // fresh time: `now` predates the slow rex calls above
            } else if !f.client.isActive {
                f.client.connect()
            } else if remoteBoardStale(lastHeard: store.state(for: host)?.lastHeard, now: now),
                      now.timeIntervalSince(f.startedAt) > remoteBoardStaleAfter {
                f.client.disconnect()   // wedged subscription (remote slept mid-stream): next tick resubscribes
            }
        }
    }

    private func start(_ host: String) {
        guard let rex = rexBin, var f = forwards[host] else { return }
        let local = f.client.socketPath
        // The relay session on the remote host: found by label, created once when missing.
        var session = rexCommand(["ls", "--json"], server: nil, host: host, timeout: 10)
            .flatMap { rexSessionId(labeled: relaySessionLabel, in: $0) }
        if session == nil {
            rexCommand(["session", "new", relaySessionLabel], server: nil, host: host, timeout: 15)
            session = rexCommand(["ls", "--json"], server: nil, host: host, timeout: 10)
                .flatMap { rexSessionId(labeled: relaySessionLabel, in: $0) }
        }
        guard let session else { failed(host, ranFor: 0, note: L("relay セッションを作れません", "couldn't set up the relay session")); return }
        if let ps = runCommand(["/bin/ps", "-axo", "pid=,command="]) {
            let orphans = orphanForwardPids(ps, localSocket: local)
            for pid in orphans { kill(pid, SIGTERM) }
            if !orphans.isEmpty { usleep(500_000) }
        }
        try? FileManager.default.createDirectory(atPath: socketDir, withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: rex)
        p.arguments = relayForwardArgs(host: host, session: session, localSocket: local)
        p.environment = childProcessEnvironment()
        p.currentDirectoryURL = URL(fileURLWithPath: "/")
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice   // stderr is inherited: errors land in Shepherd's log
        p.terminationHandler = { [weak self] proc in
            self?.control.release(proc)
            self?.queue.async {
                guard let self, !self.control.isShuttingDown, self.forwards[host]?.process === proc else { return }
                let ranFor = Date().timeIntervalSince(self.forwards[host]?.startedAt ?? Date())
                FileHandle.standardError.write("relay \(host): forward exited \(proc.terminationStatus) after \(Int(ranFor))s\n".data(using: .utf8)!)
                self.forwards[host]?.process = nil
                self.failed(host, ranFor: ranFor, note: L("relay が停止 — 再接続を待っています", "relay stopped — retrying"))
            }
        }
        do { try p.run() } catch { failed(host, ranFor: 0, note: L("rex forward を起動できません", "couldn't start rex forward")); return }
        // Quit began while this reconcile was busy: stopAll() has already collected the children.
        guard control.adopt(p) else { p.terminate(); return }
        f.process = p
        f.startedAt = Date()
        forwards[host] = f
        store.update(host) { $0.note = $0.lastHeard == nil ? L("接続中…", "connecting…") : $0.note }
        // The forward needs a moment to create its socket; try then, and again a bit later.
        for delay in [2.0, 6.0] {
            queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, let f = self.forwards[host], f.process === p, !f.client.isActive else { return }
                f.client.connect()
            }
        }
    }

    private func failed(_ host: String, ranFor: TimeInterval, note: String) {
        guard var f = forwards[host] else { return }
        let next = relayAfterExit(previousFailures: f.failures, ranFor: ranFor)
        f.failures = next.failures
        f.notBefore = Date().addingTimeInterval(next.delay)
        forwards[host] = f
        store.update(host) { $0.note = note }
        queue.asyncAfter(deadline: .now() + next.delay + 0.1) { [weak self] in self?.tick() }
    }
}
