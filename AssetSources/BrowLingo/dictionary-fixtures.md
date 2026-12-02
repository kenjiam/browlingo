# 合成辞書テスト ZIP

この8点は BrowLingo の単体テストと UI テスト向けの創作データです。テストのアサーション、テスト用ページとメディアの検索語、リポジトリ内のインポート仕様から必要なケースを取り出し、定義文と例文を新たに記述しました。再生成時の入力は [生成スクリプト](generate_dictionary_fixtures.py) に含まれます。旧 ZIP、外部辞書、外部コーパスからデータを取り込む工程はありません。タイトルや既存ページの単語はテストの接続点として維持しています。

| ZIP | 検証条件 |
| --- | --- |
| `TestDictionary.zip` | 数字順と物理順の異なる二つのバンク。全角見出し、仮名による読みの検索、テキストと構造化定義の展開、リンクラベルの表示と外部 URL の除去。EPUB・PDF・字幕・ブラウザーの辞書検索と単語保存に使用。 |
| `MalformedDictionary.zip` | 同じタイトルの置換入力。数値順で先に処理されるバンクには既存語の書き換えと新規語を収録。後続バンクは検査用に JSON を途中で切断し、両方の操作がロールバックされることを確認する。別の既存単体テストは通常 ZIP の先頭メンバーを改変して CRC エラーも検証する。 |
| `TestEnglishInflectionDictionary.zip` | 英語の入出力タグ、規則・不規則変化、所有格、複合語、誤った品詞の除外、詳細画面内の連鎖検索。1見出し10件の行を順位と異なる順で格納し、順位とページ境界を検証する。 |
| `TestJapaneseDictionary.zip`、`TestJapaneseSecondDictionary.zip` | 手動で指定する辞書言語、活用分類、連鎖活用、仮名検索、同音異義語、完全一致の優先と辞書間の順序。高スコアの分類違いは除外され、別辞書の高スコアでもプロフィールの辞書順が優先される。 |
| `TestExplicitChineseDictionary.zip`、`TestExplicitChineseReplacement.zip` | 同名辞書を上書きする。簡体字・繁体字の明示別名、同じ見出しに対する別の読み、短い完全一致の候補、未登録の異体字、上書き時の別名削除と保存語の保持。 |
| `TestStudyIndexDictionary.zip` | 英語・中国語・日本語を混在させた小辞書。ピンイン、日本語の読みで分かれる同表記と読みなし項目、デッキでの保存と索引移動。 |

## 再現

リポジトリのルートで Python 3 を使います。標準ライブラリのみで、固定日時、固定した ZIP メンバー属性、非圧縮格納、UTF-8 JSON を使用します。

```powershell
python -B AssetSources/BrowLingo/generate_dictionary_fixtures.py
python -B AssetSources/BrowLingo/generate_dictionary_fixtures.py --check
```

作業ツリーに触れず再生成する場合は `--output` と `--manifest` を両方指定します。各 ZIP のバイト数と SHA-256 は [マニフェスト](dictionary-fixtures-sha256.txt) にあります。

## 確認済みの範囲

Windows の CPython 3.13.15 で別々のディレクトリに二度生成し、8点すべてが作業ツリーおよびマニフェストと一致しました。ZIP の CRC、通常バンクの形、破損バンクだけの JSON 読み込み失敗と、既存テストと同じ位置のバイト改変で生じる CRC 失敗を確認しました。Node の既存テスト45件と、既存のアイコン・EPUB・Mokuro・PDF・字幕動画の検証が通過しました。

Xcode の静的リソース設定では、アプリの Debug が使う辞書 ZIP は Release 除外の対象で、残りは単体テストターゲットのリソースです。Release 検査は正常な模擬バンドルを通し、辞書 ZIP 8点・生成スクリプト・出所記録・マニフェストの混入をファイル名ごとに検出しました。

Xcode を使用する単体テストと iOS UI テスト、iOS 上の取り込み・見出し選択・保存結果、実際の IPA の収録内容は未確認です。
