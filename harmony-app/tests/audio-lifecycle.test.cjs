/* Host-side deterministic timing tests of the real ArkTS implementations, with only
 * AudioKit/sherpa replaced. Not a substitute for an HAP/device test. Node >= 22.13. */
const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { stripTypeScriptTypes } = require('node:module');
function load(file, type, deps) {
  const raw = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/', file + '.ets'), 'utf8');
  const ts = raw.replace(/^import\b[\s\S]*?;[^\S\r\n]*(?:\r?\n|$)/gm, '').replace(/^export /gm, '');
  return Function(...Object.keys(deps), stripTypeScriptTypes(ts) + '\nreturn ' + type)(...Object.values(deps));
}
function gate() {
  let resolve, reject;
  const promise = new Promise((r, j) => { resolve = r; reject = j; });
  return { promise, resolve, reject };
}
const tick = () => new Promise(r => setImmediate(r));
const log = { warn() {}, info() {}, error() {} };
class Port {
  starts = 0; stops = 0; releases = 0; callbacks = {};
  on(k, f) { this.callbacks[k] = f; }
  off(k) { delete this.callbacks[k]; if (this.throwOff) throw Error('off'); }
  async start() { this.starts++; if (this.throwStart) throw Error('start'); }
  async stop() { this.stops++; if (this.throwStop) throw Error('stop'); }
  async release() { this.releases++; }
  setSpeed() {}
}
function rig({ cap = async () => new Port(), rend = async () => new Port() } = {}) {
  const audio = {
    getAudioManager: () => ({ getRoutingManager: () => ({ getDevicesSync: () => [] }) }),
    AudioSamplingRate: {}, AudioChannel: {}, AudioSampleFormat: {}, AudioEncodingType: {}, SourceType: {},
    DeviceFlag: {}, StreamUsage: {}, AudioDataCallbackResult: { INVALID: -1, VALID: 0 },
    createAudioCapturer: cap, createAudioRenderer: rend
  };
  const Route = load('system/AudioRouteController', 'AudioRouteController', { audio, canIUse: () => false, hilog: log });
  const cfg = class {};
  const TTS = load('ai/TtsEngine', 'TtsEngine', { hilog: log, TtsInput: cfg,
    OfflineTtsKokoroModelConfig: cfg, OfflineTtsModelConfig: cfg, OfflineTtsConfig: cfg, OfflineTts: cfg });
  return { route: new Route(), tts: new TTS() };
}
const en = { code: 'en', supportsTts: true };
function model(generate) { return { numSpeakers: 103, sampleRate: 24000, generateAsync: generate }; }
test('double start owns one mic; stale readData cannot bridge restart or voiceprint enrollment', async () => {
  const created = gate(), ports = [new Port(), new Port()]; let calls = 0, frames = 0;
  const { route } = rig({ cap: async () => { const n = calls++; if (!n) await created.promise; return ports[n]; } });
  const a = route.startCapture(() => frames++), b = route.startCapture(() => assert.fail('duplicate subscriber'));
  await tick(); assert.equal(calls, 1); created.resolve();
  assert.deepEqual(await Promise.all([a,b]), [true,true]);
  const old = ports[0].callbacks.readData;
  old(new ArrayBuffer(2)); assert.equal(frames,1);
  assert.equal((await route.recordClip(1, () => {})).length, 0);
  assert.equal(ports[0].releases,0);
  await route.stopCapture(); assert.equal(ports[0].releases,1);
  assert.equal(await route.startCapture(() => frames++),true);
  old(new ArrayBuffer(2)); assert.equal(frames,1);
  ports[1].callbacks.readData(new ArrayBuffer(2)); assert.equal(frames,2);
  await route.stopCapture();
});
test('stop during creation invalidates pending start; a restart waits for old native cleanup', async () => {
  const created = gate(), caps = [new Port(), new Port()]; let calls = 0, oldFrames = 0;
  const { route } = rig({ cap: async () => { const n=calls++; if (!n) await created.promise; return caps[n]; } });
  const a=route.startCapture(() => oldFrames++); await tick();
  const stop=route.stopCapture(); const b=route.startCapture(() => {}); await tick(); assert.equal(calls,1);
  created.resolve(); assert.equal(await a,false); await stop; assert.equal(await b,true);
  assert.equal(caps[0].starts,0); assert.equal(caps[0].releases,1); assert.equal(oldFrames,0);
  await route.stopCapture(); assert.equal(caps[1].releases,1);
});
test('start/off/stop failures still attempt exactly one release and allow recovery', async () => {
  const caps = [new Port(),new Port(),new Port()]; caps[0].throwStart=true; caps[1].throwOff=true; caps[1].throwStop=true;
  let next=0; const {route}=rig({cap:async()=>caps[next++]});
  assert.equal(await route.startCapture(()=>{}),false); assert.equal(caps[0].releases,1);
  assert.equal(await route.startCapture(()=>{}),true); await route.stopCapture();
  assert.equal(caps[1].stops,1); assert.equal(caps[1].releases,1);
  assert.equal(await route.startCapture(()=>{}),true); await route.stopCapture();
});
test('cancelling during renderer creation returns before native resolves and cleans late renderer', { timeout: 2000 }, async()=>{
  const delayed=gate(), old=new Port(), fresh=new Port(); let n=0;
  const {route,tts}=rig({rend:async()=>n++ ? fresh : delayed.promise});
  let generated=0; tts.kokoroTts=model(async()=>{generated++; return {samples:new Float32Array([1])};});
  const task=tts.streamSynthesizeAndPlay('hello',en,1,route); await tick(); route.abortPlayback();
  assert.equal(await task,false); assert.equal(generated,0);
  const next=tts.previewVoice({sid:1,sampleText:'fresh'},1,route); await tick();
  delayed.resolve(old); await tick(); assert.equal(old.starts,0); assert.equal(old.releases,1);
  fresh.callbacks.writeData(new ArrayBuffer(2)); assert.equal(await next,true); assert.equal(fresh.releases,1);
});
test('muting without a further writeData settles queue and rejects late samples after new preview', {timeout:2000},async()=>{
  let oldInput, generations=0, created=0; const synth=gate(), first=new Port(), fresh=new Port(); first.throwOff=true; first.throwStop=true;
  const {route,tts}=rig({rend:async()=>created++ ? fresh:first});
  tts.kokoroTts=model(async input=>{ if(generations++===0){ oldInput=input; input.callback({samples:new Float32Array(256)});return synth.promise; } return {samples:new Float32Array([1])};});
  const a=tts.streamSynthesizeAndPlay('first',en,1,route); await tick(); await tick();
  first.callbacks.writeData(new ArrayBuffer(64)); route.abortPlayback();
  assert.equal(await a,false); assert.equal(first.releases,1);
  const next=tts.previewVoice({sid:1,sampleText:'second'},1,route); await tick();
  assert.equal(oldInput.callback({samples:new Float32Array(32)}),0);
  synth.resolve({samples:new Float32Array(64)}); await tick();
  assert.equal(first.starts,1); assert.equal(first.releases,1); assert.equal(fresh.starts,1);
  fresh.callbacks.writeData(new ArrayBuffer(2)); assert.equal(await next,true);
});
test('only attempted supported speech or preview, not initialization, signals unavailable model', async()=>{
  const {route,tts}=rig(); let calls=0; tts.setOnPlaybackModelPending(()=>calls++);
  await tts.initialize({isKindReady:()=>false}); assert.equal(calls,0);
  assert.equal(await tts.streamSynthesizeAndPlay('',en,1,route),false);
  assert.equal(await tts.streamSynthesizeAndPlay('bonjour',{code:'fr',supportsTts:false},1,route),false);
  assert.equal(calls,0);
  await tts.streamSynthesizeAndPlay('hello',en,1,route); assert.equal(calls,1);
  await tts.previewVoice({sid:1,sampleText:'hello'},1,route); assert.equal(calls,2);
});
test('automatic playback cannot preempt an explicit preview; a new manual replay can', {timeout:2000}, async()=>{
  let n=0, generated=0; const first=new Port(), replay=new Port();
  const {route,tts}=rig({rend:async()=>n++ ? replay:first});
  tts.kokoroTts=model(async()=>{generated++;return {samples:new Float32Array([1])};});
  const p=tts.previewVoice({sid:0,sampleText:'voice preview'},1,route);
  await tick(); assert.equal(first.starts,1);
  assert.equal(await tts.streamSynthesizeAndPlay('auto',en,1,route),false);
  assert.equal(n,1); assert.equal(generated,1); assert.equal(first.releases,0);
  const s=tts.streamSynthesizeAndPlay('manual',en,1,route,undefined,true);
  assert.equal(await p,false); await tick(); assert.equal(replay.starts,1);
  replay.callbacks.writeData(new ArrayBuffer(2)); assert.equal(await s,true);
});
test('cancelled UI operation does not wait for a hung device stop', {timeout:2000}, async()=>{
  const nativeStop=gate(), cap=new Port();
  cap.stop=async()=>{cap.stops++;await nativeStop.promise};
  const {route,tts}=rig({rend:async()=>cap});
  tts.kokoroTts=model(async()=>({samples:new Float32Array([1])}));
  const p=tts.streamSynthesizeAndPlay('first',en,1,route);
  await tick(); assert.equal(cap.starts,1);
  route.abortPlayback(); assert.equal(await p,false);
  nativeStop.resolve(); await tick(); assert.equal(cap.releases,1);
});
test('a failed mic release blocks the next native open until cleanup is confirmed', async()=>{
  const first=new Port(), next=new Port(); let releaseOK=false, count=0;
  first.release=async()=>{first.releases++;if(!releaseOK)throw Error('native mic still allocated')};
  const {route}=rig({cap:async()=>count++ ? next:first});
  assert.equal(await route.startCapture(()=>{}),true); await route.stopCapture();
  assert.equal(await route.startCapture(()=>{}),false); assert.equal(count,1);
  releaseOK=true;
  assert.equal(await route.startCapture(()=>{}),true); assert.equal(count,2); await route.stopCapture();
});
test('native completion fills only the missing tail; late JS chunks do not reopen input', {timeout:2000},async()=>{
  const out=new Port(), samples=new Float32Array([.25,.5,.75,1]);
  const {route,tts}=rig({rend:async()=>out});
  let onChunk;
  tts.kokoroTts=model(async input=>{
    onChunk=input.callback;
    input.callback({samples:samples.subarray(0,2)});
    return {samples};
  });
  const playback=tts.streamSynthesizeAndPlay('hello',en,1,route); await tick();
  assert.equal(onChunk({samples:samples.subarray(2)}),0);
  const pcm=new ArrayBuffer(8); out.callbacks.writeData(pcm);
  assert.deepEqual(Array.from(new Int16Array(pcm)),Array.from(samples,x=>Math.round(x*32767)));
  assert.equal(await playback,true); assert.equal(out.releases,1);
});
test('stop rejects if the OS confirms neither stop nor release; retry stop works without a restart', async()=>{
  let canRelease=false, frames=0, opens=0;
  const mic=new Port(); mic.throwStop=true;
  mic.release=async()=>{mic.releases++;if(!canRelease) throw Error('unreleased')};
  const {route}=rig({cap:async()=>{opens++;return mic}});
  assert.equal(await route.startCapture(()=>frames++),true);
  const late=mic.callbacks.readData;
  await assert.rejects(route.stopCapture(),/麦克风/);
  late(new ArrayBuffer(2)); assert.equal(frames,0); assert.equal(opens,1);
  canRelease=true;
  await route.stopCapture();
  assert.equal(mic.releases,2); assert.equal(mic.stops,2); assert.equal(opens,1);
  await route.stopCapture(); assert.equal(mic.releases,2);
});
