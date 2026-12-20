#!/usr/bin/env python3
"""Writes stdlib/std/text/unicode/Tables.hx from the Unicode Character Database: the tables std.text and std.regex read
for general categories, scripts, case mapping and grapheme breaks (ADR 0012). Also writes tests/programs/text-graphemes.hx
from GraphemeBreakTest.txt, Unicode's own cases for text.graphemes().

    scripts/generators/unicode-tables.py UCD_DIRECTORY

UCD_DIRECTORY holds UnicodeData.txt, CaseFolding.txt, SpecialCasing.txt, Scripts.txt, PropertyValueAliases.txt,
DerivedCoreProperties.txt, GraphemeBreakProperty.txt, GraphemeBreakTest.txt and emoji-data.txt of one Unicode version,
from https://www.unicode.org/Public/<version>/ucd/ (the grapheme files from its auxiliary/ folder, emoji-data.txt from
emoji/).

Each table is a string of variable-length numbers (`Tables.decode` reads them back) inside a function of its own, so a
program carries only the tables it can reach, and decodes each the first time it is used.
"""
import os
import re
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
OUTPUT = os.path.join(ROOT, "stdlib", "std", "text", "unicode", "Tables.hx")
GRAPHEME_TEST = os.path.join(ROOT, "tests", "programs", "text-graphemes.hx")

# 64 characters that need no escape in a Haxe string literal: 5 bits of a number each, and a sixth bit when more follow.
ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

CATEGORIES = ["Cn", "Lu", "Ll", "Lt", "Lm", "Lo", "Mn", "Mc", "Me", "Nd", "Nl", "No", "Pc", "Pd", "Ps", "Pe", "Pi", "Pf",
              "Po", "Sm", "Sc", "Sk", "So", "Zs", "Zl", "Zp", "Cc", "Cf", "Cs", "Co"]

GRAPHEME_BREAKS = ["Other", "CR", "LF", "Control", "Extend", "ZWJ", "Regional_Indicator", "Prepend", "SpacingMark", "L",
                   "V", "T", "LV", "LVT"]

INDIC_CONJUNCT_BREAKS = ["None", "Linker", "Consonant", "Extend"]


def encode(numbers):
    out = []
    for number in numbers:
        assert number >= 0, number
        while True:
            digit = number & 31
            number >>= 5
            out.append(ALPHABET[digit | (32 if number else 0)])
            if not number:
                break
    return "".join(out)


def lines(path):
    with open(path, encoding="utf-8") as source:
        for line in source:
            line = line.split("#")[0].strip()
            if line:
                yield [part.strip() for part in line.split(";")]


def code_range(field):
    bounds = field.split("..")
    return int(bounds[0], 16), int(bounds[-1], 16)


def property_map(path, value_of):
    values = {}
    for parts in lines(path):
        value = value_of(parts)
        if value is None:
            continue
        low, high = code_range(parts[0])
        for code in range(low, high + 1):
            values[code] = value
    return values


def runs(values, default):
    """[gap, value, ...]: each run starts `gap` after the previous run's start; the first run starts at 0."""
    out, previous_start, previous = [], 0, None
    for code in range(0x110000):
        value = values.get(code, default)
        if value != previous:
            out += [code - previous_start, value]
            previous_start, previous = code, value
    return out


def general_categories(ucd):
    values, rows = {}, list(lines(os.path.join(ucd, "UnicodeData.txt")))
    index = 0
    while index < len(rows):
        row = rows[index]
        code = int(row[0], 16)
        if row[1].endswith(", First>"):
            for each in range(code, int(rows[index + 1][0], 16) + 1):
                values[each] = CATEGORIES.index(row[2])
            index += 2
            continue
        values[code] = CATEGORIES.index(row[2])
        index += 1
    return runs(values, 0)


def category_aliases(ucd):
    """`names:members` per general category value of PropertyValueAliases.txt, a group's members from its comment."""
    out = []
    with open(os.path.join(ucd, "PropertyValueAliases.txt"), encoding="utf-8") as source:
        for line in source:
            if not line.startswith("gc ;"):
                continue
            body, _, comment = line.partition("#")
            names = [name.strip() for name in body.split(";")[1:] if name.strip()]
            members = [member.strip() for member in comment.split("|")] if comment.strip() else [names[0]]
            out.append("|".join(names) + ":" + ",".join(members))
    return out


def script_names(ucd):
    """The scripts in Scripts.txt's order of first use, each with its aliases from PropertyValueAliases.txt."""
    aliases = {}
    for parts in lines(os.path.join(ucd, "PropertyValueAliases.txt")):
        if parts[0] == "sc":
            aliases[parts[2]] = [name for name in parts[1:] if name]
    names = []
    for parts in lines(os.path.join(ucd, "Scripts.txt")):
        if parts[1] not in names:
            names.append(parts[1])
    return ["Unknown"] + [name for name in names if name != "Unknown"], aliases


def scripts(ucd, names):
    values = property_map(os.path.join(ucd, "Scripts.txt"), lambda parts: names.index(parts[1]))
    return runs(values, 0)


def grapheme_breaks(ucd):
    """Each code point's Grapheme_Cluster_Break, plus 16 when Extended_Pictographic, plus 32 times its InCB."""
    breaks = property_map(os.path.join(ucd, "GraphemeBreakProperty.txt"), lambda parts: GRAPHEME_BREAKS.index(parts[1]))
    pictographic = property_map(os.path.join(ucd, "emoji-data.txt"),
                                lambda parts: True if parts[1] == "Extended_Pictographic" else None)
    conjunct = property_map(os.path.join(ucd, "DerivedCoreProperties.txt"),
                            lambda parts: INDIC_CONJUNCT_BREAKS.index(parts[2]) if parts[1] == "InCB" else None)
    values = {}
    for code in set(breaks) | set(pictographic) | set(conjunct):
        values[code] = breaks.get(code, 0) + (16 if code in pictographic else 0) + 32 * conjunct.get(code, 0)
    return runs(values, 0)


def boolean_property(ucd, name):
    """[gap, length, ...] of the ranges with DerivedCoreProperties `name`."""
    codes = sorted(property_map(os.path.join(ucd, "DerivedCoreProperties.txt"),
                                lambda parts: True if parts[1] == name else None))
    out, previous_end, index = [], 0, 0
    while index < len(codes):
        start = index
        while index + 1 < len(codes) and codes[index + 1] == codes[index] + 1:
            index += 1
        out += [codes[start] - previous_end, codes[index] - codes[start] + 1]
        previous_end = codes[index] + 1
        index += 1
    return out


def simple_mappings(ucd):
    upper, lower = {}, {}
    for parts in lines(os.path.join(ucd, "UnicodeData.txt")):
        code = int(parts[0], 16)
        if parts[12]:
            upper[code] = int(parts[12], 16)
        if parts[13]:
            lower[code] = int(parts[13], 16)
    folds = {}
    for parts in lines(os.path.join(ucd, "CaseFolding.txt")):
        if parts[1] in ("C", "S"):
            folds[int(parts[0], 16)] = int(parts[2], 16)
    return upper, lower, folds


def runs_of(mapping):
    """Mapping runs covering exactly the codes in `mapping`, by a greedy pass over them in order; no two runs overlap."""
    remaining = dict(mapping)
    out, previous_start = [], 0
    for start in sorted(mapping):
        if start not in remaining:
            continue
        delta = remaining[start] - start
        best_step, best_count = 1, 1
        for step in (1, 2):
            count = 1
            # A step-2 run skips only code points the mapping leaves alone, so no other run starts inside it.
            while remaining.get(start + step * count, -1) - (start + step * count) == delta and (
                    step == 1 or start + step * count - 1 not in mapping):
                count += 1
            if count > best_count:
                best_step, best_count = step, count
        for each in range(best_count):
            del remaining[start + best_step * each]
        out += [start - previous_start, best_count, best_step, delta + 0x110000]
        previous_start = start
    return out


def special_casing(ucd):
    """[code, lower count, lower..., upper count, upper..., ...] for the unconditional full mappings of SpecialCasing."""
    out = []
    for parts in lines(os.path.join(ucd, "SpecialCasing.txt")):
        if len(parts) > 4 and parts[4]:
            continue
        code = int(parts[0], 16)
        lower = [int(each, 16) for each in parts[1].split()]
        upper = [int(each, 16) for each in parts[3].split()]
        out += [code, len(lower)] + lower + [len(upper)] + upper
    return out


def write_grapheme_test(ucd, version):
    """tests/programs/text-graphemes.hx: each case of GraphemeBreakTest.txt as its clusters, those a string can hold."""
    cases, skipped = [], 0
    with open(os.path.join(ucd, "GraphemeBreakTest.txt"), encoding="utf-8") as source:
        for line in source:
            line = line.split("#")[0].strip()
            if not line:
                continue
            clusters, current = [], []
            for token in line.split():
                if token == "÷":
                    if current:
                        clusters.append(current)
                    current = []
                elif token != "×":
                    current.append(int(token, 16))
            if any(code == 0 or 0xD800 <= code <= 0xDFFF for cluster in clusters for code in cluster):
                skipped += 1
                continue
            cases.append(clusters)
    literal = lambda cluster: '"' + "".join("\\u{%X}" % code for code in cluster) + '"'
    lines = [
        f"// Unicode {version}'s GraphemeBreakTest.txt: each case as its grapheme clusters, which text.graphemes() gives on",
        "// every target. Generated by scripts/generators/unicode-tables.py; do not edit. Cases with a NUL or a lone surrogate, which a",
        "// string cannot hold, are left out. The cases: © Unicode, Inc., under the Unicode License v3.",
        "final CASES:Array<Array<String>> = [",
    ] + ["\t[" + ", ".join(literal(cluster) for cluster in clusters) + "]," for clusters in cases] + [
        "];",
        "",
        "function main():Int {",
        "\tvar failures = 0;",
        "\tfor (clusters in CASES) {",
        '\t\tvar text = clusters.join(""), found = [for (cluster in text.graphemes()) cluster];',
        "\t\tvar same = found.length == clusters.length;",
        "\t\tfor (index in 0...found.length)",
        "\t\t\tif (same && found[index] != clusters[index])",
        "\t\t\t\tsame = false;",
        "\t\tif (!same) {",
        "\t\t\tfailures++;",
        "\t\t\tif (failures <= 20)",
        "\t\t\t\tprintln('${[for (code in text.codePoints()) StringTools.hex(code, 4)].join(\" \")}: ${found.length} clusters, not ${clusters.length}');",
        "\t\t}",
        "\t}",
        "\treturn failures == 0 ? 42 : 1;",
        "}",
        "",
    ]
    with open(GRAPHEME_TEST, "w", encoding="utf-8") as target:
        target.write("\n".join(lines))
    subprocess.run([os.path.join(ROOT, "scripts", "haxeon"), "fmt", GRAPHEME_TEST], check=True)
    return len(cases), skipped


def haxe_function(name, doc, numbers):
    # One literal: a long chain of `+` between literals is costly to compile.
    return [f"/** {doc} */", f"internal function {name}():String", f'\treturn "{encode(numbers)}";', ""]


def main():
    ucd = sys.argv[1]
    with open(os.path.join(ucd, "UnicodeData.txt"), encoding="utf-8"):
        pass
    version = re.search(r"(\d+\.\d+\.\d+)", open(os.path.join(ucd, "Scripts.txt"), encoding="utf-8").readline()).group(1)
    names, aliases = script_names(ucd)
    upper, lower, folds = simple_mappings(ucd)
    alias_lines = ",".join("|".join(aliases.get(name, [name])) for name in names)
    out = [
        f"// Unicode {version} tables, generated by scripts/generators/unicode-tables.py from the Unicode Character Database; do not edit.",
        "// Each table is a string of numbers that `decode` reads, in a function of its own, so a program carries only the",
        "// tables it reaches. The data: © Unicode, Inc., under the Unicode License v3 (https://www.unicode.org/license.txt).",
        "package std.text.unicode;",
        "",
        "/** The Unicode version of these tables. */",
        f'internal final VERSION = "{version}";',
        "",
        "/** The general categories by their index in `generalCategories`. */",
        "internal function categoryNames():Array<String>",
        f'\treturn "{",".join(CATEGORIES)}".split(",");',
        "",
        "/** Each general category value's names joined by `|`, then `:` and the categories it covers: `L|Letter:Ll,Lm,Lo,Lt,Lu`. */",
        "internal function categoryAliases():Array<String>",
        f'\treturn "{";".join(category_aliases(ucd))}".split(";");',
        "",
        "/** The scripts by their index in `scripts`, each as its names (long, short, others) joined by `|`. */",
        f'internal function scriptNames():Array<String>',
        f'\treturn "{alias_lines}".split(",");',
        "",
    ]
    out += haxe_function("generalCategories", "Runs of [gap, category]: each code point's general category.",
                         general_categories(ucd))
    out += haxe_function("scripts", "Runs of [gap, script]: each code point's script.", scripts(ucd, names))
    out += haxe_function("graphemeBreaks",
                         "Runs of [gap, value]: Grapheme_Cluster_Break, +16 when Extended_Pictographic, +32 × InCB.",
                         grapheme_breaks(ucd))
    out += haxe_function("cased", "Ranges [gap, length] of the Cased code points.", boolean_property(ucd, "Cased"))
    out += haxe_function("caseIgnorable", "Ranges [gap, length] of the Case_Ignorable code points.",
                         boolean_property(ucd, "Case_Ignorable"))
    out += haxe_function("lowercaseMappings", "Runs [gap, count, step, delta + 0x110000] of the simple lowercase mappings.",
                         runs_of(lower))
    out += haxe_function("uppercaseMappings", "Runs [gap, count, step, delta + 0x110000] of the simple uppercase mappings.",
                         runs_of(upper))
    out += haxe_function("caseFolds", "Runs [gap, count, step, delta + 0x110000] of the simple case folds (C and S).",
                         runs_of(folds))
    out += haxe_function("specialCasing",
                         "[code, lower count, lower..., upper count, upper...] of the unconditional full case mappings.",
                         special_casing(ucd))
    out += [
        "/** The numbers in `table`, as `scripts/generators/unicode-tables.py` encoded them. */",
        "internal function decode(table:String):Array<Int> {",
        "\tvar numbers:Array<Int> = [], value = 0, shift = 0;",
        "\tfor (code in table.codePoints()) {",
        '\t\tvar digit = code >= "a".code ? code - "a".code + 26 : code >= "A".code ? code - "A".code : code >= "0".code ? code',
        '\t\t\t- "0".code + 52 : code == "+".code ? 62 : 63;',
        "\t\tvalue |= (digit & 31) << shift;",
        "\t\tif (digit < 32) {",
        "\t\t\tnumbers.push(value);",
        "\t\t\tvalue = 0;",
        "\t\t\tshift = 0;",
        "\t\t} else",
        "\t\t\tshift += 5;",
        "\t}",
        "\treturn numbers;",
        "}",
        "",
    ]
    with open(OUTPUT, "w", encoding="utf-8") as target:
        target.write("\n".join(out))
    subprocess.run([os.path.join(ROOT, "scripts", "haxeon"), "fmt", OUTPUT], check=True)
    sizes = {name: len(encode(numbers)) for name, numbers in [
        ("generalCategories", general_categories(ucd)), ("scripts", scripts(ucd, names)),
        ("graphemeBreaks", grapheme_breaks(ucd)), ("lowercase", runs_of(lower)), ("uppercase", runs_of(upper)),
        ("folds", runs_of(folds)), ("special", special_casing(ucd))]}
    print(f"Unicode {version} tables written to {OUTPUT}; characters per table: {sizes}")
    written, skipped = write_grapheme_test(ucd, version)
    print(f"{written} grapheme cases written to {GRAPHEME_TEST}, {skipped} left out")


if __name__ == "__main__":
    main()
