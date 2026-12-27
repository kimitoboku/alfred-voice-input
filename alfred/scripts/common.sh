#!/bin/zsh

# Common helpers for the Voice Input Alfred workflow. Alfred invokes workflow
# scripts with a small, non-login PATH, so resolution is intentionally explicit.

set -euo pipefail

WORKFLOW_DIR=${WORKFLOW_DIR:-${0:A:h:h}}

ui_is_japanese() {
  local preferred
  preferred=$(/usr/bin/defaults read -g AppleLanguages 2>/dev/null \
    | /usr/bin/awk -F'"' 'NF > 1 { print $2; exit }' || true)
  if [[ -n $preferred ]]; then
    [[ ${preferred%%[-_@]*} == ja ]]
    return
  fi
  local locale=${LC_ALL:-${LANG:-}}
  [[ ${locale%%[._@-]*} == ja ]]
}

ui_text() {
  if ui_is_japanese; then
    print -r -- "$1"
  else
    print -r -- "$2"
  fi
}

resolve_cli() {
  if [[ -n ${VOICE_INPUT_CLI:-} && -x ${VOICE_INPUT_CLI} ]]; then
    print -r -- "$VOICE_INPUT_CLI"
    return 0
  fi

  local candidates=(
    "$WORKFLOW_DIR/bin/voice-cli"
    "$WORKFLOW_DIR/../../bin/voice-cli"
    "/Applications/AlfredVoiceInput.app/Contents/MacOS/voice-cli"
    "$HOME/Applications/AlfredVoiceInput.app/Contents/MacOS/voice-cli"
    "/Applications/VoiceInput.app/Contents/MacOS/voice-cli"
    "$HOME/Applications/VoiceInput.app/Contents/MacOS/voice-cli"
  )
  local candidate
  for candidate in $candidates; do
    if [[ -x $candidate ]]; then
      print -r -- "$candidate"
      return 0
    fi
  done

  if (( $+commands[voice-cli] )); then
    command -v voice-cli
    return 0
  fi
  return 1
}

cli_path() {
  local cli_executable
  if ! cli_executable=$(resolve_cli); then
    print -u2 -- "$(ui_text "Voice Input CLI が見つかりません。VOICE_INPUT_CLI を設定するか、AlfredVoiceInput.app をインストールしてください。" "Voice Input CLI was not found. Set VOICE_INPUT_CLI or install AlfredVoiceInput.app.")"
    return 127
  fi
  print -r -- "$cli_executable"
}

run_cli() {
  local cli_executable
  if ! cli_executable=$(cli_path); then
    return 127
  fi
  command "$cli_executable" "$@"
}

script_filter() {
  local result
  if result=$(run_cli "$@" --format alfred) || [[ -n $result ]]; then
    print -r -- "$result"
  else
    print -r -- "$(ui_text '{"items":[{"title":"AlfredVoiceInput.app を起動してください","valid":false}]}' '{"items":[{"title":"Please launch AlfredVoiceInput.app","valid":false}]}')"
  fi
}

gui_action() {
  local result
  if ! result=$(run_cli "$@" 2>&1); then
    print -r -- "$result"
  fi
}

record_action() {
  local result delivery
  if [[ ${VOICE_INPUT_HANDOFF:-} != 1 ]]; then
    if ! result=$(run_cli "$@" 2>&1); then
      print -r -- "$result"
      return
    fi
    delivery=$(print -rn -- "$result" | /usr/bin/plutil -extract delivery raw -o - - 2>/dev/null || true)
    if [[ $delivery == clipboard ]]; then
      print -r -- "$(ui_text "認識結果をクリップボードへコピーしました。" "Copied the transcription to the clipboard.")"
    fi
    return
  fi
  if result=$(run_cli "$@" --format alfred-action) || [[ -n $result ]]; then
    print -r -- "$result"
  else
    print -r -- "$(ui_text '{"alfredworkflow":{"arg":"AlfredVoiceInput.app を起動できませんでした。","variables":{"voice_input_delivery":"notice"}}}' '{"alfredworkflow":{"arg":"Could not launch AlfredVoiceInput.app.","variables":{"voice_input_delivery":"notice"}}}')"
  fi
}
