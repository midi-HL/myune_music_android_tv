#!/usr/bin/env python3
"""Add deterministic per-ABI NDK and JNI packaging rules to Flutter's runner."""

import argparse
from pathlib import Path

SUPPORTED_ABIS = ("arm64-v8a", "armeabi-v7a", "x86_64")
ABI_MARKER = "// android-port:abi-filter"
PACKAGING_MARKER = "// android-port:abi-packaging"


def expected_blocks(abi: str) -> tuple[str, str]:
    other_abis = [candidate for candidate in SUPPORTED_ABIS if candidate != abi]
    exclude_lines = ",\n".join(f'                    "lib/{other}/**"' for other in other_abis)
    abi_block = (
        f"        {ABI_MARKER}\n"
        "        ndk {\n"
        f'            abiFilters.add("{abi}")\n'
        "        }\n"
    )
    packaging_block = (
        f"    {PACKAGING_MARKER}\n"
        "    packaging {\n"
        "        jniLibs {\n"
        "            excludes.addAll(\n"
        "                listOf(\n"
        f"{exclude_lines}\n"
        "                )\n"
        "            )\n"
        "        }\n"
        "    }\n"
    )
    return abi_block, packaging_block


def configure(gradle: Path, abi: str) -> bool:
    if abi not in SUPPORTED_ABIS:
        raise ValueError(f"unsupported Android ABI {abi!r}")

    text = gradle.read_text(encoding="utf-8")
    abi_block, packaging_block = expected_blocks(abi)
    changes = False

    if ABI_MARKER in text:
        if abi_block not in text:
            raise ValueError("existing Android ABI filter differs from requested ABI")
    else:
        anchor = "    defaultConfig {\n"
        if text.count(anchor) != 1:
            raise ValueError("cannot locate exactly one android defaultConfig block")
        text = text.replace(anchor, anchor + abi_block, 1)
        changes = True

    if PACKAGING_MARKER in text:
        if packaging_block not in text:
            raise ValueError("existing Android JNI packaging filter differs from requested ABI")
    else:
        anchor = "android {\n"
        if text.count(anchor) != 1:
            raise ValueError("cannot locate exactly one android block")
        text = text.replace(anchor, anchor + packaging_block, 1)
        changes = True

    if changes:
        gradle.write_text(text, encoding="utf-8")
    return changes


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--gradle", required=True, type=Path)
    parser.add_argument("--abi", required=True, choices=SUPPORTED_ABIS)
    args = parser.parse_args()
    try:
        changed = configure(args.gradle, args.abi)
    except (OSError, ValueError) as error:
        parser.error(str(error))
    print(f"Android NDK and JNI packaging ABI: {args.abi} (changed={changed})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
