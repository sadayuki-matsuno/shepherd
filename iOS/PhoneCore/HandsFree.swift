import Foundation

// MARK: - Hands-free mode (the decisions; ShepherdPhone/HandsFreeSession.swift drives audio from them)
//
// After one tap on 話しはじめる the phone never needs touching again, for the one session that is
// open: listen until a pause, clean the dictation, read it back and send only on a spoken yes, then
// watch that session's row and speak what it finished / asks / failed with, opening a short
// listening window after each announcement. Everything here is pure so it is tested on the Mac.

let handsFreeSilenceGap: TimeInterval = 1.5    // no new partial result for this long = end of utterance
let handsFreeFirstWindow: TimeInterval = 20    // right after the tap
let handsFreeListenWindow: TimeInterval = 12   // after an announcement / the headset button
let handsFreeAnswerWindow: TimeInterval = 7    // for the yes / no after a readback
// One recognition request per window, ended before Apple's per-request limit (about a minute).
let handsFreeMaxUtterance: TimeInterval = 50

enum HandsFreeCommand: Equatable { case yes, no, exit, repeatLast }

// A spoken command, or nil (an instruction, or unclear). Only short utterances count, so an
// instruction that merely mentions 終了 is not taken for a command. Checked in the order exit, no,
// repeat, yes. A no word anywhere wins (送るのやめて); a yes must be the whole utterance, made only
// of yes phrases (うん送って) — ええと, それでは困る, いいや are never a yes, since a yes sends.
func handsFreeCommand(_ text: String) -> HandsFreeCommand? {
    let drop = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters).union(.symbols)
    let t = String(String.UnicodeScalarView(text.lowercased().unicodeScalars.filter { !drop.contains($0) }))
    guard !t.isEmpty else { return nil }
    func has(_ words: [String]) -> Bool { words.contains { t.contains($0) } }
    func starts(_ words: [String]) -> Bool { words.contains { t.hasPrefix($0) } }
    if t.count <= 10, has(["終わり", "おわり", "終了", "しゅうりょう", "おしまい"]) { return .exit }
    if t.count <= 16, starts(["いや", "no", "ノー"])
        || has(["いいえ", "いいや", "違", "ちが", "やり直", "やりなお", "だめ", "ダメ", "駄目", "送らな", "おくらな", "キャンセル",
                "やめ", "待って", "まって", "ストップ"]) {
        return .no
    }
    if t.count <= 12, has(["もう一度", "もういちど", "もう一回", "もう1回", "もういっかい", "読んで", "よんで", "繰り返", "くりかえ"]) {
        return .repeatLast
    }
    // Longest first, so お願いします is consumed before お願い.
    let yes = ["よろしくお願いします", "送ってください", "お願いします", "おねがいします", "それでお願い", "それでいい", "いいですよ",
               "オッケー", "オーケー", "いいです", "いいよ", "送って", "おくって", "送信して", "お願い", "おねがい", "よろしく",
               "どうぞ", "送信", "送る", "はい", "うん", "ええ", "okay", "ok", "です"]
    var rest = Substring(t), words = 0
    while !rest.isEmpty, let w = yes.first(where: { rest.hasPrefix($0) }) {
        rest = rest.dropFirst(w.count)
        if w != "です" { words += 1 }
    }
    return rest.isEmpty && words > 0 ? .yes : nil
}

enum HandsFreeListenOutcome: Equatable { case keepListening, utterance, silence }

// Polled while a window is open: speech followed by a pause ends the utterance; a window that heard
// nothing closes as silence.
func handsFreeListenOutcome(transcript: String, lastChange: Date?, started: Date, now: Date,
                            window: TimeInterval) -> HandsFreeListenOutcome {
    if transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        return now.timeIntervalSince(started) >= window ? .silence : .keepListening
    }
    if now.timeIntervalSince(lastChange ?? started) >= handsFreeSilenceGap
        || now.timeIntervalSince(started) >= handsFreeMaxUtterance { return .utterance }
    return .keepListening
}

// What a change of the watched row is worth saying. `finished` carries no text: the driver reads
// the row's lastMessage when it speaks, so it is the freshest one.
enum HandsFreeAnnouncement: Equatable { case finished, question(String), failed }

func handsFreeAnnouncement(from old: BoardRow, to new: BoardRow, awaitingResult: Bool) -> HandsFreeAnnouncement? {
    switch new.state {
    case .blocked:
        guard let p = new.prompt, old.state != .blocked || old.prompt != p else { return nil }
        return .question(p)
    case .error:
        return old.state == .error ? nil : .failed
    case .idle:
        if old.state == .working || old.state == .blocked { return .finished }
        // A turn too quick for the board to show `working`: after our send, a new last message is the answer.
        if awaitingResult, old.state == .idle, let last = new.lastMessage, !last.isEmpty, last != old.lastMessage { return .finished }
        return nil
    case .working:
        return nil
    }
}

func handsFreeReadback(_ text: String, label: String) -> String {
    "『\(text)』を\(label)に送ります。いいですか？"
}

// A blocked session's prompt (question + numbered options, as the Mac formats it) for the ear:
// options keep their number ("1番、…") so the answer can name one. Not the model — it may drop options.
func handsFreeQuestionSpeech(_ prompt: String) -> String {
    let parts = prompt.components(separatedBy: .newlines).compactMap { raw -> String? in
        let line = raw.trimmingCharacters(in: .whitespaces)
        var spoken = plainSpeechText(line)
        if let m = line.range(of: "^\\d+[.)]\\s+", options: .regularExpression) {
            spoken = String(line[m].prefix { $0.isNumber }) + "番、" + plainSpeechText(String(line[m.upperBound...]))
        }
        guard !spoken.isEmpty else { return nil }
        return "。！？!?".contains(spoken.last!) ? spoken : spoken + "。"
    }
    return truncateAtSentence(parts.joined(), maxChars: 400)
}

// The mode as a state machine: events in, effects out. The driver performs each effect and reports
// back (`spoken` when speech ends, `heard` / `silence` when a window closes, …). An event that does
// not fit the current phase — a late callback after the user moved on — is ignored, which is what
// keeps a stale yes or a stale recognition result from sending anything.
struct HandsFreeMachine {
    enum Listen: Equatable { case instruction, answer(String) }   // answer: the readback awaiting yes/no
    enum After: Equatable { case listen(Listen, TimeInterval), quiet, end }
    enum Phase: Equatable { case ended, listening(Listen), cleaning, speaking(then: After), sending, preparing, quiet }
    enum Event {
        case start, exit, headset, sentByHand
        case heard(String), silence
        case cleaned(String)
        case spoken
        case sent(error: String?)
        case rowChanged(old: BoardRow, new: BoardRow)
        case announcementReady(String)
    }
    enum Effect: Equatable {
        case listen(window: TimeInterval), stopListening
        case speak(String), stopSpeaking
        case cleanup(String), send(String), prepare(HandsFreeAnnouncement)
        case end
    }

    let label: String
    private(set) var phase: Phase = .ended
    private(set) var awaitingResult = false          // sent; the session's answer not announced yet
    private(set) var lastAnnouncement: String?        // what もう一度 re-reads
    private var pending: HandsFreeAnnouncement?       // held while busy, said when quiet

    init(label: String) { self.label = label }

    mutating func handle(_ event: Event) -> [Effect] {
        switch (event, phase) {
        case (.start, .ended):
            awaitingResult = false
            pending = nil
            phase = .listening(.instruction)
            return [.listen(window: handsFreeFirstWindow)]
        case (_, .ended):
            return []
        case (.exit, _):
            phase = .ended
            return [.stopSpeaking, .stopListening, .end]

        case (.heard(let text), .listening(let purpose)):
            let command = handsFreeCommand(text)
            if command == .exit { return speak("ハンズフリーを終了します", then: .end) }
            switch purpose {
            case .instruction:
                if command == .repeatLast {
                    return speak(lastAnnouncement ?? "まだ読み上げた内容はありません", then: .listen(.instruction, handsFreeListenWindow))
                }
                phase = .cleaning
                return [.cleanup(text)]
            case .answer(let draft):
                switch command {
                case .yes:
                    awaitingResult = true                 // a quick answer can land before the send's result
                    phase = .sending
                    return [.send(draft)]
                case .no:
                    return speak("言い直してください", then: .listen(.instruction, handsFreeListenWindow))
                case .repeatLast:
                    return speak(handsFreeReadback(draft, label: label), then: .listen(.answer(draft), handsFreeAnswerWindow))
                default:
                    return speak("送信をやめました", then: .quiet)
                }
            }
        case (.silence, .listening(.instruction)):
            return goQuiet()
        case (.silence, .listening(.answer)):
            return speak("送信をやめました", then: .quiet)

        case (.cleaned(let text), .cleaning):
            let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? goQuiet() : speak(handsFreeReadback(t, label: label), then: .listen(.answer(t), handsFreeAnswerWindow))

        case (.spoken, .speaking(let after)):
            switch after {
            case .listen(let purpose, let window):
                phase = .listening(purpose)
                return [.listen(window: window)]
            case .quiet:
                return goQuiet()
            case .end:
                phase = .ended
                return [.end]
            }

        case (.sent(let error), .sending):
            guard let error else {
                return speak("送りました", then: .quiet)
            }
            awaitingResult = false
            return speak("送れませんでした。\(error)", then: .listen(.instruction, handsFreeListenWindow))

        case (.sentByHand, .sending):                 // the spoken yes is already sending this text
            return []
        case (.sentByHand, .preparing):               // keep the announcement being prepared
            awaitingResult = true
            return []
        case (.sentByHand, _):
            awaitingResult = true
            return [.stopSpeaking, .stopListening] + goQuiet()

        case (.rowChanged(let old, let new), _):
            guard let a = handsFreeAnnouncement(from: old, to: new, awaitingResult: awaitingResult) else { return [] }
            pending = a                               // the newest change wins
            return phase == .quiet ? goQuiet() : []

        case (.announcementReady(let text), .preparing):
            lastAnnouncement = text
            return speak(text, then: .listen(.instruction, handsFreeListenWindow))

        case (.headset, .quiet):
            phase = .listening(.instruction)
            return [.listen(window: handsFreeListenWindow)]
        case (.headset, .speaking(let after)) where after != .end:
            phase = .listening(.instruction)
            return [.stopSpeaking, .listen(window: handsFreeListenWindow)]

        default:
            return []
        }
    }

    private mutating func speak(_ text: String, then after: After) -> [Effect] {
        phase = .speaking(then: after)
        return [.speak(text)]
    }

    private mutating func goQuiet() -> [Effect] {
        guard let a = pending else {
            phase = .quiet
            return []
        }
        pending = nil
        awaitingResult = false
        phase = .preparing
        return [.prepare(a)]
    }
}
