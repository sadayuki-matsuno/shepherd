import Foundation
import Network

// WhistleCore tests — run with iOS/test-core.sh (macOS swiftc, no Xcode).

test("decodeBoardLine: the Mac encoder's snapshot (golden fixture from ./test.sh)") {
    let lines = fixture("snapshot.ndjson").split(separator: "\n").map(String.init)
    expectEq(lines.count, 2, "fixture present")
    guard case .snapshot(let host, let name, let at, let rows)? = decodeBoardLine(lines.first ?? "") else {
        expect(false, "snapshot expected"); return
    }
    expectEq(host, "fixture-mac.local")
    expectEq(name, "Fixture Mac", "the Computer Name rides next to the hostname")
    expectEq(at, 1_800_000_000)
    expectEq(rows.map(\.sessionId), ["fixture-1111-2222", "fixture-3333-4444", "fixture-1111-2222/subagents/agent-a1"])
    let r = rows[0]
    expectEq(r.state, .blocked)
    expectEq(r.label, "lighthouse")
    expectEq(r.cwdName, "lighthouse")
    expectEq(r.activity, "ビーコンの再試行を実装")
    expectEq(r.question, "リトライ上限を 5 回にしますか？")
    expectEq(r.prompt, "リトライ上限を 5 回にしますか？", "the question leads")
    expectEq(r.lastMessage, "Shall I cap the retries?")
    expectEq(r.model, "claude-opus-5-5")
    expectEq(r.modelName, "Opus")
    expectEq(r.branch, "main")
    expectEq(r.backend, "rex")
    expectEq(r.statusSince, 1_799_999_860)
    expect(r.hasProcess == true, "hasProcess")
    expect(r.canReceiveText, "a Rex pane takes text")
    let bg = rows[1]
    expectEq(bg.state, .working)
    expect(bg.isBackground, "background worker")
    expect(bg.canReceiveText, "a live background worker takes text (daemon reply)")
    let sub = rows[2]
    expect(sub.isSubagent, "subagent")
    expect(!sub.canReceiveText, "a subagent card has no input")
    expectEq(sessionsToShow(rows).map(\.sessionId), ["fixture-1111-2222", "fixture-3333-4444"], "subagent cards hidden")
    if case .heartbeat(let at)? = decodeBoardLine(lines[1]) { expectEq(at, 1_800_000_030) } else { expect(false, "heartbeat") }
}

test("decodeBoardLine: result / error / peers lines, junk and future protos") {
    let lines = fixture("results.ndjson").split(separator: "\n").map(String.init)
    expectEq(lines.count, 4)
    if case .result(let ok, let err)? = decodeBoardLine(lines[0]) { expect(ok && err == nil, "ok") } else { expect(false, "result") }
    if case .result(let ok, let err)? = decodeBoardLine(lines[1]) {
        expect(!ok, "refused"); expectEq(err, "EUNSUPPORTED")
    } else { expect(false, "result") }
    if case .error(let code)? = decodeBoardLine(lines[2]) { expectEq(code, "EPERM") } else { expect(false, "error") }
    if case .peers(let peers)? = decodeBoardLine(lines[3]) {
        expectEq(peers, [BoardPeer(host: "studio", hostName: "studio.local", addresses: ["100.70.1.2"], port: 47619, connected: true)])
    } else { expect(false, "peers") }
    expect(decodeBoardLine("garbage") == nil, "junk")
    expect(decodeBoardLine(#"{"proto":2,"type":"heartbeat","at":1}"#) == nil, "a future proto isn't guessed at")
    let partial = #"{"proto":1,"type":"snapshot","rows":[{"status":"idle"},{"sessionId":"ok","status":"idle"},7]}"#
    if case .snapshot(_, let name, _, let rows)? = decodeBoardLine(partial) {
        expect(name == nil, "an older Mac sends no name")
        expectEq(rows.map(\.sessionId), ["ok"], "malformed rows skipped")
        expectEq(rows.first?.label, "ok", "label falls back")
    } else { expect(false, "snapshot") }
}

test("BoardRow: state, prompt fallbacks, read-aloud source") {
    func row(_ o: [String: Any]) -> BoardRow? {
        var base: [String: Any] = ["sessionId": "s", "status": "idle"]
        base.merge(o) { $1 }
        return boardRow(base)
    }
    expectEq(row(["status": "working"])?.state, .working)
    expectEq(row(["status": "error"])?.state, .error)
    expectEq(row(["status": "unknown"])?.state, .idle)
    let blocked = row(["status": "blocked", "needs": "pick one", "lastMessage": "Which?", "question": "  "])
    expectEq(blocked?.prompt, "pick one", "a blank question doesn't shadow needs")
    expectEq(blocked?.readAloudSource, "pick one", "blocked: read the question")
    let idle = row(["lastMessage": "Done. All tests pass.", "activity": "Fix tests"])
    expectEq(idle?.prompt, nil, "only a blocked row has a prompt")
    expectEq(idle?.readAloudSource, "Done. All tests pass.", "otherwise the last message")
    expectEq(row(["activity": "Fix tests"])?.readAloudSource, "Fix tests")
    expect(row(["backend": "vscode"])?.canReceiveText == false, "VS Code: no injection path")
    expect(row(["backend": "zellij"])?.canReceiveText == true, "zellij: the Mac decides")
    expect(row(["isBackground": true, "hasProcess": false])?.canReceiveText == false, "a finished record")
    expectEq(row(["cwd": "/Users/me/src/shepherd"])?.cwdName, "shepherd")
}

test("partitionRecords: finished background records fold below the live sessions, never blocked") {
    func row(_ id: String, _ o: [String: Any]) -> BoardRow {
        var base: [String: Any] = ["sessionId": id, "status": "idle"]
        base.merge(o) { $1 }
        return boardRow(base)!
    }
    let rows = [
        row("live-int", ["status": "working", "hasProcess": true]),
        row("rec-blocked", ["status": "blocked", "isBackground": true, "hasProcess": false,
                            "lastMessage": "Which one?"]),
        row("bg-live", ["status": "blocked", "isBackground": true, "hasProcess": true, "needs": "pick"]),
        row("old-mac-bg", ["status": "working", "isBackground": true]),   // an older Shepherd: no hasProcess
        row("rec-working", ["status": "working", "isBackground": true, "hasProcess": false]),
        row("rec-error", ["status": "error", "isBackground": true, "hasProcess": false]),
    ]
    let (live, records) = partitionRecords(rows)
    expectEq(live.map(\.sessionId), ["live-int", "bg-live", "old-mac-bg"], "a peer without hasProcess stays live")
    expectEq(records.map(\.sessionId), ["rec-blocked", "rec-working", "rec-error"], "order kept")
    expect(records.allSatisfy(\.isFinishedRecord), "records")
    expect(!live.contains(where: \.isFinishedRecord), "live")
    expectEq(rows[1].state, .idle, "a dead record is never 応答待ち, whatever an older Mac says")
    expectEq(rows[1].prompt, nil, "so no question line")
    expectEq(rows[4].state, .idle, "nor working")
    expectEq(rows[5].state, .error, "a failed record keeps its error")
    expectEq(rows[2].state, .blocked, "a live worker's block is real")
    expectEq(rows[3].state, .working, "an older peer's row is taken at its word")
    expect(records.allSatisfy { !$0.canReceiveText }, "records can't take text")
}

test("LineBuffer: NDJSON framing across chunk boundaries") {
    var b = LineBuffer()
    expectEq(b.append(Data("{\"a\":1}\n{\"b\"".utf8)), ["{\"a\":1}"])
    expectEq(b.append(Data(":2}\n\n".utf8)), ["{\"b\":2}"], "blank lines dropped")
    expectEq(b.append(Data("日本".utf8.prefix(4))), [], "a split UTF-8 sequence waits")
    expectEq(b.append(Data("日本\n".utf8.dropFirst(4))), ["日本"])
    var small = LineBuffer(limit: 8)
    _ = small.append(Data("0123456789".utf8))
    expect(small.overflowed, "a runaway line is not our protocol")
}

test("request lines: subscribe / peers / send") {
    expectEq(boardRequestLine(op: "subscribe"), "{\"op\":\"subscribe\",\"proto\":1}\n")
    let send = sendRequestLine(id: "s1", text: "テストを実行して")
    expect(send.hasSuffix("\n") && send.filter { $0 == "\n" }.count == 1, "one line")
    let obj = (try? JSONSerialization.jsonObject(with: Data(send.utf8))) as? [String: Any]
    expectEq(obj?["op"] as? String, "send")
    expectEq(obj?["id"] as? String, "s1")
    expectEq(obj?["text"] as? String, "テストを実行して")
    expectEq(obj?["proto"] as? Int, 1)
    expect(sendRequestLine(id: "s", text: "a\nb").filter { $0 == "\n" }.count == 1, "a newline in the text is escaped")
    expect(sendErrorDescription("EUNSUPPORTED").contains("VS Code"), "readable reason")
    expect(!sendErrorDescription("EWHATEVER").isEmpty, "unknown code still says something")
}

test("parseHostList: names, IPs, ports, IPv6, dedupe, invalid entries") {
    let p = parseHostList("studio.tail1234.ts.net\n100.70.1.2:5000, mini\n[fd7a:115c:a1e0::2]:47620\nfd7a:115c:a1e0::3\n\nstudio.tail1234.ts.net\nbad_host!\nx:0\nhttp://x", defaultPort: 47619)
    expectEq(p.hosts, [HostEndpoint(host: "studio.tail1234.ts.net", port: 47619), HostEndpoint(host: "100.70.1.2", port: 5000),
                       HostEndpoint(host: "mini", port: 47619), HostEndpoint(host: "fd7a:115c:a1e0::2", port: 47620),
                       HostEndpoint(host: "fd7a:115c:a1e0::3", port: 47619)])
    expectEq(p.invalid, ["bad_host!", "x:0", "http://x"])
    expectEq(HostEndpoint(host: "fd7a::1", port: 1).display, "[fd7a::1]:1")
    expectEq(HostEndpoint(host: "mini", port: 47619).display, "mini")
}

test("boardTargets: configured hosts, then discovered peers not already configured") {
    let configured = [HostEndpoint(host: "studio.ts.net", port: 47619), HostEndpoint(host: "100.70.1.9", port: 47619)]
    let peers = [BoardPeer(host: "air", hostName: "air.local", addresses: ["100.70.1.5"], port: 47619, connected: true),
                 BoardPeer(host: "mini", hostName: nil, addresses: ["100.70.1.9", "fd7a::9"], port: 47619, connected: false),
                 BoardPeer(host: "studio", hostName: "studio.local", addresses: ["100.70.1.7"], port: 47619, connected: true)]
    let t = boardTargets(configured: configured, peers: peers, knownHostNames: ["studio.local"])
    expectEq(t.map(\.key), ["studio.ts.net", "100.70.1.9", "peer:air"],
             "mini is configured by address; studio is already connected under another name")
    expectEq(t.last?.addresses, ["100.70.1.5"])
    expectEq(t.last?.title, "air")
}

test("ConnectionMachine: connect, hear, drop, back off, stale, address rotation") {
    var m = ConnectionMachine(addressCount: 2)
    let t0 = Date(timeIntervalSince1970: 1000)
    expect(m.shouldConnect(now: t0), "idle → connect")
    m.connecting(now: t0)
    expect(!m.shouldConnect(now: t0), "one attempt at a time")
    expectEq(m.addressIndex, 0)
    let d1 = m.ended(now: t0.addingTimeInterval(1))
    expectEq(d1, 2, "first failure waits 2 s")
    expectEq(m.addressIndex, 1, "an attempt that heard nothing moves to the next address")
    expect(!m.shouldConnect(now: t0.addingTimeInterval(2)), "still waiting")
    expect(m.shouldConnect(now: t0.addingTimeInterval(3.1)), "wait over")
    m.connecting(now: t0.addingTimeInterval(4))
    expectEq(m.ended(now: t0.addingTimeInterval(5)), 4, "doubling")
    expectEq(m.addressIndex, 0, "wraps")
    for i in 0..<10 { m.connecting(now: t0); _ = m.ended(now: t0.addingTimeInterval(Double(i))) }
    m.connecting(now: t0)
    expectEq(m.ended(now: t0.addingTimeInterval(1)), 60, "capped at a minute")
    // A healthy subscription
    let t1 = Date(timeIntervalSince1970: 5000)
    m.connecting(now: t1)
    m.heard(now: t1.addingTimeInterval(1))
    expect(m.isLive, "live after the first line")
    expect(!m.isStale(now: t1.addingTimeInterval(80)), "fresh")
    expect(m.isStale(now: t1.addingTimeInterval(92)), "stale after 90 s of silence")
    expect(m.shouldDrop(now: t1.addingTimeInterval(92)), "a live but silent link is dropped to reconnect")
    let addr = m.addressIndex
    expectEq(m.ended(now: t1.addingTimeInterval(120)), 2, "a run of a minute or more starts the count over")
    expectEq(m.addressIndex, addr, "an address that worked is kept")
    m.resume()
    expect(m.shouldConnect(now: t1.addingTimeInterval(121)), "foregrounding skips the wait")
}

test("plainSpeechText: markdown, code, URLs, paths and tables out") {
    let md = """
    ## 結果

    **テストが全部通りました**。修正は `Sources/BoardSocket.swift` です。

    ```swift
    let x = 1
    ```

    - 詳細は https://github.com/o/r/pull/41 を参照
    - [PR](https://example.com/pr) も見てください
    | a | b |
    |---|---|
    | 1 | 2 |
    パスは /Users/me/src/shepherd/Sources/main.swift です。
    """
    let s = plainSpeechText(md)
    expect(!s.contains("```") && !s.contains("let x"), "code block dropped: \(s)")
    expect(s.contains("コードは省略"), "and said so: \(s)")
    expect(!s.contains("**") && !s.contains("##") && !s.contains("`"), "markdown markers: \(s)")
    expect(!s.contains("https://"), "URL dropped: \(s)")
    expect(s.contains("リンク"), "URL named: \(s)")
    expect(s.contains("PR も見てください"), "link text kept: \(s)")
    expect(!s.contains("|"), "table dropped: \(s)")
    expect(s.contains("表は省略"), "table named: \(s)")
    expect(s.contains("main.swift") && !s.contains("/Users/me"), "a path is read as its file name: \(s)")
    expect(s.contains("BoardSocket.swift"), "inline code kept as words: \(s)")
    expect(!s.contains("\n"), "one flowing text")
}

test("truncateAtSentence: cut at a sentence end within the limit") {
    expectEq(truncateAtSentence("短い文。", maxChars: 10), "短い文。")
    expectEq(truncateAtSentence("一文目です。二文目です。三文目です。", maxChars: 13), "一文目です。二文目です。")
    expectEq(truncateAtSentence("Version 5.5 is out. Next one soon. More text here.", maxChars: 40),
             "Version 5.5 is out. Next one soon.", "a decimal point is not a sentence end")
    expectEq(truncateAtSentence("句点のない長い長い長い文章", maxChars: 6), "句点のない長…")
    expectEq(speechFallback(String(repeating: "あいう。", count: 200)).count <= speechFallbackLimit, true)
}

test("WhistlePrompts: prompt assembly and model-output guards") {
    let p = WhistlePrompts.readAloudPrompt(label: "lighthouse", state: .blocked, text: "Cap the retries at 5?")
    expect(p.contains("lighthouse") && p.contains("Cap the retries at 5?"), "label and text in the prompt")
    expect(p.contains("質問"), "a blocked session's text is framed as a question")
    let long = String(repeating: "x", count: 10_000)
    expect(WhistlePrompts.readAloudPrompt(label: "l", state: .idle, text: long).count < WhistlePrompts.inputLimit + 500,
           "the input is clipped to fit the on-device context")
    let c = WhistlePrompts.cleanupPrompt(transcript: "えーと テスト を 実行 して", label: "lighthouse", context: "Cap the retries?")
    expect(c.contains("えーと テスト を 実行 して") && c.contains("Cap the retries?"), "transcript and context")
    expect(!WhistlePrompts.readAloudInstructions.isEmpty && !WhistlePrompts.cleanupInstructions.isEmpty, "instructions")
    expectEq(cleanModelOutput("「テストを実行してください。」\n"), "テストを実行してください。", "quotes stripped")
    expectEq(cleanModelOutput("```\nテスト\n```"), "テスト", "fence stripped")
    expectEq(acceptCleanup(raw: "えーとテスト実行して", cleaned: "テストを実行して。"), "テストを実行して。")
    expectEq(acceptCleanup(raw: "テスト", cleaned: "  "), nil, "empty → keep the raw text")
    expectEq(acceptCleanup(raw: "テスト", cleaned: String(repeating: "長", count: 200)), nil, "a runaway rewrite is refused")
}

test("BoardLink.request: one line out, the first line back, over real TCP (loopback NWListener)") {
    let queue = DispatchQueue(label: "test.listener")
    guard let listener = try? NWListener(using: .tcp, on: .any) else { expect(false, "listener"); return }
    var received = ""
    let ready = DispatchSemaphore(value: 0)
    listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
    listener.newConnectionHandler = { c in
        c.start(queue: queue)
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, _ in
            received = String(decoding: data ?? Data(), as: UTF8.self)
            let reply = #"{"ok":true,"proto":1,"type":"result"}"# + "\n"
            c.send(content: Data(reply.utf8), completion: .contentProcessed { _ in c.cancel() })
        }
    }
    listener.start(queue: queue)
    expect(ready.wait(timeout: .now() + 5) == .success, "listening")
    let port = listener.port?.rawValue ?? 0
    let done = DispatchSemaphore(value: 0)
    var answer: String?
    Task {
        answer = try? await BoardLink.request(sendRequestLine(id: "s1", text: "テスト"), host: "127.0.0.1", port: port)
        done.signal()
    }
    expect(done.wait(timeout: .now() + 15) == .success, "answered in time")
    if case .result(let ok, _)? = answer.flatMap(decodeBoardLine) { expect(ok, "ok result") } else { expect(false, "result line: \(answer ?? "nil")") }
    expect(received.contains("\"op\":\"send\"") && received.hasSuffix("\n"), "the request line arrived: \(received)")
    listener.cancel()

    // Nobody listening: an error, not a hang.
    let refused = DispatchSemaphore(value: 0)
    var failure: BoardLinkError?
    Task {
        do { _ = try await BoardLink.request(boardRequestLine(op: "peers"), host: "127.0.0.1", port: port, timeout: 8) }
        catch { failure = error as? BoardLinkError }
        refused.signal()
    }
    expect(refused.wait(timeout: .now() + 15) == .success, "gave up in time")
    expect(failure != nil, "connection refused → BoardLinkError")
}

test("review fixes: a redialed link isn't dropped before its first snapshot") {
    var m = ConnectionMachine(addressCount: 1)
    let t = Date(timeIntervalSince1970: 10_000)
    m.connecting(now: t)
    m.heard(now: t)
    expect(m.shouldDrop(now: t.addingTimeInterval(91)), "silent for 91 s → drop")
    _ = m.ended(now: t.addingTimeInterval(91))
    m.resume()
    m.connecting(now: t.addingTimeInterval(92))
    expect(!m.shouldDrop(now: t.addingTimeInterval(95)), "the new attempt gets its own 90 s")
    expect(m.shouldDrop(now: t.addingTimeInterval(183)), "and is dropped if it stays silent")
}

test("review fixes: the same host on two ports is two targets with distinct keys") {
    let p = parseHostList("studio\nstudio:5000\nstudio", defaultPort: 47619)
    expectEq(p.hosts.count, 2)
    let t = boardTargets(configured: p.hosts, peers: [], knownHostNames: [])
    expectEq(t.map(\.key), ["studio", "studio:5000"])
    expectEq(Set(t.map(\.key)).count, t.count, "keys are unique")
    expectEq(t.map(\.port), [47619, 5000])
}

test("review fixes: a peer answer before the configured board's first snapshot doesn't duplicate it") {
    let configured = [HostEndpoint(host: "studio.ts.net", port: 47619)]
    let peers = [BoardPeer(host: "studio", hostName: "studio.local", addresses: ["100.70.1.7"], port: 47619, connected: true)]
    let before = boardTargets(configured: configured, peers: peers, knownHostNames: [])
    expectEq(before.map(\.key), ["studio.ts.net", "peer:studio"], "unknown yet: both")
    let after = boardTargets(configured: configured, peers: peers, knownHostNames: ["studio.local"])
    expectEq(after.map(\.key), ["studio.ts.net"], "once the configured board names itself, the peer goes")
}

test("review fixes: the send timeout outlasts the Mac's worst case; a timeout may still have delivered") {
    expect(sendRequestTimeout > 60, "two queued sends on the slowest fixed path (3 × 10 s zellij commands each)")
    expect(sendErrorDescription("ETIMEOUT").contains("届いている可能性"), "don't invite a blind resend")
}

test("review fixes: the on-device AI steps are Japanese-only") {
    expectEq(onDeviceAILocaleReason("ja-JP"), nil)
    expect(onDeviceAILocaleReason("en-US") != nil, "other locales fall back with a reason")
    expect(onDeviceAILocaleReason("ja") != nil, "only ja-JP exactly")
}


// MARK: - Hands-free mode

test("hands-free: Japanese commands — yes / no / exit / repeat, only for short utterances") {
    for t in ["はい", "はい。", "うん", "うん、送って", "送って", "お願いします", "OK", "ok です", "オッケー", "いいよ", "どうぞ"] {
        expectEq(handsFreeCommand(t), .yes, t)
    }
    for t in ["いいえ", "いや", "違う", "ちがいます", "やり直し", "やり直して", "だめ", "送らないで", "キャンセル"] {
        expectEq(handsFreeCommand(t), .no, t)
    }
    for t in ["終わり", "終了", "おしまい", "ハンズフリー終了", "終わりにして"] { expectEq(handsFreeCommand(t), .exit, t) }
    for t in ["もう一度", "もう一回", "もう1回", "読んで", "もう一度読んで", "繰り返して"] { expectEq(handsFreeCommand(t), .repeatLast, t) }
    expectEq(handsFreeCommand("いいえ、違う"), .no, "いいえ isn't read as いい")
    expect(handsFreeCommand("はいやって") != .no, "いや inside はいやって is not a no")
    for t in ["ええと", "えーと", "それでは困る", "はいはいどうかな", "送るかどうか"] { expectEq(handsFreeCommand(t), nil, "not a clear yes: \(t)") }
    for t in ["送るのやめて", "いいや", "ちょっと待って", "うーん待って"] { expectEq(handsFreeCommand(t), .no, t) }
    expectEq(handsFreeCommand("テストを全部流して結果を教えて"), nil, "an instruction is not a command")
    expectEq(handsFreeCommand("処理を終了させるコードを書いてください"), nil, "a long instruction mentioning 終了 doesn't exit")
    expectEq(handsFreeCommand("テストが終わったら教えて"), nil)
    expectEq(handsFreeCommand("えっと"), nil, "unclear")
    expectEq(handsFreeCommand(""), nil)
}

test("hands-free: end of utterance by silence, empty windows time out") {
    let t0 = Date(timeIntervalSince1970: 1000)
    expectEq(handsFreeListenOutcome(transcript: "", lastChange: nil, started: t0, now: t0.addingTimeInterval(5), window: 12), .keepListening)
    expectEq(handsFreeListenOutcome(transcript: " ", lastChange: nil, started: t0, now: t0.addingTimeInterval(12), window: 12), .silence)
    expectEq(handsFreeListenOutcome(transcript: "テスト", lastChange: t0.addingTimeInterval(13), started: t0,
                                    now: t0.addingTimeInterval(14), window: 12), .keepListening, "speech keeps the window open")
    expectEq(handsFreeListenOutcome(transcript: "テスト", lastChange: t0.addingTimeInterval(13), started: t0,
                                    now: t0.addingTimeInterval(14.5), window: 12), .utterance, "1.5 s with no new partial")
    expectEq(handsFreeListenOutcome(transcript: "ずっと話す", lastChange: t0.addingTimeInterval(49.9), started: t0,
                                    now: t0.addingTimeInterval(50), window: 12), .utterance, "capped under the per-request limit")
}

test("hands-free: which change of the watched row is announced") {
    func row(_ status: String, last: String? = nil, question: String? = nil) -> BoardRow {
        var r = BoardRow(sessionId: "s1", status: status, label: "lighthouse", cwd: "/x/lighthouse")
        r.lastMessage = last; r.question = question
        return r
    }
    expectEq(handsFreeAnnouncement(from: row("working"), to: row("idle", last: "終わりました"), awaitingResult: false), .finished)
    expectEq(handsFreeAnnouncement(from: row("blocked", question: "Q"), to: row("idle"), awaitingResult: false), .finished)
    expectEq(handsFreeAnnouncement(from: row("working"), to: row("blocked", question: "どれ？\n  1. A\n  2. B"), awaitingResult: false),
             .question("どれ？\n  1. A\n  2. B"))
    expectEq(handsFreeAnnouncement(from: row("blocked", question: "Q1"), to: row("blocked", question: "Q2"), awaitingResult: false),
             .question("Q2"), "a new question while still blocked")
    expectEq(handsFreeAnnouncement(from: row("blocked", question: "Q1"), to: row("blocked", question: "Q1"), awaitingResult: false), nil)
    expectEq(handsFreeAnnouncement(from: row("working"), to: row("error"), awaitingResult: false), .failed)
    expectEq(handsFreeAnnouncement(from: row("error"), to: row("error"), awaitingResult: false), nil)
    expectEq(handsFreeAnnouncement(from: row("idle"), to: row("working"), awaitingResult: true), nil, "starting work is not announced")
    expectEq(handsFreeAnnouncement(from: row("working"), to: row("working", last: "途中"), awaitingResult: true), nil)
    expectEq(handsFreeAnnouncement(from: row("idle", last: "前"), to: row("idle", last: "後"), awaitingResult: true), .finished,
             "a turn too quick for the board to show working, after our send")
    expectEq(handsFreeAnnouncement(from: row("idle", last: "前"), to: row("idle", last: "後"), awaitingResult: false), nil)
    expectEq(handsFreeAnnouncement(from: row("idle"), to: row("idle"), awaitingResult: true), nil)
}

test("hands-free: spoken texts") {
    expectEq(handsFreeReadback("テストを流して", label: "lighthouse"), "『テストを流して』をlighthouseに送ります。いいですか？")
    let q = handsFreeQuestionSpeech("どちらにしますか？\n  1. **A** — 速い\n  2. B\n  （複数選択可）")
    expect(q.contains("どちらにしますか？"), "the question")
    expect(q.contains("1番、A — 速い"), "options read with their number: \(q)")
    expect(q.contains("2番、B"), "every option")
    expect(!q.contains("**"), "markdown stripped")
    expect(handsFreeQuestionSpeech(String(repeating: "あ。", count: 400)).count <= 400, "bounded")
}

test("hands-free machine: dictate → readback → yes sends, then waits for the session") {
    var m = HandsFreeMachine(label: "lighthouse")
    expectEq(m.phase, .ended, "at rest")
    expectEq(m.handle(.start), [.listen(window: handsFreeFirstWindow)])
    expectEq(m.phase, .listening(.instruction))
    expectEq(m.handle(.heard("てすとをながして")), [.cleanup("てすとをながして")])
    expectEq(m.phase, .cleaning)
    expectEq(m.handle(.cleaned("テストを流して")), [.speak(handsFreeReadback("テストを流して", label: "lighthouse"))])
    expectEq(m.handle(.spoken), [.listen(window: handsFreeAnswerWindow)])
    expectEq(m.phase, .listening(.answer("テストを流して")))
    expectEq(m.handle(.heard("はい")), [.send("テストを流して")])
    expectEq(m.phase, .sending)
    expect(m.awaitingResult, "awaited from the start of the send: a quick answer can land before the result")
    expectEq(m.handle(.sentByHand), [], "tapping 送信 during the spoken send can't send it twice")
    expectEq(m.handle(.headset), [], "busy sending")
    expectEq(m.handle(.sent(error: nil)), [.speak("送りました")])
    expectEq(m.handle(.spoken), [])
    expectEq(m.phase, .quiet)
    expect(m.awaitingResult, "a reply is expected")
}

test("hands-free machine: no / silence / unclear / repeat / exit while confirming") {
    var m = HandsFreeMachine(label: "L")
    _ = m.handle(.start); _ = m.handle(.heard("a")); _ = m.handle(.cleaned("A")); _ = m.handle(.spoken)
    expectEq(m.handle(.heard("もう一度")), [.speak(handsFreeReadback("A", label: "L"))], "re-reads the readback")
    expectEq(m.handle(.spoken), [.listen(window: handsFreeAnswerWindow)])
    expectEq(m.handle(.heard("違う")), [.speak("言い直してください")])
    expectEq(m.handle(.spoken), [.listen(window: handsFreeListenWindow)])
    expectEq(m.phase, .listening(.instruction), "no → dictate again")

    _ = m.handle(.heard("b")); _ = m.handle(.cleaned("B")); _ = m.handle(.spoken)
    expectEq(m.handle(.silence), [.speak("送信をやめました")], "silence never sends")
    expectEq(m.handle(.spoken), [])
    expectEq(m.phase, .quiet)
    expect(!m.awaitingResult, "nothing was sent")

    _ = m.handle(.headset); _ = m.handle(.heard("c")); _ = m.handle(.cleaned("C")); _ = m.handle(.spoken)
    expectEq(m.handle(.heard("えっと")), [.speak("送信をやめました")], "unclear never sends")
    _ = m.handle(.spoken)

    _ = m.handle(.headset); _ = m.handle(.heard("d")); _ = m.handle(.cleaned("D")); _ = m.handle(.spoken)
    expectEq(m.handle(.heard("終わり")), [.speak("ハンズフリーを終了します")])
    expectEq(m.handle(.headset), [], "the goodbye can't be cut short into listening")
    expectEq(m.handle(.spoken), [.end])
    expectEq(m.phase, .ended)
}

test("hands-free machine: exit / repeat while listening for an instruction; silence goes quiet") {
    var m = HandsFreeMachine(label: "L")
    _ = m.handle(.start)
    expectEq(m.handle(.heard("読んで")), [.speak("まだ読み上げた内容はありません")])
    _ = m.handle(.spoken)
    expectEq(m.handle(.silence), [], "nothing said → quiet-wait")
    expectEq(m.phase, .quiet)
    expectEq(m.handle(.heard("x")), [], "not listening: ignored")
    expectEq(m.handle(.cleaned("x")), [], "stale results are ignored")
    expectEq(m.handle(.headset), [.listen(window: handsFreeListenWindow)], "headset button opens a window")
    expectEq(m.handle(.heard("終了")), [.speak("ハンズフリーを終了します")])
    expectEq(m.handle(.spoken), [.end])
}

test("hands-free machine: announcements — queued until quiet, then a listening window") {
    func row(_ status: String, last: String? = nil, question: String? = nil) -> BoardRow {
        var r = BoardRow(sessionId: "s1", status: status, label: "L", cwd: "/x/L")
        r.lastMessage = last; r.question = question
        return r
    }
    var m = HandsFreeMachine(label: "L")
    _ = m.handle(.start); _ = m.handle(.heard("a")); _ = m.handle(.cleaned("A")); _ = m.handle(.spoken)
    _ = m.handle(.heard("はい")); _ = m.handle(.sent(error: nil))
    expectEq(m.handle(.rowChanged(old: row("idle"), new: row("working"))), [])
    expectEq(m.handle(.rowChanged(old: row("working"), new: row("idle", last: "done"))), [],
             "mid-speech: held until the current speech ends")
    expectEq(m.handle(.spoken), [.prepare(.finished)])
    expectEq(m.phase, .preparing)
    expect(!m.awaitingResult, "the result came")
    expectEq(m.handle(.announcementReady("L が終わりました。")), [.speak("L が終わりました。")])
    expectEq(m.handle(.spoken), [.listen(window: handsFreeListenWindow)])
    expectEq(m.handle(.silence), [])
    expectEq(m.phase, .quiet)
    expectEq(m.handle(.rowChanged(old: row("idle"), new: row("blocked", question: "Q?"))), [.prepare(.question("Q?"))],
             "quiet: announced at once")
    _ = m.handle(.announcementReady("L から質問です。Q?"))
    _ = m.handle(.spoken)
    expectEq(m.handle(.heard("もう一度")), [.speak("L から質問です。Q?")], "repeat re-reads the last announcement")
}

test("hands-free machine: send failure, headset interrupting speech, the 終了 button, a send by hand") {
    var m = HandsFreeMachine(label: "L")
    _ = m.handle(.start); _ = m.handle(.heard("a")); _ = m.handle(.cleaned("A")); _ = m.handle(.spoken); _ = m.handle(.heard("送って"))
    expectEq(m.handle(.sent(error: "Mac に接続できません")), [.speak("送れませんでした。Mac に接続できません")])
    expectEq(m.handle(.spoken), [.listen(window: handsFreeListenWindow)], "a failure is an announcement: listen")
    expect(!m.awaitingResult, "nothing delivered")
    _ = m.handle(.silence)
    _ = m.handle(.rowChanged(old: BoardRow(sessionId: "s", status: "working", label: "L", cwd: ""),
                             new: BoardRow(sessionId: "s", status: "error", label: "L", cwd: "")))
    _ = m.handle(.announcementReady("エラー"))
    expectEq(m.handle(.headset), [.stopSpeaking, .listen(window: handsFreeListenWindow)], "the button cuts the speech short")
    expectEq(m.handle(.spoken), [], "a late finish of the cut speech is ignored")
    expectEq(m.handle(.exit), [.stopSpeaking, .stopListening, .end])
    expectEq(m.phase, .ended)
    expectEq(m.handle(.headset), [], "ended: inert")

    _ = m.handle(.start); _ = m.handle(.heard("b")); _ = m.handle(.cleaned("B")); _ = m.handle(.spoken)
    expectEq(m.handle(.sentByHand), [.stopSpeaking, .stopListening], "tapped 送信 meanwhile: the voice confirm is dropped")
    expectEq(m.phase, .quiet)
    expect(m.awaitingResult, "and the result is awaited")
    expectEq(m.handle(.heard("はい")), [], "a late yes can't send it twice")

    var p = HandsFreeMachine(label: "L")
    _ = p.handle(.start); _ = p.handle(.silence)
    _ = p.handle(.rowChanged(old: BoardRow(sessionId: "s", status: "working", label: "L", cwd: ""),
                             new: BoardRow(sessionId: "s", status: "idle", label: "L", cwd: "")))
    expectEq(p.phase, .preparing)
    expectEq(p.handle(.sentByHand), [], "an announcement being prepared isn't lost")
    expectEq(p.handle(.announcementReady("done")), [.speak("done")])
}

if testFailures == 0 {
    print("OK — \(testAssertions) assertions passed")
    exit(0)
} else {
    print("FAILED — \(testFailures) of \(testAssertions) assertions failed")
    exit(1)
}
