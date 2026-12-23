#!/usr/bin/env python3
"""Vendor shared copy/import contracts verbatim from a local cassini-ux checkout."""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('checkout', type=Path)
parser.add_argument('--ref', default='origin/main')
args = parser.parse_args()
root = Path(__file__).resolve().parent.parent
commit = subprocess.check_output(['git', '-C', str(args.checkout), 'rev-parse', args.ref], text=True).strip()
for source, destinations, pin in [
    ('contract/identity.json', ['Zirmeto/Resources/UX/identity.json'], 'identity-UPSTREAM.json'),
    ('strings/strings.json', ['Zirmeto/Resources/UX/strings.json', 'Sources/ZirmetoLibrary/Localization/strings.json'], 'UPSTREAM.json'),
    ('contract/import-types.json', ['Zirmeto/Resources/UX/import-types.json', 'Sources/ZirmetoLibrary/Schema/import-types.json'], 'import-types-UPSTREAM.json'),
    ('contract/local-llm-tiers.json', ['Zirmeto/Resources/UX/local-llm-tiers.json', 'Sources/ZirmetoSummary/Resources/local-llm-tiers.json'], 'local-llm-tiers-UPSTREAM.json'),
]:
    raw = subprocess.check_output(['git', '-C', str(args.checkout), 'show', f'{commit}:{source}'])
    json.loads(raw)
    for destination in destinations:
        (root / destination).write_bytes(raw)
    (root / 'Zirmeto/Resources/UX' / pin).write_text(json.dumps({
        'repository': 'cassini-ux', 'path': source, 'commit': commit,
        'sha256': hashlib.sha256(raw).hexdigest(),
    }, indent=2) + '\n')
brand = root / 'Zirmeto/Resources/Brand'
tokens = subprocess.check_output(['git', '-C', str(args.checkout), 'show', f'{commit}:brand/tokens.json'])
(brand / 'tokens.json').write_bytes(tokens)
for name, changes in [('UPSTREAM.json', dict(commit=commit, sha256=hashlib.sha256(tokens).hexdigest())),
                      ('marks-UPSTREAM.json', dict(zirmetoUxCommit=commit))]:
    path = brand / name
    pin = json.loads(path.read_text())
    path.write_text(json.dumps({**pin, **changes}, indent=2) + '\n')
# Sync complete shared inputs, including the language and round-trip subtrees.
library = root / 'Tests/ZirmetoLibraryTests'
vectors = library / 'LibraryVectors'
source = 'vectors/library-vectors'
files = subprocess.check_output(['git', '-C', str(args.checkout), 'ls-tree', '-r', '--name-only', commit, source], text=True)
hashes = {}
for path in files.splitlines():
    name = path.removeprefix(source + '/')
    raw = subprocess.check_output(['git', '-C', str(args.checkout), 'show', f'{commit}:{path}'])
    destination = vectors / name
    destination.parent.mkdir(exist_ok=True, parents=True)
    destination.write_bytes(raw)
    hashes[name] = hashlib.sha256(raw).hexdigest()
(vectors / 'UPSTREAM.json').write_text(json.dumps(dict(repository='cassini-ux', path=source, commit=commit, sha256=hashes), indent=2) + '\n')
for name in ['LIBRARY.md', 'LIBRARY-RULES.md', 'meeting.schema.json']:
    raw = subprocess.check_output(['git', '-C', str(args.checkout), 'show', f'{commit}:contract/{name}'])
    (library / 'Golden' / name).write_bytes(raw)
    if name == 'meeting.schema.json':
        (root / 'Sources/ZirmetoLibrary/Schema' / name).write_bytes(raw)
subprocess.run(['python3', str(root / 'scripts/generate-brand-tokens.py')], check=True)
subprocess.run(['python3', str(root / 'scripts/check-ux-copy.py')], check=True)
print(f'Vendored cassini-ux {commit}')
