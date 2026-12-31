# Alfred Voice Input

A macOS app for starting and stopping recordings with an Alfred hotkey and pasting the transcription into the active input field. Speech recognition runs on the Mac. The default engine is Apple Speech. Apple Dictation is also available in Settings.

[日本語版](README.ja.md)

## Requirements

- Apple Silicon Mac running macOS 26 or later
- Xcode 26.2 or later to build from source
- Alfred Powerpack to use the Alfred Workflow. See the [Alfred Workflow guide](https://www.alfredapp.com/help/workflows/).

## Getting started

From the repository root, run

```sh
make install
make workflow
open dist/Voice-Input.alfredworkflow
```

1. `make install` installs the app to `/Applications/AlfredVoiceInput.app`. Import the Workflow into Alfred. The Workflow includes default hotkeys: recording double-tap `⌥` (Option), cancel `⇧⌘.`, edit selection `⇧⌘E`, ask selection `⇧⌘A`, and correction `⇧⌘D`. You can change them in Alfred Preferences under Workflow → Hotkey. See [Alfred's hotkey guide](https://www.alfredapp.com/help/workflows/triggers/hotkey/).
2. Run `vs` in Alfred to open Settings. Under **Speech Recognition** (音声認識), choose a **Recognition Language** (認識言語) and a supported engine. Settings shows the model status for each engine for the selected language. If the model is not installed, select **Prepare…** (準備…) to download it, then save your settings.
3. macOS asks for microphone access on the first recording attempt. After allowing access, return to the input field and start recording again. You can also grant access in advance under **Permissions** in Settings.

The language list comes from the speech engines on the Mac. Japanese is the default language. If the optional engine fallback is enabled, it uses a ready engine for the same selected language.

To open the app without Alfred, launch it and select **Settings…** from the microphone icon in the menu bar.

## Recording and input

Place the cursor in an input field and press the recording hotkey. Press it again to stop and finalize the transcription. If text is selected when using the app's own recording shortcut, the same shortcut edits the selection instead of starting dictation. A recording can last up to 60 seconds by default; choose 30, 60, 120, 180, or 300 seconds under **Speech Recognition → Maximum Recording Length**. The setting applies to the next recording.

If a recording stops automatically at the time limit, pressing the recording hotkey again starts a new recording instead of retrieving the stopped result. Retrieve it with **Copy Last Result** in the menu bar, `voice` in Alfred, or `voice-cli record deliver --id <session id>`.

If the app where recording started is still in the foreground, Alfred pastes into the current input field. If you switch apps or use a terminal, the result is copied to the clipboard. After transcription, you can also retrieve the result from **Copy Last Result** in the menu bar or from `voice` in Alfred.

For recordings started through Alfred, AlfredVoiceInput needs microphone access. Alfred itself needs macOS permission to paste automatically. To use an app shortcut such as double-pressing the right Option key, choose it under **General** in Settings, save, and grant AlfredVoiceInput accessibility access under **Permissions**. See the [Workflow guide](alfred/README.md) for the Alfred keywords.

## Dictionary, history, and refinement

| Feature | In Settings |
| --- | --- |
| User dictionary | Open **Dictionary and Correction → Manage Dictionary…** to add, search, edit, delete, or restore terms. In the add/edit screen, you can generate and regenerate spelling variant candidates with the on-device model. When all profiles are displayed, new terms go to the global profile. Use **Dictionary Files** to import or export JSON. |
| Recognition history | Open **Input and History → Show History…** to search, view, and copy saved transcriptions. **Manage History** provides correction, reversal of approved corrections, and deletion. |
| Transcription refinement | Under **Dictionary and Correction**, enable **Refine transcriptions with Foundation Models** and save. Use **Edit…** for profile specific prompts. |
| Offline translation | Under **Dictionary and Correction**, choose a **Translation Target** (`ja` or `en`). Regular recordings are translated on-device; leave it unset to keep the original language. Profiles pinned with `vp` are not translated. |
| Selection commands | Optional Alfred hotkeys for Edit and Ask run `voice-cli record start --mode edit|ask` style commands on the current selection. Accessibility permission is required for the target app. Edit replaces the selection when it still matches; otherwise, and for Ask, the result is copied to the clipboard. |
| Automatic dictionary learning | Under **Dictionary and Correction**, enable **Automatically add corrections to the dictionary**. Off by default. A correction is auto-approved only after the same correction is seen in another session; the confirmation dialog can keep it pending with **Hold**. |
| Learned style | After submitting a Rewriting correction, choose **Extract Style Preference…** to preview and adopt a per-profile style instruction. View or delete saved instructions in **Edit…** for correction prompts. |
| Launch at login | Enable it under **General**. |

Refinement uses Apple's on-device model when it supports the selected language and is off by default. The standard prompt keeps the language of the transcript. To customize it per app, select or create a profile in the prompt editor, save the prompt, and choose **Assign This Profile to an App…**. The same assignment applies to the dictionary. A profile pinned with `vp` takes precedence. If the model is unavailable or a refinement changes protected content such as numbers or code, the original text is returned.

Dictionary learning takes effect when you approve vocabulary suggestions from a correction. The dictionary's vocabulary is provided to speech recognition as hints. Vocabulary hints and the experimental custom language model can be configured under **Dictionary and Correction**.

## Stored data

Microphone input is processed in memory. The app does not save audio files. The dictionary and recognition history are stored in a SQLite database under `~/Library/Application Support/VoiceInput/`. History is kept for seven days by default. You can disable storage globally under **Input and History** or per app under **App Settings**. Deleting history preserves approved dictionary entries.

## Development and distribution

Run `make test` to run the Swift tests. They do not require microphone access, Apple Intelligence, or model downloads. See [Build and distribution](packaging/README.md) for packaging, signing, and installation options.

## License

The project code, Workflow, and documentation are licensed under the [MIT License](LICENSE). The license text is included in the app and Workflow distributions.

Alfred, macOS frameworks and libraries, and Apple's speech and language models are subject to their respective providers' terms. The app links to macOS system libraries, and macOS downloads models when needed. See [Alfred's terms](https://www.alfredapp.com/terms/) and [Apple's software license agreements](https://www.apple.com/legal/sla/).
