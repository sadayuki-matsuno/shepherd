import SwiftUI

// The board: one section per Mac (like the HUD), its sessions blocked-first, finished background
// records folded below them. Tap a session to speak an instruction to it (VoiceSheet); the info
// button opens the session screen; swipe to read aloud.
struct ContentView: View {
    @Environment(BoardStore.self) private var store
    @Environment(Speaker.self) private var speaker
    @AppStorage(SettingsKey.locale) private var localeId = "ja-JP"
    @AppStorage(SettingsKey.useOnDeviceAI) private var useAI = true
    @State private var voiceTarget: SessionRef?
    @State private var detailTarget: SessionRef?
    @State private var showSettings = false
    @State private var expandedRecords: Set<String> = []   // board ids whose finished records are unfolded

    var body: some View {
        NavigationStack {
            List {
                if store.boards.isEmpty {
                    ContentUnavailableView {
                        Label("Mac が未設定です", systemImage: "desktopcomputer")
                    } description: {
                        Text("設定で Mac の Tailscale 名（MagicDNS）か 100.x の IP を入れてください。1 台入れれば、その Mac が見ている他の Mac も出てきます。")
                    } actions: {
                        Button("設定を開く") { showSettings = true }
                    }
                }
                ForEach(store.boards) { board in
                    Section {
                        let (rows, records) = partitionRecords(sessionsToShow(board.rows).sorted(by: sessionOrder))
                        if rows.isEmpty && records.isEmpty {
                            Text(board.machine.isLive ? "セッションはありません" : (board.note ?? "接続中…"))
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        ForEach(rows) { row in
                            SessionRowView(row: row) { detailTarget = SessionRef(boardKey: board.id, row: row) }
                                .contentShape(Rectangle())
                                .onTapGesture { voiceTarget = SessionRef(boardKey: board.id, row: row) }
                                .swipeActions(edge: .leading) {
                                    Button { speaker.readAloud(row, localeId: localeId, useAI: useAI) } label: {
                                        Label("読み上げ", systemImage: "speaker.wave.2")
                                    }.tint(.blue)
                                }
                        }
                        .opacity(store.isStale(board) ? 0.45 : 1)
                        // Finished background records, folded like the HUD's archive lane. Nothing
                        // can be sent to them, so a tap opens the session screen, not the voice sheet.
                        if !records.isEmpty {
                            DisclosureGroup(isExpanded: Binding(
                                get: { expandedRecords.contains(board.id) },
                                set: { if $0 { expandedRecords.insert(board.id) } else { expandedRecords.remove(board.id) } })) {
                                ForEach(records) { row in
                                    SessionRowView(row: row) { detailTarget = SessionRef(boardKey: board.id, row: row) }
                                        .contentShape(Rectangle())
                                        .onTapGesture { detailTarget = SessionRef(boardKey: board.id, row: row) }
                                }
                            } label: {
                                Text("終了済み記録 \(records.count)").font(.footnote).foregroundStyle(.secondary)
                            }
                            .opacity(store.isStale(board) ? 0.45 : 1)
                        }
                    } header: {
                        BoardHeader(board: board, stale: store.isStale(board))
                    }
                }
            }
            .navigationTitle("Shepherd")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button { showSettings = true } label: { Image(systemName: "gearshape") }
                }
            }
            .navigationDestination(item: $detailTarget) { ref in
                SessionDetailView(ref: ref) { voiceTarget = ref }
            }
            .sheet(item: $voiceTarget) { ref in VoiceSheet(ref: ref) }
            .sheet(isPresented: $showSettings) { SettingsView() }
        }
    }
}

// A session on one Mac, as a sheet / navigation item. Holds the row as of the tap; the views
// look up the live row by id so a state change shows.
struct SessionRef: Identifiable, Hashable {
    let boardKey: String
    let row: BoardRow
    var id: String { boardKey + "|" + row.sessionId }
    static func == (a: SessionRef, b: SessionRef) -> Bool { a.id == b.id }
    func hash(into h: inout Hasher) { h.combine(id) }
}

extension BoardStore {
    func liveRow(_ ref: SessionRef) -> BoardRow {
        boards.first { $0.id == ref.boardKey }?.rows.first { $0.sessionId == ref.row.sessionId } ?? ref.row
    }
}

// blocked → working → error → idle, then the most recent change first.
func sessionOrder(_ a: BoardRow, _ b: BoardRow) -> Bool {
    let rank: [SessionState: Int] = [.blocked: 0, .working: 1, .error: 2, .idle: 3]
    if a.state != b.state { return rank[a.state]! < rank[b.state]! }
    return (a.statusSince ?? 0) > (b.statusSince ?? 0)
}

struct BoardHeader: View {
    let board: BoardStore.MacBoard
    let stale: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "desktopcomputer")
            Text(board.title)
            Spacer()
            if !board.machine.isLive {
                Text(board.note == nil ? "接続中" : "未接続").foregroundStyle(.orange)
            } else if stale {
                Text("応答なし").foregroundStyle(.orange)
            }
        }
    }
}

struct StateBadge: View {
    let state: SessionState

    var body: some View {
        let (text, color): (String, Color) = {
            switch state {
            case .blocked: return ("応答待ち", .pink)
            case .working: return ("作業中", .green)
            case .error: return ("エラー", .red)
            case .idle: return ("待機", .gray)
            }
        }()
        Text(text).font(.caption2.bold()).padding(.horizontal, 6).padding(.vertical, 2)
            .background(color.opacity(0.18), in: Capsule()).foregroundStyle(color)
    }
}

struct SessionRowView: View {
    let row: BoardRow
    let onInfo: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            RoundedRectangle(cornerRadius: 2).fill(railColor).frame(width: 3)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(row.activity ?? row.label).font(.subheadline.weight(.semibold)).lineLimit(2)
                    Spacer(minLength: 4)
                    StateBadge(state: row.state)
                }
                if let prompt = row.prompt {
                    Text("? " + prompt).font(.footnote).foregroundStyle(.pink).lineLimit(3)
                }
                HStack(spacing: 6) {
                    Text(row.cwdName)
                    if let branch = row.branch { Text("⎇ " + branch).lineLimit(1) }
                    if let model = row.modelName { Text(model) }
                    if !row.canReceiveText { Image(systemName: "mic.slash") }
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            Button(action: onInfo) { Image(systemName: "info.circle") }
                .buttonStyle(.borderless)
        }
        .opacity(row.state == .idle ? 0.7 : 1)
    }

    private var railColor: Color {
        switch row.state {
        case .blocked: return .pink
        case .working: return .green
        case .error: return .red
        case .idle: return .gray.opacity(0.5)
        }
    }
}
