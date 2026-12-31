#!/bin/bash
# Verify the production converter and decoder without microphone access.
set -euo pipefail
cd "$(dirname "$0")/../.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
say -v Samantha -o "$tmp/input.aiff" 'Remind me to call Dad tomorrow morning.'
afconvert -f WAVE -d LEF32@48000 -c 1 "$tmp/input.aiff" "$tmp/input.wav"
cp FloatingBrain/VoiceCapture.swift "$tmp/main.swift"
cat >>"$tmp/main.swift" <<'SWIFT'

let audio = try AVAudioFile(forReading: URL(fileURLWithPath: CommandLine.arguments[1]))
let recognizer = try VoiceDecoder(bundle: Bundle(url: URL(fileURLWithPath: CommandLine.arguments[2]))!)
private let resampler = try SpeechConverter(audio.processingFormat)
let block = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 4096)!
var partial = false
while audio.framePosition < audio.length {
    try audio.read(into: block, frameCount: 4096)
    guard block.frameLength > 0 else { break }
    let text = try recognizer.push(resampler.samples(from: block))
    if !text.isEmpty { partial = true }
}
let transcript = try recognizer.finish()
print(transcript)
precondition(partial && transcript.lowercased().contains("call dad tomorrow morning"))
SWIFT
xcrun --sdk iphonesimulator swiftc -sdk "$(xcrun --sdk iphonesimulator --show-sdk-path)" \
    -target "$(uname -m)-apple-ios17.0-simulator" -I .voice/include -L .voice/iphonesimulator \
    "$tmp/main.swift" -o "$tmp/smoke"
xcrun simctl spawn "${1:-booted}" "$tmp/smoke" "$tmp/input.wav" "$PWD/.voice"
