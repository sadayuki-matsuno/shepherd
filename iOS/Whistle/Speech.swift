import AVFoundation
import Foundation
import Observation
import Speech

// Dictation: SFSpeechRecognizer fed by AVAudioEngine, partial results shown live. On-device
// recognition is used when the locale supports it (nothing leaves the phone); otherwise Apple's
// server recognizer (about a minute per utterance).
@Observable @MainActor
final class SpeechRecognizer {
    var transcript = ""
    var isRecording = false
    var error: String?

    @ObservationIgnored private let engine = AVAudioEngine()
    @ObservationIgnored private var request: SFSpeechAudioBufferRecognitionRequest?
    @ObservationIgnored private var task: SFSpeechRecognitionTask?

    func authorize() async -> Bool {
        let speech = await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { cont.resume(returning: $0 == .authorized) }
        }
        guard speech else { error = "音声認識が許可されていません（設定 > プライバシー > 音声認識）"; return false }
        guard await AVAudioApplication.requestRecordPermission() else {
            error = "マイクが許可されていません（設定 > プライバシー > マイク）"
            return false
        }
        return true
    }

    func start(localeId: String) async {
        error = nil
        guard !isRecording, await authorize() else { return }
        // A previous dictation may still be waiting for its final result: drop it, so its callback
        // can't tear down (or overwrite) the one starting now.
        task?.cancel()
        teardown()
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: localeId)), recognizer.isAvailable else {
            error = "この言語（\(localeId)）の音声認識を使えません"
            return
        }
        do {
            #if os(iOS)
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .measurement, options: [.duckOthers, .defaultToSpeaker])
            try session.setActive(true, options: .notifyOthersOnDeactivation)
            #endif
            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = true
            request.addsPunctuation = true
            if recognizer.supportsOnDeviceRecognition { request.requiresOnDeviceRecognition = true }
            let input = engine.inputNode
            input.installTap(onBus: 0, bufferSize: 1024, format: input.outputFormat(forBus: 0)) { buffer, _ in
                request.append(buffer)
            }
            engine.prepare()
            try engine.start()
            self.request = request
            transcript = ""
            isRecording = true
            task = recognizer.recognitionTask(with: request) { [weak self] result, error in
                let text = result?.bestTranscription.formattedString
                let done = error != nil || result?.isFinal == true
                Task { @MainActor in
                    guard let self, self.request === request else { return }   // a stale task's callback
                    if let text { self.transcript = text }
                    if done { self.teardown() }
                }
            }
        } catch {
            self.error = "録音を開始できません: \(error.localizedDescription)"
            teardown()
        }
    }

    // Stop listening; the recognizer delivers its final result, then tears down.
    func stop() {
        guard isRecording else { return }
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        request?.endAudio()
        isRecording = false
    }

    private func teardown() {
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)   // no-op when no tap is installed
        request?.endAudio()
        request = nil
        task = nil
        isRecording = false
    }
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
