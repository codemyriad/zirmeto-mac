// SPDX-License-Identifier: GPL-3.0-or-later
// Actual app + Chromium extension/native messaging on disposable hosted Macs only.
import assert from 'node:assert/strict';
import {spawn, execFileSync} from 'node:child_process';
import {mkdir, mkdtemp, readFile, writeFile, stat, rm} from 'node:fs/promises';
import {attachNativeLog} from './extension-native-log.mjs';
import {enableFixtureSite} from '../browser-protocol/tests/support/enable-fixture-site.mjs';
import {EventEmitter} from 'node:events';
import {waitForChange} from './wait-for-change.mjs';
import http from 'node:http';
import path from 'node:path';
import os from 'node:os';
import {fileURLToPath} from 'node:url';

assert.equal(process.env.GITHUB_ACTIONS, 'true');
assert.equal(process.env.RUNNER_ENVIRONMENT, 'github-hosted', 'Never run on a user desktop');
const {chromium} = await import(process.env.PLAYWRIGHT_MODULE || '../BrowserExtension/tests/node_modules/playwright/index.mjs');
const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const source = path.resolve(process.argv[2]), output = path.resolve(process.argv[3]);
const base = await mkdtemp(path.join(root, 'build/browser-background-return-'));
const app = path.join(base, 'Installed Zirmeto.app');
const profile = path.join(os.userInfo().homedir, 'Library/Application Support/Google/Chrome for Testing');
const controlRoot = path.join(os.userInfo().homedir, 'Library/Containers/io.codemyriad.zirmeto/Data/tmp', path.basename(base), 'control');
// D52 (protocol #24): a different call address is a new call that ends the old
// capture. The return path therefore reloads the same address; the returning
// document holds its call until the test releases it after the app's fallback.
const pageBody = returning => `<!doctype html><title>D33 real call</title><body>Generated WebRTC call<script>
window.generatedCallConnected = (async () => {
 ${returning ? "await fetch('/go');" : ''}
 const context = new AudioContext();
 const micStream = await navigator.mediaDevices.getUserMedia({audio:true});
 const micSource = context.createMediaStreamSource(micStream);
 const micMute = context.createGain(); micMute.gain.value = 0;
 micSource.connect(micMute);
 const oscillator = context.createOscillator();
 oscillator.frequency.value = ${returning ? 660 : 880};
 const output = context.createMediaStreamDestination(); micMute.connect(output); oscillator.connect(output); oscillator.start(); await context.resume();
 const sender = new RTCPeerConnection(), receiver = new RTCPeerConnection();
 const audioStart = {time:context.currentTime,wall:performance.now()};
 window.generatedCall = {context,micStream,micSource,micMute,oscillator,output,sender,receiver,audioStart};
 sender.addTrack(output.stream.getAudioTracks()[0]);
 receiver.ontrack = async event => { const audio = document.createElement('audio'); audio.muted = true; audio.srcObject = new MediaStream([event.track]); document.body.append(audio); await audio.play(); };
 const gathered = async pc => { if (pc.iceGatheringState !== 'complete') await new Promise(resolve => pc.addEventListener('icegatheringstatechange', () => { if (pc.iceGatheringState === 'complete') resolve(); })); };
 await sender.setLocalDescription(await sender.createOffer()); await gathered(sender);
 await receiver.setRemoteDescription(sender.localDescription); await receiver.setLocalDescription(await receiver.createAnswer()); await gathered(receiver);
 await sender.setRemoteDescription(receiver.localDescription);
 await new Promise((resolve,reject) => {
  const changed = () => {
   const state = receiver.connectionState;
   if (!['connected','failed','closed'].includes(state)) return;
   receiver.removeEventListener('connectionstatechange',changed);
   if (state === 'connected') resolve();
   else reject(new Error('Generated receiver ' + state));
  };
  receiver.addEventListener('connectionstatechange',changed);
  changed();
 });
 return {connected:true};
})().catch(error => {
 window.callError = String(error);
 return {connected:false,error:window.callError};
});
</script>`;
let returning = false, released = false;
const held = [];
const server = http.createServer((request,response) => {
 if (request.url === '/go') {
  // Long-poll: answered only when the test releases the returning call.
  if (released) { response.writeHead(200); response.end('go'); } else held.push(response);
  return;
 }
 response.writeHead(200, {'Content-Type':'text/html','Cache-Control':'no-store'}); response.end(pageBody(returning));
});
const release = () => { released = true; for (const response of held.splice(0)) { response.writeHead(200); response.end('go'); } };
await new Promise(resolve => server.listen(0,'127.0.0.1',resolve));
const url = `http://127.0.0.1:${server.address().port}`;
let ownsProfile = false, context, child, stderr = '', stdout = '', exited = false, closed = false, exitCode;
const phases = new Map();
const changes = new EventEmitter();
const wait = (predicate, message, timeout=45000) => waitForChange({
 predicate, timeout,
 subscribe: listener => { changes.on('change',listener); return () => changes.off('change',listener); },
 failure: () => closed || exitCode === -1
  ? new Error(`${message}: app finished (${exitCode})\n${stderr}\n${stdout}`) : null,
 diagnostic: () => `${message}\n${stderr}\n${stdout}`
});
const connected = async page => {
 try {
  const result = await page.evaluate(async () => {
   let hangGuard;
   try {
    return await Promise.race([
     window.generatedCallConnected,
     new Promise((_,reject) => {
      hangGuard = setTimeout(() => reject(new Error('Generated receiver did not connect')),30000);
     })
    ]);
   } finally {
    clearTimeout(hangGuard);
   }
  });
  assert.equal(result?.connected,true,result?.error ?? 'Generated call did not start');
 } catch(error) {
  const diagnostic=await page.evaluate(() => ({error:window.callError,
   context:window.generatedCall?.context.state,
   peers:['sender','receiver'].map(key => {
    const peer=window.generatedCall?.[key];
    return {key,connection:peer?.connectionState,ice:peer?.iceConnectionState,gathering:peer?.iceGatheringState,
     localCandidates:(peer?.localDescription?.sdp.match(/^a=candidate:/gm)||[]).length,
     remoteCandidates:(peer?.remoteDescription?.sdp.match(/^a=candidate:/gm)||[]).length};
   })})).catch(() => ({pageUnavailable:true}));
  stderr+='Generated call diagnostics: '+JSON.stringify(diagnostic)+'\n';
  console.error('Generated call diagnostics',JSON.stringify(diagnostic));
  throw error;
 }
};
try {
 await assert.rejects(stat(profile), {code:'ENOENT'}, 'Requires a fresh disposable profile');
 await mkdir(profile,{recursive:true}); ownsProfile=true;
 await mkdir(controlRoot,{recursive:true,mode:0o700});
 await mkdir(path.dirname(output),{recursive:true});
 execFileSync('ditto',[source,app]);
 execFileSync('codesign',['--verify','--deep','--strict',app]);
 const env = {...process.env,ZIRMETO_CONTROL_PIPE_ROOT:controlRoot,ZIRMETO_HOSTED_SCREENSHOTS:'1'};
 const chromiumApp = chromium.executablePath().split('/Contents/')[0];
 execFileSync('/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister',['-f',chromiumApp]);
 context = await chromium.launchPersistentContext(profile,{
  channel:'chromium',headless:true,env,
  args:[`--disable-extensions-except=${root}/BrowserExtension`,`--load-extension=${root}/BrowserExtension`,'--autoplay-policy=no-user-gesture-required','--allow-loopback-in-peer-connection','--disable-features=WebRtcHideLocalIpsWithMdns','--use-fake-device-for-media-stream','--use-fake-ui-for-media-stream']
 });
 const worker = context.serviceWorkers()[0] || await context.waitForEvent('serviceworker');
 assert.equal(new URL(worker.url()).host,'pcafdaahfhjiolfpfnlhmljfgoabbaij');
 // D66 mac-P0-1: the one still-active flake is "Same Chromium transport did not restore after
 // navigation". Diagnostics only (no retry, the bounds unchanged): every native connect and
 // disconnect (with lastError) the extension makes, its worker errors, and every service
 // worker start or close, collected in Node so they survive the worker closing.
 const nativeLog = attachNativeLog(context);
 await nativeLog.ready;
 // Sample progress from the context's start to the failure, without an added
 // diagnostic wait. The rate is logged to explain failures under host load.
 const renderRate = async page => page.evaluate(() => {
  const call = window.generatedCall;
  if (!call) return null;
  const {context,audioStart} = call;
  const elapsedMs = performance.now()-audioStart.wall;
  const audioSeconds = context.currentTime-audioStart.time;
  return {state:context.state,sampleRate:context.sampleRate,
   elapsedMs,renderedFrames:Math.round(audioSeconds*context.sampleRate),
   rate:elapsedMs>0 ? audioSeconds*1000/elapsedMs : null};
 }).catch(error => ({unavailable:String(error)}));
 // Written on a pass too (a baseline for the next failure); printed only on a failure.
 const saveExtensionLog = () => writeFile(output+'.extension.json',JSON.stringify({events:nativeLog.events},null,1)+'\n').catch(() => {});
 const extensionDiagnostics = async () => {
  const text = JSON.stringify({events:nativeLog.events,pageAudio:await renderRate(page)});
  console.error('Extension diagnostics: '+text);
  stderr += 'Extension diagnostics: '+text+'\n';
  await saveExtensionLog();
 };
 await enableFixtureSite(context,'pcafdaahfhjiolfpfnlhmljfgoabbaij',url);
 const page = await context.newPage();
 page.on('pageerror',error => {stderr+='Page error: '+error.message+'\n';});
 await page.goto(url);
 await connected(page);
 child = spawn(path.join(app,'Contents/MacOS/Zirmeto'),['--browser-return-self-test','--fixture-library-recording',
  '-ZirmetoCaptureID',crypto.randomUUID(),'-ZirmetoDiskFree',String(20*2**30),'-ZirmetoDiskTotal',String(100*2**30),'-ApplePersistenceIgnoreState','YES'],{env,detached:true});
 child.stdout.on('data',data => {
  stdout+=data;
  for (const line of stdout.split('\n').slice(0,-1)) {
   try { const report=JSON.parse(line); if(report.phase) phases.set(report.phase,report); } catch {}
  }
  changes.emit('change');
 });
 child.stderr.on('data',data => {stderr+=data;});
 child.on('error',error => {stderr+=String(error); exited=true; exitCode=-1; changes.emit('change');});
 child.on('exit',code => {exited=true; exitCode=code; changes.emit('change');});
 // A phase may still be buffered when exit fires. Fail missing phases only
 // after close, when both output streams have drained.
 child.on('close',() => {closed=true; changes.emit('change');});
 try {
  await wait(() => phases.has('connected'),'Browser companion did not connect',95000);
  await wait(() => phases.has('recording'),'No real app-owned browser recording');
 } catch (error) { await extensionDiagnostics(); throw error; }
 // Reload the same call address: the old document unloads and the new one
 // keeps its call silent until the app has fallen back to computer sound.
 returning = true;
 await page.reload();
 try { await wait(() => phases.has('fallback'),'App did not start fallback after the old document unloaded'); }
 catch (error) { await extensionDiagnostics(); throw error; }
 release();
 await connected(page);
 try { await wait(() => phases.has('restored'),'App did not restore real browser PCM'); }
 catch (error) { await extensionDiagnostics(); throw error; }
 assert.equal(phases.get('recording').id,phases.get('fallback').id);
 assert.equal(phases.get('recording').id,phases.get('restored').id);
 await page.close();
 await wait(() => phases.has('complete'),'Closing the real tab did not persist its terminal event');
 await wait(() => exited,'App did not finish cleanly');
 assert.equal(exitCode,0,stderr);
 const report=phases.get('complete');
 for(const key of ['sameFolder','realPageLifecycle','systemFallback','freshBrowserSpan','browserMeRestored','nativeInputsGenerated']) assert.equal(report[key],true,key);
 // D66 mac-P0-1: whether the original transport survived the navigation, or died and was resumed
 // (D52.4): reported, not asserted, so how often it dies becomes visible without failing a run
 // that recovered as designed.
 assert.equal(typeof report.originalTransport,'boolean','originalTransport');
 if (!report.originalTransport) console.log('::warning title=Browser return::The Chromium transport died on navigation and the recording resumed on a new one (D52.4)');
 await saveExtensionLog();
 assert.equal(report.endReason,'tabClosed'); assert.equal(report.audioDevicesOpened,false);
 report.realChromium=true; report.realExtension=true; report.nativeArchitecture=os.arch();
 await writeFile(output,JSON.stringify(report,null,2)+'\n');
 console.log('PASS real Chromium navigation → app-owned system fallback → original transport/new browser span → tabClosed, same folder and uninterrupted mic');
} finally {
 await mkdir(path.dirname(output),{recursive:true});
 await writeFile(output+'.stderr.txt',stderr); await writeFile(output+'.stdout.txt',stdout);
 if(child && !exited) {try {process.kill(-child.pid,'SIGKILL');} catch {}}
 await context?.close(); server.closeAllConnections(); server.close();
 if(ownsProfile) await rm(profile,{recursive:true,force:true});
 await rm(path.dirname(controlRoot),{recursive:true,force:true});
 await rm(base,{recursive:true,force:true});
}
