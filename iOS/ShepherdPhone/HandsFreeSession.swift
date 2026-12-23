import AudioToolbox
import AVFoundation
import Foundation
import MediaPlayer
import Observation
import Speech
#if os(iOS)
import UIKit
#endif

// Hands-free mode for the one open session: the audio side of HandsFreeMachine (PhoneCore/
// HandsFree.swift decides; this performs). For the whole mode the audio session stays active and
// the engine keeps the microphone running — that is what keeps the app alive with the screen locked
// (UIBackgroundModes audio). Microphone audio reaches the recognizer only inside a listening window,
// each window its own recognition request, and never while speaking, so it can't hear itself.
// The board subscription is held open in the background meanwhile (BoardStore.keepAlive).
@Observable @MainActor
final class HandsFreeSession: NSObject, AVSpeechSynthesizerDelegate {
    private(set) var machine = HandsFreeMachine(label: "")
    var transcript = ""        // the open window's partial result
    var error: String?
    var lastResult: String?    // the last send's outcome, for the screen
    var active: Bool { machine.phase != .ended }

    @ObservationIgnored private var store: BoardStore?
    @ObservationIgnored private var ref: SessionRef?
    @ObservationIgnored private var localeId = "ja-JP"
    @ObservationIgnored private var useAI = true
    @ObservationIgnored private var onDictation: ((_ raw: String, _ cleaned: String, _ note: String?) -> Void)?
    @ObservationIgnored private var watchedRow: BoardRow?
    @ObservationIgnored private var starting = false   // awaiting permissions: a second tap must not start twice
    @ObservationIgnored private var watchGeneration = 0 // a previous mode's pending observation drops itself

    @ObservationIgnored private let engine = AVAudioEngine()
    @ObservationIgnored private let feed = RequestFeed()
    @ObservationIgnored private var recognizer: SFSpeechRecognizer?
    @ObservationIgnored private var task: SFSpeechRecognitionTask?
    @ObservationIgnored private var poll: Timer?
    @ObservationIgnored private var windowStart = Date()
    @ObservationIgnored private var window: TimeInterval = 0
    @ObservationIgnored private var lastChange: Date?
    @ObservationIgnored private let synthesizer = AVSpeechSynthesizer()
    @ObservationIgnored private var utterance: AVSpeechUtterance?
    @ObservationIgnored private var remoteTargets: [(MPRemoteCommand, Any)] = []
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func start(_ ref: SessionRef, store: BoardStore, localeId: String, useAI: Bool,
               onDictation: @escaping (_ raw: String, _ cleaned: String, _ note: String?) -> Void) async {
        guard !active, !starting else { return }
        starting = true
        defer { starting = false }
        error = nil
        if let problem = await speechPermissionProblem() { error = problem; return }
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: localeId)), recognizer.isAvailable else {
            error = "この言語（\(localeId)）の音声認識を使えません"
            return
        }
        let row = store.liveRow(ref)
        self.store = store
        self.ref = ref
        self.localeId = localeId
        self.useAI = useAI
        self.onDictation = onDictation
        self.recognizer = recognizer
        watchedRow = row
        machine = HandsFreeMachine(label: row.label)
        do {
            #if os(iOS)
            // Not mixable (no .duckOthers / .mixWithOthers): only a non-mixable app can be the Now
            // Playing app that receives the headset button. Other audio pauses while the mode is on.
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .default, options: [.allowBluetoothHFP, .defaultToSpeaker])
            try session.setAllowHapticsAndSystemSoundsDuringRecording(true)   // the earcons
            try session.setActive(true)
            #endif
            try startEngine()
        } catch {
            self.error = "録音を開始できません: \(error.localizedDescription)"
            stopAudio()
            return
        }
        store.keepAlive = true
        setUpRemoteCommands(label: row.label)
        observe()
        watchGeneration += 1
        watch(watchGeneration)
        handle(.start)
    }

    // The 終了 button, and leaving the sheet.
    func exit() { handle(.exit) }
    // The on-screen equivalent of the headset button.
    func listenNow() { handle(.headset) }
    // The user tapped 送信 meanwhile: drop the voice confirmation, await the session's answer.
    func sentByHand() { handle(.sentByHand) }
    // "話し終わった": end the utterance now instead of waiting for the pause.
    func finishUtterance() { if poll != nil { closeWindow(.utterance) } }

    private func handle(_ event: HandsFreeMachine.Event) {
        for effect in machine.handle(event) { perform(effect) }
    }

    private func perform(_ effect: HandsFreeMachine.Effect) {
        switch effect {
        case .listen(let window): openWindow(window)
        case .stopListening: stopListening()
        case .speak(let text): speak(text)
        case .stopSpeaking:
            utterance = nil   // its didCancel is then not ours
            if synthesizer.isSpeaking { synthesizer.stopSpeaking(at: .immediate) }
        case .cleanup(let raw):
            guard let store, let ref else { return }
            let row = store.liveRow(ref)
            Task {
                let (cleaned, note) = await OnDeviceAI.cleanup(raw, label: row.label, context: row.prompt ?? row.lastMessage,
                                                               localeId: localeId, enabled: useAI)
                onDictation?(raw, cleaned, note)
                handle(.cleaned(cleaned))
            }
        case .send(let text):
            guard let store, let ref else { return }
            Task {
                let error = await store.send(text, to: store.liveRow(ref), on: ref.boardKey)
                lastResult = error ?? "送信しました"
                if error == nil { onDictation?("", "", nil) }   // empty the editable copy: nothing to resend by hand
                handle(.sent(error: error))
            }
        case .prepare(let announcement):
            Task { handle(.announcementReady(await announcementText(announcement))) }
        case .end:
            stopAudio()
        }
    }

    private func announcementText(_ a: HandsFreeAnnouncement) async -> String {
        guard let store, let ref else { return "" }
        let label = machine.label
        switch a {
        case .question(let prompt):
            return "\(label) から質問です。" + handsFreeQuestionSpeech(prompt)
        case .failed:
            return "\(label) がエラーで止まりました。" + (store.liveRow(ref).lastMessage.map(speechFallback) ?? "")
        case .finished:
            try? await Task.sleep(for: .milliseconds(800))   // let a lagging lastMessage land
            guard let last = store.liveRow(ref).lastMessage, !last.isEmpty else { return "\(label) が終わりました。" }
            let (text, _) = await OnDeviceAI.speechText(for: last, label: label, state: .idle, localeId: localeId, enabled: useAI)
            return "\(label) が終わりました。" + text
        }
    }

    // MARK: Listening windows

    private func openWindow(_ seconds: TimeInterval) {
        stopListening()
        guard let recognizer else { return }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        if recognizer.supportsOnDeviceRecognition { request.requiresOnDeviceRecognition = true }
        transcript = ""
        lastChange = nil
        windowStart = Date()
        window = seconds
        AudioServicesPlaySystemSound(1113)   // begin-listening earcon
        feed.set(request)
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let failed = error != nil
            Task { @MainActor in
                guard let self, self.feed.current === request else { return }   // a closed window's late callback
                if let text, text != self.transcript { self.transcript = text; self.lastChange = Date() }
                if failed { self.closeWindow(self.transcript.isEmpty ? .silence : .utterance) }
            }
        }
        poll = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let outcome = handsFreeListenOutcome(transcript: self.transcript, lastChange: self.lastChange,
                                                     started: self.windowStart, now: Date(), window: self.window)
                if outcome != .keepListening { self.closeWindow(outcome) }
            }
        }
    }

    private func closeWindow(_ outcome: HandsFreeListenOutcome) {
        let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        stopListening()
        AudioServicesPlaySystemSound(1114)   // end-listening earcon
        handle(outcome == .utterance && !text.isEmpty ? .heard(text) : .silence)
    }

    private func stopListening() {
        poll?.invalidate()
        poll = nil
        feed.current?.endAudio()
        feed.set(nil)
        task?.cancel()
        task = nil
    }

    // MARK: Speaking

    private func speak(_ text: String) {
        stopListening()
        let u = AVSpeechUtterance(string: text)
        u.voice = AVSpeechSynthesisVoice(language: localeId)
        utterance = u
        synthesizer.speak(u)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        finished(utterance)
    }

    // Our own stops clear `utterance` first, so a cancel of the current one came from outside (a call,
    // Siri): treat it as finished, or the mode would stay "speaking" with nobody to move it on.
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        finished(utterance)
    }

    nonisolated private func finished(_ utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor in
            guard let current = self.utterance, ObjectIdentifier(current) == id else { return }
            self.utterance = nil
            self.handle(.spoken)
        }
    }

    // MARK: Watching the open session

    // Observation, not the view: SwiftUI doesn't re-render a locked phone's sheet, the store still updates.
    // Only a row the board really has: liveRow falls back to the row as of the tap, and a stale
    // fallback would replay an old question when the session leaves the board.
    private func watch(_ generation: Int) {
        guard active, generation == watchGeneration, let store, let ref else { return }
        func current() -> BoardRow? {
            store.boards.first { $0.id == ref.boardKey }?.rows.first { $0.sessionId == ref.row.sessionId }
        }
        withObservationTracking { _ = current() } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.active, generation == self.watchGeneration else { return }
                if let row = current() {
                    if let old = self.watchedRow, old != row { self.handle(.rowChanged(old: old, new: row)) }
                    self.watchedRow = row
                }
                self.watch(generation)
            }
        }
    }

    // MARK: Audio plumbing

    private func startEngine() throws {
        let input = engine.inputNode
        input.removeTap(onBus: 0)
        let feed = self.feed
        input.installTap(onBus: 0, bufferSize: 1024, format: input.outputFormat(forBus: 0)) { buffer, _ in
            feed.current?.append(buffer)
        }
        engine.prepare()
        try engine.start()
    }

    private func observe() {
        let center = NotificationCenter.default
        // A route change (AirPods in / out) reconfigures the engine and stops it; restart with the new format.
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.restartEngine() }
        })
        #if os(iOS)
        // A call or Siri interrupts the session; take the microphone back when it ends.
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] n in
            let ended = (n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) == AVAudioSession.InterruptionType.ended.rawValue
            MainActor.assumeIsolated {
                guard ended, let self else { return }
                try? AVAudioSession.sharedInstance().setActive(true)
                self.restartEngine()
            }
        })
        #endif
    }

    private func restartEngine() {
        guard active, !engine.isRunning else { return }
        do { try startEngine() } catch { self.error = "マイクを再開できません: \(error.localizedDescription)" }
    }

    private func setUpRemoteCommands(label: String) {
        let center = MPRemoteCommandCenter.shared()
        for command in [center.togglePlayPauseCommand, center.playCommand, center.pauseCommand] {
            command.isEnabled = true
            let target = command.addTarget { [weak self] _ in
                Task { @MainActor in self?.handle(.headset) }
                return .success
            }
            remoteTargets.append((command, target))
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [MPMediaItemPropertyTitle: "Shepherd ハンズフリー",
                                                           MPMediaItemPropertyArtist: label]
        #if os(iOS)
        UIApplication.shared.beginReceivingRemoteControlEvents()
        #endif
    }

    private func stopAudio() {
        stopListening()
        utterance = nil
        if synthesizer.isSpeaking { synthesizer.stopSpeaking(at: .immediate) }
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        for (command, target) in remoteTargets { command.removeTarget(target) }
        remoteTargets = []
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        for o in observers { NotificationCenter.default.removeObserver(o) }
        observers = []
        #if os(iOS)
        UIApplication.shared.endReceivingRemoteControlEvents()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        // Ended by voice with the screen locked: the scene already went to the background, so close
        // the subscriptions here as ShepherdPhoneApp would have (they redial on return).
        if UIApplication.shared.applicationState == .background { store?.stop() }
        #endif
        store?.keepAlive = false
    }
}

// The open window's request, handed to the audio thread's tap (which can't touch the main actor).
private final class RequestFeed: @unchecked Sendable {
    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    var current: SFSpeechAudioBufferRecognitionRequest? { lock.withLock { request } }
    func set(_ r: SFSpeechAudioBufferRecognitionRequest?) { lock.withLock { request = r } }
}
