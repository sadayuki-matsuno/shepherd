import Foundation

// Shepherd for iPhone (Rex stage 3): the board protocol's write op (`send`) and peer list (`peers`) — request
// parsing, text rules, target resolution / routing, the result line — plus the golden fixture the
// iPhone app's PhoneCore tests decode (iOS/CoreTests/fixtures).

private func target(_ id: String, status: String = "idle", backend: Backend = .other,
                    zellijSession: String? = nil, zellijPaneId: String? = nil, zellijSendable: Bool = false,
                    rexPane: RexPane? = nil) -> AgentRow {
    AgentRow(sessionId: id, model: nil, contextPct: nil, status: status, label: id, cwd: "/tmp/\(id)",
             dirName: id, dirPath: id, branch: nil, changedFiles: nil, issueNo: nil, prNo: nil, prUrl: nil,
             ciState: nil, repoKey: nil, repoName: nil, isWorktree: false, activity: nil, links: [],
             statusSince: Date(timeIntervalSince1970: 0), backend: backend, zellijSession: zellijSession,
             zellijPaneId: zellijPaneId, stale: false, parentSessionId: nil, subagents: [],
             zellijSendable: zellijSendable, updatedAt: nil, lastMessage: nil, rexPane: rexPane)
}

private func sendLines(_ fd: Int32, _ s: String) {
    let bytes = Array((s + "\n").utf8)
    _ = bytes.withUnsafeBytes { write(fd, $0.baseAddress, bytes.count) }
}

private func readOneLine(_ fd: Int32) -> String? {
    var buf = [UInt8]()
    var byte: UInt8 = 0
    while read(fd, &byte, 1) == 1 {
        if byte == 10 { return String(decoding: buf, as: UTF8.self) }
        buf.append(byte)
    }
    return nil
}

private func dialUnix(_ path: String) -> Int32? {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &addr.sun_path) { raw in
        for (i, b) in Array(path.utf8).enumerated() where i < raw.count - 1 { raw[i] = b }
    }
    let ok = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    if ok != 0 { close(fd); return nil }
    var tv = timeval(tv_sec: 5, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    return fd
}

private func object(_ line: String?) -> [String: Any]? {
    line?.data(using: .utf8).flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
}

// The row and snapshot the golden fixture is made of: every field the iPhone app reads, fixed values.
func phoneFixtureSnapshotLine() -> String {
    var row = AgentRow(sessionId: "fixture-1111-2222", model: modelInfo(from: "claude-opus-5-5"), contextPct: 0.31,
                       status: "blocked", label: "lighthouse", cwd: "/Users/demo/src/lighthouse",
                       dirName: "lighthouse", dirPath: "src/lighthouse", branch: "main", changedFiles: 2,
                       issueNo: nil, prNo: nil, prUrl: nil, ciState: nil, repoKey: "/Users/demo/src/lighthouse/.git",
                       repoName: "lighthouse", isWorktree: false, activity: "ビーコンの再試行を実装", links: [],
                       statusSince: Date(timeIntervalSince1970: 1_799_999_860), backend: .rex, zellijSession: nil,
                       zellijPaneId: nil, stale: false, parentSessionId: nil, subagents: [], zellijSendable: false,
                       updatedAt: Date(timeIntervalSince1970: 1_799_999_860),
                       lastMessage: "Shall I cap the retries?",
                       rexPane: RexPane(server: "unix:///tmp/rex.sock", blockId: "block:f1", windowId: "window:f1"))
    row.question = "リトライ上限を 5 回にしますか？"
    row.permissionMode = "plan"
    row.pid = 4242
    var bg = target("fixture-3333-4444", status: "working")
    bg.isBackground = true
    bg.pid = 77
    var sub = target("fixture-1111-2222/subagents/agent-a1", status: "working")
    sub.isSubagent = true
    sub.parentSessionId = "fixture-1111-2222"
    let rows = boardRowsPayload([row, bg, sub])
    return boardSnapshotLine(host: "fixture-mac.local", name: "Fixture Mac",
                             at: Date(timeIntervalSince1970: 1_800_000_000), rows: rows)
}

func runBoardSendTests() {
    test("parseBoardRequest: send carries a row id and text; peers is a read op") {
        expectEq(parseBoardRequest(#"{"proto":1,"op":"send","id":"s1","text":"run the tests"}"#),
                 .send(id: "s1", text: "run the tests"))
        expectEq(parseBoardRequest(#"{"proto":1,"op":"peers"}"#), .peers)
        expectEq(parseBoardRequest(#"{"proto":1,"op":"send","text":"x"}"#), .invalid("EBADREQ"), "no id")
        expectEq(parseBoardRequest(#"{"proto":1,"op":"send","id":"","text":"x"}"#), .invalid("EBADREQ"), "empty id")
        expectEq(parseBoardRequest(#"{"proto":1,"op":"send","id":"s1"}"#), .invalid("EBADREQ"), "no text")
        expectEq(parseBoardRequest(#"{"proto":1,"op":"send","id":"s1","text":5}"#), .invalid("EBADREQ"), "text not a string")
        expectEq(parseBoardRequest(#"{"proto":2,"op":"send","id":"s1","text":"x"}"#), .invalid("EPROTO"))
    }

    test("boardSendText: newlines / tabs fold to spaces, blanks and control characters refused, capped") {
        expectEq(boardSendText("  hello\nworld\r\n\tagain  "), .ok("hello world again"))
        expectEq(boardSendText("日本語の指示"), .ok("日本語の指示"))
        expectEq(boardSendText(" \n\t "), .refused("EEMPTY"))
        expectEq(boardSendText(""), .refused("EEMPTY"))
        expectEq(boardSendText("rm \u{1B}[2J"), .refused("EBADTEXT"), "an escape sequence never reaches a terminal")
        expectEq(boardSendText("a\u{7F}b"), .refused("EBADTEXT"), "DEL")
        expectEq(boardSendText("a\u{0003}b"), .refused("EBADTEXT"), "^C")
        expectEq(boardSendText("a\u{9B}b"), .refused("EBADTEXT"), "C1 CSI")
        expectEq(boardSendTextLimit, 4000)
        expectEq(boardSendText(String(repeating: "あ", count: 4000)), .ok(String(repeating: "あ", count: 4000)))
        expectEq(boardSendText(String(repeating: "あ", count: 4001)), .refused("ETOOLONG"))
    }

    test("planBoardSend: resolves among local rows only and picks the reply path the HUD uses") {
        let rex = target("rex1", backend: .rex, rexPane: RexPane(server: "unix:///s", blockId: "block:1", windowId: nil))
        let zSingle = target("z1", backend: .zellij, zellijSession: "zs", zellijSendable: true)
        let zPane = target("z2", backend: .zellij, zellijSession: "zs", zellijPaneId: "7")
        let zBlind = target("z3", backend: .zellij, zellijSession: "zs")
        let vscode = target("v1", backend: .vscode)
        let plain = target("t1", backend: .other)
        var bg = target("b1", status: "working"); bg.isBackground = true; bg.pid = 10
        var bgDone = target("b2"); bgDone.isBackground = true
        var sub = target("sa1", backend: .rex, rexPane: RexPane(server: nil, blockId: "block:1", windowId: nil))
        sub.isSubagent = true
        var remote = target("r1", backend: .rex, rexPane: RexPane(server: nil, blockId: "block:9", windowId: nil, host: "studio"))
        remote.remoteHost = "studio"
        let rows = [rex, zSingle, zPane, zBlind, vscode, plain, bg, bgDone, sub, remote]
        func route(_ id: String, _ text: String = "go") -> String {
            switch planBoardSend(id: id, text: text, rows: rows) {
            case .deliver(let row, let r, let t): return "\(row.sessionId):\(r):\(t)"
            case .refuse(let code): return code
            }
        }
        expectEq(route("rex1"), "rex1:terminal:go", "a Rex pane: rex send + enter")
        expectEq(route("z1"), "z1:terminal:go", "single-pane zellij")
        expectEq(route("z2"), "z2:terminal:go", "zellij pane by id")
        expectEq(route("z3"), "EUNSUPPORTED", "a zellij session with no safe target")
        expectEq(route("v1"), "EUNSUPPORTED", "VS Code has no injection path")
        expectEq(route("t1"), "EUNSUPPORTED", "a plain terminal neither")
        expectEq(route("b1"), "b1:daemon:go", "a live background worker: the daemon socket")
        expectEq(route("b2"), "ENOTLIVE", "a finished background record has nobody to read it")
        expectEq(route("sa1"), "EUNSUPPORTED", "a subagent card has no input of its own")
        expectEq(route("r1"), "ENOROW", "another Mac's row is never a target here")
        expectEq(route("nope"), "ENOROW")
        expectEq(route("rex1", "  "), "EEMPTY", "text rules apply before the lookup")
        expectEq(route("rex1", "a\nb"), "rex1:terminal:a b")
    }

    test("boardResultLine: the one-line answer to send") {
        let ok = object(boardResultLine(error: nil))
        expectEq(ok?["proto"] as? Int, 1)
        expectEq(ok?["type"] as? String, "result")
        expectEq(ok?["ok"] as? Bool, true)
        expectNil(ok?["error"])
        let bad = object(boardResultLine(error: "EUNSUPPORTED"))
        expectEq(bad?["ok"] as? Bool, false)
        expectEq(bad?["error"] as? String, "EUNSUPPORTED")
    }

    test("boardPeersPayload: the other Macs this one dials, for the phone") {
        var a = RemoteBoardState(); a.addresses = ["100.70.1.2", "fd7a:115c:a1e0::2"]; a.port = 47619
        a.hostName = "studio.local"; a.connected = true
        var b = RemoteBoardState(); b.addresses = []; b.port = nil   // endpoint never found
        var c = RemoteBoardState(); c.addresses = ["100.70.1.3"]; c.port = 47619
        let peers = boardPeersPayload(["studio": a, "air": b, "mini": c])
        expectEq(peers.compactMap { $0["host"] as? String }, ["mini", "studio"], "sorted; unknown endpoints skipped")
        expectEq(peers.last?["addresses"] as? [String], ["100.70.1.2", "fd7a:115c:a1e0::2"])
        expectEq(peers.last?["port"] as? Int, 47619)
        expectEq(peers.last?["hostName"] as? String, "studio.local")
        expectEq(peers.last?["connected"] as? Bool, true)
        expectEq(peers.first?["connected"] as? Bool, false)
    }

    test("BoardServer: send over board.sock is planned, serialized, delivered and answered") {
        let path = (testTmpDir as NSString).appendingPathComponent("send.sock")
        let server = BoardServer(path: path, hostName: "test-mac")
        let lock = NSLock()
        var delivered: [String] = []
        server.sender = { row, route, text in
            lock.lock(); delivered.append("\(row.sessionId)|\(route)|\(text)"); lock.unlock()
            return row.sessionId != "rex-fail"
        }
        server.peers = { [["host": "studio", "addresses": ["100.70.1.2"], "port": 47619]] }
        expect(server.start(), "server binds")
        let pane = RexPane(server: "unix:///s", blockId: "block:1", windowId: nil)
        server.publish(rows: [target("rex-ok", backend: .rex, rexPane: pane),
                              target("rex-fail", backend: .rex, rexPane: pane), target("vs", backend: .vscode)])
        func ask(_ line: String) -> [String: Any]? {
            guard let fd = dialUnix(path) else { return nil }
            defer { close(fd) }
            sendLines(fd, line)
            return object(readOneLine(fd))
        }
        let ok = ask(#"{"proto":1,"op":"send","id":"rex-ok","text":"テストを実行して\nください"}"#)
        expectEq(ok?["type"] as? String, "result")
        expectEq(ok?["ok"] as? Bool, true)
        let failed = ask(#"{"proto":1,"op":"send","id":"rex-fail","text":"x"}"#)
        expectEq(failed?["ok"] as? Bool, false)
        expectEq(failed?["error"] as? String, "ESEND", "the backend refused the text")
        let refused = ask(#"{"proto":1,"op":"send","id":"vs","text":"x"}"#)
        expectEq(refused?["error"] as? String, "EUNSUPPORTED")
        let long = String(repeating: "長", count: 4000)
        let big = ask(boardLine(["proto": 1, "op": "send", "id": "rex-ok", "text": long]))
        expectEq(big?["ok"] as? Bool, true, "a 4000-character Japanese request (12 KB) is read whole")
        lock.lock()
        expectEq(delivered, ["rex-ok|terminal|テストを実行して ください", "rex-fail|terminal|x", "rex-ok|terminal|\(long)"],
                 "refused sends never reach the backend")
        lock.unlock()
        let peers = ask(#"{"proto":1,"op":"peers"}"#)
        expectEq(peers?["type"] as? String, "peers")
        expectEq((peers?["peers"] as? [[String: Any]])?.first?["host"] as? String, "studio")
        server.stop()
    }

    test("boardSnapshotLine: carries the display name next to the hostname, omits it when unknown") {
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        let named = object(boardSnapshotLine(host: "Mac", name: "ma2no", at: at, rows: []))
        expectEq(named?["host"] as? String, "Mac", "host stays the hostname (peer de-dup keys on it)")
        expectEq(named?["name"] as? String, "ma2no")
        expectEq(named?["type"] as? String, "snapshot")
        expectNil(object(boardSnapshotLine(host: "Mac", name: nil, at: at, rows: []))?["name"], "nil → no key")
        expectNil(object(boardSnapshotLine(host: "Mac", name: "", at: at, rows: []))?["name"], "empty → no key")
    }

    test("BoardServer: snapshots carry the display name it was given") {
        let path = (testTmpDir as NSString).appendingPathComponent("name.sock")
        let server = BoardServer(path: path, hostName: "Mac", displayName: "ma2no")
        expect(server.start(), "server binds")
        server.publish(rows: [])
        if let fd = dialUnix(path) {
            sendLines(fd, #"{"proto":1,"op":"list"}"#)
            let o = object(readOneLine(fd))
            expectEq(o?["host"] as? String, "Mac")
            expectEq(o?["name"] as? String, "ma2no")
            close(fd)
        } else { expect(false, "connect") }
        server.stop()
    }

    test("BoardServer: without a sender (none wired) send is refused, not hung") {
        let path = (testTmpDir as NSString).appendingPathComponent("send-none.sock")
        let server = BoardServer(path: path, hostName: "test-mac")
        expect(server.start(), "server binds")
        server.publish(rows: [target("rex-ok", backend: .rex, rexPane: RexPane(server: nil, blockId: "block:1", windowId: nil))])
        if let fd = dialUnix(path) {
            sendLines(fd, #"{"proto":1,"op":"send","id":"rex-ok","text":"x"}"#)
            expectEq(object(readOneLine(fd))?["error"] as? String, "EUNSUPPORTED")
            close(fd)
        } else { expect(false, "connect") }
        server.stop()
    }

    // The iPhone app decodes exactly what this encoder writes: iOS/test-core.sh reads this file.
    // Regenerate after a wire change with SHEPHERD_WRITE_FIXTURES=1 ./test.sh (then rerun both suites).
    test("iPhone fixtures: iOS/CoreTests/fixtures match the Mac encoder") {
        let dir = "iOS/CoreTests/fixtures"
        let want: [(String, String)] = [
            ("snapshot.ndjson", phoneFixtureSnapshotLine() + "\n" + boardHeartbeatLine(at: Date(timeIntervalSince1970: 1_800_000_030)) + "\n"),
            ("results.ndjson", [boardResultLine(error: nil), boardResultLine(error: "EUNSUPPORTED"),
                                boardErrorLine("EPERM"),
                                boardLine(["proto": 1, "type": "peers",
                                           "peers": [["host": "studio", "hostName": "studio.local", "addresses": ["100.70.1.2"],
                                                      "port": 47619, "connected": true]]])].joined(separator: "\n") + "\n"),
        ]
        for (name, content) in want {
            let path = (dir as NSString).appendingPathComponent(name)
            if ProcessInfo.processInfo.environment["SHEPHERD_WRITE_FIXTURES"] != nil {
                try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
                try? content.write(toFile: path, atomically: true, encoding: .utf8)
            }
            expectEq(try? String(contentsOfFile: path, encoding: .utf8), content, "\(name) is current")
        }
    }
}
