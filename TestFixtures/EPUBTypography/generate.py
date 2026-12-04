#!/usr/bin/env python3
"""Generate only BrowLingo test material. Requires fontTools and Brotli.

The outlines are rectangles drawn here with an intentionally wide advance.
The declared file contains plain synthetic font bytes, with no obfuscation key
or protected source data. It proves the declaration, by itself, excludes it.
"""

from io import BytesIO
from pathlib import Path
from zipfile import ZIP_DEFLATED, ZIP_STORED, ZipFile, ZipInfo

from fontTools.fontBuilder import FontBuilder
from fontTools.pens.t2CharStringPen import T2CharStringPen
from fontTools.pens.ttGlyphPen import TTGlyphPen


def make_font(flavor=None, cff=False):
    font = FontBuilder(unitsPerEm=1000, isTTF=not cff)
    names = [".notdef", "space", "H"]
    font.setupGlyphOrder(names)
    font.setupCharacterMap({32: "space", 72: "H"})
    glyphs = {}
    for name in names:
        pen = T2CharStringPen(1800, None) if cff else TTGlyphPen(None)
        if name == "H":
            pen.moveTo((80, 0))
            for point in ((780, 0), (780, 720), (80, 720)):
                pen.lineTo(point)
            pen.closePath()
        glyphs[name] = pen.getCharString() if cff else pen.glyph()
    if cff:
        font.setupCFF("BrowLingoFixture", {"FullName": "BrowLingo Fixture"}, glyphs, {})
    else:
        font.setupGlyf(glyphs)
    font.setupHorizontalMetrics({name: (1800, 80 if name == "H" else 0) for name in names})
    font.setupHorizontalHeader(ascent=850, descent=-150)
    font.setupNameTable({"familyName": "BrowLingo Fixture", "styleName": "Regular",
                         "uniqueFontIdentifier": "BrowLingo-Fixture-v1", "psName": "BrowLingoFixture"})
    font.setupOS2(sTypoAscender=850, sTypoDescender=-150, usWinAscent=850, usWinDescent=150)
    font.setupPost()
    font.font["head"].created = font.font["head"].modified = 3_800_000_000
    font.font.recalcTimestamp = False
    font.font.flavor = flavor
    result = BytesIO()
    font.save(result)
    return result.getvalue()


def archive(entries):
    result = BytesIO()
    with ZipFile(result, "w") as target:
        for path, data in entries.items():
            entry = ZipInfo(path, (2026, 1, 1, 0, 0, 0))
            entry.compress_type = ZIP_STORED if path == "mimetype" else ZIP_DEFLATED
            target.writestr(entry, data)
    return result.getvalue()


def manifest(items):
    rows = "\n".join(f'<item id="{id_}" href="{path}" media-type="{mime}"/>'
                     for id_, (path, mime) in items.items())
    return f'''<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="book">
      <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
        <dc:identifier id="book">urn:browlingo:fixture:typography</dc:identifier>
        <dc:title>Typography fixture</dc:title><dc:language>en</dc:language>
        <meta property="dcterms:modified">2026-01-01T00:00:00Z</meta>
      </metadata>
      <manifest>{rows}</manifest>
      <spine><itemref idref="chapter"/></spine>
    </package>'''


PROTECTED = "EPUB/Fonts/Declared%20Unsupported.woff"
LEGACY_ALGORITHM = "http://ns.adobe.com/pdf/enc#RC"


def declaration(uri=PROTECTED, algorithm="http://www.idpf.org/2008/embedding"):
    return f'''<e:EncryptedData>
      <e:EncryptionMethod Algorithm="{algorithm}"/>
      <e:CipherData><e:CipherReference URI="{uri}"/></e:CipherData>
    </e:EncryptedData>'''


def protection(body):
    return f'''<encryption xmlns="urn:oasis:names:tc:opendocument:xmlns:container"
      xmlns:e="http://www.w3.org/2001/04/xmlenc#">{body}</encryption>'''


def generate():
    items = {
        "chapter": ("Text/chapter.xhtml", "application/xhtml+xml"),
        "css": ("Styles/main.css", "text/css"),
        "declared": ("Fonts/Declared%20Unsupported.woff", "application/font-woff"),
        "wide": ("Fonts/Clear.woff2", "font/woff2"),
        "woff": ("Fonts/Clear.woff", "font/woff"),
        "ttf": ("Fonts/Clear.ttf", "font/ttf"),
        "otf": ("Fonts/Clear.otf", "font/otf"),
        "mismatch": ("Fonts/Mismatched.woff2", "font/woff2"),
        "truncated": ("Fonts/Truncated.ttf", "font/ttf"),
        "wrong-media": ("Fonts/WrongMedia.otf", "application/octet-stream"),
        "woff-size-mismatch": ("Fonts/WrongDecodedSize.woff", "font/woff"),
    }
    woff = make_font("woff")
    woff2 = make_font("woff2")
    ttf = make_font()
    otf = make_font(cff=True)
    chapter = '''<html xmlns="http://www.w3.org/1999/xhtml" class="book" xml:lang="en">
      <head><title>Typography fixture</title><link rel="stylesheet" href="../Styles/main.css"/>
        <style><![CDATA[
          @font-face { font-family: Fixture Wide; src: url(../Fonts/Clear.woff2); }
          @font-face { font-family: Fixture Declared; src: url(../Fonts/Declared%20Unsupported.woff); }
          html { font-family: Fixture Wide, serif; }
          html.book body.prose .sample { font-size: var(--sample-size); white-space: pre-wrap; }
          /* Give the serif control an unavailable primary family as well. */
          .fallback { font-family: Fixture Missing, serif; }
          .declared { font-family: Fixture Declared, serif; }
        ]]></style>
        <style type="text/css" media="not all">html.book body.prose .sample {font-size:99px}</style>
        <style><![CDATA[/* <literal-markup> */ .discard-literal {font-size:99px}]]></style>
        <style>.discard-nested {font-size:99px}<span>nested</span></style>
        <style>.discard-oversize {font-size:99px}''' + " " * (64 * 1024) + '''</style>
      </head>
      <body class="prose" id="chapter" dir="ltr" style="--sample-size:28px">
        <p class="sample" id="sample">H  H
<em>H</em> <strong>H</strong></p>
        <p class="sample"><span id="wide">HHHH</span> <span class="fallback" id="fallback">HHHH</span></p>
        <p class="sample"><span class="declared" id="declared">HHHH</span></p>
        <p class="sample" id="late" style="margin-top:900px">HHHH</p>
        <p style="margin-top:900px">End of the typography fixture.</p>
        <script>Discarded script text.</script>
      </body>
    </html>'''
    entries = {
        "mimetype": "application/epub+zip",
        "META-INF/container.xml": '''<container xmlns="urn:oasis:names:tc:opendocument:xmlns:container" version="1.0">
          <rootfiles><rootfile full-path="EPUB/package.opf" media-type="application/oebps-package+xml"/></rootfiles>
        </container>''',
        "META-INF/encryption.xml": protection(declaration()),
        "EPUB/package.opf": manifest(items),
        "EPUB/Text/chapter.xhtml": chapter,
        "EPUB/Styles/main.css": '''
          @font-face {font-family: Fixture WOFF; src: url(../Fonts/Clear.woff);}
          @font-face {font-family: Fixture TTF; src: url(../Fonts/Clear.ttf);}
          @font-face {font-family: Fixture OTF; src: url(../Fonts/Clear.otf);}
          html.book body.prose .sample {font-size:14px}
        ''',
        "EPUB/Fonts/Declared Unsupported.woff": woff,
        "EPUB/Fonts/Clear.woff2": woff2,
        "EPUB/Fonts/Clear.woff": woff,
        "EPUB/Fonts/Clear.ttf": ttf,
        "EPUB/Fonts/Clear.otf": otf,
        "EPUB/Fonts/Mismatched.woff2": woff,
        "EPUB/Fonts/Truncated.ttf": ttf[:12],
        "EPUB/Fonts/WrongMedia.otf": otf,
        "EPUB/Fonts/WrongDecodedSize.woff": woff[:16] + (int.from_bytes(woff[16:20], "big") + 4).to_bytes(4, "big") + woff[20:],
        "EPUB/Fonts/Unlisted.woff": woff,
    }
    fixtures = Path(__file__).resolve().parent.parent
    import_cases = r'''
        <style>@import "../Styles/main.css"; .discard-local-import {font-size:99px}</style>
        <style>@im<![CDATA[pOrT url(https://example.invalid/inline.css);]]> .discard-split-import {font-size:99px}</style>
        <style>@\69 mport "https://example.invalid/escaped.css"; .discard-escaped-import {font-size:99px}</style>
        <style>@imp\6f rt "https://example.invalid/escaped-middle.css"; .discard-escaped-middle {font-size:99px}</style>
        <style>@\import "../Styles/main.css"; .discard-simple-escape {font-size:99px}</style>
        <style>@\000049mPoRt "../Styles/main.css"; .discard-six-digits {font-size:99px}</style>
        <style>.discard-unclosed-comment {font-size:99px} /* unterminated</style>
        <style>.discard-bad-string::before {content:"line
        break"}</style>
        <style>.discard-bad-url {background:url(bad path)}</style>
        <style>.discard-bad-escape {font-size:99px} \</style>
        <style media="not all">@font-face {font-family: "Fixture\20 Safe"; src: url(../Fonts/Clear.woff2)}</style>
        <style media="not all">/* Mention @import in a comment. */ .keep-comment {font-size:99px}</style>
        <style media="not all">.keep-quoted::before {content:"Literal \"@import\" in text"}</style>
        <style media="not all">@m\65 dia all {.keep-escaped-media {font-size:99px}}</style>
        <style media="not all">.keep-url {background:url(../art/@import.png)}</style>
        <style media="not all">@importable; .keep-longer-name {font-size:99px}</style>
      '''
    (fixtures / "TestReaderTypography.epub").write_bytes(archive({
        **entries, "EPUB/Text/chapter.xhtml": chapter.replace("</head>", import_cases + "</head>"),
    }))

    # The Library test activates the authored local face after the first overlay is visible.
    overlay_chapter = '''<html xmlns="http://www.w3.org/1999/xhtml">
      <head><title>Overlay fixture</title><style>
        body { background: white; color: black; min-height: 1500px; }
        .sample { margin-top: 200px; font: 28px serif; white-space: nowrap; }
        .sample span { display: inline-block; }
        @font-face { font-family: "Overlay Fixture Wide"; src: url(../Fonts/Overlay.woff2); font-display: swap; }
        .advance { margin-right: 8px; }
        .advance.use-wide { font-family: "Overlay Fixture Wide", serif; }
        ::highlight(browlingo-dictionary-selection) { background-color: #ff00ff; }
      </style></head>
      <body><h1>Overlay fixture</h1>
        <p class="sample"><span class="advance">HHHH</span><span>cedar</span></p>
      </body>
    </html>'''
    (fixtures / "TestReaderOverlay.epub").write_bytes(archive({
        "mimetype": entries["mimetype"],
        "META-INF/container.xml": entries["META-INF/container.xml"],
        "EPUB/package.opf": manifest({
            "chapter": ("Text/overlay.xhtml", "application/xhtml+xml"),
            "font": ("Fonts/Overlay.woff2", "font/woff2"),
        }).replace("Typography fixture", "Overlay fixture"),
        "EPUB/Text/overlay.xhtml": overlay_chapter,
        "EPUB/Fonts/Overlay.woff2": woff2,
    }))

    declarations = {
        "unknown-algorithm": declaration(algorithm="urn:fixture:unsupported"),
        "mixed-algorithms": declaration() + declaration("EPUB/Fonts/Clear.woff", "urn:fixture:unsupported"),
        "wrong-namespace": declaration().replace("e:EncryptedData", "EncryptedData"),
        "bad-nesting": declaration().replace("e:CipherData", "e:EncryptionMethod"),
        "extra-element": declaration().replace("/></e:CipherData>", "><e:Transforms/></e:CipherReference></e:CipherData>"),
        "duplicate-path": declaration() + declaration("EPUB/Fonts/%44eclared%20Unsupported.woff"),
        "non-font": declaration("EPUB/Styles/main.css"),
        "unlisted": declaration("EPUB/Fonts/Unlisted.woff"),
        "missing": declaration("EPUB/Fonts/Missing.woff"),
        "case-mismatch": declaration("EPUB/fonts/Declared%20Unsupported.woff"),
        "absolute": declaration("/" + PROTECTED),
        "external": declaration("https://example.invalid/" + PROTECTED),
        "dot-segment": declaration("EPUB/Fonts/../Fonts/Declared%20Unsupported.woff"),
        "encoded-dot-segment": declaration("EPUB/%2e/Fonts/Declared%20Unsupported.woff"),
        "encoded-slash": declaration(PROTECTED.replace("Fonts/", "Fonts%2f")),
        "encoded-backslash": declaration(PROTECTED.replace("Fonts/", "Fonts%5c")),
        "double-encoding": declaration(PROTECTED.replace("%20", "%2520")),
        "fragment": declaration(PROTECTED + "#"),
        "query": declaration(PROTECTED + "?version=1"),
    }
    encryption_path = "META-INF/encryption.xml"
    variants = {name: {encryption_path: protection(body)} for name, body in declarations.items()}
    variants.update({
        "truncated-xml": {encryption_path: protection(declaration())[:-8]},
        "missing-cipher": {encryption_path: protection(declaration().split("<e:CipherData>")[0] + "</e:EncryptedData>")},
        "unexpected-doctype": {encryption_path: "<!DOCTYPE encryption>" + protection(declaration())},
        "unexpected-instruction": {encryption_path: "<?fixture ignored?>" + protection(declaration())},
        "bad-xml-declaration": {encryption_path: "<?xml unknown?>" + protection(declaration())},
        "ambiguous-file": {"META-INF/Encryption.xml": protection(declaration())},
        "empty-declared-resource": {"EPUB/Fonts/Declared Unsupported.woff": b""},
        "missing-entry": {"EPUB/package.opf": manifest({**items, "missing": ("Fonts/Missing.woff", "font/woff")}),
                          encryption_path: protection(declaration("EPUB/Fonts/Missing.woff"))},
        "duplicate-manifest-path": {"EPUB/package.opf": manifest({**items, "duplicate": ("Fonts/./Declared%20Unsupported.woff", "font/woff")})},
        "mismatched-media": {"EPUB/package.opf": manifest({**items, "declared": (items["declared"][0], "font/woff2")})},
        "alternate-base": {"EPUB/package.opf": manifest(items).replace("<manifest>", '<manifest xml:base="Other/">')},
        "unicode-zip-spelling": {
            "EPUB/Fonts/Café.woff": woff,
            "EPUB/package.opf": manifest({**items, "unicode": ("Fonts/Caf%C3%A9.woff", "font/woff")}),
            encryption_path: protection(declaration("EPUB/Fonts/Cafe%CC%81.woff")),
        },
        "unicode-manifest-spelling": {
            "EPUB/Fonts/Cafe\u0301.woff": woff,
            "EPUB/package.opf": manifest({**items, "unicode": ("Fonts/Caf%C3%A9.woff", "font/woff")}),
            encryption_path: protection(declaration("EPUB/Fonts/Cafe%CC%81.woff")),
        },
    })
    cases = {f"{name}.epub": archive({**entries, **updates}) for name, updates in variants.items()}
    cases["valid-legacy-adobe.epub"] = archive({**entries, encryption_path: protection(declaration(algorithm=LEGACY_ALGORITHM))})
    oversized = {
        **entries,
        "EPUB/package.opf": manifest({
            **items, "large-ttf": ("Fonts/Large.ttf", "font/ttf"), "large-otf": ("Fonts/Large.otf", "font/otf"),
        }),
        "EPUB/Fonts/Large.ttf": ttf.ljust(4 * 1024 * 1024 + 1, b"\0"),
        "EPUB/Fonts/Large.otf": otf.ljust(4 * 1024 * 1024 + 1, b"\0"),
    }
    cases["oversize-clear-font.epub"] = archive(oversized)
    cases["oversize-with-unknown-protection.epub"] = archive({
        **oversized, encryption_path: protection(declaration("EPUB/Fonts/Large.ttf", "urn:fixture:unsupported")),
    })
    (fixtures / "TestEPUBProtectionCases.zip").write_bytes(archive(cases))


if __name__ == "__main__":
    generate()
