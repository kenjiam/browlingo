# BrowLingo 配布・検証素材

開いた本と虫眼鏡を図形で描いたアプリアイコン、および読書・辞書・OCR・字幕同期のための自作フィクスチャです。

## 収録ファイル

| ファイル | 内容 |
| --- | --- |
| `source/app-icon.svg` | 編集可能な原本。矩形、パス、円で描画し、文字や外部参照は無し |
| `generated/app-icon.png` | 1024 × 1024、RGB、アルファなし。背景をキャンバス全体に描画 |
| `generated/dictionary-entries.json`、`generated/lookup-cases.json` | 新作の語義・用例各3件と、表層形から見出しへの期待値3件。汎用フィクスチャ用のJSON |
| `generated/epub-illustration.png`、`generated/illustrated-sample.epub` | 朝日・窓・紙を描いた図版と、代替テキスト・キャプション・目次を含む1章の EPUB 3 |
| `generated/comic-vertical.{png,json}`、`generated/comic-horizontal.{png,json}` | 2枚の漫画風パネルと正解データ。画像はどちらも1000 × 760 |
| `generated/image-only-ocr.pdf` | オリジナルの英語2文を描画した単一画像ページ。画像は1240 × 1754。文字レイヤー・フォント埋込なし |
| `generated/subtitle-sync.{mp4,srt,vtt}` | 640 × 360、24 fps、6秒の無音動画。3つの図形に対応する日本語字幕をSRTとWebVTTで同梱 |
| `source/fixture-design.json` | 語義・用例、照合ルール、図版配色、OCRの文と配置、動画の配色・図形・字幕時刻を記録した原本 |
| `generate.py`、`verify.py` | オフライン生成と検証のCLI |
| `sha256sums.txt`、`verification.log`、`notices/` | 生成物13点のSHA-256、実行結果と原本のハッシュ、書体とツールの告知 |

漫画の `lines` は読順です。縦は右列から左列へ、各列は上から下へ読みます。横は上の行から、各行は左から右へ読みます。座標は画像左上を原点とするピクセル単位で、矩形は `[left, top, right, bottom)` です。行の矩形は字形矩形の和集合を囲む最小矩形です。字幕の開始フレームは表示区間に含み、終了フレームは含みません。図形と字幕の間には無表示区間もあります。

## 再生成と検証

必要なツールと検証時のバージョンは [ツール告知](notices/build-and-validation-tools.md) に記載しています。生成ではネットワークを使いません。既定の書体ファイルが別の場所にある場合は、同一SHA-256のファイルを `--font /path/to/NotoSansCJK-Regular.ttc` で指定できます。

```bash
python3 generate.py
python3 verify.py
(cd generated && sha256sum -c ../sha256sums.txt)

fresh_dir="$(mktemp -d)"
python3 generate.py --output "$fresh_dir"
python3 verify.py --output "$fresh_dir"
diff -qr generated "$fresh_dir"
```

追加検証は、Tesseractの日本語モデルを置いたディレクトリと、展開済み EPUBCheck のJARを指定して実行できます。

```bash
python3 verify.py --tessdata /path/to/models --epubcheck /path/to/epubcheck.jar
```

検証では、同じ環境で別ディレクトリに生成した13ファイルがすべてバイト一致しました。ZIPの時刻と EPUB の更新日時、動画エンコーダーの設定を固定しています。レンダラーや圧縮ライブラリの版、OSやCPUが異なる環境でのバイト一致は未検証です。漫画の日本語OCRは吹き出し内の切り出しで文と読順を確認しました。全画面で試した場合、本文に加え背景の線画が誤認識されました。PDFの英語OCRはページ全体で2文が一致しました。

## 独立作成と利用範囲

2026年12月2日に、受領した自然言語要件から新規作成した素材です。アイコンの図形、図版と漫画の描画コード、語義・用例、照合ルール、OCRの短文、字幕を本パッケージ用に作成しました。既存アプリのリポジトリ・画像、他セッション・分析履歴・プロジェクト、ユーザーの個人データは参照していません。書体は漫画PNGとPDFの元画像を描くときだけ使用しました。検証用に取得した日本語OCRモデルとEPUBCheckは生成入力に含めていません。

新作素材は BrowLingo の配布・検証用です。この作業で汎用の公開ライセンスは設定していません。Noto Sans CJK JP の SIL OFL 1.1 は書体ソフトウェアに適用されます。書体で描いたピクセルを含むPNGとPDFに、書体ソフトウェアのOFLが適用されるわけではありません。このパッケージにはフォントファイル、サブセット、フォント埋込がありません。今後フォントソフトウェアそのものを同梱または埋め込む場合は、OFLの条件と告知を確認してください。[書体の告知とOFL本文](notices/noto-sans-cjk-ofl.txt)

辞書エンジン、Swiftアプリ、既存作業には変更を加えていません。Xcodeへの素材登録、Apple環境での表示・OCR・再生、実アプリの辞書および字幕取り込みは次工程です。pushと公開は行っていません。
