import Foundation

// MARK: - Watching the other Macs' boards (Rex stage 2, #39)
//
// Brings every other Mac's board to this one. The Macs to watch are the hosts in `rex hosts`
// (all of them, automatically); each is reached DIRECTLY over the tailnet — a BoardClient
// subscribes to <the MagicDNS name of the host's Rex endpoint>:boardTCPPort, where that Mac's
// Shepherd serves its board (TailscaleBoardEndpoint, which admits only the same tailnet user).
// Rex is still how a host is named and recognized (`rex -S <label> whoami` tells a label that
// is really this Mac), and how its panes are focused / typed into (`rex -S <label> focus|send`).
// A dropped or refused connection is retried with backoff. Every remote rex call uses
// `-S <host label>` — never REX_SERVER, which falls back to the local server when unreachable
// (rex skill pitfall).

var shepherdSupportDir: String {
    let base = NSSearchPathForDirectoriesInDomains(.applicationSupportDirectory, .userDomainMask, true).first
        ?? (NSHomeDirectory() as NSString).appendingPathComponent("Library/Application Support")
    return (base as NSString).appendingPathComponent("Shepherd")
}

// `rex hosts --json` → each labelled host and the host name of its first http(s) endpoint — the
// Tailscale MagicDNS name of that Mac (measured 2026-12-21: {"home":…,"hosts":[{"host":{"label",
// "endpoints":["https://<name>.<tailnet>.ts.net"],…},"from":…}]}). Unlabelled hosts are skipped —
// the label is how every later call addresses one. address nil = no network endpoint (not
// reachable over the tailnet).
func parseRexHosts(_ out: String) -> [(label: String, address: String?)]? {
    guard let d = out.data(using: .utf8),
          let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
          let hosts = obj["hosts"] as? [[String: Any]] else { return nil }
    return hosts.compactMap { h in
        guard let host = h["host"] as? [String: Any], let label = host["label"] as? String, !label.isEmpty else { return nil }
        let address = (host["endpoints"] as? [String] ?? []).lazy.compactMap { URL(string: $0) }
            .first { ["http", "https"].contains($0.scheme ?? "") && $0.host != nil }?.host
        return (label, address)
    }
}

// After a connection attempt ends: how many failures in a row, and how long to wait before the
// next one (5 s doubling, capped at 5 min). One that ran a minute or more was healthy — it starts
// the count over instead of inheriting a long wait.
func remoteRetryAfter(previousFailures: Int, ranFor: TimeInterval) -> (failures: Int, delay: TimeInterval) {
    let failures = ranFor >= 60 ? 1 : previousFailures + 1
    return (failures, min(300, 5 * pow(2, Double(failures - 1))))
}

// Is a host label this Mac? nil = can't tell (our own `rex whoami` gave neither host id nor
// instance id): the caller must neither decide nor cache — treating it as "not self" would watch
// this Mac's own board and show every local card twice. The host id is the identity; an older rex
// without one is compared by server instance id instead. A host that reports no id while we have
// one isn't us.
func remoteSelfDecision(remoteHostId: String?, localHostId: String?,
                        remoteInstanceId: String? = nil, localInstanceId: String? = nil) -> Bool? {
    if let localHostId { return remoteHostId == localHostId }
    if let localInstanceId { return remoteInstanceId == localInstanceId }
    return nil
}

// How long a host check holds: a decided self / not-self answer 10 min; an unreachable host
// (isSelf nil) 90 s — each retry is a `rex -S <host> whoami` that can take its full 5 s timeout.
func remoteCheckFresh(isSelf: Bool?, at: Date, now: Date) -> Bool {
    now.timeIntervalSince(at) < (isSelf == nil ? 90 : 600)
}

// The watcher's state that must be reachable without its serial queue — that queue can be busy
// for seconds with `rex` calls, and the app's quit must not wait behind it. Lock-guarded: shutting
// down, and whether a reconcile is queued or running (ticks coalesce into it).
final class RemoteWatchControl {
    private let lock = NSLock()
    private var shuttingDown = false
    private var reconcileClaimed = false
    private var rerunRequested = false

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

    func shutDown() { lock.lock(); shuttingDown = true; lock.unlock() }
}

final class RemoteBoardWatcher {
    let store: RemoteBoardStore
    private let queue = DispatchQueue(label: "shepherd.remote.watcher")
    private struct Watch {
        let client: BoardClient
        var startedAt = Date.distantPast
        var failures = 0
        var notBefore = Date.distantPast
    }
    private var watches: [String: Watch] = [:]
    private var hosts: (list: [(label: String, address: String?)], at: Date)?
    private var localHostId: String?
    private var localInstanceId: String?   // fallback self identity for a rex whoami without host_id
    private var loggedNoIdentity = false
    // host label → (is it this Mac?, when checked); isSelf nil = unreachable then (negative cache,
    // remoteCheckFresh). A label can point back at this Mac when Macs share a Rex home (every device
    // following it sees the same host list).
    private var selfCheck: [String: (isSelf: Bool?, at: Date)] = [:]
    private let control = RemoteWatchControl()

    init(store: RemoteBoardStore) {
        self.store = store
    }

    // Called from the 30 s fallback timer, at launch and after a connection ends. All work on the
    // watcher queue; a tick while a reconcile is pending or running isn't queued behind it, but asks
    // for one follow-up run after it (coalesced) — a backoff retry that fires mid-reconcile isn't lost.
    func tick() {
        guard control.claimReconcile() else { return }
        queue.async {
            repeat { self.reconcile() } while self.control.finishReconcile()
        }
    }

    // App quit, on the main thread: never touches the watcher queue (a reconcile may be mid-`rex`
    // call). Only flags the shutdown — the clients are plain sockets the kernel closes on exit, so
    // the quit can't hang on them.
    func stopAll() {
        control.shutDown()
    }

    private func reconcile() {
        guard !control.isShuttingDown, rexBin != nil else { return }
        let now = Date()
        if hosts == nil || now.timeIntervalSince(hosts!.at) > 120 {
            if let out = rexCommand(["hosts", "--json"], server: nil, timeout: 10), let list = parseRexHosts(out) {
                hosts = (list, now)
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
        // this Mac: decide nothing and connect nothing, but still stop / clean up below.
        let identityKnown = localHostId != nil || localInstanceId != nil
        if !identityKnown && !loggedNoIdentity {
            loggedNoIdentity = true
            FileHandle.standardError.write("remote: local rex whoami has no host_id / instance_id — self-detection unavailable, not watching other Macs\n".data(using: .utf8)!)
        }
        let list = hosts?.list ?? []
        // Whoami every host whose check is stale, concurrently: one unreachable host costs its 5 s
        // timeout once, not once per host in a row.
        let due = !identityKnown ? [] : list.map { $0.label }.filter { l in
            selfCheck[l].map { !remoteCheckFresh(isSelf: $0.isSelf, at: $0.at, now: now) } ?? true
        }
        var answers = [(hostId: String?, instanceId: String?)?](repeating: nil, count: due.count)
        let answersLock = NSLock()
        DispatchQueue.concurrentPerform(iterations: due.count) { i in
            let id = rexCommand(["whoami", "--json"], server: nil, host: due[i], timeout: 5)
                .flatMap(parseRexWhoami).map { (hostId: $0.hostId, instanceId: $0.instanceId) }   // nil = unreachable
            answersLock.lock(); answers[i] = id; answersLock.unlock()
        }
        for (i, label) in due.enumerated() {
            let isSelf = answers[i].flatMap {
                remoteSelfDecision(remoteHostId: $0.hostId, localHostId: localHostId,
                                   remoteInstanceId: $0.instanceId, localInstanceId: localInstanceId)
            }
            selfCheck[label] = (isSelf, now)
        }
        var wanted: [String: String] = [:]   // label → address
        var keep = Set<String>()             // store entries to keep: wanted + labels shown with a reason
        for (label, address) in list {
            let isSelf = selfCheck[label]?.isSelf
            if isSelf == true { continue }
            // Unreachable over Rex: a running watch keeps going (its own retries cover it); a host
            // never reached yet gets its section with the reason, and is retried once the negative
            // cache lapses.
            if isSelf == nil && watches[label] == nil {
                store.update(label) {
                    $0.note = identityKnown ? L("Rex で接続できません", "unreachable over Rex")
                                            : L("自分の Mac か判別できません", "can't tell if this is this Mac")
                }
                keep.insert(label)
                continue
            }
            guard let address else {
                store.update(label) { $0.note = L("Tailscale のアドレスがありません", "no Tailscale address in rex hosts") }
                keep.insert(label)
                continue
            }
            wanted[label] = address
        }
        keep.formUnion(wanted.keys)
        // Stop a host that's gone from the list (or turned out to be this Mac), and one whose
        // address changed (it is recreated below).
        for (label, w) in watches where wanted[label] != w.client.address {
            w.client.disconnect()
            watches[label] = nil
        }
        store.retain(keep)
        for (host, address) in wanted {
            if watches[host] == nil {
                let client = BoardClient(host: host, address: address, port: boardTCPPort, store: store)
                client.onEnd = { [weak self, weak client] heard in
                    self?.queue.async { self?.ended(host, client: client, heard: heard) }
                }
                watches[host] = Watch(client: client)
            }
            guard var w = watches[host] else { continue }
            let at = Date()   // fresh time: `now` predates the slow rex calls above
            if !w.client.isActive {
                guard at >= w.notBefore else { continue }
                w.startedAt = at
                watches[host] = w
                store.update(host) { $0.note = $0.lastHeard == nil ? L("接続中…", "connecting…") : $0.note }
                w.client.connect()
            } else if remoteBoardStale(lastHeard: store.state(for: host)?.lastHeard, now: at),
                      at.timeIntervalSince(w.startedAt) > remoteBoardStaleAfter {
                w.client.disconnect()   // wedged subscription (remote slept mid-stream): next tick resubscribes
            }
        }
    }

    // A connection ended (on the watcher queue). One that heard the board reconnects promptly with
    // a clean slate; one that never did backs off (remoteRetryAfter) and says why on the host's bar,
    // unless the remote's own refusal is already there.
    private func ended(_ host: String, client: BoardClient?, heard: Bool) {
        guard !control.isShuttingDown, var w = watches[host], w.client === client else { return }
        var delay: TimeInterval = 1
        if heard {
            w.failures = 0
            w.notBefore = Date()
        } else {
            let next = remoteRetryAfter(previousFailures: w.failures, ranFor: Date().timeIntervalSince(w.startedAt))
            w.failures = next.failures
            w.notBefore = Date().addingTimeInterval(next.delay)
            delay = next.delay
            store.updateIfPresent(host) {
                if $0.note?.hasPrefix(L("相手の Shepherd", "the remote Shepherd")) != true {
                    $0.note = L("Tailscale で接続できません — 再試行します", "can't connect over Tailscale — retrying")
                }
            }
        }
        watches[host] = w
        queue.asyncAfter(deadline: .now() + delay + 0.1) { [weak self] in self?.tick() }
    }
}
