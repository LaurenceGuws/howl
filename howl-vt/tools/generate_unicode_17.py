#!/usr/bin/env python3
"""Combine pinned terminal-width flags with exact Wattle Unicode property IDs."""

from pathlib import Path
import re
import hashlib
import json
import struct
import sys


GBP = {
    name: value
    for value, name in enumerate(
        (
            "AtStart",
            "None",
            "Prepend",
            "CR",
            "LF",
            "Control",
            "Extend",
            "Regional_Indicator",
            "SpacingMark",
            "L",
            "V",
            "T",
            "LV",
            "LVT",
            "ZWJ",
            "Private_Expecting_RI",
        )
    )
}
ICB = {"None": 0, "Linker": 1, "Consonant": 2, "Extend": 3}
UC = {
    name: value
    for value, name in enumerate(
        (
            "Cn",
            "Cc",
            "Zs",
            "Po",
            "Sc",
            "Ps",
            "Pe",
            "Sm",
            "Pd",
            "Nd",
            "Lu",
            "Sk",
            "Pc",
            "Ll",
            "So",
            "Lo",
            "Pi",
            "Cf",
            "No",
            "Pf",
            "Lt",
            "Lm",
            "Mn",
            "Me",
            "Mc",
            "Nl",
            "Zl",
            "Zp",
            "Cs",
            "Co",
        )
    )
}


def array_body(source: str, declaration: str) -> str:
    start = source.index(declaration)
    opening = source.index("{", start)
    closing = source.index("};", opening)
    return source[opening + 1 : closing]


def integers(source: str, declaration: str) -> list[int]:
    body = array_body(source, declaration)
    return [int(value) for value in re.findall(r"\b\d+\b", body)]


def fields(line: str) -> dict[str, str]:
    return dict(re.findall(r"\.([a-z_]+)=([A-Za-z0-9_]+)", line))


def char_props(source: str) -> list[int]:
    body = array_body(source, "static const CharProps CharProps_t3[106]")
    result = []
    for line in body.splitlines():
        if "{." not in line:
            continue
        item = fields(line)
        value = int(item["shifted_width"]) << 9
        value |= int(item["is_emoji"]) << 12
        value |= UC[item["category"].removeprefix("UC_")] << 13
        value |= int(item["is_emoji_presentation_base"]) << 18
        value |= int(item["is_invalid"]) << 19
        value |= int(item["is_non_rendered"]) << 20
        value |= int(item["is_symbol"]) << 21
        value |= int(item["is_combining_char"]) << 22
        value |= int(item["is_word_char"]) << 23
        value |= int(item["is_punctuation"]) << 24
        value |= GBP[item["grapheme_break"].removeprefix("GBP_")] << 25
        value |= ICB[item["indic_conjunct_break"].removeprefix("ICB_")] << 29
        value |= int(item["is_extended_pictographic"]) << 31
        result.append(value)
    return result


def main() -> None:
    if len(sys.argv) not in (4, 5):
        raise SystemExit("usage: generate_unicode_17.py KITTY_HEADER WATTLE_UNICODE_DATA OUTPUT [--check]")
    raw = Path(sys.argv[1]).read_bytes()
    if hashlib.sha256(raw).hexdigest() != "b93c81a8c54e2cfaa7b62585f0dc93172bbe2a4e21cec6def23065720c4bfdb4":
        raise SystemExit("terminal-width source identity differs")
    source = raw.decode("utf-8")
    shared = Path(sys.argv[2])
    props = (shared / "properties.bin").read_bytes()
    meta = json.loads((shared / "manifest.json").read_text())
    if (meta["unicode"] != "17.0.0" or meta["uax29_revision"] != 47 or
        hashlib.sha256(props).hexdigest() != "e3ce9f91595e33569f4e2e9d8849bc61be7bfef153f4955ab8a8e5ff5c9bcfed"):
        raise SystemExit("Wattle Unicode property source identity differs")
    alphabet = [0, 1, 2, 3, 4, 6, 7, 8, 9, 10, 11, 12, 13, 16, 36, 37, 52, 64]
    if meta["alphabet"] != alphabet or len(props) != 29696:
        raise SystemExit("Wattle Unicode property inventory differs")
    pages = integers(source, "static const uint8_t CharProps_t1[4352]")
    values = integers(source, "static const uint8_t CharProps_t2[46592]")
    records = char_props(source)
    if (len(pages), len(values), len(records)) != (4352, 46592, 106):
        raise SystemExit("terminal property inventory differs")
    # Keep the existing single lookup and cheap width/shortcut flags.
    # Derive the shared Property ID directly from the Unicode owner,
    # checking the old GCB/InCB/EP classification for every codepoint.
    gcb_from_kitty = {1:0, 2:7, 3:1, 4:2, 5:3, 6:4, 7:6, 8:8,
                      9:9, 10:10, 11:11, 12:12, 13:13, 14:5}
    incb_from_kitty = {0:0, 1:3, 2:1, 3:2}
    mapped = {}
    for cp in range(0x110000):
        index = values[pages[cp >> 8] * 256 + (cp & 255)]
        symbol = props[8704 + props[cp >> 7] * 128 + (cp & 127)]
        value = records[index]
        old = (gcb_from_kitty[(value >> 25) & 15] |
               (incb_from_kitty[(value >> 29) & 3] << 4) |
               ((value >> 31) << 6))
        if old != alphabet[symbol]:
            raise SystemExit(f"property classification differs at U+{cp:04X}")
        if mapped.setdefault(index, symbol) != symbol:
            raise SystemExit(f"one terminal property requires two shared IDs: {index}")
    if len(mapped) != 106:
        raise SystemExit("incomplete terminal property mapping")
    # Unused low bits carry version-bound shared property ID; retain
    # old width/class flags exactly for existing terminal fast paths.
    # The no-longer-used InCB bits may be removed; no transition table.
    records = [(value & ~(3 << 29)) | mapped[i] for i, value in enumerate(records)]
    output = bytes(pages) + bytes(values) + struct.pack("<106I", *records)
    if len(output) != 51368:
        raise SystemExit("invalid combined property extent")
    destination = Path(sys.argv[3])
    if len(sys.argv) == 5:
        if sys.argv[4] != "--check" or destination.read_bytes() != output:
            raise SystemExit("combined property data drift")
    else:
        destination.write_bytes(output)


if __name__ == "__main__":
    main()
