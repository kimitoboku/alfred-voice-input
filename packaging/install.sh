#!/bin/zsh
set -euo pipefail

root=${0:A:h:h}
app_source=${1:-"$root/dist/AlfredVoiceInput.app"}
workflow=${2:-}
install_dir=${VOICE_INPUT_INSTALL_DIR:-/Applications}
app_dest="$install_dir/AlfredVoiceInput.app"

if [[ ! -d $app_source ]]; then
  print -u2 -- "Build AlfredVoiceInput.app first."
  exit 2
fi

# An explicit second argument preserves the standalone workflow installer.
workflow_stage=
if [[ -n $workflow ]]; then
  workflow_root="$HOME/Library/Application Support/Alfred/Alfred.alfredpreferences/workflows"
  workflow_dest="$workflow_root/com.kimitoboku.alfred.voice-input"
  if [[ -e $workflow_dest || -L $workflow_dest ]]; then
    print -u2 -- "The Alfred workflow is already installed."
    exit 1
  fi
  /usr/bin/unzip -tq "$workflow" >/dev/null
  /bin/mkdir -p -- "$workflow_root"
  workflow_stage=$(/usr/bin/mktemp -d "$workflow_root/.alfred-voice-input.XXXXXXXX")
fi
stage=
cleanup() {
  if [[ -n $stage ]]; then rm -rf -- "$stage"; fi
  if [[ -n $workflow_stage ]]; then rm -rf -- "$workflow_stage"; fi
}
trap cleanup EXIT
if [[ -n $workflow ]]; then
  /usr/bin/unzip -q "$workflow" -d "$workflow_stage/workflow"
  /usr/bin/plutil -lint "$workflow_stage/workflow/info.plist"
fi

/usr/bin/codesign --verify --deep --strict "$app_source"
/bin/mkdir -p -- "$install_dir"
stage=$(/usr/bin/mktemp -d "$install_dir/.alfred-voice-input.XXXXXXXX")
staged_app="$stage/AlfredVoiceInput.app"
/usr/bin/ditto "$app_source" "$staged_app"
/usr/bin/codesign --verify --deep --strict "$staged_app"
/usr/bin/swift "$root/packaging/publish-app.swift" "$staged_app" "$app_dest"
print -r -- "Installed $app_dest"
if [[ -n $workflow ]]; then
  /bin/mv -n -- "$workflow_stage/workflow" "$workflow_dest"
  [[ ! -d "$workflow_stage/workflow" ]]
  print -r -- "Installed $workflow_dest"
fi

installed_os=$(/usr/bin/sw_vers -productVersion)
minimum_os=$(/usr/bin/plutil -extract LSMinimumSystemVersion raw -o - "$app_dest/Contents/Info.plist")
autoload -Uz is-at-least
if ! is-at-least "$minimum_os" "$installed_os"; then
  print -u2 -- "AlfredVoiceInput.app requires macOS $minimum_os or later. This Mac runs macOS $installed_os."
fi
