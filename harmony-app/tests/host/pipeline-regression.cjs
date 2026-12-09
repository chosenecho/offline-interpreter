// Node >= 24. Load the production ArkTS methods, with only OS/model boundaries replaced.
const { test } = require('node:test');
const assert = require('node:assert/strict');
const { readFileSync } = require('node:fs');
const { resolve } = require('node:path');
const { stripTypeScriptTypes } = require('node:module');
const ets = resolve(__dirname, '../../entry/src/main/ets');
function load(path, deps, names) {
  const ts = readFileSync(resolve(ets, path + '.ets'), 'utf8')
    .replace(/^import\s+[\s\S]*?from\s+'[^']+';\s*/gm, '').replace(/^export /gm, '')
    .replace(/@ObservedV2\n|@Trace /g, '');
  const js = stripTypeScriptTypes(ts, { mode: 'transform', disableWarning: true });
  return Function(...Object.keys(deps), js + '\nreturn {' + names + '};')(...Object.values(deps));
}
const models = load('model/InterpreterModels', {}, 'findLanguageOption,findVadSegmentationConfig,findSpeechSpeedConfig,findSensitivityConfig,getSpeakerDisplayName,SubtitleRecord');
const hilog = { warn() {}, error() {} };
const { SpeakerTracker } = load('ai/SpeakerTracker', models, 'SpeakerTracker');
const { ClauseSplitter } = load('ai/ClauseSplitter', {}, 'ClauseSplitter');
const nativeAi = {};
const { VadWatchdogAdapter, detectTextLanguage, AsrEngineAdapter } = load('ai/AiEngines', {...models, hilog, nativeAi}, 'VadWatchdogAdapter,detectTextLanguage,AsrEngineAdapter');
const { InterpretationPipeline } = load('ai/InterpretationPipeline', {...models, ClauseSplitter, SpeakerTracker, hilog}, 'InterpretationPipeline');
const frame = (v, n=1600) => new Float32Array(n).fill(v);
const turn = samples => ({ samples, cleanMask:new Uint8Array(), frameHopSamples:270, cleanDurationSec:samples.length/16000, overlapRatio:0, capturedAtMs:Date.now() });
const tick = () => new Promise(resolve => setImmediate(resolve));
const deferred = () => { let resolve;const promise = new Promise(r=>resolve=r);return {promise,resolve}; };
function harness(options={}) {
  const state={stream:null, opened:0, stopped:0, subtitles:[], spoken:[], translated:[], notices:[], samples:[]};
  const route = { startCapture:async cb=>{state.opened++;state.stream=cb;return true;}, stopCapture:async()=>{state.stopped++;if(options.stop)await options.stop(state.stopped);state.stream=null;},abortPlayback(){} };
  const asr = { recognize: async (audio,lock,hotwords,partial) => {state.samples.push(audio);return options.recognize ? options.recognize(audio,lock,hotwords,partial):{text:'Bonjour.',detectedLang:detectTextLanguage('Bonjour',lock),backend:'test'};} };
  const vad = options.vad || {reset(){},popFallbackVadSegments:f=>[f]};
  const pipe = new InterpretationPipeline(route,vad,options.segmenter||{isReady:()=>false},asr,{isReady:()=>false},
    {translateStream:async(s,l,partial)=>{state.translated.push(s); return options.translate ? options.translate(s,l,partial):s+'译。';},getLastStats:()=>null},
    options.tts || {isReady:()=>true,streamSynthesizeAndPlay:async(s)=>{state.spoken.push(s);return true;}},
    models.findLanguageOption('en'),models.findSensitivityConfig('STANDARD'),models.findSpeechSpeedConfig('NORMAL'),
    {onSubtitlesChanged:x=>{state.subtitles=x;}, onSpeakersChanged(){},onBackpressureChanged(){},onAudioLevelChanged(){},onPlayingSubtitleChanged(){},onRecognitionError:s=>state.notices.push(s)});
  return {pipe,state};
}
test('late ASR partial/final and translation partial/final cannot mutate re-opened same-ID history',async()=>{
  for (const stage of ['asr','mt']) {
    const entered=deferred(), done=deferred(); let callback;
    const hooks=stage==='asr'?{recognize:async(a,l,h,cb)=>{callback=cb;cb('draft A');entered.resolve();await done.promise;return {text:'A source',detectedLang:'fr',backend:'stub'};}}:
      {translate:async(s,l,cb)=>{callback=cb;entered.resolve();await done.promise;return 'A translated';},
       recognize:async()=>({text:'A source',detectedLang:'fr',backend:'stub'})};
    const {pipe,state}=harness(hooks); await pipe.start('A');state.stream(frame(.2));await entered.promise;
    await pipe.stop(); const b=new models.SubtitleRecord(1,'OTHER','zh','B','B译',false,null);
    pipe.loadSessionRecords([b],[]); await pipe.start('B');
    callback('old callback');done.resolve();await tick();await tick();
    assert.deepEqual(state.subtitles.map(s=>[s.id,s.originalText,s.translatedText]),[[1,'B','B译']]);
    assert.equal(state.spoken.length,0);
  }
});
test('an old neural probe cannot eat the 0.8s head of the next window or duplicate a finalized turn',async()=>{
  const entered=deferred(),done=deferred();
  const seg={isReady:()=>true,segment:async(a,p)=>{if(p){entered.resolve();await done.promise;return {cutSample:12800,turns:[turn(a.subarray(0,12800))]};}return {cutSample:0,turns:[turn(a)]};}};
  const {pipe,state}=harness({vad:new VadWatchdogAdapter(),segmenter:seg});await pipe.start('A');
  for(let i=0;i<37;i++) state.stream(frame(.1));await entered.promise;
  for(let i=0;i<8;i++)state.stream(frame(0));for(let i=0;i<8;i++)state.stream(frame(.6));done.resolve();await tick();await tick();
  for(let i=0;i<8;i++)state.stream(frame(0));await tick();await tick();
  assert.equal(state.samples.length,2);assert.equal(state.samples[0].filter(x=>x>.05).length,37*1600);assert.equal(state.samples[1].filter(x=>x>.5).length,12800);
});
test('pausing releases the mic, transcribes the pending tail just once, and never speaks it after resume',async()=>{
  const wait=deferred(),begun=deferred();let seq=0;
  const {pipe,state}=harness({vad:new VadWatchdogAdapter(),recognize:async()=>{if(seq++===0){begun.resolve();await wait.promise;}return {text:'Bonjour.',detectedLang:'fr',backend:'stub'};}});
  await pipe.start('A');const old=state.stream;
  for(let i=0;i<24;i++)old(frame(.2));old(frame(0));await pipe.setPaused(true);
  assert.equal(state.stopped,1);assert.equal(state.stream,null);old(frame(.6));await begun.promise;
  await pipe.setPaused(false);assert.equal(state.opened,2);old(frame(.6));wait.resolve();await tick();await tick();
  assert.equal(state.samples.length,1);assert.equal(state.spoken.length,0);assert.equal(state.translated.length,1);
  for(let i=0;i<12;i++)state.stream(frame(.7));for(let i=0;i<8;i++)state.stream(frame(0));
  await tick();await tick();assert.equal(state.samples.length,2);assert.equal(state.samples[1].filter(x=>x>.5).length,12*1600);assert.ok(state.spoken.length>0);
});
test('ambiguous text reaches MT; manual language lock and independent high-confidence self still work',async()=>{
  for(const [text,target] of [['Bonjour','en'],['Hola','en'],['Привет','zh'],['สวัสดี','zh']]) {
    const {pipe,state}=harness({recognize:async()=>({text,detectedLang:detectTextLanguage(text),backend:'test'})});pipe.setTargetLang(models.findLanguageOption(target));await pipe.start('A');state.stream(frame(.4));await tick();assert.deepEqual(state.translated,[text]);
  }
  const sens=models.findSensitivityConfig('STANDARD');
  assert.equal(SpeakerTracker.decideSelfOrOther(detectTextLanguage('Hola','en'),'en',1,null,false,sens).shouldTranslate,false);
  assert.equal(SpeakerTracker.decideSelfOrOther(detectTextLanguage('Hola'),'en',2,.99,true,sens).shouldTranslate,false);
});
test('reopened history retains aliases but never attributes fresh voices to empty historic centroids',()=>{
  const t=new SpeakerTracker();const older=Array.from({length:6},(_,i)=>({id:String.fromCharCode(65+i),defaultLabel:'old'+i,customName:'person'+i,colorIndex:i,sampleCount:i+1}));
  t.restoreProfiles(older);const assigned=older.map((_,i)=>t.assignOtherSpeaker(20+i,Float32Array.from(older,(_,j)=>+(j===i)),2,0,false).speakerId);
  assert.equal(new Set(assigned).size,6);assert.ok(assigned.every(x=>x!==null&&!older.some(o=>o.id===x)));
  assert.ok(older.every(p=>t.displayNameFor(p.id)===p.customName));
  assert.equal(t.assignOtherSpeaker(30,new Float32Array(6),2).speakerId,null);
});

test('accepted probe consumes its prefix, not audio appended during segmentation', async()=>{
  const started=deferred(),finish=deferred();
  const seg={isReady:()=>true,segment:async(a,probe)=>{
    if(probe){started.resolve();await finish.promise;return {cutSample:12800,turns:[turn(a.slice(0,12800))]};}
    return {cutSample:0,turns:[turn(a)]};
  }};
  const {pipe,state}=harness({vad:new VadWatchdogAdapter(),segmenter:seg});await pipe.start('A');
  for(let i=0;i<37;i++)state.stream(frame(.1));await started.promise;
  for(let i=0;i<3;i++)state.stream(frame(.6));finish.resolve();await tick();
  for(let i=0;i<8;i++)state.stream(frame(0));await pipe.waitForInferenceIdle();
  assert.equal(state.samples.length,2);
  assert.equal(state.samples.flatMap(a=>Array.from(a)).filter(x=>x>.05).length,40*1600);
  assert.equal(state.samples[1].filter(x=>x>.5).length,3*1600);
});
test('10s window watermark does not discard overflow samples from its last capture frame',()=>{
  const v=new VadWatchdogAdapter();let out=null;
  for(let i=0;i<313;i++){const {flushAudio}=v.acceptWatchdogFrame(frame(.5,512),false);if(flushAudio)out=flushAudio;}
  assert.ok(out);assert.equal(out.length,313*512);
});
test('pending Silero-only tail is flushed on Pause, not again when resumed/paused with no speech',async()=>{
  const v=new VadWatchdogAdapter();let active=false,pending=false;const segment=frame(.3,13000);
  v.vad={acceptWaveform:()=>{active=true;},flush:()=>{pending=active;active=false;},isEmpty:()=>!pending,front:()=>({samples:segment}),pop:()=>{pending=false;},clear(){},reset(){active=false;pending=false;}};
  const {pipe,state}=harness({vad:v});await pipe.start('A');state.stream(frame(.3));
  await pipe.setPaused(true);await pipe.waitForInferenceIdle();
  await pipe.setPaused(false);await pipe.setPaused(true);await pipe.waitForInferenceIdle();
  assert.equal(state.samples.length,1);assert.equal(state.samples[0].length,13000);assert.equal(state.spoken.length,0);
});
test('neural pause tail survives an empty neural turn list without duplicating flushed audio',async()=>{
  const v=new VadWatchdogAdapter(),seg={isReady:()=>true,segment:async()=>({turns:[],cutSample:0})};
  const {pipe,state}=harness({vad:v,segmenter:seg});await pipe.start('A');
  for(let i=0;i<16;i++)state.stream(frame(.3));
  await pipe.setPaused(true);await pipe.waitForInferenceIdle();
  assert.equal(state.samples.length,1);assert.equal(state.samples[0].length,16*1600);assert.equal(state.spoken.length,0);
});
test('hotword overflow surfaces once per run/setting without treating ordinary silent ASR as an error',async()=>{
  const warning='热词过长，请缩短热词后重试';
  let mode='hotword';
  nativeAi.recognizeFunAsrStreamAsync=async()=>({errorMessage:mode==='hotword'?warning:'',text:'',backend:'test'});
  const asr=new AsrEngineAdapter();asr.handle=1;
  const {pipe,state}=harness({recognize:(...args)=>asr.recognize(...args)});
  await pipe.start('A');state.stream(frame(.3));await pipe.waitForInferenceIdle();state.stream(frame(.3));await pipe.waitForInferenceIdle();
  assert.deepEqual(state.notices,[warning]);assert.deepEqual(state.subtitles,[]);
  mode='no-speech';pipe.setHotwordsCsv('short');state.stream(frame(.3));await pipe.waitForInferenceIdle();
  assert.deepEqual(state.notices,[warning]);assert.deepEqual(state.subtitles,[]);
});
test('caption-display language guess is not a reason to skip translation',async()=>{
  nativeAi.recognizeFunAsrStreamAsync=async()=>({errorMessage:'',text:'Hello everyone',backend:'stub'});
  const asr=new AsrEngineAdapter();asr.handle=1;
  const {pipe,state}=harness({recognize:(...args)=>asr.recognize(...args)});await pipe.start('A');
  state.stream(frame(.3));await pipe.waitForInferenceIdle();
  assert.equal(state.subtitles[0].detectedLang,'en');assert.deepEqual(state.translated,['Hello everyone']);
  pipe.setLockedSourceLang('en');state.stream(frame(.3));await pipe.waitForInferenceIdle();assert.equal(state.translated.length,1);
});

test('pause does not claim success after double native failure; retry excludes PCM and never duplicates the tail',async()=>{
  let mayStop=false;
  const {pipe,state}=harness({vad:new VadWatchdogAdapter(),stop:async()=>{if(!mayStop)throw Error('OS mic not stopped');}});
  await pipe.start('A');const old=state.stream;for(let i=0;i<12;i++)old(frame(.3));
  await assert.rejects(pipe.setPaused(true),/not stopped/);
  old(frame(.9));await assert.rejects(pipe.setPaused(true),/not stopped/);
  await assert.rejects(pipe.setPaused(false),/not stopped/);assert.equal(state.opened,1);
  mayStop=true;assert.equal(await pipe.setPaused(true),true);await pipe.waitForInferenceIdle();
  assert.equal(state.samples.length,1);assert.equal(state.samples[0].length,12*1600);assert.equal(state.spoken.length,0);
  assert.equal(await pipe.setPaused(false),true);assert.equal(state.opened,2);
});
test('failed stop fences start and history replacement until another explicit cleanup confirms the old mic',async()=>{
  let mayStop=false;
  const {pipe,state}=harness({vad:new VadWatchdogAdapter(),stop:async()=>{if(!mayStop)throw Error('OS mic not stopped');}});
  await pipe.start('A');const old=state.stream;
  await assert.rejects(pipe.stop(),/not stopped/);old(frame(.8));
  assert.throws(()=>pipe.loadSessionRecords([],[]),/麦克风/);
  await assert.rejects(pipe.start('B'),/not stopped/);assert.equal(state.opened,1);
  await assert.rejects(pipe.stop(),/not stopped/);
  mayStop=true;await pipe.stop();pipe.loadSessionRecords([],[]);assert.equal(await pipe.start('B'),true);
  assert.equal(state.samples.length,0);assert.equal(state.opened,2);
});

test('a frozen pause tail remains caption-only even when six newer live turns overflow the queue',async()=>{
  const entered=deferred(),done=deferred();let first=true;
  const vad={reset(){},popFallbackVadSegments:f=>[f],drainPauseTail:()=>[frame(.75)]};
  const {pipe,state}=harness({vad,recognize:async(a)=>{if(first){first=false;entered.resolve();await done.promise;}
    return {text:'volume '+a[0],detectedLang:'fr',backend:'stub'};}});
  await pipe.start('A');state.stream(frame(.1));await entered.promise;
  await pipe.setPaused(true);await pipe.setPaused(false);for(let i=0;i<12;i++)state.stream(frame(.25));
  done.resolve();await pipe.waitForInferenceIdle();
  assert.equal(state.samples.filter(a=>a[0]===.75).length,1);
  assert.ok(state.translated.some(s=>s.includes('0.75')));assert.ok(!state.spoken.some(s=>s.includes('0.75')));
  assert.ok(state.samples.length<=7);
});
test('six queued pause boundaries apply backpressure before reopening, without dropping a retained boundary',async()=>{
  const entered=deferred(),done=deferred();let first=true;
  const vad={reset(){},popFallbackVadSegments:f=>[f],drainPauseTail:()=>[frame(.75)]};
  const {pipe,state}=harness({vad,recognize:async(a)=>{if(first){first=false;entered.resolve();await done.promise;}
    return {text:'volume '+a[0],detectedLang:'fr',backend:'stub'};}});
  await pipe.start('A');state.stream(frame(.1));await entered.promise;
  for(let i=0;i<5;i++){await pipe.setPaused(true);await pipe.setPaused(false);}
  await pipe.setPaused(true);const resume=pipe.setPaused(false);await tick();assert.equal(state.opened,6);
  done.resolve();assert.equal(await resume,true);assert.equal(state.opened,7);
  assert.equal(state.samples.filter(a=>a[0]===.75).length,6);assert.equal(state.spoken.length,0);
});
test('a hotword warning for an already-replaced setting is discarded',async()=>{
  const entered=deferred(),done=deferred(),warning='热词过长，请缩短热词后重试';
  const {pipe,state}=harness({recognize:async()=>{entered.resolve();await done.promise;return {text:'',detectedLang:'und',backend:'stub',notice:warning};}});
  pipe.setHotwordsCsv('old');await pipe.start('A');state.stream(frame(.3));await entered.promise;
  pipe.setHotwordsCsv('fixed');done.resolve();await pipe.waitForInferenceIdle();assert.deepEqual(state.notices,[]);
});

test('in automatic mode an embedded foreign word never vetoes MT of its mixed-script sentence',async()=>{
  for(const [source,target] of [
    ['Please meet me at カフェ tomorrow.','ja'],['Please meet me near 서울 station.','ko'],
    ['Please ask what 嘅 means.','zh'],['Пожалуйста у カフェ завтра.','ja'],
    ['นี่คือ 서울 station','ko'],['请解释カフェ的意思','ja']]) {
    nativeAi.recognizeFunAsrStreamAsync=async()=>({errorMessage:'',text:source,backend:'stub'});
    const asr=new AsrEngineAdapter();asr.handle=1;
    const {pipe,state}=harness({recognize:(...args)=>asr.recognize(...args)});pipe.setTargetLang(models.findLanguageOption(target));
    await pipe.start('A');state.stream(frame(.2));await pipe.waitForInferenceIdle();
    assert.deepEqual(state.translated,[source],target+': '+source);assert.equal(state.subtitles[0].role,'OTHER');
    pipe.setLockedSourceLang(target);state.stream(frame(.2));await pipe.waitForInferenceIdle();assert.equal(state.translated.length,1);
  }
  for(const [source,lang] of [['你好，今天开会吗？','zh'],['Hello everyone, let us begin.','en'],['おはようございます','ja'],['안녕하세요 반갑습니다','ko']]){
    assert.equal(detectTextLanguage(source),lang);
  }
});
test('one real missing-model attempt per source turn, despite delayed MT chunks and later readiness',async(t)=>{
  t.mock.timers.enable({apis:['Date'],now:10000});
  const attempts=[],spoken=[];let ready=false,seq=0;
  const tts={isReady:()=>ready,streamSynthesizeAndPlay:async text=>{attempts.push(text);if(ready)spoken.push(text);return ready;}};
  const {pipe,state}=harness({tts,translate:async(s,l,cb)=>{
    if(++seq!==1)return 'Independent source translated.';
    const first='First chunk is already long.';cb(first);await tick();
    t.mock.timers.tick(3000);const second=first+' Second separate chunk here.';cb(second);await tick();
    ready=true;return second+' Final after ready.';
  }});
  await pipe.start('A');state.stream(frame(.3));await pipe.waitForInferenceIdle();await tick();
  assert.equal(attempts.length,1);assert.deepEqual(spoken,[]);assert.match(state.subtitles[0].translatedText,/Final after ready/);
  state.stream(frame(.3));await pipe.waitForInferenceIdle();await tick();assert.deepEqual(spoken,['Independent source translated.']);
});
