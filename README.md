<p align="center">
  <img src="assets/icon.png" width="128" height="128" alt="Shepherd icon">
</p>

<h1 align="center">Shepherd</h1>

A floating, always-on-top HUD for [Claude Code](https://claude.com/claude-code) — watch your flock of coding agents without opening a terminal.

<p align="center">
  <img src="docs/assets/demo-en.gif" width="760" alt="The Shepherd board watching a flock of Claude Code sessions: one card turns orange the moment its agent blocks on a question and shows the question preview, then goes back to green once answered">
</p>

```sh
brew install --cask sadayuki-matsuno/tap/shepherd
```

> Gatekeeper may block the first launch (ad-hoc signature) — see [Install](#install).

Shepherd sits in the corner of your screen and shows every Claude Code session on the machine — zellij panes, Rex panes, VS Code integrated terminals, bare terminals and cc-daemon background workers alike, including sessions running under a separate `CLAUDE_CONFIG_DIR` (a second account, say): what it's doing, which repo/branch it's on, how many files it has changed, and which issue/PR it belongs to. Agents that need your input are impossible to miss.

**Docs:** [sadayuki-matsuno.github.io/shepherd](https://sadayuki-matsuno.github.io/shepherd/) — install, reading the board, actions, configuration · **Guide:** [The herding playbook](https://sadayuki-matsuno.github.io/shepherd/playbook.html) — vehicles, model tiering, and reading the board.

## Features

- **Always visible** — floats above every window and Space, drag it anywhere, position is remembered
- **Fits the display** — the whole HUD scales with the display it sits on: 100% on a 27-inch-class screen, down to 80% on a laptop's built-in one, recomputed when you drag it to another display. Pin it — or go smaller — from ⚙ → Display scale (Auto / 100% / 90% / 80% / 70% / 60%)
- **Menu-bar icon** — Shepherd always keeps an icon in the menu bar; click it to hide or bring back the HUD (position and size are kept). It carries an orange badge counting everything waiting on you — local sessions that need input plus routines waiting for approval — so a hidden HUD still tells you when to look. While the HUD is hidden, hover the icon for a peek: the same compact gauges and count pills as the minimized strip drop down under it, without taking keyboard focus from the app you're in. The HUD's minimize button hides into the menu bar by default; ⚙ → *Minimize button* switches it back to shrinking the HUD to a small strip. If the icon itself is out of sight (e.g. pushed behind the notch), launching Shepherd again brings the HUD back
- **Live status** — pushed by FSEvents on `~/.claude/sessions` (no polling, no hooks); agents sorted by urgency (needs input → working → idle). Sessions started with a different `CLAUDE_CONFIG_DIR` are picked up automatically — Shepherd finds the config dirs in use from the running processes themselves, so there is nothing to configure
- **Rich cards** — AI-generated task title behind a where-it-runs glyph (zellij panes, editor brackets, terminal window, bare headless prompt — hover for details) whose tint is the permission mode (lavender = plan, green = edits auto-accepted, amber = no-ask, red = bypass; the default and the newer `auto` mode stay plain grey), then instruments that show *how* the session runs at a glance: tier bars + name for the model (1 bar = Haiku … 4 = Fable) followed by the latest reply's reasoning effort (`OPUS · XHIGH`, read from the transcript — the only place the effective value is recorded; colored by level from grey at low up through green, yellow, and amber at max), a small bolt when that reply ran in fast mode, "→ speech bubble + name" when an `--advisor` model is paired (the arrow reads "consults"), and a folder glyph + short name when the session runs under a non-default `CLAUDE_CONFIG_DIR` (hover for the full path; default-dir sessions show nothing there). Plus context-window pie (yellow ≥ 60%, red ≥ 85%), elapsed time, changed-file count, small colored session marks (pink stacked layers when the session works in a linked git worktree, a sky-blue terminal while a Bash command is running, lavender binoculars while a Monitor watch is live — hover for details), issue number, and the session's Artifacts (one badge; 2+ collapse to "newest (+N)" with a picker). The PR + CI state lives on the right-click menu
- **Family trees, not a flat list** — teammates, subagents and child sessions nest under their parent card while they work (a teammate's one-line completion report stays on the parent's family strip for 30 minutes after it finishes — hover to read it); finished background records fold into an archive lane
- **Click to open** — attaches the session's zellij tab and focuses its pane, focuses a Rex pane (`rex focus`) and brings Rex to the front, raises the VS Code window a session's integrated terminal or Claude Code extension panel lives in (built to cover Cursor/Windsurf-style forks too, though those are untested), or opens a background worker's live TUI with `claude attach` in a new terminal window
- **Right-click menu** — per-card actions: reply (answer a blocked agent inline — over zellij, over Rex (`rex send`), or over the cc-daemon control socket for a background worker; a VS Code terminal accepts no outside keystrokes, so click the card and answer in the editor instead), remote-control, capture a screen region and send it to that agent, and close (`claude stop` for a background agent, SIGTERM for an interactive one; guarded so a dirty working tree never loses uncommitted work)
- **Other Macs, via Rex + Tailscale** — if you reach other Macs through Rex, their Claude Code sessions appear too: every host in `rex hosts` gets its own folding section under the local board, with the same cards. Click one to focus its Rex pane there (`rex -S <host> focus`), reply to a blocked one (`rex -S <host> send`); stop / capture / drop stay local-only. Needs Shepherd running on the other Mac as well, with both Macs on the same Tailscale tailnet: each Shepherd serves its board on TCP port 47619 (read ops plus the `send` op whistle uses), bound to its Tailscale addresses only, and admits only devices signed in as the same Tailscale user (checked per connection with `tailscale whois` — no secrets to set up; tagged devices are refused). While listening, each Shepherd writes the Tailscale addresses it bound to `~/Library/Application Support/Shepherd/board-endpoint.json`; this Mac fetches that file over Rex (`rex -S <host> cp`) and connects to those addresses — not to the host's Rex endpoint, which is the Rex server's own tailnet node and doesn't carry Shepherd's port. If the file is missing, the host's bar says the other Mac's Shepherd isn't listening on Tailscale and Shepherd retries. The header's needs-input / working pills and the menu-bar badge count the other Macs' current sessions too. A host silent for 90 s dims until it reconnects.
- **Drop files onto a row** — copies them to a scratch dir and sends the paths (plus an optional message) to that agent
- **whistle, the iPhone app** — `iOS/` holds whistle, a SwiftUI iPhone app that shows every Mac's board and lets you tap a session, speak, check the text and send it as a new instruction (or as the answer to a blocked question). It connects over the Tailscale app straight to each Mac's port 47619, admitted by the same `tailscale whois` check; on iOS 26 Apple's on-device model makes read-aloud text speech-friendly and cleans up dictation before you send. Building it needs Xcode — see [iOS/README.md](iOS/README.md).
- **Artifact shelf** — the board carries a collapsible ARTIFACTS section: a persistent, account-wide list of your Claude Artifacts with search, a repo filter, and bookmark-style pinning (right-click → pin to top). It merges two sources: the account's own artifact listing (covers other machines and claude.ai, marks deleted ones dimmed — note it only returns the ~50 most recently updated) and an incremental scan of local transcripts (keeps everything ever published here, adds the favicon and repo attribution). Click a row to open it; right-click to copy the URL. The sessions board itself folds behind its own bar too (the status summary moves onto the bar), and a card's Artifact badge flashes amber when the session redeploys an artifact you may have open in a browser tab
- **Routines** — a collapsible ROUTINES section lists your [claude.ai routines](https://claude.ai/code/routines): the cron-scheduled agents that run in Anthropic's cloud rather than on this machine. Each row shows the routine's name, its next run in local time, and how the last one ended. A routine whose run has stopped at a permission prompt turns orange and says so — the same treatment a blocked session gets — and that count follows you: onto the section's bar when it's folded, onto the minimized strip next to the local needs-input pill, and into the menu-bar icon's badge. A cloud agent waiting on you is as hard to miss as a local one. Click a row to open its latest run on claude.ai; right-click for the routine's own page
- **No sleep mid-task** — while any session is working, Shepherd holds a power assertion so the Mac doesn't idle-sleep under it (`pmset -g assertions` shows "Shepherd: N sessions working"); it is released as soon as everything is idle or waiting on you. A background worker whose state can't be read is given the benefit of the doubt, but only for 2 hours after its last activity — a parked worker never holds the Mac up all night. On by default; ⚙ → *Prevent sleep while sessions work* toggles it, and ⚙ → *Prevent screen lock while sessions work* (off by default, independent) keeps the display awake too — which also holds off the idle screen lock
- **Update badge** — once a day Shepherd compares itself against the latest GitHub release; when a newer one exists, an "update vX.Y.Z" chip appears in the header. Click it to open the release page, then update with `brew upgrade --cask shepherd`
- **Zero deps** — plain Swift built with the Xcode Command Line Tools; no Xcode project, no packages

<p align="center">
  <img src="docs/assets/hud-en.png" width="760" alt="The Shepherd HUD: plan-usage bars in the header, then three collapsible sections — SESSIONS with three repository columns (a blocked card showing its pending question in orange, working cards with model chips, Artifact badges and a nested subagent card), ARTIFACTS with search, a repo filter and the artifact list, and ROUTINES listing scheduled cloud agents, one of them orange and waiting for approval">
</p>

## Requirements

- macOS 13+
- Xcode Command Line Tools (`xcode-select --install`) to build
- Optional: [Ghostty](https://ghostty.org) (preferred terminal; falls back to Terminal.app), [gh](https://cli.github.com) for PR badges
- Optional, to see other Macs: Rex hosts plus [Tailscale](https://tailscale.com) with its CLI available on each Mac (`/usr/local/bin/tailscale` or the app's own binary), all Macs signed in as the same Tailscale user. If the macOS firewall is on, it asks once to allow incoming connections for Shepherd.

## Install

### Homebrew

```sh
brew install --cask sadayuki-matsuno/tap/shepherd
```

> The prebuilt app is ad-hoc signed (no Apple Developer ID yet), so macOS may block the first launch — right-click Shepherd.app → Open once, or add `--no-quarantine` to the install. Building from source avoids this entirely.

### From source

```sh
git clone https://github.com/sadayuki-matsuno/shepherd.git
cd shepherd
./build.sh          # builds + installs /Applications/Shepherd.app
open -a Shepherd
```

A prebuilt zip is also attached to each [GitHub Release](https://github.com/sadayuki-matsuno/shepherd/releases).

## No hooks, no configuration

Shepherd installs nothing into Claude Code. It reads what Claude Code already writes about itself:

- `~/.claude/sessions/<pid>.json` — every session's own live status (`busy` / `idle` / `waiting`, and what it is waiting for). Watched with FSEvents, so state changes repaint the board immediately.
- `claude agents --json --all` — the list of sessions, including finished background records.
- the cc-daemon control socket — for background workers: their state, what they are doing this turn, and what a blocked one needs to be told (it also takes your reply).
- the session's transcript — model, context usage, deliverable links, its AI-generated title, subagents, API errors, an in-flight Bash call, and live Monitor watches.
- the `api.anthropic.com/api/oauth/usage` endpoint, read with Claude Code's own OAuth token — the plan-usage dashboard: 5-hour / weekly windows, extra-usage credit spend, and the plan-tier chip (via `/api/oauth/profile`). Above it, a separate **This Mac** section (divided by a hairline) holds a drive-icon disk bar showing the startup disk as "used / total" (e.g. `353 / 494 GB`, decimal units like Finder, switching to TB above 1 TB; the bar fills by used % — Finder's "available" figure, purgeable included — in a quiet neutral, peach from 80%, red from 90%; hover for the % and free space). It's read locally, so it is never dimmed and shows even when the usage fetch fails; the fetched-at stamp, ↻ and stale dimming belong to the plan section only. Refresh on demand with the dashboard's ↻ button; a failed fetch keeps the last good numbers up, dimmed. While extra-usage credits are actively burning (the spend counter grew between snapshots, or a limit window is exhausted with extra usage enabled) the credits zone glows amber and an amber "on credits" chip appears in the header. Minimizing the HUD keeps the usage gauges and the count pills — only the credits column is dropped from the strip, and the disk bar joins it only from 80% up.
- the `api.anthropic.com/v1/code/triggers` and `/v1/code/sessions` endpoints, read with the same token — your routines and the state of their runs, which is the only way to see a cloud agent from here: a scheduled routine has no process, transcript or daemon job on this machine. Fetched every two minutes; a failed fetch keeps the last list, and the section simply says so.
- `ps -wwEp <pid>` — the session's environment: which zellij session and pane it lives in, which Rex pane (`REX_BLOCK` / `REX_SERVER`, checked against `rex block ls` so a leaked value doesn't count), whether it runs in a VS Code-family integrated terminal (`TERM_PROGRAM` / `__CFBundleIdentifier` — the latter is also the exact `open -b` target, so forks like Cursor need no lookup table), and the `SHEPHERD_PARENT_SESSION_ID` a parent exported when it spawned the session, which is how child sessions nest under their parent. (This variable is Shepherd's own convention — export it yourself when one session launches another.)

**Upgrading from a version that installed a hook?** Delete `~/.claude/hooks/shepherd-agent-status.sh` and `~/.claude/agent-status/`, and remove the `shepherd-agent-status.sh` entries from the `hooks` section of `~/.claude/settings.json`. (The `hooks/uninstall.sh` helper that automated this is gone — it's in the git history if you need it.)

## Configuration

All optional, via `defaults`:

```sh

# Terminal app used for jumping/opening directories (default: Ghostty if installed, else Terminal)
defaults write com.sadayuki-matsuno.shepherd terminalApp Ghostty

# Path to gh for PR badges; set to "" to disable PR lookup
defaults write com.sadayuki-matsuno.shepherd ghPath /opt/homebrew/bin/gh

# Start a board section folded. Normally set by clicking the section's bar, so this is only
# useful for pinning a launch state: sessionsCollapsed / artifactsBarCollapsed / routinesBarCollapsed
# (and remoteHostsCollapsed, an array of Rex host labels whose other-Mac section starts folded)
defaults write com.sadayuki-matsuno.shepherd routinesBarCollapsed -bool true

# Display scale (also in ⚙ → Display scale): auto (default — from the display height, 80–100% in 10% steps) / 100 / 90 / 80 / 70 / 60
defaults write com.sadayuki-matsuno.shepherd hudScale 90

# Keep the Mac awake while sessions work (default: true) / also keep the display awake,
# i.e. no screen lock (default: false). Both are also toggles in the ⚙ menu.
defaults write com.sadayuki-matsuno.shepherd preventSleepWhileWorking -bool false
defaults write com.sadayuki-matsuno.shepherd preventDisplaySleepWhileWorking -bool true

# What the HUD's minimize button does: menuBar (default — hide the HUD; the menu-bar icon
# brings it back) or strip (shrink to the summary strip). Also in the ⚙ menu.
defaults write com.sadayuki-matsuno.shepherd minimizeAction strip
```

UI language follows your system language (Japanese / English).

## Stream Deck support

Shepherd can mirror the same board onto an [Elgato Stream Deck](https://www.elgato.com/stream-deck) — a physical status panel you can glance at and press to jump. The top screen shows one key per repo column (name, session count, status dots); press a column to drill into its sessions in urgency order, then press a session key to open it. Agents that need input **blink**.

Click the **⚙** button in the HUD header and choose **Use Stream Deck** to turn it on (the choice is remembered). No extra install — Shepherd talks to the device directly over USB HID.

- Tested on **Stream Deck MK.2** (15 keys); Original V2 uses the same protocol
- The official **Elgato Stream Deck app must be quit** first — it and Shepherd can't share the device (`osascript -e 'quit app "Elgato Stream Deck"'`)
- With several decks connected, Shepherd uses the first one. To pin a specific device by serial: `defaults write com.sadayuki-matsuno.shepherd deckSerial <serial>`

## How it works

Shepherd is a tiny AppKit app (one `NSPanel`, no Dock icon). A row's state comes from Claude Code's per-process registry (`~/.claude/sessions/`, see above), cross-checked against the cc-daemon control socket (which alone knows what a background worker is doing right now, and what a blocked one is waiting to be told). It is enriched by local `git` for branch/diff info, `gh` for PR/CI facts, the session's Claude Code transcript (model, context usage, deliverable links, pending questions), and `zellij` for jumping into / sending to zellij sessions.

## License

[MIT](LICENSE)
