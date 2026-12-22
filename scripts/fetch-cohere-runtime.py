#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Build-time only: compile pinned transcribe.cpp 0.6.0 (ggml Metal + CPU) into a universal dylib."""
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


def find_static_libs(build_dir: Path) -> list[Path]:
    found = {}
    for path in sorted(build_dir.rglob('*.a')):
        found[path.name] = path.resolve()
    return list(found.values())


def build_slice(source: Path, build: Path, arch: str, processor: str, metal: bool, log: Path) -> Path:
    cmake_args = [
        'cmake', '-S', str(source), '-B', str(build),
        '-DCMAKE_BUILD_TYPE=Release',
        '-DCMAKE_SYSTEM_NAME=Darwin',
        f'-DCMAKE_SYSTEM_PROCESSOR={processor}',
        f'-DCMAKE_OSX_ARCHITECTURES={arch}',
        '-DCMAKE_OSX_DEPLOYMENT_TARGET=15.0',
        '-DCMAKE_POSITION_INDEPENDENT_CODE=ON',
        '-DTRANSCRIBE_BUILD_SHARED=OFF',
        '-DTRANSCRIBE_BUILD_TESTS=OFF',
        '-DTRANSCRIBE_BUILD_EXAMPLES=OFF',
        '-DTRANSCRIBE_BUILD_TOOLS=OFF',
        '-DTRANSCRIBE_INSTALL=OFF',
        '-DTRANSCRIBE_USE_OPENMP=OFF',
        '-DTRANSCRIBE_USE_SYSTEM_BLAS=OFF',
        '-DGGML_NATIVE=OFF',
        f'-DTRANSCRIBE_METAL={"ON" if metal else "OFF"}',
    ]
    if metal:
        cmake_args.append('-DGGML_METAL_EMBED_LIBRARY=ON')
    if arch in ('x86_64', 'x86_64h'):
        cmake_args.append('-DTRANSCRIBE_X86_CONSERVATIVE=ON')

    jobs = str(max(1, min(os.cpu_count() or 4, 8)))
    with log.open('w') as stream:
        print(f'Building pinned transcribe.cpp 0.6.0 ({arch}, metal={metal})', flush=True)
        for cmd in [cmake_args, ['cmake', '--build', str(build), '--target', 'transcribe', '--parallel', jobs]]:
            result = subprocess.run(cmd, stdout=stream, stderr=subprocess.STDOUT)
            if result.returncode:
                stream.flush()
                print('\n'.join(log.read_text().splitlines()[-40:]))
                raise RuntimeError(f'transcribe.cpp build failed ({arch})')

        archives = find_static_libs(build)
        transcribe_a = next((p for p in archives if p.name == 'libtranscribe.a'), None)
        if transcribe_a is None:
            raise RuntimeError(f'Missing libtranscribe.a in {build}')
        other_archives = [p for p in archives if p != transcribe_a]
        dylib = build / 'libtranscribe.dylib'
        link_cmd = [
            'xcrun', 'clang++', '-shared',
            '-arch', arch,
            '-mmacosx-version-min=15.0',
            '-Wl,-install_name,@rpath/libtranscribe.dylib',
            '-Wl,-force_load', str(transcribe_a),
            *[str(p) for p in other_archives],
            '-framework', 'Accelerate',
            '-framework', 'Foundation',
            '-o', str(dylib),
        ]
        if metal:
            link_cmd.extend(['-framework', 'Metal', '-framework', 'MetalKit'])
        result = subprocess.run(link_cmd, stdout=stream, stderr=subprocess.STDOUT)
        if result.returncode:
            stream.flush()
            print('\n'.join(log.read_text().splitlines()[-40:]))
            raise RuntimeError(f'libtranscribe.dylib link failed ({arch})')
    return dylib.resolve()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--cache', type=Path)
    args = parser.parse_args()
    pin = json.loads((ROOT / 'Cohere/pins.json').read_text())
    source_spec = pin['source']
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=True)
    cache = (args.cache or output.parent / 'cohere-downloads').resolve()
    cache.mkdir(parents=True, exist_ok=True)
    archive = fetch.fetch(source_spec, cache)

    # Only the verified source tarball is reused. Build fresh so stale or
    # modified objects/dylibs can never become trusted shipped code.
    with tempfile.TemporaryDirectory(prefix='cohere-build-', dir=cache) as temporary:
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
        for patch_spec in pin.get('patches', []):
            patch_path = (ROOT / 'Cohere' / patch_spec['name']).resolve()
            if not patch_path.is_file() or patch_path.parent != (ROOT / 'Cohere').resolve():
                raise ValueError(f'Missing pinned Cohere patch: {patch_spec["name"]}')
            actual_digest = fetch.digest(patch_path)
            if actual_digest != patch_spec['sha256']:
                raise ValueError(
                    f'Cohere patch digest mismatch for {patch_spec["name"]}: '
                    f'expected {patch_spec["sha256"]}, got {actual_digest}'
                )
            subprocess.run(
                ['patch', '-p1', '--batch', '--forward', '-i', str(patch_path)],
                cwd=source_dir,
                check=True,
            )

        if 'transcribe-x86_64.patch' not in {p['name'] for p in pin['patches']}:
            raise ValueError('Missing pinned Intel kernels. Run tools/export_apple.py from zirmeto-inference.')
        slices = [
            build_slice(source_dir, temporary / 'arm64', 'arm64', 'aarch64', True, output / 'build-arm64.log'),
            build_slice(source_dir, temporary / 'x86_64', 'x86_64', 'x86_64', False, output / 'build-x86_64.log'),
            build_slice(source_dir, temporary / 'x86_64h', 'x86_64h', 'x86_64', False, output / 'build-x86_64h.log'),
        ]
        pending = output / 'libtranscribe.pending.dylib'
        subprocess.run(['xcrun', 'lipo', '-create', *map(str, slices), '-output', str(pending)], check=True)
        actual = subprocess.check_output(['xcrun', 'lipo', '-archs', str(pending)], text=True).split()
        if set(actual) != {'arm64', 'x86_64', 'x86_64h'} or set(actual) != set(pin['architectures']):
            raise ValueError(f'Missing universal runtime slice: {actual}')
        pending.replace(output / 'libtranscribe.dylib')
        shutil.copyfile(source_dir / 'LICENSE', output / 'Transcribe-LICENSE')
        if (source_dir / 'THIRD-PARTY-LICENSES.md').is_file():
            shutil.copyfile(source_dir / 'THIRD-PARTY-LICENSES.md', output / 'Transcribe-ThirdPartyNotices.md')

    for name in ['pins.json', 'model-manifest.json']:
        shutil.copyfile(ROOT / 'Cohere' / name, output / name)
    hashes = {'libtranscribe.dylib': fetch.digest(output / 'libtranscribe.dylib')}
    (output / 'unsigned-sha256.json').write_text(json.dumps(hashes, indent=2) + '\n')
    print('Verified transcribe.cpp 0.6.0 source; built universal arm64 (Metal+CPU) + x86_64 and x86_64h (CPU) libtranscribe.dylib')


if __name__ == '__main__':
    main()
