# Inflection packs

The app reads `LanguagePacks/catalog.json` from this repository’s public `main` branch at `raw.githubusercontent.com`. A release’s file is named `<language>-v<version>.json`. Each catalog entry records the language, positive integer version, byte count and lowercase SHA-256 of the exact UTF-8 file. Publish a new numbered file and its catalog entry together. Keep previous numbered files available and preserve their bytes. This lets clients that fetched an older catalog finish their downloads. The first-party HTTPS origin supplies authenticity. The digest checks the asset against that catalog.

## Data format

Pack format 1 has exactly five required keys.

| Key | Meaning |
| --- | --- |
| `format` | Format number `1`. |
| `language` | A lowercase two- or three-letter language code matching the catalog and dictionary language. |
| `version` | Release number from 1 through 1,000,000. |
| `classes` | Up to 16 objects with an `id` and a list of recognized dictionary `tags`. Japanese packs may include an optional `legacyBit` for a class stored by Browlingo database v4. |
| `rules` | Up to 512 ordered literal suffix replacement objects in a UTF-8 file up to 96 KiB. |

Each rule requires a nonempty `suffix` and a `replacement`, which can be empty. Its optional `wordClass` yields a lemma to validate against the enabled dictionary. Its optional `next` continues at `base` or `connector`. Supply at least one of these fields. `stages` controls which stages accept the rule and defaults to `surface`. The other optional fields are `whole`, `minStem` (default 1), `requireStemSuffix`, `excludeStemSuffix`, and `alternate` (a lower-priority alternative within a dictionary). The evaluator limits input to 32 graphemes, explores at most four steps and 96 distinct states per span, and emits at most 40 candidates per span.

## Publish an update

1. Copy the previous pack to a new filename and increment its `version`.
2. Edit the data and add representative matches and false-positive regressions to the Swift tests. Keep the original rule and example provenance.
3. Compute the exact byte count and SHA-256 and update the catalog. The app derives the URL from the language and version, and CI checks the catalog against the files.
4. Run `bash Scripts/ci-ios.sh` on macOS. For the initial test resource wiring, the two v1 packs remain separate resources of the test targets. Add changed resources to the test targets if you change the files that the simulator tests exercise.

The first releases cover common Japanese verb and i-adjective inflections, including some chains, and English verb endings, common irregular verbs, and noun plurals. Both packs and the synthetic fixtures were authored independently. We used Yomitan’s public field definitions to interpret dictionary metadata. [Dictionary index format](https://github.com/yomidevs/yomitan/blob/master/ext/data/schemas/dictionary-index-schema.json) · [Term bank format](https://github.com/yomidevs/yomitan/blob/master/ext/data/schemas/dictionary-term-bank-v3-schema.json)
