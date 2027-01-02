#!/usr/bin/env python3
"""A text with two or more printf placeholders is formatted with lib/i18n_format.lua (#3079).

A Hebrew text with two or more placeholders is numbered by argument ("%2$s", #3010), and
string.format cannot read that ("invalid conversion '%2$'"). So a translation into Hebrew would
break every call that formats the text with string.format. lib/i18n_format.lua formats numbered
and plain texts alike, and the rule is: a key with two or more placeholders in en.json is formatted
with i18n_format.format, never with string.format.

The check finds the Lua side of each such key: a tag "@i18n(key)@" bound to a name (a local, or a
field of a table, such as `actFFmt = "@i18n(...)@"`), and a string.format call whose first argument
is that name. It is a text check on the source, so it sees the binding and the call in the same
file. The first argument may be a choice between tags (`k > 1 and T.a or T.b`) or sit on a line of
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
TAG_BINDING = re.compile(r"([A-Za-z_][A-Za-z0-9_]*)\s*=\s*\"@i18n\(([A-Za-z0-9_.]+)\)@\"")
# The first argument of a string.format call, up to its first comma (it may span lines).
STRING_FORMAT = re.compile(r"\bstring\.format\(([^,)]*)")
STRING_LITERAL = re.compile(r'"[^"\n]*"')
IDENTIFIER = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")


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


def problems_in(source, keys, name="<source>"):
    """The string.format calls in one file that format a tag of a multi-placeholder key."""
    bound = {}
    for var, key in TAG_BINDING.findall(source):
        if key in keys:
            bound[var] = key
    out = []
    for call in STRING_FORMAT.finditer(source):
        first = STRING_LITERAL.sub('""', call.group(1))
        hit = sorted({bound[word] for word in IDENTIFIER.findall(first) if word in bound})
        if hit:
            lineno = source.count("\n", 0, call.start()) + 1
            out.append("%s:%d: string.format formats %s, a text with two or more placeholders (use i18n_format.format)"
                       % (name, lineno, ", ".join(hit)))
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


def self_test():
    bad = problems_in(SELF_TEST_BAD, SELF_TEST_KEYS, "fixture")
    choice = problems_in(SELF_TEST_CHOICE, SELF_TEST_KEYS, "fixture")
    split = problems_in(SELF_TEST_SPLIT, SELF_TEST_KEYS, "fixture")
    good = problems_in(SELF_TEST_GOOD, SELF_TEST_KEYS, "fixture")
    ok = len(bad) == 1 and len(choice) == 1 and len(split) == 1 and not good
    if ok:
        print("ALL CHECKS PASSED (self-test: string.format on a two-placeholder tag is caught, also in a choice or a split call)")
        return 0
    print("SELF-TEST FAILED: bad=%r choice=%r split=%r good=%r" % (bad, choice, split, good))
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
