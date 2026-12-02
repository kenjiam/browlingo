# Independent language pack distribution

The data comes from the independently authored BrowLingoCore specification and synthetic examples dated 2026-12-02. The source document SHA-256 is `97078e101a28687b8faae0d09b3ac7cd78dd319bb0918e7903c2bf8a76adae7b`. Each first-release file carries the original profile for its language, the source origin, a pack family, schema version 1 and release revision 1. [Original creation record](../Packages/BrowLingoIndependent/Docs/ORIGIN.md)

| Language | Revision | SHA-256 |
| --- | ---: | --- |
| English | 1 | `556fb55765a8da6e09b4e695983e8767210a182a5c105bfd7e76bd0408c8d919` |
| Japanese | 1 | `b91eb46b0ac9734dd5b867cf74f8c28cda528521ed2e04dfa46569ce57679e66` |
| Korean | 1 | `3f7961b04977e5c4f9668c68fd05cc3c9750e0b10be8584fea05606813a92199` |

The app contacts the fixed HTTPS origin `raw.githubusercontent.com/kenjiam/browlingo/main/IndependentLanguagePacks/` only on explicit catalog, download or update actions. The catalog maps one entry per language to a schema, numeric revision, byte count and SHA-256. The client constructs each asset filename from language, revision and digest. Publish those immutable files with their catalog entry and retain the bytes for in-flight requests. The data is interpreted by the compiled engine's allowlisted operations. HTTP redirects, unrecognized families, invalid language profiles, wrong digests and unsupported schemas fail validation.

The dedicated cache stores each accepted revision and its verified payload in one atomic record. Removing a pack leaves its accepted revision and digest. An intact record with a damaged payload can be repaired from the same verified release or a newer one. A damaged release record fails closed because its accepted revision is unknown. A new app container begins at revision 1. Authenticity relies on GitHub HTTPS and control of the first-party publication repository. To restore a previously approved rule set for clients that already accepted a newer one, issue the approved bytes under a higher revision and new digest.

Existing dictionary and learning data, profile choices and the legacy cache are retained. The app uses exact matching until the profile's selected independent pack is installed and indexed. The independent exact index keeps Chinese explicit aliases and longest matching available without a Chinese pack. The earlier bundled index remains on disk and is bypassed by the new key revision. The owner decides the lifetime of the previous public URLs and history.

Run the existing unit and UI entries and build the unsigned IPA on macOS. Verify deliberate per-language download, exact mode, offline reopening, legacy and independent cache coexistence and release resource exclusion. Publication of the new endpoint and verification against it are pending the owner’s release decision.
