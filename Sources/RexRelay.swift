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
    // host label → (is it this Mac?, when checked). A label can point back at this Mac when Macs
    // share a Rex home (every device following it sees the same host list).
    private var selfCheck: [String: (isSelf: Bool, at: Date)] = [:]
    private var shuttingDown = false

    init(store: RemoteBoardStore, socketDir: String) {
        self.store = store
        self.socketDir = socketDir
    }

    // Called from the 30 s fallback timer (and at launch). All work on the relay queue.
    func tick() { queue.async { self.reconcile() } }

    // App quit: stop every forward (SIGTERM — rex closes its blocks) and wait briefly — bounded, so
    // a forward that ignores the signal can't hang the quit (it is an orphan the next launch kills).
    func stopAll() {
        queue.sync {
            shuttingDown = true
            for (_, f) in forwards { f.client.disconnect(); f.process?.terminate() }
            let deadline = Date().addingTimeInterval(2)
            while Date() < deadline, forwards.values.contains(where: { $0.process?.isRunning == true }) {
                usleep(50_000)
            }
            forwards = [:]
        }
    }

    private func reconcile() {
        guard !shuttingDown, rexBin != nil else { return }
        let now = Date()
        if hosts == nil || now.timeIntervalSince(hosts!.at) > 120 {
            if let out = rexCommand(["hosts", "--json"], server: nil, timeout: 10), let labels = parseRexHosts(out) {
                hosts = (labels, now)
            } else if hosts == nil {
                return   // rex not answering yet — try again next tick
            }
        }
        if localHostId == nil {
            localHostId = rexCommand(["whoami", "--json"], server: nil, timeout: 5).flatMap(parseRexWhoami)?.hostId
        }
        var wanted: [String] = []
        for label in hosts?.labels ?? [] {
            if let c = selfCheck[label], now.timeIntervalSince(c.at) < 600 {
                if !c.isSelf { wanted.append(label) }
                continue
            }
            guard let who = rexCommand(["whoami", "--json"], server: nil, host: label, timeout: 5).flatMap(parseRexWhoami)
            else {
                // Unreachable now. A running forward keeps running (it reconnects by itself); a host
                // never reached yet gets its section with the reason, and is retried next tick.
                if forwards[label] != nil { wanted.append(label) }
                else { store.update(label) { $0.note = L("Rex で接続できません", "unreachable over Rex") } }
                continue
            }
            let isSelf = who.hostId != nil && who.hostId == localHostId
            selfCheck[label] = (isSelf, now)
            if !isSelf { wanted.append(label) }
        }
        let plan = relayHostPlan(wanted: wanted, running: Array(forwards.keys))
        for host in plan.stop {
            forwards[host]?.client.disconnect()
            forwards[host]?.process?.terminate()
            forwards[host] = nil
            store.remove(host)
        }
        // A label that disappeared from rex hosts without ever getting a forward (unreachable) still
        // has a note-only section; drop it with the label.
        for host in store.all().keys where !(hosts?.labels ?? []).contains(host) && forwards[host] == nil {
            store.remove(host)
        }
        for host in wanted {
            if forwards[host] == nil {
                forwards[host] = Forward(client: BoardClient(host: host, socketPath: relaySocketPath(dir: socketDir, host: host),
                                                             store: store))
            }
            guard let f = forwards[host] else { continue }
            if f.process == nil {
                if now >= f.notBefore { start(host) }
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
            self?.queue.async {
                guard let self, !self.shuttingDown, self.forwards[host]?.process === proc else { return }
                let ranFor = Date().timeIntervalSince(self.forwards[host]?.startedAt ?? Date())
                FileHandle.standardError.write("relay \(host): forward exited \(proc.terminationStatus) after \(Int(ranFor))s\n".data(using: .utf8)!)
                self.forwards[host]?.process = nil
                self.failed(host, ranFor: ranFor, note: L("relay が停止 — 再接続を待っています", "relay stopped — retrying"))
            }
        }
        do { try p.run() } catch { failed(host, ranFor: 0, note: L("rex forward を起動できません", "couldn't start rex forward")); return }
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
        queue.asyncAfter(deadline: .now() + next.delay + 0.1) { [weak self] in self?.reconcile() }
    }
}
