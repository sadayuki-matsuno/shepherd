import Foundation

// Rex stage 2 (#39): the board socket protocol, remote rows, the Tailscale endpoint's auth
// decisions, the remote watcher's pure decisions, and the Rex app-client match over Tailscale.

private func richLocalRow() -> AgentRow {
    var row = richLocalRowBase()
    row.question = "Pick A or B?"
    return row
}

private func richLocalRowBase() -> AgentRow {
    let pane = RexPane(server: "unix:///Users/me/rex/server.sock", blockId: "block:b1", windowId: "window:w1")
    let monitor = MonitorTask(taskId: "bt1", description: "watch CI", startedAt: Date(timeIntervalSince1970: 1_800_000_050),
                              timeoutMs: 60_000, persistent: false)
    return AgentRow(sessionId: "11111111-aaaa", model: modelInfo(from: "claude-opus-5-5"),
                    advisor: modelInfo(from: "claude-fable-5"), contextPct: 0.42,
                    permissionMode: "plan", status: "blocked", label: "shepherd-c3", cwd: "/Users/me/src/shepherd",
                    dirName: "shepherd", dirPath: "src/shepherd", branch: "feat/x", changedFiles: 3, issueNo: 39,
                    prNo: 40, prUrl: "https://github.com/o/r/pull/40", ciState: .fail,
                    repoKey: "/Users/me/src/shepherd/.git", repoName: "shepherd", isWorktree: true,
                    activity: "Implementing stage 2",
                    links: [AgentLink(label: "Artifact", url: "https://claude.ai/a/1", favicon: "📊", title: "Report")],
                    statusSince: Date(timeIntervalSince1970: 1_800_000_000), backend: .rex,
                    zellijSession: "zs", zellijPaneId: "7", stale: false, parentSessionId: nil,
                    subagents: [SubagentRecord(agentId: "a1", type: "Explore", name: "scout", working: true)],
                    zellijSendable: true, updatedAt: Date(timeIntervalSince1970: 1_800_000_100),
                    lastMessage: "Which option?", startedAt: Date(timeIntervalSince1970: 1_799_999_000),
                    isBackground: false, pid: 4242, needs: "confirm the marking style", editorBundleId: "com.microsoft.VSCode",
                    termProgram: "rex", entrypoint: "cli", configDir: "/Users/me/.claude-work", effort: "xhigh",
                    fastMode: true, shellRunning: true, monitors: [monitor], contextWindowTokens: 1_000_000,
                    rexPane: pane)
}

private func jsonObject(_ line: String) -> [String: Any]? {
    line.data(using: .utf8).flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
}

// Read one newline-terminated line from a connected socket (test-side client).
private func readLine(_ fd: Int32) -> String? {
    var buf = [UInt8]()
    var byte: UInt8 = 0
    while read(fd, &byte, 1) == 1 {
        if byte == 10 { return String(decoding: buf, as: UTF8.self) }
        buf.append(byte)
    }
    return nil
}

private func connectUnix(_ path: String) -> Int32? {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &addr.sun_path) { raw in
        let bytes = Array(path.utf8)
        for (i, b) in bytes.enumerated() where i < raw.count - 1 { raw[i] = b }
    }
    let ok = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    if ok != 0 { close(fd); return nil }
    var tv = timeval(tv_sec: 3, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    return fd
}

private func connectTCP(_ port: UInt16) -> Int32? {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    let ok = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    if ok != 0 { close(fd); return nil }
    var tv = timeval(tv_sec: 5, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    return fd
}

private func send(_ fd: Int32, _ s: String) {
    let bytes = Array((s + "\n").utf8)
    _ = bytes.withUnsafeBytes { write(fd, $0.baseAddress, bytes.count) }
}

func runBoardTests() {
    test("parseBoardRequest: cc-daemon style ops, proto checked") {
        expectEq(parseBoardRequest("{\"proto\":1,\"op\":\"list\"}"), .list)
        expectEq(parseBoardRequest("{\"op\":\"subscribe\",\"proto\":1}"), .subscribe)
        expectEq(parseBoardRequest("{\"proto\":2,\"op\":\"list\"}"), .invalid("EPROTO"), "a future proto is refused")
        expectEq(parseBoardRequest("{\"op\":\"list\"}"), .invalid("EPROTO"), "a missing proto is refused too")
        expectEq(parseBoardRequest("{\"proto\":1,\"op\":\"kill\"}"), .invalid("EBADOP"))
        expectEq(parseBoardRequest("hello"), .invalid("EBADREQ"))
        let err = jsonObject(boardErrorLine("EPROTO"))
        expectEq(err?["type"] as? String, "error")
        expectEq(err?["error"] as? String, "EPROTO")
        expectEq(err?["proto"] as? Int, 1)
    }

    test("boardRowsPayload: exposes the shared fields, drops the local-only ones") {
        let payload = boardRowsPayload([richLocalRow()])
        expectEq(payload.count, 1)
        let r = payload.first ?? [:]
        expectEq(r["sessionId"] as? String, "11111111-aaaa")
        expectEq(r["status"] as? String, "blocked")
        expectEq(r["label"] as? String, "shepherd-c3")
        expectEq(r["activity"] as? String, "Implementing stage 2")
        expectEq(r["model"] as? String, "claude-opus-5-5")
        expectEq(r["effort"] as? String, "xhigh")
        expectEq(r["contextPct"] as? Double, 0.42)
        expectEq(r["branch"] as? String, "feat/x")
        expectEq(r["changedFiles"] as? Int, 3)
        expectEq(r["prNo"] as? Int, 40)
        expectEq(r["ci"] as? String, "fail")
        expectEq(r["question"] as? String, "Pick A or B?", "the blocked question rides along")
        expectEq(r["needs"] as? String, "confirm the marking style")
        expectEq(r["cwd"] as? String, "/Users/me/src/shepherd")
        expectEq(r["lastMessage"] as? String, "Which option?")
        expectEq((r["links"] as? [[String: Any]])?.first?["url"] as? String, "https://claude.ai/a/1")
        expectEq((r["subagents"] as? [[String: Any]])?.first?["name"] as? String, "scout")
        let pane = r["rexPane"] as? [String: Any]
        expectEq(pane?["blockId"] as? String, "block:b1")
        expectEq(pane?["windowId"] as? String, "window:w1")
        expectNil(pane?["server"], "the pane's REX_SERVER is a path on this Mac — never exported")
        expectEq(r["statusSince"] as? Double, 1_800_000_000)
        for local in ["pid", "zellijSession", "zellijPaneId", "editorBundleId", "configDir"] {
            expectNil(r[local], "\(local) is local-only")
        }
    }

    test("boardRowsPayload: a remote row is never re-exported (no relay loops)") {
        var remote = makeRow(sessionId: "r1", status: "working")
        remote.remoteHost = "studio"
        let payload = boardRowsPayload([makeRow(sessionId: "l1"), remote])
        expectEq(payload.compactMap { $0["sessionId"] as? String }, ["l1"])
    }

    test("parseBoardLine: a snapshot round-trips into remote rows tagged with the viewing host label") {
        let payload = boardRowsPayload([richLocalRow()])
        let line = boardLine(["proto": 1, "type": "snapshot", "host": "studio.local", "at": 1_800_000_200.0,
                              "rows": payload])
        expect(!line.contains("\n"), "one line per message")
        guard case .snapshot(let host, let at, let rows)? = parseBoardLine(line, via: "ma2no-mac-studio") else {
            expect(false, "snapshot expected"); return
        }
        expectEq(host, "studio.local")
        expectEq(at, Date(timeIntervalSince1970: 1_800_000_200))
        expectEq(rows.count, 1)
        guard let r = rows.first else { return }
        expectEq(r.remoteHost, "ma2no-mac-studio")
        expect(r.backend == .rex, "a pane on the remote server stays a rex row")
        expectEq(r.rexPane, RexPane(server: nil, blockId: "block:b1", windowId: "window:w1", host: "ma2no-mac-studio"))
        expect(r.sendable && r.replyable, "reply goes through `rex -S <host> send`")
        expectEq(r.status, "blocked")
        expectEq(r.model?.name, "OPUS")
        expectEq(r.advisor?.name, "FABLE")
        expectEq(r.contextPct, 0.42)
        expectEq(r.contextWindowTokens, 1_000_000)
        expectEq(r.effort, "xhigh")
        expect(r.fastMode, "fast mode")
        expectEq(r.permissionMode, "plan")
        expectEq(r.branch, "feat/x")
        expectEq(r.prNo, 40)
        expect(r.ciState == .fail, "ci")
        expectEq(r.question, "Pick A or B?", "the question crosses as its own field (no transcript here)")
        expectEq(r.needs, "confirm the marking style", "needs stays the daemon's decision — never overwritten by the question")
        expectEq(blockedPreviewText(r), "Pick A or B?", "the card preview leads with the real question")
        expectEq(r.lastMessage, "Which option?")
        expectEq(r.links.first?.title, "Report")
        expectEq(r.subagents.first?.name, "scout")
        expect(r.subagents.first?.working == true, "subagent state")
        expectEq(r.monitors.first?.taskId, "bt1")
        expect(r.shellRunning, "shell mark")
        expectEq(r.statusSince, Date(timeIntervalSince1970: 1_800_000_000))
        expectEq(r.updatedAt, Date(timeIntervalSince1970: 1_800_000_100))
        expectEq(r.repoName, "shepherd")
        expect(r.repoKey != "/Users/me/src/shepherd/.git" && r.repoKey?.contains("ma2no-mac-studio") == true,
               "repo grouping is namespaced per host — a same-path local repo must not merge with it")
        expectNil(r.pid, "no pid crosses the wire")
        expectNil(r.zellijSession)
        expectNil(r.configDir)
        expect(closeMethod(for: r) == .unavailable, "a remote session can't be stopped from here")
    }

    test("remote rows outside a git repo get a host-namespaced key, never the shared local \"other\" key") {
        let row: [String: Any] = ["sessionId": "n1", "status": "idle", "cwd": "/tmp/scratch"]
        guard case .snapshot(_, _, let remoteRows)? = parseBoardLine(boardLine(["proto": 1, "type": "snapshot", "rows": [row]]), via: "studio") else {
            expect(false, "snapshot expected"); return
        }
        guard let remote = remoteRows.first else { expect(false, "row expected"); return }
        expect(remote.repoKey != nil && remote.repoKey != otherSectionKey && remote.repoKey?.contains("studio") == true,
               "a repo-less remote row is keyed per host")
        let local = makeRow(sessionId: "l1", status: "idle")
        let sections = groupByRepo([local, remote])
        expectEq(sections.count, 2, "the local other-section and the remote one stay separate")
        expect(Set(sections.map(repoGroupKey)).count == 2, "their placement keys differ")
        let remoteSection = sections.first { $0.rows.contains { $0.remoteHost != nil } }
        expectNil(remoteSection?.header, "no \"rex-host:…\" gibberish as a column title")
    }

    test("blockedPreviewText: the real question, then the daemon's needs, then lastMessage; blanks skipped") {
        var r = makeRow(sessionId: "p1", status: "blocked")
        r.lastMessage = "Which option?"
        expectEq(blockedPreviewText(r), "Which option?", "no question, no daemon needs → the last message")
        r.needs = "confirm the marking style"
        expectEq(blockedPreviewText(r), "confirm the marking style", "a daemon decision beats the last message")
        r.question = "Pick A or B?"
        expectEq(blockedPreviewText(r), "Pick A or B?", "the real question leads")
        r.question = "  \n"
        r.needs = ""
        expectEq(blockedPreviewText(r), "Which option?", "blank fields don't shadow the next one")
        r.lastMessage = nil
        expectNil(blockedPreviewText(r), "nothing to show")
    }

    test("parseBoardLine: a peer's generic needs never shadows its question or last message") {
        // An older peer sent registry waitingFor ("input needed") as needs; the question / last
        // message must still lead the remote card's preview.
        let row: [String: Any] = ["sessionId": "q1", "status": "blocked", "needs": "input needed",
                                  "question": "Cap the retries at 5?", "lastMessage": "Shall I?"]
        if case .snapshot(_, _, let rows)? = parseBoardLine(boardLine(["proto": 1, "type": "snapshot", "rows": [row]]), via: "h") {
            expectEq(rows.first?.question, "Cap the retries at 5?")
            expectEq(rows.first.flatMap(blockedPreviewText), "Cap the retries at 5?")
        } else { expect(false, "snapshot expected") }
    }

    test("BoardServer: a blocked row published before its question hit the transcript gets it shortly after") {
        let savedProjects = claudeProjectsDir
        claudeProjectsDir = (testTmpDir as NSString).appendingPathComponent("race-projects")
        defer { claudeProjectsDir = savedProjects }
        let cwd = "/tmp/race-repo", sid = "race0000-1111"
        let path = (testTmpDir as NSString).appendingPathComponent("race.sock")
        let server = BoardServer(path: path, hostName: "test-mac")
        expect(server.start(), "server binds")
        var row = makeRow(sessionId: sid, status: "blocked", cwd: cwd)
        row.lastMessage = "Shall I?"
        server.publish(rows: [row])   // registry said waiting; the transcript has no question yet
        if let fd = connectUnix(path) {
            send(fd, "{\"proto\":1,\"op\":\"subscribe\"}")
            if case .snapshot(_, _, let rows)? = parseBoardLine(readLine(fd) ?? "", via: "h") {
                expectNil(rows.first?.question, "no question yet")
            } else { expect(false, "initial snapshot") }
            let dir = (claudeProjectsDir as NSString).appendingPathComponent(sanitizeCwd(cwd))
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let q = #"{"type":"assistant","message":{"content":[{"type":"tool_use","name":"AskUserQuestion","id":"q1","input":{"questions":[{"question":"Cap the retries at 5?","options":[]}]}}]}}"#
            try? (q + "\n").write(toFile: (dir as NSString).appendingPathComponent("\(sid).jsonl"), atomically: true, encoding: .utf8)
            var tv = timeval(tv_sec: 8, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            // No further publish: the server re-reads on its own.
            if case .snapshot(_, _, let rows)? = parseBoardLine(readLine(fd) ?? "", via: "h") {
                expectEq(rows.first?.question, "Cap the retries at 5?", "the late question is re-read and pushed")
            } else { expect(false, "a follow-up snapshot carrying the question") }
            close(fd)
        } else { expect(false, "connect") }
        server.stop()
    }

    test("headerStatusCounts: the header / strip pills count local + displayed remote rows (like the badge)") {
        let local = [makeRow(sessionId: "l1", status: "blocked"), makeRow(sessionId: "l2", status: "idle")]
        var r1 = makeRow(sessionId: "r1", status: "blocked"); r1.remoteHost = "studio"
        var r2 = makeRow(sessionId: "r2", status: "working"); r2.remoteHost = "studio"
        let c = headerStatusCounts(local: local, remote: [r1, r2])
        expectEq(c.blocked, 2, "a remote blocked row counts")
        expectEq(c.working, 1, "a remote working row counts")
        expectEq(c.total, 4)
        let routines: [Routine] = []
        expectEq(c.blocked, attentionCount(rows: local + [r1, r2], routines: routines), "matches the menu-bar badge")
        let none = headerStatusCounts(local: [], remote: [])
        expectEq(none.total, 0)
    }

    test("removableRecord: a remote background record is never `claude rm`-ed from here") {
        var record = makeRow(sessionId: "b0000000-1111", status: "idle", isBackground: true)
        expectEq(removableRecord(record), "b0000000", "local record: rm applies")
        record.remoteHost = "studio"
        expectNil(removableRecord(record), "remote: it isn't in this Mac's agent list")
    }

    test("parseBoardLine: non-rex remote rows are display-only; heartbeat / error / junk") {
        var plain = makeRow(sessionId: "z1", status: "working", backend: .zellij)
        plain.termProgram = "ghostty"
        let line = boardLine(["proto": 1, "type": "snapshot", "rows": boardRowsPayload([plain])])
        if case .snapshot(_, _, let rows)? = parseBoardLine(line, via: "h") {
            expect(rows.first?.backend == .other, "a remote zellij pane can't be reached from here")
            expect(rows.first?.sendable == false && rows.first?.replyable == false, "nor typed into")
        } else { expect(false, "snapshot expected") }
        if case .heartbeat(let at)? = parseBoardLine(boardHeartbeatLine(at: Date(timeIntervalSince1970: 5)), via: "h") {
            expectEq(at, Date(timeIntervalSince1970: 5))
        } else { expect(false, "heartbeat expected") }
        if case .error(let code)? = parseBoardLine(boardErrorLine("EPROTO"), via: "h") {
            expectEq(code, "EPROTO")
        } else { expect(false, "error expected") }
        expectNil(parseBoardLine("garbage", via: "h"))
        expectNil(parseBoardLine("{\"proto\":2,\"type\":\"snapshot\",\"rows\":[]}", via: "h"), "a future proto isn't guessed at")
        let partial = "{\"proto\":1,\"type\":\"snapshot\",\"rows\":[{\"status\":\"idle\"},{\"sessionId\":\"ok\",\"status\":\"idle\"},7]}"
        if case .snapshot(_, _, let rows)? = parseBoardLine(partial, via: "h") {
            expectEq(rows.map { $0.sessionId }, ["ok"], "malformed rows are skipped, the rest kept")
        } else { expect(false, "snapshot expected") }
    }

    test("remoteBoardStale: 90 s without any line dims the host's rows") {
        let now = Date(timeIntervalSince1970: 1000)
        expect(!remoteBoardStale(lastHeard: now.addingTimeInterval(-89), now: now), "fresh")
        expect(remoteBoardStale(lastHeard: now.addingTimeInterval(-91), now: now), "stale")
        expect(remoteBoardStale(lastHeard: nil, now: now), "never heard = stale")
        expectEq(remoteBoardStaleAfter, 90)
    }

    test("fakeRemoteBoards: the screenshot seam builds tagged, invented rows") {
        let boards = fakeRemoteBoards()
        expect(!boards.isEmpty, "at least one fake host")
        for b in boards {
            expect(!b.rows.isEmpty, "rows for \(b.host)")
            expect(b.rows.allSatisfy { $0.remoteHost == b.host }, "tagged with their host")
        }
        expect(boards.flatMap { $0.rows }.contains { $0.status == "blocked" }, "shows the blocked state")
    }

    test("parseRexHosts: rex hosts --json → the labelled hosts to watch (measured 2026-12-21)") {
        let json = """
        {"home":{"label":"","endpoint":"unix:///x","this_machine":true,"reached":true},
         "hosts":[{"host":{"endpoints":["https://ma2no-mac.barbel-betta.ts.net"],"id":"host:1","label":"ma2no-mac-studio"},"from":"home","held":false},
                  {"host":{"id":"host:2","label":""},"from":"home"},
                  {"host":{"id":"host:3","label":"mini","endpoints":["unix:///tmp/rex.sock"]},"from":"this_machine"},
                  {"host":{"id":"host:4","label":"air","endpoints":["unix:///x","https://air.tail.ts.net:8443/rex"]}}],
         "warnings":[]}
        """
        // Only the labels: the endpoint is the Rex server's own tailnet node, not the Mac's OS
        // Tailscale node, so no board address is taken from it (landmine 2026-12-21).
        expectEq(parseRexHosts(json), ["ma2no-mac-studio", "mini", "air"])
        expectEq(parseRexHosts("{\"hosts\":[]}")?.count, 0)
        expectNil(parseRexHosts("nope"))
    }

    test("board-endpoint.json: encode → parse round-trip; IPv4 dialed first; fail closed") {
        let data = boardEndpointJSON(port: 47619, addresses: ["fd7a:115c:a1e0::9b01:89db", "100.107.137.76"], userId: 8421)
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        expectEq(obj?["proto"] as? Int, 1)
        expectEq(obj?["port"] as? Int, 47619)
        expectEq(obj?["user_id"] as? Int, 8421)
        expectEq(obj?["addresses"] as? [String], ["fd7a:115c:a1e0::9b01:89db", "100.107.137.76"], "written as bound")
        let ep = parseBoardEndpoint(data)
        expectEq(ep?.port, 47619)
        expectEq(ep?.userId, 8421)
        expectEq(ep?.addresses ?? [], ["100.107.137.76", "fd7a:115c:a1e0::9b01:89db"], "IPv4 first, then the others")
        func parse(_ s: String) -> BoardEndpoint? { parseBoardEndpoint(s.data(using: .utf8)!) }
        expectNil(parse("{\"proto\":2,\"port\":47619,\"addresses\":[\"100.64.0.1\"]}"), "another proto")
        expectNil(parse("{\"proto\":1,\"port\":0,\"addresses\":[\"100.64.0.1\"]}"), "port 0")
        expectNil(parse("{\"proto\":1,\"port\":70000,\"addresses\":[\"100.64.0.1\"]}"), "port out of range")
        expectNil(parse("{\"proto\":1,\"port\":47619,\"addresses\":[]}"), "empty = not listening")
        expectNil(parse("{\"proto\":1,\"port\":47619,\"addresses\":[\"192.168.1.5\",\"evil.example.com\"]}"),
                  "only Tailscale addresses are ever dialed")
        expectEq(parse("{\"proto\":1,\"port\":47619,\"addresses\":[\"192.168.1.5\",\"100.64.0.1\"]}")?.addresses ?? [],
                 ["100.64.0.1"], "a non-Tailscale address is dropped")
        expectNil(parse("{\"proto\":1,\"port\":47619,\"addresses\":[\"100.64.0.1\"]}")?.userId, "user_id is optional")
        expectNil(parse("junk"))
        expectNil(parse(""), "an empty file")
    }

    test("writeBoardEndpointFile: atomic, mode 0600; removeBoardEndpointFile deletes it") {
        let dir = (testTmpDir as NSString).appendingPathComponent("ep-\(getpid())")
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let path = (dir as NSString).appendingPathComponent("board-endpoint.json")
        expect(writeBoardEndpointFile(boardEndpointJSON(port: 1, addresses: ["100.64.0.1"], userId: 1), to: path), "first write")
        expect(writeBoardEndpointFile(boardEndpointJSON(port: 47619, addresses: ["100.64.0.2"], userId: 2), to: path), "replace")
        let attrs = try? FileManager.default.attributesOfItem(atPath: path)
        expectEq((attrs?[.posixPermissions] as? NSNumber)?.intValue, 0o600, "only this user can read it")
        expectEq(FileManager.default.contents(atPath: path).flatMap(parseBoardEndpoint)?.addresses ?? [], ["100.64.0.2"])
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
        expectEq(leftovers, ["board-endpoint.json"], "no temp file left behind")
        removeBoardEndpointFile(at: path)
        expect(!FileManager.default.fileExists(atPath: path), "removed when the listener stops")
        removeBoardEndpointFile(at: path)   // already gone: no crash
    }

    test("boardEndpointFetchDue: a found endpoint holds 10 min; a missing one waits out its backoff") {
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        expect(boardEndpointFetchDue(fetchedAt: nil, found: false, notBefore: .distantPast, now: at), "never fetched")
        expect(!boardEndpointFetchDue(fetchedAt: at, found: true, notBefore: .distantPast, now: at.addingTimeInterval(599)), "cached")
        expect(boardEndpointFetchDue(fetchedAt: at, found: true, notBefore: .distantPast, now: at.addingTimeInterval(601)), "expired")
        expect(!boardEndpointFetchDue(fetchedAt: at, found: false, notBefore: at.addingTimeInterval(10), now: at.addingTimeInterval(5)),
               "missing: backing off")
        expect(boardEndpointFetchDue(fetchedAt: at, found: false, notBefore: at.addingTimeInterval(10), now: at.addingTimeInterval(11)),
               "missing: retried after the backoff")
        expect(boardEndpointFetchDue(fetchedAt: .distantPast, found: true, notBefore: .distantPast, now: at),
               "invalidated after a failed connect → refetched")
    }

    test("boardEndpointUserMismatch: only when both users are known and differ") {
        let ep = BoardEndpoint(port: 47619, addresses: ["100.64.0.1"], userId: 9999)
        expect(boardEndpointUserMismatch(ep, selfUser: 8421), "another Tailscale user")
        expect(!boardEndpointUserMismatch(ep, selfUser: 9999), "same user")
        expect(!boardEndpointUserMismatch(ep, selfUser: nil), "our own user unknown: let the server decide")
        expect(!boardEndpointUserMismatch(BoardEndpoint(port: 47619, addresses: ["100.64.0.1"], userId: nil), selfUser: 8421),
               "a file without user_id")
    }

    test("BoardClient: dials each address in turn until one answers") {
        let server = BoardServer(path: (testTmpDir as NSString).appendingPathComponent("m.sock"), hostName: "remote-mac")
        guard let port = server.startTCP(addresses: ["127.0.0.1"], port: 0, authorize: { _, _ in true })?.port else {
            expect(false, "server binds"); return
        }
        server.publish(rows: [makeRow(sessionId: "m1", status: "idle")])
        let store = RemoteBoardStore()
        let client = BoardClient(host: "multi", addresses: ["::1", "127.0.0.1"], port: port, store: store)
        expectEq(client.addresses, ["::1", "127.0.0.1"])
        client.connect()
        expect(waitUntil(6) { store.state(for: "multi")?.rows.first?.sessionId == "m1" }, "the second address got through")
        client.disconnect()
        server.stop()
    }

    test("parseTailscaleStatus: running, self user, only Tailscale addresses; fail closed otherwise") {
        let status = """
        {"Version":"1.80.0","BackendState":"Running","TailscaleIPs":["100.101.102.103","fd7a:115c:a1e0::1"],
         "Self":{"ID":"nX","HostName":"pc0037","DNSName":"pc0037.barbel-betta.ts.net.","UserID":8421,
                 "TailscaleIPs":["100.101.102.103","fd7a:115c:a1e0::1","192.168.1.5"],"Online":true},
         "User":{"8421":{"ID":8421,"LoginName":"me@example.com"}}}
        """
        let me = parseTailscaleStatus(status)
        expectEq(me?.userId, 8421)
        expectEq(me?.ips ?? [], ["100.101.102.103", "fd7a:115c:a1e0::1"], "a non-Tailscale address is never listened on")
        expectNil(parseTailscaleStatus(status.replacingOccurrences(of: "\"Running\"", with: "\"Stopped\"")), "not running → no listener")
        expectNil(parseTailscaleStatus(status.replacingOccurrences(of: "\"UserID\":8421,", with: "")), "no self user → no listener")
        let tagged = status.replacingOccurrences(of: "\"UserID\":8421,", with: "\"UserID\":8421,\"Tags\":[\"tag:server\"],")
        expectNil(parseTailscaleStatus(tagged), "a tagged node's user is the shared tagged-devices user — can't authenticate by it")
        let noIPs = status.replacingOccurrences(of: "\"100.101.102.103\",\"fd7a:115c:a1e0::1\",\"192.168.1.5\"", with: "\"192.168.1.5\"")
        expectNil(parseTailscaleStatus(noIPs), "no Tailscale address → nothing to listen on")
        expectNil(parseTailscaleStatus("junk"))
        expectNil(parseTailscaleStatus("{\"BackendState\":\"Running\",\"Self\":{\"UserID\":true,\"TailscaleIPs\":[\"100.64.0.1\"]}}"),
                  "a non-numeric user id is unparseable")
    }

    test("parseTailscaleWhois + tailscalePeerAllowed: only the same tailnet user, never a tagged node; fail closed") {
        let mine = """
        {"Node":{"ID":7,"Name":"studio.barbel-betta.ts.net.","User":8421,"Addresses":["100.70.1.2/32"]},
         "UserProfile":{"ID":8421,"LoginName":"me@example.com","DisplayName":"Me"}}
        """
        let other = mine.replacingOccurrences(of: "8421", with: "9999")
        let tagged = mine.replacingOccurrences(of: "\"User\":8421,", with: "\"User\":8421,\"Tags\":[\"tag:ci\"],")
        expectEq(parseTailscaleWhois(mine)?.userId, 8421)
        expect(parseTailscaleWhois(tagged)?.tagged == true, "tags are read")
        expect(tailscalePeerAllowed(parseTailscaleWhois(mine), selfUser: 8421), "same user → accepted")
        expect(!tailscalePeerAllowed(parseTailscaleWhois(other), selfUser: 8421), "another user (a shared node) → rejected")
        expect(!tailscalePeerAllowed(parseTailscaleWhois(tagged), selfUser: 8421), "a tagged node → rejected")
        expect(!tailscalePeerAllowed(nil, selfUser: 8421), "whois failed → rejected")
        expect(!tailscalePeerAllowed(parseTailscaleWhois(mine), selfUser: nil), "own user unknown → rejected")
        expectNil(parseTailscaleWhois("{\"Node\":{}}"), "no UserProfile → unparseable")
        expectNil(parseTailscaleWhois("junk"))
    }

    test("isTailscaleIP: CGNAT 100.64/10 and fd7a:115c:a1e0::/48 only") {
        for ok in ["100.64.0.1", "100.127.255.254", "100.101.102.103", "fd7a:115c:a1e0::1", "FD7A:115C:A1E0:AB12::5"] {
            expect(isTailscaleIP(ok), ok)
        }
        for bad in ["0.0.0.0", "::", "127.0.0.1", "100.63.255.255", "100.128.0.1", "192.168.1.5", "fd7a:115c:a1e1::1",
                    "fe80::1", "100.64.0", "junk", ""] {
            expect(!isTailscaleIP(bad), bad)
        }
    }

    test("boardTCPPort: fixed and documented") {
        expectEq(boardTCPPort, 47619)
    }

    test("parseRexWhoami: host id + principal (measured 2026-12-21)") {
        let remote = """
        {"principal":{"kind":"tailscale","transport":"tailscale","user_id":"userid:84","login_name":"me@example.com","node":"pc0037"},
         "host_id":"42ece15c","rex_version":"1.0.1"}
        """
        let w = parseRexWhoami(remote)
        expectEq(w?.hostId, "42ece15c")
        expectEq(w?.principal["node"] as? String, "pc0037")
        expectNil(parseRexWhoami("junk"))
    }

    test("rexLocalAppClient: over Tailscale, this Mac's app is the one whoami names — not the host's own app") {
        // `rex -S studio client ls --json`, reduced from a real capture: the studio's own Rex.app is a
        // unix peer with the SAME uid (501) as ours — the stage-1 uid match would pick it.
        let clients = """
        {"clients":[
          {"client_id":"client:studio-app","info":{"kind":"app","label":"ma2no"},"principal":{"kind":"peer","transport":"unix","uid":501}},
          {"client_id":"client:studio-bare","principal":{"kind":"peer","transport":"unix","uid":501}},
          {"client_id":"client:other-mac","info":{"kind":"app","label":"MINI"},"principal":{"kind":"tailscale","transport":"tailscale","user_id":"userid:84","node":"mini"}},
          {"client_id":"client:our-app","info":{"kind":"app","label":"PC0037"},"principal":{"kind":"tailscale","transport":"tailscale","user_id":"userid:84","node":"pc0037","remote_addr":"100.1.1.1:6"}},
          {"client_id":"client:our-cli","info":{"kind":"cli"},"principal":{"kind":"tailscale","transport":"tailscale","user_id":"userid:84","node":"pc0037"}}
        ]}
        """
        let whoami = """
        {"principal":{"kind":"tailscale","transport":"tailscale","user_id":"userid:84","node":"pc0037","remote_addr":"100.1.1.1:9"},"host_id":"h"}
        """
        expectEq(rexLocalAppClient(clients, uid: 501, whoami: whoami), "client:our-app")
        let stranger = """
        {"principal":{"kind":"tailscale","transport":"tailscale","user_id":"userid:99","node":"pc0037"}}
        """
        expectNil(rexLocalAppClient(clients, uid: 501, whoami: stranger), "same node, different tailnet user → not us")
        // The local case through whoami still matches the unix peer of our uid.
        let localWhoami = "{\"principal\":{\"kind\":\"peer\",\"transport\":\"unix\",\"uid\":501,\"pid\":3}}"
        expectEq(rexLocalAppClient(clients, uid: 501, whoami: localWhoami), "client:studio-app")
    }

    test("remoteRetryAfter: exponential backoff, reset after a long healthy run") {
        let first = remoteRetryAfter(previousFailures: 0, ranFor: 2)
        expectEq(first.failures, 1); expectEq(first.delay, 5)
        let third = remoteRetryAfter(previousFailures: 2, ranFor: 2)
        expectEq(third.failures, 3); expectEq(third.delay, 20)
        expectEq(remoteRetryAfter(previousFailures: 20, ranFor: 2).delay, 300, "capped at 5 min")
        let healthy = remoteRetryAfter(previousFailures: 6, ranFor: 600)
        expectEq(healthy.failures, 1, "a connection that ran a while counts as a fresh failure")
        expectEq(healthy.delay, 5)
    }

    test("BoardServer: list / subscribe / bad proto over a real unix socket") {
        let path = (testTmpDir as NSString).appendingPathComponent("b.sock")
        let server = BoardServer(path: path, hostName: "test-mac")
        expect(server.start(), "server binds")
        var mode: mode_t = 0
        var st = stat()
        if stat(path, &st) == 0 { mode = st.st_mode & 0o777 }
        expectEq(mode, 0o600, "owner-only socket")
        server.publish(rows: [makeRow(sessionId: "s1", status: "working")])

        if let fd = connectUnix(path) {
            send(fd, "{\"proto\":1,\"op\":\"list\"}")
            let line = readLine(fd) ?? ""
            if case .snapshot(let host, _, let rows)? = parseBoardLine(line, via: "h") {
                expectEq(host, "test-mac")
                expectEq(rows.map { $0.sessionId }, ["s1"])
            } else { expect(false, "list → snapshot, got \(line)") }
            expectNil(readLine(fd), "list closes after one snapshot")
            close(fd)
        } else { expect(false, "connect") }

        if let fd = connectUnix(path) {
            send(fd, "{\"proto\":9,\"op\":\"list\"}")
            if case .error(let code)? = parseBoardLine(readLine(fd) ?? "", via: "h") { expectEq(code, "EPROTO") }
            else { expect(false, "EPROTO expected") }
            close(fd)
        }

        if let fd = connectUnix(path) {
            send(fd, "{\"proto\":1,\"op\":\"subscribe\"}")
            if case .snapshot(_, _, let rows)? = parseBoardLine(readLine(fd) ?? "", via: "h") {
                expectEq(rows.map { $0.status }, ["working"], "subscribe starts with the snapshot")
            } else { expect(false, "initial snapshot") }
            server.publish(rows: [makeRow(sessionId: "s1", status: "blocked")])
            if case .snapshot(_, _, let rows)? = parseBoardLine(readLine(fd) ?? "", via: "h") {
                expectEq(rows.map { $0.status }, ["blocked"], "a change pushes a fresh snapshot line")
            } else { expect(false, "pushed snapshot") }
            close(fd)
        } else { expect(false, "connect subscribe") }
        server.stop()
        expect(!FileManager.default.fileExists(atPath: path), "stop removes the socket file")
    }

    test("BoardServer TCP: read-only, every connection authorized first; a rejected peer gets EPERM") {
        let server = BoardServer(path: (testTmpDir as NSString).appendingPathComponent("t.sock"), hostName: "tcp-mac")
        var allow = true
        let lock = NSLock()
        var asked: [String] = []
        guard let port = server.startTCP(addresses: ["127.0.0.1"], port: 0, authorize: { ip, port in
            lock.lock(); defer { lock.unlock() }
            asked.append("\(ip):\(port)")
            return allow
        })?.port else { expect(false, "binds 127.0.0.1"); return }
        server.publish(rows: [makeRow(sessionId: "t1", status: "working")])
        if let fd = connectTCP(port) {
            send(fd, "{\"proto\":1,\"op\":\"list\"}")
            if case .snapshot(let host, _, let rows)? = parseBoardLine(readLine(fd) ?? "", via: "h") {
                expectEq(host, "tcp-mac")
                expectEq(rows.map { $0.sessionId }, ["t1"])
            } else { expect(false, "list over TCP") }
            close(fd)
        } else { expect(false, "connect") }
        lock.lock(); expect(asked.count == 1 && asked[0].hasPrefix("127.0.0.1:"), "the peer address went to the authorizer: \(asked)"); lock.unlock()
        if let fd = connectTCP(port) {
            send(fd, "{\"proto\":1,\"op\":\"reply\",\"text\":\"x\"}")
            if case .error(let code)? = parseBoardLine(readLine(fd) ?? "", via: "h") { expectEq(code, "EBADOP", "only list / subscribe") }
            else { expect(false, "EBADOP expected") }
            close(fd)
        }
        lock.lock(); allow = false; lock.unlock()
        if let fd = connectTCP(port) {
            send(fd, "{\"proto\":1,\"op\":\"list\"}")
            if case .error(let code)? = parseBoardLine(readLine(fd) ?? "", via: "h") { expectEq(code, "EPERM") }
            else { expect(false, "a rejected peer gets EPERM, never a snapshot") }
            expectNil(readLine(fd), "and is closed")
            close(fd)
        }
        server.stop()
        expectNil(connectTCP(port), "stop closes the TCP listener too")
    }

    test("BoardServer.startTCP: refuses wildcard addresses") {
        let server = BoardServer(path: (testTmpDir as NSString).appendingPathComponent("w.sock"), hostName: "m")
        expectNil(server.startTCP(addresses: ["0.0.0.0", "::"], port: 0, authorize: { _, _ in true }), "never all interfaces")
        server.stop()
    }

    test("BoardClient: subscribes over TCP, stores tagged rows, notices the drop") {
        let server = BoardServer(path: (testTmpDir as NSString).appendingPathComponent("c.sock"), hostName: "remote-mac")
        guard let port = server.startTCP(addresses: ["127.0.0.1"], port: 0, authorize: { _, _ in true })?.port else {
            expect(false, "server binds"); return
        }
        server.publish(rows: [makeRow(sessionId: "s9", status: "idle")])
        let store = RemoteBoardStore()
        let client = BoardClient(host: "studio", address: "127.0.0.1", port: port, store: store)
        let ended = NSLock()
        var endedHeard: Bool?
        client.onEnd = { heard in ended.lock(); endedHeard = heard; ended.unlock() }
        client.connect()
        expect(waitUntil(3) { store.state(for: "studio")?.rows.first?.sessionId == "s9" }, "snapshot stored")
        expectEq(store.state(for: "studio")?.rows.first?.remoteHost, "studio")
        expect(store.state(for: "studio")?.connected == true, "connected")
        server.publish(rows: [makeRow(sessionId: "s9", status: "working")])
        expect(waitUntil(3) { store.state(for: "studio")?.rows.first?.status == "working" }, "push applied")
        server.stop()
        expect(waitUntil(3) { store.state(for: "studio")?.connected == false }, "a drop is noticed")
        expectEq(store.state(for: "studio")?.rows.count, 1, "rows stay (dimmed by staleness), not wiped")
        expect(waitUntil(3) { ended.lock(); defer { ended.unlock() }; return endedHeard == true }, "onEnd reports a session that heard the board")
    }

    test("BoardClient: an unreachable address ends without hearing anything") {
        let store = RemoteBoardStore()
        // A port nothing listens on (bound then closed).
        let probe = BoardServer(path: (testTmpDir as NSString).appendingPathComponent("p.sock"), hostName: "m")
        let port = probe.startTCP(addresses: ["127.0.0.1"], port: 0, authorize: { _, _ in true })?.port ?? 1
        probe.stop()
        let client = BoardClient(host: "gone", address: "127.0.0.1", port: port, store: store)
        let ended = NSLock()
        var endedHeard: Bool?
        client.onEnd = { heard in ended.lock(); endedHeard = heard; ended.unlock() }
        client.connect()
        expect(waitUntil(6) { ended.lock(); defer { ended.unlock() }; return endedHeard == false }, "refused → onEnd(false)")
        expect(!client.isActive, "inactive after the failed attempt")
    }

    test("boardRowsPayload/parseBoardLine: hasProcess crosses the wire (pid itself never does)") {
        let live = makeRow(sessionId: "c1000000-live", status: "idle", isBackground: true, pid: 77)
        let record = makeRow(sessionId: "c2000000-done", status: "idle", isBackground: true)
        let payload = boardRowsPayload([live, record])
        expectEq(payload.map { $0["hasProcess"] as? Bool }, [true, false])
        expect(payload.allSatisfy { $0["pid"] == nil }, "pid stays local")
        let line = boardLine(["proto": 1, "type": "snapshot", "rows": payload])
        guard case .snapshot(_, _, let rows)? = parseBoardLine(line, via: "studio") else { expect(false, "snapshot"); return }
        expectEq(rows.map { $0.remoteHasProcess }, [true, false])
        expect(rows.allSatisfy { $0.pid == nil }, "no pid on a remote row")
        // An older peer sends no hasProcess: unknown, not "finished".
        let old = "{\"proto\":1,\"type\":\"snapshot\",\"rows\":[{\"sessionId\":\"c3\",\"status\":\"idle\",\"isBackground\":true}]}"
        if case .snapshot(_, _, let rows)? = parseBoardLine(old, via: "studio") {
            expectNil(rows.first?.remoteHasProcess, "absent key = unknown")
        } else { expect(false, "snapshot expected") }
    }

    test("parseBoardLine: a peer's finished record is never blocked or working, even from an unfixed peer (2026-12-23)") {
        // A peer built before the local fix still sends its pid-less background record at the CLI's
        // stale "blocked" — it must not count toward this Mac's waiting pill / badge.
        func row(_ fields: String) -> AgentRow? {
            let line = "{\"proto\":1,\"type\":\"snapshot\",\"rows\":[{\"sessionId\":\"e1\",\(fields)}]}"
            guard case .snapshot(_, _, let rows)? = parseBoardLine(line, via: "studio") else { return nil }
            return rows.first
        }
        let dead = row("\"status\":\"blocked\",\"isBackground\":true,\"hasProcess\":false,\"question\":\"Which?\",\"needs\":\"pick\",\"lastMessage\":\"Which one?\"")
        expectEq(dead?.status, "idle", "finished record → idle")
        expectNil(dead?.question, "its question is dropped")
        expectNil(dead?.needs, "and the daemon decision")
        expectEq(dead?.lastMessage, "Which one?", "the last message stays")
        expectEq(row("\"status\":\"working\",\"isBackground\":true,\"hasProcess\":false")?.status, "idle")
        expectEq(row("\"status\":\"error\",\"isBackground\":true,\"hasProcess\":false")?.status, "error",
                 "a failed record keeps its error")
        expectEq(row("\"status\":\"blocked\",\"isBackground\":true,\"hasProcess\":true,\"needs\":\"pick\"")?.status,
                 "blocked", "a live peer worker's block is real")
        expectEq(row("\"status\":\"blocked\",\"isBackground\":true")?.status, "blocked",
                 "an older peer without hasProcess is taken at its word")
        let counted = [dead].compactMap { $0 }
        expectEq(attentionCount(rows: counted, routines: []), 0, "not in the badge")
    }

    test("partitionRecords / parkedChip: remote background rows go by hasProcess; rm stays local-only") {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func remote(_ id: String, has: Bool?) -> AgentRow {
            var r = makeRow(sessionId: id, status: "idle", statusSince: now.addingTimeInterval(-60), isBackground: true)
            r.remoteHost = "studio"
            r.remoteHasProcess = has
            return r
        }
        let liveWorker = remote("d1000000-live", has: true)
        let finished = remote("d2000000-done", has: false)
        let unknown = remote("d3000000-old", has: nil)
        let p = partitionRecords([liveWorker, finished, unknown])
        expectEq(p.records.map { $0.sessionId }, ["d2000000-done"], "a finished remote record folds into the archive lane")
        expectEq(p.live.map { $0.sessionId }, ["d1000000-live", "d3000000-old"], "live + unknown (old peer) stay live")
        expectNil(removableRecord(finished), "still never `claude rm`-ed from here")
        expect(parkedChip(liveWorker, now: now) != nil, "a parked remote worker gets the chip")
        expectNil(parkedChip(finished, now: now), "a finished record isn't parked")
        expectNil(parkedChip(unknown, now: now), "unknown → no claim either way")
        var withPid = remote("d4000000-x", has: false)
        withPid.pid = 5
        expectNil(parkedChip(withPid, now: now), "a remote row goes by hasProcess, never a pid")
    }

    test("remoteSelfDecision: no local host id → undecided (nil), never 'not self'") {
        expectNil(remoteSelfDecision(remoteHostId: "h1", localHostId: nil), "can't tell without our own id")
        expectNil(remoteSelfDecision(remoteHostId: nil, localHostId: nil))
        expectEq(remoteSelfDecision(remoteHostId: "h1", localHostId: "h1"), true)
        expectEq(remoteSelfDecision(remoteHostId: "h2", localHostId: "h1"), false)
        expectEq(remoteSelfDecision(remoteHostId: nil, localHostId: "h1"), false, "a host without an id isn't us")
    }

    test("remoteSelfDecision: no host_id → fall back to instance_id; neither → undecided") {
        expectEq(remoteSelfDecision(remoteHostId: nil, localHostId: nil, remoteInstanceId: "i1", localInstanceId: "i1"), true)
        expectEq(remoteSelfDecision(remoteHostId: nil, localHostId: nil, remoteInstanceId: "i2", localInstanceId: "i1"), false)
        expectEq(remoteSelfDecision(remoteHostId: nil, localHostId: nil, remoteInstanceId: nil, localInstanceId: "i1"), false)
        expectNil(remoteSelfDecision(remoteHostId: "h", localHostId: nil, remoteInstanceId: "i1", localInstanceId: nil), "no local identity at all")
        expectEq(remoteSelfDecision(remoteHostId: "h1", localHostId: "h1", remoteInstanceId: "x", localInstanceId: "y"), true, "host id wins")
    }

    test("parseRexWhoami: instance id") {
        expectEq(parseRexWhoami(#"{"principal":{},"instance_id":"abc"}"#)?.instanceId, "abc")
        expectNil(parseRexWhoami(#"{"principal":{}}"#)?.instanceId)
    }

    test("remoteCheckFresh: decided results last 10 min, an unreachable host is retried after 90 s") {
        let at = Date(timeIntervalSince1970: 1000)
        expect(remoteCheckFresh(isSelf: false, at: at, now: at.addingTimeInterval(599)), "decided, fresh")
        expect(!remoteCheckFresh(isSelf: true, at: at, now: at.addingTimeInterval(601)), "decided, expired")
        expect(remoteCheckFresh(isSelf: nil, at: at, now: at.addingTimeInterval(89)), "unreachable: negative-cached")
        expect(!remoteCheckFresh(isSelf: nil, at: at, now: at.addingTimeInterval(91)), "unreachable: retried")
    }

    test("RemoteWatchControl: a tick mid-reconcile isn't lost — exactly one follow-up run, none after shutdown") {
        let c = RemoteWatchControl()
        expect(c.claimReconcile(), "first tick enqueues")
        expect(!c.claimReconcile(), "a second tick while one is pending/running isn't enqueued")
        expect(!c.claimReconcile(), "…and several coalesce into one rerun")
        expect(c.finishReconcile(), "the dropped tick asks for one more run")
        expect(!c.finishReconcile(), "only one rerun")
        expect(c.claimReconcile(), "afterwards the next tick enqueues again")
        expect(!c.finishReconcile(), "no tick meanwhile → no rerun")
        expect(c.claimReconcile(), "claim released")
        expect(!c.claimReconcile(), "a tick arrives mid-reconcile")
        _ = c.shutDown()
        expect(!c.finishReconcile(), "no rerun after shutdown")
        expect(!c.claimReconcile(), "no reconcile after shutdown")
    }

    test("RemoteBoardStore: updateIfPresent never recreates a removed host; retain drops unwanted labels") {
        let store = RemoteBoardStore()
        store.update("a") { $0.note = "x" }
        store.update("b") { $0.note = "y" }
        store.update("self-label") { $0.note = "unreachable" }
        store.remove("a")
        store.updateIfPresent("a") { $0.connected = false }
        expectNil(store.state(for: "a"), "a client's late write can't resurrect a stopped host")
        store.updateIfPresent("b") { $0.connected = true }
        expect(store.state(for: "b")?.connected == true, "present entries still update")
        store.retain(Set(["b"]))
        expectEq(Array(store.all().keys).sorted(), ["b"], "labels the watcher doesn't want (self / gone) are dropped")
    }

    test("BoardClient: after its host is removed, the reader's late writes don't recreate it") {
        let server = BoardServer(path: (testTmpDir as NSString).appendingPathComponent("d.sock"), hostName: "remote-mac")
        guard let port = server.startTCP(addresses: ["127.0.0.1"], port: 0, authorize: { _, _ in true })?.port else {
            expect(false, "server binds"); return
        }
        server.publish(rows: [makeRow(sessionId: "s7", status: "idle")])
        let store = RemoteBoardStore()
        let client = BoardClient(host: "gone", address: "127.0.0.1", port: port, store: store)
        client.connect()
        expect(waitUntil(3) { store.state(for: "gone")?.rows.isEmpty == false }, "snapshot stored")
        store.remove("gone")
        client.disconnect()
        expect(waitUntil(3) { !client.isActive }, "reader exits")
        server.publish(rows: [makeRow(sessionId: "s7", status: "working")])
        usleep(200_000)
        expectNil(store.state(for: "gone"), "the reader's exit (connected=false) doesn't resurrect it")
        server.stop()
    }

    test("parseTailscaleStatus / parseTailscaleWhois: the node identities used to spot a loopback to ourselves") {
        let status = """
        {"BackendState":"Running","Self":{"ID":"nSelf123","UserID":8421,"TailscaleIPs":["100.101.102.103","fd7a:115c:a1e0::1"]}}
        """
        expectEq(parseTailscaleStatus(status)?.nodeId, "nSelf123", "Self.ID is the node's StableID")
        let whois = """
        {"Node":{"ID":7,"StableID":"nPeer456","User":8421,"Addresses":["100.70.1.2/32","fd7a:115c:a1e0::2/128"]},
         "UserProfile":{"ID":8421,"LoginName":"me@example.com"}}
        """
        let peer = parseTailscaleWhois(whois)
        expectEq(peer?.nodeId, "nPeer456", "whois Node.StableID")
        expectEq(peer?.addresses ?? [], ["100.70.1.2", "fd7a:115c:a1e0::2"], "prefix lengths are stripped")
    }

    test("tailscaleBoardPeerAllowed: our own node looping back over TCP is refused (another local user would pass whois)") {
        let selfIPs = ["100.101.102.103", "fd7a:115c:a1e0::1"]
        func whois(node: String, user: Int64 = 8421, addrs: [String] = ["100.70.1.2/32"]) -> String {
            let a = addrs.map { "\"\($0)\"" }.joined(separator: ",")
            return "{\"Node\":{\"ID\":7,\"StableID\":\"\(node)\",\"User\":\(user),\"Addresses\":[\(a)]},\"UserProfile\":{\"ID\":\(user)}}"
        }
        let other = parseTailscaleWhois(whois(node: "nPeer456"))
        expect(tailscaleBoardPeerAllowed(other, peerIP: "100.70.1.2", selfUser: 8421, selfIPs: selfIPs, selfNodeId: "nSelf123"),
               "another Mac of the same user → accepted")
        expect(!tailscaleBoardPeerAllowed(other, peerIP: "100.101.102.103", selfUser: 8421, selfIPs: selfIPs, selfNodeId: "nSelf123"),
               "the peer address is one of ours → refused")
        expect(!tailscaleBoardPeerAllowed(other, peerIP: "FD7A:115C:A1E0:0::1", selfUser: 8421, selfIPs: selfIPs, selfNodeId: "nSelf123"),
               "IPv6 compared as an address, not as text")
        let selfNode = parseTailscaleWhois(whois(node: "nSelf123"))
        expect(!tailscaleBoardPeerAllowed(selfNode, peerIP: "100.70.1.2", selfUser: 8421, selfIPs: selfIPs, selfNodeId: "nSelf123"),
               "whois says the peer node is Self → refused")
        let ownAddr = parseTailscaleWhois(whois(node: "nOdd", addrs: ["100.101.102.103/32"]))
        expect(!tailscaleBoardPeerAllowed(ownAddr, peerIP: "100.70.1.2", selfUser: 8421, selfIPs: selfIPs, selfNodeId: "nSelf123"),
               "whois names a node holding our own address → refused")
        expect(!tailscaleBoardPeerAllowed(other, peerIP: "100.70.1.2", selfUser: 8421, selfIPs: selfIPs, selfNodeId: nil),
               "our own node id unknown → fail closed")
        expect(!tailscaleBoardPeerAllowed(parseTailscaleWhois(whois(node: "nPeer456", user: 9999)), peerIP: "100.70.1.2",
                                          selfUser: 8421, selfIPs: selfIPs, selfNodeId: "nSelf123"),
               "the same-user rule still applies")
        expect(!tailscaleBoardPeerAllowed(nil, peerIP: "100.70.1.2", selfUser: 8421, selfIPs: selfIPs, selfNodeId: "nSelf123"),
               "whois failed → refused")
    }

    test("boardTickDecision: an unreadable status keeps listeners; only a positive answer tears down") {
        expectEq(boardTickDecision(read: .unreadable, failures: 0), .keep(failures: 1), "one failed read")
        expectEq(boardTickDecision(read: .unreadable, failures: 1), .keep(failures: 2))
        expectEq(boardTickDecision(read: .unreadable, failures: 2), .apply(failures: 3), "3rd failure in a row: treat as stopped")
        expectEq(boardTickDecision(read: .answered, failures: 2), .apply(failures: 0), "a good answer resets the count")
    }

    test("tailscaleStatusRead: nil / garbage output is unreadable; a parsed non-Running state is an answer") {
        expectEq(tailscaleStatusRead(nil), .unreadable, "timeout")
        expectEq(tailscaleStatusRead("not json"), .unreadable, "parse failure")
        expectEq(tailscaleStatusRead("{}"), .unreadable, "no BackendState")
        expectEq(tailscaleStatusRead(#"{"BackendState":"Stopped"}"#), .answered, "Tailscale is down")
        expectEq(tailscaleStatusRead(#"{"BackendState":"Running","Self":{"UserID":1,"Tags":["tag:x"],"TailscaleIPs":["100.64.0.1"]}}"#),
                 .answered, "tagged user: positive answer")
    }

    test("boardListenPlan: bind what isn't bound yet, restart only when a bound address is no longer wanted") {
        let a = "100.64.0.1", b = "fd7a:115c:a1e0::1", c = "100.64.0.9"
        expectEq(boardListenPlan(want: [a, b], listening: []), BoardListenPlan(restart: false, bind: [a, b]), "first tick")
        expectEq(boardListenPlan(want: [a, b], listening: [a, b]), BoardListenPlan(restart: false, bind: []), "steady")
        expectEq(boardListenPlan(want: [a, b], listening: [b, a]), BoardListenPlan(restart: false, bind: []), "order doesn't matter")
        expectEq(boardListenPlan(want: [a, b], listening: [a]), BoardListenPlan(restart: false, bind: [b]),
                 "an address that failed to bind is retried on the next tick, without dropping the live listener")
        expectEq(boardListenPlan(want: [c, b], listening: [a, b]), BoardListenPlan(restart: true, bind: [c, b]),
                 "a bound address went away → close everything and bind the new set")
        expectEq(boardListenPlan(want: [], listening: [a]), BoardListenPlan(restart: true, bind: []), "Tailscale stopped")
        expectEq(boardListenPlan(want: [], listening: []), BoardListenPlan(restart: false, bind: []), "nothing to do")
    }

    test("boardPublishedAddresses: only what is actually bound, in the wanted (dial) order") {
        let a = "100.64.0.1", b = "fd7a:115c:a1e0::1"
        expectEq(boardPublishedAddresses(want: [a, b], bound: [b]), [b], "a failed address is not advertised")
        expectEq(boardPublishedAddresses(want: [a, b], bound: [b, a]), [a, b])
        expectEq(boardPublishedAddresses(want: [b], bound: [a, b]), [b], "a no-longer-wanted address is not advertised")
        expectEq(boardPublishedAddresses(want: [a, b], bound: []), [])
    }

    test("BoardServer.startTCP: returns the addresses it actually bound") {
        let server = BoardServer(path: (testTmpDir as NSString).appendingPathComponent("b.sock"), hostName: "m")
        let r = server.startTCP(addresses: ["127.0.0.1", "0.0.0.0", "junk"], port: 0, authorize: { _, _ in true })
        expectEq(r?.addresses ?? [], ["127.0.0.1"], "the wildcard and the unparseable address were not bound")
        server.stop()
    }

    test("BoardServer.stopTCP: the listener is closed by the time it returns, so the same address:port rebinds at once") {
        let server = BoardServer(path: (testTmpDir as NSString).appendingPathComponent("r.sock"), hostName: "m")
        guard let first = server.startTCP(addresses: ["127.0.0.1"], port: 0, authorize: { _, _ in true }) else {
            expect(false, "server binds"); return
        }
        var rebound = 0
        for _ in 0..<50 {
            server.stopTCP()
            if server.startTCP(addresses: ["127.0.0.1"], port: first.port, authorize: { _, _ in true })?.addresses == ["127.0.0.1"] {
                rebound += 1
            }
        }
        expectEq(rebound, 50, "every immediate rebind succeeded (no EADDRINUSE)")
        server.stop()
    }

    test("BoardServer TCP: at most maxPendingAuth authorizations at once; extra connections are closed unanswered") {
        let server = BoardServer(path: (testTmpDir as NSString).appendingPathComponent("a.sock"), hostName: "m", maxPendingAuth: 2)
        let gate = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var calls = 0
        guard let port = server.startTCP(addresses: ["127.0.0.1"], port: 0, authorize: { _, _ in
            lock.lock(); calls += 1; lock.unlock()
            gate.wait()
            return true
        })?.port else { expect(false, "server binds"); return }
        server.publish(rows: [makeRow(sessionId: "q1", status: "idle")])
        let held = [connectTCP(port), connectTCP(port)].compactMap { $0 }
        expect(waitUntil(3) { lock.lock(); defer { lock.unlock() }; return calls == 2 }, "two authorizations in flight")
        if let extra = connectTCP(port) {
            let started = Date()
            expectNil(readLine(extra), "over the cap: closed without an answer")
            expect(Date().timeIntervalSince(started) < 2, "closed at once, not after a timeout")
            close(extra)
        } else { expect(false, "connect") }
        lock.lock(); expectEq(calls, 2, "no whois was spawned for the extra connection"); lock.unlock()
        gate.signal(); gate.signal()
        for fd in held {
            send(fd, "{\"proto\":1,\"op\":\"list\"}")
            if case .snapshot? = parseBoardLine(readLine(fd) ?? "", via: "h") {} else { expect(false, "held connections are served") }
            close(fd)
        }
        if let fd = connectTCP(port) {
            gate.signal()
            send(fd, "{\"proto\":1,\"op\":\"list\"}")
            if case .snapshot? = parseBoardLine(readLine(fd) ?? "", via: "h") {} else { expect(false, "slots free up again") }
            close(fd)
        } else { expect(false, "connect") }
        server.stop()
    }

    // Root cause of the remote "couldn't read" popover (2026-12-21, measured on CLI 2.1.353): an
    // interactive session does NOT write the AskUserQuestion assistant record (nor the text before
    // it) while the dialog is open — it lands together with the tool_result once answered. So the
    // transcript holds no question for the whole blocked episode, and the only place it exists is
    // the pane's screen. This is a real `rex capture --trim` of that state.
    let askScreen = """
     ▐▛███▛█   Claude Code v2.1.353
    ▝▜██████▀  Haiku 5.5 with medium effort · Claude Ultra
     ▝▝   ▝▝   /private/tmp/askexp


    ❯ Call the AskUserQuestion tool exactly once to ask me: 'Tea or coffee?' with
      options Tea (description: green or black) and Coffee (description: espresso).
      Before calling it, write one short sentence of text. Do nothing else.

    ⏺ お茶かコーヒーか、確認します。

    ────────────────────────────────────────────────────────────────────────────────
      Ask · Drink

      Tea or coffee?
      ❯ 1. Tea
           green or black
        2. Coffee
           espresso
        3. Type something else

      ↑/↓ to navigate · enter to select · esc to cancel
    """

    test("pendingDialogFromScreen: the open AskUserQuestion dialog from a real Rex capture") {
        // Same shape as the transcript's formatBlockedPrompt: the question first (so a one-line view
        // shows the question, not the "Ask · Drink" tab header), then each option with its
        // description on the same line.
        expectEq(pendingDialogFromScreen(askScreen),
                 "Tea or coffee?\n  1. Tea — green or black\n  2. Coffee — espresso\n  3. Type something else",
                 "the question, then its numbered options with descriptions")
    }

    test("pendingDialogFromScreen: a permission prompt reads too; an idle input box / plain text is nil") {
        let permission = """
        ⏺ Bash(git clean -fdx)
        ────────────────────────────────────────
         Bash command

           git clean -fdx

         Do you want to proceed?
         ❯ 1. Yes
           2. No, and tell Claude what to do differently (esc)

         Esc to cancel · Tab to amend
        """
        expectEq(pendingDialogFromScreen(permission),
                 "Do you want to proceed?\n  1. Yes\n  2. No, and tell Claude what to do differently (esc)\n\nBash command\n\n  git clean -fdx",
                 "question and options first, the context after")
        let idle = """
        ⏺ Here is the plan:
          1. Read the file
          2. Fix it
        ────────────────────────────────────────
        ❯
        ────────────────────────────────────────
          ? for shortcuts
        """
        expectNil(pendingDialogFromScreen(idle), "an idle input box has no numbered option below the last rule")
        expectNil(pendingDialogFromScreen("1. just a list\n2. no rule"), "no rule, no dialog")
        expectNil(pendingDialogFromScreen(""), "empty capture")
    }

    test("resolveBlockedQuestion: transcript first, then a fresh screen read, the episode's cache only as a fallback") {
        let since = Date(timeIntervalSince1970: 1_800_000_000)
        var screenCalls = 0
        let screen: () -> String? = { screenCalls += 1; return "Tea or coffee?" }
        expectEq(resolveBlockedQuestion(cached: (since, "old"), since: since, transcript: { "from transcript" }, screen: screen),
                 "from transcript", "the transcript record is authoritative once it exists")
        expectEq(screenCalls, 0, "the transcript answers without a capture")
        expectEq(resolveBlockedQuestion(cached: (since, "cached"), since: since, transcript: { nil }, screen: { nil }),
                 "cached", "same blocked episode: kept when the capture fails")
        expectEq(resolveBlockedQuestion(cached: (since.addingTimeInterval(-60), "previous episode"), since: since,
                                        transcript: { nil }, screen: { nil }),
                 nil, "an earlier episode's text is never reused")
        expectEq(resolveBlockedQuestion(cached: (since.addingTimeInterval(-60), "previous episode"), since: since,
                                        transcript: { nil }, screen: screen),
                 "Tea or coffee?")
        expectEq(screenCalls, 1)
        expectNil(resolveBlockedQuestion(cached: nil, since: since, transcript: { nil }, screen: { nil }),
                  "nothing anywhere: nil (the next refresh tries again)")
    }

    test("resolveBlockedQuestion: B asked right after A inside one episode — the fresh screen beats A's cached text") {
        // waiting -> busy -> waiting between two refreshes leaves statusSince unchanged.
        let since = Date(timeIntervalSince1970: 1_800_000_000)
        expectEq(resolveBlockedQuestion(cached: (since, "Question A?"), since: since, transcript: { nil },
                                        screen: { "Question B?" }),
                 "Question B?", "a fresh read wins over the cache")
    }

    test("blockedQuestion: a blocked row whose transcript never gets the question keeps the screen's text") {
        // The transcript holds only the user prompt — the real on-disk state while the dialog is open.
        let savedProjects = claudeProjectsDir
        claudeProjectsDir = (testTmpDir as NSString).appendingPathComponent("noflush-projects")
        defer { claudeProjectsDir = savedProjects }
        let cwd = "/tmp/noflush-repo", sid = "noflush0-1111"
        let dir = (claudeProjectsDir as NSString).appendingPathComponent(sanitizeCwd(cwd))
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try? (#"{"type":"user","message":{"role":"user","content":"ask me tea or coffee"}}"# + "\n")
            .write(toFile: (dir as NSString).appendingPathComponent("\(sid).jsonl"), atomically: true, encoding: .utf8)
        let since = Date(timeIntervalSince1970: 1_800_000_500)
        expectEq(blockedQuestion(sessionId: sid, cwd: cwd, since: since, screen: { askScreen }).map { String($0.prefix(23)) },
                 "Tea or coffee?\n  1. Tea", "read from the screen")
        expectEq(blockedQuestion(sessionId: sid, cwd: cwd, since: since, screen: { nil }).map { String($0.prefix(23)) },
                 "Tea or coffee?\n  1. Tea", "the next refresh keeps it even if the capture fails")
        expectNil(blockedQuestion(sessionId: sid, cwd: cwd, since: since.addingTimeInterval(30), screen: { nil }),
                  "a new blocked episode starts clean")
    }

    test("blockedQuestion: A answered then B asked — the screen's B wins over the transcript's answered A") {
        let savedProjects = claudeProjectsDir
        claudeProjectsDir = (testTmpDir as NSString).appendingPathComponent("answered-projects")
        defer { claudeProjectsDir = savedProjects }
        let cwd = "/tmp/answered-repo", sid = "answered0-1111"
        let dir = (claudeProjectsDir as NSString).appendingPathComponent(sanitizeCwd(cwd))
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let lines = [
            #"{"type":"assistant","message":{"content":[{"type":"tool_use","name":"AskUserQuestion","id":"qA","input":{"questions":[{"question":"Question A?","options":[{"label":"x"}]}]}}]}}"#,
            #"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"qA","content":"x"}]}}"#,
        ]
        try? (lines.joined(separator: "\n") + "\n")
            .write(toFile: (dir as NSString).appendingPathComponent("\(sid).jsonl"), atomically: true, encoding: .utf8)
        let since = Date(timeIntervalSince1970: 1_800_000_900)
        let q = blockedQuestion(sessionId: sid, cwd: cwd, since: since, screen: { askScreen })
        expect(q?.contains("Question A") == false, "the answered question is not shown")
        expectEq(q.map { String($0.prefix(23)) }, "Tea or coffee?\n  1. Tea", "read from the screen")
    }

    test("blockedQuestion: B replaces A's cached screen text within one episode") {
        let savedProjects = claudeProjectsDir
        claudeProjectsDir = (testTmpDir as NSString).appendingPathComponent("ab-projects")
        defer { claudeProjectsDir = savedProjects }
        let since = Date(timeIntervalSince1970: 1_800_001_000)
        let first = blockedQuestion(sessionId: "ab0-1111", cwd: "/tmp/ab-repo", since: since, screen: { askScreen })
        expect(first?.contains("Tea or coffee?") == true, "A is read")
        let second = blockedQuestion(sessionId: "ab0-1111", cwd: "/tmp/ab-repo", since: since,
                                     screen: { askScreen.replacingOccurrences(of: "Tea or coffee?", with: "Milk or sugar?") })
        expect(second?.contains("Milk or sugar?") == true && second?.contains("Tea or coffee?") == false,
               "B is shown, not A's cache")
    }

    test("replyPreviewText: a remote row with no question / needs falls back to its wire lastMessage") {
        var r = makeRow(sessionId: "r1", status: "blocked")
        r.remoteHost = "studio"
        r.lastMessage = "Shall I cap the retries?"
        expectEq(replyPreviewText(r, transcriptQuestion: nil, transcriptLast: nil), "Shall I cap the retries?",
                 "no transcript here: the last message that crossed the wire")
        r.question = "Cap the retries at 5?"
        expectEq(replyPreviewText(r, transcriptQuestion: nil, transcriptLast: nil), "Cap the retries at 5?",
                 "the wire question leads")
        expectEq(replyPreviewText(r, transcriptQuestion: "local Q", transcriptLast: "local last"), "local Q",
                 "a local transcript question still wins")
        r.question = nil; r.needs = "  "
        expectEq(replyPreviewText(r, transcriptQuestion: nil, transcriptLast: "said last"), "said last",
                 "blank needs is skipped; the transcript's last text beats the wire copy")
        r.lastMessage = nil
        expectNil(replyPreviewText(r, transcriptQuestion: nil, transcriptLast: nil), "nothing: the caller shows its fallback")
    }

    test("blockedPreviewText: a remote blocked row parsed off the wire previews the screen-read question") {
        var row = makeRow(sessionId: "q1", status: "blocked", backend: .rex)
        row.question = pendingDialogFromScreen(askScreen)
        row.lastMessage = "an older turn's text"
        let line = boardLine(["proto": 1, "type": "snapshot", "rows": boardRowsPayload([row])])
        if case .snapshot(_, _, let rows)? = parseBoardLine(line, via: "studio") {
            expectEq(rows.first.flatMap(blockedPreviewText), "Tea or coffee?",
                     "the card preview is the question line, not the tab header or the stale last message")
        } else { expect(false, "snapshot expected") }
    }

    // Real `rex capture --trim` tails (CLI 2.1.353, 2026-12-21): a two-question dialog (tab header),
    // a multiSelect one (quote bar, checkboxes, Submit), and the multiSelect one after its pane was
    // shrunk to 70×12 (the rule rewrapped onto two lines; only some options fit, with a "+N more" hint).
    let askTabsScreen = """
    ⏺ 2つの質問をまとめて確認します。

    RULE80
      Ask  Drink   Snack   Submit

      Tea or coffee?
      ❯ 1. Tea
           green or black
        2. Coffee
           espresso
        3. Type something else

      ↑/↓ to navigate · ←/→ to switch · enter to select · esc to cancel
    """.replacingOccurrences(of: "RULE80", with: String(repeating: "─", count: 80))

    let askMultiScreen = """
    ⏺ トッピングの希望を確認します。

    RULE80
      Ask · Toppings

      │ Which toppings do you want on the pizza tonight, considering that we have
      │ guests coming over who might have dietary restrictions?
      ❯ 1. [ ] Cheese
               mozzarella
        2. [ ] Basil
               fresh leaves
        3. [ ] Olives
               black
        4. [ ] Type something else
           Submit

      ↑/↓ to navigate · space to toggle · esc to cancel
    """.replacingOccurrences(of: "RULE80", with: String(repeating: "─", count: 80))

    let askShortPaneScreen = """
    ⏺ トッピングの希望を確認します。

    RULE70
    ──────────
      Ask · Toppings

      │ Which toppings do you want on the pizza tonight, considering that

      │ Which toppings do you want on the pizza tonight, considering
      │ that we have guests coming over who might have dietary
      │ restrictions?
        1. [ ] Cheese
               mozzarella
      ❯ 2. [ ] Basil
               fresh leaves
           Submit
     ↑ 2 more lines · +2 more options
      ↑/↓ to navigate · space to toggle · esc to cancel
    """.replacingOccurrences(of: "RULE70", with: String(repeating: "─", count: 70))

    test("pendingDialogFromScreen: a multi-question dialog drops the tab header and keeps the options") {
        expectEq(pendingDialogFromScreen(askTabsScreen),
                 "Tea or coffee?\n  1. Tea — green or black\n  2. Coffee — espresso\n  3. Type something else")
    }

    test("pendingDialogFromScreen: a multiSelect dialog — quote bar, checkboxes and Submit become the transcript's shape") {
        expectEq(pendingDialogFromScreen(askMultiScreen),
                 "Which toppings do you want on the pizza tonight, considering that we have guests coming over who might have dietary restrictions?\n"
                 + "  1. Cheese — mozzarella\n  2. Basil — fresh leaves\n  3. Olives — black\n  4. Type something else\n"
                 + "  " + L("（複数選択可）", "(multi-select)"))
    }

    test("pendingDialogFromScreen: a short pane keeps the options it shows and says how many are hidden") {
        expectEq(pendingDialogFromScreen(askShortPaneScreen),
                 "Which toppings do you want on the pizza tonight, considering that we have guests coming over who might have dietary restrictions?\n"
                 + "  1. Cheese — mozzarella\n  2. Basil — fresh leaves\n↑ 2 more lines · +2 more options\n"
                 + "  " + L("（複数選択可）", "(multi-select)"))
    }

    test("pendingDialogFromScreen: a dialog taller than 80 lines (a long diff above the options) still reads") {
        let diff = (1...120).map { "   \($0) + let x\($0) = \($0)" }.joined(separator: "\n")
        let screen = String(repeating: "─", count: 40) + "\n Edit file\n\n" + diff
            + "\n\n Do you want to make this edit?\n ❯ 1. Yes\n   2. No\n\n Esc to cancel"
        expectEq(pendingDialogFromScreen(screen)?.hasPrefix("Do you want to make this edit?\n  1. Yes\n  2. No"), true,
                 "the rule above a long dialog is still found")
    }

    test("blockedPreviewText: the card shows only the question line; the reply popover keeps the options") {
        var r = makeRow(sessionId: "c1", status: "blocked")
        r.question = pendingDialogFromScreen(askScreen)
        r.lastMessage = "an older turn's text"
        expectEq(blockedPreviewText(r), "Tea or coffee?", "one line on the card")
        expectEq(replyPreviewText(r, transcriptQuestion: nil, transcriptLast: nil),
                 "Tea or coffee?\n  1. Tea — green or black\n  2. Coffee — espresso\n  3. Type something else",
                 "the popover gets the question and every option")
        let transcriptQ = formatBlockedPrompt(name: "AskUserQuestion", input: ["questions": [[
            "question": "Tea or coffee?",
            "options": [["label": "Tea", "description": "green or black"], ["label": "Coffee", "description": "espresso"]]]]])
        r.question = transcriptQ
        expectEq(blockedPreviewText(r), "Tea or coffee?", "the transcript form: the question line too")
        expectEq(replyPreviewText(r, transcriptQuestion: nil, transcriptLast: nil),
                 "Tea or coffee?\n  1. Tea — green or black\n  2. Coffee — espresso")
        expectEq(replyPreviewText(makeRow(sessionId: "c2", status: "blocked"), transcriptQuestion: transcriptQ, transcriptLast: "x"),
                 "Tea or coffee?\n  1. Tea — green or black\n  2. Coffee — espresso",
                 "a local transcript question reaches the popover with its options")
    }

    test("wire: a screen-read question crosses to another Mac with every option intact") {
        for screen in [askScreen, askTabsScreen, askMultiScreen] {
            var row = makeRow(sessionId: "w1", status: "blocked", backend: .rex)
            row.question = pendingDialogFromScreen(screen)
            row.lastMessage = "said earlier"
            let line = boardLine(["proto": 1, "type": "snapshot", "rows": boardRowsPayload([row])])
            guard case .snapshot(_, _, let rows)? = parseBoardLine(line, via: "studio"), let r = rows.first else {
                expect(false, "snapshot expected"); continue
            }
            expectEq(r.question, row.question, "no trim / cap / collapse on the wire")
            let popover = replyPreviewText(r, transcriptQuestion: nil, transcriptLast: nil) ?? ""
            expect(popover.contains("  1. ") && popover.contains("  2. "), "the viewer's popover lists the options: \(popover)")
            expect(!(blockedPreviewText(r) ?? "").contains("\n"), "the viewer's card line is one line")
        }
    }

    test("remoteQuestionGaps: a blocked remote row with no question is reported once per episode") {
        var seen = Set<String>()
        var blocked = makeRow(sessionId: "g1", status: "blocked")
        blocked.remoteHost = "studio"
        var asked = makeRow(sessionId: "g2", status: "blocked"); asked.remoteHost = "studio"; asked.question = "Q?"
        let working = makeRow(sessionId: "g3", status: "working")
        expectEq(remoteQuestionGaps([blocked, asked, working], seen: &seen).map(\.sessionId), ["g1"])
        expectEq(remoteQuestionGaps([blocked], seen: &seen).count, 0, "the same episode is logged once")
        var later = makeRow(sessionId: "g1", status: "blocked", statusSince: Date(timeIntervalSince1970: 1_800_000_000))
        later.remoteHost = "studio"
        expectEq(remoteQuestionGaps([later], seen: &seen).map(\.sessionId), ["g1"], "a new blocked episode is logged again")
    }
}
