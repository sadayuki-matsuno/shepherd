import Foundation

// MARK: - Board socket protocol (Rex stage 2, #39)
//
// Every Mac's Shepherd serves its own board on an owner-only Unix socket
// (~/Library/Application Support/Shepherd/board.sock — BoardServer) and on TCP boardTCPPort bound
// to its Tailscale addresses, where only nodes of the same tailnet user are admitted
// (Tailscale.swift). A viewing Mac connects to the other Macs over TCP (RemoteBoardWatcher). Both
// transports speak the same read-only protocol. Newline-delimited JSON, one request line in,
// cc-daemon style:
//   {"proto":1,"op":"list"}       → one snapshot line, then the server closes
//   {"proto":1,"op":"subscribe"}  → a snapshot line now, then a snapshot line per change and a
//                                   heartbeat line when nothing changed for a while
//   {"proto":1,"op":"peers"}      → {"proto":1,"type":"peers","peers":[{host,hostName?,addresses,port,
//                                   connected}]} — the other Macs this one dials (the iPhone app, stage 3)
//   {"proto":1,"op":"send","id":<sessionId>,"text":<text>}
//                                 → {"proto":1,"type":"result","ok":true} or
//                                   {"proto":1,"type":"result","ok":false,"error":<code>} (the write op:
//                                   type the text into that LOCAL session + Enter — planBoardSend)
//   anything else                 → {"proto":1,"type":"error","error":"EPROTO"|"EBADOP"|"EBADREQ"}
//   (TCP, a peer that isn't this tailnet user → {"proto":1,"type":"error","error":"EPERM"}, closed)
// Messages: {"proto":1,"type":"snapshot","host":<hostname>,"name":<Computer Name>?,"at":<epoch s>,"rows":[…]},
//           {"proto":1,"type":"heartbeat","at":<epoch s>}.
// `host` is the Unix hostname and is what peers / de-duplication key on; `name` (additive, absent
// when unknown) is the user-facing Computer Name — what a viewer titles the Mac with ("Mac" vs
// "ma2no": a stock Mac's hostname can be the bare model name).
// Only LOCAL rows are served: a remote row never goes back out, so two Macs watching each other
// can't loop. Local-only facts (pid — only whether there is one, `hasProcess` — zellij session/pane, editor bundle id, config dir, the pane's
// REX_SERVER path) are dropped — nothing on another Mac can use them. Pure functions here; the
// socket IO lives in BoardSocket.swift.
//
// The write op is authorized exactly like the reads (owner uid on board.sock; same tailnet user,
// untagged, not this node, on TCP) — no per-device approval (for the iPhone app, user decision 2026-12-22).

let boardProtocolVersion = 1

// Rows of a host that sent nothing (snapshot or heartbeat) for this long are dimmed. The server
// heartbeats at most every ~30 s (each refresh; the fallback timer guarantees one per 30 s), so 90 s
// is three missed beats — a sleeping or unplugged Mac, not a slow refresh.
let remoteBoardStaleAfter: TimeInterval = 90

enum BoardRequest: Equatable {
    case list, subscribe, peers
    case send(id: String, text: String)
    case invalid(String)   // the error code to answer with
}

func parseBoardRequest(_ line: String) -> BoardRequest {
    guard let d = line.data(using: .utf8),
          let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { return .invalid("EBADREQ") }
    guard obj["proto"] as? Int == boardProtocolVersion else { return .invalid("EPROTO") }
    switch obj["op"] as? String {
    case "list": return .list
    case "subscribe": return .subscribe
    case "peers": return .peers
    case "send":
        guard let id = obj["id"] as? String, !id.isEmpty, let text = obj["text"] as? String else { return .invalid("EBADREQ") }
        return .send(id: id, text: text)
    default: return .invalid("EBADOP")
    }
}

// One protocol line (no trailing newline). Sorted keys so an unchanged board serializes to the
// same bytes — the server compares them to decide whether a change is worth pushing.
func boardLine(_ obj: [String: Any]) -> String {
    guard let d = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else { return "{}" }
    return String(decoding: d, as: UTF8.self)
}

func boardErrorLine(_ code: String) -> String {
    boardLine(["proto": boardProtocolVersion, "type": "error", "error": code])
}

// MARK: send (the write op, for the iPhone app — Rex stage 3)

// Longest text one send may carry, in characters (a dictated instruction is a few hundred).
let boardSendTextLimit = 4000

enum BoardSendText: Equatable { case ok(String), refused(String) }

// The text rules: each run of line breaks / tabs folds to one space (the HUD's reply field is a single
// line too, and a newline typed into a TUI submits early), the ends are trimmed, and any other
// control character (ESC, DEL, ^C, C1 …) refuses the whole text — it would drive the terminal, not
// say something to the agent. EEMPTY / ETOOLONG / EBADTEXT.
func boardSendText(_ raw: String) -> BoardSendText {
    let folded = raw.replacingOccurrences(of: "[\\r\\n\\t]+", with: " ", options: .regularExpression)
        .trimmingCharacters(in: .whitespaces)
    if folded.isEmpty { return .refused("EEMPTY") }
    if folded.count > boardSendTextLimit { return .refused("ETOOLONG") }
    if folded.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) { return .refused("EBADTEXT") }
    return .ok(folded)
}

// terminal = deliverText (zellij write-chars / `rex send`, + Enter); daemon = the cc-daemon
// socket's authed `reply` op (a background worker has no terminal).
enum BoardSendRoute: Equatable { case terminal, daemon }
enum BoardSendDecision { case deliver(AgentRow, BoardSendRoute, String), refuse(String) }

// Which of this Mac's rows `id` names and how its text gets there — the same paths and the same
// reachability as the HUD's reply (deliverText / sendable / replyable), never another Mac's row.
// ENOROW: no such local row. EUNSUPPORTED: no way to type into it (VS Code, a plain terminal, a
// zellij session with no safe pane, a subagent card). ENOTLIVE: a finished background record.
func planBoardSend(id: String, text raw: String, rows: [AgentRow]) -> BoardSendDecision {
    let text: String
    switch boardSendText(raw) {
    case .refused(let code): return .refuse(code)
    case .ok(let t): text = t
    }
    guard let row = rows.first(where: { $0.sessionId == id && $0.remoteHost == nil }) else { return .refuse("ENOROW") }
    if row.isSubagent { return .refuse("EUNSUPPORTED") }
    if row.isBackground { return row.pid != nil ? .deliver(row, .daemon, text) : .refuse("ENOTLIVE") }
    if row.backend == .rex, row.rexPane != nil { return .deliver(row, .terminal, text) }
    if row.backend == .zellij, row.zellijSession != nil, row.zellijSendable || row.zellijPaneId != nil {
        return .deliver(row, .terminal, text)
    }
    return .refuse("EUNSUPPORTED")
}

func boardResultLine(error: String?) -> String {
    var o: [String: Any] = ["proto": boardProtocolVersion, "type": "result", "ok": error == nil]
    if let error { o["error"] = error }
    return boardLine(o)
}

// The `peers` answer: every other Mac whose board endpoint this one knows (RemoteBoardState's
// addresses — from its board-endpoint.json), so a phone that knows one Mac finds the rest.
func boardPeersPayload(_ states: [String: RemoteBoardState]) -> [[String: Any]] {
    states.sorted { $0.key < $1.key }.compactMap { host, s in
        guard let port = s.port, !s.addresses.isEmpty else { return nil }
        var o: [String: Any] = ["host": host, "addresses": s.addresses, "port": Int(port), "connected": s.connected]
        if let n = s.hostName { o["hostName"] = n }
        return o
    }
}

func boardSnapshotLine(host: String, name: String?, at: Date, rows: [[String: Any]]) -> String {
    var o: [String: Any] = ["proto": boardProtocolVersion, "type": "snapshot", "host": host,
                            "at": at.timeIntervalSince1970, "rows": rows]
    if let name, !name.isEmpty { o["name"] = name }
    return boardLine(o)
}

func boardHeartbeatLine(at: Date) -> String {
    boardLine(["proto": boardProtocolVersion, "type": "heartbeat", "at": at.timeIntervalSince1970])
}

// The wire form of this Mac's rows. A blocked row's `question` (read from its transcript) rides
// along — the viewer has no transcript to read it from. Remote rows are skipped (no loops).
func boardRowsPayload(_ rows: [AgentRow]) -> [[String: Any]] {
    rows.filter { $0.remoteHost == nil }.map { r in
        var o: [String: Any] = [
            "sessionId": r.sessionId, "status": r.status, "label": r.label, "cwd": r.cwd,
            "dirName": r.dirName, "dirPath": r.dirPath, "isWorktree": r.isWorktree,
            "statusSince": r.statusSince.timeIntervalSince1970,
            // Whether a process stands behind the row (the pid itself stays here): tells the viewer a
            // live bg worker from a finished record. Absent from older peers = unknown.
            "hasProcess": r.pid != nil,
            "backend": { switch r.backend { case .zellij: return "zellij"; case .vscode: return "vscode"
                                            case .rex: return "rex"; case .other: return "other" } }(),
        ]
        func put(_ k: String, _ v: Any?) { if let v { o[k] = v } }
        put("activity", r.activity)
        put("model", r.model?.raw)
        put("advisor", r.advisor?.raw)
        put("effort", r.effort)
        if r.fastMode { o["fast"] = true }
        put("contextPct", r.contextPct)
        put("contextWindow", r.contextWindowTokens)
        put("permissionMode", r.permissionMode)
        put("branch", r.branch)
        put("changedFiles", r.changedFiles)
        put("issueNo", r.issueNo)
        put("prNo", r.prNo)
        put("prUrl", r.prUrl)
        put("ci", r.ciState.map { $0 == .pass ? "pass" : $0 == .fail ? "fail" : "pending" })
        put("repoKey", r.repoKey)
        put("repoName", r.repoName)
        put("lastMessage", r.lastMessage)
        put("needs", r.needs)
        put("question", r.question)
        put("parentSessionId", r.parentSessionId)
        if r.isFork { o["isFork"] = true }
        if r.isBackground { o["isBackground"] = true }
        if r.isSubagent { o["isSubagent"] = true }
        if r.stale { o["stale"] = true }
        if r.shellRunning { o["shellRunning"] = true }
        put("termProgram", r.termProgram)
        put("entrypoint", r.entrypoint)
        put("startedAt", r.startedAt?.timeIntervalSince1970)
        put("updatedAt", r.updatedAt?.timeIntervalSince1970)
        if !r.links.isEmpty {
            o["links"] = r.links.map { l -> [String: Any] in
                var d: [String: Any] = ["label": l.label, "url": l.url]
                if let f = l.favicon { d["favicon"] = f }
                if let t = l.title { d["title"] = t }
                return d
            }
        }
        if !r.subagents.isEmpty {
            o["subagents"] = r.subagents.map { a -> [String: Any] in
                var d: [String: Any] = ["agentId": a.agentId, "type": a.type, "working": a.working]
                if let v = a.name { d["name"] = v }
                if let v = a.description { d["description"] = v }
                if let v = a.activity { d["activity"] = v }
                if let v = a.model { d["model"] = v }
                if let v = a.result { d["result"] = v }
                if let v = a.resultAt { d["resultAt"] = v.timeIntervalSince1970 }
                if let v = a.startedAt { d["startedAt"] = v.timeIntervalSince1970 }
                if let v = a.updatedAt { d["updatedAt"] = v.timeIntervalSince1970 }
                return d
            }
        }
        if !r.monitors.isEmpty {
            o["monitors"] = r.monitors.map { m -> [String: Any] in
                var d: [String: Any] = ["taskId": m.taskId, "startedAt": m.startedAt.timeIntervalSince1970,
                                        "persistent": m.persistent]
                if let v = m.description { d["description"] = v }
                if let v = m.timeoutMs { d["timeoutMs"] = v }
                return d
            }
        }
        if let p = r.rexPane {
            var d: [String: Any] = ["blockId": p.blockId]
            if let w = p.windowId { d["windowId"] = w }
            o["rexPane"] = d
        }
        return o
    }
}

enum BoardMessage {
    case snapshot(host: String?, at: Date?, rows: [AgentRow])
    case heartbeat(at: Date?)
    case error(String)
}

// Parse one line from another Mac's board into rows for THIS board. `via` is the Rex host label of
// the Mac it came from: it tags every row (remoteHost), addresses its pane (`-S <via>`), and
// namespaces its repo grouping so a same-path repo on this Mac doesn't merge with it. Additive: a
// malformed row is skipped, an unknown proto or shape is nil.
func parseBoardLine(_ line: String, via host: String) -> BoardMessage? {
    guard let d = line.data(using: .utf8),
          let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
          obj["proto"] as? Int == boardProtocolVersion else { return nil }
    func date(_ v: Any?) -> Date? { (v as? Double).map { Date(timeIntervalSince1970: $0) } }
    switch obj["type"] as? String {
    case "heartbeat": return .heartbeat(at: date(obj["at"]))
    case "error": return .error(obj["error"] as? String ?? "")
    case "snapshot":
        guard let raw = obj["rows"] as? [Any] else { return nil }
        let rows = raw.compactMap { ($0 as? [String: Any]).flatMap { remoteRow($0, host: host) } }
        return .snapshot(host: obj["host"] as? String, at: date(obj["at"]), rows: rows)
    default: return nil
    }
}

private func remoteRow(_ o: [String: Any], host: String) -> AgentRow? {
    guard let sessionId = o["sessionId"] as? String, !sessionId.isEmpty,
          let status = o["status"] as? String else { return nil }
    func s(_ k: String) -> String? { o[k] as? String }
    func date(_ v: Any?) -> Date? { (v as? Double).map { Date(timeIntervalSince1970: $0) } }
    let pane = (o["rexPane"] as? [String: Any]).flatMap { p -> RexPane? in
        guard let block = p["blockId"] as? String else { return nil }
        return RexPane(server: nil, blockId: block, windowId: p["windowId"] as? String, host: host)
    }
    let links = (o["links"] as? [[String: Any]] ?? []).compactMap { l -> AgentLink? in
        guard let label = l["label"] as? String, let url = l["url"] as? String else { return nil }
        return AgentLink(label: label, url: url, favicon: l["favicon"] as? String, title: l["title"] as? String)
    }
    let subagents = (o["subagents"] as? [[String: Any]] ?? []).compactMap { a -> SubagentRecord? in
        guard let id = a["agentId"] as? String else { return nil }
        return SubagentRecord(agentId: id, type: a["type"] as? String ?? "agent", name: a["name"] as? String,
                              description: a["description"] as? String, model: a["model"] as? String,
                              working: a["working"] as? Bool ?? false, activity: a["activity"] as? String,
                              startedAt: date(a["startedAt"]), updatedAt: date(a["updatedAt"]),
                              result: a["result"] as? String, resultAt: date(a["resultAt"]))
    }
    let monitors = (o["monitors"] as? [[String: Any]] ?? []).compactMap { m -> MonitorTask? in
        guard let id = m["taskId"] as? String, let at = date(m["startedAt"]) else { return nil }
        return MonitorTask(taskId: id, description: m["description"] as? String, startedAt: at,
                           timeoutMs: m["timeoutMs"] as? Int, persistent: m["persistent"] as? Bool ?? false)
    }
    let ci: CIState? = { switch s("ci") { case "pass": return .pass; case "fail": return .fail
                                          case "pending": return .pending; default: return nil } }()
    let cwd = s("cwd") ?? ""
    let dirName = s("dirName") ?? (cwd as NSString).lastPathComponent
    var row = AgentRow(sessionId: sessionId, model: s("model").flatMap(modelInfo),
                       advisor: s("advisor").flatMap(modelInfo), contextPct: o["contextPct"] as? Double,
                       permissionMode: s("permissionMode"), status: status,
                       label: s("label") ?? dirName, cwd: cwd, dirName: dirName, dirPath: s("dirPath") ?? dirName,
                       branch: s("branch"), changedFiles: o["changedFiles"] as? Int, issueNo: o["issueNo"] as? Int,
                       prNo: o["prNo"] as? Int, prUrl: s("prUrl"), ciState: ci,
                       repoKey: "rex-host:\(host):" + (s("repoKey") ?? otherSectionKey), repoName: s("repoName"),
                       isWorktree: o["isWorktree"] as? Bool ?? false, activity: s("activity"), links: links,
                       statusSince: date(o["statusSince"]) ?? Date(),
                       // Only a Rex pane is reachable from here (`rex -S <host>`); a remote zellij /
                       // VS Code / terminal session is display-only.
                       backend: pane != nil ? .rex : .other,
                       zellijSession: nil, zellijPaneId: nil, stale: o["stale"] as? Bool ?? false,
                       parentSessionId: s("parentSessionId"), subagents: subagents, zellijSendable: false,
                       updatedAt: date(o["updatedAt"]), lastMessage: s("lastMessage"),
                       startedAt: date(o["startedAt"]), isFork: o["isFork"] as? Bool ?? false,
                       isBackground: o["isBackground"] as? Bool ?? false,
                       // Only the daemon's decision; the question has its own field (row.question
                       // below) so a peer's generic needs can't shadow it (blockedPreviewText).
                       needs: s("needs"),
                       isSubagent: o["isSubagent"] as? Bool ?? false,
                       termProgram: s("termProgram"), entrypoint: s("entrypoint"),
                       effort: s("effort"), fastMode: o["fast"] as? Bool ?? false,
                       shellRunning: o["shellRunning"] as? Bool ?? false, monitors: monitors,
                       contextWindowTokens: o["contextWindow"] as? Int, rexPane: pane)
    row.remoteHost = host
    row.question = s("question")
    row.remoteHasProcess = o["hasProcess"] as? Bool
    return row
}

func remoteBoardStale(lastHeard: Date?, now: Date) -> Bool {
    guard let lastHeard else { return true }
    return now.timeIntervalSince(lastHeard) > remoteBoardStaleAfter
}

// Invented remote rows for staged screenshots (SHEPHERD_FAKE_REMOTE=1 — same spirit as
// SHEPHERD_FAKE_ROUTINE_ACTION): one fictional host with a blocked Rex pane and a working session,
// built through parseBoardLine so the capture exercises the real decode path. Never real data.
func fakeRemoteBoards(now: Date = Date()) -> [(host: String, rows: [AgentRow])] {
    let t = now.timeIntervalSince1970
    let rows: [[String: Any]] = [
        ["sessionId": "fake-remote-1", "status": "blocked", "label": "lighthouse", "cwd": "/Users/demo/src/lighthouse",
         "dirName": "lighthouse", "dirPath": "src/lighthouse", "isWorktree": false, "statusSince": t - 140,
         "backend": "rex", "model": "claude-opus-5-5", "effort": "high", "contextPct": 0.31,
         "contextWindow": 1_000_000, "branch": "main", "changedFiles": 2, "repoKey": "/Users/demo/src/lighthouse/.git",
         "repoName": "lighthouse", "activity": L("ビーコンの再試行を実装", "Implement beacon retries"),
         "question": L("リトライ上限を 5 回にしますか？", "Cap the retries at 5?"),
         "updatedAt": t - 140, "rexPane": ["blockId": "block:demo-1", "windowId": "window:demo-1"]],
        ["sessionId": "fake-remote-2", "status": "working", "label": "orchard-api", "cwd": "/Users/demo/src/orchard-api",
         "dirName": "orchard-api", "dirPath": "src/orchard-api", "isWorktree": true, "statusSince": t - 600,
         "backend": "rex", "model": "claude-sonnet-5", "effort": "medium", "contextPct": 0.12,
         "contextWindow": 1_000_000, "branch": "feat/harvest-export", "changedFiles": 7,
         "repoKey": "/Users/demo/src/orchard-api/.git", "repoName": "orchard-api",
         "activity": L("エクスポート API のテストを追加", "Add tests for the export API"),
         "updatedAt": t - 5, "rexPane": ["blockId": "block:demo-2", "windowId": "window:demo-2"]],
    ]
    let line = boardLine(["proto": boardProtocolVersion, "type": "snapshot", "host": "studio.local", "at": t,
                          "rows": rows])
    guard case .snapshot(_, _, let parsed)? = parseBoardLine(line, via: "studio") else { return [] }
    return [("studio", parsed)]
}

// Diagnostic: the blocked remote rows that arrived with no question (the viewer's popover then has
// only the one-line lastMessage), each blocked episode once — `seen` holds host|session|statusSince.
func remoteQuestionGaps(_ rows: [AgentRow], seen: inout Set<String>) -> [AgentRow] {
    rows.filter { r in
        guard r.status == "blocked", (r.question ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return false }
        return seen.insert("\(r.remoteHost ?? "")|\(r.sessionId)|\(r.statusSince.timeIntervalSince1970)").inserted
    }
}
