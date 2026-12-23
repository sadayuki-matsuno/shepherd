import SwiftUI

// Speak → check → send. 話しはじめる starts hands-free mode for this session (HandsFreeSession):
// dictation ends at a pause, is cleaned by the on-device model, read back, and sent only on a spoken
// yes; then the session's answers and questions are read aloud, with the screen locked too. The
// cleaned text also lands in the editable field, so a user who looks can edit and tap Send instead.
struct VoiceSheet: View {
    let ref: SessionRef
    @Environment(BoardStore.self) private var store
    @Environment(Speaker.self) private var speaker
    @Environment(\.dismiss) private var dismiss
    @AppStorage(SettingsKey.locale) private var localeId = "ja-JP"
    @AppStorage(SettingsKey.useOnDeviceAI) private var useAI = true
    @State private var handsFree = HandsFreeSession()
    @State private var draft = ""
    @State private var raw = ""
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
                    if !handsFree.active { ReadAloudButton(row: row) }   // its audio session would stop the mode's
                } footer: {
                    Text(row.cwdName)
                }

                Section("話す") {
                    if handsFree.active {
                        HStack {
                            Label("ハンズフリー中", systemImage: "ear.and.waveform").font(.headline).foregroundStyle(.green)
                            Spacer()
                            Button("終了", role: .destructive) { handsFree.exit() }
                                .buttonStyle(.borderedProminent).tint(.red)
                        }
                        Text(phaseText).font(.callout)
                        if case .listening = handsFree.machine.phase {
                            Text(handsFree.transcript.isEmpty ? "聞いています…" : handsFree.transcript).foregroundStyle(.secondary)
                            Button("話し終わった") { handsFree.finishUtterance() }
                        }
                        if handsFree.machine.phase == .quiet {
                            Button { handsFree.listenNow() } label: { Label("話す", systemImage: "mic") }
                        }
                        if let last = handsFree.lastResult { Text(last).font(.footnote).foregroundStyle(.secondary) }
                    } else {
                        Button {
                            editorFocused = false
                            speaker.stop()
                            Task {
                                await handsFree.start(ref, store: store, localeId: localeId, useAI: useAI) { transcript, cleaned, note in
                                    raw = transcript
                                    draft = cleaned
                                    cleanupNote = note
                                }
                            }
                        } label: {
                            Label("話しはじめる", systemImage: "mic.circle.fill").font(.title3)
                        }
                        Text("話して少し黙ると読み返します。「はい」で送信。そのあとはこのセッションの返事や質問を読み上げるので、画面に触れずに続けられます（画面ロック中も）。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    if let error = handsFree.error { Text(error).font(.footnote).foregroundStyle(.red) }
                }

                Section {
                    if handsFree.machine.phase == .cleaning {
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
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || sending || sent
                              || handsFree.machine.phase == .sending)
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
                ToolbarItem(placement: .cancellationAction) { Button("閉じる") { handsFree.exit(); dismiss() } }
            }
        }
        .interactiveDismissDisabled(handsFree.active)
        .onDisappear { handsFree.exit() }
    }

    private var phaseText: String {
        switch handsFree.machine.phase {
        case .listening(.instruction): return "聞いています — 話し終えて少し黙ると区切ります"
        case .listening(.answer): return "「はい」で送信、「いいえ」で言い直し"
        case .cleaning: return "端末上の AI で整えています…"
        case .speaking: return "読み上げ中…"
        case .sending: return "送信中…"
        case .preparing: return "読み上げを準備中…"
        case .quiet: return "待機中 — このセッションの変化を待っています（イヤホンのボタンで話せます）"
        case .ended: return ""
        }
    }

    private func send(_ row: BoardRow) async {
        sending = true
        if handsFree.active { handsFree.sentByHand() }   // before the await: a spoken yes can't send it again
        let error = await store.send(draft.trimmingCharacters(in: .whitespacesAndNewlines), to: row, on: ref.boardKey)
        sending = false
        if let error {
            result = error
        } else if handsFree.active {
            result = nil
            handsFree.lastResult = "送信しました"   // stay: the mode reads the session's answer
            draft = ""
            raw = ""
        } else {
            sent = true
            result = "送信しました"
            try? await Task.sleep(for: .seconds(1.2))
            dismiss()
        }
    }
}
