# Windows から Browlingo を iPhone に入れる

GitHub Actions の **Unsigned iPhone IPA** は、`main` のアプリ・ビルド関連の変更で自動実行されます。**Run workflow** から `main` を選んで手動実行することもできます。成果物は実機向けの未署名 Release IPA です。署名とインストールは手元の Windows で行います。

iPhone 12 mini は iOS 27 の対象機種です。Browlingo のビルドは Xcode 26.5 の iOS SDK を使用し、実機 ARM64、最低 iOS 26.0 を指定します。iOS 27 に接続して Xcode でデバッグする工程はありません。Sideloadly は iOS 27 を対応範囲としています。 [Apple の対応機種](https://support.apple.com/guide/iphone/iphone-models-compatible-with-ios-27-iphe3fa5df43/ios) · [Xcode の SDK 対応表](https://developer.apple.com/xcode/system-requirements/) · [Sideloadly の対応範囲](https://sideloadly.io/faq.html)

## IPA の取得

1. GitHub にサインインし、リポジトリの **Actions → Unsigned iPhone IPA** を開きます。目的の `main` コミットで成功した実行を選びます。
2. **Artifacts** の `browlingo-iphone-unsigned` をダウンロードし、外側の ZIP を展開します。保存期間は7日間です。 [GitHub のダウンロード手順](https://docs.github.com/actions/managing-workflow-runs/downloading-workflow-artifacts)
3. 展開先で PowerShell を開き、SHA-256 を照合します。Sideloadly に渡すのは `Browlingo-unsigned.ipa` そのものです。

```powershell
$expected = (Get-Content .\Browlingo-unsigned.ipa.sha256 -Raw).Trim().Split()[0]
$actual = (Get-FileHash .\Browlingo-unsigned.ipa -Algorithm SHA256).Hash
if ($actual -ne $expected) { throw 'IPA の SHA-256 が一致しません。' }
```

## Windows で署名してインストール

1. [Sideloadly 公式サイト](https://sideloadly.io/) から Windows 版を入手します。Windows の前提ソフトとして、同サイトが案内する Apple の Web 配布版 iTunes と iCloud を確認してください。iPhone のロックを解除し、データ転送対応の USB ケーブルで接続します。iPhone にコンピュータを信頼するか聞かれたら確認します。 [Sideloadly の Windows 要件](https://sideloadly.io/) · [Apple のコンピュータ信頼手順](https://support.apple.com/109054)
2. Sideloadly で端末と `Browlingo-unsigned.ipa` を選びます。無料の Apple Account で通常の署名・インストールを開始し、Apple の認証は Windows 上で行います。Advanced Options に **Local Anisette** がある場合はそちらを選べます。Apple Account の入力や二要素認証はこの操作で完結し、GitHub の設定は不要です。 [Sideloadly の認証とインストール](https://sideloadly.io/faq.html)
3. iPhone が開発者モードを求める場合は、**設定 → プライバシーとセキュリティ → デベロッパモード** をオンにし、再起動後に端末の案内に沿って有効にします。「信頼されていないデベロッパ」と表示されたら、**設定 → 一般 → VPN とデバイス管理** で今回の署名元を信頼してから Browlingo を開きます。 [Apple のデベロッパモード手順](https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device) · [Sideloadly の開発者信頼手順](https://sideloadly.io/faq.html)

無料の署名は7日で期限切れになります。更新や再署名は、初回と同じ Apple Account と同じ実際のバンドル ID を使って、既存のアプリに上書きします。IPA の元の ID は `org.browlingo.browlingo` です。初回に Sideloadly が ID を変更した場合や手動指定した場合は、その設定を引き継ぎます。辞書や学習データを保つため、上書き前にアプリを削除しないでください。 [Apple の無料開発用署名の制限](https://developer.apple.com/help/account/basics/about-your-developer-account/) · [Sideloadly の更新手順](https://sideloadly.io/faq.html)
