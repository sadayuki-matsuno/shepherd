import Foundation

// MARK: - On-device model prompts (all of them, in one place to tune)
//
// Shepherd for iPhone asks Apple's on-device model (Foundation Models, iOS 26+ with Apple Intelligence) for two
// things: (1) turn a session's text into a few spoken Japanese sentences before AVSpeechSynthesizer
// reads it, (2) clean a dictated transcript into a clear instruction before the user sends it.
// The model calls are in the app (ShepherdPhone/OnDeviceAI.swift); the wording and the guards on its
// output are here, pure, so they are tested on the Mac (iOS/test-core.sh).

enum PhonePrompts {
    // The on-device model's context is small (4096 tokens, prompt + answer): longer input is clipped.
    static let inputLimit = 3000

    static let readAloudInstructions = """
    あなたは、開発者が iPhone で聞く読み上げ原稿を作るアシスタントです。
    渡されるのは、Mac で動いているコーディングエージェント（Claude Code）のセッションの発言です。
    耳で聞いて分かる自然な日本語の話し言葉に直してください。
    - 3 文以内、およそ 150 文字以内にまとめる。要点（結論・依頼・質問）を最優先する
    - コードブロック、ファイルパス、URL、表、記号、Markdown は読み上げない。必要なら「コードの変更」「設定ファイル」のように言い換える
    - 技術用語・固有名詞・数値は正確に残す
    - 質問されている場合は、何を決めればよいかが分かるように言う
    - 前置きや「以下が原稿です」などは付けず、原稿だけを出力する
    """

    static let cleanupInstructions = """
    あなたは、音声入力の書き起こしを、コーディングエージェント（Claude Code）への明確な指示文に整えるアシスタントです。
    - 音声認識の誤変換を文脈から直す（特に技術用語・コマンド名・ファイル名・英単語のカタカナ化）
    - 「えーと」「あの」「なんか」などのフィラーや言い直しを除く
    - 句読点を補い、読みやすい文にする
    - 話者の意図・指示内容は変えない。情報を足したり、推測で具体化したりしない
    - 技術用語はそのまま残す
    - 整えた指示文だけを出力する。説明や引用符は付けない
    """

    private static func clip(_ s: String) -> String {
        s.count > inputLimit ? String(s.prefix(inputLimit)) + "…（以下略）" : s
    }

    static func readAloudPrompt(label: String, state: SessionState, text: String) -> String {
        let what = state == .blocked ? "エージェントからの質問（回答待ち）" : "エージェントの直近の発言"
        return """
        セッション: \(label)
        種類: \(what)
        本文:
        \(clip(text))
        """
    }

    static func cleanupPrompt(transcript: String, label: String, context: String?) -> String {
        var p = "セッション: \(label)\n"
        if let context, !context.isEmpty {
            p += "エージェントの直近の発言・質問（参考。指示に含めない）:\n\(clip(context))\n"
        }
        return p + "書き起こし:\n\(clip(transcript))"
    }
}

// The prompts and the read-aloud instructions are Japanese, so the AI steps run only for ja-JP;
// any other locale falls back (stripped read-aloud, raw transcript) with this reason.
func onDeviceAILocaleReason(_ localeId: String) -> String? {
    localeId == "ja-JP" ? nil : "端末上の AI は日本語（ja-JP）のときだけ使います — \(localeId) では簡易処理"
}

// The model's answer as text to speak / show: trimmed, a wrapping code fence or quote pair removed.
func cleanModelOutput(_ s: String) -> String {
    var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
    if t.hasPrefix("```") {
        var lines = t.components(separatedBy: .newlines)
        lines.removeFirst()
        if lines.last?.trimmingCharacters(in: .whitespaces).hasPrefix("```") == true { lines.removeLast() }
        t = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
    for (open, close) in [("「", "」"), ("『", "』"), ("\"", "\""), ("“", "”")]
    where t.count >= 2 && t.hasPrefix(open) && t.hasSuffix(close) {
        t = String(t.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return t
}

// A cleaned instruction worth offering, or nil to keep the raw transcript: empty answers and
// rewrites far longer than what was said (the model adding content) are refused.
func acceptCleanup(raw: String, cleaned: String) -> String? {
    let c = cleanModelOutput(cleaned)
    guard !c.isEmpty, c.count <= raw.count * 2 + 40 else { return nil }
    return c
}
