#!/usr/bin/env python3
"""Verify every localization-sink string literal in the app has a catalog key.

Xcode's string extraction does not run during command-line builds, so the
catalog drifts whenever new user-facing strings are added (it drifted by 84
keys before this gate landed). This script scans the localization sinks -
String(localized:), Text(), Button(), Label(), .help(), .accessibilityLabel(),
.accessibilityHint(), .navigationTitle() - with a Swift-literal-aware scanner
(inner quotes and nested parens inside interpolation payloads are handled),
and fails when a literal has no matching key in Resources/Localizable.xcstrings.

Interpolated literals map to catalog keys with type-dependent placeholders
(%@ for objects, %lld for integers). The scanner cannot infer types, so a
literal passes when ANY plausible placeholder spelling of its segments is
present in the catalog - documented tolerance, not a loophole: the runtime
lookup uses one specific spelling, and a key under another spelling still
means the string was extracted once and not removed.

Deliberately excluded (see EXCLUDED): canvas-drawn scale/channel marks with
no translatable content, and the app's own name (a brand string must not
become a key). Text(verbatim:) literals are not sinks and never scanned.

Exit status: 0 when every sink literal resolves to a catalog key, 1 otherwise
(each miss is printed with file:line). Run from anywhere.
"""

import itertools
import json
import re
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
CATALOG = REPO_ROOT / "Resources" / "Localizable.xcstrings"
SCAN_DIRS = ["Views", "Managers", "Application", "Core", "Models", "Utilities"]

SINK = re.compile(
    r'(?:String\(localized:|Text\(|Button\(|Label\(|'
    r'\.(?:help|accessibilityLabel|accessibilityHint|navigationTitle)\()\s*"'
)

# Canvas-drawn numeric/channel marks (+1, -1, 0, L, R) carry nothing to
# translate, and Geosmin is the app's brand name - none belong in the catalog.
EXCLUDED = {"+1", "-1", "0", "L", "R", "Geosmin"}

PLACEHOLDER_SPELLINGS = ["%@", "%lld", "%ld", "%d", "%f", "%.1f", "%.2f", "%.0f"]


def split_interpolations(literal: str):
    """Split a raw literal into (segments, interpolation expressions).

    Paren-depth and inner-string aware, so arbitrarily nested payloads like
    \\(Int($0.rounded())) or \\(String(format: "%.1f", x)) split correctly -
    a regex cannot express the nesting depth."""
    segments = []
    parts = []
    current = []
    i = 0
    n = len(literal)
    while i < n:
        if literal[i] == "\\" and i + 1 < n and literal[i + 1] == "(":
            segments.append("".join(current))
            current = []
            j = i + 2
            start = j
            depth = 1
            in_string = False
            escaped = False
            while j < n and depth > 0:
                c = literal[j]
                if in_string:
                    if escaped:
                        escaped = False
                    elif c == "\\":
                        escaped = True
                    elif c == '"':
                        in_string = False
                else:
                    if c == '"':
                        in_string = True
                    elif c == "(":
                        depth += 1
                    elif c == ")":
                        depth -= 1
                        if depth == 0:
                            break
                j += 1
            parts.append(literal[start:j])
            i = j + 1
            continue
        current.append(literal[i])
        i += 1
    segments.append("".join(current))
    return segments, parts


def scan_literal(text: str, start: int):
    """Scan a Swift single-quoted string literal; `start` is the opening quote.

    Returns the raw body (source form, escapes intact) or None when
    unterminated. Handles \\escapes, \\(interpolation) with nested parens, and
    inner string literals inside interpolations.
    """
    i = start + 1
    n = len(text)
    out = []
    while i < n:
        ch = text[i]
        if ch == '"':
            return "".join(out)
        if ch == "\\":
            if i + 1 < n and text[i + 1] == "(":
                out.append("\\(")
                i += 2
                depth = 1
                while i < n and depth > 0:
                    c = text[i]
                    if c == '"':
                        out.append(c)
                        i += 1
                        while i < n:
                            out.append(text[i])
                            if text[i] == "\\":
                                i += 1
                                if i < n:
                                    out.append(text[i])
                                    i += 1
                                continue
                            i += 1
                            if text[i - 1] == '"':
                                break
                        continue
                    if c == "(":
                        depth += 1
                    elif c == ")":
                        depth -= 1
                    out.append(c)
                    i += 1
                continue
            out.append(ch)
            i += 1
            if i < n:
                out.append(text[i])
                i += 1
            continue
        out.append(ch)
        i += 1
    return None


def unescape(text: str) -> str:
    out = []
    i = 0
    while i < len(text):
        ch = text[i]
        if ch == "\\" and i + 1 < len(text):
            nxt = text[i + 1]
            mapping = {'"': '"', "'": "'", "\\": "\\", "n": "\n", "t": "\t", "0": "\0"}
            if nxt in mapping:
                out.append(mapping[nxt])
                i += 2
                continue
        out.append(ch)
        i += 1
    return "".join(out)


def candidate_keys(literal: str) -> set:
    """Every plausible catalog spelling of the literal (type-agnostic).

    Each interpolation segment independently takes any placeholder spelling
    (Cartesian product), because the runtime key mixes them per argument type
    (e.g. \"Looping %@ - %@ (%lld s).\")."""
    segments, parts = split_interpolations(literal)
    if not parts:
        return {unescape(literal)}
    pieces = [unescape(s) for s in segments]
    out = set()
    for assignment in itertools.product(PLACEHOLDER_SPELLINGS, repeat=len(parts)):
        key = pieces[0]
        for ph, tail in zip(assignment, pieces[1:]):
            key += ph + tail
        out.add(key)
    return out


def main() -> int:
    try:
        catalog = json.loads(CATALOG.read_text())
    except (OSError, json.JSONDecodeError) as error:
        print(f"error: cannot read {CATALOG}: {error}", file=sys.stderr)
        return 1
    keys = set(catalog["strings"].keys())

    misses = []
    checked = 0
    for directory in SCAN_DIRS:
        root = REPO_ROOT / directory
        for path in sorted(root.rglob("*.swift")):
            text = path.read_text()
            for match in SINK.finditer(text):
                quote = match.end() - 1
                if text[quote:quote + 3] == '"""':
                    continue  # triple-quoted literal; not a scanned sink here
                body = scan_literal(text, quote)
                if body is None:
                    continue
                checked += 1
                if body in EXCLUDED:
                    continue
                if candidate_keys(body) & keys:
                    continue
                line = text.count("\n", 0, match.start()) + 1
                misses.append((body, path.relative_to(REPO_ROOT), line))

    if misses:
        for body, path, line in misses:
            print(f"FAIL {path}:{line}: no catalog key for {body[:80]!r}", file=sys.stderr)
        print(
            f"\n{len(misses)} un-cataloged localization literal(s) out of {checked} checked. "
            "Add the key to Resources/Localizable.xcstrings (source language only is "
            "enough for the gate), or mark the literal Text(verbatim:) when it is "
            "diagnostic/numeric content.",
            file=sys.stderr,
        )
        return 1

    print(f"localization gate: {checked} sink literals, all present in the catalog")
    return 0


if __name__ == "__main__":
    sys.exit(main())
