#!/bin/sh
# Builds a small harness from the app's voice sources and runs it on macOS 27.
#   scripts/voice-check.sh            synthesised phrases through the recogniser and interpreter
#   scripts/voice-check.sh mic        speaks a phrase through the speakers and records it from the mic
#   scripts/voice-check.sh mic "Pause"
# The mic check needs microphone access for the terminal app; macOS asks the first time.
set -eu
cd "$(dirname "$0")/.."
out="${TMPDIR:-/tmp}/roam-voice-check"
mkdir -p "$out"
xcrun swiftc -O -target arm64-apple-macos27.0 -module-name VoiceCheck -o "$out/voice-check" \
    scripts/voice-check/main.swift \
    Roam/Voice/SpeechRecognizer.swift \
    Roam/Voice/VoiceAudioCapture.swift \
    Roam/Voice/VoiceInterpreter.swift \
    Roam/Voice/VoicePhrasebook.swift \
    Roam/Voice/VoiceRecipes.swift \
    Roam/Voice/VoiceEvents.swift \
    Shared/Models/RemoteButton.swift
mode="${1:-files}"
shift || true
exec "$out/voice-check" "$mode" "$out" "$@"
