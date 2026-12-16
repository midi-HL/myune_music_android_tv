#!/usr/bin/env python3
"""Validate a signed StarNote Android APK before publishing it."""

import argparse
import re
import struct
import subprocess
import sys
import zipfile
from pathlib import Path

EXPECTED_PACKAGE = "com.midihl.myune_music_android"
EXPECTED_CERT_SHA256 = "917baadbc23decba6f16e68ee172bce684921a6535cbf1c260d76ccd5b8b0a4f"
ABI_MACHINES = {
    "arm64-v8a": 183,
    "armeabi-v7a": 40,
    "x86_64": 62,
}
ABI_CLASSES = {
    "arm64-v8a": 2,
    "armeabi-v7a": 1,
    "x86_64": 2,
}
CORE_LIBRARIES = (
    "libapp.so",
    "libflutter.so",
    "librust_lib_myune_music.so",
    "libmpv.so",
)


def expected_version(pubspec: Path) -> tuple[str, str]:
    match = re.search(
        r"^version:\s*['\"]?(\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?)\+(\d+)['\"]?\s*(?:#.*)?$",
        pubspec.read_text(encoding="utf-8"),
        re.MULTILINE,
    )
    if not match:
        raise ValueError("pubspec.yaml must define version as semantic-version+build-number")
    return match.group(1), match.group(2)


def package_id(gradle_file: Path) -> str:
    match = re.search(
        r"^\s*applicationId\s*=\s*['\"]([^'\"]+)['\"]",
        gradle_file.read_text(encoding="utf-8"),
        re.MULTILINE,
    )
    if not match:
        raise ValueError("generated build.gradle.kts has no literal applicationId")
    return match.group(1)


def run_text(command: list[str]) -> str:
    result = subprocess.run(command, check=True, text=True, capture_output=True)
    return result.stdout + result.stderr


def signer_digest(apksigner: Path, apk: Path) -> str:
    output = run_text([str(apksigner), "verify", "--print-certs", str(apk)])
    matches = re.findall(
        r"^Signer #\d+ certificate SHA-256 digest:\s*([0-9a-fA-F:]+)\s*$",
        output,
        re.MULTILINE,
    )
    if len(matches) != 1:
        raise ValueError(f"expected one APK signer SHA-256 digest, found {len(matches)}")
    return matches[0].replace(":", "").lower()


def badging(aapt: Path, apk: Path) -> tuple[str, str, str, list[str]]:
    output = run_text([str(aapt), "dump", "badging", str(apk)])
    package = re.search(
        r"^package: name='([^']+)' versionCode='([^']+)' versionName='([^']+)'",
        output,
        re.MULTILINE,
    )
    if package is None:
        raise ValueError("aapt output is missing package name or version metadata")
    native_line = re.search(r"^native-code:(.*)$", output, re.MULTILINE)
    native_abis = re.findall(r"'([^']+)'", native_line.group(1)) if native_line else []
    return (*package.groups(), native_abis)


def elf_identity(data: bytes, name: str) -> tuple[int, int]:
    if len(data) < 20 or data[:4] != b"\x7fELF":
        raise ValueError(f"{name} is not a valid ELF shared library")
    elf_class = data[4]
    if elf_class not in (1, 2):
        raise ValueError(f"{name} has invalid ELF class {elf_class}")
    byte_order = data[5]
    if byte_order == 1:
        machine = struct.unpack_from("<H", data, 18)[0]
    elif byte_order == 2:
        machine = struct.unpack_from(">H", data, 18)[0]
    else:
        raise ValueError(f"{name} has invalid ELF byte order {byte_order}")
    return elf_class, machine


def verify(args: argparse.Namespace) -> dict[str, object]:
    if args.abi not in ABI_MACHINES:
        raise ValueError(f"unsupported ABI {args.abi!r}")
    expected_name, expected_code = expected_version(args.pubspec)
    expected_package = package_id(args.gradle)
    if expected_package != EXPECTED_PACKAGE:
        raise ValueError(
            f"generated Android applicationId {expected_package!r} does not match "
            f"StarNote package {EXPECTED_PACKAGE!r}"
        )

    signed_digest = signer_digest(args.apksigner, args.apk)
    if signed_digest != EXPECTED_CERT_SHA256:
        raise ValueError(
            f"signing certificate SHA-256 is {signed_digest}, expected "
            f"{EXPECTED_CERT_SHA256}"
        )

    actual_package, actual_code, actual_name, native_abis = badging(args.aapt, args.apk)
    if actual_package != expected_package:
        raise ValueError(f"APK package is {actual_package}, expected {expected_package}")
    if (actual_name, actual_code) != (expected_name, expected_code):
        raise ValueError(
            f"APK version is {actual_name}+{actual_code}, expected "
            f"{expected_name}+{expected_code} from pubspec.yaml"
        )
    if native_abis != [args.abi]:
        raise ValueError(f"APK advertises native-code {native_abis}, expected only {[args.abi]}")

    with zipfile.ZipFile(args.apk) as archive:
        native_entries = [
            name
            for name in archive.namelist()
            if name.startswith("lib/") and not name.endswith("/")
        ]
        malformed = [name for name in native_entries if len(name.split("/")) != 3]
        if malformed:
            raise ValueError(f"malformed native library paths {malformed}")
        actual_abis = sorted({name.split("/")[1] for name in native_entries})
        if actual_abis != [args.abi]:
            raise ValueError(
                f"APK contains native ABI directories {actual_abis}, expected only {[args.abi]}"
            )
        required = {f"lib/{args.abi}/{library}" for library in CORE_LIBRARIES}
        missing = sorted(required.difference(native_entries))
        if missing:
            raise ValueError(f"APK is missing core native libraries {missing}")
        for name in native_entries:
            if not name.endswith(".so"):
                raise ValueError(f"unexpected non-shared native payload {name}")
            elf_class, machine = elf_identity(archive.read(name), name)
            expected_class = ABI_CLASSES[args.abi]
            expected_machine = ABI_MACHINES[args.abi]
            if (elf_class, machine) != (expected_class, expected_machine):
                raise ValueError(
                    f"{name} has ELF class/e_machine {elf_class}/{machine}, expected "
                    f"{expected_class}/{expected_machine} for {args.abi}"
                )

    return {
        "apk": str(args.apk),
        "abi": args.abi,
        "package": actual_package,
        "version": f"{actual_name}+{actual_code}",
        "signer_sha256": signed_digest,
        "native_libraries": len(native_entries),
        "core_libraries": list(CORE_LIBRARIES),
        "elf_class": ABI_CLASSES[args.abi],
        "elf_machine": ABI_MACHINES[args.abi],
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--apk", required=True, type=Path)
    parser.add_argument("--abi", required=True)
    parser.add_argument("--aapt", required=True, type=Path)
    parser.add_argument("--apksigner", required=True, type=Path)
    parser.add_argument("--pubspec", type=Path, default=Path("pubspec.yaml"))
    parser.add_argument(
        "--gradle",
        type=Path,
        default=Path("android/app/build.gradle.kts"),
    )
    args = parser.parse_args()
    try:
        result = verify(args)
    except (OSError, ValueError, zipfile.BadZipFile, subprocess.CalledProcessError) as error:
        print(f"APK verification failed: {error}", file=sys.stderr)
        return 1
    for key, value in result.items():
        print(f"{key}={value}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
