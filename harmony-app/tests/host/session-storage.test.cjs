'use strict';
/* Run the actual ArkTS storage methods on Node 24 with a fault-injectable fileIo adapter. */
const {test} = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const {stripTypeScriptTypes} = require('node:module');
const source = fs.readFileSync(path.join(__dirname, '../../entry/src/main/ets/system/SessionStorage.ets'), 'utf8')
  .replace(/^import\b[\s\S]*?;\s*$/gm, '')
  .replace(/^export\s*\{[\s\S]*?\}\s*from[^;]+;/m, '').replace('export class SessionStorage', 'class SessionStorage');
const compile = new Function('fileIo', 'hilog', 'util', stripTypeScriptTypes(source) + ';return SessionStorage');

function fixture(t) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'ark-session-store-'));
  t.after(() => fs.rmSync(root, {recursive:true, force:true}));
  const fds = new Map();
  const fault = {};
  const fsio = {
    OpenMode: {CREATE:fs.constants.O_CREAT,TRUNC:fs.constants.O_TRUNC,WRITE_ONLY:fs.constants.O_WRONLY,READ_ONLY:fs.constants.O_RDONLY,DIR:fs.constants.O_DIRECTORY},
    accessSync:fs.existsSync, mkdirSync:fs.mkdirSync, renameSync(a,b){ if(fault.rename===b) throw Error('rename failed'); fs.renameSync(a,b); },
    listFileSync:fs.readdirSync, unlinkSync(a){ if(fault.unlink===a) throw Error('unlink failed'); fs.unlinkSync(a); },
    readTextSync(p){return fs.readFileSync(p, 'utf8');},
    openSync(p,flags){ const fd=fs.openSync(p,flags); fds.set(fd,p); return {fd}; },
    writeSync(fd,value){
      const p=fds.get(fd), v=typeof value==='string'?Buffer.from(value):Buffer.from(value);
      if (fault.write && p?.includes(fault.write)) throw Error('ENOSPC');
      const n=fault.short && p?.includes(fault.short)?Math.min(1,v.length):v.length;
      return fs.writeSync(fd,v,0,n);
    },
    fsyncSync(fd){if(fault.flush && fds.get(fd)?.includes(fault.flush)) throw Error('fsync failed'); fs.fsyncSync(fd);},
    closeSync(file){const p=fds.get(file.fd);fs.closeSync(file.fd);fds.delete(file.fd);if(fault.close && p?.includes(fault.close)) throw Error('close failed');},
  };
  const Store=compile(fsio,{warn(){},error(){}},{TextEncoder:class {encodeInto(text){return new Uint8Array(Buffer.from(text))}}});
  const open=()=>{const store=new Store();store.init({filesDir:root});return store;};
  const save=(s,id,title)=>s.saveSession(id,title,1,'zh',[{id:1,originalText:'你好🌐',translatedText:null,timestampMs:1}],[],0);
  return {open,save,fault,fds,dir:path.join(root,'sessions')};
}

test('failed/short writes, flush failure and failed replace preserve previous complete UTF-8 JSON and release handles',t=>{
  const {open,save,fault,fds,dir}=fixture(t);const s=open(),id='s_a', body=path.join(dir,id+'.json'),index=path.join(dir,'index.json');
  save(s,id,'原始🌐');
  for (const key of ['write','short','flush','close','rename']) {
    fault[key]=key==='rename'?body:'s_a.json';
    assert.throws(()=>save(s,id,'新标题'));
    delete fault[key];
    assert.equal(s.loadSession(id).meta.title,'原始🌐');
    assert.equal(JSON.parse(fs.readFileSync(index))[0].title,'原始🌐');
    assert.equal(fds.size,0);
    assert.equal(fs.readdirSync(dir).filter(x=>x.includes('.tmp')).length,0);
  }
});

test('body is authoritative after failed index publication, including update, delete and cold start',t=>{
  const {open,save,fault,dir}=fixture(t); let s=open(); const index=path.join(dir,'index.json');
  save(s,'s_a','A');save(s,'s_b','B');
  fault.rename=index;
  assert.throws(()=>save(s,'s_a','更新完成'));
  delete fault.rename;s=open();
  assert.equal(s.listSessions().find(x=>x.id==='s_a').title,'更新完成');
  assert.equal(s.loadSession('s_a').subtitles[0].originalText,'你好🌐');
  fault.unlink=path.join(dir,'s_b.json');
  assert.throws(()=>s.deleteSession('s_b'), error=>!s.constructor.deleteBodyAlreadyRemoved(error));
  delete fault.unlink;
  assert.equal(s.listSessions().some(x=>x.id==='s_b'),true);
  fault.rename=index;
  assert.throws(()=>s.deleteSession('s_b'), error=>s.constructor.deleteBodyAlreadyRemoved(error));
  delete fault.rename;
  assert.deepEqual(open().listSessions().map(x=>x.id),['s_a']);
  assert.deepEqual(s.deleteSession('s_b').map(x=>x.id),['s_a']);
  fs.writeFileSync(index,'{truncated');
  assert.equal(open().listSessions()[0].title,'更新完成');
  fs.unlinkSync(index);
  assert.equal(open().listSessions()[0].id,'s_a');
});
