#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Render the offline browser-opening page from the shared copy catalog, brand tokens, and Pinecone mark."""
import argparse
import html
import json
from pathlib import Path
import re

ROOT = Path(__file__).resolve().parent.parent


def token_values(tokens_doc=None):
    if tokens_doc is None:
        tokens_doc = json.loads((ROOT/'Zirmeto/Resources/Brand/tokens.json').read_text())
    out = {}
    for name, spec in tokens_doc.get('tokens', {}).items():
        if spec.get('status') in ('decided', 'placeholder'):
            out[f'token.{name}.light'] = spec['light']
            out[f'token.{name}.dark'] = spec['dark']
    return out


PINECONE_MARK_SVG = (
    '<svg xmlns="http://www.w3.org/2000/svg" viewBox="17 25 66 66" fill="none" '
    'stroke="currentColor" stroke-width="5.4" stroke-linecap="round">'
    '<path d="M42.48 85.26A8 8 0 0 1 57.52 85.26 '
    'M35.87 80.49A16 16 0 0 1 64.13 80.49 '
    'M30.58 73.89A24 24 0 0 1 69.42 73.89 '
    'M27.77 64.98A32 32 0 0 1 72.23 64.98 '
    'M28.80 54.08A40 40 0 0 1 71.20 54.08 '
    'M36.77 41.86A48 48 0 0 1 63.23 41.86 '
    'M50 38L50 31"/></svg>'
)


def mark_values():
    return {
        'mark.pinecone': PINECONE_MARK_SVG,
    }


def render(template, entries, tokens_doc=None, raw_marks=None):
    copy = {entry['id']: entry.get('mac') or entry['en'] for entry in entries}
    if '{{token.' in template:
        copy.update(token_values(tokens_doc))
    marks = raw_marks if raw_marks is not None else (mark_values() if '{{mark.' in template else {})

    def _sub(match):
        key = match[1]
        if key in marks:
            return marks[key]
        return html.escape(copy[key], quote=True)

    return re.sub(r'\{\{([\w.-]+)\}\}', _sub, template)


def bundle(output):
    template = (ROOT/'Zirmeto/Resources/Zirmeto.html').read_text()
    entries = json.loads((ROOT/'Zirmeto/Resources/UX/strings.json').read_text())['entries']
    tokens_doc = json.loads((ROOT/'Zirmeto/Resources/Brand/tokens.json').read_text())
    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_text(render(template, entries, tokens_doc, mark_values()))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('output', type=Path)
    bundle(parser.parse_args().output)
