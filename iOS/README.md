# whistle — talk to your Claude Code sessions from an iPhone

whistle is the iPhone companion to Shepherd. It shows every Mac's Shepherd board (one section per
Mac, like the HUD, titled with the Mac's Computer Name). Finished background records fold into a
collapsed "終了済み記録 N" row below each Mac's live sessions, like the HUD's archive lane; they never
show as waiting for a response, and tapping one opens its session screen rather than the voice
sheet. Tap a session, speak, check the text, and send it to that session as a new
instruction. A blocked session's question gets its answer the same way. whistle can also read a
session's question or last message aloud before you answer.

```
iPhone (whistle) ──Tailscale VPN──▶ Mac: Shepherd board port 47619 ──▶ zellij / Rex pane / cc-daemon
```

## How it connects

- The iPhone runs the official **Tailscale app**, signed in to the **same Tailscale account** as
  your Macs. whistle dials each Mac's Shepherd at `<Tailscale name or 100.x IP>:47619`.
- Each Mac admits the phone with `tailscale whois`: the peer must be the same tailnet user, and
  the node must not be tagged. That is the same check the Macs use with each other. Reading and
  sending use the same check. The Mac shows no approval dialog per device.
- In whistle's Settings, enter one Mac (its MagicDNS name such as `studio.tail1234.ts.net`, or its
  `100.x` IP; add `:port` only if you changed it). That Mac's `peers` answer adds the other Macs it
  watches.
- The protocol (`list` / `subscribe` / `peers` / `send`) is specified once, in
  `Sources/BoardProtocol.swift`.

## Build and run (needs a Mac with Xcode)

1. Install Xcode 26 or later. The on-device model needs the iOS 26 SDK; the app itself runs on
   iOS 17 and later.
2. `brew install xcodegen`, then in this directory: `xcodegen`. This writes `Whistle.xcodeproj`.
3. Open `Whistle.xcodeproj`. In **Signing & Capabilities**, choose your team. Change the bundle ID
   from `com.example.whistle` to one you own, in `project.yml` (`PRODUCT_BUNDLE_IDENTIFIER`) or in
   Xcode.
4. Run it on your iPhone. On first use, allow the microphone and speech recognition.

Why XcodeGen and not a `.swiftpm` app package: the project is one small YAML file in git instead of
an `.xcodeproj`. The Info.plist usage strings and the weak link of FoundationModels are ordinary
build settings there. The plain `WhistleCore/` sources compile with the macOS `swiftc` for tests.

## Layout

| Path | What |
|---|---|
| `WhistleCore/` | Pure Swift (Foundation, plus Network.framework in `BoardLink.swift`). Board protocol decoding, line framing, request lines, host list parsing, the connection state machine, read-aloud fallback text, and the on-device model prompts (`Prompts.swift`). |
| `Whistle/` | The SwiftUI app: board list, session screen, voice sheet, settings, `SpeechRecognizer` / `Speaker`, and `OnDeviceAI` (the model calls). |
| `CoreTests/` | WhistleCore tests. `fixtures/` is written by the Mac suite from Shepherd's own encoder (`SHEPHERD_WRITE_FIXTURES=1 ./test.sh`), and `./test.sh` fails while it is stale. The two sides can't drift apart. |
| `test-core.sh` | Runs the WhistleCore tests with the macOS `swiftc` (no Xcode needed). It then typechecks the app UI against the macOS 26 SDK. That catches API mistakes, but it is not an iOS build. |

## On-device AI (Apple Intelligence, iOS 26+)

whistle uses Apple's on-device model (`FoundationModels`, `SystemLanguageModel` /
`LanguageModelSession`) for two steps. Both are gated on `SystemLanguageModel.default.availability`
and on Japanese locale support.

1. **Read aloud.** Before `AVSpeechSynthesizer` speaks, the model rewrites the question or last
   message into a few spoken Japanese sentences. It leaves out code, paths, URLs, tables and
   markdown, and keeps technical terms.
2. **Clean up before sending.** After you dictate, the model fixes recognition errors, removes
   fillers, and adds punctuation. The cleaned text appears in an editable field next to the raw
   transcript. Nothing is sent until you tap Send.

The AI steps run only when the speech locale is ja-JP, because the prompts are Japanese.

When the model can't be used (iOS older than 26, device not eligible, Apple Intelligence off, model
still downloading, a locale other than ja-JP, or the setting is off), whistle falls back. Read-aloud speaks the text with
markdown stripped, cut at a sentence end (about 200 characters). Sending uses the raw transcript.
A one-line reason is shown either way. The prompts live in `WhistleCore/Prompts.swift`, so they are
easy to tune. FoundationModels is weak-linked (`OTHER_LDFLAGS` in `project.yml`), and every use is
behind `#available(iOS 26)`.

## What a session accepts

The Mac decides where text can go, and refuses the rest with a reason. These sessions accept text:

- a Rex pane (`rex send` + Enter)
- a single-pane zellij session, or a zellij pane while a client is attached (write-chars + Enter)
- a live background worker (the cc-daemon `reply` op). This is verified for answering a blocked
  worker. Whether a worker that isn't blocked takes a new instruction this way has not been
  measured yet; if the daemon refuses, whistle shows the error.

The phone waits up to 75 s for a send's result (`sendRequestTimeout` explains the Mac's worst
case). A timeout means the text may still have been delivered, so check the session before
resending.

These do not: VS Code sessions, plain terminals, subagent cards, and finished background records.
Line breaks become spaces, other control characters are refused, and text is limited to 4000
characters.

## Tests

```sh
iOS/test-core.sh        # WhistleCore tests + UI typecheck (macOS)
./test.sh               # the Mac suite, including the send op and the fixture check
```
