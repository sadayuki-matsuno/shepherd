import SwiftUI

// Speak → check → send. The dictation is cleaned by the on-device model into an editable
// instruction (the raw transcript stays next to it); nothing is sent until the user taps Send.
struct VoiceSheet: View {
    let ref: SessionRef
    @Environment(BoardStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @AppStorage(SettingsKey.locale) private var localeId = "ja-JP"
    @AppStorage(SettingsKey.useOnDeviceAI) private var useAI = true
    @State private var recognizer = SpeechRecognizer()
    @State private var draft = ""
    @State private var raw = ""
    @State private var cleaning = false
    @State private var cleanupNote: String?
    @State private var sending = false
    @State private var result: String?
    @State private var sent = false
    // Dropped on Send and when dictation starts: the keyboard would otherwise cover the result line.
    @FocusState private var editorFocused: Bool

    var body: some View {
        let row = store.liveRow(ref)
        NavigationStack {
            Form {
                Section {
                    HStack { Text(row.activity ?? row.label).font(.headline).lineLimit(2); Spacer(); StateBadge(state: row.state) }
                    if let context = row.prompt ?? row.lastMessage {
                        Text(context).font(.callout).foregroundStyle(row.prompt != nil ? .pink : .secondary).lineLimit(6)
                    }
                    ReadAloudButton(row: row)
                } footer: {
                    Text(row.cwdName)
                }

                Section("話す") {
                    Button {
                        editorFocused = false
                        if recognizer.isRecording { finishDictation(row) } else { Task { await recognizer.start(localeId: localeId) } }
                    } label: {
                        Label(recognizer.isRecording ? "止めて整える" : "話しはじめる",
                              systemImage: recognizer.isRecording ? "stop.circle.fill" : "mic.circle.fill")
                            .font(.title3)
                    }
                    if recognizer.isRecording || !recognizer.transcript.isEmpty && raw.isEmpty {
                        Text(recognizer.transcript.isEmpty ? "聞いています…" : recognizer.transcript)
                            .foregroundStyle(.secondary)
                    }
                    if let error = recognizer.error { Text(error).font(.footnote).foregroundStyle(.red) }
                }

                Section {
                    if cleaning {
                        HStack { ProgressView(); Text("端末上の AI で整えています…") }
                    }
                    TextEditor(text: $draft).frame(minHeight: 110).focused($editorFocused)
                    if !raw.isEmpty && raw != draft {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("元の書き起こし").font(.caption).foregroundStyle(.secondary)
                            Text(raw).font(.callout)
                            Button("書き起こしのまま使う") { draft = raw }.font(.footnote)
                        }
                    }
                    if let cleanupNote { Text(cleanupNote).font(.caption2).foregroundStyle(.secondary) }
                } header: {
                    Text("送る指示（確認・編集してから送信）")
                }

                Section {
                    Button {
                        editorFocused = false
                        Task { await send(row) }
                    } label: {
                        HStack { Spacer(); if sending { ProgressView() } else { Label("送信", systemImage: "paperplane.fill") }; Spacer() }
                    }
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || sending || cleaning
                              || recognizer.isRecording || sent)
                    if let result { Text(result).font(.footnote).foregroundStyle(sent ? .green : .red) }
                    if !row.canReceiveText {
                        Text("このセッションには送れない見込みです（送ると Mac が理由を返します）")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(row.cwdName)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("閉じる") { recognizer.stop(); dismiss() } }
            }
        }
        .onDisappear { recognizer.stop() }
    }

    // Stop listening, wait for the recognizer's final text, then offer the cleaned version.
    private func finishDictation(_ row: BoardRow) {
        recognizer.stop()
        Task {
            try? await Task.sleep(for: .milliseconds(600))   // the final result lands after endAudio
            let text = recognizer.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return }
            raw = text
            draft = text
            cleaning = true
            let (cleaned, note) = await OnDeviceAI.cleanup(text, label: row.label, context: row.prompt ?? row.lastMessage,
                                                           localeId: localeId, enabled: useAI)
            cleaning = false
            cleanupNote = note
            if draft == text { draft = cleaned }   // don't overwrite an edit made meanwhile
        }
    }

    private func send(_ row: BoardRow) async {
        sending = true
        let error = await store.send(draft.trimmingCharacters(in: .whitespacesAndNewlines), to: row, on: ref.boardKey)
        sending = false
        if let error {
            result = error
        } else {
            sent = true
            result = "送信しました"
            try? await Task.sleep(for: .seconds(1.2))
            dismiss()
        }
    }
}
