// Run from the repository root on Node 24. All device services are in-memory adapters.
// Strip ArkTS type annotations from the production methods under test. Delimiters
// are intentional: a moved or renamed method must fail this harness loudly.
const fs = require('node:fs'),
  crypto = require('node:crypto'),
  assert = require('node:assert/strict');
const sha = (b) => crypto.createHash('sha256').update(b).digest('hex');
const load = (name) =>
  fs
    .readFileSync(
      require('node:path').join(__dirname, '../../harmony-app/entry/src/main/ets', name + '.ets'),
      'utf8',
    )
    .replaceAll('\r', '');
function slice(s, a, b) {
  const i = s.indexOf(a),
    j = b ? s.indexOf(b, i + 1) : s.length;
  assert(i >= 0 && j > i, a);
  return s.slice(i, j);
}
function compile(s, ret, deps = {}) {
  const js = require('node:module').stripTypeScriptTypes(
    s
      .replace(/^import [^;]*;/gm, '')
      .replace(/^export \{[^;]*;/gm, '')
      .replace(/^export /gm, '')
      .replace(/@(Trace|ObservedV2|Computed)\s*/g, ''),
    { mode: 'transform' },
  );
  return new Function(...Object.keys(deps), js + '\nreturn ' + ret)(...Object.values(deps));
}
const files = new Map(),
  dirs = new Set(['/iso', '/iso/cache']),
  hilog = { info() {}, warn() {}, error() {} };
let seq = 0,
  failIndex = false;
const put = (p, b) => {
  assert(p.startsWith('/iso/'));
  files.set(p, { bytes: Buffer.from(b), ino: ++seq });
};
function get(p) {
  const v = files.get(p);
  if (!v) throw Error('missing ' + p);
  return v;
}
const fileIo = {
  OpenMode: {},
  mkdirSync: (p) => dirs.add(p),
  accessSync: (p) => dirs.has(p) || files.has(p),
  statSync(p) {
    let f = get(p);
    return { size: f.bytes.length, ino: f.ino, mtime: 1, ctime: 1, isFile: () => true };
  },
  async stat(p) {
    return this.statSync(p);
  },
  openSync(p) {
    if (!this.accessSync(p)) put(p, '');
    return { fd: p };
  },
  closeSync() {},
  fsyncSync() {},
  writeSync(p, b) {
    put(p, b);
    return b.byteLength;
  },
  readTextSync: (p) => get(p).bytes.toString(),
  renameSync(p, q) {
    if (failIndex && q.endsWith('/index.json')) throw Error('simulated I/O error');
    files.set(q, get(p));
    files.delete(p);
  },
  unlinkSync: (p) => files.delete(p),
  listFileSync: (d) =>
    [...files.keys()].filter((p) => p.startsWith(d + '/')).map((p) => p.slice(d.length + 1)),
};
const context = { filesDir: '/iso', cacheDir: '/iso/cache' };
const valid = Buffer.from('mock'),
  bad = Buffer.from('oops'),
  queue = [],
  requests = [];
const agent = {
  Action: {},
  Network: {},
  State: { RETRYING: 7 },
  remove() {},
  async create(ctx, cfg) {
    const handlers = {};
    requests.push(cfg.url);
    return {
      on(k, v) {
        handlers[k] = v;
      },
      start(cb) {
        let step = queue.shift();
        assert(step);
        if (step === 'startError') return cb({ code: 1, message: 'synthetic' });
        handlers.progress({ processed: 2, sizes: [4] });
        handlers.failed({ state: 7 });
        if (step === 'fail') return handlers.failed({ state: 9 });
        put(ctx.cacheDir + '/' + cfg.saveas, step);
        handlers.completed({});
      },
    };
  },
};
const integrity = compile(load('download/ModelIntegrity'), '{modelDownloadUrls,validModelFile}');
const Manager = compile(load('download/OfflineModelManager'), 'OfflineModelManager', {
  ...integrity,
  BuildProfile: { DEBUG: true },
  SPEECH_FILES: compile(load('download/SpeechFiles'), 'SPEECH_FILES'),
  fileIo,
  hilog,
  request: { agent },
  hash: { hash: (p) => sha(get(p).bytes) },
});
const models = new Manager(),
  spec = models.catalog[0];
const Card = compile(
  'class Card {' +
    slice(load('ui/ModelManagerPageView'), '  private statusOf', '  private confirmDownload') +
    '}',
  'Card',
);
const card = Object.assign(new Card(), {
  storeRef: { modelVersionTick: 1, modelManager: models, reloadEngines: async () => {} },
});
const all = load('viewmodel/InterpreterState'),
  st = load('ui/TranscriptStreamView');
const { getSpeakerDisplayName, SubtitleRecord } = compile(
  slice(load('model/InterpreterModels'), 'export function getSpeakerDisplayName'),
  '{getSpeakerDisplayName,SubtitleRecord}',
);
const { LiveCaption, Stream } = compile(
  slice(st, 'class LiveCaption', '@ComponentV2') +
    'class Stream {' +
    slice(st, '  private findSpeakerProfile', '  private formatLatencyLine') +
    slice(st, '  private showHeader', '  private replayText') +
    '}',
  '{LiveCaption,Stream}',
  { getSpeakerDisplayName },
);
const { sessionSummary } = compile(load('model/SessionUtils'), '{sessionSummary}', { getSpeakerDisplayName });
const SessionStorage = compile(load('system/SessionStorage'), 'SessionStorage', {
  sessionSummary,
  fileIo,
  hilog,
  util: {
    TextEncoder: class {
      encodeInto(s) {
        return new TextEncoder().encode(s);
      }
    },
  },
});
const storage = new SessionStorage();
storage.init(context);
const manager = {
  checkAccessTokenSync: () => -1,
  requestPermissionsFromUser: async () => ({ authResults: [-1] }),
};
const BuildProfile = { DEBUG: true };
const { ReplayRunner, isReplayFile } = compile(
  load('ai/orchestration/ReplayRunner'),
  '{ReplayRunner,isReplayFile}',
  {
    fileIo,
    hilog,
    util: {
      TextEncoder: class {
        encodeInto(s) {
          return new TextEncoder().encode(s);
        }
      },
    },
    batteryInfo: { batterySOC: 100, batteryTemperature: 200 },
    thermal: { getLevel: () => 0 },
  },
);
const timers = new Map();
let timerId = 0;
const Store = compile(
  'class Store {' +
    slice(all, '  private clearTimer(', '  private applyEngineStatus') +
    slice(all, '  private cancelIdleUnloadTimers(', '  async reloadEngines(') +
    slice(all, '  handleLaunchWant(', '  attachWindow(') +
    slice(all, '  async runOfflineReplayBenchmark(', '  enrollSelfVoiceprint(') +
    slice(all, '  async checkMicPermission', '  private logEngineStatus') +
    slice(all, '  private async startOwned', '  private revokeControlIntent') +
    slice(all, '  renameSession(', '  currentSessionMatch(') +
    '}',
  'Store',
  {
    SessionStorage,
    setTimeout(callback, delay) {
      timers.set(++timerId, { callback, delay });
      return timerId;
    },
    clearTimeout(id) {
      timers.delete(id);
    },
    BuildProfile,
    ReplayRunner,
    isReplayFile,
    hilog,
    TAG: 'test',
    DOMAIN: 0,
    abilityAccessCtrl: { createAtManager: () => manager, GrantStatus: { PERMISSION_GRANTED: 0 } },
    bundleManager: { BundleFlag: {}, getBundleInfoForSelf: async () => ({ appInfo: { accessTokenId: 0 } }) },
  },
);
const store = Object.assign(new Store(), {
  sessionStorage: storage,
  context,
  lifecycle: Promise.resolve(),
  deleting: new Set(),
  initialized: true,
  currentSessionId: 'inactive',
  controlEpoch: 1,
  coreFlight: null,
  enginesReady: true,
  core: {
    getEngineStatus: () => ({
      asrReady: false,
      translatorReady: false,
      asrBackend: 'absent',
      translatorBackend: 'absent',
    }),
    startMic() {
      throw Error('capture forbidden');
    },
  },
  cancelIdleUnloadTimers() {},
  cancelTtsIdleTimer() {},
  showTransientNotice(s) {
    this.notice = s;
  },
});
const status = () => models.getStatus(spec.id),
  states = [];
const check = (mode) => assert.equal(status().status, mode);
(async () => {
  await models.init(context);
  assert.equal(card.pendingDownloads.length, 5);
  assert(models.catalog.every((m) => models.getStatus(m.id).status === 'NOT_DOWNLOADED'));
  models.catalog = [spec];
  spec.files = [
    { bytes: 4, sha256: sha(valid), url: 'https://mock.invalid/file', relativePath: 'sample/mock.bin' },
  ];
  await models.verifyInstalled(true);
  check('NOT_DOWNLOADED');
  assert.equal(card.pendingDownloads.length, 1);
  models.addListener(() => states.push({ ...status() }));
  const run = async (step) => {
    queue.push(step);
    states.length = 0;
    return models.downloadModel(spec, false);
  };
  for (const mode of ['startError', 'fail']) {
    assert.equal(await run(mode), false);
    check('ERROR');
    assert.match(status().errorMessage, /网络/);
    assert.equal(card.pendingDownloads.length, 1);
  }
  assert.equal(await run(bad), false);
  check('ERROR');
  assert.match(status().errorMessage, /校验失败/);
  assert(states.some((s) => s.status === 'VERIFYING'));
  assert(!fileIo.accessSync('/iso/models/sample/mock.bin'));
  spec.files[0].huggingFaceUrl = 'https://huggingface.co/synthetic';
  queue.push(bad, valid);
  const flight = models.downloadModel(spec, true);
  assert.equal(await models.downloadModel(spec, true), false);
  assert(await flight);
  assert.deepEqual(requests.slice(-2), [spec.files[0].huggingFaceUrl, spec.files[0].url]);
  check('READY');
  assert(models.areRequiredModelsReady());
  assert.equal(card.pendingDownloads.length, 0);
  assert(states.some((s) => s.status === 'DOWNLOADING' && s.progress === 0.5));
  assert(!fileIo.listFileSync('/iso/cache').length);
  put('/iso/models/sample/mock.bin', bad);
  await models.verifyInstalled(true);
  check('ERROR');
  assert.equal(card.pendingDownloads.length, 1);
  queue.push(valid);
  await card.download(card.pendingDownloads);
  check('READY');
  assert(!card.downloading);
  models.deleteModel(spec);
  check('NOT_DOWNLOADED');
  console.log(
    'PASS missing / progress / duplicate / retrying / failed / corrupted / fallback / ready / tampered / redownload / remove',
  );
  assert.equal(await store.startOwned(1, 'inactive'), false);
  assert(store.modelRepairActionVisible);
  assert.match(store.notice, /听写.*翻译/);
  store.interpretationModelsInstalled = true;
  for (const mode of ['deny', 'empty', 'throw']) {
    manager.requestPermissionsFromUser = async () => {
      if (mode === 'throw') throw Error('synthetic');
      return { authResults: mode === 'deny' ? [-1] : [] };
    };
    if (mode === 'throw')
      manager.checkAccessTokenSync = () => {
        throw Error('synthetic');
      };
    store.hasMicPermission = true;
    assert.equal(await store.startOwned(1, 'inactive'), false);
    assert(!store.hasMicPermission);
    assert(!store.captureStarting);
    assert.match(store.notice, /授予麦克风权限/);
  }
  console.log('PASS missing engines / denied / empty auth / access and request exception');
  const Prepare = compile(
    'class Prepare {' + slice(load('ui/PrepareSheet'), '  private async grant', '  @Builder') + '}',
    'Prepare',
  );
  const sheet = Object.assign(new Prepare(), { storeRef: store });
  await sheet.grant();
  assert(sheet.denied && !sheet.requesting);
  let calls = 0;
  manager.requestPermissionsFromUser = async () => {
    calls++;
    return { authResults: [0] };
  };
  await Promise.all([sheet.grant(), sheet.grant()]);
  assert.equal(calls, 1);
  assert(!sheet.denied && !sheet.requesting && store.hasMicPermission);
  console.log('PASS permission sheet retry / duplicate guard / granted state');
  const people = [
    { id: 'A', customName: ' Alex ', defaultLabel: '甲' },
    { id: 'B', customName: null, defaultLabel: '乙' },
  ];
  const rows = [
    new SubtitleRecord(1, 'OTHER', 'en', 'train', null, true, 'A'),
    new SubtitleRecord(2, 'OTHER', 'en', 'plane', '飞机', false, 'B'),
    new SubtitleRecord(3, 'SELF', 'zh', '你好'),
  ];
  const stream = Object.assign(new Stream(), { speakerProfiles: people });
  assert.deepEqual(
    rows.map((r) => stream.shouldShowSpeakerBadge(r)),
    [true, true, false],
  );
  assert.deepEqual(
    rows.map((r) => stream.getSpeakerLabel(r)),
    ['Alex', '乙', '对方'],
  );
  stream.records = rows;
  assert(rows.every((r) => stream.showHeader(r)));
  const next = new SubtitleRecord(4, 'OTHER', 'en', 'Next');
  next.speakerId = 'A';
  next.timestampMs = rows[0].timestampMs + 14999;
  stream.records = [rows[0], next];
  assert(!stream.showHeader(next));
  next.timestampMs++;
  assert(stream.showHeader(next));
  const live = new LiveCaption(rows[0]);
  assert(live.pending);
  rows[0].translatedText = '列车';
  rows[0].isTranslating = false;
  assert.equal(live.translation, '列车');
  assert(!live.pending);
  const sentence = { state: 'failed', source: 'test', translation: '' };
  assert(new LiveCaption(rows[1], sentence).failed);
  stream.speakerProfiles = [people[1]];
  assert(!stream.shouldShowSpeakerBadge(rows[1]));
  console.log(
    'PASS two speakers / self / custom label / live pending to translated / failed / single badge hidden',
  );
  const Speaker = compile(
    'class Speaker {' + slice(load('ui/SpeakerManageSheet'), '  private findProfile', '  build()') + '}',
    'Speaker',
    { getSpeakerDisplayName },
  );
  let dialog,
    merged = [],
    closed = 0;
  const sp = Object.assign(new Speaker(), {
    storeRef: {
      speakerProfiles: people,
      currentSessionId: 'one',
      mergeSpeakers(a, b) {
        merged.push([a, b]);
        return true;
      },
      triggerHaptic() {},
      showTransientNotice(s) {
        this.notice = s;
      },
    },
    speakerId: 'B',
    getUIContext: () => ({ showAlertDialog: (d) => (dialog = d) }),
    onClose() {
      closed++;
    },
  });
  assert.deepEqual(sp.otherSpeakers(), [people[0]]);
  sp.handleMergeInto(people[1]);
  assert(!dialog);
  sp.handleMergeInto(people[0]);
  dialog.primaryButton.action();
  assert.equal(merged.length, 0);
  sp.storeRef.currentSessionId = 'two';
  dialog.secondaryButton.action();
  assert.match(sp.storeRef.notice, /失败/);
  assert.equal(merged.length, 0);
  sp.handleMergeInto(people[0]);
  dialog.secondaryButton.action();
  assert.deepEqual(merged, [['B', 'A']]);
  assert.equal(closed, 1);
  console.log('PASS speaker sheet self / cancel / stale owner / confirmed dispatch');
  for (const id of ['one', 'two']) storage.saveSession(id, '合成示例', 1, 'zh', rows, people, 8);
  assert(store.renameSession('one', '  合成活动  '));
  assert.equal(storage.loadSession('one').meta.title, '合成活动');
  assert(!store.renameSession('one', ' '));
  assert(await store.organizeSessions(['one', 'two'], { folder: '  车站 ', favorite: true }));
  assert(storage.listSessions().every((m) => m.folder === '车站' && m.favorite));
  assert(!(await store.organizeSessions(['one', 'missing'], { trashed: true })));
  assert(storage.listSessions().every((m) => !m.trashed));
  assert(await store.organizeSessions(['one', 'two'], { trashed: true }));
  assert.throws(() => storage.saveSession('one', 'x', 0, 'zh', rows, people), /trash/);
  assert(await store.organizeSessions(['one'], { trashed: false }));
  assert(!storage.loadSession('one').meta.trashed);
  assert(storage.loadSession('two').meta.trashed);
  assert.deepEqual(
    storage.loadSession('one').subtitles.map((s) => s.speakerId),
    ['A', 'B', null],
  );
  assert(await store.deleteSession('two'));
  assert.equal(storage.loadSession('two'), null);
  failIndex = true;
  assert(!(await store.deleteSession('one')));
  assert.match(store.notice, /文件已移除/);
  failIndex = false;
  assert.deepEqual(storage.listSessions(), []);
  assert(!fileIo.accessSync('/iso/sessions/.index-pending'));
  console.log(
    'PASS rename / blank / group / favorite / stale selection / trash / block append / restore / delete / recover index',
  );
  // Exercise debug intent parsing, real runner and config restoration without native files.
  const configs = [],
    actions = [];
  let failRun = false;
  const replay = Object.assign(new Store(), {
    context,
    appFilesDir: '/iso',
    initialized: true,
    enginesReady: true,
    startPending: null,
    ttsFlight: null,
    targetLang: { code: 'zh' },
    vadSegmentation: { id: 'BALANCED' },
    sensitivity: {},
    speechSpeed: {},
    ttsVoice: {},
    playback: { recordId: null, manual: false },
    coreFlight: null,
    unloadFlight: null,
    showTransientNotice() {},
    bgCtrl: { async setKeepScreenOn() {}, async stopSession() {} },
    core: {
      handleMemoryPressure() {},
      updateConfig(c) {
        configs.push(c.vadPresetId);
      },
      async runReplayFile(path, name, lang, realtime, tts) {
        actions.push([name, lang, realtime, tts]);
        replay.pushConfigToCore();
        if (failRun) throw Error('synthetic failure');
        return {
          ok: true,
          metricsJson: '{}',
          turnCount: 1,
          promptLeakCount: 0,
          avgCachedTokens: 0,
          p90LatencyMs: 2,
        };
      },
    },
  });
  put('/iso/replay/a.pcm', 'stub');
  put('/iso/replay/a.pcm.wav', 'stub');
  const launch = (file, preset) =>
    replay.handleLaunchWant({ parameters: { replayFile: file, replayVadPreset: preset } });
  const settle = () => new Promise((resolve) => setImmediate(resolve));
  BuildProfile.DEBUG = false;
  launch('a.pcm', 'FAST');
  await settle();
  assert(!actions.length);
  BuildProfile.DEBUG = true;
  for (const invalid of [
    ['all', 'FAST'],
    ['a', 'LONG'],
    ['a.pcm', 'INVALID'],
    ['../a.pcm', 'FAST'],
  ])
    launch(...invalid);
  await settle();
  assert(!actions.length);
  assert(!configs.length);
  replay.initialized = false;
  launch('a.pcm', 'FAST');
  assert.equal(replay.pendingReplayVad, 'FAST');
  launch('a.pcm', undefined);
  assert.equal(replay.pendingReplayVad, null);
  replay.initialized = true;
  replay.isRunning = true;
  launch('a.pcm', 'FAST');
  await settle();
  assert(!actions.length);
  replay.isRunning = false;
  launch('a.pcm', 'FAST');
  launch('a.pcm', 'LONG');
  await settle();
  assert.deepEqual(actions, [['a.pcm', 'zh', true, false]]);
  assert.deepEqual(configs, ['FAST', 'FAST', 'BALANCED']);
  assert.equal(replay.vadSegmentation.id, 'BALANCED');
  failRun = true;
  launch('a.pcm', 'LONG');
  await settle();
  assert.deepEqual(configs.slice(-3), ['LONG', 'LONG', 'BALANCED']);
  assert.match(replay.replayStatusText, /失败/);
  assert(!replay.isReplayingBenchmark);
  assert.equal(replay.activeReplayVad, null);
  failRun = false;
  launch('a.pcm', undefined);
  await settle();
  assert.equal(actions.length, 3);
  assert.equal(configs.at(-1), 'BALANCED');
  assert.equal(JSON.parse(fileIo.readTextSync('/iso/replay/latest_summary.json')).files.length, 1);
  console.log(
    'PASS debug-only exact replay / reject invalid or busy / reset queued preset / success and failure restoration',
  );
  const assertTimer = (delay) =>
    assert.deepEqual(
      [...timers.values()].map((t) => t.delay),
      [delay],
    );
  assertTimer(90000);
  const beforeSummary = fileIo.readTextSync('/iso/replay/latest_summary.json');
  const beforeMetrics = fileIo.readTextSync('/iso/replay/a.metrics.json');
  put('/iso/replay/a.wav', 'conflict');
  await replay.runOfflineReplayBenchmark('all');
  assert.match(replay.replayStatusText, /同名/);
  assert.equal(actions.length, 3);
  assert.equal(fileIo.readTextSync('/iso/replay/latest_summary.json'), beforeSummary);
  assert.equal(fileIo.readTextSync('/iso/replay/a.metrics.json'), beforeMetrics);
  assertTimer(90000);
  replay.enginesReady = false;
  replay.reloadEngines = async () => {
    assert(replay.isReplayingBenchmark);
    assert.equal(timers.size, 0);
    replay.enginesReady = true;
  };
  await replay.runOfflineReplayBenchmark('missing.pcm');
  assertTimer(90000);
  failRun = true;
  replay.bgCtrl.setKeepScreenOn = async () => {
    replay.uiPreviewSuppressed = true;
  };
  await replay.runOfflineReplayBenchmark('a.pcm');
  assert.match(replay.replayStatusText, /失败/);
  assertTimer(10000);
  let unloaded = 0;
  replay.core.unloadModelsIfIdle = async () => {
    unloaded++;
    return true;
  };
  const timer = timers.get(replay.bgUnloadTimerId);
  timers.delete(replay.bgUnloadTimerId);
  timer.callback();
  await settle();
  assert.equal(unloaded, 1);
  assert(replay.enginesSleepingForIdle);
  replay.bgCtrl.stopSession = async () => {
    throw Error('cleanup failure');
  };
  await assert.rejects(replay.runOfflineReplayBenchmark('missing.wav'), /cleanup failure/);
  assert(!replay.isReplayingBenchmark);
  assertTimer(10000);
  replay.bgCtrl.stopSession = async () => {
    replay.initialized = false;
  };
  await replay.runOfflineReplayBenchmark('missing.wav');
  assert.equal(timers.size, 0);
  console.log('PASS no writes on batch collision / idle timers after wake, errors, background and disposal');
})().catch((e) => {
  console.error(e);
  process.exitCode = 1;
});
