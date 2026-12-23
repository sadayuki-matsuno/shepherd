import AppKit
import SystemConfiguration

// Rex stage 2 (#39): this Mac's board goes out on board.sock and, to the other Macs, on TCP over
// Tailscale (BoardServer + TailscaleBoardEndpoint, which also writes board-endpoint.json); every
// other Mac in `rex hosts` comes in directly over the tailnet, at the addresses its own
// board-endpoint.json names (RemoteBoardWatcher → BoardClient → RemoteBoardStore). Remote rows get
// one collapsible section per host, below the local sessions board — never mixed into the local
// repo columns. They can be displayed, clicked (`rex -S <host> focus`) and replied to
// (`rex -S <host> send`); everything that needs the session's own pid / cwd / terminal is off.
extension AppDelegate {
    // Launch: serve, watch, and repaint on whatever the clients hear. Fixture mode (the demo board /
    // SHEPHERD_DUMP) neither serves nor watches — the demo must not publish to, or show, real Macs.
    func startRemoteBoards() {
        RemoteBoardStore.shared.onChange = { [weak self] in
            DispatchQueue.main.async { self?.scheduleRemoteRebuild() }
        }
        guard !routineFixtureMode else { return }
        var name = [CChar](repeating: 0, count: 256)
        let host = gethostname(&name, name.count) == 0 ? String(cString: name) : "unknown"
        // `host` stays the hostname (peers de-dup on it); the Computer Name is what a viewer shows.
        let server = BoardServer(path: (shepherdSupportDir as NSString).appendingPathComponent("board.sock"),
                                 hostName: host, displayName: SCDynamicStoreCopyComputerName(nil, nil) as String?)
        // The write op (the iPhone app, stage 3): the same delivery as the HUD's reply — the daemon's
        // `reply` for a background worker, deliverText (zellij / Rex) otherwise. Runs on the
        // server's send queue; the board then refreshes so the phone sees the state flip.
        server.sender = { [weak self] row, route, text in
            guard let self else { return false }
            let ok = route == .daemon ? daemonReply(short: shortSessionId(row.sessionId), text: text)
                                      : self.deliverText(text, to: row)
            DispatchQueue.main.async { self.refresh() }
            return ok
        }
        server.peers = { boardPeersPayload(RemoteBoardStore.shared.all()) }
        if !server.start() {
            FileHandle.standardError.write("board: couldn't serve \(server.path)\n".data(using: .utf8)!)
        }
        boardServer = server   // published to either way: the Tailscale listener needs no unix socket
        let endpoint = TailscaleBoardEndpoint(server: server)
        tailscaleEndpoint = endpoint
        // The rex-forward relay's local sockets (an earlier build of stage 2) are gone for good.
        try? FileManager.default.removeItem(atPath: (shepherdSupportDir as NSString).appendingPathComponent("remote"))
        if rexBin != nil {
            remoteWatcher = RemoteBoardWatcher(store: .shared, selfUser: { [weak endpoint] in endpoint?.selfUserId })
        }
        tickRemoteBoards()
    }

    // Launch + the 30 s fallback timer: keep the Tailscale listener in step and (re)connect to the
    // other Macs. Both do their work off the main thread.
    func tickRemoteBoards() {
        tailscaleEndpoint?.tick()
        remoteWatcher?.tick()
    }

    func stopRemoteBoards() {
        remoteWatcher?.stopAll()
        tailscaleEndpoint?.stop()   // board-endpoint.json must not outlive the listener
        boardServer?.stop()
    }

    // A remote push lands between refreshes: repaint from the cached local rows instead of running a
    // whole fetch. Debounced (a host's snapshot + a heartbeat can arrive back to back).
    func scheduleRemoteRebuild() {
        remoteRebuildWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.updateReplyWaiting(rows: (self.lastRows ?? []) + self.displayedRemoteRows)
            self.updateStatusItem()
            if self.canRebuildNow() { self.rebuild(rows: self.lastRows) }
        }
        remoteRebuildWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    // The hosts to draw, sorted by label. SHEPHERD_FAKE_REMOTE=1 swaps in invented rows (staged
    // captures — works in fixture mode too); otherwise fixture mode draws none.
    var displayedRemoteBoards: [(host: String, state: RemoteBoardState)] {
        if ProcessInfo.processInfo.environment["SHEPHERD_FAKE_REMOTE"] != nil {
            return fakeRemoteBoards().map {
                ($0.host, RemoteBoardState(rows: $0.rows, hostName: "studio.local", lastHeard: Date(), connected: true))
            }
        }
        if routineFixtureMode { return [] }
        return RemoteBoardStore.shared.all().sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
    }

    // Every remote row that is current (not stale) — for the menu-bar badge and the reply-waiting
    // state. A stale host's rows are a frozen picture; they must not raise attention.
    var displayedRemoteRows: [AgentRow] {
        let now = Date()
        return displayedRemoteBoards.filter { !remoteBoardStale(lastHeard: $0.state.lastHeard, now: now) }
            .flatMap { $0.state.rows }
    }

    func toggleRemoteHost(_ host: String) {
        if remoteHostsCollapsed.contains(host) { remoteHostsCollapsed.remove(host) } else { remoteHostsCollapsed.insert(host) }
        defaults.set(Array(remoteHostsCollapsed), forKey: "remoteHostsCollapsed")
        rebuild(rows: lastRows)
    }

    // One section per host: a bar (host label + count; connection / staleness on the right; the
    // blocked / working summary when folded) and, open, that host's rows in repo columns. A stale
    // host's columns dim as a whole.
    func remoteSectionViews() -> [NSView] {
        let now = Date()
        var out: [NSView] = []
        for (host, state) in displayedRemoteBoards {
            let rows = applyFilter(state.rows)
            let stale = remoteBoardStale(lastHeard: state.lastHeard, now: now)
            let collapsed = remoteHostsCollapsed.contains(host)
            let toggle = badge("\(host) — \(rows.count)", symbol: collapsed ? "chevron.right" : "chevron.down",
                               fg: Cat.subtext, bg: .clear,
                               tip: L("\(host)（Tailscale 経由の別の Mac）のセッションを開閉",
                                      "collapse / expand the sessions on \(host) (another Mac, over Tailscale)")) { [weak self] in
                self?.toggleRemoteHost(host)
            }
            var accessories: [NSView] = []
            let icon = NSImageView(image: symbolImage("desktopcomputer", size: 11, color: Cat.overlay) ?? NSImage())
            accessories.append(withHoverTip(icon, L("別の Mac（Rex ホスト \(host)\(state.hostName.map { "・\($0)" } ?? "")）",
                                                    "another Mac (Rex host \(host)\(state.hostName.map { " · \($0)" } ?? ""))")))
            if state.lastHeard == nil {
                accessories.append(pill(state.note ?? L("未接続", "not connected"), color: Cat.overlay))
            } else if stale {
                let ago = agoText(now.timeIntervalSince(state.lastHeard!))
                accessories.append(pill(L("最終受信 \(ago)", "last heard \(ago)"), color: Cat.peach))
            }
            if collapsed {
                let blocked = rows.filter { $0.status == "blocked" }.count
                let working = rows.filter { $0.status == "working" }.count
                if blocked > 0 { accessories.append(pill(L("応答待ち \(blocked)", "needs input \(blocked)"), color: Cat.peach)) }
                if working > 0 { accessories.append(pill(L("作業中 \(working)", "working \(working)"), color: Cat.green)) }
            }
            out.append(sectionRow(toggle: toggle, accessories: accessories))
            guard !collapsed, !rows.isEmpty else { continue }
            let body = remoteColumnsView(groupByRepo(rows))
            if stale { body.alphaValue = 0.45 }
            out.append(body)
        }
        return out
    }

    // The host's repo groups packed into the board's columns, like the local board but read-only:
    // no drop targets, no manual placement, no column actions.
    private func remoteColumnsView(_ sections: [RepoSection]) -> NSView {
        let colCount = effectiveColumns
        var byKey: [String: RepoSection] = [:]
        for s in sections { byKey[repoGroupKey(s)] = s }
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .top
        row.spacing = 12
        for keys in layoutColumns(sections, colCount: colCount) {
            let col = NSStackView()
            col.orientation = .vertical
            col.alignment = .leading
            col.spacing = 8
            col.setHuggingPriority(NSLayoutConstraint.Priority(999), for: .vertical)   // see rowView's inner
            for key in keys {
                if let s = byKey[key] { col.addArrangedSubview(sectionColumnView(s, manual: false, remote: true)) }
            }
            // Top-pinned in a wrapper, like columnsView: a column placed straight into the row stack
            // is stretched to the tallest column's height, and the stack hands that extra height to
            // its lowest-hugging arranged view — one card grew 2.5x with blank space under its title.
            // bottom ≤ lets the wrapper take the row height while the column keeps its fitting height.
            let wrap = NSView()
            wrap.translatesAutoresizingMaskIntoConstraints = false
            col.translatesAutoresizingMaskIntoConstraints = false
            wrap.addSubview(col)
            NSLayoutConstraint.activate([
                col.topAnchor.constraint(equalTo: wrap.topAnchor),
                col.leadingAnchor.constraint(equalTo: wrap.leadingAnchor),
                col.trailingAnchor.constraint(equalTo: wrap.trailingAnchor),
                col.bottomAnchor.constraint(lessThanOrEqualTo: wrap.bottomAnchor),
                wrap.widthAnchor.constraint(equalToConstant: columnWidth),
            ])
            row.addArrangedSubview(wrap)
        }
        return row
    }
}
