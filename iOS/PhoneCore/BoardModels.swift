import Foundation

// MARK: - The board protocol, phone side
//
// Shepherd's board protocol (Sources/BoardProtocol.swift is the one place it is specified) as the
// iPhone reads it: newline-delimited JSON, proto 1. Field names are exactly what the Mac's
// boardRowsPayload writes; decoding is additive like the Mac's parseBoardLine — an unknown field is
// ignored, a malformed row is skipped, an unknown proto or shape is nil. Foundation only.

let boardProtocolVersion = 1

enum SessionState: String, Equatable {
    case blocked, working, idle, error
}

struct BoardRow: Identifiable, Equatable {
    let sessionId: String
    let status: String
    let label: String
    let cwd: String
    var activity: String?
    var question: String?      // a blocked session's pending AskUserQuestion / ExitPlanMode
    var needs: String?         // a blocked background worker's decision (cc-daemon)
    var lastMessage: String?
    var model: String?
    var branch: String?
    var repoName: String?
    var backend: String?       // zellij / rex / vscode / other
    var permissionMode: String?
    var parentSessionId: String?
    var statusSince: Double?
    var updatedAt: Double?
    var hasProcess: Bool?
    var isBackground = false
    var isSubagent = false

    var id: String { sessionId }

    // A background session whose process is gone (the Mac's archive-lane record). Only a Mac that
    // sends hasProcess can say so — an older one's rows stay live, like the Mac's partitionRecords.
    var isFinishedRecord: Bool { isBackground && hasProcess == false }

    var state: SessionState {
        // Nobody can answer (or wait on) a process that no longer exists: a record is idle, or error
        // if it failed — whatever an older Mac still reports for it.
        if isFinishedRecord { return status == "error" ? .error : .idle }
        switch status {
        case "blocked": return .blocked
        case "working": return .working
        case "error": return .error
        default: return .idle
        }
    }

    var cwdName: String { cwd.isEmpty ? label : (cwd as NSString).lastPathComponent }

    // What a blocked session is asking — the Mac's blockedPreviewText order: the real question,
    // the daemon's needs, the last message; blanks skipped. nil unless blocked.
    var prompt: String? {
        guard state == .blocked else { return nil }
        return [question, needs, lastMessage].compactMap { $0 }
            .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    // What "read aloud" reads: the question when blocked, else the last thing it said, else what
    // it is doing.
    var readAloudSource: String? {
        prompt ?? [lastMessage, activity].compactMap { $0 }
            .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    // A hint only — the Mac decides (planBoardSend) and answers EUNSUPPORTED / ENOTLIVE.
    var canReceiveText: Bool {
        if isSubagent || backend == "vscode" { return false }
        if isBackground { return hasProcess != false }
        return true
    }

    // "claude-opus-5-5" → "Opus".
    var modelName: String? {
        guard let model else { return nil }
        for name in ["fable", "opus", "sonnet", "haiku"] where model.contains(name) { return name.capitalized }
        return model
    }
}

func boardRow(_ o: [String: Any]) -> BoardRow? {
    guard let sessionId = o["sessionId"] as? String, !sessionId.isEmpty,
          let status = o["status"] as? String else { return nil }
    func s(_ k: String) -> String? { o[k] as? String }
    var row = BoardRow(sessionId: sessionId, status: status, label: s("label") ?? s("dirName") ?? sessionId, cwd: s("cwd") ?? "")
    row.activity = s("activity")
    row.question = s("question")
    row.needs = s("needs")
    row.lastMessage = s("lastMessage")
    row.model = s("model")
    row.branch = s("branch")
    row.repoName = s("repoName")
    row.backend = s("backend")
    row.permissionMode = s("permissionMode")
    row.parentSessionId = s("parentSessionId")
    row.statusSince = o["statusSince"] as? Double
    row.updatedAt = o["updatedAt"] as? Double
    row.hasProcess = o["hasProcess"] as? Bool
    row.isBackground = o["isBackground"] as? Bool ?? false
    row.isSubagent = o["isSubagent"] as? Bool ?? false
    return row
}

// The rows a Mac section lists: sessions you can talk to, not their Agent-tool subagents.
func sessionsToShow(_ rows: [BoardRow]) -> [BoardRow] {
    rows.filter { !$0.isSubagent }
}

// A Mac section's sessions split like the HUD's archive lane: the ones you can still talk to, and
// the finished background records listed below them. Order is kept within each.
func partitionRecords(_ rows: [BoardRow]) -> (live: [BoardRow], records: [BoardRow]) {
    (rows.filter { !$0.isFinishedRecord }, rows.filter(\.isFinishedRecord))
}

struct BoardPeer: Equatable {
    let host: String          // the Rex host label the Mac knows it by
    let hostName: String?     // its own hostname (from its snapshots)
    let addresses: [String]   // Tailscale IPs, dial order
    let port: UInt16
    let connected: Bool
}

enum BoardMessage {
    case snapshot(host: String?, name: String?, at: Double?, rows: [BoardRow])   // name: the Computer Name
    case heartbeat(at: Double?)
    case result(ok: Bool, error: String?)
    case peers([BoardPeer])
    case error(String)
}

func decodeBoardLine(_ line: String) -> BoardMessage? {
    guard let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
          obj["proto"] as? Int == boardProtocolVersion else { return nil }
    switch obj["type"] as? String {
    case "snapshot":
        guard let raw = obj["rows"] as? [Any] else { return nil }
        return .snapshot(host: obj["host"] as? String, name: (obj["name"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                         at: obj["at"] as? Double,
                         rows: raw.compactMap { ($0 as? [String: Any]).flatMap(boardRow) })
    case "heartbeat": return .heartbeat(at: obj["at"] as? Double)
    case "result": return .result(ok: obj["ok"] as? Bool ?? false, error: obj["error"] as? String)
    case "error": return .error(obj["error"] as? String ?? "")
    case "peers":
        let peers = (obj["peers"] as? [[String: Any]] ?? []).compactMap { p -> BoardPeer? in
            guard let host = p["host"] as? String, let port = p["port"] as? Int, port > 0, port <= 65535,
                  let addresses = p["addresses"] as? [String], !addresses.isEmpty else { return nil }
            return BoardPeer(host: host, hostName: p["hostName"] as? String, addresses: addresses,
                             port: UInt16(port), connected: p["connected"] as? Bool ?? false)
        }
        return .peers(peers)
    default: return nil
    }
}

// MARK: - Framing and requests

// Splits a byte stream into lines. Bytes are kept until a newline, so a UTF-8 sequence split across
// reads decodes whole. Past `limit` bytes without a newline the stream is not our protocol.
struct LineBuffer {
    private var pending = Data()
    let limit: Int
    private(set) var overflowed = false

    init(limit: Int = 16 << 20) { self.limit = limit }

    mutating func append(_ data: Data) -> [String] {
        pending.append(data)
        var lines: [String] = []
        while let nl = pending.firstIndex(of: 10) {
            let line = String(decoding: pending[pending.startIndex..<nl], as: UTF8.self)
            pending.removeSubrange(pending.startIndex...nl)
            if !line.isEmpty { lines.append(line) }
        }
        if pending.count > limit { overflowed = true; pending.removeAll() }
        return lines
    }
}

private func jsonLine(_ obj: [String: Any]) -> String {
    let d = (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data("{}".utf8)
    return String(decoding: d, as: UTF8.self) + "\n"
}

func boardRequestLine(op: String) -> String { jsonLine(["proto": boardProtocolVersion, "op": op]) }

// The write op: `id` is the row's sessionId. The Mac folds line breaks to spaces and caps the text
// at 4000 characters (boardSendText) — the phone sends what the user approved, as is.
func sendRequestLine(id: String, text: String) -> String {
    jsonLine(["proto": boardProtocolVersion, "op": "send", "id": id, "text": text])
}

// How long the phone waits for a send's result. The Mac answers only after delivery, and its
// slowest path with a fixed number of steps is a single-pane zellij send: dump-layout, write-chars
// and write, each a subprocess bounded by runCommand's 10 s timeout = 30 s (a Rex send is two
// 10 s commands; the daemon reply 0.3 s). Sends run one at a time on the Mac (sendQueue), so one
// send queued ahead doubles that: 60 s, plus margin. Shorter, and a slow but successful send reads
// as a failure and gets resent — the instruction would arrive twice. (A multi-pane zellij send's
// focus walk has more steps, but each is milliseconds unless zellij hangs.)
let sendRequestTimeout: TimeInterval = 75

// The Mac's refusal codes (planBoardSend, boardSendText, the server) in words.
func sendErrorDescription(_ code: String) -> String {
    switch code {
    case "ENOROW": return "そのセッションは Mac の盤面にもうありません"
    case "EUNSUPPORTED": return "このセッションには送れません（VS Code・素のターミナル・サブエージェント・宛先の定まらない zellij）"
    case "ENOTLIVE": return "終了したバックグラウンドセッションです"
    case "ESEND": return "Mac が端末に入力できませんでした（ペインが閉じた・zellij に attach していない・daemon が拒否）"
    case "EEMPTY": return "送る文が空です"
    case "ETOOLONG": return "長すぎます（4000 文字まで）"
    case "EBADTEXT": return "制御文字を含む文は送れません"
    case "EPERM": return "Mac が拒否しました（Tailscale の同じユーザーではない、またはタグ付きノード）"
    case "EPROTO", "EBADOP": return "Mac の Shepherd が古く、送信に対応していません"
    case "ETIMEOUT": return "Mac から結果が返りませんでした — 届いている可能性があります。セッションの様子を確認してから送り直してください"
    case "ECONNECT": return "Mac に接続できません（Tailscale が繋がっているか確認してください）"
    default: return "送信できませんでした（\(code)）"
    }
}
