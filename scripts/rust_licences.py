#!/usr/bin/env python3
"""The licences of the Rust packages in the app, for its Licences page.

Flutter puts every Dart package's LICENSE on that page by itself. The Rust ones
come in by way of packages/vartalap_core, so its LICENSE has theirs, in Flutter's
form for several: names, an empty line, the text, and a line of 80 dashes between.

  rust_licences.py          writes it: after any change to Cargo.lock
  rust_licences.py --check  fails if a package is missing in it (CI)
"""
import json
import subprocess
import sys
from collections import defaultdict
from pathlib import Path

CORE = Path(__file__).resolve().parent.parent / 'packages/vartalap_core'
OUT = CORE / 'LICENSE'
RULE = '-' * 80
# for the packages that only name theirs
STANDARD = Path('/usr/share/common-licenses')


def packages():
    """All that are built into the library for Android; not what only builds it."""
    meta = json.loads(subprocess.run(
        ['cargo', 'metadata', '--locked', '--format-version', '1',
         '--filter-platform', 'aarch64-linux-android'],
        cwd=CORE / 'rust', check=True, stdout=subprocess.PIPE).stdout)
    ours = set(meta['workspace_members'])
    uses = {n['id']: [d['pkg'] for d in n['deps']
                      if any(k['kind'] is None for k in d['dep_kinds'])]
            for n in meta['resolve']['nodes']}
    found, todo = set(), list(ours)
    while todo:
        if (one := todo.pop()) not in found:
            found.add(one)
            todo += uses[one]
    return [p for p in meta['packages'] if p['id'] in found - ours]


def files(folder):
    return sorted(f for f in folder.iterdir() if f.is_file() and
                  f.name.upper().startswith(('LICEN', 'COPYING', 'NOTICE')))


def texts(package):
    folder = Path(package['manifest_path']).parent
    spdx = package['license'] or ''
    own = files(folder)
    # one of several packages of a repository, whose top has it
    for above in folder.parents:
        if own or '/git/checkouts/' not in f'{above}/' or above.name == 'checkouts':
            break
        own = files(above)
    # any one will do: the MIT one names its authors
    if ' OR ' in spdx.replace('/', ' OR ') and ' AND ' not in spdx:
        own = [f for f in own if 'MIT' in f.name.upper()] or own[:1]
    # what it brings along of others'
    for theirs in sorted((folder / 'deps').glob('*/')):
        own += files(theirs)
    if not own:
        name = next(n for n in ('Apache-2.0', 'MPL-2.0') if n in spdx)
        own = [STANDARD / name]
    return [f.read_text(errors='replace').strip() for f in own]


def main():
    all_of_them = packages()
    if '--check' in sys.argv:
        listed = {name for entry in OUT.read_text().split(f'\n{RULE}\n')
                  for name in entry.split('\n\n')[0].split('\n')}
        missing = sorted({p['name'] for p in all_of_them} - listed)
        if missing:
            sys.exit(f'Not on the Licences page: {", ".join(missing)}.\n'
                     'Run scripts/rust_licences.py and commit the LICENSE.')
        return print(f'{len(all_of_them)} Rust packages are on the Licences page')
    by_text = defaultdict(set)
    for package in all_of_them:
        for text in texts(package):
            by_text[text.replace(RULE, RULE[1:])].add(package['name'])
    entries = sorted('\n'.join(sorted(names)) + '\n\n' + text
                     for text, names in by_text.items())
    OUT.write_text(f'\n{RULE}\n'.join(entries) + '\n')
    print(f'{len(all_of_them)} packages, {len(entries)} texts')


main()
