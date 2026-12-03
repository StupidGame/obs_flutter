# OBS Flutter

Android と iOS で、端末のカメラや画面を使って配信・録画する Flutter アプリです。OBS Studio のシーンとソースの考え方を取り入れ、Android では RootEncoder、iOS では HaishinKit で映像を処理します。

## インストール

- **Android 8.0 以降**では、[Actions の Build OBS Flutter](https://github.com/StupidGame/obs_flutter/actions?query=workflow%3A%22Build+OBS+Flutter%22) で成功した実行を開き、`OBS-Flutter-Android` をダウンロードします。ZIP を展開して `OBS-Flutter.apk` をタップします。必要に応じて、ファイルを開いたアプリに「不明なアプリのインストール」を許可します。
- **iOS 15 以降の実機**では、Mac で `flutter pub get` と `flutter build ios --config-only --no-codesign` を実行します。`ios/Runner.xcworkspace` を開き、Runner の **Signing & Capabilities** で自分の Team を選び、接続した iPhone を選んで実行します。組織内の配布には、署名済みビルドを TestFlight や登録デバイス向けに配布できます。[Apple の実機配布手順](https://developer.apple.com/documentation/xcode/distributing-apps-to-your-development-devices)
- **iOS Simulator** では、Actions の `OBS-Flutter-iOS` から `OBS-Flutter-simulator.app.zip` を展開し、起動中の Simulator に `Runner.app` をドラッグします。カメラ・マイク・配信の確認には実機が必要です。同じ成果物の `OBS-Flutter-unsigned.ipa` を実機に入れるには Apple の署名とプロビジョニングが必要です。

## 配信と録画

1. スタジオでシーンを選び、「キャプチャを開始」をタップします。シーンには背面カメラ、前面カメラ、画面のうち一つと、任意のテロップを設定できます。
2. 配信する場合は出力設定で、サーバー URL（例 `rtmps://example.com/live`）とストリームキーを入力して「配信開始」をタップします。
3. 「録画開始」で MP4 を保存できます。配信との同時利用に対応します。停止後は「録画」タブから共有できます。

映像は H.264、マイク音声は AAC です。720p または 1080p、30 fps、縦横の向きと映像ビットレートを設定できます。画面キャプチャは Android では OS の画面共有で選べる範囲、iOS ではアプリ内を対象とします。マイク音声を扱います。カメラ利用中は、アプリを離れるとキャプチャが終了します。カメラと画面を切り替えるときは、配信・録画を停止してから切り替え先のキャプチャを開始します。OBS のシーンコレクション、デスクトップのキャプチャ機能、複数映像ソースの合成には未対応です。

## プラグイン

### スマホでインストール

「プラグイン」タブの **配信用テロップ → インストール** をタップすると、すぐにスタジオにシーンが追加されます。外部パックは **ファイルからインストール** をタップし、`.obsplugin` または `.json` を選びます。アプリの再起動は不要です。

[サンプルパック](examples/studio-scenes.obsplugin) は UTF-8 の JSON です。`format` は `obs-flutter-plugin`、`schemaVersion` は `1`、`id` は英小文字・数字と `._-` の識別子、`version` は `1.0.0` の形式です。`scenes` に `name`、`source`（`back`、`front`、`screen`）、`overlay`（空文字可）を指定します。1 パックは 64 KB、20 シーンまでです。同じ ID のファイルを選ぶとパックを更新し、シーンの内容が完全に一致する項目は追加を省きます。スタジオに取り込んだシーンは、パックの更新やアンインストール後も編集できます。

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

「Build OBS Flutter」は Flutter 3.47.9 を使用し、検証後に Android と iOS を並行ビルドします。成果物は Actions から取得できます。

`.github/workflows/build-app-files.yml` は、指定された Keynako のワークフローを原文のまま収録しています。このファイルのジョブは Keynako のソース構成、スクリプト、署名設定を前提とします。[Keynako のワークフロー](https://github.com/StupidGame/Keynako/blob/main/.github/workflows/build-app-files.yml)

Android の継続配布には同じ署名鍵を使います。リポジトリの Secrets に `OBS_ANDROID_KEYSTORE_BASE64`、`OBS_ANDROID_STORE_PASSWORD`、`OBS_ANDROID_KEY_ALIAS`、`OBS_ANDROID_KEY_PASSWORD` を設定すると、プッシュと手動実行でその鍵を使います。Secrets が未設定の場合と PR のビルドには、ランナーで生成される開発用の鍵を使います。この鍵で署名したビルド間では、端末上での上書き更新ができないことがあります。

ソースコードは既存の Apache-2.0 ライセンスに従います。[RootEncoder](https://github.com/pedroSG94/RootEncoder) と [HaishinKit](https://github.com/HaishinKit/HaishinKit.swift) はそれぞれのライセンスに従います。
