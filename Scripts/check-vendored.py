#!/usr/bin/env python3
"""Verify the vendored C components match Scripts/vendored-manifest.json.

The macOS and iOS apps each carry a copy of CSACD and CWavPack. Until the two
repos share one canonical copy, drift is the real risk: a fix landed in one
app silently missing from the other. This script checks both drift directions
per component:

- a manifest-listed file is missing or its SHA-256 differs (edited, corrupted,
  or replaced);
- an unlisted file appeared in the component directory (added without
  updating the manifest).

When a sibling geosmin-ios checkout exists next to this repository
(../geosmin-ios), the same components are compared file-for-file against it as
well, so running this from either repo catches a one-sided change. The sibling
check is skipped when the checkout is absent - CI only clones this repository.

Exit status: 0 when everything matches, 1 on any mismatch (each failure is
printed). Run from anywhere; paths resolve relative to the repository root.
"""

import hashlib
import json
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
MANIFEST_PATH = REPO_ROOT / "Scripts" / "vendored-manifest.json"
IOS_SIBLING_ROOT = REPO_ROOT.parent / "geosmin-ios" / "Audio" / "Sources"


def sha256_of(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def files_by_relative_path(root: Path) -> dict[str, str]:
    if not root.is_dir():
        return {}
    return {
        str(path.relative_to(root)): sha256_of(path)
        for path in sorted(root.rglob("*"))
        if path.is_file()
    }


def check_component_against_manifest(name: str, root: Path, expected: dict[str, str]) -> list[str]:
    failures: list[str] = []
    actual = files_by_relative_path(root)

    for relative, digest in expected.items():
        path = root / relative
        if not path.is_file():
            failures.append(f"{name}: manifest lists {relative} but the file is missing")
        elif actual[relative] != digest:
            failures.append(
                f"{name}: {relative} changed "
                f"(manifest {digest[:12]}…, actual {actual[relative][:12]}…)"
            )

    for relative in sorted(actual):
        if relative not in expected:
            failures.append(f"{name}: {relative} is not in the manifest (add it deliberately)")

    return failures


def check_component_against_sibling(name: str, root: Path) -> list[str]:
    sibling_root = IOS_SIBLING_ROOT / name
    if not sibling_root.is_dir():
        return []

    here = files_by_relative_path(root)
    sibling = files_by_relative_path(sibling_root)
    if here == sibling:
        return []

    only_here = sorted(set(here) - set(sibling))
    only_sibling = sorted(set(sibling) - set(here))
    differing = sorted(
        relative for relative in set(here) & set(sibling) if here[relative] != sibling[relative]
    )
    details = []
    if only_here:
        details.append(f"only in this repo: {', '.join(only_here)}")
    if only_sibling:
        details.append(f"only in {sibling_root}: {', '.join(only_sibling)}")
    if differing:
        details.append(f"differing content: {', '.join(differing)}")
    return [f"{name}: differs from the sibling checkout ({'; '.join(details)})"]


def main() -> int:
    try:
        manifest = json.loads(MANIFEST_PATH.read_text())
    except (OSError, json.JSONDecodeError) as error:
        print(f"error: cannot read {MANIFEST_PATH}: {error}", file=sys.stderr)
        return 1

    failures: list[str] = []
    sibling_checked: list[str] = []
    for component in manifest["components"]:
        name = component["name"]
        root = REPO_ROOT / component["path"]
        failures.extend(check_component_against_manifest(name, root, component["files"]))
        if (IOS_SIBLING_ROOT / name).is_dir():
            sibling_checked.append(name)
            failures.extend(check_component_against_sibling(name, root))

    for failure in failures:
        print(f"FAIL {failure}", file=sys.stderr)

    if failures:
        print(f"\n{len(failures)} vendored-source problem(s).", file=sys.stderr)
        return 1

    print(
        f"vendored sources match the manifest "
        f"({len(manifest['components'])} components, "
        f"{sum(len(c['files']) for c in manifest['components'])} files)"
    )
    if sibling_checked:
        print(f"sibling cross-check passed: {', '.join(sibling_checked)}")
    else:
        print("sibling cross-check skipped (no ../geosmin-ios checkout)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
