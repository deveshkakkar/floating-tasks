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

## Build voice support in Floating Brain

With Xcode, Git and Rust installed, run from the repository root before opening the project.

```sh
rustup target add aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios
scripts/tinyasr/package.sh
```

Pass an existing clean checkout of the pinned revision as the first argument to reuse the trial source. The script checks the revision, model and header hashes, builds both simulator architectures and arm64 iOS, and generates the ignored .voice directory. Only the main target uses those libraries and copies the English-capable pack, Silero VAD and license files. For CI cache the generated directory keyed by package script, notices, Rust version and Xcode version. Never cache local signing files. Use a clean build when switching modes. A checkout without the generated directory supports typed capture. Verify the Voice directory and microphone description in a signed release before distribution.

With the package prepared and an iPhone simulator booted, run `scripts/tinyasr/smoke.sh` with the simulator UDID. The check synthesizes a 48 kHz voice fixture locally, feeds it through the app’s converter and streaming decoder, and checks both partial and final text. It does not request microphone permission.

Before a phone release, test permission denial, a second recording after cancellation, headset removal, a phone call, a switch to the background, and saving after relaunch offline. Check that an unfinished note never appears for a different account and that the widget and share extension contain no models.
