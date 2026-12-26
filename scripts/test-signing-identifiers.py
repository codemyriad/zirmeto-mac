#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Sign generated fixture code and inspect it; never launch an app or helper."""
import hashlib
import json
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent.parent
PROFILES = {'':'Zirmeto/Zirmeto.entitlements','.quicklook':'QuickLook/ZirmetoQuickLook.entitlements',
    '.browser-setup':'BrowserSetup/BrowserSetup.entitlements','.models':'ModelDownloads/ModelDownloads.entitlements',
    '.parakeet-worker':'Whistle/worker.entitlements',
    '.cohere-worker':'Whistle/worker.entitlements','.llama-server':'Whistle/worker.entitlements'}

class SigningIdentifiersTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        # Sign once, then give every mutation/check a separate writable bundle.
        temporary = tempfile.TemporaryDirectory(prefix='zirmeto-signing-template-')
        cls.addClassCleanup(temporary.cleanup)
        fixture = cls()
        fixture.root = Path(temporary.name)
        fixture.buildFixture()
        cls.template = fixture.app

    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix='zirmeto-signing-contract-')
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.app = self.root/'Fixture.app'
        shutil.copytree(type(self).template, self.app)

    def buildFixture(self):
        source = self.root/'fixture.c'; source.write_text('int main(void) { return 0; }\n')
        self.binary = self.root/'fixture'
        subprocess.run(['clang', str(source), '-o', str(self.binary)], check=True, capture_output=True)
        self.app = self.root/'Fixture.app'
        self.bundles = [('', ''), ('Contents/PlugIns/ZirmetoQuickLook.appex', '.quicklook'),
            ('Contents/XPCServices/ZirmetoBrowserSetup.xpc', '.browser-setup'),
            ('Contents/XPCServices/ZirmetoModelDownloads.xpc', '.models')]
        for relative, suffix in self.bundles:
            bundle = self.app/relative; macos = bundle/'Contents/MacOS'; macos.mkdir(parents=True)
            (macos/'Fixture').write_bytes(self.binary.read_bytes())
            (bundle/'Contents/Info.plist').write_bytes(plistlib.dumps(dict(CFBundleExecutable='Fixture',
                CFBundleIdentifier='io.codemyriad.zirmeto'+suffix, CFBundlePackageType='APPL' if not relative else 'XPC!')))
        for name in ['browser-host','control-host','parakeet-worker','cohere-worker']:
            path = self.app/'Contents/MacOS'/('zirmeto-'+name)
            path.write_bytes(self.binary.read_bytes()); self.sign(path, 'io.codemyriad.zirmeto.'+name)
        llama_path = self.app/'Contents/MacOS/llama-server'
        llama_path.write_bytes(self.binary.read_bytes()); self.sign(llama_path, 'io.codemyriad.zirmeto.llama-server')
        for engine, names in [('Whistle',['libonnxruntime.1.23.2.dylib']),
                              ('Parakeet',['libsherpa-onnx-c-api.dylib','libonnxruntime.dylib']),
                              ('Cohere',['libtranscribe.dylib']),
                              ('Llama',[])]:
            resources = self.app/'Contents/Resources'/engine; resources.mkdir(parents=True)
            frameworks = self.app/'Contents/Frameworks'; frameworks.mkdir(exist_ok=True)
            paths = [] if engine == 'Whistle' else [self.app/'Contents/MacOS'/('llama-server' if engine == 'Llama' else 'zirmeto-'+engine.lower()+'-worker')]
            for name in names:
                path = frameworks/name; path.write_bytes(self.binary.read_bytes());self.sign(path,name);paths.append(path)
            if engine == 'Whistle':
                path = resources/'silero_vad.onnx';path.write_bytes(b'generated public fixture');paths.append(path)
            (resources/'bundle-sha256.json').write_text(json.dumps({p.name:hashlib.sha256(p.read_bytes()).hexdigest() for p in paths}))
        info_file = self.app/'Contents/Info.plist'
        info = plistlib.loads(info_file.read_bytes()); info['CFBundleIconName'] = 'AppIcon'
        info_file.write_bytes(plistlib.dumps(info))
        subprocess.run(['python3',str(ROOT/'scripts/bundle-companion-page.py'),str(self.app/'Contents/Resources/Zirmeto.html')],check=True,capture_output=True)
        (self.app/'Contents/Resources/Assets.car').write_bytes(b'generated catalog fixture')
        (self.app/'Contents/Resources/AppIcon.icns').write_bytes(b'icns\x00\x00\x00\x08')
        for relative, suffix in reversed(self.bundles):
            self.sign(self.app/relative, 'io.codemyriad.zirmeto'+suffix)
    def sign(self, path, identifier, override=None):
        command=['codesign','--force','--sign','-','--timestamp=none','--options','runtime','-i',identifier]
        suffix=identifier.removeprefix('io.codemyriad.zirmeto')
        profile=override or (ROOT/PROFILES[suffix] if suffix in PROFILES else None)
        if profile:command+=['--entitlements',str(profile)]
        subprocess.run(command+[str(path)],check=True,capture_output=True)
    def inspect(self, strict=False):
        command=['python3',str(ROOT/'scripts/check-signing-identifiers.py'),str(self.app)]
        if strict:command.append('--require-hardened-runtime')
        return subprocess.run(command,capture_output=True,text=True)
    def testValidFinishedBundle(self):
        result = self.inspect(strict=True);self.assertEqual(result.returncode,0,result.stderr)
    def testUnrenderedCompanionPageIsRejected(self):
        (self.app/'Contents/Resources/Zirmeto.html').write_text('<title>{{app.name}}</title>')
        result=self.inspect();self.assertNotEqual(result.returncode,0);self.assertIn('Unrendered companion page',result.stderr)
    def testWrongHelperSigningIdentifierIsRejected(self):
        self.sign(self.app/'Contents/MacOS/zirmeto-browser-host','com.example.unrelated')
        result=self.inspect();self.assertNotEqual(result.returncode,0);self.assertIn('com.example.unrelated',result.stderr)
    def testChangedWorkerBytesInvalidateRecordedHash(self):
        worker=self.app/'Contents/MacOS/zirmeto-cohere-worker'
        with worker.open('ab') as stream:stream.write(b'changed after build')
        result=self.inspect();self.assertNotEqual(result.returncode,0);self.assertIn('signed bytes changed',result.stderr)
    def testBundledCohereWeightsAreRejected(self):
        weights=self.app/'Contents/Resources/Cohere/cohere-transcribe-2.0-nano-Q4_K_M.gguf'
        weights.write_bytes(b'dummy weights')
        result=self.inspect();self.assertNotEqual(result.returncode,0);self.assertIn('must not be bundled',result.stderr)
    def testRetiredWhistleModelIsRejected(self):
        whistle=self.app/'Contents/Resources/Whistle/whistle.cact'
        whistle.write_bytes(b'retired')
        result=self.inspect();self.assertNotEqual(result.returncode,0);self.assertIn('retired Whistle artifact',result.stderr)
    def testAdHocRuntimePolicyAndStrictFlagCheck(self):
        service=self.app/'Contents/XPCServices/ZirmetoModelDownloads.xpc'
        subprocess.run(['codesign','--force','--sign','-','--timestamp=none','--options','0',
            '-i','io.codemyriad.zirmeto.models','--entitlements',str(ROOT/'ModelDownloads/ModelDownloads.entitlements'),str(service)],check=True,capture_output=True)
        result=self.inspect();self.assertEqual(result.returncode,0,result.stderr)
        result=self.inspect(strict=True);self.assertNotEqual(result.returncode,0);self.assertIn('missing hardened runtime',result.stderr)
    def testInjectedTestingEntitlementsAreRejected(self):
        profile=plistlib.loads((ROOT/'Zirmeto/Zirmeto.entitlements').read_bytes())
        profile['com.apple.security.temporary-exception.files.absolute-path.read-only']=['/']
        profile['com.apple.security.temporary-exception.mach-lookup.global-name']=['com.apple.testmanagerd']
        file=self.root/'test-exceptions.plist';file.write_bytes(plistlib.dumps(profile))
        self.sign(self.app,'io.codemyriad.zirmeto',override=file)
        result=self.inspect();self.assertNotEqual(result.returncode,0);self.assertIn('Product entitlements differ',result.stderr)
    def testNativeHostIdentityDoesNotPermitTestingExceptions(self):
        profile={'com.apple.application-identifier':'io.codemyriad.zirmeto.browser-host'}
        file=self.root/'host.plist';file.write_bytes(plistlib.dumps(profile))
        host=self.app/'Contents/MacOS/zirmeto-browser-host'
        self.sign(host,'io.codemyriad.zirmeto.browser-host',override=file)
        result=self.inspect();self.assertEqual(result.returncode,0,result.stderr)
        profile['com.apple.security.temporary-exception.files.absolute-path.read-only']=['/']
        file.write_bytes(plistlib.dumps(profile));self.sign(host,'io.codemyriad.zirmeto.browser-host',override=file)
        result=self.inspect();self.assertNotEqual(result.returncode,0);self.assertIn('Product entitlements differ',result.stderr)
    def testXcodeProductSigningSettings(self):
        result=subprocess.run(['xcodebuild','-showBuildSettings','-json','-project',str(ROOT/'Zirmeto.xcodeproj'),'-alltargets'],
            check=True,capture_output=True,text=True,timeout=90)
        expected={'Zirmeto':'','ZirmetoQuickLook':'.quicklook','ZirmetoBrowserSetup':'.browser-setup',
            'ZirmetoModelDownloads':'.models','ZirmetoBrowserHost':'.browser-host','ZirmetoControlHost':'.control-host',
            'ZirmetoParakeetWorker':'.parakeet-worker','ZirmetoCohereWorker':'.cohere-worker','ZirmetoWindowScreenshots':'.screenshots'}
        found=set()
        for entry in json.loads(result.stdout):
            name=entry['target'];settings=entry['buildSettings']
            if name not in expected:continue
            found.add(name);self.assertEqual(settings['PRODUCT_BUNDLE_IDENTIFIER'],'io.codemyriad.zirmeto'+expected[name])
            self.assertEqual(settings['ENABLE_HARDENED_RUNTIME'],'NO' if name=='ZirmetoWindowScreenshots' else 'YES',name)
            self.assertEqual(settings['CODE_SIGN_INJECT_BASE_ENTITLEMENTS'],'YES' if name=='ZirmetoWindowScreenshots' else 'NO',name)
            self.assertIn('--timestamp',settings['OTHER_CODE_SIGN_FLAGS'],name)
            if name in ['ZirmetoBrowserHost','ZirmetoControlHost','ZirmetoParakeetWorker','ZirmetoCohereWorker']:
                self.assertIn('-i '+settings['PRODUCT_BUNDLE_IDENTIFIER'],settings['OTHER_CODE_SIGN_FLAGS'],name)
            if name in ['ZirmetoBrowserHost','ZirmetoControlHost']:
                self.assertEqual(plistlib.loads((ROOT/settings['CODE_SIGN_ENTITLEMENTS']).read_bytes()),{})
        self.assertEqual(found,set(expected))
        override=subprocess.run(['xcodebuild','-showBuildSettings','-json','-project',str(ROOT/'Zirmeto.xcodeproj'),
            '-alltargets','ZIRMETO_APP_HARDENED_RUNTIME=NO'],check=True,capture_output=True,text=True,timeout=90)
        for entry in json.loads(override.stdout):
            name=entry['target']
            if name in expected:self.assertEqual(entry['buildSettings']['ENABLE_HARDENED_RUNTIME'],
                'NO' if name in ['Zirmeto','ZirmetoWindowScreenshots'] else 'YES',name)
    def testWrongServiceBundleIdentifierIsRejected(self):
        path=self.app/'Contents/XPCServices/ZirmetoModelDownloads.xpc/Contents/Info.plist'
        info=plistlib.loads(path.read_bytes());info['CFBundleIdentifier']='com.example.unrelated';path.write_bytes(plistlib.dumps(info))
        result=self.inspect();self.assertNotEqual(result.returncode,0);self.assertIn('com.example.unrelated',result.stderr)

if __name__ == '__main__':
    unittest.main()
