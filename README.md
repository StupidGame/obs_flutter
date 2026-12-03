# OBS Flutter

Android、iOS、Windows、Linux、macOS で、カメラや画面を使って配信・録画する Flutter アプリです。Android は RootEncoder、iOS は HaishinKit、デスクトップは FFmpeg で映像を処理します。

## インストール

- **Android 8.0 以降**では、[Actions の Build OBS Flutter](https://github.com/StupidGame/obs_flutter/actions?query=workflow%3A%22Build+OBS+Flutter%22) で成功した実行を開き、`OBS-Flutter-Android` をダウンロードします。ZIP を展開して `OBS-Flutter.apk` をタップします。必要に応じて、ファイルを開いたアプリに「不明なアプリのインストール」を許可します。
- **iOS 15 以降の実機**では、Mac で `flutter pub get` と `flutter build ios --config-only --no-codesign` を実行します。`ios/Runner.xcworkspace` を開き、Runner の **Signing & Capabilities** で自分の Team を選び、接続した iPhone を選んで実行します。組織内の配布には、署名済みビルドを TestFlight や登録デバイス向けに配布できます。[Apple の実機配布手順](https://developer.apple.com/documentation/xcode/distributing-apps-to-your-development-devices)
- **iOS Simulator** では、Actions の `OBS-Flutter-iOS` から `OBS-Flutter-simulator.app.zip` を展開し、起動中の Simulator に `Runner.app` をドラッグします。カメラ・マイク・配信の確認には実機が必要です。同じ成果物の `OBS-Flutter-unsigned.ipa` を実機に入れるには Apple の署名とプロビジョニングが必要です。
- **Windows** では `OBS-Flutter-Windows` を展開し、同じフォルダにある DLL とデータを残して `obs_flutter.exe` を実行します。FFmpeg は `winget install Gyan.FFmpeg` で導入できます。
- **Linux** では `OBS-Flutter-Linux` の tar.gz を展開し、`obs_flutter` を実行します。Ubuntu 系では `sudo apt install ffmpeg libgtk-3-0 fonts-noto-cjk` で実行時の依存関係を導入できます。画面キャプチャには X11 セッションを使用します。
- **macOS** では `OBS-Flutter-macOS` を展開して `OBS Flutter.app` を開きます。FFmpeg は `brew install ffmpeg` で導入できます。システム設定で画面収録、カメラ、マイクの利用を許可してください。配布用の Developer ID 署名と公証には Apple の証明書が必要です。

デスクトップ版は初回キャプチャ時に、インストール済みの FFmpeg を使うか、OS に対応する実行ファイルを取得して SHA-256 を確認します。取得後のキャプチャと録画はオフラインでも利用できます。別の FFmpeg を使う場合は、環境変数 `OBS_FFMPEG` に `libx264` 対応の実行ファイルを指定します。[FFmpeg 配布元](https://github.com/eugeneware/ffmpeg-static/releases/tag/b6.1.1)

## 配信と録画

1. スタジオでシーンを選びます。録画だけ行う場合は「キャプチャを開始」を選びます。映像ソースには背面カメラ、前面カメラ、画面、メディア URL を設定でき、テロップを重ねられます。シーンの並べ替えはドラッグハンドルか、メニューの「上に移動」「下に移動」を使います。
2. 「配信開始」から **YouTube Live** または **Twitch** を選びます。ダッシュボードで取得したストリームキーを貼り付け、「保存して配信」を選びます。別の配信サービスでは「カスタム RTMP」を選び、サーバー URL とキーを入力します。キーはアプリの起動中だけ保持します。[YouTube の配信設定](https://support.google.com/youtube/answer/10364924) · [Twitch の配信設定](https://dev.twitch.tv/docs/video-broadcast/)
3. 「録画開始」で MP4 を保存できます。配信との同時利用に対応します。停止後は「録画」タブから共有できます。

メディア URL は HTTP または HTTPS の動画を対象とし、映像にマイク音声を組み合わせます。任意の Web ページを描画する OBS のブラウザソースは未実装です。[OBS のブラウザソース仕様](https://obsproject.com/kb/browser-source)

映像は H.264、マイク音声は AAC です。720p または 1080p、30 fps、縦横の向きと映像ビットレートを設定できます。画面キャプチャは Android では OS の画面共有で選べる範囲、iOS ではアプリ内、デスクトップでは Windows のデスクトップ、Linux の X11 画面、macOS の最初のディスプレイを対象とします。マイク音声を扱います。モバイルのカメラ利用中は、アプリを離れるとキャプチャが終了します。カメラと画面を切り替えるときは、配信・録画を停止してから切り替え先のキャプチャを開始します。OBS のシーンコレクション、デスクトップのキャプチャ機能、複数映像ソースの合成には未対応です。

## 配信情報の編集

スタジオ右上の **配信情報**、または **出力設定 → 配信情報を編集** を開きます。アカウントを配信前に接続しておくと、配信中も同じ画面から更新できます。OAuth トークンはアプリの起動中だけ保持します。

- **YouTube Live** では、書き込み権限 `https://www.googleapis.com/auth/youtube.force-ssl` を付けたユーザーアクセストークンで接続します。OAuth 2.0 Playground を使う場合はスコープを入力して認可し、コードを交換して **Access token** をコピーします。アプリで配信中または予約済みの枠を選び、タイトル・説明文・カテゴリを編集できます。カテゴリは端末の地域と言語に合わせた一覧から選び、**YouTube の配信情報を保存** を押します。[YouTube の OAuth 認証](https://developers.google.com/youtube/data/live/authentication) · [OAuth 2.0 Playground](https://developers.google.com/oauthplayground/)
- **Twitch** では、開発者コンソールでクライアント種別を Public にしたアプリを登録し、そのクライアント ID で認証コードを取得します。ブラウザで認証した後、アプリで **認証を確認** を選びます。既存のユーザーアクセストークンでも接続できます。接続後は配信タイトルを編集でき、カテゴリは名前で検索して選べます。**Twitch の配信情報を保存** には `channel:manage:broadcast` 権限が必要です。[Twitch の認証](https://dev.twitch.tv/docs/authentication/getting-tokens-oauth/#device-code-grant-flow) · [配信情報の API](https://dev.twitch.tv/docs/api/reference/channels/#modify-channel-information)

### コメントのオーバーレイ

スタジオの **プレビュー → コメントを表示** を押すと、配信先のコメントがプレビューに重なります。YouTube はライブチャットが始まると表示し、同時に複数の配信枠がある場合は枠を選べます。Twitch は接続したチャンネルのコメントやサブスク通知を表示します。以前に Twitch を接続した場合はコメント閲覧権限 `user:read:chat` を付けて接続し直してください。画面キャプチャでスタジオ画面を共有する場合は、オーバーレイも共有映像に映ります。

Android では画面キャプチャを開始してから **他のアプリの上に表示** を押し、必要に応じて OS の表示権限を許可します。別のアプリに切り替えると、配信・録画・マイクの操作とコメントを表示するパネルが出ます。見出しをドラッグして移動でき、**開く** でスタジオに戻り、**閉じる** でパネルを終了できます。端末全体を共有すると、パネルが配信や録画に映る場合があります。

Windows・macOS・Linux（X11）では、画面キャプチャ中に **スタジオを最前面に表示** を押すとスタジオのウィンドウを他のウィンドウに重ねられます。キャプチャを停止すると最前面表示を解除します。

## プラグイン

### スマホでインストール

「プラグイン」タブの **配信用テロップ → インストール** をタップすると、すぐにスタジオにシーンが追加されます。外部パックは **ファイルからインストール** をタップし、`.obsplugin` または `.json` を選びます。アプリの再起動は不要です。

[サンプルパック](examples/studio-scenes.obsplugin) は UTF-8 の JSON です。`format` は `obs-flutter-plugin`、`schemaVersion` は `1`、`id` は英小文字・数字と `._-` の識別子、`version` は `1.0.0` の形式です。`scenes` に `name`、`source`（`back`、`front`、`screen`、`media`）、`overlay`（空文字可）を指定します。`media` には `url` も指定します。1 パックは 64 KB、20 シーンまでです。同じ ID のファイルを選ぶとパックを更新し、シーンの内容が完全に一致する項目は追加を省きます。スタジオに取り込んだシーンは、パックの更新やアンインストール後も編集できます。

### デスクトップ版 OBS のプラグイン

PC 側でプラグインをインストールし、OBS の **ツール → WebSocket サーバー設定** からサーバーを有効にします。アプリの **プラグイン → OBS WebSocket** で接続先（例 `ws://192.168.1.10:4455`）とパスワードを入力し、「接続を確認」をタップします。WebSocket にコマンドを公開しているプラグインは、ベンダー名・リクエスト名・JSON データを入力して操作できます。[OBS WebSocket のベンダーリクエスト仕様](https://github.com/obsproject/obs-websocket/blob/master/docs/generated/protocol.md#callvendorrequest)

デスクトップ用のネイティブプラグインや Lua/Python スクリプトは PC 上の OBS で動きます。スマホで実行できる拡張は上記のシーンパック形式です。[OBS Studio のプラグイン仕様](https://docs.obsproject.com/plugins)

## 開発と GitHub Actions

```sh
flutter pub get
flutter analyze
flutter test
flutter run
```

「Build OBS Flutter」は Flutter 3.47.9 を使用し、検証後に Android、iOS、Windows、Linux、macOS を並行ビルドします。成果物は Actions から取得できます。

Keynako のワークフローは、Keynako 専用のソース構成、スクリプト、署名設定を前提とします。原文は参照用に保存しています。[コピーしたワークフロー](.github/reference/keynako/build-app-files.yml) · [Keynako の原文](https://github.com/StupidGame/Keynako/blob/main/.github/workflows/build-app-files.yml)

Android の継続配布には同じ署名鍵を使います。`signing/android-release.p12.enc` は AES-256 で暗号化した配布用キーストアです。復号パスフレーズをリポジトリの Actions Secret `OBS_ANDROID_SIGNING_PASSPHRASE` に登録すると、この鍵で署名します。既存の配布鍵を利用する場合は、Secrets に `OBS_ANDROID_KEYSTORE_BASE64`、`OBS_ANDROID_STORE_PASSWORD`、`OBS_ANDROID_KEY_ALIAS`、`OBS_ANDROID_KEY_PASSWORD` を設定すると、プッシュと手動実行でその鍵を使います。Secrets が未設定の場合と PR のビルドには、ランナーで生成される開発用の鍵を使います。この鍵で署名したビルド間では、端末上での上書き更新ができないことがあります。

ソースコードは既存の Apache-2.0 ライセンスに従います。[RootEncoder](https://github.com/pedroSG94/RootEncoder) と [HaishinKit](https://github.com/HaishinKit/HaishinKit.swift) はそれぞれのライセンスに従います。
