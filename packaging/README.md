# Build and distribution

On an Apple Silicon Mac with Xcode 26.2 or later, run these commands from the repository root.

| Command | Output or action |
| --- | --- |
| `make` | Build the app and Workflow in `dist/`. |
| `make app` | Build `dist/AlfredVoiceInput.app`. |
| `make workflow` | Build `dist/Voice-Input.alfredworkflow`. |
| `make install` | Build and copy the app to `/Applications/AlfredVoiceInput.app`. Repeating the command updates the app. |
| `make reinstall` | Build, quit the running app, reset Accessibility permission, reinstall, and relaunch (for ad-hoc signed development builds). |
| `make test` | Run the Swift tests. |

Open `dist/Voice-Input.alfredworkflow` to import it into Alfred. See the [project README](../README.md) for initial setup.

## Installation directory and signing

Use `INSTALL_DIR` to install elsewhere.

```sh
make install INSTALL_DIR="$HOME/Applications"
```

The app is ad hoc signed by default. Set `VOICE_INPUT_SIGN_IDENTITY` to use a signing certificate. If the signature changes, macOS may ask you to grant microphone or other permissions again.

## Distribution licenses

The repository's [LICENSE](../LICENSE) is included as `Contents/Resources/LICENSE` in the app and as `LICENSE` at the root of the Workflow archive. The app contains the `AlfredVoiceInput` and `voice-cli` executables. The Workflow contains Alfred configuration and scripts.
