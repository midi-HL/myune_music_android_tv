#!/usr/bin/env python3
"""Positive and negative fixtures for verify_android_apk.py."""

import json
import struct
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

from verify_android_apk import (
    ABI_CLASSES,
    ABI_MACHINES,
    CORE_LIBRARIES,
    EXPECTED_CERT_SHA256,
)

ROOT = Path(__file__).resolve().parents[1]
VERIFIER = ROOT / "ci/verify_android_apk.py"
PUBSPEC = ROOT / "pubspec.yaml"


def make_elf(abi: str, machine: int) -> bytes:
    header = bytearray(64)
    header[:4] = b"\x7fELF"
    header[4] = ABI_CLASSES[abi]
    header[5] = 1
    struct.pack_into("<H", header, 18, machine)
    return bytes(header)


def fake_tool(path: Path, output: str) -> None:
    path.write_text(
        "#!/usr/bin/env python3\nimport sys\nprint(" + repr(output) + ")\n",
        encoding="utf-8",
    )
    path.chmod(0o755)


def fixture(directory: Path, abi: str) -> tuple[Path, Path, Path, Path]:
    apk = directory / "fixture.apk"
    gradle = directory / "build.gradle.kts"
    gradle.write_text(
        'android {\n    defaultConfig {\n'
        '        applicationId = "com.midihl.myune_music_android"\n'
        '    }\n}\n',
        encoding="utf-8",
    )
    with zipfile.ZipFile(apk, "w") as archive:
        for library in CORE_LIBRARIES:
            archive.writestr(
                f"lib/{abi}/{library}", make_elf(abi, ABI_MACHINES[abi])
            )
    aapt = directory / "aapt"
    fake_tool(
        aapt,
        "package: name='com.midihl.myune_music_android' "
        "versionCode='10707' versionName='1.7.3'\n"
        f"native-code: '{abi}'",
    )
    signer = directory / "apksigner"
    fake_tool(
        signer,
        "Signer #1 certificate SHA-256 digest: " + EXPECTED_CERT_SHA256,
    )
    return apk, aapt, signer, gradle


def verify(abi: str, apk: Path, aapt: Path, signer: Path, gradle: Path):
    return subprocess.run(
        [
            sys.executable,
            str(VERIFIER),
            "--apk",
            str(apk),
            "--abi",
            abi,
            "--aapt",
            str(aapt),
            "--apksigner",
            str(signer),
            "--pubspec",
            str(PUBSPEC),
            "--gradle",
            str(gradle),
        ],
        cwd=ROOT,
        text=True,
        capture_output=True,
    )


def expect_rejected(name: str, result: subprocess.CompletedProcess[str], needle: str) -> None:
    if result.returncode == 0 or needle not in result.stderr:
        raise AssertionError(
            f"{name} was not rejected as expected\nstdout={result.stdout}\nstderr={result.stderr}"
        )


def main() -> int:
    results = []
    for abi in ABI_MACHINES:
        with tempfile.TemporaryDirectory() as temp:
            directory = Path(temp)
            apk, aapt, signer, gradle = fixture(directory, abi)
            good = verify(abi, apk, aapt, signer, gradle)
            assert good.returncode == 0, good.stderr
            results.append({"case": f"valid-{abi}", "result": "accepted"})

            extra_abi = next(candidate for candidate in ABI_MACHINES if candidate != abi)
            with zipfile.ZipFile(apk, "a") as archive:
                archive.writestr(
                    f"lib/{extra_abi}/libextra.so",
                    make_elf(extra_abi, ABI_MACHINES[extra_abi]),
                )
            extra = verify(abi, apk, aapt, signer, gradle)
            expect_rejected("extra ABI", extra, "native ABI directories")
            results.append({"case": f"extra-abi-{abi}", "result": "rejected"})

            apk, aapt, signer, gradle = fixture(directory, abi)
            with zipfile.ZipFile(apk, "w") as archive:
                for library in CORE_LIBRARIES:
                    machine = 62 if abi != "x86_64" else 183
                    archive.writestr(
                        f"lib/{abi}/{library}", make_elf(abi, machine)
                    )
            wrong_elf = verify(abi, apk, aapt, signer, gradle)
            expect_rejected("wrong ELF machine", wrong_elf, "ELF class/e_machine")
            results.append({"case": f"wrong-elf-{abi}", "result": "rejected"})

            apk, aapt, signer, gradle = fixture(directory, abi)
            fake_tool(
                signer,
                "Signer #1 certificate SHA-256 digest: " + "00" * 32,
            )
            wrong_certificate = verify(abi, apk, aapt, signer, gradle)
            expect_rejected(
                "wrong certificate", wrong_certificate, "signing certificate SHA-256"
            )
            results.append({"case": f"wrong-certificate-{abi}", "result": "rejected"})

    with tempfile.TemporaryDirectory() as temp:
        directory = Path(temp)
        apk, aapt, signer, gradle = fixture(directory, "x86_64")
        fake_tool(
            aapt,
            "package: name='com.midihl.myune_music_android' "
            "versionCode='10700' versionName='1.7.0'\n"
            "native-code: 'x86_64'",
        )
        stale_version = verify("x86_64", apk, aapt, signer, gradle)
        expect_rejected("stale package version", stale_version, "APK version is")
        results.append({"case": "stale-version", "result": "rejected"})

        apk, aapt, signer, gradle = fixture(directory, "x86_64")
        fake_tool(
            aapt,
            "package: name='wrong.package' versionCode='10707' versionName='1.7.3'\n"
            "native-code: 'x86_64'",
        )
        wrong_package = verify("x86_64", apk, aapt, signer, gradle)
        expect_rejected("wrong application id", wrong_package, "APK package is")
        results.append({"case": "wrong-package", "result": "rejected"})

    print(json.dumps({"cases": len(results), "results": results}, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
