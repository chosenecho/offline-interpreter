/* Exercise the production asset manager and TTS initialization with HarmonyOS port stubs. */
const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { stripTypeScriptTypes } = require('node:module');

const root = '/app/files/models';
const dataDir = root + '/kokoro-tts/espeak-ng-data';
const cachedZip = '/app/cache/espeak-ng-data.zip';
const members = ['phontab', 'phonindex', 'phondata', 'intonations',
  'en_dict', 'cmn_dict', 'lang/gmw/en', 'lang/gmw/en-US', 'lang/sit/cmn'];

function load(file, name, ports) {
  const source = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets', file + '.ets'), 'utf8')
    .replace(/^import\b[\s\S]*?;[^\S\r\n]*(?:\r?\n|$)/gm, '').replace(/^export /gm, '');
  return Function(...Object.keys(ports), stripTypeScriptTypes(source) + '\nreturn ' + name)(...Object.values(ports));
}

function fixture(missing, defect) {
  const files = new Map();
  let extractions = 0, modelLoads = 0;
  const valid = { size: 1, isFile: () => true };
  const addEspeakData = (skip) => {
    for (const name of members) {
      if (name !== skip) files.set(dataDir + '/' + name, valid);
    }
  };
  if (missing !== undefined) addEspeakData(missing);
  const fileIo = {
    accessSync: p => files.has(p),
    statSync: p => {
      if (!files.has(p)) throw Error('ENOENT: ' + p);
      return files.get(p);
    },
    mkdirSync: p => files.set(p, { size: 1, isFile: () => false }),
    OpenMode: { CREATE: 1, TRUNC: 2, WRITE_ONLY: 4 },
    openSync: p => ({ fd: p }),
    writeSync: (fd, buf) => {
      assert.equal(fd, cachedZip);
      files.set(fd, valid);
      return buf.byteLength;
    },
    closeSync() {},
    unlinkSync: p => files.delete(p),
  };
  const zlib = {
    async decompressFile(source, dest) {
      assert.equal(source, cachedZip);
      assert.equal(dest, dataDir);
      assert.equal(files.has(source), true);
      extractions++;
      addEspeakData();
      if (defect) {
        const member = dest + '/' + defect.name;
        if (defect.stat) files.set(member, defect.stat);
        else files.delete(member);
      }
    },
  };
  const hilog = { warn() {}, info() {}, error() {} };
  const Manager = load('download/OfflineModelManager', 'OfflineModelManager', { fileIo, zlib, hilog });
  const manager = new Manager();
  const modelSpec = manager.catalog.find(model => model.kind === 'KOKORO_MULTILINGUAL_TTS');
  for (const modelFile of modelSpec.files) files.set(root + '/' + modelFile.relativePath, valid);
  manager.init({
    filesDir: '/app/files', cacheDir: '/app/cache',
    resourceManager: {
      async getRawFileContent(name) {
        assert.equal(name, 'espeak-ng-data.zip');
        return new Uint8Array([1, 2, 3]);
      },
    },
  });
  const Config = class {};
  const Tts = load('ai/TtsEngine', 'TtsEngine', {
    hilog, OfflineTtsConfig: Config, OfflineTtsModelConfig: Config, OfflineTtsKokoroModelConfig: Config,
    OfflineTts: class {
      sampleRate = 24000;
      numSpeakers = 103;
      constructor(cfg) {
        assert.equal(cfg.model.kokoro.dataDir, dataDir);
        modelLoads++;
      }
    },
  });
  return { manager, tts: new Tts(), extractions: () => extractions, modelLoads: () => modelLoads,
    restoreExtraction: () => { defect = undefined; } };
}

test('an existing eSpeak tree missing a dictionary or locale file is extracted again', async () => {
  for (const missing of members.slice(4)) {
    const f = fixture(missing);
    assert.equal(f.manager.hasKokoroEspeakData(), false, missing);
    assert.equal(await f.manager.ensureKokoroEspeakData(), dataDir, missing);
    assert.equal(f.extractions(), 1, missing);
    assert.equal(await f.manager.ensureKokoroEspeakData(), dataDir, missing);
    assert.equal(f.extractions(), 1, 'healthy data must not be extracted again');
  }
});

test('incomplete unzip cannot load Kokoro; a later initialization can restore it', async () => {
  const defects = [
    { name: 'en_dict' },
    { name: 'cmn_dict', stat: { size: 0, isFile: () => true } },
    { name: 'lang/sit/cmn', stat: { size: 1, isFile: () => false } },
  ];
  for (const defect of defects) {
    const f = fixture(undefined, defect);
    assert.equal(f.manager.isKindReady('KOKORO_MULTILINGUAL_TTS'), true, 'downloaded model files are present');
    await f.tts.initialize(f.manager);
    assert.equal(f.extractions(), 1, defect.name);
    assert.equal(f.tts.isReady(), false, defect.name);
    assert.equal(f.modelLoads(), 0, defect.name);
    f.restoreExtraction();
    await f.tts.initialize(f.manager);
    assert.equal(f.extractions(), 2, defect.name);
    assert.equal(f.tts.isReady(), true, defect.name);
    assert.equal(f.modelLoads(), 1, defect.name);
  }
});
