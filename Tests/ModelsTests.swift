import Foundation

// Fixture factory: only the fields a test cares about vary; the rest take neutral defaults.
func makeRow(sessionId: String = "", status: String = "idle",
             label: String = "", cwd: String = "", repoKey: String? = nil, repoName: String? = nil,
             changedFiles: Int? = nil, backend: Backend = .other,
             statusSince: Date = Date.distantPast, parentSessionId: String? = nil,
             startedAt: Date? = nil, forkKey: String? = nil, isFork: Bool = false,
             isBackground: Bool = false, pid: Int32? = nil, isWorktree: Bool = false,
             configDir: String? = nil, updatedAt: Date? = nil) -> AgentRow {
    AgentRow(sessionId: sessionId, model: nil, contextPct: nil,
             status: status, label: label, cwd: cwd, dirName: "", dirPath: "",
             branch: nil, changedFiles: changedFiles, issueNo: nil, prNo: nil, prUrl: nil, ciState: nil,
             repoKey: repoKey, repoName: repoName, isWorktree: isWorktree, activity: nil, links: [],
             statusSince: statusSince, backend: backend, zellijSession: nil,
             zellijPaneId: nil, stale: false,
             parentSessionId: parentSessionId, subagents: [], zellijSendable: false,
             updatedAt: updatedAt, lastMessage: nil, startedAt: startedAt, forkKey: forkKey, isFork: isFork,
             isBackground: isBackground, pid: pid, configDir: configDir)
}

// A reduced `claude agents --json --all` payload, field-for-field as measured on 2026-07-09
// (claude 2.1.205): an interactive session carries pid+status, a live background worker carries
// pid+status+state, and a stopped background record carries only state.
let claudeAgentsFixture: [[String: Any]] = [
    ["pid": 13852, "cwd": "/x/roid_senpai", "kind": "interactive", "startedAt": 1783170439690,
     "sessionId": "847e22de-00b3-4c77-98fe-4e53cedebbc4", "name": "roid-senpai-1f", "status": "idle"],
    ["pid": 37200, "id": "f0415bb1", "cwd": "/x/throwaway", "kind": "background", "startedAt": 1783598751724,
     "sessionId": "f0415bb1-24b8-4c16-a210-8cd0ef35d7a5", "name": "sleep then reply",
     "status": "busy", "state": "working"],
    ["id": "1b6c4535", "cwd": "/x/demo-app", "kind": "background", "startedAt": 1782571963594,
     "sessionId": "1b6c4535-1111-2222-3333-444444444444", "name": "バトルシップ観戦時のマーキング表示改善",
     "state": "done"],
    ["kind": "interactive", "pid": 999],   // no sessionId — unusable, dropped
]

// A `{"proto":1,"op":"list"}` reply from cc-daemon's control socket, field-for-field as measured on
// 2026-07-09 (claude 2.1.205). Note `detail`/`intent` come back as "" rather than being omitted, and
// only a blocked worker carries `needs`.
let daemonListFixture: [[String: Any]] = [
    ["short": "53d154ed", "nonce": "47fee446", "sessionId": "53d154ed-ec6a-4435-aa31-8646f9681120",
     "pid": 75447, "attempt": 1, "startedAt": 1783600747149, "cwd": "/x/sandbox", "backend": "daemon",
     "tempo": "active", "state": "running", "detail": "", "intent": "", "cliVersion": "2.1.205",
     "source": "shell"],
    ["short": "7ef1f785", "nonce": "ea105490", "sessionId": "7ef1f785-2a94-4f47-b41b-75e9b9191d4a",
     "pid": 75469, "attempt": 1, "startedAt": 1783600760705, "cwd": "/x/battleship", "backend": "daemon",
     "tempo": "blocked", "state": "blocked", "detail": "marking UI clarification — awaiting direction",
     "intent": "", "name": "marking clarity improvement", "agent": "claude", "cliVersion": "2.1.205",
     "source": "fleet",
     "needs": "confirm desired marking style (thicker ring, overlay marker, label) or provide direction"],
    ["short": "nosession", "state": "running"],   // no sessionId — unusable, dropped
]

func runModelsTests() {
    test("modelInfo") {
        expectEq(modelInfo(from: "claude-fable-5")?.name, "FABLE")
        expectEq(modelInfo(from: "claude-opus-4-8")?.name, "OPUS")
        expectEq(modelInfo(from: "claude-sonnet-5")?.name, "SONNET")
        expectEq(modelInfo(from: "claude-haiku-4-5-20251001")?.name, "HAIKU")
        expectEq(modelInfo(from: "CLAUDE-FABLE-5")?.name, "FABLE", "case-insensitive")
        expectNil(modelInfo(from: "gpt-4"), "unknown model")
        expectNil(modelInfo(from: ""), "empty")
    }

    test("permissionModeChip") {
        expectNil(permissionModeChip(nil), "no mode recorded")
        expectNil(permissionModeChip("default"), "default mode shows nothing")
        expectEq(permissionModeChip("plan")?.label, "PLAN")
        expectEq(permissionModeChip("acceptEdits")?.label, "⏵⏵ EDITS")
        expectEq(permissionModeChip("dontAsk")?.label, "⏵⏵ NO-ASK")
        expectEq(permissionModeChip("bypassPermissions")?.label, "BYPASS")
        expectEq(permissionModeChip("futureMode")?.label, "FUTUREMODE", "unknown mode passes through")
        // "auto" is the interactive default since 2.1.284 — a known mode, with its own tint.
        expectEq(permissionModeChip("auto")?.label, "AUTO")
        expect(permissionModeChip("auto")?.color == Cat.overlay,
               "auto is the new default, so it keeps default's plain grey — no hue of its own")
        let known = ["plan", "acceptEdits", "dontAsk", "bypassPermissions"]
        let tints = known.compactMap { permissionModeChip($0)?.color }
        expectEq(Set(tints.map { $0.description }).count, tints.count, "every known mode's tint is distinct")
    }

    // Startup-disk gauge: used = total − available-for-important-usage (what Finder calls
    // "available", purgeable included). Colors reuse the gauge palette at 80 / 90.
    test("diskUsedFraction / diskGaugeColor") {
        expectEq(diskUsedFraction(total: 494_384_795_648, available: 151_216_709_632).map { Int(($0 * 1000).rounded()) },
                 694, "the measured Mac: 69.4%")
        expectNil(diskUsedFraction(total: 0, available: 0), "no capacity → nil")
        expectEq(diskUsedFraction(total: 100, available: 150), 0, "available > total clamps to 0")
        expectEq(diskUsedFraction(total: 100, available: -5), 1, "negative available clamps to 1")
        expect(diskGaugeColor(0.79) == Cat.subtext, "<80% a quiet neutral, not the plan gauges' green")
        expect(diskGaugeColor(0.80) == Cat.peach, "80% peach")
        expect(diskGaugeColor(0.90) == Cat.red, "90% red")
    }

    // The gauge's text is "used / total" in decimal units (Finder's: 1 GB = 10^9 B), the unit
    // picked by the total — GB as whole numbers, TB with one decimal.
    test("diskUsageText") {
        expectEq(diskUsageText(used: 412_000_000_000, total: 994_000_000_000), "412 / 994 GB")
        expectEq(diskUsageText(used: 343_167_000_000, total: 494_384_795_648), "343 / 494 GB", "the measured Mac")
        expectEq(diskUsageText(used: 1_200_000_000_000, total: 2_000_000_000_000), "1.2 / 2.0 TB", "TB once the total passes 1 TB")
        expectEq(diskUsageText(used: 600_000_000_000, total: 1_000_000_000_000), "0.6 / 1.0 TB", "exactly 1 TB already reads in TB")
        expectEq(diskUsageText(used: 499_600_000, total: 999_000_000_000), "0 / 999 GB", "rounds to whole GB")
    }

    // effortColor (2026-10-01): a five-level heat scale, user decision — intentionally overlaps
    // context-warning yellow and working green rather than inventing new hues.
    test("effortColor") {
        expect(effortColor("low") == Cat.overlay, "low = grey")
        expect(effortColor("medium") == Cat.subtext, "medium = unchanged plain subtext")
        expect(effortColor("high") == Cat.green, "high = green")
        expect(effortColor("xhigh") == Cat.yellow, "xhigh = yellow")
        expect(effortColor("max") == Cat.amber, "max = amber")
        expect(effortColor("future") == Cat.subtext, "unknown value falls back to subtext")
        expect(effortColor("") == Cat.subtext, "empty falls back to subtext")
        let levels = ["low", "medium", "high", "xhigh", "max"]
        let colors = levels.map { effortColor($0) }
        expectEq(Set(colors.map { $0.description }).count, colors.count, "every known level's color is distinct")
    }

    test("promptTitle") {
        expectNil(promptTitle(nil))
        expectNil(promptTitle(""))
        expectNil(promptTitle("   \n "))
        expectNil(promptTitle("<task-notification>agent finished"), "machine notification")
        expectEq(promptTitle("  fix the bug  "), "fix the bug", "trims")
    }

    test("formatDuration") {
        expectEq(formatDuration(0), L("0秒", "0s"))
        expectEq(formatDuration(-5), L("0秒", "0s"), "negative clamps to 0")
        expectEq(formatDuration(59), L("59秒", "59s"))
        expectEq(formatDuration(60), L("1分", "1m"))
        expectEq(formatDuration(3599), L("59分", "59m"))
        expectEq(formatDuration(3600), L("1時間", "1h"))
        expectEq(formatDuration(5400), L("1時間30分", "1h30m"))
        expectEq(formatDuration(7200), L("2時間", "2h"), "whole hours drop minutes")
    }

    test("style ordering") {
        expectEq(style(for: "error").order, 0)
        expectEq(style(for: "blocked").order, 0)
        expectEq(style(for: "working").order, 1)
        expectEq(style(for: "idle").order, 3)
        expectEq(style(for: "whatever").order, 4, "unknown status ranks last")
        expectEq(style(for: "blocked").word, L("応答待ち", "needs input"))
    }

    test("groupByRepo: grouping and headers") {
        let rows = [
            makeRow(sessionId: "a", status: "working", label: "a", repoKey: "K", repoName: "shepherd"),
            makeRow(sessionId: "solo", status: "idle", label: "solo"),
            makeRow(sessionId: "b", status: "blocked", label: "b", repoKey: "K", repoName: "shepherd"),
        ]
        let sections = groupByRepo(rows)
        expectEq(sections.count, 2, "one repo group + the shared other section")
        let repo = sections.first { $0.header == "shepherd" }
        expect(repo != nil, "repo section exists")
        expectEq(repo?.rows.count, 2, "both worktree rows land in it")
        expectEq(repo?.rows.first?.sessionId, "b", "blocked sorts before working within a group")
        let other = sections.first { $0.header == nil }
        expectEq(other?.rows.map { $0.sessionId }, ["solo"], "the repo-less row has no header")
    }

    test("groupByRepo: every repo-less row shares ONE headerless section") {
        let rows = [
            makeRow(sessionId: "rec1", status: "idle", label: "scratch"),
            makeRow(sessionId: "k", status: "working", label: "k", repoKey: "K", repoName: "shepherd"),
            makeRow(sessionId: "rec2", status: "idle", label: "tmp"),
            makeRow(sessionId: "rec3", status: "blocked", label: "bare"),
        ]
        let sections = groupByRepo(rows)
        expectEq(sections.count, 2, "not one column per homeless row (2026-07-10)")
        let other = sections.first { $0.header == nil }
        expectEq(other?.rows.map { $0.sessionId }, ["rec3", "rec1", "rec2"],
                 "all three together, ranked by urgency inside the section")
        expectEq(other.map(repoGroupKey), "other", "and it keys on a constant, so pins/folds survive membership changes")
    }

    test("groupByRepo: section order by most-urgent status") {
        let rows = [
            makeRow(sessionId: "d", status: "idle", label: "d", repoKey: "R1", repoName: "r1"),
            makeRow(sessionId: "x", status: "blocked", label: "x", repoKey: "R2", repoName: "r2"),
        ]
        let sections = groupByRepo(rows)
        expectEq(sections.first?.header, "r2", "section containing blocked comes first")
    }

    test("groupByRepo: ties break on newest statusSince") {
        let old = Date(timeIntervalSinceNow: -1000), new = Date()
        let rows = [
            makeRow(sessionId: "o", status: "working", label: "o", repoKey: "R1", repoName: "r-old", statusSince: old),
            makeRow(sessionId: "n", status: "working", label: "n", repoKey: "R2", repoName: "r-new", statusSince: new),
        ]
        expectEq(groupByRepo(rows).first?.header, "r-new", "most recently changed group first")
    }

    test("groupByRepo: header sticks to the main checkout, not the top-ranked worktree row") {
        // gitFacts names a worktree row after its worktree DIRECTORY (`shepherd-main-fix`), so
        // before 2026-07-11 a busy child in a worktree renamed the whole column to its own name.
        let rows = [
            makeRow(sessionId: "main", status: "idle", label: "main",
                    repoKey: "/x/shepherd/.git", repoName: "shepherd"),
            makeRow(sessionId: "child", status: "working", label: "child",
                    repoKey: "/x/shepherd/.git", repoName: "shepherd-main-fix", isWorktree: true),
        ]
        let sections = groupByRepo(rows)
        expectEq(sections.count, 1, "worktrees share the repo's column")
        expectEq(sections.first?.rows.first?.sessionId, "child", "the busy worktree still ranks first")
        expectEq(sections.first?.header, "shepherd", "but the column keeps the repo's name")
    }

    test("groupByRepo: a repoName-less child can't blank the column header") {
        // A child session in a non-repo cwd joins its parent's column through the adopted repoKey
        // (AgentFetch's child→repoKey pass) but carries no repoName of its own. Blocked, it ranked
        // first and named the column nil → "その他" (2026-07-11, the VSCode probe sessions).
        let rows = [
            makeRow(sessionId: "main", status: "idle", label: "main",
                    repoKey: "/x/shepherd/.git", repoName: "shepherd"),
            makeRow(sessionId: "probe", status: "blocked", label: "probe",
                    repoKey: "/x/shepherd/.git"),
        ]
        let sections = groupByRepo(rows)
        expectEq(sections.count, 1, "the adopted repoKey keeps the child in the repo's column")
        expectEq(sections.first?.rows.first?.sessionId, "probe", "the blocked child still ranks first")
        expectEq(sections.first?.header, "shepherd", "but the column keeps the repo's name")
    }

    test("groupByRepo: a section with only nameless rows falls back to the common-dir key") {
        let rows = [
            makeRow(sessionId: "probe", status: "blocked", label: "probe",
                    repoKey: "/x/shepherd/.git"),
        ]
        expectEq(groupByRepo(rows).first?.header, "shepherd",
                 "a named header still beats nil when every row lacks a repoName")
    }

    test("groupByRepo: all-worktree group derives its header from the shared .git key") {
        let rows = [
            makeRow(sessionId: "w1", status: "working", label: "w1",
                    repoKey: "/x/shepherd/.git", repoName: "shepherd-main-a", isWorktree: true),
            makeRow(sessionId: "w2", status: "idle", label: "w2",
                    repoKey: "/x/shepherd/.git", repoName: "shepherd-main-b", isWorktree: true),
        ]
        expectEq(groupByRepo(rows).first?.header, "shepherd", "common-dir parent names the column")
    }

    test("treeOrder: children nest under parents") {
        let rows = [
            makeRow(sessionId: "p", label: "p"),
            makeRow(sessionId: "c", label: "c", parentSessionId: "p"),
            makeRow(sessionId: "g", label: "g", parentSessionId: "c"),
        ]
        let out = treeOrder(rows)
        expectEq(out.map { $0.row.sessionId }, ["p", "c", "g"])
        expectEq(out.map { $0.depth }, [0, 1, 2])
    }

    test("treeOrder: depth is capped at 3") {
        let rows = (0...4).map { i in
            makeRow(sessionId: "n\(i)", label: "n\(i)", parentSessionId: i == 0 ? nil : "n\(i-1)")
        }
        let out = treeOrder(rows)
        expectEq(out.count, 5, "every row is emitted exactly once")
        expectEq(out.map { $0.depth }.max(), 3, "no depth beyond 3")
        expectEq(Set(out.map { $0.row.sessionId }).count, 5, "no duplicates")
    }

    test("treeOrder: cycles don't loop or drop rows") {
        let rows = [
            makeRow(sessionId: "a", label: "a", parentSessionId: "b"),
            makeRow(sessionId: "b", label: "b", parentSessionId: "a"),
        ]
        let out = treeOrder(rows)
        expectEq(out.count, 2, "both rows survive a parent cycle")
        expectEq(Set(out.map { $0.row.sessionId }), Set(["a", "b"]))
    }

    test("linkForks: sessions sharing a first-message fingerprint become forks of the earliest") {
        let t0 = Date(timeIntervalSince1970: 1000)   // root (earliest)
        let t1 = Date(timeIntervalSince1970: 2000)
        let t2 = Date(timeIntervalSince1970: 3000)
        let fp = "2026-07-05T18:55:33.558Z"   // the copied first user message's timestamp
        let rows = [
            makeRow(sessionId: "fork-late", cwd: "/p", startedAt: t2, forkKey: fp),
            makeRow(sessionId: "root", cwd: "/p", startedAt: t0, forkKey: fp),
            makeRow(sessionId: "fork-mid", cwd: "/p", startedAt: t1, forkKey: fp),
        ]
        let out = linkForks(rows)
        func row(_ id: String) -> AgentRow { out.first { $0.sessionId == id }! }
        expect(!row("root").isFork, "earliest is the root, not a fork")
        expectNil(row("root").parentSessionId, "root keeps no parent")
        expect(row("fork-mid").isFork && row("fork-late").isFork, "the later two are forks")
        expectEq(row("fork-mid").parentSessionId, "root", "fork points at the root session")
        expectEq(row("fork-late").parentSessionId, "root")
    }

    test("linkForks: different cwd, different fingerprint, or no fingerprint are never merged") {
        let t0 = Date(timeIntervalSince1970: 1000), t1 = Date(timeIntervalSince1970: 2000)
        let fp = "2026-07-05T18:55:33.558Z"
        let rows = [
            makeRow(sessionId: "a", cwd: "/p", startedAt: t0, forkKey: fp),
            makeRow(sessionId: "b-other-cwd", cwd: "/p/sub", startedAt: t1, forkKey: fp),   // same fp, different cwd
            makeRow(sessionId: "c-other-fp", cwd: "/p", startedAt: t1, forkKey: "different"),
            makeRow(sessionId: "d-no-fp", cwd: "/p", startedAt: t1),   // no transcript → no fingerprint
        ]
        let out = linkForks(rows)
        expect(out.allSatisfy { !$0.isFork }, "each session is alone in its (cwd, fingerprint) group")
    }

    test("linkForks: a real child session (different fingerprint) is not turned into a fork") {
        let t0 = Date(timeIntervalSince1970: 1000), t1 = Date(timeIntervalSince1970: 2000)
        let rows = [
            makeRow(sessionId: "root", cwd: "/p", startedAt: t0, forkKey: "fp-root"),
            makeRow(sessionId: "child", cwd: "/p", parentSessionId: "root", startedAt: t1, forkKey: "fp-child"),
        ]
        let out = linkForks(rows)
        expect(!out.first { $0.sessionId == "child" }!.isFork, "a genuine child keeps its normal child status")
    }

    test("treeOrder: fork children are emitted before normal children") {
        let rows = [
            makeRow(sessionId: "p", label: "p"),
            makeRow(sessionId: "c", label: "c", parentSessionId: "p"),
            makeRow(sessionId: "f", label: "f", parentSessionId: "p", isFork: true),
        ]
        let out = treeOrder(rows)
        expectEq(out.map { $0.row.sessionId }, ["p", "f", "c"], "the fork sorts to the top of the children")
        expectEq(out.map { $0.depth }, [0, 1, 1])
    }

    test("treeOrder: self-parent and unknown parent are roots") {
        let rows = [
            makeRow(sessionId: "s", label: "s", parentSessionId: "s"),
            makeRow(sessionId: "u", label: "u", parentSessionId: "not-here"),
        ]
        let out = treeOrder(rows)
        expectEq(out.map { $0.depth }, [0, 0])
    }

    test("hudSizeMode: raw values round-trip / unknown falls back at the call site") {
        expectEq(HUDSizeMode(rawValue: "auto"), .auto)
        expectEq(HUDSizeMode(rawValue: "small"), .small)
        expectEq(HUDSizeMode(rawValue: "medium"), .medium)
        expectEq(HUDSizeMode(rawValue: "large"), .large)
        expectEq(HUDSizeMode(rawValue: "fullDisplay"), .fullDisplay)
        expectNil(HUDSizeMode(rawValue: "huge"), "unknown raw value")
    }

    test("hudPreset: fixed presets are 1/2/3 columns; auto and fullDisplay have none") {
        expectEq(hudPreset(.small)?.columns, 1)
        expectEq(hudPreset(.medium)?.columns, 2)
        expectEq(hudPreset(.large)?.columns, 3)
        expect(hudPreset(.small)!.height < hudPreset(.medium)!.height, "heights grow with size")
        expect(hudPreset(.medium)!.height < hudPreset(.large)!.height, "heights grow with size")
        expectNil(hudPreset(.auto), "auto tracks content")
        expectNil(hudPreset(.fullDisplay), "fullDisplay tracks the screen")
    }

    test("hudPanelWidth: side padding + N columns + (N-1) gaps") {
        expectEq(hudPanelWidth(columns: 1, columnWidth: 268, gap: 12, sidePadding: 12), 292)
        expectEq(hudPanelWidth(columns: 2, columnWidth: 268, gap: 12, sidePadding: 12), 572)
        expectEq(hudPanelWidth(columns: 3, columnWidth: 268, gap: 12, sidePadding: 12), 852)
    }

    test("hudFitColumns: how many columns fit a panel width, never below 1") {
        expectEq(hudFitColumns(panelWidth: 292, columnWidth: 268, gap: 12, sidePadding: 12), 1)
        expectEq(hudFitColumns(panelWidth: 571, columnWidth: 268, gap: 12, sidePadding: 12), 1)
        expectEq(hudFitColumns(panelWidth: 572, columnWidth: 268, gap: 12, sidePadding: 12), 2)
        expectEq(hudFitColumns(panelWidth: 851, columnWidth: 268, gap: 12, sidePadding: 12), 2)
        expectEq(hudFitColumns(panelWidth: 852, columnWidth: 268, gap: 12, sidePadding: 12), 3)
        expectEq(hudFitColumns(panelWidth: 1920, columnWidth: 268, gap: 12, sidePadding: 12), 6)
        expectEq(hudFitColumns(panelWidth: 100, columnWidth: 268, gap: 12, sidePadding: 12), 1, "tiny width clamps to 1")
        expectEq(hudFitColumns(panelWidth: 0, columnWidth: 268, gap: 12, sidePadding: 12), 1, "zero clamps to 1")
    }

    test("hudScale auto: linear in the display's visible height, clamped to 80%…100%, 10% steps") {
        expectEq(hudScale(visibleHeight: 1400, setting: .auto), 1.0, "27-inch class is 100%")
        expectEq(hudScale(visibleHeight: 950, setting: .auto), 0.8, "built-in MBP class is 80%")
        expectEq(hudScale(visibleHeight: 1175, setting: .auto), 0.9, "midpoint is 90%")
        expectEq(hudScale(visibleHeight: 982, setting: .auto), 0.8, "MBP 14\" (982pt) snaps to 80%")
        expectEq(hudScale(visibleHeight: 1345, setting: .auto), 1.0, "27-inch with the Dock shown still 100%")
        expectEq(hudScale(visibleHeight: 1100, setting: .auto), 0.9, "MBP 16\" class snaps to 90%")
        expectEq(hudScale(visibleHeight: 1050, setting: .auto), 0.8, "0.844 snaps down to 80%")
        expectEq(hudScale(visibleHeight: 2000, setting: .auto), 1.0, "never enlarges past 100%")
        expectEq(hudScale(visibleHeight: 600, setting: .auto), 0.8, "never shrinks below 80%")
        expectEq(hudScale(visibleHeight: nil, setting: .auto), 1.0, "no display known → 100%")
    }

    test("hudScale manual: a fixed setting beats the display height") {
        expectEq(hudScale(visibleHeight: 950, setting: .p100), 1.0)
        expectEq(hudScale(visibleHeight: 1400, setting: .p80), 0.8)
        expectEq(hudScale(visibleHeight: 1400, setting: .p90), 0.9)
        expectEq(hudScale(visibleHeight: nil, setting: .p90), 0.9)
        expectEq(hudScale(visibleHeight: 1400, setting: .p70), 0.7, "manual can go below auto's 80% floor")
        expectEq(hudScale(visibleHeight: 2000, setting: .p60), 0.6)
        expectEq(HUDScaleSetting(rawValue: "70"), .p70)
        expectEq(HUDScaleSetting(rawValue: "60"), .p60)
        expectEq(HUDScaleSetting.allCases.map(\.rawValue), ["auto", "100", "90", "80", "70", "60"], "menu order")
        expectEq(HUDScaleSetting(rawValue: "80"), .p80, "defaults raw values are the percentages")
        expectEq(HUDScaleSetting(rawValue: "auto"), .auto)
        expectNil(HUDScaleSetting(rawValue: "50"), "unknown raw value")
    }

    test("shortSessionId: the first UUID segment is the agent-view / `claude stop` id") {
        expectEq(shortSessionId("99678571-c5b8-4452-97c0-b7db4aac822b"), "99678571")
        expectEq(shortSessionId("nodashes"), "nodashes", "no dash — the whole string")
        expectEq(shortSessionId(""), "", "empty stays empty")
    }

    test("parseClaudeAgents: every kind's fields, ms epoch, and the unusable entry") {
        let es = parseClaudeAgents(claudeAgentsFixture)
        expectEq(es.count, 3, "the entry without a sessionId is dropped")

        let interactive = es[0]
        expectEq(interactive.sessionId, "847e22de-00b3-4c77-98fe-4e53cedebbc4")
        expectEq(interactive.shortId, "847e22de", "no `id` field — the UUID's first segment")
        expectEq(interactive.isBackground, false)
        expectEq(interactive.pid, 13852)
        expectEq(interactive.rawStatus, "idle")
        expectNil(interactive.rawState, "interactive sessions carry no job state")
        expectNil(interactive.aiTitle, "an interactive `name` is a session name, not a work title")
        expectEq(interactive.startedAt, Date(timeIntervalSince1970: 1783170439.690), "ms epoch → Date")

        let worker = es[1]
        expectEq(worker.shortId, "f0415bb1", "the `id` field wins")
        expectEq(worker.isBackground, true)
        expectEq(worker.pid, 37200, "a LIVE background worker does have a pid")
        expectEq(worker.rawStatus, "busy")
        expectEq(worker.rawState, "working")
        expectEq(worker.aiTitle, "sleep then reply", "a background `name` is the AI-generated title")
        expectEq(worker.cwd, "/x/throwaway")

        let record = es[2]
        expectEq(record.shortId, "1b6c4535")
        expectEq(record.isBackground, true)
        expectNil(record.pid, "a stopped background record has no process")
        expectNil(record.rawStatus)
        expectEq(record.rawState, "done")
    }

    test("statusFromClaudeAgent: state (job lifecycle) wins over status (process activity)") {
        func entry(status: String? = nil, state: String? = nil) -> ClaudeAgentEntry {
            ClaudeAgentEntry(sessionId: "s", shortId: "s", isBackground: true, pid: nil,
                             rawStatus: status, rawState: state, name: nil, cwd: "", startedAt: nil)
        }
        expectEq(statusFromClaudeAgent(entry(status: "busy")), "working", "interactive busy")
        expectEq(statusFromClaudeAgent(entry(status: "idle")), "idle", "interactive idle")
        expectEq(statusFromClaudeAgent(entry(state: "working")), "working", "measured background state")
        expectEq(statusFromClaudeAgent(entry(state: "done")), "idle",
                 "a finished job is simply not working — Shepherd has no separate done state")
        expectEq(statusFromClaudeAgent(entry(state: "running")), "working", "defensive: a plausible synonym")
        expectEq(statusFromClaudeAgent(entry(state: "failed")), "error")
        expectEq(statusFromClaudeAgent(entry(status: "idle", state: "done")), "idle",
                 "a worker that just finished its turn reports idle+done")
        expectEq(statusFromClaudeAgent(entry(status: "busy", state: "working")), "working")
        expectEq(statusFromClaudeAgent(entry(state: "quiesced")), "quiesced", "an unknown word passes through")
        expectEq(statusFromClaudeAgent(entry()), "unknown", "nothing to go on")
    }

    test("parseDaemonJobs: the control socket's live-worker list, empty strings normalised away") {
        let jobs = parseDaemonJobs(daemonListFixture)
        expectEq(jobs.count, 2, "the malformed third entry is dropped")

        let running = jobs[0]
        expectEq(running.short, "53d154ed")
        expectEq(running.sessionId, "53d154ed-ec6a-4435-aa31-8646f9681120")
        expectEq(running.state, "running")
        expectNil(running.detail, "the daemon writes \"\" for a field it has nothing for")
        expectNil(running.needs, "a running worker needs nothing")

        let blocked = jobs[1]
        expectEq(blocked.short, "7ef1f785")
        expectEq(blocked.state, "blocked")
        expectEq(blocked.detail, "marking UI clarification — awaiting direction")
        expectEq(blocked.needs, "confirm desired marking style (thicker ring, overlay marker, label) or provide direction")
        expectEq(blocked.name, "marking clarity improvement")
    }

    test("envFacts: a hook-less session's env supplies its home and its parent") {
        let env = ["ZELLIJ_SESSION_NAME": "implacable-cactus", "ZELLIJ_PANE_ID": "60",
                   "SHEPHERD_PARENT_SESSION_ID": "aaaa-bbbb", "PATH": "/usr/bin"]
        let interactive = envFacts(env, isBackground: false)
        expectEq(interactive.zellijSession, "implacable-cactus")
        expectEq(interactive.zellijPaneId, "60")
        expectEq(interactive.parentSessionId, "aaaa-bbbb")

        // A worker inherits the env of whatever pane ran `claude --bg`, so those zellij vars name the
        // SPAWNER's pane. Honouring them turned the card's click into a jump to that pane (2026-07-10).
        let worker = envFacts(env, isBackground: true)
        expectNil(worker.zellijSession, "a background worker has no terminal of its own")
        expectNil(worker.zellijPaneId, "nor a pane of its own")
        expectEq(worker.parentSessionId, "aaaa-bbbb", "but its parent id is still honest")

        expectEq(envFacts([:], isBackground: false), EnvFacts(), "no env, no facts — never a crash")
        expectEq(envFacts(["ZELLIJ_SESSION_NAME": ""], isBackground: false), EnvFacts(),
                 "an empty value is as good as absent")
    }

    test("claudeAgentRow: env facts make a hook-less session clickable and nestable") {
        let e = parseClaudeAgents(claudeAgentsFixture)[0]   // an interactive session
        let plain = claudeAgentRow(e, updatedAt: nil)
        expect(plain.backend == .other, "without env it is display-only")
        expect(!plain.sendable, "and nothing to send keystrokes to")

        let enriched = claudeAgentRow(e, updatedAt: nil,
                                      env: EnvFacts(zellijSession: "cactus", zellijPaneId: "7",
                                                    parentSessionId: "parent-1"))
        expect(enriched.backend == .zellij, "the env names its zellij home → the card can jump")
        expectEq(enriched.zellijPaneId, "7")
        expect(enriched.sendable, "and a pane id makes it sendable-to")
        expectEq(enriched.parentSessionId, "parent-1", "and it nests under its spawner")
    }

    test("envFacts: the terminal facts ride along, but never for a background worker") {
        let env = ["TERM_PROGRAM": "vscode", "__CFBundleIdentifier": "com.microsoft.VSCode"]
        let interactive = envFacts(env, isBackground: false)
        expectEq(interactive.termProgram, "vscode")
        expectEq(interactive.bundleId, "com.microsoft.VSCode")
        let worker = envFacts(env, isBackground: true)
        expectNil(worker.termProgram, "a worker's env is the daemon's, naming a terminal it isn't in")
        expectNil(worker.bundleId)
    }

    test("resolveBackend: TERM_PROGRAM decides, leaked zellij vars don't (measured 2026-07-11)") {
        expect(resolveBackend(zellijSession: nil, termProgram: "vscode") == .vscode,
               "a Dock-launched VSCode terminal is the clean case")
        expect(resolveBackend(zellijSession: "cactus", termProgram: "ghostty") == .zellij,
               "zellij passes the HOST terminal's TERM_PROGRAM through — ghostty means a real pane")
        expect(resolveBackend(zellijSession: nil, termProgram: nil) == .other,
               "neither fact → display-only, as before")
        // The ambiguous combination: a VSCode cold-started from a zellij pane leaks ZELLIJ_* into
        // its terminals. Ancestry breaks the tie; unknown ancestry prefers the case seen in the wild.
        expect(resolveBackend(zellijSession: "cactus", termProgram: "vscode", underZellij: false) == .vscode,
               "leaked zellij vars in a VSCode terminal must not route jumps at a stranger's pane")
        expect(resolveBackend(zellijSession: "cactus", termProgram: "vscode", underZellij: true) == .zellij,
               "zellij genuinely running inside a VSCode terminal is still a zellij row")
        expect(resolveBackend(zellijSession: "cactus", termProgram: "vscode", underZellij: nil) == .vscode,
               "no ancestry answer → the measured leak case wins")
    }

    test("resolveBackend: a Claude Code extension-panel session is vscode by entrypoint alone") {
        // Measured 2026-07-12: the extension panel spawns claude directly (no integrated terminal),
        // so TERM_PROGRAM stays whatever shell cold-started VS Code (ghostty) and leaked zellij vars
        // ride along — env alone classifies it as a stranger's zellij pane. The registry's
        // entrypoint ("claude-vscode") is the one clean fact, and it must win outright.
        expect(resolveBackend(zellijSession: "cactus", termProgram: "ghostty",
                              entrypoint: "claude-vscode") == .vscode,
               "leaked zellij + host-terminal TERM_PROGRAM must not route the panel session at a pane")
        expect(resolveBackend(zellijSession: nil, termProgram: nil, entrypoint: "claude-vscode") == .vscode,
               "a Dock-launched VS Code's panel session has no terminal facts at all")
        expect(resolveBackend(zellijSession: "cactus", termProgram: "ghostty", entrypoint: "cli") == .zellij,
               "a normal REPL in a pane keeps its zellij verdict")
    }

    test("envFacts: a Rex pane's block and server ride along, but never for a background worker") {
        // Measured 2026-12-20: a claude in a Rex pane carries these three (ps -wwEp).
        let env = ["REX_BLOCK": "block:01a28213-e96f-7480-a95e-82cc0c4171b1",
                   "REX_SERVER": "unix:///Users/me/Library/Application%20Support/rex/server.sock",
                   "TERM_PROGRAM": "rex"]
        let interactive = envFacts(env, isBackground: false)
        expectEq(interactive.rexBlock, "block:01a28213-e96f-7480-a95e-82cc0c4171b1")
        expectEq(interactive.rexServer, "unix:///Users/me/Library/Application%20Support/rex/server.sock")
        expectEq(interactive.termProgram, "rex")
        let worker = envFacts(env, isBackground: true)
        expectNil(worker.rexBlock, "a worker carries the daemon's env — the spawner's pane, not its own")
        expectNil(worker.rexServer)
        expectNil(envFacts(["REX_BLOCK": ""], isBackground: false).rexBlock, "empty is absent")
    }

    test("resolveBackend: a live Rex block is a rex row; leaks and nesting resolve like zellij's") {
        expect(resolveBackend(zellijSession: nil, termProgram: "rex", rexBlockLive: true) == .rex,
               "a claude in a live Rex pane")
        expect(resolveBackend(zellijSession: nil, termProgram: "rex", rexBlockLive: false) == .other,
               "a block the server no longer lists (or rex unavailable) is not a home to jump to")
        // zellij running inside a Rex pane: the pane's claude carries both sets of vars.
        expect(resolveBackend(zellijSession: "cactus", termProgram: "rex", underZellij: true,
                              rexBlockLive: true) == .zellij,
               "zellij inside a Rex pane — the nearer multiplexer (zellij) owns the session")
        expect(resolveBackend(zellijSession: "cactus", termProgram: "rex", underZellij: nil,
                              rexBlockLive: true) == .zellij,
               "unknown ancestry keeps the pre-Rex zellij verdict")
        expect(resolveBackend(zellijSession: "cactus", termProgram: "rex", underZellij: false,
                              rexBlockLive: true) == .rex,
               "a Rex cold-started from a zellij pane leaks ZELLIJ_* — not a zellij descendant → rex")
        expect(resolveBackend(zellijSession: "cactus", termProgram: "rex", underZellij: false,
                              rexBlockLive: false) == .zellij,
               "without a live block the zellij vars are all there is")
        // A VS Code cold-started from a Rex pane inherits REX_BLOCK — TERM_PROGRAM=vscode wins.
        expect(resolveBackend(zellijSession: nil, termProgram: "vscode", rexBlockLive: true) == .vscode,
               "a leaked REX_BLOCK must not route a VS Code terminal's session at a Rex pane")
        // REX_BLOCK is inherited by anything started in a Rex pane while that pane stays live, so
        // only TERM_PROGRAM=rex (set on every claude directly in a Rex pane, measured 2026-12-20)
        // proves the session IS the pane — otherwise `rex send -b` types into a stranger.
        expect(resolveBackend(zellijSession: nil, termProgram: "tmux", rexBlockLive: true) == .other,
               "tmux started inside a Rex pane — the block is live but belongs to the tmux client")
        expect(resolveBackend(zellijSession: nil, termProgram: "ghostty", rexBlockLive: true) == .other,
               "a terminal app launched from a Rex pane is that terminal's session, not the pane's")
        expect(resolveBackend(zellijSession: nil, termProgram: nil, rexBlockLive: true) == .other,
               "no TERM_PROGRAM → no proof the session lives in the pane")
        expect(resolveBackend(zellijSession: "cactus", termProgram: "ghostty", underZellij: false,
                              rexBlockLive: true) == .zellij,
               "leaked zellij vars only lose to a live block when TERM_PROGRAM says rex")
        expect(resolveBackend(zellijSession: nil, termProgram: "rex", entrypoint: "claude-vscode",
                              rexBlockLive: true) == .vscode,
               "the extension-panel entrypoint still outranks every env fact")
    }

    test("claudeAgentRow: a Rex session is a jumpable, sendable card carrying its pane") {
        let e = parseClaudeAgents(claudeAgentsFixture)[0]   // an interactive session
        let env = EnvFacts(termProgram: "rex", rexBlock: "block:b1", rexServer: "unix:///tmp/rex.sock")
        let row = claudeAgentRow(e, updatedAt: nil, env: env, rexBlocks: ["block:b1": "window:w1"])
        expect(row.backend == .rex, "a live block → a rex row")
        expectEq(row.rexPane, RexPane(server: "unix:///tmp/rex.sock", blockId: "block:b1", windowId: "window:w1"))
        expect(row.sendable, "rex send targets the block directly — any layout, no focus needed")
        expect(row.replyable, "so the reply popover can answer through the pane")
        expectEq(row.runtime, "Rex")
        let dead = claudeAgentRow(e, updatedAt: nil, env: env, rexBlocks: [:])
        expect(dead.backend == .other, "a block the server doesn't list is not live")
        expectNil(dead.rexPane, "and keeps no pane to target")
        expect(!dead.sendable, "nothing to send to")
        let leaked = claudeAgentRow(e, updatedAt: nil,
                                    env: EnvFacts(termProgram: "vscode", bundleId: "com.microsoft.VSCode",
                                                  rexBlock: "block:b1"),
                                    rexBlocks: ["block:b1": "window:w1"])
        expect(leaked.backend == .vscode, "a VS Code terminal with a leaked REX_BLOCK stays vscode")
        expectNil(leaked.rexPane, "and drops the leaked pane with the verdict")
    }

    test("zellijDescendant: the ancestor walk tells a pane's claude from a VSCode terminal's") {
        // pid 1 launchd; 10 zellij server; 11 fish (pane); 12 claude-in-pane;
        // 20 Electron (VSCode); 21 Code Helper; 22 zsh; 23 claude-in-vscode.
        let table: [Int32: (ppid: Int32, comm: String)] = [
            10: (1, "/opt/homebrew/bin/zellij"), 11: (10, "/opt/homebrew/bin/fish"), 12: (11, "claude"),
            20: (1, "/Applications/Visual Studio Code.app/Contents/MacOS/Electron"),
            21: (20, "/Applications/Visual Studio Code.app/Contents/Frameworks/Code Helper.app/Contents/MacOS/Code Helper"),
            22: (21, "/bin/zsh"), 23: (22, "claude"),
        ]
        expect(zellijDescendant(pid: 12, table: table), "a pane's claude reaches the zellij server")
        expect(!zellijDescendant(pid: 23, table: table), "a VSCode terminal's claude never sees zellij")
        expect(!zellijDescendant(pid: 999, table: table), "an unknown pid is simply not a descendant")
        var cyclic = table
        cyclic[30] = (31, "claude"); cyclic[31] = (30, "/bin/zsh")
        expect(!zellijDescendant(pid: 30, table: cyclic), "a cyclic snapshot terminates instead of spinning")
    }

    test("claudeAgentRow: a VSCode session becomes a jumpable card that keeps no leaked pane") {
        let e = parseClaudeAgents(claudeAgentsFixture)[0]   // an interactive session
        let row = claudeAgentRow(e, updatedAt: nil,
                                 env: EnvFacts(zellijSession: "cactus", zellijPaneId: "89",
                                               termProgram: "vscode",
                                               bundleId: "com.microsoft.VSCode"),
                                 underZellij: false)
        expect(row.backend == .vscode, "TERM_PROGRAM=vscode with no zellij ancestry → a VSCode row")
        expectEq(row.editorBundleId, "com.microsoft.VSCode", "the `open -b` target rides on the row")
        expectNil(row.zellijSession, "the leaked zellij session is dropped with the verdict")
        expectNil(row.zellijPaneId, "as is the pane — sendable must not target a stranger's pane")
        expect(!row.sendable, "no key injection exists for a VSCode terminal")
        expect(!row.replyable, "no reply UI either — the card click lands focus in the editor, answer there")
        expectEq(row.runtime, "VS Code", "the runtime chip reads the editor name off the row's stored facts")
    }

    test("claudeAgentRow: an extension-panel session (measured 2026-07-12) jumps to its editor, not a pane") {
        let e = parseClaudeAgents(claudeAgentsFixture)[0]   // an interactive session
        let row = claudeAgentRow(e, updatedAt: nil,
                                 env: EnvFacts(zellijSession: "implacable-cactus", zellijPaneId: "18",
                                               termProgram: "ghostty",
                                               bundleId: "com.microsoft.VSCode"),
                                 entrypoint: "claude-vscode")
        expect(row.backend == .vscode, "the registry entrypoint outranks every leaked env fact")
        expectEq(row.editorBundleId, "com.microsoft.VSCode")
        expectNil(row.zellijSession, "the cold-start pane's leaked session is dropped")
        expectNil(row.zellijPaneId)
        expect(!row.sendable && !row.replyable, "no key route into the panel either")
        expectEq(row.runtime, "VS Code")
    }

    test("editorDisplayName: known forks get their name, everything else reads VS Code") {
        expectEq(editorDisplayName("com.microsoft.VSCode"), "VS Code")
        expectEq(editorDisplayName("com.todesktop.230313mzl4w4u92"), "Cursor")
        expectEq(editorDisplayName("com.exafunction.windsurf"), "Windsurf")
        expectEq(editorDisplayName(nil), "VS Code", "a missing bundle id still names the default jump target")
    }

    test("terminalDisplayName: TERM_PROGRAM values read as app names, unknown ones pass through") {
        expectEq(terminalDisplayName("ghostty"), "Ghostty")
        expectEq(terminalDisplayName("iTerm.app"), "iTerm")
        expectEq(terminalDisplayName("Apple_Terminal"), "Terminal")
        expectEq(terminalDisplayName("WezTerm"), "WezTerm")
        expectEq(terminalDisplayName("tmux"), "tmux")
        expectEq(terminalDisplayName("SomeFutureTerm"), "SomeFutureTerm",
                 "a terminal we never met still names itself instead of vanishing")
        expectNil(terminalDisplayName(nil), "no TERM_PROGRAM → no name to show")
    }

    test("nonDefaultConfigDir: only a config dir that isn't the default counts") {
        expectEq(nonDefaultConfigDir("/Users/me/.claude-work", home: "/Users/me"), "/Users/me/.claude-work")
        expectNil(nonDefaultConfigDir("/Users/me/.claude", home: "/Users/me"),
                  "the default dir is already read by every other source")
        expectNil(nonDefaultConfigDir("/Users/me/.claude/", home: "/Users/me"),
                  "standardized first, so a trailing slash is still the default")
        expectNil(nonDefaultConfigDir(nil, home: "/Users/me"))
        expectNil(nonDefaultConfigDir("", home: "/Users/me"))
    }

    test("envFacts: CLAUDE_CONFIG_DIR is read from the session's own env") {
        // The authority on which config dir a session belongs to: two config dirs can SHARE a
        // sessions directory (a symlink — seen live 2026-08-23), so the registry file's location
        // can't answer this, and transcripts resolve to the wrong tree when it's used.
        let env = ["CLAUDE_CONFIG_DIR": "/Users/me/.claude-work", "ZELLIJ_SESSION_NAME": "s"]
        expectEq(envFacts(env, isBackground: false).configDir, "/Users/me/.claude-work")
        expectEq(envFacts(env, isBackground: true).configDir, "/Users/me/.claude-work",
                 "kept for background workers: the cc-daemon is per config dir, unlike the terminal facts")
        expectNil(envFacts(["ZELLIJ_SESSION_NAME": "s"], isBackground: false).configDir,
                  "a session with no CLAUDE_CONFIG_DIR is in the default dir")
    }

    test("configDirLabel: a config dir's card text is its name minus the .claude- prefix") {
        expectEq(configDirLabel("/Users/me/.claude-omeroid"), "omeroid",
                 "the common convention: ~/.claude-<account>")
        expectEq(configDirLabel("/Users/me/.claude.work"), "work", "the dotted variant too")
        expectEq(configDirLabel("/Users/me/.claude-work/"), "work",
                 "a trailing slash is not part of the name")
        expectEq(configDirLabel("/opt/claude-profiles/acme"), "acme",
                 "a dir that doesn't follow the convention keeps its own name")
        expectEq(configDirLabel("/Users/me/.claude-"), ".claude-",
                 "the bare prefix stays whole — stripping it would leave an empty chip")
        expectEq(configDirLabel("/Users/me/.claude"), ".claude",
                 "the default dir never reaches the chip (configDirsFromPS drops it), but the "
                 + "function is total: it names it rather than returning nothing")
        expectEq(configDirLabel("/tmp/shepherd-test-config"), "shepherd-te…",
                 "a long name is cut with an ellipsis — instrument() labels don't compress, so an "
                 + "uncut one is clipped mid-word at the card edge (2026-08-23 capture)")
        expectEq(configDirLabel("/Users/me/.claude-averylongaccountname").count, 12,
                 "the cut applies after the prefix is stripped, so the chip has a hard width bound")
    }

    test("runtimeLabel: names what a session runs on — multiplexer, editor, terminal, or headless") {
        func label(backend: Backend = .other, term: String? = nil, editor: String? = nil,
                   entrypoint: String? = "cli", bg: Bool = false, sub: Bool = false) -> String? {
            runtimeLabel(backend: backend, termProgram: term, editorBundleId: editor,
                         entrypoint: entrypoint, isBackground: bg, isSubagent: sub)
        }
        expectEq(label(backend: .zellij, term: "ghostty"), "zellij",
                 "the multiplexer is the home, not the host terminal it passes through")
        expectEq(label(backend: .vscode, term: "vscode", editor: "com.microsoft.VSCode"), "VS Code")
        expectEq(label(backend: .rex, term: "rex"), "Rex")
        expectEq(label(term: "rex"), "Rex", "a Rex pane whose block isn't live still names its terminal")
        expectEq(label(backend: .vscode, term: "vscode", editor: "com.todesktop.230313mzl4w4u92"), "Cursor")
        expectEq(label(term: "ghostty"), "Ghostty", "a bare terminal names the terminal app")
        expectNil(label(), "no fact at all → no chip, not a guess")
        expectEq(label(term: "ghostty", entrypoint: "sdk-cli"), "claude -p",
                 "headless mode outranks the terminal it was typed into (registry entrypoint, measured 2026-07-11)")
        expectEq(label(entrypoint: "future-mode"), "future-mode",
                 "an entrypoint we never met surfaces verbatim instead of vanishing")
        expectEq(label(backend: .vscode, editor: "com.microsoft.VSCode", entrypoint: "claude-vscode"), "VS Code",
                 "an extension-panel session names its editor, not the raw entrypoint word")
        expectEq(label(term: "ghostty", entrypoint: nil), "Ghostty",
                 "the terminal fact is env-sourced — a missing registry entry must not hide it")
        expectEq(label(term: "ghostty", entrypoint: ""), "Ghostty",
                 "an empty entrypoint must not render a blank chip — fall through to the terminal")
        expectNil(label(backend: .zellij, bg: true), "a worker's BG chip already says where it runs")
        expectNil(label(backend: .zellij, sub: true), "a subagent runs inside its parent's process")
    }

    test("statusFromDaemon: a non-empty needs means blocked even when state says running") {
        func job(state: String, needs: String?) -> DaemonJob {
            DaemonJob(short: "s", sessionId: "s", state: state, detail: nil, needs: needs, name: nil)
        }
        expectEq(statusFromDaemon(job(state: "running", needs: "answer: A or B?")), "blocked",
                 "a waiting worker can report state=running with only needs set (measured 2026-07-11)")
        expectEq(statusFromDaemon(job(state: "blocked", needs: "answer: A or B?")), "blocked")
        expectEq(statusFromDaemon(job(state: "done", needs: nil)), "idle")
        expectEq(statusFromDaemon(job(state: "queued", needs: nil)), "working",
                 "other lifecycle words are unaffected — only running's ambiguity is special-cased")
    }

    test("statusFromDaemon: running with no needs is a lifecycle word, not a turn-state one (measured 2026-09-30)") {
        func job(state: String, needs: String?) -> DaemonJob {
            DaemonJob(short: "s", sessionId: "s", state: state, detail: nil, needs: needs, name: nil)
        }
        // A conversation moved to background with `/bg` (daemon list `source: "slash"`) sat at
        // state "running", needs empty, for 31 hours after its last turn ended — the daemon just
        // means "the process is still up", the same as it would while a turn IS running. With
        // nothing to distinguish the two, statusFromDaemon abstains instead of guessing "working".
        expectEq(statusFromDaemon(job(state: "running", needs: nil)), "unknown",
                 "running alone is not evidence of a turn in flight — defer to the registry/CLI")
        expectEq(statusFromDaemon(job(state: "running", needs: "")), "unknown",
                 "empty needs is not blocked, and running alone is still not working either")
    }

    test("liveBlocked: a real-time source vetoes the transcript's blocked→idle recovery") {
        let blockedJob = parseDaemonJobs(daemonListFixture)[1]
        let runningJob = parseDaemonJobs(daemonListFixture)[0]
        func reg(_ status: String) -> SessionRegistryEntry {
            SessionRegistryEntry(pid: 1, sessionId: "s", cwd: "/", kind: "background", name: nil,
                                 status: status, waitingFor: nil, startedAt: nil, updatedAt: nil)
        }
        expect(liveBlocked(job: blockedJob, registry: nil), "the daemon watches its worker directly")
        expect(liveBlocked(job: nil, registry: reg("waiting")), "a process writes `waiting` the moment it prompts")
        expect(!liveBlocked(job: runningJob, registry: reg("busy")), "neither source sees a prompt")
        expect(!liveBlocked(job: nil, registry: nil), "a finished record has no live source — the transcript decides")
    }

    test("mergedStatus: the first live source with an opinion decides") {
        expectEq(mergedStatus(live: ["blocked", "idle"]), "blocked", "the daemon outranks the registry")
        expectEq(mergedStatus(live: ["unknown", "idle"]), "idle", "a source with no opinion is skipped")
        expectEq(mergedStatus(live: ["", "unknown", "working"]), "working", "so is an empty verdict")
        expectEq(mergedStatus(live: []), "unknown", "nothing to go on")
    }

    test("mergedStatus+statusFromDaemon: a /bg-moved worker stuck at running defers to the registry, "
         + "not the CLI's stale blocked (measured 2026-09-30)") {
        // Real values observed on a worker /bg'd 31 hours earlier, with no turn run since: the daemon
        // still says state "running" (source "slash") with no needs, `claude agents` calls it status
        // idle / state "blocked" (its own "nothing queued, waiting for the next instruction"
        // heuristic — not a live AskUserQuestion), and only the session's own registry file has the
        // real answer: idle. This mirrors AgentFetch.swift's actual merge order (daemon, registry, CLI).
        let job = DaemonJob(short: "b13e0661", sessionId: "s", state: "running", detail: "",
                            needs: nil, name: "マージお願いします")
        let idleReg = SessionRegistryEntry(pid: 1, sessionId: "s", cwd: "/x", kind: "background",
                                           name: nil, status: "idle", waitingFor: nil,
                                           startedAt: nil, updatedAt: nil)
        let cliEntry = ClaudeAgentEntry(sessionId: "s", shortId: "s", isBackground: true, pid: 1,
                                        rawStatus: "idle", rawState: "blocked", name: nil, cwd: "/x",
                                        startedAt: nil)
        expectEq(mergedStatus(live: [statusFromDaemon(job), statusFromRegistry(idleReg),
                                     statusFromClaudeAgent(cliEntry)]),
                 "idle", "the daemon abstains on running; the registry's idle wins over the CLI's stale blocked")

        // A genuinely blocked worker (needs set) must still win outright over everything — the veto
        // and the abstention are two different mechanisms, and only `needs` decides the former.
        let blockedJob = DaemonJob(short: "b", sessionId: "s", state: "running", detail: nil,
                                   needs: "confirm X or Y?", name: nil)
        expectEq(mergedStatus(live: [statusFromDaemon(blockedJob), statusFromRegistry(idleReg),
                                     statusFromClaudeAgent(cliEntry)]),
                 "blocked", "a real open prompt still outranks everything, running or not")

        // A worker whose turn really is in flight (registry busy) stays working — the fix only
        // changes the no-signal case, not a live one.
        let busyReg = SessionRegistryEntry(pid: 1, sessionId: "s", cwd: "/x", kind: "background",
                                           name: nil, status: "busy", waitingFor: nil,
                                           startedAt: nil, updatedAt: nil)
        expectEq(mergedStatus(live: [statusFromDaemon(job), statusFromRegistry(busyReg),
                                     statusFromClaudeAgent(cliEntry)]),
                 "working", "the registry's busy is a real turn-state opinion and wins")
    }

    test("cliStatusAfterDaemonAbstains: a daemon-abstained row with no registry opinion never lands "
         + "on the CLI's stale blocked (measured 2026-09-30)") {
        // `claude agents`'s "blocked" for a background record measures, in practice, as "turn over,
        // no live prompt, waiting for the next instruction" — not a real open AskUserQuestion. A real
        // block is already covered by the daemon's `needs` and the registry's `waiting`, so once both
        // of THOSE have abstained too, a bare CLI "blocked" is swapped for idle rather than parking a
        // false "response needed" card that blockedResolved can never clear (its transcript check
        // finds nothing pending to resolve — see blockedResolved in buildRow).
        expectEq(cliStatusAfterDaemonAbstains(hasJob: true, daemonStatus: "unknown",
                                              registryStatus: "unknown", cliStatus: "blocked"),
                 "idle", "no registry entry yet (or one Shepherd couldn't classify) + a daemon that "
                 + "abstained on a bare running: the CLI's blocked is stale, not a real prompt")
        expectEq(cliStatusAfterDaemonAbstains(hasJob: true, daemonStatus: "blocked",
                                              registryStatus: "unknown", cliStatus: "blocked"),
                 "blocked", "the daemon's own needs-driven blocked is untouched — only a bare "
                 + "abstention (daemonStatus \"unknown\") triggers the swap")
        expectEq(cliStatusAfterDaemonAbstains(hasJob: true, daemonStatus: "unknown",
                                              registryStatus: "idle", cliStatus: "blocked"),
                 "blocked", "a live registry opinion means mergedStatus would never reach the CLI "
                 + "anyway — nothing to swap, and this must not touch a CLI value mergedStatus ignores")
        expectEq(cliStatusAfterDaemonAbstains(hasJob: false, daemonStatus: "unknown",
                                              registryStatus: "unknown", cliStatus: "blocked"),
                 "blocked", "no daemon job at all (an interactive or VSCode-panel row) is a different "
                 + "case — existing transcript-based blocked handling owns that, leave the CLI alone")
        expectEq(cliStatusAfterDaemonAbstains(hasJob: true, daemonStatus: "unknown",
                                              registryStatus: "unknown", cliStatus: "working"),
                 "working", "only a bare CLI blocked is swapped — every other CLI word passes through")
    }

    test("mergedStatus: composed with cliStatusAfterDaemonAbstains, a /bg-moved worker with no "
         + "registry entry ends idle, not the CLI's stale blocked (measured 2026-09-30)") {
        // The exact shape AgentFetch.swift's buildRow now composes: registry missing or unreadable
        // (reg == nil, e.g. read before the file existed) collapses to "unknown" the same as an
        // unclassifiable one, so both paths are covered by this one scenario.
        let daemonStatus = statusFromDaemon(DaemonJob(short: "b13e0661", sessionId: "s",
                                                       state: "running", detail: "", needs: nil,
                                                       name: "マージお願いします"))
        let cliEntry = ClaudeAgentEntry(sessionId: "s", shortId: "s", isBackground: true, pid: 1,
                                        rawStatus: "idle", rawState: "blocked", name: nil, cwd: "/x",
                                        startedAt: nil)
        let cliStatus = cliStatusAfterDaemonAbstains(hasJob: true, daemonStatus: daemonStatus,
                                                     registryStatus: "unknown",
                                                     cliStatus: statusFromClaudeAgent(cliEntry))
        expectEq(mergedStatus(live: [daemonStatus, "unknown", cliStatus]), "idle")

        // A genuinely blocked worker (needs set) still wins outright, registry or not.
        let blockedDaemonStatus = statusFromDaemon(DaemonJob(short: "b", sessionId: "s",
                                                              state: "running", detail: nil,
                                                              needs: "confirm X or Y?", name: nil))
        let cliStatus2 = cliStatusAfterDaemonAbstains(hasJob: true, daemonStatus: blockedDaemonStatus,
                                                       registryStatus: "unknown", cliStatus: "blocked")
        expectEq(mergedStatus(live: [blockedDaemonStatus, "unknown", cliStatus2]), "blocked")
    }

    test("statusFromDaemon: \"adopted\" (a restarted supervisor's word for a surviving worker) is a "
         + "lifecycle value too (measured 2026-09-30 21:43)") {
        // After cc-daemon restarts, a worker it re-attaches to reports state "adopted" with detail
        // "adopted from previous supervisor" and no needs — same shape as the "running" landmine
        // (2026-09-30, earlier the same day): a word about the process's lifecycle, not about
        // whether a turn is in flight.
        func job(state: String, needs: String?) -> DaemonJob {
            DaemonJob(short: "b13e0661", sessionId: "s", state: state,
                     detail: "adopted from previous supervisor", needs: needs, name: nil)
        }
        expectEq(statusFromDaemon(job(state: "adopted", needs: nil)), "unknown",
                 "adopted just means the worker survived a supervisor restart, not that a turn is "
                 + "running — defer to the registry/CLI, same as running")
        expectEq(statusFromDaemon(job(state: "adopted", needs: "confirm X or Y?")), "blocked",
                 "needs still wins outright, adopted or not")
    }

    test("mergedStatus: an adopted worker with a real registry idle lands idle, not the CLI's stale "
         + "blocked (measured 2026-09-30 21:43)") {
        // Real values observed right after a cc-daemon restart: daemon state "adopted" / needs nil,
        // registry idle, CLI status idle / state blocked (its own finished-background heuristic).
        let job = DaemonJob(short: "b13e0661", sessionId: "s", state: "adopted",
                            detail: "adopted from previous supervisor", needs: nil,
                            name: "マージお願いします")
        let idleReg = SessionRegistryEntry(pid: 1, sessionId: "s", cwd: "/x", kind: "background",
                                           name: nil, status: "idle", waitingFor: nil,
                                           startedAt: nil, updatedAt: nil)
        let cliEntry = ClaudeAgentEntry(sessionId: "s", shortId: "s", isBackground: true, pid: 1,
                                        rawStatus: "idle", rawState: "blocked", name: nil, cwd: "/x",
                                        startedAt: nil)
        expectEq(mergedStatus(live: [statusFromDaemon(job), statusFromRegistry(idleReg),
                                     statusFromClaudeAgent(cliEntry)]),
                 "idle", "the daemon abstains on adopted; the registry's idle wins")

        // And when the registry itself has nothing to say (missing / unreadable): adopted's
        // abstention is indistinguishable from running's to cliStatusAfterDaemonAbstains — it only
        // checks daemonStatus == "unknown", so no separate wiring was needed for the new word.
        let daemonStatus = statusFromDaemon(job)
        let cliStatus = cliStatusAfterDaemonAbstains(hasJob: true, daemonStatus: daemonStatus,
                                                     registryStatus: "unknown",
                                                     cliStatus: statusFromClaudeAgent(cliEntry))
        expectEq(mergedStatus(live: [daemonStatus, "unknown", cliStatus]), "idle")
    }

    test("claudeAgentRow: an adopted worker's supervisor detail doesn't overwrite the AI title "
         + "(measured 2026-09-30 21:43)") {
        let e = parseClaudeAgents(claudeAgentsFixture)[1]   // background, has an AI title
        let adopted = DaemonJob(short: "s", sessionId: e.sessionId, state: "adopted",
                                detail: "adopted from previous supervisor", needs: nil, name: nil)
        let row = claudeAgentRow(e, updatedAt: nil, daemon: adopted)
        expectEq(row.activity, "sleep then reply",
                 "the AI title wins; the supervisor message never becomes the activity/title line")
        let working = DaemonJob(short: "s", sessionId: e.sessionId, state: "running",
                                detail: "writing tests", needs: nil, name: nil)
        expectEq(claudeAgentRow(e, updatedAt: nil, daemon: working).activity, "writing tests",
                 "a real detail still leads the activity line")
    }

    test("statusFromAgentState: the socket's vocabulary joins the CLI's") {
        expectEq(statusFromAgentState("running"), "working",
                 "the generic 'running is active' mapping — still what the CLI means by it; the "
                 + "daemon's own running is special-cased upstream in statusFromDaemon, where it's a "
                 + "lifecycle word rather than a turn-state one")
        expectEq(statusFromAgentState("queued"), "working", "dispatched, not started — still 'going'")
        expectEq(statusFromAgentState("blocked"), "blocked", "passes through to the blocked lane")
        expectEq(statusFromAgentState("done"), "idle", "no unread concept: a finished agent is idle")
        expectEq(statusFromAgentState(""), "unknown")
    }

    test("statusFromAgentState: the rest of the 2.1.285 lifecycle vocabulary (2026-09-30)") {
        // Transitional ["starting","resuming","adopted","crashed"], terminal ["done","failed","stopped"].
        expectEq(statusFromAgentState("starting"), "unknown",
                 "no turn has begun — abstain, so the registry's busy (if any) decides")
        expectEq(statusFromAgentState("resuming"), "unknown", "same: a lifecycle transition, not a turn")
        expectEq(statusFromAgentState("crashed"), "error", "the worker died — needs a look")
        expectEq(statusFromAgentState("stopped"), "idle", "terminal, like done")
        expectEq(statusFromAgentState("someFutureWord"), "someFutureWord",
                 "unknown words still pass through so they show up as themselves")
        func job(_ state: String) -> DaemonJob {
            DaemonJob(short: "s", sessionId: "s", state: state, detail: nil, needs: nil, name: nil)
        }
        expectEq(statusFromDaemon(job("starting")), "unknown", "the daemon path abstains too")
        expectEq(mergedStatus(live: [statusFromDaemon(job("resuming")), "working"]), "working",
                 "an abstaining daemon no longer hides the registry's answer")
        expectEq(statusFromDaemon(job("crashed")), "error")
        expectEq(statusFromDaemon(job("stopped")), "idle")
    }

    test("liveStatus: claudeAgentRow composes the status exactly as buildRow does (2026-09-30)") {
        // buildRow (AgentFetch) and claudeAgentRow used to assemble daemon → registry → CLI
        // differently: daemon running + CLI blocked came out blocked here and idle in production.
        // Both now go through liveStatus; this pins the row builder to it across the matrix.
        let e = parseClaudeAgents(claudeAgentsFixture)[1]   // background worker
        let blockedCli = ClaudeAgentEntry(sessionId: e.sessionId, shortId: e.shortId, isBackground: true,
                                          pid: 1, rawStatus: "idle", rawState: "blocked", name: nil,
                                          cwd: "/x", startedAt: nil)
        let running = DaemonJob(short: "s", sessionId: e.sessionId, state: "running", detail: nil,
                                needs: nil, name: nil)
        expectEq(claudeAgentRow(blockedCli, updatedAt: nil, daemon: running).status, "idle",
                 "daemon abstains + no registry + CLI's stale blocked → idle, same as production")
        let jobs: [DaemonJob?] = [nil, running] + parseDaemonJobs(daemonListFixture).map { Optional($0) }
        for cli in [e, blockedCli] + parseClaudeAgents(claudeAgentsFixture) {
            for j in jobs {
                expectEq(claudeAgentRow(cli, updatedAt: nil, daemon: j).status,
                         liveStatus(daemon: j, registry: nil, cli: cli),
                         "row builder and liveStatus agree (\(cli.rawState ?? "-") / \(j?.state ?? "no job"))")
            }
        }
        let idleReg = SessionRegistryEntry(pid: 1, sessionId: "s", cwd: "/x", kind: "background",
                                           name: nil, status: "idle", waitingFor: nil,
                                           startedAt: nil, updatedAt: nil)
        expectEq(liveStatus(daemon: running, registry: idleReg, cli: blockedCli), "idle",
                 "a registry opinion outranks the CLI")
    }

    test("liveStatus: a background record with no process is idle, whatever the CLI says (2026-12-23)") {
        // Measured: after a reboot `claude agents --json --all` listed a finished background record
        // with no pid at state "blocked" (no daemon job, no registry file). Nobody can answer a
        // process that no longer exists, so the record must not show as response-needed (or working).
        func record(_ state: String?, status: String? = nil, pid: Int32? = nil) -> ClaudeAgentEntry {
            ClaudeAgentEntry(sessionId: "f35b0b7a-0000-0000-0000-000000000000", shortId: "f35b0b7a",
                             isBackground: true, pid: pid, rawStatus: status, rawState: state,
                             name: "n", cwd: "/x", startedAt: nil)
        }
        for state in ["blocked", "working", "running", "busy", "queued", "starting"] {
            expectEq(liveStatus(daemon: nil, registry: nil, cli: record(state)), "idle",
                     "pid-less record at \(state) → idle")
            expectEq(claudeAgentRow(record(state), updatedAt: nil).status, "idle",
                     "row builder agrees for \(state)")
        }
        expectEq(liveStatus(daemon: nil, registry: nil, cli: record(nil, status: "busy")), "idle")
        expectEq(liveStatus(daemon: nil, registry: nil, cli: record("failed")), "error",
                 "a failed record keeps its error")
        // The idle verdict also keeps the transcript fallback from re-marking it blocked.
        expectEq(statusAfterTranscriptFallback(liveStatus(daemon: nil, registry: nil, cli: record("blocked")),
                                               hasJob: false, pending: { true }, turnActive: { true }), "idle")
        // Unchanged: a live worker (pid, or a daemon job) and an interactive session.
        expectEq(liveStatus(daemon: nil, registry: nil, cli: record("working", pid: 7)), "working")
        let blockedJob = DaemonJob(short: "f35b0b7a", sessionId: "f35b0b7a-0000-0000-0000-000000000000",
                                   state: "running", detail: nil, needs: "pick one", name: nil)
        expectEq(liveStatus(daemon: blockedJob, registry: nil, cli: record("blocked")), "blocked",
                 "a daemon job means the worker is alive — its needs still block")
        let interactive = ClaudeAgentEntry(sessionId: "s", shortId: "s", isBackground: false, pid: nil,
                                           rawStatus: "busy", rawState: nil, name: nil, cwd: "/x", startedAt: nil)
        expectEq(liveStatus(daemon: nil, registry: nil, cli: interactive), "working")
    }

    test("statusAfterTranscriptFallback: the transcript speaks only for job-less rows (2026-09-30)") {
        // A background worker flushes its assistant lines when the turn completes, so its
        // transcript tail lags a turn behind: a mid-turn worker would read as idle and grow the
        // parked chip + stop menu. Same reason blocked is never read from it. A daemon row every
        // live source abstained on stays "unknown" — more honest than a false idle.
        var probed = false
        expectEq(statusAfterTranscriptFallback("unknown", hasJob: true,
                                               pending: { probed = true; return true },
                                               turnActive: { probed = true; return false }), "unknown",
                 "daemon row: neither blocked nor working/idle comes from its lagging transcript")
        expect(!probed, "and the transcript isn't read at all for a daemon row")
        expectEq(statusAfterTranscriptFallback("unknown", hasJob: false, pending: { false },
                                               turnActive: { nil }), "unknown", "no transcript → still unknown")
        expectEq(statusAfterTranscriptFallback("unknown", hasJob: false, pending: { true },
                                               turnActive: { false }), "blocked",
                 "a job-less (VS Code panel) row keeps its transcript-based blocked")
        expectEq(statusAfterTranscriptFallback("unknown", hasJob: false, pending: { false },
                                               turnActive: { true }), "working")
        expectEq(statusAfterTranscriptFallback("unknown", hasJob: false, pending: { false },
                                               turnActive: { false }), "idle")
        var touched = false
        expectEq(statusAfterTranscriptFallback("idle", hasJob: false,
                                               pending: { touched = true; return true },
                                               turnActive: { touched = true; return true }), "idle",
                 "a status a live source gave is never overridden")
        expect(!touched, "and the transcript isn't even read")
    }

    test("claudeAgentRow: the daemon's state wins over the CLI's, which was measured stale") {
        // Measured 2026-07-09 on a live worker: the socket said blocked (correct — it was waiting on
        // the user) while `claude agents --json` still said working. The socket sees the worker
        // directly; the CLI's answer is up to 5s old and, here, simply wrong.
        let e = parseClaudeAgents(claudeAgentsFixture)[1]   // background, CLI state = "working"
        let blockedJob = parseDaemonJobs(daemonListFixture)[1]

        expectEq(claudeAgentRow(e, updatedAt: nil).status, "working", "no daemon: the CLI is all we have")
        expectEq(claudeAgentRow(e, updatedAt: nil, daemon: blockedJob).status, "blocked",
                 "the socket sees the worker directly and outranks the CLI")

        // "running" is different: it's a lifecycle word, not a turn-state one (statusFromDaemon), so
        // a daemon reporting it abstains and the CLI's own opinion decides instead. Here that opinion
        // happens to also be "working" — see the dedicated abstention test below for the case where
        // it isn't.
        let runningJob = parseDaemonJobs(daemonListFixture)[0]
        expectEq(claudeAgentRow(e, updatedAt: nil, daemon: runningJob).status, "working",
                 "the daemon abstains on running; the CLI's own working carries it, same as no daemon at all")
    }

    test("claudeAgentRow: a daemon stuck at running abstains and the CLI's real status shows through "
         + "(measured 2026-09-30)") {
        // A /bg-moved worker whose turn ended long ago still reports daemon state "running" (see
        // statusFromDaemon) — claudeAgentRow must not let that stale "running" hide the CLI's verdict.
        let e = parseClaudeAgents(claudeAgentsFixture)[2]   // finished background record, CLI says idle
        let runningJob = parseDaemonJobs(daemonListFixture)[0]   // state running, no needs
        let row = claudeAgentRow(e, updatedAt: nil, daemon: runningJob)
        expectEq(row.status, "idle", "the daemon's running is not a turn-state opinion; the CLI's idle wins")
    }

    test("claudeAgentRow: a live worker's daemon detail becomes the activity line, and needs rides along") {
        let e = parseClaudeAgents(claudeAgentsFixture)[1]   // the background worker
        let job = parseDaemonJobs(daemonListFixture)[1]     // blocked, with detail + needs

        let plain = claudeAgentRow(e, updatedAt: nil)
        expectEq(plain.activity, "sleep then reply", "no daemon: the AI title is all we have")
        expectNil(plain.needs)

        let enriched = claudeAgentRow(e, updatedAt: nil, daemon: job)
        expectEq(enriched.activity, "marking UI clarification — awaiting direction",
                 "what it is doing now beats the conversation's title")
        expectEq(enriched.needs, "confirm desired marking style (thicker ring, overlay marker, label) or provide direction")

        let running = claudeAgentRow(e, updatedAt: nil, daemon: parseDaemonJobs(daemonListFixture)[0])
        expectEq(running.activity, "sleep then reply", "an empty detail falls back to the AI title")
    }

    test("controlSocketPath: derived from the roster's rendezvous socket, not a /tmp glob") {
        let roster: [String: Any] = ["proto": 1, "supervisorPid": 49633, "workers": [
            "12f808b4": ["pid": 49657,
                         "rendezvousSock": "/tmp/cc-daemon-501/2b28878b/rv/12f808b4.sock",
                         "ptySock": "/tmp/cc-daemon-501/2b28878b/pty/12f808b4.sock"]]]
        expectEq(controlSocketPath(roster: roster), "/tmp/cc-daemon-501/2b28878b/control.sock")

        expectNil(controlSocketPath(roster: ["proto": 1, "workers": [:] as [String: Any]]),
                  "no workers → no daemon worth talking to")
        expectNil(controlSocketPath(roster: ["proto": 1]), "a roster without a workers map")
        expectNil(controlSocketPath(roster: ["workers": ["x": ["pid": 1]]]), "a worker with no socket recorded")
    }

    test("claudeAgentRow: an agents-only session becomes a display-only row aged by its transcript") {
        let seen = Date(timeIntervalSince1970: 1_000_000)
        let e = parseClaudeAgents(claudeAgentsFixture)[2]   // the done background record
        let row = claudeAgentRow(e, updatedAt: seen)
        expectEq(row.sessionId, "1b6c4535-1111-2222-3333-444444444444")
        expectEq(row.status, "idle", "a finished background job maps onto idle")
        expectEq(row.isBackground, true)
        expectEq(row.activity, "バトルシップ観戦時のマーキング表示改善", "the AI title becomes the card title")
        expectEq(row.cwd, "/x/demo-app")
        expectEq(row.updatedAt, seen, "transcript mtime drives the existing 24h filter")
        expectEq(row.statusSince, seen, "and seeds the elapsed clock")
        expect(row.backend == .other, "no zellij info: can't jump or send")
        expect(!row.sendable, "not sendable")
        expect(!row.replyable, "a finished record has no process to reply to")
    }

    test("claudeAgentRow: an interactive entry keeps its session name as the label, not the title") {
        let e = parseClaudeAgents(claudeAgentsFixture)[0]
        let row = claudeAgentRow(e, updatedAt: nil)
        expectEq(row.label, "roid-senpai-1f")
        expectNil(row.activity, "an interactive name isn't a work title")
        expectEq(row.status, "idle")
        expectEq(row.pid, 13852)
        expectEq(row.isBackground, false)
        expectNil(row.updatedAt, "no transcript → no mtime; the 24h filter's `nil` policy applies")
    }

    test("claudeAgentRow: git facts group the record under its repo instead of a solo card") {
        let g = GitFacts(branch: "feat/issue42-marking", changed: 0, repoKey: "/x/demo-app/.git",
                         repoName: "demo-app", isWorktree: false, prNo: 7, prUrl: "https://github.com/x/pr/7",
                         ciState: .pass)
        let e = parseClaudeAgents(claudeAgentsFixture)[2]
        let row = claudeAgentRow(e, updatedAt: nil, git: g)
        expectEq(row.repoKey, "/x/demo-app/.git", "joins its repo group — no more solo section")
        expectEq(row.repoName, "demo-app")
        expectEq(row.branch, "feat/issue42-marking")
        expectEq(row.prNo, 7, "the PR badge carries over")
        expectEq(row.issueNo, 42, "issue number parsed from the branch, like every other row")
        let bare = claudeAgentRow(e, updatedAt: nil)
        expectNil(bare.repoKey, "without git facts it stays a plain solo row")
    }

    test("parkedChip: a live idle/done background worker reads as parked; escalates with duration") {
        let now = Date()
        let justParked = makeRow(sessionId: "s-1", status: "idle", statusSince: now.addingTimeInterval(-60),
                                 isBackground: true, pid: 75503)
        expectEq(parkedChip(justParked, now: now)?.label, L("駐機中", "parked"),
                 "a freshly parked worker gets the plain chip (the parkingsign symbol is the UI's)")
        expectEq(parkedChip(justParked, now: now)?.color, Cat.yellow)

        let longParked = makeRow(sessionId: "s-2", status: "idle", statusSince: now.addingTimeInterval(-6600),
                                 isBackground: true, pid: 75503)
        expectEq(parkedChip(longParked, now: now)?.label,
                 L("駐機 1時間50分 — 停止し忘れ?", "parked 1h50m — forgot to stop?"),
                 "≥30min escalates to the duration + nudge")
        expectEq(parkedChip(longParked, now: now)?.color, Cat.amber, "and the amber nudge colour")

        expectNil(parkedChip(makeRow(sessionId: "s-3", status: "working", statusSince: now, isBackground: true, pid: 1), now: now),
                  "a working background agent is doing its job, not parked")
        expectNil(parkedChip(makeRow(sessionId: "s-4", status: "idle", statusSince: now, isBackground: true), now: now),
                  "no pid = a finished record (archive lane) — nothing is parked")
        expectNil(parkedChip(makeRow(sessionId: "s-5", status: "idle", statusSince: now, pid: 123), now: now),
                  "a plain interactive session is not a daemon worker")
    }

    test("keepAwakeCount: working rows and live background workers hold the Mac awake") {
        expectEq(keepAwakeCount([]), 0, "an empty board needs no assertion")
        expectEq(keepAwakeCount([makeRow(sessionId: "a", status: "working", pid: 1)]), 1,
                 "a working interactive session counts")
        expectEq(keepAwakeCount([makeRow(sessionId: "b", status: "blocked", pid: 1),
                                 makeRow(sessionId: "c", status: "idle", pid: 2),
                                 makeRow(sessionId: "d", status: "error", pid: 3)]), 0,
                 "blocked / idle / error are waiting on a human — no reason to keep the Mac up")
        expectEq(keepAwakeCount([makeRow(sessionId: "e", status: "unknown", statusSince: Date(), isBackground: true, pid: 4)]), 1,
                 "a live bg worker the daemon abstained on may be mid-turn — counted")
        expectEq(keepAwakeCount([makeRow(sessionId: "f", status: "unknown", pid: 5)]), 0,
                 "an unknown interactive session is not counted (only bg workers get the benefit of the doubt)")
        expectEq(keepAwakeCount([makeRow(sessionId: "g", status: "unknown", isBackground: true)]), 0,
                 "no pid = a finished bg record — nothing is running")
        expectEq(keepAwakeCount([makeRow(sessionId: "h", status: "idle", isBackground: true, pid: 6),
                                 makeRow(sessionId: "i", status: "blocked", isBackground: true, pid: 7)]), 0,
                 "a parked or blocked bg worker is not working")
        expectEq(keepAwakeCount([makeRow(sessionId: "l", status: "quiesced", isBackground: true, pid: 9)]), 0,
                 "an unrecognised daemon word fails toward letting the Mac sleep")
        var teammate = makeRow(sessionId: "j", status: "working", parentSessionId: "k")
        teammate.isSubagent = true
        expectEq(keepAwakeCount([makeRow(sessionId: "k", status: "idle", pid: 8), teammate]), 1,
                 "a working teammate under an idle lead still counts — the lead is waiting on it")
    }

    test("keepAwakeCount: an unknown bg worker stops counting 2h after its last activity") {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func worker(since: Date, updated: Date?) -> AgentRow {
            makeRow(sessionId: "w", status: "unknown", statusSince: since, isBackground: true, pid: 4, updatedAt: updated)
        }
        let limit = keepAwakeUnknownWorkerLimit
        expectEq(limit, 2 * 3600, "the cap is two hours")
        expectEq(keepAwakeCount([worker(since: now.addingTimeInterval(-limit + 1), updated: nil)], now: now), 1,
                 "just under 2h since the last activity — still counted")
        expectEq(keepAwakeCount([worker(since: now.addingTimeInterval(-limit), updated: nil)], now: now), 0,
                 "exactly 2h — no longer counted")
        expectEq(keepAwakeCount([worker(since: now.addingTimeInterval(-limit - 1), updated: nil)], now: now), 0,
                 "past 2h — a parked worker the daemon abstains on must not hold the Mac up all night")
        expectEq(keepAwakeCount([worker(since: now.addingTimeInterval(-3 * limit),
                                        updated: now.addingTimeInterval(-60))], now: now), 1,
                 "the newest of the row's timestamps wins — a fresh updatedAt keeps an old status counted")
        expectEq(keepAwakeCount([worker(since: now.addingTimeInterval(-60),
                                        updated: now.addingTimeInterval(-3 * limit))], now: now), 1,
                 "...and a fresh statusSince keeps a stale updatedAt counted")
        expectEq(keepAwakeCount([makeRow(sessionId: "x", status: "working", statusSince: now.addingTimeInterval(-10 * limit),
                                         isBackground: true, pid: 5)], now: now), 1,
                 "working rows have no cap — a long turn keeps the Mac up")
    }

    test("attentionCount: blocked sessions plus routines waiting for approval") {
        func routine(_ live: String?) -> Routine {
            Routine(id: "trig_x", name: "x", enabled: true, cronExpression: nil, nextRunAt: nil,
                    lastFiredAt: nil, lastRun: nil, liveState: live)
        }
        expectEq(attentionCount(rows: [], routines: []), 0, "nothing on the board — the icon stays bare")
        expectEq(attentionCount(rows: [makeRow(sessionId: "a", status: "blocked"),
                                       makeRow(sessionId: "b", status: "working"),
                                       makeRow(sessionId: "c", status: "idle"),
                                       makeRow(sessionId: "d", status: "error")], routines: []), 1,
                 "only blocked counts — the same rows the header's needs-input pill counts")
        expectEq(attentionCount(rows: [], routines: [routine("requires_action"), routine("running"),
                                                     routine("idle"), routine(nil)]), 1,
                 "a routine counts only while stopped at a permission prompt")
        expectEq(attentionCount(rows: [makeRow(sessionId: "a", status: "blocked"),
                                       makeRow(sessionId: "b", status: "blocked")],
                                routines: [routine("requires_action")]), 3,
                 "local and cloud waits add up into one badge")
    }

    test("MinimizeAction: defaults to hiding in the menu bar") {
        expectEq(MinimizeAction(rawValue: "menuBar"), .menuBar, "raw value round-trips")
        expectEq(MinimizeAction(rawValue: "strip"), .strip, "raw value round-trips")
        expectEq(MinimizeAction(rawValue: "") ?? .menuBar, .menuBar, "an unset key falls back to the menu bar")
    }

    test("minimizeButtonHidesHUD: hide only from the full board in menu-bar mode") {
        expectEq(minimizeButtonHidesHUD(minimized: false, action: .menuBar), true,
                 "menu-bar mode: the button hides the HUD")
        expectEq(minimizeButtonHidesHUD(minimized: false, action: .strip), false,
                 "strip mode: the button shrinks to the strip as before")
        expectEq(minimizeButtonHidesHUD(minimized: true, action: .menuBar), false,
                 "already a strip (left over from strip mode): the button must expand it, or the strip is a dead end")
        expectEq(minimizeButtonHidesHUD(minimized: true, action: .strip), false,
                 "strip mode, minimized: the button expands")
    }

    test("repoGroupKey: repo identity, then header, then the one shared other section") {
        let repo = RepoSection(header: "shepherd", rows: [makeRow(sessionId: "a", repoKey: "K", repoName: "shepherd")])
        expectEq(repoGroupKey(repo), "K", "repo sections key on repo identity")
        let named = RepoSection(header: "h", rows: [makeRow(sessionId: "b")])
        expectEq(repoGroupKey(named), "h", "no repoKey falls back to the header")
        // groupByRepo emits at most ONE headerless section, so a constant key can't collide — and
        // unlike a row-derived key it doesn't move when a row joins or leaves (pins/folds survive).
        let other = RepoSection(header: nil, rows: [makeRow(sessionId: "one"), makeRow(sessionId: "two")])
        expectEq(repoGroupKey(other), "other")
        expectEq(repoGroupKey(RepoSection(header: nil, rows: [makeRow(sessionId: "two")])), "other",
                 "stable across rebuilds as its membership changes")
        expectEq(repoGroupKey(RepoSection(header: nil, rows: [])), "other", "and when it is empty")
    }

    test("closeMethod: background worker / background record / interactive / nothing") {
        expectEq(closeMethod(for: makeRow(sessionId: "f0415bb1-24b8", status: "working", isBackground: true, pid: 37200)),
                 .stopBackgroundAgent("f0415bb1"),
                 "a live background worker: `claude stop` removes it from the roster, killing the leaf pid with it")
        expectEq(closeMethod(for: makeRow(sessionId: "1b6c4535-1111", status: "idle", isBackground: true)),
                 .stopBackgroundAgent("1b6c4535"),
                 "a background record with no process: stop is idempotent (exit 0); `rm` is the separate menu item")
        expectEq(closeMethod(for: makeRow(sessionId: "0ce9b801-ea44", status: "idle", pid: 35991)),
                 .stopSession(id: "0ce9b801", pid: 35991),
                 "a bare/zellij interactive: `claude stop` is a no-op here (measured), so SIGTERM does the work")
        expectEq(closeMethod(for: makeRow(status: "idle")), .unavailable, "no session id — nothing to act on")
        expectEq(closeMethod(for: makeRow(sessionId: "f0415bb1-24b8", status: "idle", isBackground: true,
                                          pid: 37200, configDir: "/Users/me/.claude-work")),
                 .unavailable,
                 "a background worker in another config dir belongs to THAT dir's daemon: every stop "
                 + "route here is wired to the default one and would report a false success")
        expectEq(closeMethod(for: makeRow(sessionId: "0ce9b801-ea44", status: "idle", pid: 35991,
                                          configDir: "/Users/me/.claude-work")),
                 .stopSession(id: "0ce9b801", pid: 35991),
                 "an interactive session still closes — SIGTERM doesn't care which config dir it lives in")
    }

    test("removableRecord: only a background agent whose process is gone") {
        expectEq(removableRecord(makeRow(sessionId: "1b6c4535-1111", status: "idle", isBackground: true)), "1b6c4535",
                 "`claude rm` is the only way off the agent-view list")
        expectNil(removableRecord(makeRow(sessionId: "f0415bb1-24b8", status: "working", isBackground: true, pid: 37200)),
                  "still running — stop it first")
        expectNil(removableRecord(makeRow(sessionId: "0ce9b801-ea44", status: "idle")), "not a background agent")
        expectNil(removableRecord(makeRow(status: "idle", isBackground: true)), "no session id")
    }

    test("partitionRecords: finished background records split off, everything else stays live") {
        let rows = [
            makeRow(sessionId: "live-zellij", status: "working", backend: .zellij),
            makeRow(sessionId: "rec1-aaaa", status: "idle", isBackground: true),
            makeRow(sessionId: "bgworker-bb", status: "working", isBackground: true, pid: 37200),
            makeRow(sessionId: "rec2-cccc", status: "idle", isBackground: true),
        ]
        let p = partitionRecords(rows)
        expectEq(p.live.map { $0.sessionId }, ["live-zellij", "bgworker-bb"],
                 "a live background worker (it has a pid) is not a record")
        expectEq(p.records.map { $0.sessionId }, ["rec1-aaaa", "rec2-cccc"],
                 "records keep their incoming order (dots render in this order)")
    }

    test("partitionRecords: a repo of nothing but records leaves live empty") {
        let rows = (1...4).map { makeRow(sessionId: "rec\($0)-aaaa", status: "idle", isBackground: true) }
        let p = partitionRecords(rows)
        expectEq(p.live.count, 0, "nothing to draw above the lane")
        expectEq(p.records.count, 4, "all four go in the lane")
    }

    test("closableFinished: only clean done/idle with a close method, de-duped, spares left alone") {
        let rows = [
            makeRow(sessionId: "a", status: "idle", changedFiles: 0),               // closable (claude stop)
            makeRow(sessionId: "b", status: "idle", changedFiles: 0),               // closable (claude stop)
            makeRow(sessionId: "c", status: "working", changedFiles: 0),            // not finished
            makeRow(sessionId: "d", status: "idle", changedFiles: 3),               // dirty → skipped
            makeRow(status: "idle", changedFiles: 0),                               // no session id → no close method
        ]
        let r = closableFinished(rows)
        expectEq(r.closable.map { $0.sessionId }.sorted(), ["a", "b"], "clean finished, closeable rows")
        expectEq(r.dirtySkipped, 1, "the uncommitted idle row is counted, not closed")
    }

    test("closableFinished: a session appearing twice counts once") {
        let rows = [
            makeRow(sessionId: "dup", status: "idle", changedFiles: 0),
            makeRow(sessionId: "dup", status: "idle", changedFiles: 0),
        ]
        expectEq(closableFinished(rows).closable.count, 1, "de-duped by session id")
    }

    test("subagentChildRow: a worktree teammate becomes a display-only card nested under its parent") {
        let started = Date(timeIntervalSince1970: 1_783_645_000)
        let updated = Date(timeIntervalSince1970: 1_783_645_600)
        let parent = makeRow(sessionId: "p-1", status: "working", label: "shepherd-7f",
                             cwd: "/repo/main", repoKey: "/repo/main/.git", repoName: "main", pid: 42)
        let rec = SubagentRecord(agentId: "abc123", type: "general-purpose",
                                 name: "lineage-probe", description: "検証用",
                                 worktreePath: "/repo/main/.claude/worktrees/agent-abc123",
                                 worktreeBranch: "worktree-agent-abc123",
                                 working: true, startedAt: started, updatedAt: updated)
        // gitFacts names a worktree after its own toplevel dir ("agent-abc123") — useless as a
        // section header, so the child must inherit the parent's repoName instead.
        let git = GitFacts(branch: "worktree-agent-abc123", changed: 1,
                           repoKey: "/repo/main/.git", repoName: "agent-abc123", isWorktree: true)
        let row = subagentChildRow(parent: parent, rec: rec, git: git)
        expectEq(row.sessionId, "p-1/subagents/agent-abc123",
                 "the synthetic id doubles as the transcript key (dir/<id>.jsonl resolves the agent's own jsonl)")
        expectEq(row.sessionId, rec.transcriptKey(parent: "p-1"), "builder and fetcher must agree on the key")
        expectEq(row.parentSessionId, "p-1", "nests under the parent via the existing treeOrder")
        expectEq(row.label, "lineage-probe",
                 "the teammate's given name, plain — the subagent mark is the UI's sparkles symbol")
        expectEq(row.status, "working")
        expectEq(row.cwd, "/repo/main/.claude/worktrees/agent-abc123", "the worktree is where it works")
        expectEq(row.branch, "worktree-agent-abc123")
        expectEq(row.changedFiles, 1)
        expectEq(row.repoKey, "/repo/main/.git", "same repo → same board section as the parent")
        expectEq(row.repoName, "main",
                 "the parent's repoName wins — a first-sorted child must not retitle the section header")
        expect(row.isWorktree, "worktree isolation shows the ⑂ mark")
        expect(row.isSubagent, "flagged so actions (close/open) stay off")
        expectEq(row.backend, Backend.other)
        expect(!row.sendable, "no terminal to send keystrokes to")
        expect(!row.replyable, "no reply route either")
        expectNil(row.pid, "lives inside the parent process — no pid of its own")
        expectEq(row.statusSince, started, "elapsed time counts from the agent's spawn")
        expectEq(row.updatedAt, updated)
    }

    test("subagentChildRow: no worktree → runs in the parent's cwd; label falls back") {
        let parent = makeRow(sessionId: "p-2", status: "working", cwd: "/repo/main",
                             repoKey: "/repo/main/.git", pid: 42)
        let unnamed = SubagentRecord(agentId: "x1", type: "Explore", working: true)
        let row = subagentChildRow(parent: parent, rec: unnamed, git: nil)
        expectEq(row.cwd, "/repo/main", "no isolation → it works in the parent's directory")
        expectEq(row.label, "Explore", "no name/description → the agent type")
        expectEq(row.repoKey, "/repo/main/.git", "git facts missing → inherit the parent's grouping")
        let described = SubagentRecord(agentId: "x2", type: "general-purpose",
                                       description: "調査タスク", working: true)
        expectEq(subagentChildRow(parent: parent, rec: described, git: nil).label, "調査タスク",
                 "description beats the bare type")
    }

    test("subagentChildRow: monitors from the agent's own task state, floored at the parent's start") {
        let t0 = Date(timeIntervalSince1970: 1_791_000_000)
        var parent = makeRow(sessionId: "p-3", status: "working", cwd: "/repo/main", pid: 42)
        parent.startedAt = t0
        var tasks = TranscriptTaskState()
        tasks.monitors["bnew"] = MonitorTask(taskId: "bnew", description: "ci", startedAt: t0.addingTimeInterval(60),
                                             timeoutMs: nil, persistent: true)
        tasks.monitors["bold"] = MonitorTask(taskId: "bold", description: "stale", startedAt: t0.addingTimeInterval(-60),
                                             timeoutMs: nil, persistent: true)
        tasks.pendingTools["tu1"] = "Bash"
        let row = subagentChildRow(parent: parent, rec: SubagentRecord(agentId: "m1", type: "Explore", working: true),
                                   git: nil, tasks: tasks, now: t0.addingTimeInterval(120))
        expectEq(row.monitors.map { $0.taskId }, ["bnew"], "a monitor from before the parent process started is dead")
        expect(!row.shellRunning, "a child's in-flight Bash is its title glyph, not a meta mark")
    }

    test("toolTitleSymbol: terminal only for exactly Bash") {
        expectEq(toolTitleSymbol("⚙ Bash: ./test.sh"), "terminal")
        expectEq(toolTitleSymbol("⚙ Bash"), "terminal", "no argument")
        expectEq(toolTitleSymbol("⚙ BashOutput: b1"), "gearshape", "a Bash-prefixed other tool stays a gear")
        expectEq(toolTitleSymbol("⚙ Grep: enqueueSend"), "gearshape")
        expectNil(toolTitleSymbol("Bash: not a tool line"), "no ⚙ marker → not a tool line")
    }

    test("recentTeammateReports: finished teammates' reports, newest report first, within the window") {
        let now = Date(timeIntervalSince1970: 1_783_970_000)
        func rec(_ name: String, working: Bool = false, result: String?, reportAgo: TimeInterval?,
                 jsonlAgo: TimeInterval = 0) -> SubagentRecord {
            var r = SubagentRecord(agentId: name, type: "general-purpose", name: name, working: working)
            r.result = result
            r.resultAt = reportAgo.map { now.addingTimeInterval(-$0) }
            r.updatedAt = now.addingTimeInterval(-jsonlAgo)
            return r
        }
        let subs = [
            rec("old-jsonl-new-report", result: "newest", reportAgo: 60, jsonlAgo: 3000),
            rec("new-jsonl-old-report", result: "older", reportAgo: 600, jsonlAgo: 10),
            rec("stale", result: "too old", reportAgo: teammateReportWindow + 1),
            rec("still-working", working: true, result: "earlier turn", reportAgo: 30),
            rec("silent", result: nil, reportAgo: 30),
        ]
        let reports = recentTeammateReports(subs, now: now)
        expectEq(reports.map { $0.name }, ["old-jsonl-new-report", "new-jsonl-old-report"],
                 "ordered by the report's own idle_notification time, not the jsonl mtime; stale, "
                 + "working and report-less teammates are left out")
        expectEq(reports.first?.result, "newest")
        let many = (0..<8).map { rec("t\($0)", result: "r\($0)", reportAgo: TimeInterval($0 * 10)) }
        expectEq(recentTeammateReports(many, now: now).map { $0.name }, ["t0", "t1", "t2", "t3", "t4"],
                 "capped at the 5 newest")
        expectEq(teammateReportWindow, 1800, "30 minutes")
    }

    test("subagentChildRow: the agent's own transcript context (effort / fast / window) reaches its card") {
        let parent = makeRow(sessionId: "p-4", status: "working", cwd: "/repo/main", pid: 42)
        let rec = SubagentRecord(agentId: "z1", type: "general-purpose", working: true)
        let ctx = TranscriptContext(model: modelInfo(from: "claude-sonnet-5"), pct: 0.1, advisor: nil,
                                    window: 1_000_000, effort: "medium", fast: true)
        let row = subagentChildRow(parent: parent, rec: rec, git: nil, context: ctx)
        expectEq(row.effort, "medium", "a subagent's effort can differ from its parent's")
        expect(row.fastMode, "fast mode rides along")
        expectEq(row.contextWindowTokens, 1_000_000)
        expectEq(row.model?.name, "SONNET")
        expectEq(row.contextPct, 0.1)
        let bare = subagentChildRow(parent: parent, rec: rec, git: nil)
        expectNil(bare.effort); expect(!bare.fastMode, "no context, no fast mark"); expectNil(bare.contextWindowTokens)
    }

    test("closeMethod: a subagent card offers no close — nothing external can stop it") {
        let parent = makeRow(sessionId: "p-3", cwd: "/repo/main", pid: 42)
        let rec = SubagentRecord(agentId: "y1", type: "general-purpose", working: true)
        let row = subagentChildRow(parent: parent, rec: rec, git: nil)
        expectEq(closeMethod(for: row), CloseMethod.unavailable)
    }

    // Stream Deck two-screen navigation (2026-07-11): the top screen lists repo columns
    // (key 0 = logo), a column screen lists that column's sessions (key 0 = back).
    test("deckKeyLayout: columns page — logo on key 0, one key per section, blanks after") {
        let sections = [
            RepoSection(header: "shepherd", rows: [makeRow(sessionId: "s1", repoKey: "/a/.git")]),
            RepoSection(header: nil, rows: [makeRow(sessionId: "s2")]),
        ]
        let keys = deckKeyLayout(sections: sections, page: .columns, keyCount: 5)
        expectEq(keys.count, 5, "always exactly keyCount entries")
        expectEq(keys[0], DeckKey.logo)
        expectEq(keys[1], DeckKey.column(repoKey: "/a/.git"))
        expectEq(keys[2], DeckKey.column(repoKey: otherSectionKey), "repo-less section keys on the shared constant")
        expectEq(keys[3], DeckKey.blank)
        expectEq(keys[4], DeckKey.blank)
    }

    test("deckKeyLayout: columns page — sections beyond the board are dropped, not wrapped") {
        let sections = (0..<6).map { RepoSection(header: "r\($0)", rows: [makeRow(sessionId: "s\($0)", repoKey: "/r\($0)/.git")]) }
        let keys = deckKeyLayout(sections: sections, page: .columns, keyCount: 5)
        expectEq(keys.count, 5)
        expectEq(keys[4], DeckKey.column(repoKey: "/r3/.git"), "keys 1..4 hold the first 4 sections")
    }

    test("deckKeyLayout: sessions page — back on key 0, that column's sessions only") {
        let sections = [
            RepoSection(header: "a", rows: [makeRow(sessionId: "a1", repoKey: "/a/.git"),
                                            makeRow(sessionId: "a2", repoKey: "/a/.git")]),
            RepoSection(header: "b", rows: [makeRow(sessionId: "b1", repoKey: "/b/.git")]),
        ]
        let keys = deckKeyLayout(sections: sections, page: .sessions(repoKey: "/a/.git"), keyCount: 5)
        expectEq(keys[0], DeckKey.back)
        expectEq(keys[1], DeckKey.session(sessionId: "a1"))
        expectEq(keys[2], DeckKey.session(sessionId: "a2"))
        expectEq(keys[3], DeckKey.blank, "the other column's session must not leak in")
        expectEq(keys[4], DeckKey.blank)
    }

    test("deckKeyLayout: sessions page for a vanished column renders as the top screen") {
        let keys = deckKeyLayout(sections: [], page: .sessions(repoKey: "/gone/.git"), keyCount: 3)
        expectEq(keys[0], DeckKey.logo, "no such column → the layout degrades to the column list")
    }

    test("resolvedDeckPage: a vanished column falls back to the top screen") {
        let sections = [RepoSection(header: "a", rows: [makeRow(sessionId: "a1", repoKey: "/a/.git")])]
        expectEq(resolvedDeckPage(sections: sections, page: .sessions(repoKey: "/a/.git")),
                 DeckPage.sessions(repoKey: "/a/.git"), "a live column keeps its screen")
        expectEq(resolvedDeckPage(sections: sections, page: .sessions(repoKey: "/gone/.git")),
                 DeckPage.columns, "column gone → back to the column list")
        expectEq(resolvedDeckPage(sections: [], page: .columns), DeckPage.columns)
    }

    test("instruments: modelTier / lockGlyph / runtimeGlyph mappings") {
        expectEq(modelTier("HAIKU"), 1)
        expectEq(modelTier("SONNET"), 2)
        expectEq(modelTier("OPUS"), 3)
        expectEq(modelTier("FABLE"), 4)
        expectEq(modelTier("SOMETHING"), 0, "unknown display name → text-chip fallback")
        expect(lockGlyph(for: "plan") == .closed, "plan = closed lock")
        expect(lockGlyph(for: "acceptEdits") == .unlatched, "edits = unlatched + check")
        expect(lockGlyph(for: "dontAsk") == .unlatched, "dontAsk rides the unlatched glyph")
        expect(lockGlyph(for: "bypassPermissions") == .open, "bypass = swung open")
        expectNil(lockGlyph(for: nil), "no mode → no instrument")
        expectNil(lockGlyph(for: "default"), "default → no instrument")
        expectNil(lockGlyph(for: "someFutureMode"), "unknown mode keeps the text-chip fallback")
        expect(lockGlyph(for: "auto") != nil, "auto is a known mode → no fallback AUTO pill")
        expectEq(runtimeGlyph(backend: .zellij, runtime: "zellij"), "square.split.2x1")
        expectEq(runtimeGlyph(backend: .rex, runtime: "Rex"), "rectangle.split.3x1")
        expectEq(runtimeGlyph(backend: .vscode, runtime: "VS Code"), "chevron.left.forwardslash.chevron.right")
        expectEq(runtimeGlyph(backend: .other, runtime: "claude -p"), "terminal")
        expectEq(runtimeGlyph(backend: .other, runtime: "Ghostty"), "apple.terminal")
        expectNil(runtimeGlyph(backend: .other, runtime: nil), "no runtime → no glyph")
    }

    test("artifactBadgeText: sole title opens directly, 2+ collapse to（他+N）") {
        expect(artifactBadgeText(title: "レポート", favicon: "📮", count: 1).hasSuffix(" ↗"), "single artifact keeps the ↗")
        let multi = artifactBadgeText(title: "調査レポート", favicon: nil, count: 3)
        expect(multi.contains("+2"), "count 3 → +2 more: \(multi)")
        expect(!multi.hasSuffix(" ↗"), "the collapsed badge opens a picker, not a page")
        expect(artifactBadgeText(title: nil, favicon: nil, count: 2).contains("Artifact"), "untitled falls back to 'Artifact'")
    }
}
