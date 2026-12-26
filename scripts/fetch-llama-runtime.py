#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Build-time only: compile pinned llama.cpp (Metal arm64 + CPU x86_64) into a universal self-contained llama-server."""
import argparse
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile

ROOT = Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location('fetch_whistle', ROOT / 'scripts/fetch-whistle.py')
fetch = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fetch)


def verify_system_dylibs_only(binary: Path) -> None:
    """Reject any dependency outside macOS system libraries/frameworks (no Homebrew dylibs)."""
    out = subprocess.check_output(['xcrun', 'otool', '-L', str(binary)], text=True)
    for line in out.splitlines():
        stripped = line.strip()
        if not stripped or stripped.endswith(':'):
            continue
        dep = stripped.split(' (', 1)[0]
        if not (dep.startswith('/usr/lib/') or dep.startswith('/System/Library/Frameworks/')):
            raise RuntimeError(f'Non-system dynamic dependency in {binary.name}: {dep}')


def build_slice(source: Path, build: Path, arch: str, processor: str, metal: bool, log: Path) -> Path:
    cmake_args = [
        'cmake', '-S', str(source), '-B', str(build),
        '-DCMAKE_BUILD_TYPE=Release',
        '-DCMAKE_SYSTEM_NAME=Darwin',
        f'-DCMAKE_SYSTEM_PROCESSOR={processor}',
        f'-DCMAKE_OSX_ARCHITECTURES={arch}',
        '-DCMAKE_OSX_DEPLOYMENT_TARGET=15.0',
        '-DBUILD_SHARED_LIBS=OFF',
        '-DLLAMA_BUILD_COMMON=ON',
        '-DLLAMA_BUILD_SERVER=ON',
        '-DLLAMA_BUILD_TOOLS=ON',
        '-DLLAMA_BUILD_TESTS=OFF',
        '-DLLAMA_BUILD_EXAMPLES=OFF',
        '-DLLAMA_CURL=OFF',
        '-DLLAMA_OPENSSL=OFF',
        '-DGGML_NATIVE=OFF',
        '-DGGML_OPENMP=OFF',
        '-DGGML_RPC=OFF',
        '-DGGML_CCACHE=OFF',
        '-DGGML_ACCELERATE=ON',
        f'-DGGML_METAL={"ON" if metal else "OFF"}',
    ]
    if metal:
        cmake_args.append('-DGGML_METAL_EMBED_LIBRARY=ON')

    jobs = str(max(1, min(os.cpu_count() or 4, 8)))
    with log.open('w') as stream:
        print(f'Building pinned llama.cpp llama-server ({arch}, metal={metal})', flush=True)
        for cmd in [cmake_args, ['cmake', '--build', str(build), '--target', 'llama-server', '--parallel', jobs]]:
            result = subprocess.run(cmd, stdout=stream, stderr=subprocess.STDOUT)
            if result.returncode:
                stream.flush()
                print('\n'.join(log.read_text().splitlines()[-40:]))
                raise RuntimeError(f'llama.cpp build failed ({arch})')

    binary = build / 'bin' / 'llama-server'
    if not binary.is_file():
        candidates = list(build.rglob('llama-server'))
        binary = next((p for p in candidates if p.is_file() and os.access(p, os.X_OK)), None)
        if binary is None:
            raise RuntimeError(f'Missing llama-server binary in {build}')
    verify_system_dylibs_only(binary)
    return binary.resolve()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--cache', type=Path)
    args = parser.parse_args()
    pin = json.loads((ROOT / 'Llama/pins.json').read_text())
    source_spec = pin['source']
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=True)
    cache = (args.cache or output.parent / 'llama-downloads').resolve()
    cache.mkdir(parents=True, exist_ok=True)
    archive = fetch.fetch(source_spec, cache)

    # Only the verified source tarball is reused. Build fresh so stale or
    # modified objects can never become trusted shipped code.
    with tempfile.TemporaryDirectory(prefix='llama-build-', dir=cache) as temporary:
        temporary = Path(temporary)
        with tarfile.open(archive) as tar:
            for member in tar.getmembers():
                path = (temporary / member.name).resolve()
                if temporary not in path.parents or member.issym() or member.islnk():
                    raise ValueError('Unsafe source archive member: ' + member.name)
            tar.extractall(temporary)
        roots = [p for p in temporary.iterdir() if p.is_dir()]
        if len(roots) != 1:
            raise ValueError(f'Unexpected archive root count: {roots}')
        source_dir = roots[0]

        slices = [
            build_slice(source_dir, temporary / 'arm64', 'arm64', 'aarch64', True, output / 'build-arm64.log'),
            build_slice(source_dir, temporary / 'x86_64', 'x86_64', 'x86_64', False, output / 'build-x86_64.log'),
        ]
        pending = output / 'llama-server.pending'
        subprocess.run(['xcrun', 'lipo', '-create', *map(str, slices), '-output', str(pending)], check=True)
        actual = subprocess.check_output(['xcrun', 'lipo', '-archs', str(pending)], text=True).split()
        if set(actual) != {'arm64', 'x86_64'}:
            raise ValueError(f'Missing universal runtime slice: {actual}')
        verify_system_dylibs_only(pending)
        pending.chmod(0o755)
        pending.replace(output / 'llama-server')
        shutil.copyfile(source_dir / 'LICENSE', output / 'Llama-LICENSE')

    shutil.copyfile(ROOT / 'Llama/pins.json', output / 'pins.json')
    hashes = {'llama-server': fetch.digest(output / 'llama-server')}
    (output / 'unsigned-sha256.json').write_text(json.dumps(hashes, indent=2) + '\n')
    print(f'Verified llama.cpp {pin["version"]} source; built universal arm64 (Metal+CPU) + x86_64 (CPU) llama-server')


if __name__ == '__main__':
    main()
