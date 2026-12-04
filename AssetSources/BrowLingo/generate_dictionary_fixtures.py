"""Generate the eight synthetic BrowLingo dictionary fixtures with Python's standard library."""

import argparse
from hashlib import sha256
from io import BytesIO
import json
from pathlib import Path
from zipfile import ZIP_STORED, ZipFile, ZipInfo

SOURCE = Path(__file__).resolve().parent
PROJECT = SOURCE.parents[1]
GENERAL_TITLE = "Browlingo Test Dictionary"
CEDAR = "A conifer with aromatic timber."
HARBOR = "A protected stretch of water where vessels can moor."


def encode(value):
    return (json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":")) + "\n").encode("utf-8")


def row(term, gloss, *, reading="", tags="", score=10, detail=None):
    definitions = [gloss]
    if detail is not None:
        definitions.append({"type": "text", "text": detail})
    return [term, reading, None, tags, score, definitions, -1, ""]


def archive(title, revision, banks, **metadata):
    """Write banks in the given physical order. Importers sort the numbered names."""
    entries = [("index.json", encode(dict(title=title, revision=revision, format=3, **metadata)))]
    entries.extend((f"term_bank_{number}.json", content if isinstance(content, bytes) else encode(content))
                   for number, content in banks)
    buffer = BytesIO()
    with ZipFile(buffer, "w", allowZip64=False) as zipped:
        for name, data in entries:
            member = ZipInfo(name, date_time=(2026, 12, 2, 0, 0, 0))
            member.compress_type = ZIP_STORED
            member.create_system = 3
            member.external_attr = 0o100644 << 16
            zipped.writestr(member, data)
    return buffer.getvalue()


def general_archives():
    harbor = row("harbor", HARBOR)
    harbor[5] = [{"type": "structured-content", "content": [
        {"tag": "summary", "content": HARBOR},
        {"tag": "a", "href": "https://example.invalid/tide-table", "content": "Check the tide chart."},
    ]}, {"type": "image", "path": "missing-dock.png"}]
    cedar = row("cedar", CEDAR, detail="The wood has a distinctive scent.")
    letter = row("便り", "A message sent to tell someone how things are going.", reading="たより")
    # Lexical filename order would put 12 before 7; the tests require numeric bank order.
    valid = archive(GENERAL_TITLE, "synthetic-1", [(12, [harbor]), (7, [cedar, letter])])
    rejected = archive(GENERAL_TITLE, "synthetic-broken", [
        (12, b"["),
        (7, [row("cedar", "Pending replacement gloss."), row("driftmarker", "Temporary rollback sentinel.")]),
    ])
    return {"TestDictionary.zip": valid, "MalformedDictionary.zip": rejected}


def japanese_archives():
    verbs = [
        row("食べる", "To have something to eat.", reading="たべる", tags="v1"),
        row("書く", "To put words on a page.", reading="かく", tags="v5k", score=35),
        row("行く", "To head toward a destination.", reading="いく", tags="v5k-s"),
        row("読む", "To make sense of written words.", reading="よむ", tags="v5"),
        row("勉強する", "To work at learning a subject.", reading="べんきょうする", tags="vs", score=40),
        row("来る", "To arrive where the speaker is.", reading="くる", tags="vk"),
        row("泳ぐ", "To move through water using the body.", reading="およぐ", tags="v5g"),
        row("遊ぶ", "To spend time at play.", reading="あそぶ", tags="v5b"),
        row("買う", "To pay for something and take it away.", reading="かう", tags="v5u"),
        row("話す", "To express something by speaking.", reading="はなす", tags="v5s"),
        row("切る", "To divide something with an edge.", reading="きる", tags="v5r"),
        row("着る", "To put on a garment.", reading="きる", tags="v1"),
    ]
    other_entries = [
        row("高い", "Situated well above the ground.", reading="たかい", tags="adj-i"),
        row("よい", "Suited to the purpose.", tags="adj-ix"),
        row("行", "One line of written characters.", reading="ぎょう", score=75),
        row("勉強", "Time devoted to learning.", reading="べんきょう", tags="vs", score=5),
        row("読める", "To manage to read the writing.", reading="よめる", tags="v1"),
        row("書いる", "Fixture decoy: nominal entry with a verb-like ending.", tags="n", score=99),
        row("来る", "Fixture decoy: ichidan class assigned to an irregular verb.", tags="v1", score=99),
    ]
    alternate = [
        row("書く", "To record an idea in writing.", reading="かく", tags="v5k", score=50),
        row("書いて", "Write it down, please.", tags="expression"),
    ]
    return {
        "TestJapaneseDictionary.zip": archive("Browlingo Japanese Fixture", "synthetic-ja-1",
                                               [(4, verbs), (13, other_entries)]),
        "TestJapaneseSecondDictionary.zip": archive("Browlingo Japanese Supplement", "synthetic-ja-appendix-1",
                                                     [(5, alternate)]),
    }


def english_archive():
    core = [
        row("go", "To set out from one place for another.", tags="v-irregular"),
        row("become", "To enter a different state.", tags="verb",
            detail="Example: Clear water becomes cloudy when chalk is stirred in."),
        row("walk", "To cover ground on foot.", tags="v-regular"),
        row("study", "To practice a subject in order to learn it.", tags="verb"),
        row("run", "To move at a pace faster than walking.", tags="v-irregular"),
        row("child", "A person below adulthood.", tags="n-count"),
        row("mouse", "A small rodent with a long tail.", tags="noun"),
        row("box", "A container made with flat sides.", tags="n"),
        row("world", "The earth and the people who live on it.", tags="noun"),
        row("owner's", "Belonging to the person who owns it.", tags="n"),
        row("look after", "To take responsibility for someone or something.", tags="verb",
            detail="harbor lantern"),
        row("after", "Following in time or order."),
        row("harbor", "A coastal inlet used for mooring."),
        row("wish", "A hope spoken aloud.", tags="noun"),
        row("wished", "Said what one hoped would happen.", tags="verb"),
    ]
    # Store the numbered senses out of rank order. Offset 8 must follow score, not row position.
    order = [7, 0, 9, 3, 5, 8, 2, 6, 1, 4]
    ranked = [row("multipage", f"Practice meaning {i:02}.", score=100 - i) for i in order]
    pos_examples = [
        row("bruise", "An untagged injury with discoloration.", score=0),
        row("bruise", "A noun-only mark from impact.", tags="noun", score=0),
        row("bruise", "To injure tissue by impact.", tags="v.", score=0),
        row("bruising", "Relentless and exhausting in effect.", tags="adj.", score=0),
        row("bruising", "Discoloration left by an impact.", tags="n", score=0),
        row("lawmaker", "A person who helps make laws.", score=0),
        row("lawmaker", "A legislator in a second synthetic entry.", tags="n. v.", score=0),
        row("lawmaker", "An incompatible adjective entry.", tags="adjective", score=0),
        row("lawmaker", "An entry with an unsupported rule label.", tags="unexpected", score=0),
        row("lawmaker", "An entry with mixed uncertain coverage.", tags="adjective other-class", score=0),
    ]
    pos_examples[6][2] = "verb"
    pos_examples[8][2] = "noun"
    return archive("Browlingo English Fixture", "synthetic-en-1", [(15, ranked), (3, core), (16, pos_examples)],
                   sourceLanguage="en", targetLanguage="en")


def chinese_archives():
    title = "Browlingo Watchmaker Glossary"
    main = row("钟表店", "A shop that sells and repairs clocks.", reading="zhong1 biao3 dian4", score=45)
    homonym = row("钟表店", "The old nickname of a workshop in this exercise.", reading="zhong4 biao3 dian4", score=10)
    secondary = row("錶店", "A storefront that specializes in watches.", reading="biao3 dian4")
    unpaired = row("旧报", "A newspaper from an earlier day.", reading="jiu4 bao4")
    spelling = {"term": main[0], "reading": main[1], "aliases": ["鐘錶店"]}
    tagged = {"sourceLanguage": "zh", "targetLanguage": "en"}
    return {
        "TestExplicitChineseDictionary.zip": archive(title, "synthetic-zh-1",
                                                      [(10, [secondary, unpaired, homonym, main])],
                                                      browlingoAliases=[spelling], **tagged),
        "TestExplicitChineseReplacement.zip": archive(title, "synthetic-zh-2", [(6, [main, secondary])], **tagged),
    }


def index_archive():
    return archive("Browlingo Index Fixture", "synthetic-index-1", [
        (8, [
            row("cedar", CEDAR),
            row("重庆", "The city where the river-route exercise begins.", reading="chóng qìng"),
            row("生物", "An organism capable of growing or reproducing.", reading="せいぶつ", score=30),
            row("生物", "Food served before it is cooked.", reading="なまもの", score=15),
            row("東京", "The city at the end of the train-route exercise."),
        ]),
    ])


def payloads():
    return {
        **general_archives(),
        **japanese_archives(),
        "TestEnglishInflectionDictionary.zip": english_archive(),
        **chinese_archives(),
        "TestStudyIndexDictionary.zip": index_archive(),
    }


def manifest(archives):
    return "".join(f"{sha256(data).hexdigest()}  {len(data):5}  {name}\n"
                   for name, data in sorted(archives.items())).encode()


def check_zip(path):
    with ZipFile(path) as zipped:
        if zipped.testzip() is not None:
            raise ValueError(f"{path.name}: CRC mismatch")
        members = zipped.infolist()
        if members[0].filename != "index.json" or members[0].compress_type != ZIP_STORED:
            raise ValueError(f"{path.name}: expected a stored index as the first member")
        index = json.loads(zipped.read(members[0]))
        if index["format"] != 3:
            raise ValueError(f"{path.name}: expected format 3")
        for bank in members[1:]:
            data = zipped.read(bank)
            if path.name == "MalformedDictionary.zip" and bank.filename == "term_bank_12.json":
                try:
                    json.loads(data)
                except json.JSONDecodeError:
                    continue
                raise ValueError(f"{path.name}: expected invalid JSON in the second bank")
            rows = json.loads(data)
            if not isinstance(rows, list) or not rows or any(
                not isinstance(entry, list) or len(entry) != 8 or not entry[0] or not entry[5]
                for entry in rows
            ):
                raise ValueError(f"{path.name}: malformed dictionary rows in {bank.filename}")


def write_or_check(archives, output, report, check):
    outputs = {output / name: data for name, data in archives.items()}
    outputs[report] = manifest(archives)
    if check:
        mismatches = [str(path) for path, data in outputs.items() if not path.is_file() or path.read_bytes() != data]
        if mismatches:
            raise SystemExit("Missing or different outputs:\n" + "\n".join(mismatches))
        for name in archives:
            check_zip(output / name)
        print(f"Verified {len(archives)} ZIPs, bank structure and their size/SHA-256 manifest.")
        return
    output.mkdir(parents=True, exist_ok=True)
    report.parent.mkdir(parents=True, exist_ok=True)
    for path, data in outputs.items():
        path.write_bytes(data)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, default=PROJECT / "TestFixtures")
    parser.add_argument("--manifest", type=Path, default=SOURCE / "dictionary-fixtures-sha256.txt")
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    write_or_check(payloads(), args.output, args.manifest, args.check)


if __name__ == "__main__":
    main()
