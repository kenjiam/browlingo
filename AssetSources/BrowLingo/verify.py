#!/usr/bin/env python3
"""Check generated fixtures through ordinary readers and compare their SHA-256."""
import argparse
from hashlib import sha256
from io import BytesIO
import json
from pathlib import Path
import subprocess
import tempfile
from xml.etree import ElementTree
from zipfile import ZIP_STORED, ZipFile

from PIL import Image, ImageChops

from generate import ROOT, SOURCE, timestamp


def read_json(path):
    return json.loads(path.read_text(encoding="utf-8"))


def run(*command):
    return subprocess.check_output(command)


def check_digests(directory):
    expected = {}
    for line in (ROOT / "sha256sums.txt").read_text(encoding="utf-8").splitlines():
        digest, name = line.split("  ", 1)
        expected[name] = digest
    assert {path.name for path in directory.iterdir()} == set(expected)
    for name, digest in expected.items():
        assert sha256((directory / name).read_bytes()).hexdigest() == digest, name
    print(f"SHA-256: {len(expected)} generated files matched")


def check_icon(directory):
    svg = ElementTree.parse(SOURCE / "app-icon.svg").getroot()
    elements = {node.tag.rsplit("}", 1)[-1] for node in svg.iter()}
    assert elements <= {"svg", "title", "rect", "path", "circle"}
    with Image.open(directory / "app-icon.png") as image:
        assert image.format == "PNG" and image.size == (1024, 1024) and image.mode == "RGB"
        assert not {"transparency", "icc_profile", "exif"} & image.info.keys()
    print("Icon: geometric SVG and opaque 1024×1024 RGB PNG")


def check_dictionary(directory, design):
    entries = read_json(directory / "dictionary-entries.json")
    rules = read_json(directory / "lookup-cases.json")
    assert entries == design["dictionary"] and rules == design["rules"]
    by_key = {entry["entry"]: entry for entry in entries}
    assert len(by_key) == len(entries)
    for rule in rules:
        assert rule["surface"] in by_key[rule["expected_entry"]]["example"]
    print(f"Dictionary: {len(entries)} entries and {len(rules)} matching lookup cases")


def check_epub(directory, config):
    with ZipFile(directory / "illustrated-sample.epub") as book:
        assert book.testzip() is None
        mimetype = book.infolist()[0]
        assert mimetype.filename == "mimetype" and mimetype.compress_type == ZIP_STORED and not mimetype.extra
        assert book.read(mimetype) == b"application/epub+zip"
        container = ElementTree.fromstring(book.read("META-INF/container.xml"))
        package_path = container.find(".//{*}rootfile").attrib["full-path"]
        package = ElementTree.fromstring(book.read(package_path))
        manifest = {item.attrib["id"]: item.attrib for item in package.findall("./{*}manifest/{*}item")}
        prefix = package_path.rsplit("/", 1)[0]
        assert {f"{prefix}/{item['href']}" for item in manifest.values()} == (
            set(book.namelist()) - {"mimetype", "META-INF/container.xml", package_path}
        )
        page_id = package.find("./{*}spine/{*}itemref").attrib["idref"]
        page = ElementTree.fromstring(book.read(f"{prefix}/{manifest[page_id]['href']}"))
        nav = ElementTree.fromstring(book.read(f"{prefix}/{manifest['nav']['href']}"))
        assert nav.find(".//{*}a").attrib["href"] == manifest[page_id]["href"]
        figure = page.find(".//{*}figure")
        assert figure.find("{*}figcaption").text == config["caption"]
        picture = figure.find("{*}img")
        assert picture.attrib["alt"] == config["alt"]
        graphic = book.read(f"{prefix}/{picture.attrib['src']}")
        assert graphic == (directory / "epub-illustration.png").read_bytes()
        with Image.open(BytesIO(graphic)) as image:
            assert image.size == (800, 560)
            image.verify()
    print("EPUB: ZIP and XML valid, navigation and image resolve, standalone PNG matches embedded bytes")


def check_comics(directory, configs):
    for config in configs:
        truth = read_json(directory / f"{config['id']}.json")
        with Image.open(directory / truth["image"]) as image:
            assert image.size == (config["width"], config["height"]) == (truth["width"], truth["height"])
            assert truth["direction"] == config["direction"]
            assert len(truth["lines"]) == len(config["lines"])
            vertical = truth["direction"] == "vertical-rl"
            last_column = image.width
            count = 0
            for line, expected in zip(truth["lines"], config["lines"]):
                assert line["text"] == expected["text"] == "".join(glyph["char"] for glyph in line["characters"])
                if vertical:
                    assert line["bbox"][2] < last_column
                    last_column = line["bbox"][0]
                last = 0
                axis = 1 if vertical else 0
                for glyph in line["characters"]:
                    left, top, right, bottom = glyph["bbox"]
                    assert 0 <= left < right <= image.width and 0 <= top < bottom <= image.height
                    assert glyph["bbox"][axis] >= last
                    last = glyph["bbox"][axis + 2]
                    crop = image.crop(glyph["bbox"])
                    difference = ImageChops.difference(crop, Image.new("RGB", crop.size, "white"))
                    assert difference.getbbox() == (0, 0, crop.width, crop.height), glyph
                    count += 1
                crop = image.crop(line["bbox"])
                assert ImageChops.difference(crop, Image.new("RGB", crop.size, "white")).getbbox() == (
                    0, 0, crop.width, crop.height
                )
        print(f"OCR layout: {config['id']}, {len(truth['lines'])} lines and {count} tight glyph boxes")


def check_japanese_ocr(directory, configs, tessdata):
    with tempfile.TemporaryDirectory(prefix="browlingo-comic-") as temp:
        for config in configs:
            truth = read_json(directory / f"{config['id']}.json")
            boxes = [line["bbox"] for line in truth["lines"]]
            pad = 13
            region = (min(b[0] for b in boxes) - pad, min(b[1] for b in boxes) - pad,
                      max(b[2] for b in boxes) + pad, max(b[3] for b in boxes) + pad)
            raster = Path(temp) / truth["image"]
            with Image.open(directory / truth["image"]) as image:
                image.crop(region).save(raster)
            vertical = truth["direction"] == "vertical-rl"
            lang, psm = ("jpn_vert", "5") if vertical else ("jpn", "6")
            recognized = run("tesseract", str(raster), "stdout", "--tessdata-dir",
                             str(tessdata), "-l", lang, "--psm", psm).decode()
            lines = ["".join(line.split()) for line in recognized.splitlines() if line.strip()]
            assert lines == [line["text"] for line in truth["lines"]], recognized
            print(f"Japanese OCR: {config['id']} speech region: {' / '.join(lines)}")


def check_pdf(directory, config):
    pdf = str(directory / "image-only-ocr.pdf")
    assert run("pdftotext", pdf, "-").strip() == b""
    assert len(run("pdffonts", pdf).splitlines()) == 2
    listing = run("pdfimages", "-list", pdf).decode().splitlines()[2:]
    assert len(listing) == 1
    assert listing[0].split()[:5] == ["1", "0", "image", str(config["width"]), str(config["height"])]
    with tempfile.TemporaryDirectory(prefix="browlingo-pdf-") as temp:
        raster = str(Path(temp) / "page")
        run("pdftoppm", "-r", "144", "-png", "-singlefile", pdf, raster)
        recognized = run("tesseract", raster + ".png", "stdout", "-l", "eng", "--psm", "3").decode()
    assert [line for line in recognized.splitlines() if line.strip()] == config["lines"], recognized
    print("PDF: single raster page, empty text extraction, English OCR matches both original sentences")
    for line in config["lines"]:
        print(f"  {line}")


def check_video(directory, config):
    mp4 = str(directory / "subtitle-sync.mp4")
    streams = json.loads(run("ffprobe", "-v", "error", "-show_streams", "-of", "json", mp4))["streams"]
    assert len(streams) == 1
    stream = streams[0]
    width, height, fps = (config[key] for key in ("width", "height", "fps"))
    frames = config["duration_ms"] * fps // 1000
    assert (stream["codec_name"], stream["pix_fmt"]) == ("h264", "yuv420p")
    assert (stream["width"], stream["height"], stream["r_frame_rate"]) == (width, height, f"{fps}/1")
    assert int(stream["nb_frames"]) == frames and float(stream["duration"]) * 1000 == config["duration_ms"]

    for extension, separator in [("srt", ","), ("vtt", ".")]:
        subtitle = directory / f"subtitle-sync.{extension}"
        blocks = subtitle.read_text(encoding="utf-8").strip().split("\n\n")
        if extension == "vtt":
            assert blocks.pop(0) == "WEBVTT"
        assert len(blocks) == len(config["cues"])
        for index, (block, cue) in enumerate(zip(blocks, config["cues"]), 1):
            start = timestamp(cue["start_ms"], separator)
            end = timestamp(cue["end_ms"], separator)
            assert block.splitlines() == [str(index), f"{start} --> {end}", cue["text"]]
        packets = json.loads(run("ffprobe", "-v", "error", "-show_packets", "-of", "json", str(subtitle)))["packets"]
        assert len(packets) == len(config["cues"])
        for packet, cue in zip(packets, config["cues"]):
            assert round(float(packet["pts_time"]) * 1000) == cue["start_ms"]
            assert round(float(packet["duration_time"]) * 1000) == cue["end_ms"] - cue["start_ms"]

    frame_bytes = width * height * 3
    decoded = run("ffmpeg", "-v", "error", "-threads", "1", "-i", mp4, "-an",
                  "-pix_fmt", "rgb24", "-f", "rawvideo", "-")
    assert len(decoded) == frames * frame_bytes
    for index in range(frames):
        time = index * 1000 // fps
        cue = next((cue for cue in config["cues"] if cue["start_ms"] <= time < cue["end_ms"]), None)
        x = width // 2
        color = "#123A41"
        if cue:
            color = cue["color"]
            if cue["shape"] == "square":
                x = 125 + (time - cue["start_ms"]) * 270 // (cue["end_ms"] - cue["start_ms"]) + 60
        pixel = index * frame_bytes + (height // 2 * width + x) * 3
        expected = bytes.fromhex(color[1:])
        assert max(abs(a - b) for a, b in zip(decoded[pixel:pixel + 3], expected)) <= 8, index
    print(f"Video: H.264/yuv420p {width}×{height}, {frames} frames at {fps} fps")
    print("Subtitles: SRT and WebVTT parsed by FFprobe, color verified in every decoded frame")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, default=ROOT / "generated")
    parser.add_argument("--tessdata", type=Path, help="Optional directory with jpn and jpn_vert models")
    parser.add_argument("--epubcheck", type=Path, help="Optional path to epubcheck.jar")
    args = parser.parse_args()
    directory = args.output.resolve()
    design = read_json(SOURCE / "fixture-design.json")
    check_digests(directory)
    check_icon(directory)
    check_dictionary(directory, design)
    check_epub(directory, design["illustration"])
    if args.epubcheck:
        print(run("java", "-jar", str(args.epubcheck), str(directory / "illustrated-sample.epub")).decode().strip())
    check_comics(directory, design["comics"])
    if args.tessdata:
        check_japanese_ocr(directory, design["comics"], args.tessdata)
    check_pdf(directory, design["pdf"])
    check_video(directory, design["video"])


if __name__ == "__main__":
    main()
