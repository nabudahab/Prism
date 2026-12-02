#!/usr/bin/env python3
"""Run the tracked board bench as a platform manifest's test runner under make sim."""
import argparse
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))

from scripts.build.system_tests import run_platform


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--trial', action='append', nargs=2, required=True, metavar=('NAME', 'SYSTEM'))
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    run_platform(args.output.resolve(), ((name, ROOT / path) for name, path in args.trial))


if __name__ == '__main__':
    main()
