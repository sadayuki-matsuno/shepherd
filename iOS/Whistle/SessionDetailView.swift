import SwiftUI

// The session screen: what it is doing, what it asked or last said (in full), read it aloud, and
// start speaking an instruction.
struct SessionDetailView: View {
    let ref: SessionRef
    let onSpeak: () -> Void
    @Environment(BoardStore.self) private var store
    @Environment(Speaker.self) private var speaker
    @AppStorage(SettingsKey.locale) private var localeId = "ja-JP"
    @AppStorage(SettingsKey.useOnDeviceAI) private var useAI = true

    var body: some View {
        let row = store.liveRow(ref)
        List {
            Section {
                HStack { Text(row.label).font(.headline); Spacer(); StateBadge(state: row.state) }
                if let activity = row.activity { Text(activity) }
                LabeledContent("ディレクトリ", value: row.cwdName)
                if let branch = row.branch { LabeledContent("ブランチ", value: branch) }
                if let model = row.modelName { LabeledContent("モデル", value: model) }
            }
            if let prompt = row.prompt {
                Section("質問") { Text(prompt).textSelection(.enabled) }
            }
            if let last = row.lastMessage, last != row.prompt {
                Section("直近の発言") { Text(last).font(.callout).textSelection(.enabled) }
            }
            Section {
                ReadAloudButton(row: row)
                Button { onSpeak() } label: { Label("音声で指示する", systemImage: "mic.fill") }
                    .disabled(!row.canReceiveText)
                if !row.canReceiveText {
                    Text("このセッションには送れません（VS Code・サブエージェント・終了済みなど）")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle(row.cwdName)
        .onDisappear { speaker.stop() }
    }
}

// Read aloud / stop, with the model's state and, when it fell back, why (one line).
struct ReadAloudButton: View {
    let row: BoardRow
    @Environment(Speaker.self) private var speaker
    @AppStorage(SettingsKey.locale) private var localeId = "ja-JP"
    @AppStorage(SettingsKey.useOnDeviceAI) private var useAI = true

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if speaker.isSpeaking || speaker.isPreparing {
                Button { speaker.stop() } label: {
                    Label(speaker.isPreparing ? "読み上げを準備中…" : "読み上げを止める", systemImage: "stop.circle")
                }
            } else {
                Button { Task { await speaker.readAloud(row, localeId: localeId, useAI: useAI) } } label: {
                    Label("読み上げる", systemImage: "speaker.wave.2")
                }
            }
            if let note = speaker.note {
                Text(note).font(.caption2).foregroundStyle(.secondary)
            }
        }
    }
}
