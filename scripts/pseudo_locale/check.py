#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 sol pbc

"""Transform strings.xml into pre-interpolation pseudo-locale and analyze simulator SpyDc logs."""

import argparse
import json
import math
import os
import re
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

FIXED_MARKS = ("solstone.me", "solstone", "sol pbc", "vit")
VOWEL_MAP = {
    "a": "\u00e1\u00e1",
    "e": "\u00e9\u00e9",
    "i": "\u00ed\u00ed",
    "o": "\u00f3\u00f3",
    "u": "\u00fa\u00fa",
    "A": "\u00c1\u00c1",
    "E": "\u00c9\u00c9",
    "I": "\u00cd\u00cd",
    "O": "\u00d3\u00d3",
    "U": "\u00da\u00da",
}
OPEN_BRACKET = "\u27e6"
CLOSE_BRACKET = "\u27e7"

# Exact numeric placeholder outputs produced by Face.elapsedText, Face.minutesText, FaceFacts.phoneText, and HoldsAbout.
ALLOWED_UNBRACKETED_PATTERNS = [
    re.compile(r"^[0-9]+$"),
]

# Non-numeric token regex for checking any unbracketed run left after stripping ⟦...⟧ spans.
UNBRACKETED_PAIR_RE = re.compile(re.escape(OPEN_BRACKET) + r"[^" + re.escape(CLOSE_BRACKET) + r"]*" + re.escape(CLOSE_BRACKET))
PLACEHOLDER_RE = re.compile(r"(\$[0-9]+\$)")


def expand_plain_segment(text: str) -> str:
    """Expand vowels inside one static text segment while preserving FIXED_MARKS verbatim."""
    if not text:
        return ""
    mark_pattern = "(" + "|".join(re.escape(m) for m in FIXED_MARKS) + ")"
    parts = re.split(mark_pattern, text)
    out = []
    for part in parts:
        if part in FIXED_MARKS:
            out.append(part)
        else:
            out.append("".join(VOWEL_MAP.get(ch, ch) for ch in part))
    return "".join(out)


def pseudo_transform(text: str) -> str:
    """Wrap every static text node in ⟦...⟧ BEFORE $1$/$2$ placeholder interpolation."""
    parts = PLACEHOLDER_RE.split(text)
    out = []
    for part in parts:
        if PLACEHOLDER_RE.fullmatch(part):
            out.append(part)
        elif part:
            out.append(OPEN_BRACKET + expand_plain_segment(part) + CLOSE_BRACKET)
    return "".join(out)


def cmd_transform(args: argparse.Namespace) -> int:
    tree = ET.parse(args.src)
    root = tree.getroot()
    for elem in root.findall("string"):
        if elem.text is not None:
            elem.text = pseudo_transform(elem.text)
    tree.write(args.dst, encoding="utf-8", xml_declaration=False)
    # Ensure trailing newline for clean formatting
    with open(args.dst, "a", encoding="utf-8") as fh:
        fh.write("\n")
    return 0


def parse_strings(path: Path) -> dict[str, str]:
    root = ET.parse(path).getroot()
    out = {}
    for elem in root.findall("string"):
        sid = elem.attrib.get("id", "")
        if sid:
            out[sid] = elem.text or ""
    return out


def strip_brackets_and_check(text: str) -> list[str]:
    """Return any unexpected unbracketed runs left after removing ⟦...⟧ spans."""
    if OPEN_BRACKET in text and CLOSE_BRACKET not in text:
        return [text]
    if CLOSE_BRACKET in text and OPEN_BRACKET not in text:
        return [text]
    rem = UNBRACKETED_PAIR_RE.sub("", text)
    rem = rem.strip()
    if not rem:
        return []
    # Split remaining unbracketed chunks on whitespace and reject anything outside numeric allowlist.
    bad = []
    for tok in rem.split():
        if not any(p.fullmatch(tok) for p in ALLOWED_UNBRACKETED_PATTERNS):
            bad.append(tok)
    return bad


def normalize_words(text: str) -> list[str]:
    return [w for w in text.replace("\n", " ").split(" ") if w]


def unescape_pl(s: str) -> str:
    """Decode \\uXXXX, \\n, \\t, and \\\\ escapes emitted by PseudoHarnessApp.mc."""
    def repl(m: re.Match[str]) -> str:
        tok = m.group(0)
        if tok == "\\\\":
            return "\\"
        if tok == "\\n":
            return "\n"
        if tok == "\\t":
            return "\t"
        return chr(int(tok[2:], 16))
    return re.sub(r"\\\\|\\n|\\t|\\u[0-9a-fA-F]{4}", repl, s)


def parse_harness_log(log_path: Path) -> dict:
    meta = {}
    states = {}
    app_name = None
    expected_states = None
    cur_id = None
    for raw_line in log_path.read_text(encoding="utf-8", errors="replace").splitlines():
        line = raw_line.strip()
        if line.startswith("PL_EXPECT_STATES "):
            expected_states = int(line.split(None, 1)[1])
        elif line.startswith("PL_META "):
            for kv in line[8:].split():
                if "=" in kv:
                    k, v = kv.split("=", 1)
                    meta[k] = v
        elif line.startswith("PL_APPNAME|"):
            app_name = unescape_pl(line.split("|", 1)[1])
        elif line.startswith("PL_BEGIN|"):
            parts = line.split("|")
            cur_id = int(parts[1])
            states[cur_id] = {
                "id": cur_id,
                "name": parts[2],
                "page": parts[3],
                "expected_block": unescape_pl(parts[4]) if len(parts) > 4 else "",
                "expected_pill": unescape_pl(parts[5]) if len(parts) > 5 else "",
                "expected_header": unescape_pl(parts[6]) if len(parts) > 6 else "",
                "expected_sub": unescape_pl(parts[7]) if len(parts) > 7 else "",
                "expected_row1": unescape_pl(parts[8]) if len(parts) > 8 else "",
                "expected_row2": unescape_pl(parts[9]) if len(parts) > 9 else "",
                "expected_ctrl": unescape_pl(parts[10]) if len(parts) > 10 else "",
                "draw_calls": [],
                "panels": [],
                "pills": [],
                "block_max_y": None,
            }
        elif line.startswith("PL_PANEL|") and cur_id is not None:
            parts = line.split("|")
            states[cur_id]["panels"].append({
                "x": int(parts[1]),
                "y": int(parts[2]),
                "w": int(parts[3]),
                "h": int(parts[4]),
            })
        elif line.startswith("PL_PILL|") and cur_id is not None:
            states[cur_id]["pills"].append([int(v) for v in line.split("|")[1:5]])
        elif line.startswith("PL_DRAW|") and cur_id is not None:
            parts = line.split("|")
            # PL_DRAW|x|y|w|h|just|font|text
            states[cur_id]["draw_calls"].append({
                "x": int(parts[1]),
                "y": int(parts[2]),
                "w": int(parts[3]),
                "h": int(parts[4]),
                "just": int(parts[5]),
                "font": parts[6],
                "text": unescape_pl("|".join(parts[7:])),
            })
        elif line.startswith("PL_END|") and cur_id is not None:
            cur_id = None
    return {"meta": meta, "app_name": app_name, "expected_states": expected_states, "states": states}


def text_bounds(dc_call: dict, w_screen: int) -> tuple[int, int, int, int]:
    # Toybox Graphics text justification flags
    TEXT_JUSTIFY_RIGHT = 0
    TEXT_JUSTIFY_CENTER = 1
    TEXT_JUSTIFY_LEFT = 2
    TEXT_JUSTIFY_VCENTER = 4
    just = dc_call["just"]
    hjust = just & 3
    vcenter = (just & TEXT_JUSTIFY_VCENTER) != 0
    x = dc_call["x"]
    y = dc_call["y"]
    tw = dc_call["w"]
    th = dc_call["h"]
    if hjust == TEXT_JUSTIFY_CENTER:
        left = x - tw // 2
    elif hjust == TEXT_JUSTIFY_RIGHT:
        left = x - tw
    else:
        left = x
    right = left + tw
    top = y - th // 2 if vcenter else y
    bot = top + th
    return left, top, right, bot


def chord_span(w: int, h: int, top: int, bot: int, is_rect: bool) -> tuple[int, int]:
    if is_rect:
        return 0, w
    r = w / 2.0
    cy = h / 2.0
    dy_top = abs(top - cy)
    dy_bot = abs(bot - cy)
    dy = max(dy_top, dy_bot)
    if dy >= r:
        return w // 2, w // 2
    half = math.sqrt(r * r - dy * dy)
    cx = w / 2.0
    return int(math.ceil(cx - half)), int(math.floor(cx + half))


def check_geometry_for_state(st: dict, meta: dict) -> list[dict]:
    w = int(meta["w"])
    h = int(meta["h"])
    is_rect = meta.get("rect", "0") == "1"
    issues = []
    calls = st["draw_calls"]

    # 1. Check horizontal screen/chord clipping and vertical bounds for every drawText call.
    # For details rows, two adjacent calls share the same y (label + value).
    by_y = {}
    for c in calls:
        left, top, right, bot = text_bounds(c, w)
        cl, cr = chord_span(w, h, top, bot, is_rect)
        if left < cl or right > cr or top < 0 or bot > h:
            issues.append({
                "kind": "clip",
                "state": st["name"],
                "page": st["page"],
                "text": c["text"],
                "bounds": [left, top, right, bot],
                "chord": [cl, cr],
                "screen": [w, h],
            })
        by_y.setdefault(c["y"], []).append((left, right, c["text"]))

    # 2. Check horizontal overlap between same-y calls (e.g. label/value).
    for y, spans in by_y.items():
        if len(spans) > 1:
            spans.sort(key=lambda item: item[0])
            for a, b in zip(spans, spans[1:]):
                if a[1] > b[0]:
                    issues.append({
                        "kind": "overlap",
                        "state": st["name"],
                        "page": st["page"],
                        "text": f"{a[2]} <-> {b[2]}",
                        "y": y,
                    })

    # 3. Check panel overflow on details page (text outside main details panel).
    if st["page"] == "details" and st["panels"]:
        pan = st["panels"][0]
        pl, pt, pr, pb = pan["x"], pan["y"], pan["x"] + pan["w"], pan["y"] + pan["h"]
        for c in calls:
            left, top, right, bot = text_bounds(c, w)
            # Allow the open-on-your-phone button pill to sit flush near the bottom edge of the panel.
            is_ctrl_btn = st["expected_ctrl"] and c["text"] == st["expected_ctrl"]
            if top < pt - 1 or bot > pb + 1 or (not is_ctrl_btn and (left < pl or right > pr)):
                issues.append({
                    "kind": "panel_overflow",
                    "state": st["name"],
                    "page": st["page"],
                    "text": c["text"],
                    "bounds": [left, top, right, bot],
                    "panel": [pl, pt, pr, pb],
                })

    # Every label stays inside the pill it is centred on, and no two pills on the face touch.
    pills = [(x, y, x + pw, y + ph) for x, y, pw, ph in st["pills"]]
    for c in calls:
        left, top, right, bot = text_bounds(c, w)
        mx, my = (left + right) / 2, (top + bot) / 2
        for pl, pt, pr, pb in pills:
            if pl <= mx <= pr and pt <= my <= pb and (left < pl or right > pr or top < pt - 1 or bot > pb + 1):
                issues.append({
                    "kind": "pill_overflow",
                    "state": st["name"],
                    "text": c["text"],
                    "bounds": [left, top, right, bot],
                    "chord": [pl, pt, pr, pb],
                })
    for i, a in enumerate(pills):
        for b in pills[i + 1 :]:
            if a[0] < b[2] and b[0] < a[2] and a[1] < b[3] and b[1] < a[3]:
                issues.append({"kind": "pill_overlap", "state": st["name"], "text": f"{a} <-> {b}"})

    # 4. Check FaceDraw.block() and header did not silently drop words!
    if st["expected_block"]:
        expected_words = normalize_words(st["expected_block"])
        drawn_words = []
        for c in calls:
            drawn_words.extend(normalize_words(c["text"]))
        matched = False
        n = len(expected_words)
        for i in range(len(drawn_words) - n + 1):
            if drawn_words[i : i + n] == expected_words:
                matched = True
                break
        if not matched:
            best = 0
            for i in range(len(drawn_words)):
                j = 0
                while i + j < len(drawn_words) and j < n and drawn_words[i + j] == expected_words[j]:
                    j += 1
                if j > best:
                    best = j
            missing_tail = expected_words[best:]
            issues.append({
                "kind": "dropped_words",
                "state": st["name"],
                "page": st["page"],
                "expected": st["expected_block"],
                "missing_tail": " ".join(missing_tail),
            })

    if st["expected_header"]:
        hw = normalize_words(st["expected_header"])
        drawn_words = []
        for c in calls:
            drawn_words.extend(normalize_words(c["text"]))
        n = len(hw)
        if not any(drawn_words[i : i + n] == hw for i in range(len(drawn_words) - n + 1)):
            issues.append({
                "kind": "missing_header",
                "state": st["name"],
                "expected": st["expected_header"],
            })

    # 5. Check sub, rows, pill(), and control() expected texts actually rendered whole.
    if st.get("expected_sub"):
        drawn_words = []
        for c in calls:
            drawn_words.extend(normalize_words(c["text"]))
        for piece in st["expected_sub"].split("\t"):
            sw = normalize_words(piece)
            n = len(sw)
            if n and not any(drawn_words[i : i + n] == sw for i in range(len(drawn_words) - n + 1)):
                issues.append({
                    "kind": "missing_sub",
                    "state": st["name"],
                    "expected": piece,
                })
    for row_key in ("expected_row1", "expected_row2"):
        if st.get(row_key):
            for piece in st[row_key].split("\t"):
                if piece and not any(c["text"] == piece for c in calls):
                    issues.append({
                        "kind": f"missing_{row_key}",
                        "state": st["name"],
                        "expected": piece,
                    })
    if st["expected_pill"]:
        drawn_joined = " ".join(c["text"] for c in calls)
        if not all(word in drawn_joined for word in normalize_words(st["expected_pill"])):
            issues.append({
                "kind": "missing_pill",
                "state": st["name"],
                "expected": st["expected_pill"],
            })
    for label in filter(None, st["expected_ctrl"].split("\t")):
        if not any(c["text"] == label for c in calls):
            issues.append({
                "kind": "missing_control",
                "state": st["name"],
                "expected": label,
            })

    return issues


def check_unbracketed_for_state(st: dict) -> list[dict]:
    """Check every logical text group drawn in en-XA mode for unexpected unbracketed runs."""
    issues = []
    # Match expected logical text units (so multi-line wrapped ⟦...⟧ text is checked as one unit).
    calls = st["draw_calls"]
    unconsumed = list(calls)

    def consume_phrase(phrase: str, label: str, allow_prefix: bool = False) -> None:
        if not phrase:
            return
        words = normalize_words(phrase)
        # First try exact contiguous word match.
        for start in range(len(unconsumed)):
            acc = []
            acc_text = []
            for end in range(start, len(unconsumed)):
                acc.extend(normalize_words(unconsumed[end]["text"]))
                acc_text.append(unconsumed[end]["text"])
                if acc == words:
                    joined = " ".join(acc_text)
                    bad = strip_brackets_and_check(joined)
                    if bad:
                        issues.append({
                            "state": st["name"],
                            "slot": label,
                            "text": joined,
                            "unbracketed": bad,
                        })
                    del unconsumed[start : end + 1]
                    return
                if len(acc) > len(words):
                    break
        # Under en-XA +35% expansion, FaceDraw.block() may stop early before maxY.
        # Still verify every word that WAS drawn is validly enclosed inside ⟦...⟧ (closing an open span for the check only).
        if allow_prefix:
            for start in range(len(unconsumed)):
                acc = []
                acc_text = []
                best_end = -1
                for end in range(start, len(unconsumed)):
                    acc.extend(normalize_words(unconsumed[end]["text"]))
                    acc_text.append(unconsumed[end]["text"])
                    if len(acc) <= len(words) and words[: len(acc)] == acc:
                        best_end = end
                    else:
                        break
                if best_end >= start:
                    joined = " ".join(c["text"] for c in unconsumed[start : best_end + 1])
                    probe = joined
                    if probe.count(OPEN_BRACKET) > probe.count(CLOSE_BRACKET):
                        probe = probe + CLOSE_BRACKET
                    bad = strip_brackets_and_check(probe)
                    if bad:
                        issues.append({
                            "state": st["name"],
                            "slot": label + ".prefix",
                            "text": joined,
                            "unbracketed": bad,
                        })
                    del unconsumed[start : best_end + 1]
                    return

    for label, key in [
        ("header", "expected_header"),
        ("sub", "expected_sub"),
        ("pill", "expected_pill"),
        ("row1", "expected_row1"),
        ("row2", "expected_row2"),
        ("block", "expected_block"),
        ("control", "expected_ctrl"),
    ]:
        val = st.get(key, "")
        if val:
            if label in ("sub", "row1", "row2", "control"):
                for piece_idx, piece in enumerate(val.split("\t")):
                    consume_phrase(piece, f"{label}.{piece_idx}", allow_prefix=(label == "sub" and piece_idx > 0))
            else:
                consume_phrase(val, label, allow_prefix=(label == "block"))

    # Also check the full pre-truncation expected_block in en-XA so a raw unlocalized
    # trailing sentence pushed past maxY by +35% expansion cannot escape unflagged.
    if st.get("expected_block"):
        bad_full = strip_brackets_and_check(st["expected_block"])
        if bad_full:
            issues.append({
                "state": st["name"],
                "slot": "block.full",
                "text": st["expected_block"],
                "unbracketed": bad_full,
            })

    # Check any remaining drawText calls individually (catches unexpected hardcoded literals!).
    for leftover in unconsumed:
        bad = strip_brackets_and_check(leftover["text"])
        if bad:
            issues.append({
                "state": st["name"],
                "slot": "unmatched_draw",
                "text": leftover["text"],
                "unbracketed": bad,
            })

    return issues


def check_coverage(en_strings: dict[str, str], xa_strings: dict[str, str], parsed_xa: dict) -> list[str]:
    """Verify every string in resources/strings/strings.xml reached FaceDraw in en-XA."""
    seen_texts = []
    if parsed_xa.get("app_name"):
        seen_texts.append(parsed_xa["app_name"])
    for st in parsed_xa["states"].values():
        seen_texts.append(" ".join(c["text"] for c in st["draw_calls"]))
        # Include pre-wrap expected_block so +35% expansion truncation does not falsely report an unused string ID
        # (plain-English dropped_words is strictly enforced on the English run).
        if st.get("expected_block"):
            seen_texts.append(st["expected_block"])
    haystack = "\n".join(seen_texts)

    # Build a loose literal-chunk matcher for every template in en-XA strings.xml.
    missing = []
    for sid, xa_val in xa_strings.items():
        chunks = [c.strip() for c in PLACEHOLDER_RE.split(xa_val) if c.strip() and not PLACEHOLDER_RE.fullmatch(c)]
        ok = True
        for chunk in chunks:
            # Allow multi-line word wrapping by matching normalized words in haystack
            words = normalize_words(chunk)
            if not all(w in haystack for w in words):
                ok = False
                break
        if not ok:
            missing.append(sid)
    return missing


def cmd_analyze(args: argparse.Namespace) -> int:
    out_dir = Path(args.out_dir)
    en_strings = parse_strings(Path(args.strings))
    xa_strings = parse_strings(Path(args.en_xa_strings))
    devices = args.devices.split()

    report = {
        "devices": {},
        "total_strings": len(en_strings),
        "strict_failures": [],
        "xa_expansion_diagnostics": [],
    }

    for dev in devices:
        en_log = out_dir / f"{dev}-en.log"
        xa_log = out_dir / f"{dev}-en-XA.log"
        parsed_en = parse_harness_log(en_log)
        parsed_xa = parse_harness_log(xa_log)

        en_ids = set(parsed_en["states"].keys())
        xa_ids = set(parsed_xa["states"].keys())
        expected_n = parsed_en.get("expected_states") or parsed_xa.get("expected_states") or 0
        state_count_errors = []
        if expected_n <= 0:
            state_count_errors.append("missing PL_EXPECT_STATES")
        if len(en_ids) != expected_n:
            state_count_errors.append(f"en states={len(en_ids)} != expected {expected_n}")
        if len(xa_ids) != expected_n:
            state_count_errors.append(f"en-XA states={len(xa_ids)} != expected {expected_n}")
        if en_ids != xa_ids:
            state_count_errors.append("en vs en-XA state id mismatch")

        en_geo_issues = []
        for st in parsed_en["states"].values():
            en_geo_issues.extend(check_geometry_for_state(st, parsed_en["meta"]))

        xa_geo_issues = []
        xa_unbracketed = []
        for st in parsed_xa["states"].values():
            xa_geo_issues.extend(check_geometry_for_state(st, parsed_xa["meta"]))
            xa_unbracketed.extend(check_unbracketed_for_state(st))

        missing_ids = check_coverage(en_strings, xa_strings, parsed_xa)
        app_name_bad = strip_brackets_and_check(parsed_xa["app_name"] or "")

        report["devices"][dev] = {
            "meta": parsed_en["meta"],
            "states_run": len(parsed_en["states"]),
            "expected_states": expected_n,
            "state_count_errors": state_count_errors,
            "missing_string_ids": missing_ids,
            "app_name_unbracketed": app_name_bad,
            "xa_unbracketed_runs": xa_unbracketed,
            "en_geometry_issues": en_geo_issues,
            "xa_expansion_diagnostics": xa_geo_issues,
        }

        if state_count_errors:
            report["strict_failures"].append(f"{dev}: state_count_errors={state_count_errors}")
        if missing_ids:
            report["strict_failures"].append(f"{dev}: missing_string_ids={missing_ids}")
        if app_name_bad:
            report["strict_failures"].append(f"{dev}: app_name_unbracketed={app_name_bad}")
        if xa_unbracketed:
            report["strict_failures"].append(f"{dev}: xa_unbracketed_runs={len(xa_unbracketed)}")
        if en_geo_issues:
            report["strict_failures"].append(f"{dev}: en_geometry_issues={len(en_geo_issues)}")
        if xa_geo_issues:
            report["xa_expansion_diagnostics"].append(f"{dev}: xa_expansion_diagnostics={len(xa_geo_issues)}")

    Path(args.report).write_text(json.dumps(report, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")

    # Compact summary
    print(f"pseudo-locale report: {args.report} ({len(en_strings)} strings across {len(devices)} devices)")
    for dev in devices:
        d = report["devices"][dev]
        print(
            f"  {dev:<18} states={d['states_run']} "
            f"missing={len(d['missing_string_ids'])} "
            f"unbracketed={len(d['xa_unbracketed_runs']) + (1 if d['app_name_unbracketed'] else 0)} "
            f"en_fit_issues={len(d['en_geometry_issues'])} "
            f"xa_expand_diag={len(d['xa_expansion_diagnostics'])}"
        )
        for iss in d["en_geometry_issues"]:
            print(f"    [EN-FIT] {iss['kind']} {iss['state']}: {iss.get('missing_tail') or iss.get('text') or iss.get('expected')} {iss.get('bounds', '')} chord={iss.get('chord', '')}")
        for iss in d["xa_unbracketed_runs"]:
            print(f"    [UNBRACKETED] {iss['state']} ({iss['slot']}): {iss['unbracketed']} in {iss['text']!r}")
        if d["missing_string_ids"]:
            print(f"    [MISSING] {d['missing_string_ids']}")
        for iss in d["xa_expansion_diagnostics"]:
            print(f"    [XA-DIAG] {iss['kind']} {iss['state']}: {iss.get('missing_tail') or iss.get('text') or iss.get('expected')}")

    if args.strict and report["strict_failures"]:
        print("pseudo-locale --strict: FAILED", file=sys.stderr)
        return 1
    print("pseudo-locale: OK" + (" (strict)" if args.strict else ""))
    return 0


def main() -> int:
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    p_tr = sub.add_parser("transform")
    p_tr.add_argument("src")
    p_tr.add_argument("dst")
    p_tr.set_defaults(func=cmd_transform)

    p_an = sub.add_parser("analyze")
    p_an.add_argument("--strings", required=True)
    p_an.add_argument("--en-xa-strings", required=True)
    p_an.add_argument("--out-dir", required=True)
    p_an.add_argument("--devices", required=True)
    p_an.add_argument("--report", required=True)
    p_an.add_argument("--strict", action="store_true")
    p_an.set_defaults(func=cmd_analyze)

    args = ap.parse_args()
    return args.func(args)


if __name__ == "__main__":
    raise SystemExit(main())
