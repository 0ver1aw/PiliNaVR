#!/usr/bin/env python3
"""Apply PiliNaVR package/app branding onto a checked-out PiliNara source tree.

Keeping branding as a small scripted transform (instead of editing upstream
files in-place) keeps upstream release syncs conflict-free.
"""

from __future__ import annotations

import pathlib
import sys


def replace_required(path: pathlib.Path, old: str, new: str, *, allow_multiple: bool = False) -> None:
    if not path.is_file():
        raise FileNotFoundError(f"Expected file not found: {path}")

    text = path.read_text(encoding="utf-8")
    count = text.count(old)
    if count == 0:
        raise RuntimeError(f"Pattern not found in {path}: {old!r}")
    if count > 1 and not allow_multiple:
        raise RuntimeError(f"Expected 1 occurrence in {path}, found {count}: {old!r}")

    path.write_text(text.replace(old, new), encoding="utf-8")
    print(f"[branding] {path}: replaced {count}x {old!r} -> {new!r}")


def main() -> int:
    if len(sys.argv) != 2:
        print(f"Usage: {sys.argv[0]} <path-to-upstream-tree>", file=sys.stderr)
        return 2

    root = pathlib.Path(sys.argv[1]).resolve()
    if not root.is_dir():
        print(f"Directory does not exist: {root}", file=sys.stderr)
        return 2

    # Only change applicationId (not namespace) so Kotlin package names stay intact.
    replace_required(
        root / "android/app/build.gradle.kts",
        'applicationId = "com.example.pilinara"',
        'applicationId = "com.example.pilinavr"',
    )

    replace_required(
        root / "android/app/src/main/res/values/string.xml",
        '<string name="app_name">PiliNara</string>',
        '<string name="app_name">PiliNaVR</string>',
    )

    manifest = root / "android/app/src/main/AndroidManifest.xml"
    replace_required(manifest, 'android:label="PiliNara"', 'android:label="PiliNaVR"', allow_multiple=True)
    replace_required(
        manifest,
        'android:name="com.example.pilinara.SHORTCUT"',
        'android:name="com.example.pilinavr.SHORTCUT"',
    )

    shortcuts = root / "android/app/src/main/res/xml-v25/shortcuts.xml"
    if shortcuts.is_file():
        replace_required(
            shortcuts,
            'android:action="com.example.pilinara.SHORTCUT"',
            'android:action="com.example.pilinavr.SHORTCUT"',
            allow_multiple=True,
        )

    # Point built-in updater to this fork's GitHub Releases.
    replace_required(
        root / "lib/common/constants.dart",
        "Starfallan/PiliNara",
        "0ver1aw/PiliNaVR",
    )
    replace_required(
        root / "lib/http/api.dart",
        "repos/Starfallan/PiliNara/releases",
        "repos/0ver1aw/PiliNaVR/releases",
    )

    print("[branding] Done: applicationId=com.example.pilinavr, app_name=PiliNaVR, updater=0ver1aw/PiliNaVR")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
