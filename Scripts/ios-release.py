"""Check release resources and optionally package an unsigned physical-iOS build."""

import argparse
import hashlib
import json
from pathlib import Path, PurePosixPath
import plistlib
import struct
import zipfile


ROOT = Path(__file__).resolve().parents[1]
BUNDLE_ID = "org.browlingo.browlingo"
MIN_IOS = 26
BUNDLE_NAME = "Browlingo.app"
EXECUTABLE = "Browlingo"
IPA_NAME = "Browlingo-unsigned.ipa"

# Apple's mach-o/loader.h and mach/machine.h.
MH_MAGIC_64 = 0xFEEDFACF
MH_EXECUTE = 2
CPU_TYPE_ARM64 = 0x0100000C
CPU_SUBTYPE_MASK = 0x00FFFFFF
PLATFORM_IOS = 2
LC_BUILD_VERSION = 0x32
LC_CODE_SIGNATURE = 0x1D
SIGNING_FILES = {"_CodeSignature", "CodeResources", "embedded.mobileprovision", "embedded.provisionprofile"}


def require(condition, message):
    if not condition:
        raise SystemExit(message)


def check_release(app):
    for name in ("Reading.js", "PageAnalysis.js", "TranslatePage.js"):
        require((app / name).is_file(), f"Missing Release resource: {name}")

    fixtures = {path.name for path in (ROOT / "TestFixtures").rglob("*")}
    leaked = fixtures.intersection(path.name for path in app.rglob("*"))
    require(not leaked, f"Unexpected test fixture in Release app: {', '.join(sorted(leaked))}")

    asset_source_names = {
        "AssetSources", "app-icon.svg", "fixture-design.json", "verification.log",
        "integration-sha256sums.txt", "noto-sans-cjk-ofl.txt", "build-and-validation-tools.md",
        "generate.py", "integrate.py", "verify.py", "verify_integration.py",
        "generate_dictionary_fixtures.py", "dictionary-fixtures-sha256.txt", "dictionary-fixtures.md",
    }
    font_suffixes = {".ttc", ".ttf", ".otf", ".woff", ".woff2"}
    for path in app.rglob("*"):
        require(path.name not in asset_source_names and path.suffix.lower() not in font_suffixes,
                f"Unexpected asset source or font data in Release app: {path.name}")

    independent = ROOT / "IndependentLanguagePacks"
    check_pack_distribution(independent)
    published = {"language-rules-v1.json"}
    for folder in (ROOT / "LanguagePacks", independent):
        published.update(path.name for path in folder.glob("*.json"))
    for file in app.rglob("*.json"):
        require(file.name not in published, f"Production language pack or catalog found in Release app: {file.name}")
        try:
            value = json.loads(file.read_bytes())
        except (ValueError, OSError):
            continue
        if isinstance(value, dict):
            require(value.get("family") != "browlingo-independent"
                    and not {"version", "origin", "profiles"} <= value.keys()
                    and not {"format", "language", "version", "classes", "rules"} <= value.keys(),
                    f"Language rules found in Release app: {file.name}")


def check_pack_distribution(directory):
    catalog = json.loads((directory / "catalog.json").read_bytes())
    require(catalog.get("family") == "browlingo-independent" and catalog.get("format") == 1,
            "Unexpected independent pack catalog format.")
    releases = catalog["packs"]
    codes = [release["language"] for release in releases]
    require(sorted(codes) == ["en", "ja", "ko"], "Expected one independent release for each supported language.")
    for release in releases:
        code = release["language"]
        revision = release["revision"]
        digest = release["sha256"]
        require(type(revision) is int and 1 <= revision <= 1_000_000 and release["schema"] == 1
                and len(digest) == 64 and all(character in "0123456789abcdef" for character in digest),
                f"Invalid independent release metadata: {code}.")
        asset = directory / f"{code}-r{revision}-{digest}.json"
        data = asset.read_bytes()
        require(0 < len(data) <= 131_072 and len(data) == release["size"]
                and hashlib.sha256(data).hexdigest() == digest, f"Catalog does not match {asset}.")
        pack = json.loads(data)
        require(pack["family"] == catalog["family"] and pack["language"] == code and pack["revision"] == revision
                and pack["version"] == release["schema"]
                and [profile["languages"] for profile in pack["profiles"]] == [[code]],
                f"Independent pack identity does not match {asset}.")


def check_executable(executable):
    with executable.open("rb") as stream:
        header = stream.read(32)
        require(len(header) == 32, "The iOS executable has an incomplete Mach-O header.")
        magic, cpu, subtype, kind, ncmds, command_bytes, _, _ = struct.unpack("<8I", header)
        require(magic == MH_MAGIC_64 and cpu == CPU_TYPE_ARM64 and subtype & CPU_SUBTYPE_MASK == 0
                and kind == MH_EXECUTE, "Expected a thin arm64 Mach-O executable.")
        require(0 < command_bytes <= 1024 * 1024 and 0 < ncmds <= command_bytes // 8,
                "Invalid Mach-O load command counts.")
        commands = stream.read(command_bytes)

    require(len(commands) == command_bytes, "The Mach-O load commands are truncated.")
    offset = 0
    versions = []
    for _ in range(ncmds):
        require(offset + 8 <= len(commands), "Malformed Mach-O load command header.")
        kind, size = struct.unpack_from("<2I", commands, offset)
        require(size >= 8 and size % 8 == 0 and offset + size <= len(commands), "Invalid Mach-O load command size.")
        require(kind != LC_CODE_SIGNATURE, "The iOS executable contains a code signature.")
        if kind == LC_BUILD_VERSION:
            require(size >= 24, "Malformed Mach-O build version.")
            versions.append(struct.unpack_from("<3I", commands, offset + 8))
        offset += size

    require(offset == len(commands), "Mach-O load commands do not match the header.")
    require(len(versions) == 1 and versions[0][:2] == (PLATFORM_IOS, MIN_IOS << 16)
            and versions[0][2] >= MIN_IOS << 16, f"Expected physical iOS with a Mach-O deployment target of {MIN_IOS}.0.")


def package_ipa(app, directory):
    require(app.name == BUNDLE_NAME and app.is_dir() and not app.is_symlink(), f"Expected a regular {BUNDLE_NAME}.")
    entries = sorted(app.rglob("*"))
    for entry in entries:
        require(not entry.is_symlink() and (entry.is_dir() or entry.is_file()) and "\\" not in entry.name,
                f"Unsupported bundle entry: {entry.relative_to(app)}")
        require(entry.name not in SIGNING_FILES, f"Signing or provisioning data found: {entry.relative_to(app)}")
        require(entry.suffix not in (".dylib", ".framework", ".appex"),
                f"Unexpected embedded code in Browlingo: {entry.relative_to(app)}")

    check_release(app)
    for name in ("Info.plist", "Assets.car", "PrivacyInfo.xcprivacy", EXECUTABLE):
        require((app / name).is_file(), f"The physical build is missing {name}.")
    info = plistlib.loads((app / "Info.plist").read_bytes())
    require(info.get("CFBundleIdentifier") == BUNDLE_ID and info.get("CFBundleExecutable") == EXECUTABLE
            and info.get("CFBundlePackageType") == "APPL", "Unexpected app bundle identity.")
    require(info.get("CFBundleSupportedPlatforms") == ["iPhoneOS"] and info.get("DTPlatformName") == "iphoneos"
            and 1 in info.get("UIDeviceFamily", []), "Expected an iPhone device bundle.")
    require(info.get("MinimumOSVersion") in (f"{MIN_IOS}.0", f"{MIN_IOS}.0.0"), "Unexpected minimum iOS version.")
    check_executable(app / EXECUTABLE)

    directory.mkdir(parents=True, exist_ok=True)
    ipa = directory / IPA_NAME
    with zipfile.ZipFile(ipa, mode="x", compression=zipfile.ZIP_DEFLATED) as archive:
        for entry in entries:
            if entry.is_file():
                target = PurePosixPath("Payload", BUNDLE_NAME, entry.relative_to(app).as_posix())
                archive.write(entry, target.as_posix())
    with zipfile.ZipFile(ipa) as archive:
        require(archive.testzip() is None, "IPA failed ZIP integrity verification.")

    with ipa.open("rb") as stream:
        digest = hashlib.file_digest(stream, "sha256").hexdigest()
    (directory / f"{IPA_NAME}.sha256").write_text(f"{digest}  {IPA_NAME}\n", encoding="ascii")
    print(f"Verified unsigned iPhone IPA: {ipa}")
    print(f"SHA-256: {digest}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("--unsigned-ipa", type=Path, metavar="DIRECTORY")
    args = parser.parse_args()
    if args.unsigned_ipa is None:
        check_release(args.app)
    else:
        package_ipa(args.app, args.unsigned_ipa)


if __name__ == "__main__":
    main()
