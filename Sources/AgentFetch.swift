import Foundation

// Every Claude Code session on this machine, from Claude Code's own bookkeeping — no status hook
// (2026-07-10). Four native sources, each answering what only it can:
//   • `claude agents --json --all` — which sessions exist, live or finished (the finished background
//     records live nowhere else). The one subprocess in this function.
//   • ~/.claude/sessions/<pid>.json — the live status a session writes about itself, fresher than the
//     CLI's 5s cache, with `waiting` + why (SessionsRegistry).
//   • the cc-daemon control socket — for background workers: their real state, what they're doing
//     this turn (`detail`), and what a blocked one needs to be told (DaemonControl).
//   • the session's own process env, via `ps` — where it lives (zellij session + pane, Rex pane) and who
//     spawned it. One `ps` for every row.
// Everything else (model, context %, deliverable links, title, subagents, API errors) comes out of
// the transcript. Each source is additive: any of them can be missing and the board degrades.
// Last good per-session Rex block listings, keyed by REX_SERVER ("" = default) then session id.
// Own lock: fetchAgents may already hold factsLock (non-recursive); subprocess IO stays outside it.
private var rexBlocksCache: [String: [String: [String: String?]]] = [:]
private let rexBlocksCacheLock = NSLock()

func fetchAgents() -> [AgentRow] {
    var claudeEntries: [ClaudeAgentEntry] = []
    let probe = DispatchGroup()
    probe.enter()
    DispatchQueue.global(qos: .userInitiated).async {
        claudeEntries = claudeAgentsList() ?? []
        probe.leave()
    }

    var daemonBySession: [String: DaemonJob] = [:]
    for job in daemonJobs() ?? [] { daemonBySession[job.sessionId] = job }

    // Sessions started with CLAUDE_CONFIG_DIR keep their registry (and transcripts) under that dir;
    // discoveredConfigDirs finds the dirs in use, and the scan tags each entry with the one it came
    // from — which is also what points transcript reads at the right projects/ tree (transcriptDir).
    let registry = readSessionsRegistry(configDirs: discoveredConfigDirs())
    var registryBySession: [String: SessionRegistryEntry] = [:]
    for e in registry { registryBySession[e.sessionId] = e }

    let now = Date()
    probe.wait()
    // `claude agents` reads only its own config dir, so a session under another one is absent from
    // the CLI list and would never get a row (verified 2026-08-23). Build its entry from the
    // registry file instead — every other fact still comes from the transcript, which transcriptDir
    // resolves into that config dir. Purely additive: entries the CLI did list are untouched, and a
    // session in the default dir is never synthesized. `rawStatus` stays nil on purpose — the
    // registry's vocabulary (waiting / shell) isn't the CLI's, and the registry overlay in buildRow
    // already speaks for this row.
    let listed = Set(claudeEntries.map { $0.sessionId })
    for e in registry where e.configDir != nil && !listed.contains(e.sessionId) {
        claudeEntries.append(ClaudeAgentEntry(
            sessionId: e.sessionId, shortId: shortSessionId(e.sessionId),
            isBackground: e.kind == "background", pid: e.pid,
            rawStatus: nil, rawState: nil,
            // `name` only for an interactive entry. ClaudeAgentEntry reads a BACKGROUND name as the
            // AI work title (that is what the CLI puts there), but the registry's is a derived
            // session name like "shepherd-c3" — passing it through would print that as the card's
            // activity line, ahead of the transcript's real ai-title. An interactive name is used as
            // the label, which is what it is.
            name: e.kind == "background" ? nil : e.name,
            cwd: e.cwd, startedAt: e.startedAt))
    }
    let envs = processEnvironments(pids: claudeEntries.compactMap { $0.pid })

    // Where each session's transcripts live, keyed by what the session ITSELF says: its
    // CLAUDE_CONFIG_DIR. The registry scan already published a map keyed by the directory each file
    // was READ from, which is right until two config dirs share one sessions directory — a
    // `sessions` symlinked to the default's puts the file in the default dir while `projects/`
    // stays behind, and every transcript fact (model, context, title, turn state) then resolves to
    // a path that doesn't exist (measured 2026-08-23 on a live setup). The env wins where both
    // speak. Published before the concurrent builders start, since they read it.
    var envConfigDirs: [String: String] = [:]
    for e in claudeEntries {
        guard let pid = e.pid, let dir = envFacts(envs[pid] ?? [:], isBackground: e.isBackground).configDir
        else { continue }
        envConfigDirs[e.sessionId] = (dir as NSString).appendingPathComponent("projects")
    }
    if !envConfigDirs.isEmpty {
        projectsDirLock.lock()
        for (sid, dir) in envConfigDirs { sessionProjectsDirs[sid] = dir }
        projectsDirLock.unlock()
    }

    // Ancestry snapshot, fetched once per refresh and only when some session carries zellij vars
    // alongside TERM_PROGRAM=vscode or REX_BLOCK — the combinations env facts can't classify alone
    // (a VSCode / Rex cold-started from a zellij pane leaks ZELLIJ_* into its terminals, while zellij
    // can genuinely run inside either; measured 2026-07-11, see resolveBackend).
    let ancestryTable: [Int32: (ppid: Int32, comm: String)] =
        envs.values.contains(where: {
            $0["ZELLIJ_SESSION_NAME"] != nil && ($0["TERM_PROGRAM"] == "vscode" || $0["REX_BLOCK"] != nil)
        }) ? processTable() : [:]

    // Live Rex blocks, per distinct REX_SERVER per refresh (`rex ls` for the sessions, then one
    // `rex block ls -s` per session — it lists exactly one session, run in parallel with a short
    // timeout so a wedged server costs ~one timeout, not N), and only when some session carries
    // REX_BLOCK. A pane's REX_BLOCK is inherited by anything started from it, so only a block its
    // server lists right now counts as a home (resolveBackend). A session whose listing fails
    // reuses its last good blocks (mergeRexSessionBlocks). If `rex ls` itself fails the server is
    // treated as down — no entries, cache for it dropped — because a down server really has no
    // live blocks; reusing the cache would keep rows on a dead pane.
    // (A `let`: the concurrent row builders below read it.)
    let rexBlocks: [String: String?] = {
        var live: [String: String?] = [:]
        let servers = Set(envs.values.compactMap { $0["REX_BLOCK"] != nil ? ($0["REX_SERVER"] ?? "") : nil })
        // Servers no row references any more can't be re-validated; drop their cache so a long-dead
        // block can't resurrect when the server shows up again.
        rexBlocksCacheLock.lock()
        rexBlocksCache = rexBlocksCache.filter { servers.contains($0.key) }
        rexBlocksCacheLock.unlock()
        for server in servers {
            let serverArg = server.isEmpty ? nil : server
            guard let out = rexCommand(["ls", "--json"], server: serverArg, timeout: 5),
                  let sessions = parseRexSessions(out) else {
                rexBlocksCacheLock.lock(); rexBlocksCache[server] = nil; rexBlocksCacheLock.unlock()
                continue
            }
            var listed: [String: [String: String?]] = [:]
            let listedLock = NSLock()
            DispatchQueue.concurrentPerform(iterations: sessions.count) { i in
                guard let out = rexCommand(["block", "ls", "-s", sessions[i], "--json"], server: serverArg, timeout: 5),
                      let blocks = parseRexBlocks(out) else { return }
                listedLock.lock(); listed[sessions[i]] = blocks; listedLock.unlock()
            }
            rexBlocksCacheLock.lock()
            let merged = mergeRexSessionBlocks(cached: rexBlocksCache[server] ?? [:], sessions: sessions, listed: listed)
            rexBlocksCache[server] = merged.cache
            rexBlocksCacheLock.unlock()
            live.merge(merged.live) { a, _ in a }
        }
        return live
    }()

    func buildRow(_ e: ClaudeAgentEntry) -> AgentRow {
        let cwd = e.cwd
        let job = daemonBySession[e.sessionId]
        let reg = registryBySession[e.sessionId]
        let env = envFacts(e.pid.flatMap { envs[$0] } ?? [:], isBackground: e.isBackground)
        // No ancestry snapshot (or no pid to look up) = "unknown", per resolveBackend's contract —
        // nil and false resolve the same today, but the distinction keeps the contract honest.
        let backend = resolveBackend(
            zellijSession: env.zellijSession, termProgram: env.termProgram,
            underZellij: ancestryTable.isEmpty ? nil
                : e.pid.map { zellijDescendant(pid: $0, table: ancestryTable) },
            entrypoint: reg?.entrypoint,
            rexBlockLive: env.rexBlock.map { rexBlocks[$0] != nil } ?? false)
        // The zellij vars a non-zellij verdict leaves behind are the rejected leak — a pane the
        // session doesn't live in. Cleared here so sendable/jump/capture never target it.
        let zellijSession = backend == .zellij ? env.zellijSession : nil
        let zellijPaneId = backend == .zellij ? env.zellijPaneId : nil

        // The daemon watches its worker directly; the registry is the session's own account of
        // itself; the CLI is a 5s-cached snapshot with no word for blocked. First opinion wins
        // (liveStatus — shared with claudeAgentRow so the two can't drift).
        var status = liveStatus(daemon: job, registry: reg, cli: e)
        // A prompt dismissed with Ctrl+C leaves a finished record frozen at blocked; the transcript
        // proves it was answered. Never applied while a live source still sees the prompt open — a
        // background worker's transcript lags a turn behind, so it would clear a real block.
        if status == "blocked", !liveBlocked(job: job, registry: reg),
           blockedResolved(cwd: cwd, sessionId: e.sessionId) { status = "idle" }
        // A VS Code extension session (entrypoint "claude-vscode") never writes a registry status, so
        // no live source ever reports blocked — yet its transcript records the open AskUserQuestion /
        // ExitPlanMode like any session. Surface that as blocked; and on the other axis, "working vs
        // idle" from the transcript's turn shape. Never for a daemon row — its transcript lags a turn
        // (statusAfterTranscriptFallback). Gated to `unknown`:
        // a session whose registry / CLI / daemon spoke is already classified — this keeps a normal
        // interactive session (whose registry advances waiting→busy on an answer, possibly before the
        // transcript's answering record flushes) from flickering back to blocked.
        status = statusAfterTranscriptFallback(
            status, hasJob: job != nil,
            pending: { blockedPending(cwd: cwd, sessionId: e.sessionId) },
            turnActive: { transcriptTurnActive(cwd: cwd, sessionId: e.sessionId) })
        // A turn that died on an API error leaves the session idle with nothing running; the
        // transcript's synthetic error message is the same event the StopFailure hook reported.
        if status == "idle", transcriptErrored(cwd: cwd, sessionId: e.sessionId) { status = "error" }

        // On the FIRST sighting of a status, age it from the session's own clock (the registry's
        // status-change time, else the transcript's mtime) so a session already running when
        // Shepherd launched shows its true age instead of "just now".
        let key = "sess:\(e.sessionId)"
        factsLock.lock()
        if statusSeen[key]?.status != status {
            statusSeen[key] = (status, reg?.updatedAt ?? transcriptMtime(cwd: cwd, sessionId: e.sessionId) ?? now)
        }
        let statusSince = statusSeen[key]!.at
        factsLock.unlock()

        let ctx = transcriptCtx(cwd: cwd, sessionId: e.sessionId)
        // The registry's startedAt is this PROCESS's start (a resume re-uses the transcript with a
        // new process) — monitors from before it died with the old process (sessionTaskMarks).
        let marks = sessionTaskMarks(
            transcriptTaskState(cwd: cwd, sessionId: e.sessionId, registryStatus: reg?.status),
            status: status, hasJob: job != nil, processStartedAt: reg?.startedAt ?? e.startedAt)
        let g = cwd.isEmpty ? GitFacts(isWorktree: false) : gitFacts(cwd: cwd)
        let dirName = (cwd as NSString).lastPathComponent
        let parentName = ((cwd as NSString).deletingLastPathComponent as NSString).lastPathComponent

        var issueNo: Int? = nil
        if let b = g.branch { issueNo = firstMatchInt("issue(\\d+)", in: b) }
        if issueNo == nil { issueNo = firstMatchInt("#(\\d+)", in: dirName) }

        // A zellij row is sendable-to when its session is a single tab/pane (B1); the dump-layout
        // probe is a process, so its verdict is cached 30s per session.
        var zellijSendable = false
        if let zs = zellijSession {
            factsLock.lock()
            let cached = zellijSendableCache[zs]
            factsLock.unlock()
            if let c = cached, Date().timeIntervalSince(c.at) < 30 {
                zellijSendable = c.ok
            } else {
                zellijSendable = zellijSinglePane(zs) ?? false
                factsLock.lock()
                zellijSendableCache[zs] = (zellijSendable, Date())
                factsLock.unlock()
            }
        }

        // A background worker's `claude agents` name is its AI title and belongs on the activity
        // line; an interactive session's ("shepherd-c3") is a better label than the bare directory.
        let lastPrompt = transcriptTailValue(cwd: cwd, sessionId: e.sessionId, type: "last-prompt", field: "lastPrompt")
        let rexPane = backend == .rex ? env.rexBlock.map {
            RexPane(server: env.rexServer, blockId: $0, windowId: rexBlocks[$0] ?? nil)
        } : nil
        return AgentRow(sessionId: e.sessionId, model: ctx.model, advisor: ctx.advisor, contextPct: ctx.pct,
                        permissionMode: transcriptTailValue(cwd: cwd, sessionId: e.sessionId,
                                                            type: "permission-mode", field: "permissionMode"),
                        status: status,
                        label: (e.isBackground ? nil : e.name) ?? dirName,
                        cwd: cwd, dirName: dirName,
                        dirPath: parentName.isEmpty ? dirName : "\(parentName)/\(dirName)",
                        branch: g.branch, changedFiles: g.changed, issueNo: issueNo, prNo: g.prNo,
                        prUrl: g.prUrl, ciState: g.ciState, repoKey: g.repoKey, repoName: g.repoName,
                        isWorktree: g.isWorktree,
                        // An adopted worker's detail is cc-daemon's fixed supervisor message
                        // (2026-09-30), not the current turn — skipped by state, not by wording.
                        activity: (job?.state == "adopted" ? nil : job?.detail)
                            ?? transcriptAITitle(cwd: cwd, sessionId: e.sessionId)
                            ?? e.aiTitle
                            ?? promptTitle(lastPrompt)
                            ?? activityFallback(cwd: cwd, sessionId: e.sessionId),
                        links: extractLinksFromTranscript(cwd: cwd, sessionId: e.sessionId),
                        statusSince: statusSince,
                        backend: backend,
                        zellijSession: zellijSession, zellijPaneId: zellijPaneId, stale: false,
                        parentSessionId: env.parentSessionId,
                        subagents: subagentsFromTranscript(cwd: cwd, sessionId: e.sessionId),
                        zellijSendable: zellijSendable,
                        updatedAt: reg?.updatedAt ?? transcriptMtime(cwd: cwd, sessionId: e.sessionId) ?? e.startedAt,
                        lastMessage: (status == "idle" || status == "blocked")
                            ? lastMessageFor(cwd: cwd, sessionId: e.sessionId, updatedAt: reg?.updatedAt) : nil,
                        startedAt: e.startedAt,
                        forkKey: transcriptForkKey(cwd: cwd, sessionId: e.sessionId),
                        isBackground: e.isBackground, pid: e.pid,
                        // The daemon's stated decision only. The registry's waitingFor is a generic
                        // label ("input needed" / "permission prompt") that would shadow the real
                        // question and the last message in the card preview (blockedPreviewText).
                        needs: job?.needs,
                        editorBundleId: backend == .vscode ? env.bundleId : nil,
                        termProgram: env.termProgram, entrypoint: reg?.entrypoint,
                        // The session's own env first (see envConfigDirs above); the registry file's
                        // location is the fallback for a row whose process env we couldn't read.
                        configDir: env.configDir ?? reg?.configDir,
                        effort: ctx.effort, fastMode: ctx.fast,
                        shellRunning: marks.shell, monitors: marks.monitors,
                        contextWindowTokens: ctx.window,
                        rexPane: rexPane,
                        // Leads the card preview, and crosses to other Macs. The transcript has it only
                        // once answered (CLI 2.1.353), so a Rex pane's screen is read and kept for the
                        // blocked episode (blockedQuestion; BoardServer re-reads it once soon after).
                        question: status == "blocked"
                            ? blockedQuestion(sessionId: e.sessionId, cwd: cwd, since: statusSince,
                                              screen: { rexPane.flatMap(rexPaneScreen) })
                            : nil)
    }

    // Each row's facts are dominated by subprocess / file IO, so build rows concurrently — wall-clock
    // becomes the slowest single row instead of the sum. Shared caches are guarded by factsLock
    // inside the builder; results land in fixed slots under rowsLock (plain array writes from
    // multiple threads violate exclusivity).
    let rowsLock = NSLock()
    var built = [AgentRow?](repeating: nil, count: claudeEntries.count)
    DispatchQueue.concurrentPerform(iterations: claudeEntries.count) { i in
        let row = buildRow(claudeEntries[i])
        rowsLock.lock(); built[i] = row; rowsLock.unlock()
    }
    var rows = built.compactMap { $0 }

    // Working Agent-tool subagents (teammates) get their own display-only card nested under their
    // parent; finished ones show nothing — nothing external can attach to or resume them, and a
    // teammate revived by a later SendMessage turns working again and simply reappears (2026-07-10).
    // Only parents with a live process qualify: a crashed parent leaves the child's jsonl frozen
    // mid-turn, which would otherwise pin a ghost "working" card forever. The transcript helpers all
    // resolve <dir>/<sessionId>.jsonl, so the record's transcriptKey reads the agent's own transcript
    // through them (and keys the per-session caches, which the GC below keeps while the card lives).
    var subagentRows: [AgentRow] = []
    for r in rows where r.pid != nil && !r.cwd.isEmpty {
        for rec in r.subagents where rec.working {
            let key = rec.transcriptKey(parent: r.sessionId)
            let agentCwd = rec.worktreePath ?? r.cwd
            // The subagent's activity is its own last tool call / message (subagentTail), read in
            // its language — not the caller-given task name. Fall back to the name only if its jsonl
            // said nothing (a just-spawned agent that hasn't acted yet).
            subagentRows.append(subagentChildRow(
                parent: r, rec: rec, git: gitFacts(cwd: agentCwd),
                context: transcriptCtx(cwd: r.cwd, sessionId: key),
                activity: rec.activity ?? rec.description ?? rec.name,
                links: extractLinksFromTranscript(cwd: r.cwd, sessionId: key),
                tasks: transcriptTaskState(cwd: r.cwd, sessionId: key)))
        }
    }
    rows += subagentRows

    // Fold same-conversation forks (session picker / /branch / --fork-session) under their origin
    // so a fork doesn't stand alone as a duplicate card. Runs before the child→repoKey pass below,
    // which then also carries a fork into its root's repo group via the parentSessionId it just set.
    rows = linkForks(rows)

    // Child Claude sessions (parent_session_id set, parent also on the board) join their root
    // parent's repo group so groupByRepo keeps the whole family in one section; the actual
    // parent→child nesting (↳ prefix, indent, depth cap) is applied at render time (treeOrder).
    let sessionsInSet = Set(rows.map { $0.sessionId })
    var parentOf: [String: String] = [:]
    var repoKeyBySession: [String: String] = [:]
    for r in rows {
        if let p = r.parentSessionId, p != r.sessionId { parentOf[r.sessionId] = p }
        if let k = r.repoKey { repoKeyBySession[r.sessionId] = k }
    }
    for i in rows.indices {
        guard rows[i].parentSessionId != nil else { continue }
        var cur = rows[i].sessionId
        var visited: Set<String> = [cur]
        while let p = parentOf[cur], sessionsInSet.contains(p), !visited.contains(p) { visited.insert(p); cur = p }
        if cur != rows[i].sessionId, let k = repoKeyBySession[cur] { rows[i].repoKey = k }
    }

    // Drop cache entries whose row disappeared this round.
    let liveKeys = Set(rows.map { "sess:\($0.sessionId)" })
    let liveSessions = Set(rows.map { $0.sessionId }.filter { !$0.isEmpty })
    let liveCwds = Set(rows.map { $0.cwd })
    let liveZellij = Set(rows.compactMap { $0.zellijSession })
    factsLock.lock()
    statusSeen = statusSeen.filter { liveKeys.contains($0.key) }
    gitFactsCache = gitFactsCache.filter { liveCwds.contains($0.key) }
    zellijSendableCache = zellijSendableCache.filter { liveZellij.contains($0.key) }
    contextCache = contextCache.filter { liveSessions.contains($0.key) }
    transcriptLinksCache = transcriptLinksCache.filter { liveSessions.contains($0.key) }
    teammateIdleCache = teammateIdleCache.filter { liveSessions.contains($0.key) }
    transcriptTaskCache = transcriptTaskCache.filter { liveSessions.contains($0.key) }
    forkKeyCache = forkKeyCache.filter { liveSessions.contains($0.key) }
    blockedStateCache = blockedStateCache.filter { liveSessions.contains($0.key) }
    transcriptErrorCache = transcriptErrorCache.filter { liveSessions.contains($0.key) }
    activityFallbackCache = activityFallbackCache.filter { liveSessions.contains($0.key) }
    lastMessageCache = lastMessageCache.filter { liveSessions.contains($0.key) }
    blockedQuestionCache = blockedQuestionCache.filter { liveSessions.contains($0.key) }
    factsLock.unlock()
    // The transcript routing map is merged rather than rebuilt (see readSessionsRegistry), so this
    // is what keeps it from growing forever.
    projectsDirLock.lock()
    sessionProjectsDirs = sessionProjectsDirs.filter { liveSessions.contains($0.key) }
    projectsDirLock.unlock()
    // Ordering is handled per repo group at render time (see groupByRepo).
    return rows
}
