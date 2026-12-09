// Executes the production view model with a simulated device. Run with Node 24+.
const { test } = require('node:test');
const assert = require('node:assert/strict');
const { readFileSync } = require('node:fs');
const path = require('node:path');
const { stripTypeScriptTypes } = require('node:module');
const ets = path.resolve(__dirname, '../../entry/src/main/ets');
const read = p => readFileSync(path.join(ets, p), 'utf8');
const src = read('viewmodel/InterpreterState.ets').replace(/^import [\s\S]*?;\n/gm, '')
  .replace(/^@ObservedV2\s*$/gm, '').replace(/@Trace /g, '').replace('export class', 'class')
  .split('export const interpreterStore:')[0];
const dockSrc = read('ui/AcousticDockBar.ets');
const storeCode = stripTypeScriptTypes(src);
const deferred = () => { let done; const promise = new Promise(r => done = r); return {promise, done}; };
function make(bindings = {}) {
  const events = [], calls = new Map(), timers = new Map(); let serial = 0;
  const timer = cb => { timers.set(++serial, cb); return serial; };
  class Adapter {
    ready = true;
    static deleteBodyAlreadyRemoved(err) { return err.name === 'SessionDeleteIndexPending'; }
    async init() {} async initialize() {} isReady() { return this.ready; } getBackendLabel() { return this.ready ? 'ready' : 'invalid'; }
    setVoices() {} attach() {} setMainWindow() {} refreshStates() {} isKindReady() { return true; } getRouteInfo() { return {}; } release() {}
    cancelPendingCapture() {}
    setOnPlaybackModelPending(cb) { this.onPending = cb; } async previewVoice() { if (!this.ready) this.onPending(); return this.ready; }
    listSessions() { return []; } async saveString(k, v) { calls.set(k, v); }
    saveSession(id, _, __, ___, subs) { events.push(['save', id, subs.map(s => s.originalText)]); return {}; }
    deleteSession(id) { events.push(['delete', id]); return []; } loadSession() { return null; }
    async startSession(hooks) { events.push(['bg.start']); this.hooks = hooks; } async stopSession() { events.push(['bg.stop']); } async updatePlaybackState() {}
    async waitForInferenceIdle() {} async start(id) { events.push(['start', id]); return true; }
    async stop() { events.push(['stop']); } async setPaused(value) {events.push(['pause',value]);return true;}
    loadSessionRecords() {} setTargetLang() {}
  }
  const fn = x => x, label = x => ({code:x, sid:1, displayName:x}), names = [
    'OfflineModelManager','VoiceprintStorage','SessionStorage','AudioRouteController','BackgroundSessionController','ThermalMonitor',
    'VadWatchdogAdapter','SegmenterEngineAdapter','AsrEngineAdapter','SpeakerEngineAdapter','TranslatorEngineAdapter','TtsEngine','SubtitleRecord'
  ];
  const env = Object.fromEntries(names.map(x=>[x,Adapter]));
  Object.assign(env,{findLanguageOption:label, findSpeechSpeedConfig:fn,findSensitivityConfig:fn,findVadSegmentationConfig:fn,
    findKokoroZhVoice:label,findKokoroEnVoice:label,hilog:{warn(){},error(){},info(){}},deriveSmartSessionTitle:()=>'A',
    setTimeout:timer,clearTimeout:id=>timers.delete(id),setInterval:timer,clearInterval:id=>timers.delete(id)});
  Object.assign(env, bindings);
  const C = Function(...Object.keys(env),storeCode+'\nreturn InterpreterAppStore;')(...Object.values(env)); const s=new C();
  s.hasMicPermission=true; s.pipeline=new Adapter(); s.currentSessionId='A'; s.initialized=true;
  return {s,events,timers,calls};
}
test('ASR or MT failure refuses capture and background task, including after concurrent reload',async()=>{
  for(const missing of ['asrEngine','translatorEngine']) {
    const {s,events}=make(); const entered=deferred(), wait=deferred(); let attempts=0;
    s[missing].init=async()=>{attempts++;entered.done();await wait.promise;s[missing].ready=false;};
    const reload=s.reloadEngines(); await entered.promise;
    const start=s.startInterpreting(), also=s.startInterpreting(); wait.done();
    await reload; assert.equal(await start,false);assert.equal(await also,false);
    assert.equal(attempts,1); assert.equal(s.modelRepairActionVisible,true); assert.equal(events.some(([e])=>['start','bg.start'].includes(e)),false);
    assert.match(s.transientNotice,missing==='asrEngine'?/听写|识别/:/翻译/);
  }
});
test('TTS does not gate dock start or completion of start; no preparation warning at startup',async()=>{
  const {s,events}=make(); const tts=deferred();s.ttsEngine.ready=false; s.ttsEngine.initialize=()=>tts.promise;
  let invoked=false; const dockClick = /  private handleQuickTap\(\): void \{([\s\S]*?)\n  \}/.exec(dockSrc)[1];
  s.interpretationModelsInstalled=true; s.requiredModelsReady=false; s.triggerHaptic=()=>{};
  const original=s.startInterpreting.bind(s); let started;
  s.startInterpreting=()=>{invoked=true;return started=original();};s.downloadAllRequired=()=>assert.fail('TTS is optional for dock start');
  Function(dockClick).call({storeRef:s});
  assert.equal(invoked,true);
  await new Promise(r=>setImmediate(r)); assert.ok(events.find(([e])=>e==='start')); assert.equal(await started,true);
  assert.equal(s.playbackModelNoticeVisible,false); assert.ok(!s.transientNotice.includes('播报模型'));tts.done();
});
test('active delete stops without saving; awaiting failure does not signal success or discard intact history',async()=>{
  const {s,events}=make();s.isRunning=true;s.subtitles=[{originalText:'original'}];s.scheduleSessionPersist();
  const removed = s.deleteSession('A');
  s.persistCurrentSessionNow(); // even a synchronous manual flush must not republish a pending delete
  assert.doesNotMatch(s.transientNotice, /已删除/);
  await removed;
  assert.deepEqual(events.filter(([e])=>e==='save'),[]);assert.ok(events.find(([e])=>e==='delete'));assert.notEqual(s.currentSessionId,'A');
  assert.match(s.transientNotice,/已删除/);
  const b=make().s;b.isRunning=true;b.subtitles=[{originalText:'old'}];b.sessionStorage.deleteSession=()=>{throw Error('io');};
  b.sessionStorage.loadSession=()=>null; // a read error does not prove the payload was unlinked
  await b.deleteSession('A');assert.equal(b.currentSessionId,'A');assert.match(b.transientNotice,/失败/);
  b.sessionStorage.deleteSession=()=>{const err=Error('post-unlink index fault');err.name='SessionDeleteIndexPending';throw err;};
  assert.equal(await b.deleteSession('A'),false);assert.notEqual(b.currentSessionId,'A');assert.match(b.transientNotice,/更新列表失败/);
});
test('queued stale persist and AVSession callbacks cannot affect a different session',async()=>{
  const {s,timers,events}=make(); s.enginesReady=true;await s.startInterpreting();const firstHooks=s.bgCtrl.hooks;
  s.subtitles=[{originalText:'alpha'}];s.scheduleSessionPersist();const stale=[...timers.values()].at(-1);
  await s.createNewSession();s.subtitles=[{originalText:'beta'}];await s.startInterpreting();
  const before=events.length;stale();firstHooks.onPauseRequested();await new Promise(r=>setImmediate(r));
  assert.deepEqual(events.slice(before),[]);assert.equal(s.isPaused,false);
});


function production(file, names, deps = {}) {
  const ts = read(file).replace(/^import [\s\S]*?;\n/gm, '').replace(/^export /gm, '')
    .replace(/@ObservedV2\n|@Trace /g, '');
  const js = stripTypeScriptTypes(ts, {mode:'transform'});
  return Function(...Object.keys(deps), js + '\nreturn {' + names + '};')(...Object.values(deps));
}
const lang = production('model/InterpreterModels.ets',
  'findLanguageOption,normalizeSourceLangLock,findVadSegmentationConfig,findSpeechSpeedConfig,findSensitivityConfig,findKokoroZhVoice,findKokoroEnVoice,getSpeakerDisplayName,SubtitleRecord');
const log = {warn() {},error() {},info() {}};
const { TtsEngine } = production('ai/TtsEngine.ets','TtsEngine',{hilog:log});
const { SpeakerTracker } = production('ai/SpeakerTracker.ets','SpeakerTracker',lang);
const { ClauseSplitter } = production('ai/ClauseSplitter.ets','ClauseSplitter');
const { InterpretationPipeline } = production('ai/InterpretationPipeline.ets','InterpretationPipeline',
  {...lang, SpeakerTracker, ClauseSplitter, hilog:log});
const tick = () => new Promise(resolve => setImmediate(resolve));
const dockClick = /  private handleQuickTap\(\): void \{([\s\S]*?)\n  \}/.exec(dockSrc)[1];

function wireProduction(s) {
  s.initialized = false;
  s.checkMicPermission = async () => true;
  Object.assign(s.storage, { loadSettings: () => ({largeSubtitleFont:false, showLatencyDebug:false,
    speechSpeedId:'NORMAL',zhVoiceId:'zf_001',enVoiceId:'af_maple',multiSpeakerEnabled:false,targetLangCode:'en',
    lockedSourceLang:'auto',asrHotwords:'',vadSegmentationId:'BALANCED',sensitivityId:'STANDARD',voiceprintEnabled:false,
    lastSessionId:''}), hasVoiceprint:()=>false, loadVoiceprints:()=>[] });
  Object.assign(s.modelManager, {catalog:[],addListener:cb=>cb(new Map()),isKindReady:k=>k!=='KOKORO_MULTILINGUAL_TTS',
    areRequiredModelsReady:()=>false,totalRequiredMb:()=>100,completedRequiredMb:()=>60});
  s.thermalMon.start = cb => cb('NORMAL');
  s.thermalMon.stop = () => {};
  Object.assign(s.vadWatchdog,{setPreset(){},reset(){},popFallbackVadSegments:x=>[x],drainPauseTail:()=>[]});
}

test('actual dock → capture → translated subtitle and playback: only supported, requested speech displays a notice', async () => {
  const {s,timers} = make({...lang, TtsEngine, InterpretationPipeline});
  wireProduction(s);
  let frame;
  Object.assign(s.routeCtrl, {startCapture:async cb=>{frame=cb;return true;},stopCapture:async()=>{},abortPlayback(){}});
  s.asrEngine.recognize=async()=>({text:'你好。', detectedLang:'zh',backend:'stub'});
  s.translatorEngine.translateStream=async()=> 'Hello.';
  s.translatorEngine.getLastStats=()=>null;
  s.segmenterEngine.ready=false; s.speakerEngine.ready=false; s.triggerHaptic=()=>{};
  await s.init({},null);
  assert.equal(s.interpretationModelsInstalled,true); assert.equal(s.requiredModelsReady,false);
  assert.equal(s.playbackModelNoticeVisible,false);
  Function(dockClick).call({storeRef:s});
  await s.lifecycle;
  assert.equal(s.isRunning,true);
  assert.equal(s.playbackModelNoticeVisible,false);
  // Start muted: the real pipeline must still publish translated subtitles, with no TTS alert.
  s.toggleMute();
  frame(new Float32Array(1600).fill(.2));
  await s.pipeline.waitForInferenceIdle(); await tick();
  assert.ok(s.subtitles.some(x=>x.translatedText==='Hello.')); assert.equal(s.playbackModelNoticeVisible,false);
  // An explicit replay is an intentional request (mute applies only to automatic speech).
  assert.equal(await s.replaySubtitle(s.subtitles[0]),false);
  assert.equal(s.playbackModelNoticeVisible,true); const timer=s.playbackNoticeTimer;
  await s.replaySubtitle(s.subtitles[0]); assert.equal(s.playbackNoticeTimer,timer);
  timers.get(timer)(); assert.equal(s.playbackModelNoticeVisible,false);
  s.toggleMute(); await s.selectTargetLang('ja');
  frame(new Float32Array(1600).fill(.2)); await s.pipeline.waitForInferenceIdle(); await tick();
  assert.equal(s.playbackModelNoticeVisible,false);
  await s.replaySubtitle(s.subtitles[0]); assert.equal(s.playbackModelNoticeVisible,false);
  await s.selectTargetLang('en');
  frame(new Float32Array(1600).fill(.2)); await s.pipeline.waitForInferenceIdle(); await tick();
  assert.equal(s.playbackModelNoticeVisible,true); timers.get(s.playbackNoticeTimer)();
  await s.previewVoice(lang.findKokoroZhVoice('zf_001'));
  assert.equal(s.playbackModelNoticeVisible,true);
  assert.notEqual(s.transientNotice,'播报模型正在准备');
  const bar=read('ui/InterpreterWorkspace.ets').split('private buildTopGlassBar(): void {')[1].split('  build() {')[0];
  assert.ok(bar.indexOf('this.formatElapsed(this.storeRef.sessionElapsedSec)')>=0);
  assert.ok(bar.indexOf("Text('播报模型正在准备')")>bar.indexOf('this.formatElapsed(this.storeRef.sessionElapsedSec)'));
  assert.ok(bar.indexOf("Text('播报模型正在准备')")<bar.indexOf('if (this.activeBannerText()'));
});

test('failed pause/stop is actionable; no background stop or unlink until retry confirms mic release', async () => {
  const {s,events}=make(); s.enginesReady=true; await s.startInterpreting();
  s.pipeline.setPaused=async()=>{throw Error('native stop and release failed');};
  s.pipeline.stop=async()=>{throw Error('native release failed again');};
  await s.setPaused(true);
  assert.equal(s.isPaused,false);assert.equal(s.captureStopPending,true);assert.match(s.transientNotice,/重试/);
  assert.equal(await s.deleteSession('A'),false);assert.equal(s.currentSessionId,'A');
  assert.ok(!events.some(([e])=>e==='delete'||e==='bg.stop'));
  s.pipeline.stop=async()=>{events.push(['retried']);};
  Function(dockClick).call({storeRef:s});
  await s.lifecycle;assert.equal(s.captureStopPending,false);assert.equal(s.isRunning,false);assert.ok(events.some(([e])=>e==='retried'));
  assert.equal(await s.deleteSession('A'),true);
});

test('mic permission completion after stop does not start capture; failed save prevents replacement', async () => {
  const {s,events}=make();s.enginesReady=true;s.hasMicPermission=false;
  const entered=deferred(), answer=deferred();s.requestMicPermission=async()=>{entered.done();await answer.promise;return true;};
  const start=s.startInterpreting();await entered.promise;const stop=s.stopInterpreting();answer.done();
  assert.equal(await start,false);await stop;assert.ok(!events.some(([e])=>e==='start'||e==='bg.start'));
  s.subtitles=[{originalText:'keep'}]; s.sessionStorage.saveSession=()=>{throw Error('disk full');};
  assert.equal(await s.createNewSession(),false);assert.equal(s.currentSessionId,'A');
  assert.equal(s.subtitles[0].originalText,'keep');assert.match(s.transientNotice,/保存对话失败/);
});

test('dispose cannot release a native model before a previous in-flight inference settles', async () => {
  const {s,events}=make();s.isRunning=true;
  const wait=deferred(), borrowed=deferred();s.pipeline.waitForInferenceIdle=async()=>{borrowed.done();await wait.promise;};
  s.asrEngine.release=()=>events.push(['ASR release']);
  const ended=s.dispose();await borrowed.promise;assert.ok(!events.some(([e])=>e==='ASR release'));
  wait.done();await ended;assert.ok(events.some(([e])=>e==='ASR release'));assert.equal(s.pipeline,null);
});


function captureRig(lateAt) {
  const creation = deferred(), proceed = deferred(), ports = [];
  const port = () => ({
    starts:0,stops:0,releases:0,on(){},off(){},
    async start(){this.starts++;}, async stop(){this.stops++;}, async release(){this.releases++;}
  });
  const audio = {
    getAudioManager:()=>({getRoutingManager:()=>({getDevicesSync:()=>[]})}),
    AudioSamplingRate:{},AudioChannel:{},AudioSampleFormat:{},AudioEncodingType:{},SourceType:{},DeviceFlag:{},
    async createAudioCapturer() {
      if (ports.length === lateAt) { creation.done(); await proceed.promise; }
      const p = port();
      ports.push(p);
      return p;
    }
  };
  const { AudioRouteController } = production('system/AudioRouteController.ets','AudioRouteController',
    {audio,canIUse:()=>false,hilog:log});
  const result = make({...lang,TtsEngine,InterpretationPipeline,AudioRouteController});
  wireProduction(result.s);
  return {...result,ports,creation,proceed};
}

test('owner change immediately revokes the actual delayed native mic creation', {timeout:3000}, async () => {
  for (const action of ['new', 'switch', 'delete', 'stop', 'dispose', 'resume-then-new']) {
    const resume = action === 'resume-then-new';
    const {s,events,ports,creation,proceed} = captureRig(resume ? 1 : 0);
    await s.init({},null);
    if (resume) {
      assert.equal(await s.startInterpreting(),true);
      await s.setPaused(true);
      assert.equal(s.isPaused,true);
    }
    const oldId=s.currentSessionId;
    s.subtitles=[{originalText:'old content'}];
    s.sessionStorage.loadSession=id=>({meta:{id,title:'other',createdAtMs:0,durationSec:0,targetLangCode:'en'},subtitles:[],speakers:[]});
    const pending = resume ? s.setPaused(false) : s.startInterpreting();
    await creation.promise;
    const end = action==='switch' ? s.switchSession('other') : action==='delete' ? s.deleteSession(oldId)
      : action==='stop' ? s.stopInterpreting() : action==='dispose' ? s.dispose() : s.createNewSession();
    proceed.done();
    if (!resume) assert.equal(await pending,false,action);
    else await pending;
    await end;
    assert.equal(ports.at(-1).starts,0,action);
    assert.equal(ports.at(-1).releases,1,action);
    assert.equal(s.isRunning,false,action);
    assert.equal(events.filter(([e])=>e==='bg.start').length,resume ? 1 : 0,action);
    if (action==='delete') assert.ok(events.some(([e,id])=>e==='delete'&&id===oldId));
    if (action==='switch') assert.equal(s.currentSessionId,'other');
  }
});

test('revocation before the first native await does not leave a stranded lease; cancellation never stops an active mic', async () => {
  const {s,ports}=captureRig(-1);
  const old = s.routeCtrl.startCapture(()=>{});
  s.routeCtrl.cancelPendingCapture();
  assert.equal(await old,false);
  assert.equal(ports.length,0);
  assert.equal(await s.routeCtrl.startCapture(()=>{}),true);
  s.routeCtrl.cancelPendingCapture();
  assert.equal(ports[0].releases,0);
  await s.routeCtrl.stopCapture();
  assert.equal(ports[0].releases,1);
});

test('a successful TTS load clears the pending notice; a failed attempt does not pretend to be ready', async () => {
  const {s} = make();
  s.ttsEngine.ready=false;
  await s.previewVoice({id:'test'});
  assert.equal(s.playbackModelNoticeVisible,true);
  await s.reloadEngines();
  await s.ttsFlight;
  assert.equal(s.playbackModelNoticeVisible,true);
  s.ttsEngine.initialize=async()=>{s.ttsEngine.ready=true;};
  await s.reloadEngines();
  await s.ttsFlight;
  assert.equal(s.playbackModelNoticeVisible,false);
});
