import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

// Apple's on-device model (Foundation Models — Apple Intelligence, iOS 26+) for the two text steps:
// speech-friendly read-aloud text, and cleaning a dictated instruction. The app itself targets
// iOS 17, so every model call is behind `#available(iOS 26)`. Without the model (older iOS, device
// not eligible, Apple Intelligence off, model still downloading, Japanese unsupported), with a
// locale other than ja-JP (the prompts are Japanese), or with the setting off, each step falls
// back — read-aloud to speechFallback (markdown stripped, cut at a sentence end), sending to the raw
// transcript — and returns a one-line note saying why.
// The prompts are WhistlePrompts (WhistleCore/Prompts.swift).
enum OnDeviceAI {
    // nil = usable now; otherwise why not, in one line.
    static func unavailableReason(localeId: String, enabled: Bool = true) -> String? {
        guard enabled else { return "端末上の AI はオフ（設定）" }
        if let reason = onDeviceAILocaleReason(localeId) { return reason }
        #if canImport(FoundationModels)
        if #available(iOS 26.0, macOS 26.0, *) {
            let model = SystemLanguageModel.default
            switch model.availability {
            case .available:
                return model.supportsLocale(Locale(identifier: "ja_JP")) ? nil : "端末の Apple Intelligence が日本語に未対応"
            case .unavailable(.deviceNotEligible): return "この端末は Apple Intelligence に非対応"
            case .unavailable(.appleIntelligenceNotEnabled): return "Apple Intelligence がオフ（設定 > Apple Intelligence）"
            case .unavailable(.modelNotReady): return "端末上のモデルを準備中（しばらくしてから）"
            case .unavailable: return "端末上のモデルを使えません"
            }
        }
        return "端末上の AI は iOS 26 以降"
        #else
        return "この SDK には Foundation Models がありません"
        #endif
    }

    private static func generate(instructions: String, prompt: String) async throws -> String? {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, macOS 26.0, *) {
            let session = LanguageModelSession(instructions: instructions)
            return try await session.respond(to: prompt, options: GenerationOptions(temperature: 0.2)).content
        }
        #endif
        return nil
    }

    // What to speak for a session's text, and why it isn't the model's version (nil = it is).
    static func speechText(for source: String, label: String, state: SessionState, localeId: String,
                           enabled: Bool) async -> (text: String, note: String?) {
        if let reason = unavailableReason(localeId: localeId, enabled: enabled) { return (speechFallback(source), reason) }
        do {
            let out = try await generate(instructions: WhistlePrompts.readAloudInstructions,
                                         prompt: WhistlePrompts.readAloudPrompt(label: label, state: state, text: source))
            let text = cleanModelOutput(out ?? "")
            return text.isEmpty ? (speechFallback(source), "要約が空だったため簡易読み上げ") : (text, nil)
        } catch {
            return (speechFallback(source), "要約に失敗したため簡易読み上げ")
        }
    }

    // The dictation as a clean instruction, or the raw transcript with the reason.
    static func cleanup(_ raw: String, label: String, context: String?, localeId: String,
                        enabled: Bool) async -> (text: String, note: String?) {
        if let reason = unavailableReason(localeId: localeId, enabled: enabled) { return (raw, reason + " — 書き起こしをそのまま使います") }
        do {
            let out = try await generate(instructions: WhistlePrompts.cleanupInstructions,
                                         prompt: WhistlePrompts.cleanupPrompt(transcript: raw, label: label, context: context))
            guard let cleaned = acceptCleanup(raw: raw, cleaned: out ?? "") else {
                return (raw, "整形結果を採用しませんでした — 書き起こしをそのまま使います")
            }
            return (cleaned, nil)
        } catch {
            return (raw, "整形に失敗しました — 書き起こしをそのまま使います")
        }
    }
}
