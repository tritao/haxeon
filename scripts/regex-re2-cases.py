#!/usr/bin/env python3
"""Writes tests/programs/std-regex-re2.hx: RE2's search tests (re2/testing/search_test.cc), each with the answer RE2 gives,
for std.regex to give too on every target.

    python3 -m venv /tmp/re2-venv && /tmp/re2-venv/bin/pip install google-re2
    /tmp/re2-venv/bin/python -I scripts/regex-re2-cases.py path/to/search_test.cc

RE2 matches as std.regex does (leftmost-first, in time linear in the text, without backreferences or lookaround), so a
case std.regex answers differently is a bug in it, unless the pattern needs a feature it leaves out on purpose: those
are listed in REFUSED with the reason, and must be refused rather than misread. RE2's file compares its own engines
with each other and holds no answers; RE2 itself gives them here. Its cases are under RE2's BSD licence, kept in the
generated file's header.
"""
import os
import re
import subprocess
import sys

import re2

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUTPUT = os.path.join(ROOT, "tests", "programs", "std-regex-re2.hx")

# A pattern with one of these needs a feature std.regex leaves out, and must be refused (RegexError.Unsupported or
# Syntax), not read some other way.
REFUSED = [
    (re.compile(r"\\p|\\P"), "Unicode properties, until the Unicode tables"),
    (re.compile(r"\\C"), "\\C matches one byte, and std.regex reads code points"),
    (re.compile(r"\[\[:"), "POSIX classes"),
    (re.compile(r"\\[0-7]"), "octal escapes, which read like backreferences"),
]


def literals(entry):
    """The two strings of `{ "regexp", "text" }`, as bytes, each joined from its adjacent C literals."""
    parts, current, index = [], None, 0
    while index < len(entry):
        char = entry[index]
        if char == '"':
            if current is None:
                current = bytearray()
            index += 1
            while entry[index] != '"':
                if entry[index] == "\\":
                    follow = entry[index + 1]
                    if follow in "01234567":
                        digits = re.match(r"[0-7]{1,3}", entry[index + 1:]).group(0)
                        current.append(int(digits, 8))
                        index += 1 + len(digits)
                    elif follow == "x":
                        digits = re.match(r"[0-9a-fA-F]{1,2}", entry[index + 2:]).group(0)
                        current.append(int(digits, 16))
                        index += 2 + len(digits)
                    else:
                        current.extend({"n": b"\n", "t": b"\t", "r": b"\r", "\\": b"\\", '"': b'"', "'": b"'",
                                        "f": b"\f", "v": b"\v", "a": b"\a"}[follow])
                        index += 2
                else:
                    current.extend(entry[index].encode("utf-8"))
                    index += 1
            index += 1
        elif char == ",":
            if current is not None:
                parts.append(bytes(current))
                current = None
            index += 1
        else:
            index += 1
    if current is not None:
        parts.append(bytes(current))
    return parts


def haxe_string(value):
    if value is None:
        return "null"
    out = []
    for char in value:
        code = ord(char)
        if char == "\\":
            out.append("\\\\")
        elif char == '"':
            out.append('\\"')
        elif char == "\n":
            out.append("\\n")
        elif char == "\r":
            out.append("\\r")
        elif char == "\t":
            out.append("\\t")
        elif code < 0x20 or code == 0x7F:
            out.append("\\x%02X" % code)
        else:
            out.append(char)
    return '"' + "".join(out) + '"'


def main():
    source = open(sys.argv[1], encoding="utf-8").read()
    body = source[source.index("simple_tests[] = {"):source.index("};", source.index("simple_tests[] = {"))]
    cases, skipped = [], []
    for line in body.splitlines():
        line = line.strip()
        if not line.startswith("{"):
            continue
        parts = literals(line[1:line.rindex("}")])
        try:
            pattern, text = (part.decode("utf-8") for part in parts)
        except UnicodeDecodeError:
            skipped.append("not UTF-8 (Latin-1 cases)")
            continue
        refused = next((reason for check, reason in REFUSED if check.search(pattern)), None)
        if refused is not None:
            cases.append((pattern, text, refused, None))
            continue
        try:
            compiled = re2.compile(pattern)
        except re2.error:
            skipped.append("RE2 refuses it")
            continue
        found, whole = compiled.search(text), compiled.fullmatch(text)
        answer = None if found is None else (text[:found.start()], found.group(0), list(found.groups()))
        cases.append((pattern, text, None, (answer, whole is not None)))
    lines = [
        "// RE2's search tests (re2/testing/search_test.cc), each with RE2's answer, which std.regex gives too: whether",
        "// and where the first match is, its groups, and whether the whole text matches. Generated by",
        "// scripts/regex-re2-cases.py; do not edit. A case with a reason is a pattern std.regex refuses on purpose.",
        "//",
        "// The cases: Copyright 2006-2007 The RE2 Authors. All Rights Reserved. Use of this source code is governed by a",
        "// BSD-style license that can be found at https://github.com/google/re2/blob/main/LICENSE.",
        "import std.regex.Regex;",
        "",
        "typedef Re2Answer = {",
        "\tfinal before:String;",
        "\tfinal value:String;",
        "\tfinal groups:Array<Null<String>>;",
        "}",
        "",
        "typedef Re2Case = {",
        "\tfinal pattern:String;",
        "\tfinal text:String;",
        "\tfinal ?refused:String;",
        "\tfinal ?found:Re2Answer;",
        "\tfinal ?whole:Bool;",
        "}",
        "",
        "final CASES:Array<Re2Case> = [",
    ]
    for pattern, text, refused, result in cases:
        fields = ["pattern: " + haxe_string(pattern), "text: " + haxe_string(text)]
        if refused is not None:
            fields.append("refused: " + haxe_string(refused))
        else:
            answer, whole = result
            if answer is not None:
                before, value, groups = answer
                fields.append("found: {before: %s, value: %s, groups: [%s]}" % (
                    haxe_string(before), haxe_string(value), ", ".join(haxe_string(group) for group in groups)))
            fields.append("whole: " + ("true" if whole else "false"))
        lines.append("\t{" + ", ".join(fields) + "},")
    lines += [
        "];",
        "",
        "/** What std.regex answers for `entry` that RE2 does not, or null when they agree. */",
        "function disagreement(entry:Re2Case):Null<String> {",
        "\tvar regex = switch Regex.compile(entry.pattern) {",
        "\t\tcase Ok(value):",
        "\t\t\tif (entry.refused != null)",
        "\t\t\t\treturn 'compiles, though it needs ${entry.refused}';",
        "\t\t\tvalue;",
        "\t\tcase Err(error):",
        "\t\t\treturn entry.refused != null ? null : 'refused: $error';",
        "\t}",
        "\tvar found = regex.find(entry.text), expected = entry.found;",
        "\tif (found == null || expected == null)",
        "\t\treturn found == null && expected == null ? null : found == null ? 'no match' : 'a match RE2 does not find';",
        "\tif (entry.text.slice(entry.text.startIndex(), found.start) != expected.before)",
        "\t\treturn 'the match starts elsewhere';",
        "\tif (found.value() != expected.value)",
        "\t\treturn 'matched \"${found.value()}\"';",
        "\tif (found.groupCount() != expected.groups.length)",
        "\t\treturn '${found.groupCount()} groups';",
        "\tfor (index in 0...expected.groups.length)",
        "\t\tif (found.group(index + 1) != expected.groups[index])",
        "\t\t\treturn 'group ${index + 1} is \"${found.group(index + 1)}\"';",
        "\tif (regex.matchesWhole(entry.text) != entry.whole)",
        "\t\treturn 'matchesWhole is ${regex.matchesWhole(entry.text)}';",
        "\treturn null;",
        "}",
        "",
        "function main():Int {",
        "\tvar failures = 0;",
        "\tfor (entry in CASES) {",
        "\t\tvar problem = disagreement(entry);",
        "\t\tif (problem != null) {",
        "\t\t\tfailures++;",
        "\t\t\tprintln('${entry.pattern} on ${entry.text}: $problem');",
        "\t\t}",
        "\t}",
        "\treturn failures == 0 ? 42 : 1;",
        "}",
        "",
    ]
    out = sys.argv[2] if len(sys.argv) > 2 else OUTPUT
    with open(out, "w", encoding="utf-8") as target:
        target.write("\n".join(lines))
    # Laid out as the tree's formatter lays out Haxe, so that regenerating it changes nothing.
    subprocess.run([os.path.join(ROOT, "scripts", "haxeon"), "fmt", out], check=True)
    reasons = {}
    for reason in skipped:
        reasons[reason] = reasons.get(reason, 0) + 1
    print(f"{len(cases)} cases written to {out}; left out: {reasons}")


if __name__ == "__main__":
    main()
