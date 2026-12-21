import Foundation

// Rex stage 2 (#39): the board socket protocol, remote rows, the relay's pure decisions, and the
// Rex app-client match over Tailscale.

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

    test("parseRexHosts: rex hosts --json → labels (measured 2026-12-21)") {
        let json = """
        {"home":{"label":"","endpoint":"unix:///x","this_machine":true,"reached":true},
         "hosts":[{"host":{"endpoints":["https://studio.ts.net"],"id":"host:1","label":"ma2no-mac-studio"},"from":"home","held":false},
                  {"host":{"id":"host:2","label":""},"from":"home"},
                  {"host":{"id":"host:3","label":"mini"},"from":"this_machine"}],
         "warnings":[]}
        """
        expectEq(parseRexHosts(json), ["ma2no-mac-studio", "mini"])
        expectEq(parseRexHosts("{\"hosts\":[]}"), [])
        expectNil(parseRexHosts("nope"))
    }

    test("rexSessionId(labeled:): find the relay session in rex ls --json") {
        let json = """
        {"sessions":[{"session_id":"session:a","label":"polished-bay"},{"session_id":"session:r","label":"shepherd-relay"}]}
        """
        expectEq(rexSessionId(labeled: "shepherd-relay", in: json), "session:r")
        expectNil(rexSessionId(labeled: "shepherd-relay", in: "{\"sessions\":[{\"session_id\":\"session:a\",\"label\":\"x\"}]}"))
        expectNil(rexSessionId(labeled: "shepherd-relay", in: "junk"))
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

    test("relay: forward args use -S <host label>, the relay session, and the literal remote ~ path") {
        let args = relayForwardArgs(host: "ma2no-mac-studio", session: "session:r", localSocket: "/tmp/x/studio.sock")
        expectEq(args, ["--autostart=false", "-S", "ma2no-mac-studio", "forward", "new", "-s", "session:r",
                        "-L", "/tmp/x/studio.sock:~/Library/Application Support/Shepherd/board.sock"])
        expect(!args.contains { $0.contains("REX_SERVER") }, "never REX_SERVER — an unreachable one falls back to local")
    }

    test("relaySocketPath: a safe file name per host, short enough for sun_path") {
        let dir = "/Users/me/Library/Application Support/Shepherd/remote"
        expectEq(relaySocketPath(dir: dir, host: "ma2no-mac-studio"), dir + "/ma2no-mac-studio.sock")
        let odd = relaySocketPath(dir: dir, host: "my host/../x:y")
        expect(!odd.dropFirst(dir.count + 1).contains("/") && !odd.contains(":"), "no slash or colon from the label: \(odd)")
        let long = relaySocketPath(dir: dir, host: String(repeating: "verylonghostlabel", count: 8))
        expect(long.utf8.count <= 103, "fits sun_path (\(long.utf8.count))")
        expect(long != relaySocketPath(dir: dir, host: String(repeating: "verylonghostlabel", count: 9)),
               "long labels still get distinct paths")
    }

    test("relayHostPlan: start new hosts, stop vanished ones") {
        let plan = relayHostPlan(wanted: ["a", "b", "c"], running: ["b", "d"])
        expectEq(plan.start, ["a", "c"])
        expectEq(plan.stop, ["d"])
        let none = relayHostPlan(wanted: [], running: ["x"])
        expectEq(none.start, [])
        expectEq(none.stop, ["x"])
    }

    test("relayAfterExit: exponential backoff, reset after a long healthy run") {
        let first = relayAfterExit(previousFailures: 0, ranFor: 2)
        expectEq(first.failures, 1); expectEq(first.delay, 5)
        let third = relayAfterExit(previousFailures: 2, ranFor: 2)
        expectEq(third.failures, 3); expectEq(third.delay, 20)
        expectEq(relayAfterExit(previousFailures: 20, ranFor: 2).delay, 300, "capped at 5 min")
        let healthy = relayAfterExit(previousFailures: 6, ranFor: 600)
        expectEq(healthy.failures, 1, "a forward that ran a while counts as a fresh failure")
        expectEq(healthy.delay, 5)
    }

    test("orphanForwardPids: an earlier Shepherd's forward for the same local socket") {
        let sock = "/Users/me/Library/Application Support/Shepherd/remote/studio.sock"
        let ps = """
          101 /Applications/Rex Server.app/Contents/MacOS/rex --autostart=false -S studio forward new -s session:r -L \(sock):~/Library/Application Support/Shepherd/board.sock
          102 /Applications/Rex Server.app/Contents/MacOS/rex --autostart=false -S mini forward new -s session:r -L /Users/me/Library/Application Support/Shepherd/remote/mini.sock:~/x
          103 vim \(sock)
          104 /usr/bin/rex forward new -L \(sock)x:~/y
        """
        expectEq(orphanForwardPids(ps, localSocket: sock), [101])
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

    test("BoardClient: subscribes, stores tagged rows, notices the drop") {
        let path = (testTmpDir as NSString).appendingPathComponent("c.sock")
        let server = BoardServer(path: path, hostName: "remote-mac")
        expect(server.start(), "server binds")
        server.publish(rows: [makeRow(sessionId: "s9", status: "idle")])
        let store = RemoteBoardStore()
        let client = BoardClient(host: "studio", socketPath: path, store: store)
        client.connect()
        expect(waitUntil(3) { store.state(for: "studio")?.rows.first?.sessionId == "s9" }, "snapshot stored")
        expectEq(store.state(for: "studio")?.rows.first?.remoteHost, "studio")
        expect(store.state(for: "studio")?.connected == true, "connected")
        server.publish(rows: [makeRow(sessionId: "s9", status: "working")])
        expect(waitUntil(3) { store.state(for: "studio")?.rows.first?.status == "working" }, "push applied")
        server.stop()
        expect(waitUntil(3) { store.state(for: "studio")?.connected == false }, "a drop is noticed")
        expectEq(store.state(for: "studio")?.rows.count, 1, "rows stay (dimmed by staleness), not wiped")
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

    test("relaySelfDecision: no local host id → undecided (nil), never 'not self'") {
        expectNil(relaySelfDecision(remoteHostId: "h1", localHostId: nil), "can't tell without our own id")
        expectNil(relaySelfDecision(remoteHostId: nil, localHostId: nil))
        expectEq(relaySelfDecision(remoteHostId: "h1", localHostId: "h1"), true)
        expectEq(relaySelfDecision(remoteHostId: "h2", localHostId: "h1"), false)
        expectEq(relaySelfDecision(remoteHostId: nil, localHostId: "h1"), false, "a host without an id isn't us")
    }

    test("relaySelfDecision: no host_id → fall back to instance_id; neither → undecided") {
        expectEq(relaySelfDecision(remoteHostId: nil, localHostId: nil, remoteInstanceId: "i1", localInstanceId: "i1"), true)
        expectEq(relaySelfDecision(remoteHostId: nil, localHostId: nil, remoteInstanceId: "i2", localInstanceId: "i1"), false)
        expectEq(relaySelfDecision(remoteHostId: nil, localHostId: nil, remoteInstanceId: nil, localInstanceId: "i1"), false)
        expectNil(relaySelfDecision(remoteHostId: "h", localHostId: nil, remoteInstanceId: "i1", localInstanceId: nil), "no local identity at all")
        expectEq(relaySelfDecision(remoteHostId: "h1", localHostId: "h1", remoteInstanceId: "x", localInstanceId: "y"), true, "host id wins")
    }

    test("parseRexWhoami: instance id") {
        expectEq(parseRexWhoami(#"{"principal":{},"instance_id":"abc"}"#)?.instanceId, "abc")
        expectNil(parseRexWhoami(#"{"principal":{}}"#)?.instanceId)
    }

    test("relayCheckFresh: decided results last 10 min, an unreachable host is retried after 90 s") {
        let at = Date(timeIntervalSince1970: 1000)
        expect(relayCheckFresh(isSelf: false, at: at, now: at.addingTimeInterval(599)), "decided, fresh")
        expect(!relayCheckFresh(isSelf: true, at: at, now: at.addingTimeInterval(601)), "decided, expired")
        expect(relayCheckFresh(isSelf: nil, at: at, now: at.addingTimeInterval(89)), "unreachable: negative-cached")
        expect(!relayCheckFresh(isSelf: nil, at: at, now: at.addingTimeInterval(91)), "unreachable: retried")
    }

    test("RelayControl: a tick mid-reconcile isn't lost — exactly one follow-up run, none after shutdown") {
        let c = RelayControl()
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

    test("RelayControl: children are tracked; shutdown hands them back") {
        let c = RelayControl()
        let p = Process()
        expect(c.adopt(p), "a child is tracked while running")
        expect(!c.isShuttingDown, "not quitting yet")
        let children = c.shutDown()
        expect(children.count == 1 && children.first === p, "shutdown hands back every tracked child")
        expect(c.isShuttingDown, "quitting")
        expect(!c.claimReconcile(), "no reconcile after shutdown")
        expect(!c.adopt(Process()), "a child started after shutdown must be killed by its starter")
        c.release(p)
        expect(c.shutDown().isEmpty, "released children are gone")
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
        expectEq(Array(store.all().keys).sorted(), ["b"], "labels the relay doesn't want (self / gone) are dropped")
    }

    test("BoardClient: after its host is removed, the reader's late writes don't recreate it") {
        let path = (testTmpDir as NSString).appendingPathComponent("d.sock")
        let server = BoardServer(path: path, hostName: "remote-mac")
        expect(server.start(), "server binds")
        server.publish(rows: [makeRow(sessionId: "s7", status: "idle")])
        let store = RemoteBoardStore()
        let client = BoardClient(host: "gone", socketPath: path, store: store)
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
}
