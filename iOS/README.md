# Shepherd for iPhone — talk to your Claude Code sessions from an iPhone

Shepherd for iPhone is the iPhone companion to Shepherd. It shows every Mac's Shepherd board (one section per
Mac, like the HUD, titled with the Mac's Computer Name). Finished background records fold into a
collapsed "終了済み記録 N" row below each Mac's live sessions, like the HUD's archive lane; they never
show as waiting for a response, and tapping one opens its session screen rather than the voice
sheet. Tap a session and tap 話しはじめる once: the app listens, reads your words back, sends them
on a spoken "はい", and then reads that session's answer or question aloud — hands-free, with the
phone in a pocket and the screen locked (see "Hands-free mode"). You can also edit the text and tap
Send yourself. A blocked session's question gets its answer the same way.

```
iPhone app ──────Tailscale VPN──▶ Mac: Shepherd board port 47619 ──▶ zellij / Rex pane / cc-daemon
```

## How it connects

- The iPhone runs the official **Tailscale app**, signed in to the **same Tailscale account** as
  your Macs. The app dials each Mac's Shepherd at `<Tailscale name or 100.x IP>:47619`.
- Each Mac admits the phone with `tailscale whois`: the peer must be the same tailnet user, and
  the node must not be tagged. That is the same check the Macs use with each other. Reading and
  sending use the same check. The Mac shows no approval dialog per device.
- In the app's Settings, enter one Mac (its MagicDNS name such as `studio.tail1234.ts.net`, or its
  `100.x` IP; add `:port` only if you changed it). That Mac's `peers` answer adds the other Macs it
  watches.
- The protocol (`list` / `subscribe` / `peers` / `send`) is specified once, in
  `Sources/BoardProtocol.swift`.

## Build and run (needs a Mac with Xcode)

1. Install Xcode 26 or later. The on-device model needs the iOS 26 SDK; the app itself runs on
   iOS 17 and later.
2. `brew install xcodegen`, then in this directory: `xcodegen`. This writes `ShepherdPhone.xcodeproj`.
3. Open `ShepherdPhone.xcodeproj`. In **Signing & Capabilities**, choose your team. Change the bundle ID
   from `com.example.shepherd.phone` to one you own, in `project.yml` (`PRODUCT_BUNDLE_IDENTIFIER`) or in
   Xcode.
4. Run it on your iPhone. On first use, allow the microphone and speech recognition.

Why XcodeGen and not a `.swiftpm` app package: the project is one small YAML file in git instead of
an `.xcodeproj`. The Info.plist usage strings and the weak link of FoundationModels are ordinary
build settings there. The plain `PhoneCore/` sources compile with the macOS `swiftc` for tests.

## Layout

| Path | What |
|---|---|
| `PhoneCore/` | Pure Swift (Foundation, plus Network.framework in `BoardLink.swift`). Board protocol decoding, line framing, request lines, host list parsing, the connection state machine, read-aloud fallback text, the on-device model prompts (`Prompts.swift`), and the hands-free mode's state machine and Japanese command parsing (`HandsFree.swift`). |
| `ShepherdPhone/` | The SwiftUI app: board list, session screen, voice sheet, settings, `Speaker` (read aloud), `HandsFreeSession` (the hands-free mode's audio: recognition, speech, headset button), and `OnDeviceAI` (the model calls). |
| `CoreTests/` | PhoneCore tests. `fixtures/` is written by the Mac suite from Shepherd's own encoder (`SHEPHERD_WRITE_FIXTURES=1 ./test.sh`), and `./test.sh` fails while it is stale. The two sides can't drift apart. |
| `test-core.sh` | Runs the PhoneCore tests with the macOS `swiftc` (no Xcode needed). It then typechecks the app UI against the macOS 26 SDK. That catches API mistakes, but it is not an iOS build. |

## On-device AI (Apple Intelligence, iOS 26+)

The app uses Apple's on-device model (`FoundationModels`, `SystemLanguageModel` /
`LanguageModelSession`) for two steps. Both are gated on `SystemLanguageModel.default.availability`
and on Japanese locale support.

1. **Read aloud.** Before `AVSpeechSynthesizer` speaks, the model rewrites the question or last
   message into a few spoken Japanese sentences. It leaves out code, paths, URLs, tables and
   markdown, and keeps technical terms.
2. **Clean up before sending.** After you dictate, the model fixes recognition errors, removes
   fillers, and adds punctuation. The cleaned text appears in an editable field next to the raw
   transcript, and is what hands-free mode reads back. Nothing is sent until you say yes to the
   readback or tap Send.

The AI steps run only when the speech locale is ja-JP, because the prompts are Japanese.

When the model can't be used (iOS older than 26, device not eligible, Apple Intelligence off, model
still downloading, a locale other than ja-JP, or the setting is off), the app falls back. Read-aloud speaks the text with
markdown stripped, cut at a sentence end (about 200 characters). Sending uses the raw transcript.
A one-line reason is shown either way. The prompts live in `PhoneCore/Prompts.swift`, so they are
easy to tune. FoundationModels is weak-linked (`OTHER_LDFLAGS` in `project.yml`), and every use is
behind `#available(iOS 26)`.

## Hands-free mode

The voice sheet's 話しはじめる starts hands-free mode for the session that is open, and only for
it: no other session is ever announced. The sheet shows "ハンズフリー中" with a 終了 button while
it runs. After that one tap, nothing needs touching:

1. **Listen.** A short system sound marks the start and the end of listening. Speak; a pause of
   about 1.5 s with no new words ends the utterance ("話し終わった" on screen does the same).
2. **Confirm.** The dictation is cleaned by the on-device model (or used raw) and read back:
   「『…』を<session>に送ります。いいですか？」. Only a clear yes (はい / うん / 送って / お願い /
   OK …) sends, and only when the whole reply is yes words (「うん、送って」 yes; 「ええと」 or
   「それでは困る」 not). No (いいえ / 違う / やり直し / 待って / やめて, anywhere in the reply) goes back
   to listening. Silence or anything unclear
   does **not** send: the app says 「送信をやめました」 and waits. The cleaned text also appears in
   the editable field, so you can still fix it and tap Send.
3. **Watch.** After sending, the app follows that session on the board. When it finishes (leaves
   working for idle) it reads a short summary of the last message; when it asks something it reads
   the question with its numbered options; on an error it says so. After each announcement it
   listens for about 12 s, so you can answer right away; if you say nothing it waits quietly for the
   session's next change.
4. **Speak up any time.** The headset / AirPods play-pause button opens a listening window (as
   does 話す on screen). 「終わり」/「終了」 while listening ends the mode;
   「もう一度」/「読んで」 re-reads the last announcement (or, while confirming, the readback).

It keeps working with the screen locked: the app has the `audio` background mode, and for the
whole mode the audio session (`.playAndRecord`, Bluetooth HFP, speaker by default) stays active
with the microphone running, which is what keeps iOS from suspending it. The microphone audio goes
to the recognizer only inside a listening window — each window is its own recognition request,
on-device when the locale supports it — and never while the app is speaking, so it can't hear
itself. The board subscription stays open in the background meanwhile. 終了, 「終わり」, or closing
the sheet stops the audio, the recognition and the headset button handling.

The session is not mixable, so music or a podcast pauses while the mode is on; that is what makes
the app the Now Playing app that receives the headset button. The logic (states, commands, which
change of the row is announced) is `PhoneCore/HandsFree.swift`, tested on the Mac; the audio is
`ShepherdPhone/HandsFreeSession.swift`.

**Needs a real iPhone to verify** (the simulator can't): listening and speaking with the screen
locked and the app in the background, over minutes of quiet waiting; whether the AirPods / headset
button reaches the app while the microphone is in use over Bluetooth HFP (iOS may keep the button
for the call-style route — if it doesn't arrive, use 話す on screen or wait for the next
announcement's listening window); the earcons during recording; on-device recognition's
end-of-speech behaviour in Japanese (it may report "no speech" early in a quiet window, which closes
the window as silence); recovery after a phone call or Siri interrupts the audio, and after AirPods
connect or disconnect mid-mode; and how well the yes / no words are recognised outdoors.

## What a session accepts

The Mac decides where text can go, and refuses the rest with a reason. These sessions accept text:

- a Rex pane (`rex send` + Enter)
- a single-pane zellij session, or a zellij pane while a client is attached (write-chars + Enter)
- a live background worker (the cc-daemon `reply` op). This is verified for answering a blocked
  worker. Whether a worker that isn't blocked takes a new instruction this way has not been
  measured yet; if the daemon refuses, the app shows the error.

The phone waits up to 75 s for a send's result (`sendRequestTimeout` explains the Mac's worst
case). A timeout means the text may still have been delivered, so check the session before
resending.

These do not: VS Code sessions, plain terminals, subagent cards, and finished background records.
Line breaks become spaces, other control characters are refused, and text is limited to 4000
characters.

## Tests

```sh
iOS/test-core.sh        # PhoneCore tests + UI typecheck (macOS)
./test.sh               # the Mac suite, including the send op and the fixture check
```
