# VoiceTrial

This is a separate development app for testing [TinyASR](https://github.com/dkaraush/tinyasr) on an iPhone. It has no account, AWS connection or task permissions. Keep the model, fixtures and signing files outside this repository. Check license and attribution requirements before redistributing any binaries.

Use Xcode, Rust with the aarch64-apple-ios target, Ruby xcodeproj and the macOS Samantha voice. From the repository root, with DEVELOPMENT_TEAM set to the signing team, run

```sh
work=$(mktemp -d)
git clone --depth 1 --filter=blob:none --no-checkout https://github.com/dkaraush/tinyasr "$work/src"
git -C "$work/src" fetch --depth 1 origin c2e03f26442ab2e4b9e14c3919a85eede2f86d84
git -C "$work/src" sparse-checkout set --no-cone '/Cargo.toml' '/src/' '/include/' '/models/en-es-it-pt.tzf.gz' '/models/silero_vad.onnx.gz' '/LICENSE'
git -C "$work/src" checkout --detach FETCH_HEAD
(cd "$work/src" && IPHONEOS_DEPLOYMENT_TARGET=17.0 cargo build --release --features c-api --target aarch64-apple-ios)
bash scripts/tinyasr/prepare.sh "$work"
xcodebuild -project "$work/VoiceTrial.xcodeproj" -scheme VoiceTrial -configuration Release -destination 'generic/platform=iOS' -derivedDataPath "$work/out" -allowProvisioningUpdates DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM" build
xcrun devicectl device install app --device "$DEVICE" "$work/out/Build/Products/Release-iphoneos/VoiceTrial.app"
```

Set DEVICE to the paired device identifier before installation. Open VoiceTrial and tap Record. Allow microphone access, wait for Listening, then stop within 45 seconds. Transcription happens after stop. The temporary WAV is removed after reading and any leftover file is cleared at next launch. The displayed transcript stays in memory. Use non-sensitive samples.

For synthetic tests only, add `--benchmark` to the Xcode scheme launch arguments. It processes four prerecorded synthetic English notes three times at full speed and once paced in 100 ms blocks. Only these fixture results are written to Documents/hints.json. First partial timing is meaningful only on paced rows. Manual recordings never enter that report.

## iPhone 15 Pro trial

English in the en-es-it-pt INT4 pack with Silero VAD, two threads and beam width four. Across four distinct synthetic clips, initial outputs read “Raspberry pie”, “test flight” and “film roles”. Default context biasing with project names left those errors unchanged. The ordinary reminder to call Dad was transcribed correctly. On the paced pass first partials arrived after 743–825 ms and finalization took 80–101 ms. Model loading took 428 and 591 ms across two runs. Peak process RSS was about 103–122 MiB. These are development measurements, not a battery test or real speech accuracy estimate. Compare natural speech and background noise with Apple on-device recognition before choosing an engine.
