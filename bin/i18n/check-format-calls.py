#!/usr/bin/env python3
"""A text with two or more printf placeholders is formatted with lib/i18n_format.lua (#3079).

A Hebrew text with two or more placeholders is numbered by argument ("%2$s", #3010), and
string.format cannot read that ("invalid conversion '%2$'"). So a translation into Hebrew would
break every call that formats the text with string.format. lib/i18n_format.lua formats numbered
and plain texts alike, and the rule is: a key with two or more placeholders in en.json is formatted
with i18n_format.format, never with string.format.

The check finds the Lua side of each such key: a tag "@i18n(key)@" bound to a name, and a
string.format call whose first argument is that name or the tag itself. A name bound in a named
table constructor is known by its table: `T = { fmt = "@i18n(...)@" }` binds T.fmt, so b.fmt is not
taken for it. Either Lua quote style and the whitespace the resolver accepts inside the tag are
read. The first argument may be a choice between tags (`k > 1 and T.a or T.b`) or sit on a line of
its own. A format string that is passed through another variable is not followed.

Commands:

    python bin/i18n/check-format-calls.py --self-test   prove the check can go red
    python bin/i18n/check-format-calls.py               check src/rfsuite
"""

import json
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, "..", ".."))
EN_JSON = os.path.join(REPO, "src", "rfsuite", "i18n", "en.json")
SOURCE_DIR = os.path.join(REPO, "src", "rfsuite")

# A printf placeholder, and not a literal percent sign ("%%").
PLACEHOLDER = re.compile(r"%(?!%)[-+ #0]*\d*(?:\.\d+)?[sdf]")
# A tag, with the whitespace the resolver (.vscode/scripts/resolve_i18n_tags.py) accepts inside it.
TAG = re.compile(r"@i18n\(\s*([A-Za-z0-9_.]+)\s*\)@")
# A name bound to a tag, in either Lua quote style: name = "@i18n(key)@" or name = '@i18n(key)@'.
TAG_BINDING = re.compile(r"""([A-Za-z_][A-Za-z0-9_.]*)\s*=\s*(["'])@i18n\(\s*([A-Za-z0-9_.]+)\s*\)@\2""")
# The name a table constructor is assigned to, at the end of the text before its brace: "T = {".
TABLE_NAME = re.compile(r"([A-Za-z_][A-Za-z0-9_.]*)\s*=\s*$")
# The first argument of a string.format call, up to its first comma or closing bracket outside a
# string (it may span lines, and a string may hold brackets, as a tag does).
STRING_FORMAT = re.compile(r"""\bstring\.format\(((?:"[^"\n]*"|'[^'\n]*'|[^,'"])*?)\s*[,)]""")
# A string literal, in either quote style. Its text is not read as names.
STRING_LITERAL = re.compile(r"\"[^\"\n]*\"|'[^'\n]*'")
# A reference to a value: a name, or a dotted path such as T.field.
REFERENCE = re.compile(r"[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*")


def placeholders(text):
    return len(PLACEHOLDER.findall(str(text).replace("%%", "")))


def multi_keys(node, path=()):
    """Dotted keys of the leaves whose English text has two or more placeholders."""
    if isinstance(node, dict):
        if "translation" in node or "english" in node:
            text = node.get("english", node.get("translation", ""))
            if placeholders(text) >= 2:
                yield ".".join(path)
            return
        for key, value in node.items():
            yield from multi_keys(value, path + (key,))


def binding_path(source, start, name):
    """The path a tag binding is known by: T.name inside the table constructor of T, else the name."""
    depth = 0
    for i in range(start - 1, -1, -1):
        ch = source[i]
        if ch == "}":
            depth += 1
        elif ch == "{":
            if depth == 0:
                owner = TABLE_NAME.search(source[max(0, i - 200):i])
                return owner.group(1) + "." + name if owner else name
            depth -= 1
    return name


def bindings(source, keys):
    """The path -> key of every name in the source that is bound to a tag of one of the keys."""
    bound = {}
    for m in TAG_BINDING.finditer(source):
        key = m.group(3)
        if key in keys:
            bound[binding_path(source, m.start(1), m.group(1))] = key
    return bound


def problems_in(source, keys, name="<source>"):
    """The string.format calls in one file that format a tag of a multi-placeholder key."""
    bound = bindings(source, keys)
    out = []
    for call in STRING_FORMAT.finditer(source):
        first = call.group(1)
        hits = {m.group(1) for m in TAG.finditer(first) if m.group(1) in keys}
        plain = STRING_LITERAL.sub('""', first)
        hits.update(bound[ref] for ref in REFERENCE.findall(plain) if ref in bound)
        if hits:
            lineno = source.count("\n", 0, call.start()) + 1
            out.append("%s:%d: string.format formats %s, a text with two or more placeholders (use i18n_format.format)"
                       % (name, lineno, ", ".join(sorted(hits))))
    return out


def lua_files(root):
    for dirpath, _, files in os.walk(root):
        for f in files:
            if f.endswith(".lua"):
                yield os.path.join(dirpath, f)


def check(keys, root):
    out = []
    for path in lua_files(root):
        with open(path, encoding="utf-8") as fh:
            source = fh.read()
        rel = os.path.relpath(path, REPO).replace(os.sep, "/")
        out.extend(problems_in(source, keys, rel))
    return out


SELF_TEST_KEYS = {"app.fixture_two_fmt"}
SELF_TEST_BAD = 'local FIXTURE = "@i18n(app.fixture_two_fmt)@"\nprint(string.format(FIXTURE, 1, 2))\n'
SELF_TEST_GOOD = 'local FIXTURE = "@i18n(app.fixture_two_fmt)@"\nprint(i18nFormat.format(FIXTURE, 1, 2))\n'
SELF_TEST_CHOICE = 'local FIXTURE = "@i18n(app.fixture_two_fmt)@"\nlocal OTHER = "x"\nprint(string.format(pick and FIXTURE or OTHER, 1, 2))\n'
SELF_TEST_SPLIT = 'local FIXTURE = "@i18n(app.fixture_two_fmt)@"\nprint(string.format(\n  FIXTURE, 1, 2))\n'
SELF_TEST_SINGLE = "local FIXTURE = '@i18n( app.fixture_two_fmt )@'\nprint(string.format(FIXTURE, 1, 2))\n"
SELF_TEST_LITERAL = 'print(string.format("@i18n(app.fixture_two_fmt)@", 1, 2))\n'
SELF_TEST_FIELD_BAD = 'local a = {fmt = "@i18n(app.fixture_two_fmt)@"}\nprint(string.format(a.fmt, 1, 2))\n'
SELF_TEST_FIELD_OTHER = ('local a = {fmt = "@i18n(app.fixture_two_fmt)@"}\n'
                         'local b = {fmt = "%s"}\nprint(string.format(b.fmt, "ok"))\n')

SELF_TEST_CASES = [
    ("bound name", SELF_TEST_BAD, 1),
    ("choice between names", SELF_TEST_CHOICE, 1),
    ("call split over lines", SELF_TEST_SPLIT, 1),
    ("single quotes and whitespace in the tag", SELF_TEST_SINGLE, 1),
    ("literal tag as first argument", SELF_TEST_LITERAL, 1),
    ("field of its own table", SELF_TEST_FIELD_BAD, 1),
    ("i18nFormat.format", SELF_TEST_GOOD, 0),
    ("field of another table with the same name", SELF_TEST_FIELD_OTHER, 0),
]


def self_test():
    results = [(label, len(problems_in(src, SELF_TEST_KEYS, "fixture")), want)
               for label, src, want in SELF_TEST_CASES]
    failed = [(label, got, want) for label, got, want in results if got != want]
    if not failed:
        print("ALL CHECKS PASSED (self-test: %d cases, string.format on a two-placeholder tag is caught "
              "in each form, and i18nFormat and another table's field are not)" % len(results))
        return 0
    print("SELF-TEST FAILED: " + ", ".join("%s: %d (want %d)" % f for f in failed))
    return 1


def main(argv):
    if "--self-test" in argv:
        return self_test()
    with open(EN_JSON, encoding="utf-8") as fh:
        keys = set(multi_keys(json.load(fh)))
    found = check(keys, SOURCE_DIR)
    for line in found:
        print(line)
    if found:
        print("%d call(s) format a two-placeholder text with string.format" % len(found))
        return 1
    print("ALL CHECKS PASSED (%d keys with two or more placeholders)" % len(keys))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
