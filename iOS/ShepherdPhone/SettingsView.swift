import SwiftUI

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage(SettingsKey.hosts) private var hostsText = ""
    @AppStorage(SettingsKey.port) private var port = Int(defaultBoardPort)
    @AppStorage(SettingsKey.locale) private var localeId = "ja-JP"
    @AppStorage(SettingsKey.useOnDeviceAI) private var useAI = true
    @State private var draftHosts = ""

    private let locales = ["ja-JP", "en-US", "en-GB", "zh-CN", "ko-KR"]

    var body: some View {
        let parsed = parseHostList(draftHosts, defaultPort: UInt16(clamping: port))
        NavigationStack {
            Form {
                Section {
                    TextEditor(text: $draftHosts)
                        .frame(minHeight: 100)
                        .font(.body.monospaced())
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                    if !parsed.invalid.isEmpty {
                        Text("読めない項目: " + parsed.invalid.joined(separator: " ")).font(.footnote).foregroundStyle(.red)
                    }
                } header: {
                    Text("Mac（1 行に 1 台）")
                } footer: {
                    Text("Tailscale の MagicDNS 名（例: studio.tail1234.ts.net）か 100.x の IP。ポートを変えるときは name:port。iPhone に Tailscale アプリを入れて、Mac と同じアカウントで接続しておく必要があります。1 台入れれば、その Mac の Shepherd が見ている他の Mac も自動で出ます。")
                }
                Section("既定のポート") {
                    TextField("47619", value: $port, format: .number.grouping(.never))
                        #if os(iOS)
                        .keyboardType(.numberPad)
                        #endif
                }
                Section {
                    Picker("音声認識・読み上げの言語", selection: $localeId) {
                        ForEach(locales, id: \.self) { Text($0) }
                    }
                    Toggle("端末上の AI で整える・要約する", isOn: $useAI)
                    Text(OnDeviceAI.unavailableReason(localeId: localeId, enabled: useAI) ?? "Apple Intelligence（端末上のモデル）を使えます")
                        .font(.footnote).foregroundStyle(.secondary)
                } header: {
                    Text("音声")
                } footer: {
                    Text("端末上の AI が使えないときは、読み上げは Markdown を除いた先頭の数文、送信は書き起こしそのままになります。")
                }
            }
            .navigationTitle("設定")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完了") {
                        hostsText = parsed.hosts.map(\.display).joined(separator: "\n")
                        dismiss()
                    }
                }
            }
            .onAppear { draftHosts = hostsText }
        }
    }
}
