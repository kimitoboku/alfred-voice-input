#!/bin/zsh
set -euo pipefail

root=${0:A:h:h}
output=${1:-"$root/dist/AlfredVoiceInput.app"}
identity=${VOICE_INPUT_SIGN_IDENTITY:--}
cd "$root"

export VOICE_INPUT_RELEASE_BUILD=1
sdk=$(xcrun --sdk macosx --show-sdk-path)
swift build -c release --sdk "$sdk" --triple arm64-apple-macosx26.0
binary_dir=$(swift build -c release --sdk "$sdk" --triple arm64-apple-macosx26.0 --show-bin-path)
mkdir -p -- "${output:h}"
staging=$(mktemp -d "${output:h}/.voice-input.XXXXXXXX")
trap 'rm -rf -- "$staging"' EXIT
bundle="$staging/AlfredVoiceInput.app"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
install -m 644 "$root/packaging/VoiceInput-Info.plist" "$bundle/Contents/Info.plist"
install -m 644 "$root/LICENSE" "$bundle/Contents/Resources/LICENSE"
for lproj in "$root"/packaging/*.lproj; do
  [[ -d $lproj ]] || continue
  install -d "$bundle/Contents/Resources/${lproj:t}"
  install -m 644 "$lproj/InfoPlist.strings" "$bundle/Contents/Resources/${lproj:t}/InfoPlist.strings"
done
install -m 755 "$binary_dir/VoiceInput" "$bundle/Contents/MacOS/AlfredVoiceInput"
install -m 755 "$binary_dir/voice-cli" "$bundle/Contents/MacOS/voice-cli"

sign_args=(--force --options runtime --sign "$identity")
if [[ $identity == - ]]; then
  sign_args+=(--timestamp=none)
fi
codesign "${sign_args[@]}" "$bundle/Contents/MacOS/voice-cli"
codesign "${sign_args[@]}" --entitlements "$root/packaging/VoiceInput.entitlements" "$bundle"
codesign --verify --deep --strict "$bundle"
/usr/bin/swift "$root/packaging/publish-app.swift" "$bundle" "$output"
print -r -- "$output"
