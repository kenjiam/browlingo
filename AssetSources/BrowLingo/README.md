# BrowLingo の合成素材

候補コミットは 69c1b41eb78717092bbcabb9495de95cb6767d82。受領物は Library の
browlingo-synthetic-assets.zip（136,970 bytes、version 0）です。

- SHA-256 `8bdc9eb876040a3c510aa3978f3d5f8d1522b2b1053a0a08ac90bb2cebd01b19`

受領時に ZIP 全体の SHA-256 と全エントリーの CRC、絶対・親参照・ドライブ・
Windows 予約パス、大小文字を無視した重複、リンクとリパース属性を確認しました。
[配布時の説明](delivery.md)、[生成記録](verification.log)、[生成物のハッシュ](sha256sums.txt)は素材制作者の記録です。
入力 ZIP の生成物13点は統合時にも照合します。

| リポジトリ内の出力 | 出所と統合方法 |
| --- | --- |
| `App/Assets.xcassets/AppIcon.appiconset/AppIcon.png` | 制作者の文字・書体・外部参照なしの [SVG 原本](source/app-icon.svg)と不透明 1024 × 1024 RGB PNG。Xcode の既存 AppIcon スロットに受領 PNG の全体を採用。 |
| `TestReader.epub`、`TestReader2.epub` | 受領した図版。本文、章順、目次とテスト用マークアップは統合時に新規作成。ZIP 格納順と OPF マニフェスト順を章番号順にし、spine は逆順。章内アンカー、ローカル CSS と画像、辞書用 `cedar` を収録。スクリプト、外部 URL、iframe は読み込み時の除去を確かめるためのテスト入力。 |
| `TestMokuro/Demo.mokuro` と二枚の PNG | 受領した縦・横のパネルをそのまま収録。セリフ、列と行の順序、字形座標は受領した正解 JSON と図形設計から変換。縦読み UI のテストは `来た` の先頭字形をタップして `来る` の辞書検索と保存を行う。 |
| `TestReader.pdf` | 新規の選択可能な一頁目と受領画像から組み立てた二頁目。二箇所の `cedar`、一箇所だけの二頁目への内部リンク、`evergreen tree` を一頁目に収録。二頁目の受領画像の余白に、新たに描画した `harbor` を置いて中央の OCR と保存の入口を維持。二頁目はラスター画像のみ。 |
| `TestSubtitleVideo.mp4`、`TestSubtitleTrack.vtt` | 受領動画の黄色い丸と動く青い四角を 0–2 秒と 2–18 秒へ再配置し、図形を説明する新規英文に `cedar` と `harbor` を入れた。開始時の字幕、境界での切り替え、再生中の辞書と保存、再起動後の表示、単体字幕の入口を維持。受領の6秒版と元の日本語 SRT/VTT は入力 ZIP で参照可能。 |

## 再現と確認

統合と構造検証には Python、PyMuPDF、FFmpeg と FFprobe が必要です。
リポジトリのルートから実行し、出力先には別の空ディレクトリを指定してください。

```powershell
python -B AssetSources/BrowLingo/integrate.py <verified-zip> <fresh-output>
python -B AssetSources/BrowLingo/verify_integration.py <verified-zip>
```

Windows x64 で CPython 3.13.15、PyMuPDF 1.28.0（MuPDF 1.29.0）、
FFmpeg/FFprobe 9.0.2 Gyan full build と libx264 を使用しました。同じ Windows 環境で
二回生成した9点がそれぞれ作業ツリーとバイト一致しました。検証は EPUB 2/3 の逆順 spine と画像、
Mokuro の二方向・字形中心・タップ座標、PDF の重複語・リンク矩形・画像のみの頁、
字幕の境界と 640 × 360 / 24 fps の432フレームの色、Xcode の Release リソース除外を対象にしました。
受領の6秒版も SRT/VTT の3区間と144フレームの色を照合しました。
既存の Node テストは45件通過しました。Release 検査は模擬アプリで正常時の通過と
EPUB・フォルダーから取り出した漫画 PNG・生成スクリプト・書体ファイルの拒否を確認しました。
模擬検査では既存の言語データを Git blob から読み出し、Windows の CRLF 変換を介さず照合しました。
[統合出力のハッシュ](integration-sha256sums.txt)

受領された素材そのものを再生成するには、[配布時の手順](delivery.md)の `generate.py` と
`verify.py` に従ってください。必要な Noto Sans CJK JP Regular の正確なハッシュ、
生成・検証ツールの版と告知は[制作者の告知](notices/build-and-validation-tools.md)にあります。
Windows 上の今回の再現では ZIP 内の受領バイトを入力に使用しました。制作者の Linux 環境と
同一の書体・レンダラーによる全13点の生成記録は [受領ログ](verification.log)にあります。

Xcode が使える環境では、`Browlingo` scheme の `LibraryTests`、`MediaReaderTests` と UI テストで確認します。
既存の `Open test EPUB`、`Open test Mokuro`、`Open test PDF`、
`Open test video and subtitles` と字幕単体のテスト入口を使用します。
Windows で確認したのはファイル構造、配置、フレーム、プロジェクト設定です。
PDFKit、Vision OCR、WebKit 上のタップ、AVPlayer、および実際に作成した IPA の検査には
Xcode／iOS 環境が必要です。

## 書体、ツール、同梱対象

- 受領記録によると、素材は BrowLingo の配布・検証向けに独立作成されました。受領記録に汎用の公開ライセンスの設定はありません。
- アイコンは図形で描画されています。受領素材の Noto Sans CJK JP Regular 2.004 は漫画と PDF の元画像の描画に使用され、書体ソフトウェアの条件は SIL OFL 1.1 です。[同梱の告知](notices/noto-sans-cjk-ofl.txt)
- 追加 PDF のテキストは PDF の標準書体名 Helvetica を参照します。二頁目の合成語の描画には MuPDF の Base 14 代替書体 NimbusSans-Regular を使用しました（組み込み CFF の SHA-256 `366720e054067fa49d030f58005c739fc787dcc9727a9327a28767777791d706`。CFF 内に URW と Copyright 2014 の表記）。生成 PDF に書体プログラムを埋め込んでいません。書体データを再配布する場合は対応する MuPDF 配布物の書体告知の確認が別途必要です。
- 統合ツールは CPython の配布物の LICENSE、PyMuPDF の `pymupdf-1.28.0.dist-info/COPYING` と配布メタデータ（AGPL 3.0 または Artifex 商用）、FFmpeg の `ffmpeg -L` と使用ビルドの告知を参照してください。元の制作ツールの版と条件は受領記録にあります。
- 製品ターゲットで使うのは AppIcon スロットの PNG です。編集用 SVG、書体ファイル、生成・検証ツール、OCR モデルは Xcode のリソース参照に含めていません。アプリターゲットに登録した `TestFixtures` の項目には Release 除外があり、Debug とテストターゲットは既存の入口を使います。

## 辞書テスト素材

既存の辞書 ZIP 8点は、後続の作業で各テストの条件を満たす合成データに差し替えました。
[辞書素材の出所・再現・検証](dictionary-fixtures.md)
