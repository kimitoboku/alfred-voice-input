# ビルドと配布

[English](README.md)

Apple Silicon Mac の Xcode 26.2 以降で、リポジトリのルートから実行します。

| コマンド | 出力または操作 |
| --- | --- |
| `make` | アプリと Workflow を `dist/` に生成 |
| `make app` | `dist/AlfredVoiceInput.app` を生成 |
| `make workflow` | `dist/Voice-Input.alfredworkflow` を生成 |
| `make install` | アプリをビルドして `/Applications/AlfredVoiceInput.app` にコピー。再実行で更新 |
| `make reinstall` | ビルド、実行中アプリの終了、アクセシビリティ許可のリセット、インストール、再起動をまとめて実行（ad-hoc 署名の開発用） |
| `make test` | Swift のテストを実行 |

Workflow は `dist/Voice-Input.alfredworkflow` を開いて Alfred にインポートします。初回設定は [プロジェクトの README](../README.ja.md) を参照してください。

## インストール先と署名

標準以外の場所にコピーするには `INSTALL_DIR` を指定します。

```sh
make install INSTALL_DIR="$HOME/Applications"
```

アプリは既定で ad hoc 署名します。署名証明書を使用する場合は `VOICE_INPUT_SIGN_IDENTITY` を指定します。署名が変わると macOS がマイクなどの権限の再許可を求めることがあります。

## 配布物のライセンス

リポジトリ直下の [LICENSE](../LICENSE) を、アプリの `Contents/Resources/LICENSE` と Workflow アーカイブ直下の `LICENSE` に同梱します。アプリに含まれる実行ファイルは `AlfredVoiceInput` と `voice-cli` です。Workflow には Alfred 用の設定とスクリプトが入ります。
