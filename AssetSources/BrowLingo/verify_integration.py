"""Check BrowLingo's fixture contracts without running Xcode."""

import argparse
import hashlib
import json
from pathlib import Path
import posixpath
import re
import subprocess
import tempfile
from xml.etree import ElementTree as ET
from zipfile import ZIP_STORED, ZipFile

import pymupdf

from integrate import APP_ICON, SOURCE, TITLE, XHTML, delivery_assets, ffmpeg

OPF = "{http://www.idpf.org/2007/opf}"
NS = f"{{{XHTML}}}"


def verify_icon(project, delivered):
    icon = project / APP_ICON
    assert icon.read_bytes() == delivered["app-icon.png"]
    png = pymupdf.Pixmap(icon.read_bytes())
    assert (png.width, png.height, png.n, png.alpha) == (1024, 1024, 3, 0)
    assert not b"tRNS" in icon.read_bytes()
    assert png.pixel(0, 0) == (18, 58, 65)
    svg = ET.parse(SOURCE / "source/app-icon.svg").getroot()
    assert {node.tag.split("}")[-1] for node in svg.iter()} <= {"svg", "title", "rect", "path", "circle"}
    assert not any(any("href" in key for key in node.attrib) for node in svg.iter())
    slots = json.loads(icon.with_name("Contents.json").read_bytes())["images"]
    assert len(slots) == 1 and slots[0]["filename"] == icon.name and slots[0]["size"] == "1024x1024"


def verify_epub(path, version, art):
    with ZipFile(path) as epub:
        assert epub.testzip() is None
        assert epub.infolist()[0].filename == "mimetype"
        assert epub.infolist()[0].compress_type == ZIP_STORED
        assert epub.read("mimetype") == b"application/epub+zip"
        opf = ET.fromstring(epub.read("OEBPS/content.opf"))
        assert opf.attrib["version"] == f"{version}.0"
        assert opf.findtext(f".//{{http://purl.org/dc/elements/1.1/}}title") == TITLE
        items = {item["id"]: item["href"] for item in (node.attrib for node in opf.findall(f".//{OPF}item"))}
        assert list(items)[:2] == ["chapter-1", "chapter-2"]
        assert all("OEBPS/" + path in epub.namelist() for path in items.values())
        spine = [items[node.attrib["idref"]] for node in opf.findall(f".//{OPF}itemref")]
        assert spine == ["chapters/chapter-2.xhtml", "chapters/chapter-1.xhtml"]
        first, second = [ET.fromstring(epub.read(f"OEBPS/{path}")) for path in spine]
        assert first.findtext(f".//{NS}h1") == "Window notes"
        assert first.findtext(f".//{NS}span") == "cedar"
        assert second.find(f".//{NS}h1").attrib["id"] == "harbor"
        assert first.find(f".//{NS}a").attrib["href"] == "chapter-1.xhtml#harbor"
        assert first.find(f".//{NS}link").attrib["href"] == "../styles/main.css"
        assert first.find(f".//{NS}script") is not None and first.find(f".//{NS}iframe") is not None
        image = first.find(f".//{NS}img")
        assert image.attrib["alt"] == "Sunlight through a workshop window"
        image_path = posixpath.normpath(posixpath.join("OEBPS", posixpath.dirname(spine[0]), image.attrib["src"]))
        assert epub.read(image_path) == art


def verify_mokuro(folder, delivered):
    pages = json.loads((folder / "Demo.mokuro").read_bytes())["pages"]
    assert len(pages) == 2
    for page, direction in zip(pages, ["vertical", "horizontal"], strict=True):
        truth = json.loads(delivered[f"comic-{direction}.json"])
        image = (folder / "Demo" / page["img_path"]).read_bytes()
        assert image == delivered[truth["image"]]
        png = pymupdf.Pixmap(image)
        assert (png.width, png.height) == (page["img_width"], page["img_height"]) == (1000, 760)
        assert len(page["blocks"]) == 2
        for block, line in zip(page["blocks"], truth["lines"], strict=True):
            assert block["vertical"] == (direction == "vertical")
            assert block["lines"] == [line["text"]]
            x0, y0, x1, y1 = block["box"]
            assert 0 <= x0 < x1 <= 1000 and 0 <= y0 < y1 <= 760
            for index, glyph in enumerate(line["characters"]):
                left, top, right, bottom = glyph["bbox"]
                assert x0 <= left < right <= x1 and y0 <= top < bottom <= y1
                local_center = (top + bottom) / 2 - y0 if block["vertical"] else (left + right) / 2 - x0
                assert int(local_center / block["font_size"]) == index
    x = 0.7725 * 1000
    y = (329.5 / 760) * 760
    line = json.loads(delivered["comic-vertical.json"])["lines"][1]
    left, top, right, bottom = line["characters"][2]["bbox"]
    assert line["characters"][2]["char"] == "来" and left < x < right and top < y < bottom


def verify_pdf(path, delivered):
    with pymupdf.open(path) as pdf, pymupdf.open(stream=delivered["image-only-ocr.pdf"]) as source:
        assert len(pdf) == 2
        first, second = pdf
        assert first.rect == second.rect == pymupdf.Rect(0, 0, 420, 520)
        words = [pymupdf.Rect(word[:4]) for word in first.get_text("words") if word[4] == "cedar"]
        assert len(words) == 2 and not words[0].intersects(words[1])
        assert words[0].contains(pymupdf.Point(210, 260))
        assert "evergreen tree" in first.get_text()
        links = first.get_links()
        assert len(links) == 1 and links[0]["page"] == 1
        assert links[0]["from"].intersects(words[0]) and not links[0]["from"].intersects(words[1])
        assert not source[0].get_text().strip()
        assert all(not pdf.extract_font(font[0])[3] for font in first.get_fonts())
        assert not second.get_text().strip() and not second.get_fonts()
        source_images = source[0].get_images()
        images = second.get_images()
        assert len(source_images) == 1 and len(images) == 2
        source_raster = pymupdf.Pixmap(source, source_images[0][0])
        assert (source_raster.width, source_raster.height) == (1240, 1754)
        raster = next(pymupdf.Pixmap(pdf, image[0]) for image in images if image[2:4] == (1240, 1754))
        assert raster.samples == source_raster.samples
        page = second.get_pixmap()
        dark = [(x, y) for y in range(232, 290) for x in range(75, 345) if max(page.pixel(x, y)) < 100]
        assert dark
        assert 95 < min(x for x, _ in dark) < 160 and 260 < max(x for x, _ in dark) < 325
        assert min(y for _, y in dark) < 260 < max(y for _, y in dark)


def probe(path, mode):
    data = subprocess.check_output(["ffprobe", "-v", "error", "-of", "json", mode, str(path)])
    return json.loads(data)


def cues(path):
    return [(round(float(packet["pts_time"]) * 1000),
             round(float(packet["duration_time"]) * 1000))
            for packet in probe(path, "-show_packets")["packets"]]


def video_frames(path, count):
    streams = probe(path, "-show_streams")["streams"]
    assert len(streams) == 1
    stream = streams[0]
    assert (stream["codec_name"], stream["pix_fmt"], stream["width"], stream["height"]) == ("h264", "yuv420p", 640, 360)
    assert stream["r_frame_rate"] == "24/1" and int(stream["nb_frames"]) == count
    assert float(stream["duration"]) * 24 == count
    decoded = ffmpeg("-threads", "1", "-i", str(path), "-an", "-pix_fmt", "rgb24", "-f", "rawvideo",
                     "-", stdout=subprocess.PIPE).stdout
    assert len(decoded) == count * 640 * 360 * 3
    return decoded


def pixel(frames, index, x, y=180):
    offset = ((index * 360 + y) * 640 + x) * 3
    return frames[offset:offset + 3]


def near_color(actual, hex_color):
    return max(abs(a - b) for a, b in zip(actual, bytes.fromhex(hex_color), strict=True)) <= 12


def verify_video(fixtures, delivered):
    with tempfile.TemporaryDirectory() as temp:
        originals = Path(temp)
        for suffix in ("mp4", "srt", "vtt"):
            name = f"subtitle-sync.{suffix}"
            (originals / name).write_bytes(delivered[name])
        assert cues(originals / "subtitle-sync.srt") == cues(originals / "subtitle-sync.vtt") == [
            (500, 1500), (2500, 1750), (4500, 1250)
        ]
        frames = video_frames(originals / "subtitle-sync.mp4", 144)
        for frame in range(144):
            milliseconds = frame * 1000 // 24
            color = "123A41"
            center = 320
            if 500 <= milliseconds < 2000:
                color = "FFBA69"
            elif 2500 <= milliseconds < 4250:
                color = "79D4EA"
                center = 185 + (milliseconds - 2500) * 270 // 1750
            elif 4500 <= milliseconds < 5750:
                color = "A8E4AB"
            assert near_color(pixel(frames, frame, center), color)
        del frames
    assert cues(fixtures / "TestSubtitleTrack.vtt") == [(0, 2000), (2000, 16000)]
    frames = video_frames(fixtures / "TestSubtitleVideo.mp4", 432)
    for frame in range(432):
        if frame < 48:
            assert near_color(pixel(frames, frame, 320), "FFBA69")
        else:
            source_frame = (frame - 48) * 42 // 384
            milliseconds = (source_frame + 60) * 1000 // 24
            center = 185 + (milliseconds - 2500) * 270 // 1750
            assert near_color(pixel(frames, frame, center), "79D4EA")


def verify_release(project):
    pbx = (project / "Browlingo.xcodeproj/project.pbxproj").read_text(encoding="utf-8")
    resource_lists = re.findall(r"isa = PBXResourcesBuildPhase;.*?files = \((.*?)\);", pbx, re.S)
    fixture_children = re.search(r"/\* TestFixtures \*/ = \{.*?children = \((.*?)\);", pbx, re.S)[1]
    fixture_refs = set(re.findall(r"[A-Z0-9]{23,24}", fixture_children))
    build_files = dict(re.findall(r"([A-Z0-9]{23,24})(?: /\* [^*]+ \*/)? = \{\s*isa = PBXBuildFile;\s*fileRef = ([A-Z0-9]{23,24});", pbx))
    paths = dict(re.findall(r'([A-Z0-9]{23,24})(?: /\* [^*]+ \*/)? = \{\s*isa = PBXFileReference;[^}]*?path = "?([^";]+)"?;', pbx))
    app_refs, unit_refs = ({build_files[key] for key in re.findall(r"[A-Z0-9]{23,24}", resources)}
                          for resources in resource_lists[:2])
    excludes = set(re.findall(r"(\S+),", re.search(r"EXCLUDED_SOURCE_FILE_NAMES = \((.*?)\);", pbx, re.S)[1]))
    app_fixture_names = {paths[key] for key in app_refs & fixture_refs}
    assert app_fixture_names <= excludes
    assert {"TestReader.epub", "TestMokuro", "TestReader.pdf", "TestSubtitleVideo.mp4",
            "TestSubtitleTrack.vtt"} <= app_fixture_names
    assert {"TestReader.epub", "TestReader2.epub", "TestMokuro", "TestReader.pdf",
            "TestSubtitleTrack.vtt"} <= {paths[key] for key in unit_refs & fixture_refs}
    assert "AssetSources" not in pbx and not re.search(r"\.(?:ttf|ttc|otf|woff2?)\b", pbx, re.I)
    assert list((project / APP_ICON.parent).glob("*.png")) == [project / APP_ICON]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    args = parser.parse_args()
    project = SOURCE.parents[1]
    delivered = delivery_assets(args.archive)
    fixtures = project / "TestFixtures"
    for line in (SOURCE / "integration-sha256sums.txt").read_text(encoding="utf-8").splitlines():
        digest, relative = line.split()
        assert hashlib.sha256((project / relative).read_bytes()).hexdigest() == digest, relative
    verify_icon(project, delivered)
    verify_epub(fixtures / "TestReader.epub", 3, delivered["epub-illustration.png"])
    verify_epub(fixtures / "TestReader2.epub", 2, delivered["epub-illustration.png"])
    verify_mokuro(fixtures / "TestMokuro", delivered)
    verify_pdf(fixtures / "TestReader.pdf", delivered)
    verify_video(fixtures, delivered)
    verify_release(project)
    print("Icon, EPUB 2/3, Mokuro geometry, PDF, subtitle frames and Release resource references passed.")


if __name__ == "__main__":
    main()
