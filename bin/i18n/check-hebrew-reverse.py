#!/usr/bin/env python3
"""Hebrew texts in he.json are marked to be reversed for display (#3010).

The rule: reverse_text is true exactly when the text has Hebrew letters. The resolver then
reverses the Hebrew runs of the text only; Latin letters, digits and % keep their place, so a
mixed text such as "10 דקות" is drawn as "10 תוקד" and not as "01". A flag that is not true or
false is refused: the resolver would read it as unset and decide by the text itself.

The Hebrew test and the reversal are the resolver's own (.vscode/scripts/resolve_i18n_tags.py),
loaded from there, so the checker and the build cannot disagree about which texts are Hebrew.

Commands:

    python bin/i18n/check-hebrew-reverse.py --self-test   prove the check can go red
    python bin/i18n/check-hebrew-reverse.py               check bin/i18n/json/he.json
"""

import importlib.util
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, "..", ".."))
RESOLVER = os.path.join(REPO, ".vscode", "scripts", "resolve_i18n_tags.py")
HE_JSON = os.path.join(HERE, "json", "he.json")


def load_resolver():
    spec = importlib.util.spec_from_file_location("resolve_i18n_tags", RESOLVER)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def entries(node, path=()):
    """Every leaf with a translation and a reverse_text flag, with its dotted path."""
    if isinstance(node, dict):
        if "translation" in node and "reverse_text" in node:
            yield ".".join(path), node
        for key, value in node.items():
            yield from entries(value, path + (key,))


def problems(data, resolver):
    out = []
    for path, entry in entries(data):
        flag = entry["reverse_text"]
        if not isinstance(flag, bool):
            out.append("%s: reverse_text must be true or false, not %r" % (path, flag))
            continue
        hebrew = resolver._contains_hebrew_chars(str(entry["translation"]))
        if hebrew and not flag:
            out.append("%s: Hebrew text marked not to reverse (reverse_text false)" % path)
        elif flag and not hebrew:
            out.append("%s: text without Hebrew letters marked to reverse (reverse_text true)" % path)
    return out


def self_test(resolver):
    cases = [
        ("a Hebrew-only text marked to reverse passes",
         {"k": {"translation": "נמוך", "reverse_text": True}}, True),
        ("a Hebrew-only text marked not to reverse is refused",
         {"k": {"translation": "נמוך", "reverse_text": False}}, False),
        ("a text without Hebrew marked not to reverse passes",
         {"k": {"translation": "Low", "reverse_text": False}}, True),
        ("a text without Hebrew marked to reverse is refused",
         {"k": {"translation": "Rate Options", "reverse_text": True}}, False),
        ("a mixed text marked to reverse passes: its Hebrew runs are reversed alone",
         {"k": {"translation": "10 דקות", "reverse_text": True}}, True),
        ("a mixed text marked not to reverse is refused",
         {"k": {"translation": "10 דקות", "reverse_text": False}}, False),
        ("a flag that is null is refused",
         {"k": {"translation": "נמוך", "reverse_text": None}}, False),
        ("a flag that is the string false is refused",
         {"k": {"translation": "נמוך", "reverse_text": "false"}}, False),
    ]
    failed = []
    for label, data, ok in cases:
        accepted = not problems(data, resolver)
        if accepted != ok:
            failed.append(label)
        print("  %s  %s" % ("ok  " if accepted == ok else "FAIL", label))

    # The reversal itself: Hebrew runs reversed, Latin and digits in place, format tokens kept.
    reversal = [
        ("a mixed text keeps its digits in place", "10 דקות", "10 תוקד"),
        ("a mixed text with Latin letters keeps them in place", "סוג LPF1", "גוס LPF1"),
        ("a Latin text is not reversed", "Rate Options", "Rate Options"),
        ("a printf token keeps its place", "%s נמוך", "%s ךומנ"),
    ]
    for label, text, want in reversal:
        got = resolver._reverse_text_for_hebrew_display(text)
        if got != want:
            failed.append(label)
        print("  %s  %s" % ("ok  " if got == want else "FAIL", label))

    if failed:
        print("FAILED: %s" % ", ".join(failed))
        return 1
    print("ALL CHECKS PASSED")
    return 0


def main(argv):
    resolver = load_resolver()
    if "--self-test" in argv:
        return self_test(resolver)
    with open(HE_JSON, "r", encoding="utf-8") as f:
        data = json.load(f)
    found = problems(data, resolver)
    for line in found:
        print(line)
    if found:
        print("%d problem(s) in he.json" % len(found))
        return 1
    print("he.json: every Hebrew text is marked to reverse, and no other text is")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
