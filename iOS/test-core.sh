#!/bin/bash
# WhistleCore tests on this Mac (no Xcode / iOS SDK needed): compiles iOS/WhistleCore with the
# macOS swiftc and runs iOS/CoreTests. The snapshot / result fixtures they decode are written and
# checked by the Mac suite (../test.sh, "whistle fixtures"), so the two sides can't drift apart.
#
# Then typechecks the app UI (iOS/Whistle) against the macOS SDK — SwiftUI, Speech, AVFoundation
# and FoundationModels exist there too; the few iOS-only calls are behind `#if os(iOS)`. That is a
# typecheck, not an iOS build: build and run the app itself in Xcode (iOS/README.md).
set -eu
cd "$(dirname "$0")"
mkdir -p build
swiftc -swift-version 5 WhistleCore/*.swift CoreTests/*.swift -o build/whistle-core-tests
./build/whistle-core-tests
if [ "${SKIP_UI_TYPECHECK:-}" = "" ]; then
  # A macOS 26 SDK: from the 27 SDK on, SwiftUI's @State is a macro whose plugin (SwiftUIMacros)
  # ships only with Xcode, so the Command Line Tools can't expand it.
  SDK=$(ls -d /Library/Developer/CommandLineTools/SDKs/MacOSX26*.sdk 2>/dev/null | sort | tail -1 || true)
  if [ -n "$SDK" ]; then
    swiftc -sdk "$SDK" -swift-version 5 -parse-as-library -typecheck -target arm64-apple-macos26.0 \
      WhistleCore/*.swift Whistle/*.swift
    echo "UI typecheck (macOS SDK $(basename "$SDK")) OK"
  else
    echo "UI typecheck skipped: no macOS 26 SDK in the Command Line Tools"
  fi
fi
