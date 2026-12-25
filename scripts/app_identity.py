#!/usr/bin/env python3
"""Read app-identity.json, the single source of the app's display names and stable identifiers.

Import `DISPLAY` and `STABLE`, or print one value: python3 scripts/app_identity.py --get display.name
`Sources/AppCore/AppIdentity.swift` holds the same values as compile-time constants.
"""
import argparse
import json
from pathlib import Path
import sys

PATH = Path(__file__).resolve().parent.parent / 'app-identity.json'
SECTIONS = ('display', 'stableIds')


def load(path=PATH):
    data = json.loads(Path(path).read_text(encoding='utf-8'))
    if not isinstance(data, dict) or set(data) != set(SECTIONS):
        raise ValueError(f'{path}: expected exactly the sections {", ".join(SECTIONS)}')
    for section in SECTIONS:
        if not isinstance(data[section], dict) or not all(isinstance(v, str) and v for v in data[section].values()):
            raise ValueError(f'{path}: {section} must map names to non-empty strings')
    return data


_IDENTITY = load()
DISPLAY = _IDENTITY['display']
STABLE = _IDENTITY['stableIds']


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--get', required=True, metavar='SECTION.KEY', help='for example display.name or stableIds.bundleId')
    section, _, key = parser.parse_args().get.partition('.')
    value = _IDENTITY.get(section, {}).get(key)
    if value is None:
        sys.exit(f'unknown identity key: {section}.{key}')
    print(value)


if __name__ == '__main__':
    main()
