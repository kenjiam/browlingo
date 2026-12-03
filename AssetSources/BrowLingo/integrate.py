"""Build the test-facing BrowLingo assets from the verified synthetic delivery."""

import argparse
import hashlib
from io import BytesIO
import json
from pathlib import Path, PurePosixPath
import stat
import subprocess
import tempfile
from zipfile import ZIP_DEFLATED, ZIP_STORED, ZipFile, ZipInfo

import pymupdf

SOURCE = Path(__file__).resolve().parent
ARCHIVE_SHA256 = "8bdc9eb876040a3c510aa3978f3d5f8d1522b2b1053a0a08ac90bb2cebd01b19"
APP_ICON = Path("App/Assets.xcassets/AppIcon.appiconset/AppIcon.png")
TITLE = "A window above the harbor"
IDENTIFIER = "urn:browlingo:fixture:window-above-the-harbor"
XHTML = "http://www.w3.org/1999/xhtml"


def open_delivery(path):
    digest = hashlib.sha256(path.read_bytes()).hexdigest()
    if path.stat().st_size != 136970 or digest != ARCHIVE_SHA256:
        raise ValueError(f"Unexpected delivery digest: {digest}")
    return ZipFile(path)


def delivery_assets(archive):
    with open_delivery(archive) as delivery:
        names = set()
        for item in delivery.infolist():
            name = item.filename
            path = PurePosixPath(name)
            mode = stat.S_IFMT(item.external_attr >> 16)
            if (name != str(path) or path.is_absolute() or ".." in path.parts
                    or "\\" in name or ":" in name or name.casefold() in names
                    or mode not in (0, stat.S_IFREG) or item.external_attr & 0x400):
                raise ValueError(f"Unexpected archive member: {name}")
            names.add(name.casefold())
        if delivery.testzip() is not None:
            raise ValueError("Archive CRC verification failed")
        prefix = "browlingo-assets/"
        for name in ("generate.py", "verify.py", "source/app-icon.svg", "source/fixture-design.json",
                     "sha256sums.txt", "verification.log", "notices/noto-sans-cjk-ofl.txt",
                     "notices/build-and-validation-tools.md"):
            if delivery.read(prefix + name) != (SOURCE / name).read_bytes():
                raise ValueError(f"Integrated source differs from delivery: {name}")
        hashes = (SOURCE / "sha256sums.txt").read_text(encoding="utf-8").splitlines()
        assets = {}
        for entry in hashes:
            expected, name = entry.split()
            data = delivery.read(prefix + "generated/" + name)
            if hashlib.sha256(data).hexdigest() != expected:
                raise ValueError(f"Changed generated asset: {name}")
            assets[name] = data
        return assets


def xhtml(title, body, head=""):
    return (f'<?xml version="1.0" encoding="UTF-8"?>\n<html xmlns="{XHTML}" '
            f'xml:lang="en"><head><title>{title}</title>{head}</head><body>{body}</body></html>\n')


def make_epub(target, art, version):
    chapter_names = ("chapters/chapter-2.xhtml", "chapters/chapter-1.xhtml")
    chapter_titles = ("Window notes", "Harbor notes")
    first = """
      <h1>Window notes</h1>
      <p>A narrow strip of the workshop floor fell into shade.</p>
      <p><span>cedar</span></p>
      <div><img src="../art/window.png" alt="Sunlight through a workshop window" />
      <p>A patch of morning light reached the edge of the paper.</p></div>
      <p><a href="chapter-1.xhtml#harbor">Go to the harbor</a></p>
      <p onclick="this.remove()">A folded map lay beside the window.</p>
      <script type="text/javascript">document.write('SCRIPT SHOULD NOT RUN');</script>
      <img src="https://example.invalid/outside.png" alt="Remote illustration" />
      <p><a href="https://example.invalid/outside">Remote link</a></p>
      <iframe src="https://example.invalid/frame" title="Remote frame"></iframe>
    """
    style = '<link rel="stylesheet" type="text/css" href="../styles/main.css" />'
    harbor_notes = """
      <h1 id="harbor">Harbor notes</h1>
      <p>A blue skiff rocked against a rope marked with red paint.</p>
      <p>At the foot of the stairs, Mara stopped to empty the rain from her boots. She had carried a
      folded list from the workshop to the quay, and the ink was still dry. The boat owner had asked
      for two short boards and a new handle for the hatch. She would measure the handle herself,
      because an old repair had left the screws closer together on one side.</p>
      <p>She set the boards on a bench facing the water. A ferry had just left the slip. For a little
      while its wake made the planks rise and fall against the stone. The gulls kept their places on
      the rails, and the rope on the skiff made a soft sound each time it drew tight.</p>
      <p>Across the harbor, someone raised a red awning above a stall. There was no wind under the
      workshop window, but here it came through the gap between the sheds. Mara held the corner of
      the list against her knee and wrote the first measurement in pencil. When the water calmed,
      she checked the second measurement and put a box around it.</p>
      <p>She waited while a cart rolled past the bench. One wheel had lost a strip of rubber, so she
      could hear it once each turn until the cart reached the far end of the pier. As the sound grew
      faint, the bell over the harbor office rang. She left the boards on their narrow edges to dry.</p>
      <h2>The brass bell</h2>
      <p>From the steps, the bell sounded closer than it looked. Mara stood still and counted the
      space between the strokes. When the last note had faded, she put the list in her pocket and
      turned the skiff toward the slip. The faded red mark on the rope was level with the ring.</p>
      <p>She asked the keeper why the bell hung beneath a roof. He pointed to the lines left by the
      rain on the stone wall. In winter the water froze where those lines met the edge of the roof.
      A narrow board kept the drips from freezing on the bell, but it had split during the last
      storm. He laid the two pieces on the counter and asked if she could trace the shape.</p>
      <p>Mara drew around the longer piece and marked its three holes. The shortest edge had been
      cut on a slant so that rain would fall away from the wall. She folded the drawing along that
      edge and slid it into the list. By the time she came out, the sky had cleared over the ferry
      landing, and the boards on the bench were dry enough to carry.</p>
      <p>At the workshop she put the drawings under a clean weight. The green clock above the door
      was slow, and for once she knew exactly how far behind it was. She made a note in the margin
      to bring a screwdriver back to the harbor before the evening ferry.</p>
    """
    chapters = [
        xhtml(chapter_titles[0], first, style +
              '<link rel="preconnect" href="https://example.invalid/" />'
              '<style>@import url(https://example.invalid/inline.css);</style>'),
        xhtml(chapter_titles[1], harbor_notes, style),
    ]
    if version == 3:
        nav_name = "nav.xhtml"
        nav_item = '<item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>'
        toc = ""
        modified = '<meta property="dcterms:modified">2026-12-02T00:00:00Z</meta>'
        links = "".join(f'<li><a href="{path}">{label}</a></li>'
                        for path, label in zip(chapter_names, chapter_titles))
        nav = xhtml("Contents", '<nav xmlns:epub="http://www.idpf.org/2007/ops" '
                    f'epub:type="toc"><h1>Contents</h1><ol>{links}</ol></nav>')
    else:
        nav_name = "toc.ncx"
        nav_item = '<item id="nav" href="toc.ncx" media-type="application/x-dtbncx+xml"/>'
        toc = ' toc="nav"'
        modified = ""
        points = "".join(
            f'<navPoint id="chapter-{i}" playOrder="{i}"><navLabel><text>{label}</text></navLabel>'
            f'<content src="{path}"/></navPoint>'
            for i, (path, label) in enumerate(zip(chapter_names, chapter_titles), 1)
        )
        nav = f"""<?xml version="1.0" encoding="UTF-8"?>
<ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1">
<head><meta name="dtb:uid" content="{IDENTIFIER}"/><meta name="dtb:depth" content="1"/>
<meta name="dtb:totalPageCount" content="0"/><meta name="dtb:maxPageNumber" content="0"/></head>
<docTitle><text>{TITLE}</text></docTitle><navMap>{points}</navMap></ncx>
"""

    package = f"""<?xml version="1.0" encoding="UTF-8"?>
<package xmlns="http://www.idpf.org/2007/opf" unique-identifier="book-id" version="{version}.0">
 <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
  <dc:identifier id="book-id">{IDENTIFIER}</dc:identifier><dc:title>{TITLE}</dc:title>
  <dc:language>en</dc:language>{modified}
 </metadata>
 <manifest>
  <item id="chapter-1" href="{chapter_names[1]}" media-type="application/xhtml+xml"/>
  <item id="chapter-2" href="{chapter_names[0]}" media-type="application/xhtml+xml"/>
  <item id="art" href="art/window.png" media-type="image/png"/>
  <item id="css" href="styles/main.css" media-type="text/css"/>
  {nav_item}
 </manifest>
 <spine{toc}><itemref idref="chapter-2"/><itemref idref="chapter-1"/></spine>
</package>
"""
    container = """<?xml version="1.0" encoding="UTF-8"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
<rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles>
</container>
"""
    files = {
        "mimetype": "application/epub+zip",
        "META-INF/container.xml": container,
        "OEBPS/content.opf": package,
        f"OEBPS/{chapter_names[1]}": chapters[1],
        f"OEBPS/{chapter_names[0]}": chapters[0],
        "OEBPS/art/window.png": art,
        "OEBPS/styles/main.css": '@import url(https://example.invalid/outside.css);\n'
                                'body { line-height: 1.45; }\nimg { max-width: 100%; }\n',
        f"OEBPS/{nav_name}": nav,
    }
    with ZipFile(target, "w") as book:
        for name, data in files.items():
            info = ZipInfo(name, (2026, 12, 2, 0, 0, 0))
            info.create_system = 3
            info.external_attr = 0o100644 << 16
            method = ZIP_STORED if name == "mimetype" else ZIP_DEFLATED
            book.writestr(info, data, compress_type=method, compresslevel=9)


def make_mokuro(target, assets):
    image_dir = target / "Demo"
    image_dir.mkdir(parents=True, exist_ok=True)
    design = json.loads((SOURCE / "source/fixture-design.json").read_bytes())
    pages = []
    for index, config in enumerate(design["comics"], 1):
        image = f"page-{index}.png"
        truth = json.loads(assets[f'{config["id"]}.json'])
        (image_dir / image).write_bytes(assets[truth["image"]])
        blocks = []
        vertical = truth["direction"] == "vertical-rl"
        for line, layout in zip(truth["lines"], config["lines"], strict=True):
            left, top, right, bottom = line["bbox"]
            advance = layout["step"]
            pixels = len(line["characters"]) * advance
            if vertical:
                x, y = layout["x"] - advance / 2, layout["y"]
                box = [x, y, x + advance, y + pixels]
            else:
                x, y = layout["x"], layout["y"]
                box = [x, y, max(x + pixels, right), max(y + advance, bottom)]
            assert box[0] <= left <= right <= box[2] and box[1] <= top <= bottom <= box[3]
            blocks.append(dict(box=box, vertical=vertical, font_size=advance, lines=[line["text"]],
                               lines_coords=[[[left, top], [right, top], [right, bottom], [left, bottom]]]))
        pages.append(dict(img_path=image, img_width=truth["width"], img_height=truth["height"],
                          blocks=blocks))
    descriptor = dict(version="0.2.4", title="Fixture manga", pages=pages)
    (target / "Demo.mokuro").write_bytes(
        (json.dumps(descriptor, ensure_ascii=False, indent=2) + "\n").encode()
    )


def centered_text(page, text, y, size):
    text_width = pymupdf.get_text_length(text, fontname="helv", fontsize=size)
    page.insert_text(((page.rect.width - text_width) / 2, y), text, fontsize=size)
    return text_width


def make_pdf(target, image_only):
    with pymupdf.open() as pdf, pymupdf.open(stream=image_only) as artwork, pymupdf.open() as raster:
        pdf.new_page(width=420, height=520)
        pdf.new_page(width=420, height=520)
        first = pdf[0]
        centered_text(first, "Field card for a windy morning", 72, 22)
        width = centered_text(first, "cedar", 275, 50)
        center = first.rect.width / 2
        first.insert_link({"kind": pymupdf.LINK_GOTO,
                           "from": pymupdf.Rect(center - width / 2 - 2, 228,
                                                center + width / 2 + 2, 277),
                           "page": 1, "to": pymupdf.Point(0, 0)})
        centered_text(first, "Sketch the evergreen tree from the upper path.", 345, 16)
        centered_text(first, "Tag the cedar on tomorrow's map.", 410, 20)

        second = pdf[1]
        second.show_pdf_page(second.rect, artwork, 0)
        # Rasterize the standalone hit target with the PDF renderer's Base 14 Helvetica substitute.
        # Place it over blank space in the delivered image, with no PDF text operators on page 2.
        word = raster.new_page(width=280, height=76)
        centered_text(word, "harbor", 56, 62)
        pixmap = word.get_pixmap(matrix=pymupdf.Matrix(2, 2), alpha=False)
        second.insert_image(pymupdf.Rect(70, 222, 350, 298), pixmap=pixmap)
        pdf.save(target, garbage=4, deflate=True, no_new_id=True)


def ffmpeg(*args, **kwargs):
    return subprocess.run(["ffmpeg", "-v", "error", "-nostdin", *args], check=True, **kwargs)


def encode_video(source, target, subtitles):
    # Map the delivered circle and square to the existing test's 0–2 and 2–18 second windows.
    # The longer second window lets UI tests exercise the live cue, lookup, save, and dismissal.
    tracks = [(12, 48, 48), (60, 102, 384)]
    frame_bytes = 640 * 360 * 3
    raw = ffmpeg("-threads", "1", "-i", str(source), "-an", "-pix_fmt", "rgb24", "-f", "rawvideo",
                 "-", stdout=subprocess.PIPE).stdout
    assert len(raw) == 144 * frame_bytes
    with subprocess.Popen(
        ["ffmpeg", "-v", "error", "-nostdin", "-y", "-f", "rawvideo", "-pix_fmt", "rgb24",
         "-video_size", "640x360", "-framerate", "24", "-i", "pipe:0", "-an", "-c:v", "libx264",
         "-threads", "1", "-preset", "slow", "-crf", "18", "-pix_fmt", "yuv420p", "-map_metadata", "-1",
         "-fflags", "+bitexact", "-flags:v", "+bitexact", "-movflags", "+faststart", str(target)],
        stdin=subprocess.PIPE,
    ) as encoder:
        for start, end, length in tracks:
            for index in range(length):
                pos = (start + index * (end - start) // length) * frame_bytes
                encoder.stdin.write(raw[pos:pos + frame_bytes])
        encoder.stdin.close()
        if encoder.wait():
            raise RuntimeError("Could not encode the subtitle fixture")
    subtitles.write_bytes(b"""WEBVTT

00:00.000 --> 00:02.000
A round sign marks the cedar path.

00:02.000 --> 00:18.000
A blue square slides toward the harbor.
""")


def build(archive, output):
    assets = delivery_assets(archive)
    icon = output / APP_ICON
    icon.parent.mkdir(parents=True, exist_ok=True)
    icon.write_bytes(assets["app-icon.png"])
    fixtures = output / "TestFixtures"
    fixtures.mkdir(parents=True, exist_ok=True)
    with ZipFile(BytesIO(assets["illustrated-sample.epub"])) as sample:
        art = next(name for name in sample.namelist() if name.endswith(".png"))
        assert sample.read(art) == assets["epub-illustration.png"]
    make_epub(fixtures / "TestReader.epub", assets["epub-illustration.png"], 3)
    make_epub(fixtures / "TestReader2.epub", assets["epub-illustration.png"], 2)
    make_mokuro(fixtures / "TestMokuro", assets)
    make_pdf(fixtures / "TestReader.pdf", assets["image-only-ocr.pdf"])
    with tempfile.TemporaryDirectory() as temp:
        video = Path(temp) / "subtitle-sync.mp4"
        video.write_bytes(assets["subtitle-sync.mp4"])
        encode_video(video, fixtures / "TestSubtitleVideo.mp4", fixtures / "TestSubtitleTrack.vtt")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    build(args.archive, args.output)


if __name__ == "__main__":
    main()
