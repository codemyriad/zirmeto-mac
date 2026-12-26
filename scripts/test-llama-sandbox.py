#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Product-sandbox smoke test for local summarization IPC and bundled llama-server.

Signs a minimal host app with the EXACT `Zirmeto/Zirmeto.entitlements` (App Sandbox,
NO network.client, NO network.server) and embeds:
  1. `llama-server` (signed with `Whistle/worker.entitlements`, inheriting sandbox)
  2. an `AF_UNIX` HTTP/1.1 probe worker (signed with `Whistle/worker.entitlements`)

Verifies inside the actual macOS App Sandbox:
  - TCP loopback `bind(127.0.0.1)` is denied by the sandbox (proving zero network entitlements)
  - The bundled universal `llama-server` executes cleanly (`--version`) with zero Homebrew dylibs
  - A sandbox-inheriting child binds an `AF_UNIX` socket inside `$TMPDIR` and the sandboxed
    parent exchanges HTTP/1.1 requests and responses over `AF_UNIX`
"""
import argparse
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parent.parent


def verify_entitlements(path: Path, expected_file: Path) -> None:
    signed = subprocess.run(['codesign', '-d', '--entitlements', ':-', str(path)],
                            capture_output=True, check=True)
    actual = plistlib.loads(signed.stdout)
    expected = plistlib.loads(expected_file.read_bytes())
    assert actual == expected, (path, actual, expected)


def verify_system_dylibs_only(binary: Path) -> None:
    out = subprocess.check_output(['xcrun', 'otool', '-L', str(binary)], text=True)
    for line in out.splitlines():
        stripped = line.strip()
        if not stripped or stripped.endswith(':'):
            continue
        dep = stripped.split(' (', 1)[0]
        assert dep.startswith('/usr/lib/') or dep.startswith('/System/Library/Frameworks/'), (
            f'Non-system dynamic dependency in {binary}: {dep}'
        )


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--llama-server', type=Path, default=ROOT / 'build/Llama/llama-server',
                        help='Path to built universal llama-server binary (optional if --app is given)')
    parser.add_argument('--app', type=Path, help='Optional built Zirmeto.app whose bundled llama-server to verify')
    args = parser.parse_args()

    llama_src = (args.app / 'Contents/MacOS/llama-server') if args.app else args.llama_server
    assert llama_src.is_file(), f'Missing llama-server binary at {llama_src}'
    verify_system_dylibs_only(llama_src)

    with tempfile.TemporaryDirectory(prefix='zirmeto-llama-sandbox-') as tmp:
        t = Path(tmp)
        app = t / 'LlamaSandboxProbe.app'
        macos = app / 'Contents/MacOS'
        macos.mkdir(parents=True)
        (app / 'Contents/Info.plist').write_bytes(plistlib.dumps({
            'CFBundleIdentifier': 'io.codemyriad.zirmeto.llama-sandbox-probe',
            'CFBundleExecutable': 'probe-host',
            'CFBundleName': 'LlamaSandboxProbe',
            'CFBundlePackageType': 'APPL',
            'CFBundleVersion': '1',
        }))

        (t / 'uds-worker.swift').write_text('''
import Darwin
import Foundation

let path = CommandLine.arguments[1]
unlink(path)
let fd = socket(AF_UNIX, SOCK_STREAM, 0)
guard fd >= 0 else { perror("worker socket"); exit(10) }
var addr = sockaddr_un()
addr.sun_family = sa_family_t(AF_UNIX)
let bytes = Array(path.utf8)
guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { exit(11) }
withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
    ptr.withMemoryRebound(to: UInt8.self, capacity: bytes.count + 1) { dst in
        for (i, b) in bytes.enumerated() { dst[i] = b }
        dst[bytes.count] = 0
    }
}
let bindRes = withUnsafePointer(to: &addr) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
    }
}
guard bindRes == 0 else { perror("worker bind"); exit(12) }
guard listen(fd, 4) == 0 else { perror("worker listen"); exit(13) }
print("READY")
fflush(stdout)
let client = accept(fd, nil, nil)
guard client >= 0 else { exit(14) }
var buf = [UInt8](repeating: 0, count: 256)
let n = read(client, &buf, buf.count)
let body = #"{"status":"ok"}"#
let reply = "HTTP/1.1 200 OK\\r\\nContent-Type: application/json\\r\\nContent-Length: \\(body.utf8.count)\\r\\nConnection: close\\r\\n\\r\\n\\(body)"
_ = reply.withCString { write(client, $0, strlen($0)) }
close(client)
close(fd)
unlink(path)
exit(n > 0 ? 0 : 15)
''')

        (t / 'probe-host.swift').write_text('''
import Darwin
import Foundation

// 1. Confirm TCP loopback bind is DENIED by Zirmeto.entitlements (no network.server).
let tcpFD = socket(AF_INET, SOCK_STREAM, 0)
guard tcpFD >= 0 else { exit(20) }
var tcpAddr = sockaddr_in()
tcpAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
tcpAddr.sin_family = sa_family_t(AF_INET)
tcpAddr.sin_port = 0
tcpAddr.sin_addr.s_addr = inet_addr("127.0.0.1")
let tcpBind = withUnsafePointer(to: &tcpAddr) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        bind(tcpFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
    }
}
let tcpErrno = errno
close(tcpFD)
guard tcpBind != 0 else {
    fputs("FAIL: TCP loopback bind unexpectedly succeeded under product sandbox\\n", stderr)
    exit(21)
}

// 2. Confirm bundled llama-server runs inside the inherited sandbox.
let llamaURL = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/llama-server")
let llamaProc = Process()
llamaProc.executableURL = llamaURL
llamaProc.arguments = ["--version"]
let llamaPipe = Pipe()
llamaProc.standardOutput = llamaPipe
llamaProc.standardError = llamaPipe
try llamaProc.run()
llamaProc.waitUntilExit()
guard llamaProc.terminationStatus == 0 else {
    let out = String(decoding: llamaPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    fputs("FAIL: llama-server --version failed (\\(llamaProc.terminationStatus)): \\(out)\\n", stderr)
    exit(22)
}

// 3. Confirm AF_UNIX HTTP/1.1 IPC between sandboxed parent and sandbox-inheriting child works.
let sockPath = (NSTemporaryDirectory() as NSString).appendingPathComponent("l-probe.sock")
let workerURL = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/uds-worker")
let worker = Process()
worker.executableURL = workerURL
worker.arguments = [sockPath]
let readyPipe = Pipe()
worker.standardOutput = readyPipe
try worker.run()
let ready = String(decoding: readyPipe.fileHandleForReading.readData(ofLength: 6), as: UTF8.self)
guard ready.contains("READY") else { exit(23) }

let fd = socket(AF_UNIX, SOCK_STREAM, 0)
guard fd >= 0 else { exit(24) }
var addr = sockaddr_un()
addr.sun_family = sa_family_t(AF_UNIX)
let bytes = Array(sockPath.utf8)
withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
    ptr.withMemoryRebound(to: UInt8.self, capacity: bytes.count + 1) { dst in
        for (i, b) in bytes.enumerated() { dst[i] = b }
        dst[bytes.count] = 0
    }
}
let connRes = withUnsafePointer(to: &addr) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
    }
}
guard connRes == 0 else { perror("host connect"); exit(25) }
let req = "GET /health HTTP/1.1\\r\\nHost: localhost\\r\\nConnection: close\\r\\n\\r\\n"
_ = req.withCString { write(fd, $0, strlen($0)) }
var buf = [UInt8](repeating: 0, count: 512)
let n = read(fd, &buf, buf.count)
close(fd)
worker.waitUntilExit()
let response = String(decoding: buf.prefix(max(0, n)), as: UTF8.self)
guard worker.terminationStatus == 0, response.contains("200 OK"), response.contains(#""status":"ok""#) else {
    fputs("FAIL: unexpected AF_UNIX response: \\(response)\\n", stderr)
    exit(26)
}
print("PASS product-sandbox: tcpBindDeniedErrno=\\(tcpErrno) llamaServerOK=true unixSocketHTTP=200")
''')

        subprocess.run(['swiftc', str(t / 'uds-worker.swift'), '-o', str(macos / 'uds-worker')], check=True)
        subprocess.run(['swiftc', str(t / 'probe-host.swift'), '-o', str(macos / 'probe-host')], check=True)
        shutil.copy2(llama_src, macos / 'llama-server')

        worker_ent = ROOT / 'Whistle/worker.entitlements'
        app_ent = ROOT / 'Zirmeto/Zirmeto.entitlements'

        for name in ['uds-worker', 'llama-server']:
            subprocess.run([
                'codesign', '--force', '--sign', '-', '--options', '0', '--timestamp=none',
                '-i', f'io.codemyriad.zirmeto.{name}',
                '--entitlements', str(worker_ent),
                str(macos / name),
            ], check=True, capture_output=True)
            verify_entitlements(macos / name, worker_ent)

        subprocess.run([
            'codesign', '--force', '--sign', '-', '--options', '0', '--timestamp=none',
            '-i', 'io.codemyriad.zirmeto.llama-sandbox-probe',
            '--entitlements', str(app_ent),
            str(app),
        ], check=True, capture_output=True)
        verify_entitlements(app, app_ent)

        # Run with a clean PATH (no Homebrew) to verify zero Homebrew reliance.
        clean_env = {'PATH': '/usr/bin:/bin', 'HOME': os.environ.get('HOME', '')}
        res = subprocess.run([str(macos / 'probe-host')], env=clean_env, capture_output=True, text=True, timeout=30)
        assert res.returncode == 0, (res.returncode, res.stdout, res.stderr)
        print(res.stdout.strip())


if __name__ == '__main__':
    main()
