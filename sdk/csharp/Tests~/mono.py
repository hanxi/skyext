#!/usr/bin/env python3
"""Run the unmodified SDK checks using a Unity editor's Mono and API profile."""

import argparse
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--unity", type=Path, required=True, help="Linux Editor/Unity executable")
    parser.add_argument("--dotnet", default=os.environ.get("DOTNET", "dotnet"))
    args = parser.parse_args()
    data = args.unity.resolve().parent / "Data"
    mono = data / "MonoBleedingEdge/bin/mono"
    references = data / "NetStandard/ref/2.1.0/netstandard.dll"
    if not mono.is_file() or not references.is_file():
        parser.error("Unity editor must provide Mono and its netstandard 2.1 reference")
    sdk_list = subprocess.check_output([args.dotnet, "--list-sdks"], text=True)
    compilers = []
    for version, root in re.findall(r"^(\S+) \[(.+)\]$", sdk_list, re.MULTILINE):
        compiler = Path(root) / version / "Roslyn/bincore/csc.dll"
        if compiler.is_file():
            compilers.append(compiler)
    if not compilers:
        parser.error("A .NET SDK with the C# compiler is required")
    tests = Path(__file__).resolve().parent
    sdk = tests.parent
    with tempfile.TemporaryDirectory(prefix="sdk-mono-checks-") as temporary:
        output = Path(temporary)
        shutil.copytree(tests / "Fixtures", output / "Fixtures")
        assembly = output / "Checks.exe"
        command = [
            args.dotnet,
            str(compilers[-1]),
            "/noconfig",
            "/nostdlib+",
            "/langversion:8",
            "/target:exe",
            "/out:" + str(assembly),
            "/r:" + str(references),
        ]
        command += [str(p) for p in sorted((sdk / "Runtime").glob("*.cs"))]
        command += [str(p) for p in sorted(tests.glob("*.cs"))]
        command += [str(tests / "Fixtures/Protocol.g.cs")]
        subprocess.run(command, check=True, timeout=60)
        subprocess.run([str(mono), str(assembly)], check=True, timeout=60)


if __name__ == "__main__":
    main()
