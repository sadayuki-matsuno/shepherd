import AppKit

// MARK: - Subprocess helpers

func runCommand(_ args: [String], cwd: String? = nil, ignoreExit: Bool = false, extraEnv: [String: String] = [:],
                timeout: TimeInterval = 10) -> String? {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: args[0])
    p.arguments = Array(args.dropFirst())
    // Never let a child inherit our own cwd: commands that care about a directory always pass
    // one explicitly, and an inherited-but-deleted cwd kills children at startup (Bun/git read
    // their cwd first thing). Belt to main.swift's launch-time chdir("/") braces.
    p.currentDirectoryURL = URL(fileURLWithPath: cwd ?? "/")
    p.environment = childProcessEnvironment(extraEnv)
    let out = Pipe()
    p.standardOutput = out
    p.standardError = Pipe()
    do { try p.run() } catch { return nil }
    // Read on a helper thread so a child that never exits (a network-hung gh, say)
    // can't freeze the whole refresh pipeline. The semaphore orders the data handoff. Callers
    // whose children are legitimately slow (interactive screencapture, worktree create) pass a
    // larger timeout.
    let sem = DispatchSemaphore(value: 0)
    var data = Data()
    let fh = out.fileHandleForReading
    DispatchQueue.global(qos: .utility).async {
        data = fh.readDataToEndOfFile()
        sem.signal()
    }
    if sem.wait(timeout: .now() + timeout) == .timedOut {
        p.terminate()
        if sem.wait(timeout: .now() + 1) == .timedOut {   // SIGTERM ignored → force it
            kill(p.processIdentifier, SIGKILL)
            _ = sem.wait(timeout: .now() + 1)
        }
        return nil
    }
    p.waitUntilExit()
    // `gh pr checks` exits non-zero when checks fail/pend but still prints JSON to stdout,
    // so callers that want that output pass ignoreExit.
    guard ignoreExit || p.terminationStatus == 0 else { return nil }
    return String(data: data, encoding: .utf8)
}

// The env every child process gets (runCommand).
// Strip HERDR_* from the child env: when Shepherd is launched from inside a herdr pane those
// vars propagate into every process we spawn, and a nested herdr self-terminates. Harmless to
// keep now that Shepherd never runs herdr itself. (Verified: herdr CLI
// subcommands still work with all HERDR_* removed — they fall back to the default socket.)
// Likewise REX_BLOCK / REX_SESSION / REX_CLIENT: rex scopes an unqualified command to the
// caller's own pane/session/client, so a Shepherd launched from a Rex pane would see only that
// pane's session (e.g. `rex block ls`). REX_SERVER stays — rexCommand overrides it per pane.
func childProcessEnvironment(_ extraEnv: [String: String] = [:]) -> [String: String] {
    var env = ProcessInfo.processInfo.environment.filter {
        !$0.key.hasPrefix("HERDR_") && !["REX_BLOCK", "REX_SESSION", "REX_CLIENT"].contains($0.key)
    }
    env["GH_PROMPT_DISABLED"] = "1"
    env["GH_NO_UPDATE_NOTIFIER"] = "1"
    for (k, v) in extraEnv { env[k] = v }   // e.g. ZELLIJ_SESSION_NAME to target a specific session
    return env
}

func runJSON(_ args: [String], timeout: TimeInterval = 10) -> [String: Any]? {
    guard let s = runCommand(args, timeout: timeout), let d = s.data(using: .utf8) else { return nil }
    return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
}

// Claude Code's own session registry: every interactive session and every cc-daemon background agent
// (including finished records, hence --all), whether or not our status hook ever fired for it. Cached
// 5s — a refresh burst must not stack the ~0.27s subprocess. nil = the registry is unavailable (no
// claude binary, non-zero exit, unparseable output), and the board degrades to hook + socket data:
// `claude agents` is never a required dependency (§6.2).
func claudeAgentsList() -> [ClaudeAgentEntry]? {
    guard let claudeBin = claudeBin else { return nil }
    factsLock.lock()
    let cached = claudeAgentsCache
    factsLock.unlock()
    if let c = cached, Date().timeIntervalSince(c.at) < 5 { return c.entries }
    guard let out = runCommand([claudeBin, "agents", "--json", "--all"]),
          let data = out.data(using: .utf8),
          let arr = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return nil }
    let entries = parseClaudeAgents(arr)
    factsLock.lock()
    claudeAgentsCache = (entries, Date())
    factsLock.unlock()
    return entries
}

// MARK: - Finding an existing `claude attach`

// Where a background worker is already attached, if it is (2026-07-10). A worker has no terminal of
// its own, so the only trace of a live attach is the `claude attach <short-id>` client process. Two
// facts make this findable:
//   • its pid comes straight out of `ps -axo pid=,command=`;
//   • `ps -wwEp <pid>` prints that process's ENVIRONMENT, for any process of the same uid —
//     including ones Shepherd never spawned (verified on a foreign nvim). zellij sets
//     ZELLIJ_SESSION_NAME / ZELLIJ_PANE_ID in every pane's shell, so an attach running inside zellij
//     names its own pane.
// The cc-daemon can't answer this: its `leases` op reports an empty client list while an attach is
// plainly running (measured), so the process table is the only source.
// nil = nobody is attached. A non-nil result with a nil session = attached, but not inside zellij
// (a plain terminal window — the caller raises the window it opened instead).
struct AttachClient {
    let pid: Int32
    let zellijSession: String?
    let zellijPaneId: String?
}

func findAttachClient(short: String) -> AttachClient? {
    guard !short.isEmpty, let out = runCommand(["/bin/ps", "-axo", "pid=,command="]) else { return nil }
    for line in out.split(separator: "\n") {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard let sp = trimmed.firstIndex(of: " ") else { continue }
        let cmd = trimmed[trimmed.index(after: sp)...].trimmingCharacters(in: .whitespaces)
        // "…/claude attach <short>" — the trailing id must match exactly, not by prefix.
        guard cmd.hasSuffix(" attach \(short)"), cmd.contains("claude"),
              let pid = Int32(trimmed[..<sp]) else { continue }
        let env = processEnvironment(pid: pid)
        return AttachClient(pid: pid, zellijSession: env["ZELLIJ_SESSION_NAME"], zellijPaneId: env["ZELLIJ_PANE_ID"])
    }
    return nil
}

// `ps -wwEp <pid>` appends the process's environment to its command line, space separated. Only the
// KEY=VALUE tokens we care about are parsed — a value containing spaces would split, but the vars we
// read (ZELLIJ_*, CLAUDE_*, TERM_PROGRAM, __CFBundleIdentifier) never do. Keys may mix case
// (__CFBundleIdentifier), so the key filter admits any letter — a stray command-line `foo=bar`
// token lands in the dict but nothing reads it. Empty on failure (a process that exited, or one
// owned by another user). The env is the block captured at exec: the zellij and parent-session vars
// are set before claude starts, so they are exactly what the status hook would have snapshotted.
func processEnvironment(pid: Int32) -> [String: String] {
    processEnvironments(pids: [pid])[pid] ?? [:]
}

// The same read for many processes in ONE `ps` call (it takes a comma-separated pid list and prints
// a line per process, the pid first). Refresh reads every hook-less session's env this way, so the
// cost is one subprocess, not one per row.
//
// Dead pids are dropped first, and the exit code is ignored, because `ps` is all-or-nothing: given a
// single pid it doesn't know, it prints NOTHING and exits 1 — one session that ended a moment ago
// would otherwise cost us every other session's env (measured). A pid that dies inside this window
// still empties the batch; the next refresh, a second later, has the survivors.
func processEnvironments(pids: [Int32]) -> [Int32: [String: String]] {
    let live = pids.filter { kill($0, 0) == 0 || errno != ESRCH }
    guard !live.isEmpty,
          let out = runCommand(["/bin/ps", "-wwEp", live.map(String.init).joined(separator: ",")],
                               ignoreExit: true) else { return [:] }
    var result: [Int32: [String: String]] = [:]
    for line in out.split(separator: "\n") {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard let sp = trimmed.firstIndex(of: " "), let pid = Int32(trimmed[..<sp]) else { continue }  // skips the header
        var env: [String: String] = [:]
        for token in trimmed[sp...].split(separator: " ") {
            guard let eq = token.firstIndex(of: "="), eq != token.startIndex else { continue }
            let key = String(token[..<eq])
            guard key.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) else { continue }
            env[key] = String(token[token.index(after: eq)...])
        }
        result[pid] = env
    }
    return result
}

// The whole process table in one `ps` call: pid → (ppid, comm). Feeds zellijDescendant, which is
// how a session carrying BOTH `TERM_PROGRAM=vscode` and leaked ZELLIJ_* vars gets told apart from
// zellij genuinely running inside a VSCode terminal (see resolveBackend). Fetched per refresh only
// when some row actually presents that ambiguity. `comm` is the executable path — it can contain
// spaces, so the line splits on the first two columns only.
func processTable() -> [Int32: (ppid: Int32, comm: String)] {
    guard let out = runCommand(["/bin/ps", "-axo", "pid=,ppid=,comm="]) else { return [:] }
    var table: [Int32: (ppid: Int32, comm: String)] = [:]
    for line in out.split(separator: "\n") {
        let cols = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard cols.count == 3, let pid = Int32(cols[0]), let ppid = Int32(cols[1]) else { continue }
        table[pid] = (ppid, String(cols[2]))
    }
    return table
}

// MARK: - Rex (2026-12-20)

// Run the rex CLI against a pane's own server. REX_SERVER (the pane's env value) is how rex picks a
// server — passed explicitly so a Shepherd launched from some other Rex pane (whose REX_SERVER we'd
// inherit) can't redirect it. --autostart=false: rex otherwise starts a server on its personal
// socket when none is running, and a board refresh must never spawn one.
//
// `host` (stage 2) addresses another Mac's server by its Rex host label: `-S <host>`, never
// REX_SERVER — the rex skill's pitfall is that an unreachable REX_SERVER silently falls back to the
// local server, which would focus / type into a pane on THIS Mac. `-S` wins over an inherited
// REX_SERVER, so nothing needs unsetting.
@discardableResult
func rexCommand(_ args: [String], server: String?, host: String? = nil, timeout: TimeInterval = 10) -> String? {
    guard let rex = rexBin else { return nil }
    if let host { return runCommand([rex, "--autostart=false", "-S", host] + args, timeout: timeout) }
    return runCommand([rex, "--autostart=false"] + args,
                      extraEnv: server.map { ["REX_SERVER": $0] } ?? [:], timeout: timeout)
}

// Stale-while-error merge for the per-session live-block listing. `listed` holds only the sessions
// whose `rex block ls -s` succeeded (a missing key = that call failed); those replace the cache,
// failed ones reuse their cached blocks (so a transient failure doesn't flip the session's rows
// from .rex to .other), and sessions absent from `sessions` (the successful `rex ls`) are dropped. Fresh entries win over
// cached ones for the same block id.
func mergeRexSessionBlocks(cached: [String: [String: String?]], sessions: [String],
                           listed: [String: [String: String?]])
    -> (live: [String: String?], cache: [String: [String: String?]]) {
    var cache: [String: [String: String?]] = [:]
    var live: [String: String?] = [:]
    // Cached fallbacks first, fresh listings after with overwrite: a block that moved sessions
    // (its old session's listing failed) must resolve to the fresh entry, not the stale one.
    for fresh in [false, true] {
        for session in sessions where (listed[session] != nil) == fresh {
            guard let blocks = listed[session] ?? cached[session] else { continue }
            cache[session] = blocks
            live.merge(blocks) { _, new in new }
        }
    }
    return (live, cache)
}

// `rex ls --json` (`{"sessions":[{session_id, label}]}`) → every session id. `rex block ls --json`
// lists exactly one session (needs `-s`), so the live-block set is built per session from this.
// nil = rex unavailable / unparseable.
func parseRexSessions(_ out: String) -> [String]? {
    guard let d = out.data(using: .utf8),
          let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
          let sessions = obj["sessions"] as? [[String: Any]] else { return nil }
    return sessions.compactMap { $0["session_id"] as? String }
}

// `rex block ls -s <session> --json` → every live block id → its window id (nil for a block with no window).
// nil = rex unavailable / unparseable, which callers treat as "no block is live".
func parseRexBlocks(_ out: String) -> [String: String?]? {
    guard let d = out.data(using: .utf8),
          let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
          let blocks = obj["blocks"] as? [[String: Any]] else { return nil }
    var result: [String: String?] = [:]
    for b in blocks {
        if let id = b["block_id"] as? String { result[id] = b["window_id"] as? String }
    }
    return result
}

// The Rex.app client running on THIS Mac in `rex client ls --json`: an app (not the CLI, not a
// bare connection) that is us. `whoami` (`rex whoami --json` against the same server) says how that
// server sees this Mac: on a local server a unix peer of our uid, on another Mac's server a
// Tailscale principal (node + tailnet user — measured 2026-12-21). The app must match it. Without
// whoami, fall back to the stage-1 rule (unix peer, our uid) — only valid for a LOCAL server: on a
// remote one the host's own Rex.app is a unix peer with, as often as not, the same uid (501).
func rexLocalAppClient(_ out: String, uid: Int, whoami: String? = nil) -> String? {
    guard let d = out.data(using: .utf8),
          let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
          let clients = obj["clients"] as? [[String: Any]] else { return nil }
    let me = whoami.flatMap(parseRexWhoami)?.principal
        ?? ["kind": "peer", "transport": "unix", "uid": uid]
    // Identity fields only: pid / remote_addr differ per connection (the CLI asking vs the app).
    let keys = me["transport"] as? String == "unix" ? ["kind", "transport", "uid"]
        : ["kind", "transport", "node", "user_id"]
    return clients.first { c in
        let info = c["info"] as? [String: Any], principal = c["principal"] as? [String: Any] ?? [:]
        return info?["kind"] as? String == "app" && keys.allSatisfy { k in
            guard let mine = me[k] else { return false }
            return (principal[k] as? NSObject)?.isEqual(mine) == true
        }
    }?["client_id"] as? String
}

// `rex whoami --json` → the server's host id (to tell a host label that is really this Mac) and
// the principal it sees us as. nil = unparseable.
func parseRexWhoami(_ out: String) -> (hostId: String?, principal: [String: Any], instanceId: String?)? {
    guard let d = out.data(using: .utf8),
          let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
          let principal = obj["principal"] as? [String: Any] else { return nil }
    return (obj["host_id"] as? String, principal, obj["instance_id"] as? String)
}

// The dialog a blocked Claude Code pane has open, read off its screen (`rex capture` text): the
// block below the LAST horizontal rule, kept only if it holds a numbered option ("1. …") — an
// AskUserQuestion or a permission prompt. An idle input box's last rule is followed by the
// shortcuts hint, never an option, so it reads nil. Only the screen's tail is looked at (the capture
// carries the whole scrollback) — 400 lines, so a tall permission prompt (an edit's diff) still
// reaches its rule.
//
// The result has the transcript's shape (formatBlockedPrompt): the question first — a one-line view
// (the card's "? …") shows the question, not the dialog's tab header — then each option as
// "  N. label — description", then any context above the question (a permission prompt's command).
// The TUI chrome goes: the selection cursor (❯), the key-hint footer, the "Ask · <header>" tab row,
// the question's quote bar (│), multiSelect checkboxes and their Submit row (kept as the transcript's
// multi-select note). A pane too short for the whole dialog shows only some options; its "+N more
// options" hint is kept so the reader knows. Measured on CLI 2.1.353 (2026-12-21).
func pendingDialogFromScreen(_ screen: String) -> String? {
    let lines = screen.split(separator: "\n", omittingEmptySubsequences: false).suffix(400)
    guard let rule = lines.lastIndex(where: {
        let t = $0.trimmingCharacters(in: .whitespaces)
        return t.count >= 10 && t.allSatisfy { $0 == "─" }
    }) else { return nil }
    var block = lines[(rule + 1)...].map { line -> String in
        var l = line.replacingOccurrences(of: "❯", with: " ")
        while l.last?.isWhitespace == true { l.removeLast() }
        return l
    }
    func trimBlankEnds() {
        while block.last?.isEmpty == true { block.removeLast() }
        while block.first?.isEmpty == true { block.removeFirst() }
    }
    trimBlankEnds()
    if block.last?.lowercased().contains("esc") == true { block.removeLast(); trimBlankEnds() }
    let indent = block.filter { !$0.isEmpty }.map { $0.prefix { $0 == " " }.count }.min() ?? 0
    block = block.map { String($0.dropFirst(min(indent, $0.count))) }

    // An option row: "N. [ ] label" (the checkbox only in a multiSelect). Its label's column decides
    // which following rows are its description (indented to at least that column).
    let optionPattern = try! NSRegularExpression(pattern: #"^(\s*)(\d+)\.\s+(\[[^\]]*\]\s+)?(\S.*)$"#)
    func option(_ line: String) -> (number: String, label: String, column: Int, checkbox: Bool)? {
        let ns = line as NSString
        guard let m = optionPattern.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return (ns.substring(with: m.range(at: 2)), ns.substring(with: m.range(at: 4)),
                m.range(at: 4).location, m.range(at: 3).location != NSNotFound)
    }
    guard let first = block.firstIndex(where: { option($0) != nil }) else { return nil }

    // Before the first option: paragraphs. The last one is the question; the earlier ones are
    // context — minus the tab header and the quote-bar fragments a resized pane leaves behind.
    var paragraphs: [[String]] = [[]]
    for line in block[..<first] {
        if line.trimmingCharacters(in: .whitespaces).isEmpty {
            if !paragraphs[paragraphs.count - 1].isEmpty { paragraphs.append([]) }
        } else { paragraphs[paragraphs.count - 1].append(line) }
    }
    paragraphs.removeAll { $0.isEmpty }
    func unquoted(_ line: String) -> String {
        var t = line.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("│") { t = String(t.dropFirst()).trimmingCharacters(in: .whitespaces) }
        return t
    }
    let question = paragraphs.popLast().map { $0.map(unquoted).joined(separator: " ") }
    let context = paragraphs.filter { p in
        !(p.count == 1 && p[0].trimmingCharacters(in: .whitespaces).hasPrefix("Ask "))
            && !p.allSatisfy { $0.trimmingCharacters(in: .whitespaces).hasPrefix("│") }
    }

    var out: [String] = question.map { [$0] } ?? []
    var multiSelect = false
    var current: (number: String, label: String, column: Int, desc: [String])? = nil
    func flush() {
        guard let c = current else { return }
        out.append("  \(c.number). \(c.label)" + (c.desc.isEmpty ? "" : " — " + c.desc.joined(separator: " ")))
        current = nil
    }
    for line in block[first...] {
        let t = line.trimmingCharacters(in: .whitespaces)
        if let o = option(line) {
            flush()
            multiSelect = multiSelect || o.checkbox
            current = (o.number, o.label, o.column, [])
        } else if t.isEmpty {
            continue
        } else if let c = current, line.prefix(while: { $0 == " " }).count >= c.column {
            current?.desc.append(t)
        } else {
            flush()
            if !(multiSelect && t == "Submit") { out.append(t) }   // e.g. "↑ 2 more lines · +2 more options"
        }
    }
    flush()
    if multiSelect { out.append("  " + L("（複数選択可）", "(multi-select)")) }
    for p in context { out.append(""); out.append(contentsOf: p) }
    return out.joined(separator: "\n")
}

// A LOCAL Rex pane's screen text, for pendingDialogFromScreen. Another Mac's pane is never captured
// from here — its own Shepherd reads it and sends the question over the wire. Call off the main thread.
func rexPaneScreen(_ pane: RexPane) -> String? {
    guard pane.host == nil else { return nil }
    return rexCommand(["capture", "-b", pane.blockId, "--trim"], server: pane.server, timeout: 5)
}

// Focus a Rex pane and bring its tab up on this Mac's Rex.app. `rex focus` changes the server-side
// focus (shared by every connected client — user-approved). The local app's view only follows via
// a client action, `session.select`, which needs the app's Remote Control enabled; with it off
// the action errors, so it is best-effort and its failure is ignored. Call off the main thread.
// Returns whether the focus itself succeeded.
@discardableResult
func rexFocusPane(_ pane: RexPane) -> Bool {
    let focused = rexCommand(["focus", pane.blockId], server: pane.server, host: pane.host) != nil
    // A pane's full block id also names the session that holds it (rex skill), so this one call
    // finds the session even after its tab moved.
    if let out = rexCommand(["session", "inspect", pane.blockId, "--json"], server: pane.server, host: pane.host),
       let d = out.data(using: .utf8),
       let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
       let session = obj["session_id"] as? String {
        // On another Mac's server our app is a Tailscale client: only whoami says which one is us,
        // and without it the uid fallback would pick that Mac's own app — so no whoami, no select.
        let whoami = rexCommand(["whoami", "--json"], server: pane.server, host: pane.host)
        if pane.host == nil || whoami != nil,
           let client = rexCommand(["client", "ls", "--json"], server: pane.server, host: pane.host)
               .flatMap({ rexLocalAppClient($0, uid: Int(getuid()), whoami: whoami) }) {
            var action = ["-C", client, "do", "session.select", "session_id=\(session)"]
            if let w = pane.windowId { action.append("window_id=\(w)") }
            rexCommand(action, server: pane.server, host: pane.host)
        }
    }
    return focused
}

// Type text (+ Enter) into a Rex pane. `--` keeps a reply starting with "-" from parsing as a flag.
// Call off the main thread.
func sendToRexPane(_ pane: RexPane, text: String, enter: Bool = true) -> Bool {
    if !text.isEmpty, rexCommand(["send", "-b", pane.blockId, "--", text], server: pane.server, host: pane.host) == nil {
        return false
    }
    if enter, rexCommand(["send-key", "-b", pane.blockId, "enter"], server: pane.server, host: pane.host) == nil {
        return false
    }
    return true
}

// MARK: - zellij send path (matrix B1)

// Run a `zellij action …` against a specific session by name (the env-var targeting proven to work
// headlessly), regardless of which session Shepherd was launched from.
@discardableResult
func zellijAction(_ session: String, _ action: [String]) -> String? {
    guard let zellij = zellijBin else { return nil }
    return runCommand([zellij] + action, extraEnv: ["ZELLIJ_SESSION_NAME": session])
}

// Is a zellij session safe to send keystrokes to? `write-chars` / `write` target the session's
// FOCUSED pane, so we only send when there's exactly one tab with exactly one terminal pane —
// otherwise we can't know we'd hit the agent, and refuse (matrix B1 誤爆防止). nil = couldn't
// determine (zellij missing / dump failed) → callers treat that as not-sendable.
func zellijSinglePane(_ session: String) -> Bool? {
    guard let out = zellijAction(session, ["action", "dump-layout"]) else { return nil }
    return zellijLayoutIsSinglePane(out)
}

// Parse a `dump-layout` KDL body: exactly one tab with exactly one leaf terminal pane?
func zellijLayoutIsSinglePane(_ out: String) -> Bool {
    // Only the live layout counts; drop the template sections (new_tab_template / swap_*), which
    // also carry `tab`/`pane` tokens.
    var cut = out.endIndex
    for kw in ["new_tab_template", "swap_tiled_layout", "swap_floating_layout"] {
        if let r = out.range(of: kw), r.lowerBound < cut { cut = r.lowerBound }
    }
    let body = String(out[..<cut])
    var tabs = 0, panes = 0
    for raw in body.split(separator: "\n") {
        let line = raw.trimmingCharacters(in: .whitespaces)
        if line.hasPrefix("tab ") || line.hasPrefix("tab{") { tabs += 1 }
        // A leaf terminal pane: a `pane …` line that opens no child block and isn't a plugin (the
        // tab-bar pane wraps a `plugin` child; container panes end in `{`).
        if (line == "pane" || line.hasPrefix("pane ")) && !line.contains("{") && !line.contains("plugin") { panes += 1 }
    }
    return tabs == 1 && panes == 1
}

// Send text (+ Enter, CR=13) to a zellij session's focused pane — the analogue of a terminal's
// `pane send-text` / `send-keys enter`. Re-checks the single-pane guard at send time. Returns false
// when the session isn't safe to target. Call off the main thread.
@discardableResult
func sendToZellij(_ session: String, text: String, enter: Bool = true) -> Bool {
    guard zellijSinglePane(session) == true else { return false }
    if !text.isEmpty { zellijAction(session, ["action", "write-chars", text]) }
    if enter { zellijAction(session, ["action", "write", "13"]) }
    return true
}

// The pane an attached client is focused on, as the bare id zellij's own env var uses
// ("terminal_13" → "13", matching the hook-recorded ZELLIJ_PANE_ID). nil = nobody attached
// (or zellij missing) — pane-level focus and targeted sends both need this focus feedback,
// so nil disables them. Measured 2026-07-08 on zellij 0.43.1.
func zellijFocusedPaneId(_ session: String) -> String? {
    guard let out = zellijAction(session, ["action", "list-clients"]) else { return nil }
    return zellijFocusedPaneId(fromListClients: out)
}

// Parse `list-clients` output: "CLIENT_ID ZELLIJ_PANE_ID RUNNING_COMMAND" header, one row per
// attached client. Mirrored clients share focus, so the first row is the session's focus.
func zellijFocusedPaneId(fromListClients out: String) -> String? {
    for line in out.split(separator: "\n") {
        let l = line.trimmingCharacters(in: .whitespaces)
        if l.isEmpty || l.hasPrefix("CLIENT_ID") { continue }
        let cols = l.split(separator: " ", omittingEmptySubsequences: true)
        guard cols.count >= 2 else { continue }
        let pane = String(cols[1])
        return pane.hasPrefix("terminal_") ? String(pane.dropFirst("terminal_".count)) : pane
    }
    return nil
}

// Move a session's focus onto a specific pane. zellij 0.43 has no focus-pane-by-id action, so
// we walk: focus-next-pane through the current tab (checking list-clients after each hop, and
// breaking when the tab's panes start repeating), then go-to-next-tab, over every tab once.
// Bounded, and a no-op walk (single pane per tab) exits on the first repeat. Returns false when
// the pane never came up (detached session, pane closed, floating pane the walk can't reach).
// Call off the main thread.
@discardableResult
func zellijFocusPane(_ session: String, paneId: String) -> Bool {
    guard var current = zellijFocusedPaneId(session) else { return false }   // nobody attached
    if current == paneId { return true }
    let tabCount = zellijAction(session, ["action", "query-tab-names"])
        .map { $0.split(separator: "\n").count } ?? 1
    for _ in 0..<max(1, tabCount) {
        var seenInTab: Set<String> = [current]
        for _ in 0..<24 {   // panes-per-tab bound
            zellijAction(session, ["action", "focus-next-pane"])
            guard let next = zellijFocusedPaneId(session) else { return false }
            if next == paneId { return true }
            if seenInTab.contains(next) { break }   // wrapped — not in this tab
            seenInTab.insert(next)
            current = next
        }
        zellijAction(session, ["action", "go-to-next-tab"])
        guard let hopped = zellijFocusedPaneId(session) else { return false }
        if hopped == paneId { return true }
        current = hopped
    }
    return false
}

// Send text to a SPECIFIC pane of a (possibly multi-pane) zellij session: focus it first —
// verified through list-clients — write, then hand focus back to wherever the user had it.
// Needs an attached client (the focus walk is blind without one); returns false otherwise so
// the caller can hint "open the session first". Call off the main thread.
@discardableResult
func sendToZellijPane(_ session: String, paneId: String, text: String, enter: Bool = true) -> Bool {
    let original = zellijFocusedPaneId(session)
    guard zellijFocusPane(session, paneId: paneId) else { return false }
    if !text.isEmpty { zellijAction(session, ["action", "write-chars", text]) }
    if enter { zellijAction(session, ["action", "write", "13"]) }
    if let original = original, original != paneId { zellijFocusPane(session, paneId: original) }
    return true
}

// (agentRead — the herdr screen scrape behind the reply preview — was retired in P3, 2026-07-10:
// the preview reads the pending question from the transcript instead. See blockedPromptFromTranscript.)

// MARK: - Logged-in account

// The Claude account Shepherd's own machine is logged into, for the header. `email` and `plan`
// (subscriptionType — "max" / "pro" / …) come from `claude auth status --json`. nil when logged out
// or the CLI can't be run.
struct AccountInfo: Equatable {
    let email: String
    let plan: String?
}

// Parse `claude auth status --json`. Only a logged-in first-party account yields an AccountInfo —
// an API-key or logged-out session has no email to show. Split out for tests.
func parseAccount(_ json: [String: Any]) -> AccountInfo? {
    guard (json["loggedIn"] as? Bool) == true,
          let email = json["email"] as? String, !email.isEmpty else { return nil }
    let plan = (json["subscriptionType"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    return AccountInfo(email: email, plan: plan)
}

// Fires (on a background queue) when a revalidated account differs from the cached one.
// Set once at launch; the AppDelegate repaints through the normal debounced path.
var onAccountChanged: (() -> Void)?

// The logged-in account, cached 5 min (the login rarely changes and this is a subprocess).
// Stale-while-revalidate, like prInfo: ALWAYS returns the cached value immediately and refreshes
// an expired one on a background queue. It must never run the subprocess inline — headerView calls
// this from rebuild() right after every subview was torn down, and the ~0.3s the CLI takes let the
// empty panel reach the screen: the HUD visibly blanked and repopulated every 5 minutes
// (2026-07-14, caught by frame capture).
func claudeAccount() -> AccountInfo? {
    factsLock.lock()
    let cached = accountCache
    let stale = cached == nil || Date().timeIntervalSince(cached!.at) >= 300
    // claudeBin gate inside the flag decision — otherwise a nil CLI would latch
    // accountFetching true forever and block all future revalidation.
    let startFetch = stale && !accountFetching && claudeBin != nil
    if startFetch { accountFetching = true }
    factsLock.unlock()
    if startFetch, let claudeBin = claudeBin {
        DispatchQueue.global(qos: .utility).async {
            let account = runJSON([claudeBin, "auth", "status", "--json"]).flatMap(parseAccount)
            factsLock.lock()
            let changed = accountCache?.account != account
            accountCache = (account, Date())
            accountFetching = false
            factsLock.unlock()
            if changed { onAccountChanged?() }
        }
    }
    return cached?.account
}
