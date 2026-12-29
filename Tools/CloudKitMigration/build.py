#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 WSurf Agency
# SPDX-License-Identifier: MIT

"""Run only the offline self-test for the historical WSurf bridge."""

import argparse
import os
from pathlib import Path
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
CORE = ROOT / 'Packages/WSurfCore/Sources/WSurfCore'


def compile_bridge(scratch):
    exe = scratch / 'Transfer'
    subprocess.run(['xcrun', 'swiftc', '-swift-version', '6', '-warnings-as-errors', '-parse-as-library',
                    '-target', 'arm64-apple-macos26.0', '-module-cache-path', scratch / 'modules',
                    HERE / 'Transfer.swift', CORE / 'SyncEngine.swift', CORE / 'CloudKitRecordMapping.swift',
                    '-o', exe], check=True)
    subprocess.run([exe, 'self-test'], check=True)
    subprocess.run([sys.executable, '-I', '-B', HERE / 'test_migration.py'], check=True)
    return exe


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('command', choices=['self-test'])
    parser.parse_args()
    os.umask(0o077)
    scratch_root = ROOT / 'build/cloudkit-migration'
    scratch_root.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=scratch_root) as tmp:
        compile_bridge(Path(tmp))


if __name__ == '__main__':
    main()
