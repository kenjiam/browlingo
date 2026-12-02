# 書体・ツールの告知

## 使用書体

- Noto Sans CJK JP Regular 2.004、TTC face 0、Debian パッケージ `fonts-noto-cjk 1:20240730+repack1-1`。
- ローカル書体ファイル `/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc`。SHA-256 は `b76b0433203017ca80401b2ee0dd69350349871c4b19d504c34dbdd80541690a`。
- 書体自身の name テーブルにある名称・版・ライセンス表記と、ローカルの `/usr/share/doc/fonts-noto-cjk/copyright` で SIL OFL 1.1 を確認。書体告知とライセンス本文は `noto-sans-cjk-ofl.txt` に収録。

## 生成時のみ

検証環境は Linux x86_64。以下のツール、依存ライブラリ、書体はアプリのバイナリにもこのZIPにも含めていません。

| ツール | 実行時の版 | ライセンス・告知の参照先 |
| --- | --- | --- |
| CPython | 3.12.14、標準ライブラリが使用した zlib 1.3.2 | PSF License と同梱コンポーネントの告知。Python配布物の LICENSE |
| Pillow | 13.0.0、FreeType 2.14.3、PillowのPNG用 zlib 1.3.1（zlib-ng 2.3.3） | MIT-CMU。 `pillow-13.0.0.dist-info/licenses/LICENSE` |
| Inkscape | 1.4（e7c3feb100、Debian 1.4-6） | GNU GPL、一部パブリックドメイン。 `/usr/share/doc/inkscape/copyright` |
| FFmpeg と libx264 | FFmpeg 7.1.5-0+deb13u1、Debian `libx264-164 2:0.164.3108+git31e19f9-2+b1` | 使用した FFmpeg ビルドは GPL-2.0-or-later（`ffmpeg -L`）。x264 は GPL-2.0-or-later。 `/usr/share/doc/ffmpeg/copyright`、`/usr/share/doc/libx264-164/copyright` |
| Noto Sans CJK JP | 上記参照 | SIL OFL 1.1。PNGと画像のみのPDFに描画。フォントファイルの埋込・同梱なし |

## 検証時のみ

| ツール・モデル | 実行時の版 | ライセンス・告知の参照先 |
| --- | --- | --- |
| FFprobe と FFmpeg | 7.1.5-0+deb13u1 | 上記 FFmpeg ビルドの告知 |
| Poppler | pdftotext・pdffonts・pdfimages 25.03.0、pdftoppm 26.05.0 | GNU GPL。Debianの告知は `/usr/share/doc/poppler-utils/copyright` |
| Tesseract と英語モデル | 5.5.0、Debian `tesseract-ocr-eng 1:4.1.0-2` | Apache 2.0。 `/usr/share/doc/tesseract-ocr/copyright`、`/usr/share/doc/tesseract-ocr-eng/copyright` |
| Tesseract 日本語モデル | tessdata 4.1.0 の `jpn.traineddata` と `jpn_vert.traineddata` | Apache 2.0。取得元タグの `LICENSE` |
| EPUBCheck | 5.2.1、OpenJDK 21.0.13 | EPUBCheck は BSD 3-Clause。配布物の `LICENSE.txt`、`THIRD-PARTY.txt`、`licenses/`。OpenJDKはGPL-2.0-onlyとClasspath Exceptionを中心とする配布物の告知 |

追加検証ツールの出所と、実際に取得したファイルのハッシュです。これらは一時ディレクトリで使用しました。

| ファイル | SHA-256 |
| --- | --- |
| [jpn.traineddata](https://raw.githubusercontent.com/tesseract-ocr/tessdata/4.1.0/jpn.traineddata) | `6f416b902d129d8cc28e99c33244034b1cf52549e8560f6320b06d317852159a` |
| [jpn_vert.traineddata](https://raw.githubusercontent.com/tesseract-ocr/tessdata/4.1.0/jpn_vert.traineddata) | `36879c1aa07634302c9dcb2c1ed4f8fb347c705ad7522dd693ee2e9d68028a79` |
| [epubcheck-5.2.1.zip](https://github.com/w3c/epubcheck/releases/download/v5.2.1/epubcheck-5.2.1.zip) | `0532f6291faa2bb729dd253f958868a2a57dbd2c32f881a97c7c980c5940309e` |
