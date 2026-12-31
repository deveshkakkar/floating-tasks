#!/bin/sh
set -eu
voice="$SRCROOT/.voice"
dest="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/Voice"
if [ -d "$voice" ]; then
    test -s "$voice/$PLATFORM_NAME/libtinyasr.a"
    test -s "$voice/include/module.modulemap"
    mkdir -p "$dest"
    for asset in english.tzf silero.onnx TinyASR-License.txt Silero-License.txt; do
        test -s "$voice/Voice/$asset"
        cp "$voice/Voice/$asset" "$dest/"
    done
else
    rm -rf "$dest"
fi
