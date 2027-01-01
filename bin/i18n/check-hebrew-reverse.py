#!/usr/bin/env python3
"""Hebrew texts in he.json are marked to be reversed for display (#3010).

The resolver reverses a text when its reverse_text is true, and the display draws Hebrew
backwards without it. A text with Hebrew letters only must therefore carry reverse_text: true.
A text that also has digits or Latin letters cannot simply be reversed: the resolver would turn
"10 דקות" into "01" and "13x" into "x31". Those nine stay false, in KNOWN_MIXED, until the
resolver reverses only the Hebrew runs of a text. A new mixed text with false fails this check,
so it is decided on when it is added.

Commands:

    python bin/i18n/check-hebrew-reverse.py --self-test   prove the check can go red
    python bin/i18n/check-hebrew-reverse.py               check bin/i18n/json/he.json
"""

import json
import os
import re
import sys

HEBREW = re.compile(r"[֐-׿]")
MIXED = re.compile(r"[0-9A-Za-z%]")

# The Hebrew texts with digits or Latin letters that are not reversed yet (#3010).
KNOWN_MIXED = {
    "app.modules.esc_motors.srxl2_motor2_channel",
    "app.modules.esc_tools.opt.minutes_2",
    "app.modules.esc_tools.opt.minutes_5",
    "app.modules.esc_tools.opt.minutes_10",
    "app.modules.esc_tools.opt.x13_less_protection",
    "app.modules.esc_tools.opt.selecting_fmt",
    "app.modules.esc_tools.opt.x1_more_protection",
    "app.modules.setup_wizard.srv_out_text",
    "app.modules.setup_wizard.srv_out_missing",
}

HERE = os.path.dirname(os.path.abspath(__file__))
HE_JSON = os.path.join(HERE, "json", "he.json")


def entries(node, path=()):
    """Every leaf with a translation and a reverse_text flag, with its dotted path."""
    if isinstance(node, dict):
        if "translation" in node and "reverse_text" in node:
            yield ".".join(path), node
        for key, value in node.items():
            yield from entries(value, path + (key,))


def problems(data):
    out = []
    for path, entry in entries(data):
        text = str(entry["translation"])
        if entry["reverse_text"] is not False or not HEBREW.search(text):
            continue
        if MIXED.search(text):
            if path not in KNOWN_MIXED:
                out.append("%s: Hebrew with digits or Latin letters, not in the known list" % path)
        else:
            out.append("%s: Hebrew text marked not to reverse (reverse_text false)" % path)
    return out


def stale_known(data):
    """Known mixed texts that are no longer in he.json as mixed texts marked false."""
    still = set()
    for path, entry in entries(data):
        text = str(entry["translation"])
        if entry["reverse_text"] is False and HEBREW.search(text) and MIXED.search(text):
            still.add(path)
    return sorted(KNOWN_MIXED - still)


def self_test():
    cases = [
        ("a Hebrew-only text marked to reverse passes",
         {"k": {"translation": "נמוך", "reverse_text": True}}, True),
        ("a Hebrew-only text marked not to reverse is refused",
         {"k": {"translation": "נמוך", "reverse_text": False}}, False),
        ("a text without Hebrew is not looked at",
         {"k": {"translation": "Low", "reverse_text": False}}, True),
        ("an unknown mixed text marked not to reverse is refused",
         {"app": {"modules": {"esc_tools": {"opt": {"minutes_7": {
             "translation": "7 דקות", "reverse_text": False}}}}}}, False),
    ]
    failed = []
    for label, data, ok in cases:
        accepted = not problems(data)
        if accepted != ok:
            failed.append(label)
        print("  %s  %s" % ("ok  " if accepted == ok else "FAIL", label))
    # A known mixed text must be found: with its flag taken out, the check still runs on it.
    known = {"app": {"modules": {"esc_tools": {"opt": {"minutes_2": {
        "translation": "2 דקות", "reverse_text": False}}}}}}
    known_ok = not problems(known)
    if not known_ok:
        failed.append("a known mixed text is accepted")
    print("  %s  a known mixed text is accepted" % ("ok  " if known_ok else "FAIL"))
    if failed:
        print("FAILED: %s" % ", ".join(failed))
        return 1
    print("ALL CHECKS PASSED")
    return 0


def main(argv):
    if "--self-test" in argv:
        return self_test()
    with open(HE_JSON, "r", encoding="utf-8") as f:
        data = json.load(f)
    found = problems(data)
    found += ["%s: in the known list but no longer a mixed text marked false" % p
              for p in stale_known(data)]
    for line in found:
        print(line)
    if found:
        print("%d problem(s) in he.json" % len(found))
        return 1
    print("he.json: every Hebrew text is marked to reverse, or is a known mixed text")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
