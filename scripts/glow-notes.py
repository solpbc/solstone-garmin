#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 sol pbc
"""Makes resources/data/glow-*.json, one for each category, from the Apple Watch app's list and its English words.

    scripts/glow-notes.py PATH-TO-SOLSTONE-SWIFT REVISION

A choice is [id, label, note], or [id, label, tile, choices, template, kind of word, row], where a null is
something this choice doesn't have. {x} stands for the owner's word. The ids are what the journal keeps, so they
have to be the same on every watch.
"""
import json
import pathlib
import re
import subprocess
import sys

repo, revision = sys.argv[1:]
KINDS = {"people": "person", "places": "place", "projects": "project"}
CATEGORIES = ["feel", "body", "moment", "mind"]


def show(path):
    return subprocess.run(["git", "-C", repo, "show", f"{revision}:{path}"], check=True, capture_output=True, text=True).stdout


text = dict(re.findall(r"^ios\.glow\.watch\.note\.(\S+) = (.*)$", show("i18n/catalog/source/en-US.ftl"), re.M))
used = set()


def say(path, field):
    key = ".".join([re.sub("[_-]", "", p) for p in path] + [field])
    if key not in text:
        sys.exit(f"no English for {key}")
    used.add(key)
    return text[key].replace("{ $name }", "{x}")


def make(choice, path):
    path = path + [choice["id"]]
    label = choice["id"] if len(path) == 1 else say(path, "label")
    if "choices" not in choice:
        note = say(path, "note")
        if not 1 <= len(note) <= 256 or note != note.strip():
            sys.exit(f"the phone would refuse the note of {path}")
        return [choice["id"], label, note]
    template = say(path, "template") if choice.get("dyn") else None
    if template and template.count("{x}") != 1:
        sys.exit(f"the template of {path} needs one word")
    return [
        choice["id"], label, say(path, "tile") if choice.get("tile") else None,
        [make(c, path) for c in choice["choices"]], template,
        KINDS[choice["dyn"]] if choice.get("dyn") else None,
        say(path, "row") if choice.get("dynLabel") else None,
    ]


notes = [make(c, []) for c in json.loads(show("Watch/GlowArt/QuickNotes.json"))["categories"]]
if [n[0] for n in notes] != CATEGORIES:
    sys.exit("the phone knows other categories")
data = pathlib.Path(__file__).parent.parent / "resources/data"
for note in notes:
    (data / f"glow-{note[0]}.json").write_text(json.dumps(note, ensure_ascii=False, separators=(",", ":")) + "\n")
print("unused:", sorted(set(text) - used), file=sys.stderr)
