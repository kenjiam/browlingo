# BrowLingo 辞書検索コア

Swift 5.9 の独立パッケージです。ライブラリ `BrowLingoCore` が本文タップ、本文選択、検索欄に共通の入口 `LookupEngine.lookup` を提供します。辞書、規則、結果は端末内で扱います。ライブラリとテストの外部パッケージ依存はありません。対象は iOS 16 以降、macOS 13 以降、および Swift 5.9 以降の Linux です。

- [実装と検証の対応表](Docs/SPEC_STATUS.md)
- [iOS と文書アダプターの統合境界](Docs/INTEGRATION.md)
- [試験・計測と実行状況](Docs/MEASUREMENTS.md)
- [独立作成の記録](Docs/ORIGIN.md)
- [言語規則データ](Sources/BrowLingoCore/Rules/language-rules-v1.json)と[SHA-256](Docs/language-rules-v1.sha256)

Swift が入った環境でパッケージディレクトリから実行します。

```sh
swift test
swift run -c release BrowLingoBench 24
```

Linux でネットワーク用ソケットを遮断して試験と計測を分けて実行できます。引数の一つ目はレポート出力先です。

```sh
Tools/run-offline-linux.sh .build/browlingo-reports 24
```

Debian 13 x86_64 上の Swift 6.4.3 で XCTest 19 件と Release ベンチマークを確認しました。iOS のビルド、実機での座標・表示、実用辞書での精度評価が統合時に残ります。
