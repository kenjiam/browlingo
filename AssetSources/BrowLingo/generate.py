#!/usr/bin/env python3
"""Build the original BrowLingo graphics and synthetic fixtures offline."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
from xml.sax.saxutils import escape
from zipfile import ZIP_DEFLATED, ZIP_STORED, ZipFile, ZipInfo
import zlib

from PIL import Image, ImageDraw, ImageFont

ROOT = Path(__file__).resolve().parent
SOURCE = ROOT / "source"
DEFAULT_FONT = Path("/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc")
FONT_HASH = "b76b0433203017ca80401b2ee0dd69350349871c4b19d504c34dbdd80541690a"
CREAM = "#FFF3D7"
TEAL = "#123A41"
FIXED_TIME = (2026, 12, 2, 0, 0, 0)


def write_json(path, content):
    path.write_text(json.dumps(content, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")


def font(path, size):
    return ImageFont.truetype(str(path), size=size, index=0, layout_engine=ImageFont.Layout.BASIC)


def icon(output):
    with tempfile.TemporaryDirectory(prefix="browlingo-icon-") as temp:
        working = Path(temp)
        raster = working / "icon.png"
        env = {**os.environ, "INKSCAPE_PROFILE_DIR": str(working / "profile"),
               "XDG_CACHE_HOME": str(working / "cache")}
        subprocess.run(
            ["inkscape", str(SOURCE / "app-icon.svg"), "--export-area-page",
             "--export-width=1024", "--export-height=1024", f"--export-filename={raster}"],
            check=True, env=env,
        )
        with Image.open(raster) as image:
            if image.convert("RGBA").getchannel("A").getextrema() != (255, 255):
                raise ValueError("The icon SVG must cover every pixel.")
            image.convert("RGB").save(output / "app-icon.png")


def illustration(config):
    image = Image.new("RGB", (800, 560), config["wall"])
    draw = ImageDraw.Draw(image)
    draw.rounded_rectangle((130, 55, 670, 392), 22, fill=TEAL)
    draw.rectangle((149, 74, 651, 370), fill=config["sky"])
    draw.ellipse((467, 105, 583, 221), fill=config["sun"])
    draw.polygon([(149, 287), (293, 209), (449, 282), (553, 243), (651, 288),
                  (651, 370), (149, 370)], fill=config["land"])
    draw.line((400, 74, 400, 370), fill=TEAL, width=13)
    draw.line((149, 252, 651, 252), fill=TEAL, width=13)
    draw.polygon([(90, 404), (710, 404), (800, 560), (0, 560)], fill=config["table"])
    draw.polygon([(180, 450), (490, 428), (623, 506), (260, 540)], fill="#DAECE7")
    draw.polygon([(343, 439), (485, 430), (565, 474), (403, 488)], fill="#FFE1A3")
    return image


def epub(output, config, image_path):
    title = escape(config["title"])
    alt = escape(config["alt"], {'"': '&quot;'})
    caption = escape(config["caption"])
    files = {
        "mimetype": b"application/epub+zip",
        "META-INF/container.xml": """<?xml version="1.0" encoding="UTF-8"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles><rootfile full-path="EPUB/package.opf" media-type="application/oebps-package+xml"/></rootfiles>
</container>
""",
        "EPUB/package.opf": f"""<?xml version="1.0" encoding="UTF-8"?>
<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="book-id" xml:lang="ja">
  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
    <dc:identifier id="book-id">urn:browlingo:synthetic:morning-marker:1</dc:identifier>
    <dc:title>{title}</dc:title>
    <dc:language>ja</dc:language>
    <meta property="dcterms:modified">2026-12-02T00:00:00Z</meta>
  </metadata>
  <manifest>
    <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
    <item id="page" href="page.xhtml" media-type="application/xhtml+xml"/>
    <item id="illustration" href="epub-illustration.png" media-type="image/png"/>
  </manifest>
  <spine><itemref idref="page"/></spine>
</package>
""",
        "EPUB/nav.xhtml": f"""<?xml version="1.0" encoding="UTF-8"?>
<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops" lang="ja" xml:lang="ja">
  <head><title>目次</title></head>
  <body><nav epub:type="toc" id="toc"><h1>目次</h1><ol><li><a href="page.xhtml">{title}</a></li></ol></nav></body>
</html>
""",
        "EPUB/page.xhtml": f"""<?xml version="1.0" encoding="UTF-8"?>
<html xmlns="http://www.w3.org/1999/xhtml" lang="ja" xml:lang="ja">
  <head><title>{title}</title></head>
  <body>
    <h1>{title}</h1>
    <figure><img src="epub-illustration.png" alt="{alt}" style="max-width:100%;height:auto;"/>
      <figcaption>{caption}</figcaption></figure>
  </body>
</html>
""",
        "EPUB/epub-illustration.png": image_path.read_bytes(),
    }
    with ZipFile(output, "w") as archive:
        for name, content in files.items():
            member = ZipInfo(name, FIXED_TIME)
            member.compress_type = ZIP_STORED if name == "mimetype" else ZIP_DEFLATED
            archive.writestr(member, content, compresslevel=9)


def cloud_panel(draw):
    draw.rectangle((38, 44, 962, 716), fill="#E0EEEC", outline=TEAL, width=6)
    draw.polygon([(41, 516), (262, 373), (437, 475), (635, 383), (959, 538),
                  (959, 712), (41, 712)], fill="#91ACA7")
    draw.polygon([(41, 658), (423, 515), (666, 526), (959, 630), (959, 712),
                  (41, 712)], fill="#698985")
    for box in [(95, 156, 277, 244), (155, 115, 343, 231), (248, 150, 426, 243)]:
        draw.ellipse(box, fill="#FAF8ED")
    draw.ellipse((185, 608, 521, 649), fill="#476967")
    draw.line((307, 564, 283, 620, 346, 596, 367, 626), fill=TEAL, width=11)
    draw.line((309, 569, 365, 538), fill=TEAL, width=11)
    draw.ellipse((289, 496, 343, 550), fill="#FFBA69", outline=TEAL, width=5)
    draw.polygon([(710, 410), (648, 520), (757, 474)], fill="white")
    draw.rounded_rectangle((689, 95, 925, 566), 60, fill="white", outline=TEAL, width=5)


def petal_panel(draw):
    draw.rectangle((38, 44, 962, 716), fill="#FAE9DF", outline=TEAL, width=6)
    draw.polygon([(42, 427), (193, 359), (193, 612), (371, 578), (488, 716), (42, 716)],
                 fill="#AAA6B9")
    draw.polygon([(959, 389), (808, 319), (808, 571), (640, 559), (555, 716), (959, 716)],
                 fill="#718C9A")
    draw.arc((241, 302, 707, 583), 345, 178, fill=TEAL, width=5)
    draw.arc((358, 370, 680, 557), 20, 220, fill=TEAL, width=5)
    for x, y in [(444, 375), (542, 429), (488, 515)]:
        draw.ellipse((x, y, x + 42, y + 22), fill="#BD5D72", outline=TEAL, width=3)
    draw.polygon([(640, 282), (731, 395), (708, 275)], fill="white")
    draw.rounded_rectangle((163, 91, 733, 309), 58, fill="white", outline=TEAL, width=5)


def comic(output, config, font_path):
    image = Image.new("RGB", (config["width"], config["height"]), CREAM)
    draw = ImageDraw.Draw(image)
    panels = {"cloud": cloud_panel, "petal": petal_panel}
    panels[config["scene"]](draw)
    face = font(font_path, config["font_px"])
    vertical = config["direction"] == "vertical-rl"
    truth = []
    for line in config["lines"]:
        characters = []
        for index, character in enumerate(line["text"]):
            mask_image = face.getmask(character, mode="L")
            mask = Image.frombytes("L", mask_image.size, bytes(mask_image))
            ink_bounds = mask.getbbox()
            mask = mask.crop(ink_bounds)
            if vertical:
                left = line["x"] - mask.width // 2
                top = line["y"] + index * line["step"] + (line["step"] - mask.height) // 2
            else:
                bearing = face.getbbox(character, anchor="ls")
                left = line["x"] + index * line["step"] + bearing[0] + ink_bounds[0]
                baseline = line["y"] + config["font_px"]
                top = baseline + bearing[1] + ink_bounds[1]
            image.paste(config["ink"], (left, top, left + mask.width, top + mask.height), mask)
            characters.append({"char": character, "bbox": [left, top, left + mask.width, top + mask.height]})
        boxes = [character["bbox"] for character in characters]
        bounds = [min(b[0] for b in boxes), min(b[1] for b in boxes),
                  max(b[2] for b in boxes), max(b[3] for b in boxes)]
        truth.append({"text": line["text"], "bbox": bounds, "characters": characters})
    image_path = output / (config["id"] + ".png")
    image.save(image_path)
    write_json(output / (config["id"] + ".json"), {
        "image": image_path.name, "width": image.width, "height": image.height,
        "direction": config["direction"], "coordinates": "top-left pixel, [left, top, right, bottom), exclusive right/bottom",
        "lines": truth,
    })


def pdf_stream(dictionary, data):
    return f"<< {dictionary} /Length {len(data)} >>\nstream\n".encode() + data + b"\nendstream"


def image_pdf(output, config, font_path):
    image = Image.new("RGB", (config["width"], config["height"]), "white")
    draw = ImageDraw.Draw(image)
    draw.rectangle((91, 151, 1149, 172), fill="#528179")
    face = font(font_path, config["font_px"])
    for index, line in enumerate(config["lines"]):
        draw.text((120, 310 + index * 100), line, fill="#181B22", font=face)
    width, height = image.size
    objects = [
        b"<< /Type /Catalog /Pages 2 0 R >>",
        b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 620 877] "
        b"/Resources << /XObject << /Im0 4 0 R >> >> /Contents 5 0 R >>",
        pdf_stream(f"/Type /XObject /Subtype /Image /Width {width} /Height {height} "
                   "/ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /FlateDecode",
                   zlib.compress(image.tobytes(), 9)),
        pdf_stream("", b"q\n620 0 0 877 0 0 cm\n/Im0 Do\nQ"),
    ]
    result = bytearray(b"%PDF-1.4\n%\xe2\xe3\xcf\xd3\n")
    offsets = []
    for number, obj in enumerate(objects, 1):
        offsets.append(len(result))
        result.extend(f"{number} 0 obj\n".encode() + obj + b"\nendobj\n")
    xref = len(result)
    result.extend(f"xref\n0 {len(objects) + 1}\n0000000000 65535 f \n".encode())
    for offset in offsets:
        result.extend(f"{offset:010d} 00000 n \n".encode())
    result.extend(f"trailer\n<< /Size {len(objects) + 1} /Root 1 0 R >>\nstartxref\n{xref}\n%%EOF\n".encode())
    output.write_bytes(result)


def timestamp(milliseconds, separator):
    seconds, fraction = divmod(milliseconds, 1000)
    minutes, seconds = divmod(seconds, 60)
    hours, minutes = divmod(minutes, 60)
    return f"{hours:02d}:{minutes:02d}:{seconds:02d}{separator}{fraction:03d}"


def video(output, config):
    width, height, fps = (config[key] for key in ("width", "height", "fps"))
    cues = config["cues"]
    for index, cue in enumerate(cues):
        start, end = (cue[key] for key in ("start_ms", "end_ms"))
        previous_end = cues[index - 1]["end_ms"] if index else 0
        if not previous_end <= start < end <= config["duration_ms"]:
            raise ValueError("Subtitle intervals must be sorted, disjoint, and inside the clip.")
        if (start * fps) % 1000 or (end * fps) % 1000:
            raise ValueError("Each cue boundary must fall on a frame.")
    for extension, separator, header in [("srt", ",", ""), ("vtt", ".", "WEBVTT\n\n")]:
        blocks = []
        for index, cue in enumerate(cues, 1):
            start = timestamp(cue["start_ms"], separator)
            end = timestamp(cue["end_ms"], separator)
            blocks.append(f"{index}\n{start} --> {end}\n{cue['text']}\n")
        (output / f"subtitle-sync.{extension}").write_bytes((header + "\n".join(blocks)).encode())
    command = [
        "ffmpeg", "-hide_banner", "-loglevel", "error", "-nostdin", "-y",
        "-f", "rawvideo", "-pixel_format", "rgb24", "-video_size", f"{width}x{height}",
        "-framerate", str(fps), "-i", "pipe:0", "-filter_threads", "1", "-an",
        "-c:v", "libx264", "-threads", "1", "-preset", "slow", "-crf", "18",
        "-pix_fmt", "yuv420p", "-map_metadata", "-1", "-fflags", "+bitexact",
        "-flags:v", "+bitexact", "-movflags", "+faststart", str(output / "subtitle-sync.mp4"),
    ]
    with subprocess.Popen(command, stdin=subprocess.PIPE) as encoder:
        for frame in range(config["duration_ms"] * fps // 1000):
            milliseconds = frame * 1000 // fps
            image = Image.new("RGB", (width, height), TEAL)
            draw = ImageDraw.Draw(image)
            for cue in cues:
                if cue["start_ms"] <= milliseconds < cue["end_ms"]:
                    color = cue["color"]
                    if cue["shape"] == "circle":
                        draw.ellipse((260, 120, 380, 240), fill=color)
                    elif cue["shape"] == "square":
                        left = 125 + (milliseconds - cue["start_ms"]) * 270 // (cue["end_ms"] - cue["start_ms"])
                        draw.rectangle((left, 120, left + 120, 240), fill=color)
                    elif cue["shape"] == "triangle":
                        draw.polygon([(320, 104), (246, 250), (394, 250)], fill=color)
                    else:
                        raise ValueError(f"Unknown shape {cue['shape']}")
            encoder.stdin.write(image.tobytes())
        encoder.stdin.close()
        if encoder.wait():
            raise subprocess.CalledProcessError(encoder.returncode, command)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, default=ROOT / "generated")
    parser.add_argument("--font", type=Path, default=DEFAULT_FONT, help="Verified Noto Sans CJK JP TTC")
    args = parser.parse_args()
    if hashlib.sha256(args.font.read_bytes()).hexdigest() != FONT_HASH:
        parser.error("The font file does not match the documented SHA-256.")
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=True)
    design = json.loads((SOURCE / "fixture-design.json").read_text(encoding="utf-8"))
    icon(output)
    write_json(output / "dictionary-entries.json", design["dictionary"])
    write_json(output / "lookup-cases.json", design["rules"])
    illustration_path = output / "epub-illustration.png"
    illustration(design["illustration"]).save(illustration_path)
    epub(output / "illustrated-sample.epub", design["illustration"], illustration_path)
    for config in design["comics"]:
        comic(output, config, args.font)
    image_pdf(output / "image-only-ocr.pdf", design["pdf"], args.font)
    video(output, design["video"])


if __name__ == "__main__":
    main()
