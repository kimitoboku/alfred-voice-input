# Voice Input for Alfred

[日本語版](https://github.com/kimitoboku/alfred-voice-input/blob/main/alfred/README.ja.md)

The Workflow asks `AlfredVoiceInput.app` to record and transcribe audio. It requires an Apple Silicon Mac, macOS 26 or later, and Alfred Powerpack.

Install `AlfredVoiceInput.app` in `/Applications` or `~/Applications`, then open `Voice-Input.alfredworkflow` to import it into Alfred. Assign a recording hotkey in Alfred Preferences. Run `vs` to open Settings, choose a recognition language and engine, and check the model status. Select **Prepare…** to download a missing model, then save. Japanese is the default language. See [installation and settings](https://github.com/kimitoboku/alfred-voice-input) for details.

| Alfred | Action |
| --- | --- |
| Recording hotkey (default double-tap `⌥`) | Start recording. Press again to stop and insert the result. |
| Cancel hotkey (default `⇧⌘.`) | Cancel recording or recognition in progress. |
| Edit selection hotkey (default `⇧⌘E`) | Speak an instruction to edit the selected text. Replaces the selection when it still matches; otherwise copies to the clipboard. |
| Ask selection hotkey (default `⇧⌘A`) | Speak a question about the selected text. Copies the answer to the clipboard. |
| Correction hotkey (default `⇧⌘D`) | Correct the most recent saved transcription. |
| `voice` | Check recording status, start, stop, cancel, or copy a result. |
| `vd` | Search the dictionary. Return edits an entry and Option+Return confirms disabling it. |
| `va` or `va <word>` | Register a word. |
| `vh` | Search history. Return copies an entry and Option+Return opens correction. |
| `vc` | Correct the most recent transcription. |
| `vp` | Select a dictionary profile or return to automatic selection. |
| `vs` | Open Settings. |

If macOS requests microphone permission on the first recording attempt, allow it, return to the input field, and start recording again. When the same app is in the foreground, Alfred uses Copy to Clipboard to paste into the input field. If focus moves to another app, or when using a terminal, the result is copied to the clipboard. Alfred needs macOS permission for automatic pasting.

For development, set the Workflow variable `VOICE_INPUT_CLI` to the absolute path of `voice-cli`. `VOICE_INPUT_PROFILE` limits the `vd` search to a profile. Select the recording profile with `vp` or in the app's settings.

The included `LICENSE` applies to the Workflow configuration and scripts.
