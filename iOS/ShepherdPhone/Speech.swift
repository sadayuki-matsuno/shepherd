import AVFoundation
import Foundation
import Observation
import Speech

// Microphone and speech recognition permission (asked on first use); nil = both granted,
// otherwise what to tell the user. Dictation itself is HandsFreeSession (HandsFreeSession.swift).
@MainActor
func speechPermissionProblem() async -> String? {
    let speech = await withCheckedContinuation { cont in
        SFSpeechRecognizer.requestAuthorization { cont.resume(returning: $0 == .authorized) }
    }
    guard speech else { return "音声認識が許可されていません（設定 > プライバシー > 音声認識）" }
    guard await AVAudioApplication.requestRecordPermission() else { return "マイクが許可されていません（設定 > プライバシー > マイク）" }
    return nil
}

// Read-aloud: OnDeviceAI shapes the text (or the fallback does), AVSpeechSynthesizer speaks it.
@Observable @MainActor
final class Speaker: NSObject, AVSpeechSynthesizerDelegate {
    var isPreparing = false
    var isSpeaking = false
    var note: String?           // why the model's version wasn't used (OnDeviceAI)
    var spokenText: String?

    @ObservationIgnored private let synthesizer = AVSpeechSynthesizer()
    @ObservationIgnored private var preparation: Task<Void, Never>?

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    // Shaping can take seconds; stop() (or leaving the screen) cancels it, and a cancelled
    // preparation never starts speaking.
    func readAloud(_ row: BoardRow, localeId: String, useAI: Bool) {
        stop()
        guard let source = row.readAloudSource else {
            speak("読み上げる内容がありません", localeId: localeId)
            return
        }
        isPreparing = true
        preparation = Task {
            let (text, note) = await OnDeviceAI.speechText(for: source, label: row.label, state: row.state,
                                                           localeId: localeId, enabled: useAI)
            guard !Task.isCancelled else { return }
            isPreparing = false
            self.note = note
            spokenText = text
            speak(text, localeId: localeId)
        }
    }

    private func speak(_ text: String, localeId: String) {
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        try? AVAudioSession.sharedInstance().setActive(true)
        #endif
        let u = AVSpeechUtterance(string: text)
        u.voice = AVSpeechSynthesisVoice(language: localeId)
        isSpeaking = true
        synthesizer.speak(u)
    }

    func stop() {
        preparation?.cancel()
        preparation = nil
        isPreparing = false
        if synthesizer.isSpeaking { synthesizer.stopSpeaking(at: .immediate) }
        isSpeaking = false
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in self.isSpeaking = false }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in self.isSpeaking = false }
    }
}
