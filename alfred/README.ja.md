# Voice Input for Alfred

[English](https://github.com/kimitoboku/alfred-voice-input/blob/main/alfred/README.md)

Workflow は `AlfredVoiceInput.app` に録音・文字起こしを依頼します。Apple Silicon Mac、macOS 26 以降、Alfred Powerpack が必要です。

`AlfredVoiceInput.app` を `/Applications` または `~/Applications` にインストールし、`Voice-Input.alfredworkflow` を開いて Alfred にインポートします。Alfred Preferences で録音用の Hotkey を割り当てます。Alfred の `vs` で設定を開き、「音声認識」で認識言語とエンジンを選び、モデルの状態を確認します。未準備なら「準備…」を押してダウンロードし、保存します。既定の言語は日本語です。[インストールと設定の詳細](https://github.com/kimitoboku/alfred-voice-input/blob/main/README.ja.md)

| Alfred | 操作 |
| --- | --- |
| 録音ホットキー（既定 `⌥` の2回押し） | 録音を開始。もう一度押すと録音を止めて結果を入力 |
| キャンセルホットキー（既定 `⇧⌘.`） | 録音中または認識中の操作をキャンセル |
| 選択編集ホットキー（既定 `⇧⌘E`） | 選択テキストへの編集指示を発話。選択範囲が一致すれば置換し、一致しない場合はクリップボードへコピー |
| 選択質問ホットキー（既定 `⇧⌘A`） | 選択テキストへの質問を発話。回答をクリップボードへコピー |
| 訂正ホットキー（既定 `⇧⌘D`） | 直前の保存済み認識結果を訂正 |
| `voice` | 録音状態の確認、開始・停止・キャンセル、結果のコピー |
| `vd` | 辞書を検索。Return で編集、Option+Return で無効化 |
| `va` または `va <単語>` | 単語を登録 |
| `vh` | 履歴を検索。Return で再コピー、Option+Return で訂正 |
| `vc` | 直前の認識結果を訂正 |
| `vp` | 辞書プロファイルを選択、または自動選択に戻す |
| `vs` | 設定を開く |

初回の録音操作でマイクの許可を求められたら、許可してから入力先に戻って、もう一度録音を開始します。同じアプリが前面にあるときは、Alfred の Copy to Clipboard で入力欄へ貼り付けます。フォーカスが別のアプリに移った場合やターミナルではクリップボードへコピーします。Alfred 本体に自動貼り付けの許可が必要です。

開発時は Workflow の変数 `VOICE_INPUT_CLI` に `voice-cli` の絶対パスを指定できます。`VOICE_INPUT_PROFILE` は `vd` の検索対象を絞り込みます。録音時のプロファイルは `vp` またはアプリの設定で選択します。

Workflow に同梱の `LICENSE` は、Workflow の設定とスクリプトに適用されます。
