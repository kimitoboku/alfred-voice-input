#!/bin/zsh

# Build the Alfred import artifact. The Swift app and voice-cli are distributed
# separately because Alfred must not own microphone permissions or ASR state.

set -euo pipefail

ROOT=${0:A:h:h}
ALFRED_DIR="$ROOT/alfred"
OUTPUT=${1:-"$ROOT/dist/Voice-Input.alfredworkflow"}
OUTPUT=${OUTPUT:A}

if [[ ! -f "$ALFRED_DIR/info.plist" ]]; then
  print -u2 -- "Missing Alfred workflow info.plist"
  exit 1
fi
/usr/bin/plutil -lint "$ALFRED_DIR/info.plist" >/dev/null

for script in "$ALFRED_DIR"/scripts/*; do
  [[ -f "$script" ]] || continue
  /bin/zsh -n "$script"
done

output_dir=${OUTPUT:A:h}
/bin/mkdir -p "$output_dir"
staging=$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/voice-input-workflow.XXXXXX")
trap 'rm -rf "$staging"' EXIT

/bin/cp "$ALFRED_DIR/info.plist" "$staging/info.plist"
/bin/cp "$ROOT/LICENSE" "$staging/LICENSE"
/bin/cp -R "$ALFRED_DIR/scripts" "$staging/scripts"
if [[ -f "$ALFRED_DIR/README.md" ]]; then
  /bin/cp "$ALFRED_DIR/README.md" "$staging/README.md"
fi

for script in "$staging"/scripts/*; do
  /bin/chmod 755 "$script"
done

rm -f "$OUTPUT"
(cd "$staging" && /usr/bin/zip -q -r "$OUTPUT" .)

print -r -- "Built $OUTPUT"
/usr/bin/shasum -a 256 "$OUTPUT"
