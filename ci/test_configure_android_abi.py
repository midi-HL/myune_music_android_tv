#!/usr/bin/env python3
"""Check generated Gradle ABI filters for all supported Android targets."""

import tempfile
from pathlib import Path

from configure_android_abi import (
    ABI_MARKER,
    PACKAGING_MARKER,
    SUPPORTED_ABIS,
    configure,
    expected_blocks,
)


def main() -> int:
    cases = 0
    for abi in SUPPORTED_ABIS:
        with tempfile.TemporaryDirectory() as directory:
            gradle = Path(directory) / "build.gradle.kts"
            gradle.write_text(
                'plugins { id("com.android.application") }\n'
                "android {\n"
                '    namespace = "com.midihl"\n'
                "    defaultConfig {\n"
                '        applicationId = "com.midihl.myune_music_android"\n'
                "    }\n"
                "}\n",
                encoding="utf-8",
            )
            assert configure(gradle, abi) is True
            configured = gradle.read_text(encoding="utf-8")
            abi_block, packaging_block = expected_blocks(abi)
            assert configured.count(ABI_MARKER) == 1
            assert configured.count(PACKAGING_MARKER) == 1
            assert abi_block in configured
            assert packaging_block in configured
            assert configure(gradle, abi) is False
            assert gradle.read_text(encoding="utf-8") == configured
            cases += 1

    with tempfile.TemporaryDirectory() as directory:
        gradle = Path(directory) / "build.gradle.kts"
        gradle.write_text(
            "android {\n    defaultConfig {\n    }\n}\n"
            f"// {ABI_MARKER}\n",
            encoding="utf-8",
        )
        try:
            configure(gradle, "x86_64")
        except ValueError as error:
            assert "differs" in str(error)
        else:
            raise AssertionError("conflicting existing ABI configuration was accepted")
        cases += 1

    print(f"PASS: {cases} Android ABI Gradle configuration cases")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
