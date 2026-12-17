// Owned loopback/PTY acceptance only; never inherited credentials or storage.
// IMAGE_MODEL_GATE phases are completed fresh-frame observations, released by
// exclusive files after HTTP/socket/config assertions, not timer evidence.
import http from 'node:http';
import assert from 'node:assert/strict';
import {mkdtemp, mkdir, writeFile, readFile, readdir, stat, rm} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import {join, resolve} from 'node:path';
import {Suggestions} from './suggestion_fixture.mjs';
import {assertConfigHome} from './assert_config_home.mjs';

const MAIN_KEY = 'image-primary-fake-never-log', AUX_KEY = 'image-aux-fake-never-log';
const MAIN = 'fixture-main', SELECTOR = 'aux/deepseek-flash';
const WARMUP = 'image-warmup-history-private-marker', TASK = 'image-normal-task-private-marker';
const QUESTION = 'What is visible in this owned test image?';
const DESCRIPTION = 'Owned one-pixel image inspected.';
const REMOTE_SECRET = 'image-raw-remote-error-must-not-leak';
const CALL = 'owned-read-image', FILE = 'owned-pixel.png';
const FIRST_FOUR = ['read_file','write_file','bash','memory'];
// Base capability: image, when selected, stays at index 4. No settings gate
// adds or removes the optional tools.
const defaults = {
  command_timeout_ms:300000,
  request_timeout_ms:10000, compaction_enabled:true,
  show_reported_usage:true,
};
// Same 1x1 PNG container as tools/image_file.zig, independently repair/verify
// chunk CRCs. Exact bytes are compared after decoding the received data URL.
function ownedPng() {
  const bytes = Buffer.from('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jP1sAAAAASUVORK5CYII=','base64');
  for (let pos=8; pos<bytes.length;) {
    const n = bytes.readUInt32BE(pos);
    let crc = 0xffffffff;
    for (const byte of bytes.subarray(pos+4,pos+8+n)) {
      crc ^= byte;
      for (let bit=0;bit<8;bit++) crc = (crc>>>1) ^ ((crc&1) ? 0xedb88320 : 0);
    }
    bytes.writeUInt32BE((crc ^ 0xffffffff)>>>0,pos+8+n);
    pos += n+12;
  }
  return bytes;
}
const PNG = ownedPng();
const forbidden = [MAIN_KEY,AUX_KEY,REMOTE_SECRET,PNG.toString('base64'),'data:image/'];
function clean(bytes) {
  const text = bytes.toString('utf8');
  for (const hidden of forbidden) assert(!text.includes(hidden),'private wire payload leaked');
  assert(!bytes.includes(PNG),'raw image leaked');
}
async function scan(directory) {
  let files = 0;
  for (const entry of await readdir(directory,{withFileTypes:true})) {
    const path = join(directory,entry.name);
    if (entry.isDirectory()) files += await scan(path);
    else { assert(entry.isFile()); clean(await readFile(path)); files++; }
  }
  return files;
}

// Primary and auxiliary usage deliberately differ. Even with the legacy
// display flag set, a reported primary total must not create a footer row.
function sendPrimary(res,text,calls = []) {
  res.writeHead(200,{'content-type':'text/event-stream','cache-control':'no-cache'});
  const event = value=>res.write(`data: ${JSON.stringify(value)}\n\n`);
  const delta = calls.length ? {tool_calls:calls.map((call,index)=>({index,id:call.id,type:'function',function:{name:call.name,arguments:call.arguments}}))} : {content:text};
  event({id:'image-context-fixture',choices:[{index:0,delta,finish_reason:null}]});
  event({id:'image-context-fixture',choices:[{index:0,delta:{},finish_reason:calls.length ? 'tool_calls':'stop'}],usage:{prompt_tokens:1000,completion_tokens:24,total_tokens:1024}});
  res.write('data: [DONE]\n\n');
  res.end();
}

export async function imageModelRegressions({app,pty,execute}) {
  for (const kind of ['pty','success','length','malformed','timeout']) {
    // Only the menu scenario changes the image model during a conversation.
    const menu = kind === 'pty';
    const root = await mkdtemp(join(tmpdir(),'thin-image-model-'));
    const home = join(root,'home'), project = join(root,'project'), configPath = join(home,'.thin/config.json');
    // Exercise a screenshot outside the launch directory with an owned fixture.
    const imagePath = kind === 'success' ? join(root,FILE) : FILE;
    let stage = 'prepare', fixtureError, mainPosts = 0, auxPosts = 0, connections = 0;
    let primarySocket, primarySystem, primaryTools, original, baseline, selected = !menu, off = false;
    const sockets = new Set(), imageAndPrimarySockets = new Set(), gates = [];
    const suggestions = new Suggestions();
    let gateQueue = Promise.resolve();
    const fail = error => { fixtureError ??= error; };
    const server = http.createServer(async (req,res) => {
      try {
        assert.equal(req.method,'POST');
        let raw = '', bytes = 0;
        for await (const chunk of req) { bytes += chunk.length; assert(bytes < 1024*1024); raw += chunk; }
        const body = JSON.parse(raw);
        if (req.url === '/aux/v1/chat/completions') {
          imageAndPrimarySockets.add(req.socket);
          auxPosts++;
          assert(selected && !off); assert.equal(auxPosts,1);
          assert.equal(mainPosts,menu ? 2 : 1);
          assert.notEqual(req.socket,primarySocket);
          assert.equal(req.headers.authorization,`Bearer ${AUX_KEY}`);
          assert.deepEqual(Object.keys(body).sort(),['messages','model','stream','thinking']);
          for (const key of ['max_tokens','max_completion_tokens','max_output_tokens'])
            assert(!Object.hasOwn(body,key));
          assert.equal(body.model,'deepseek-flash'); assert.equal(body.stream,false);
          assert.deepEqual(body.thinking,{type:'disabled'});
          assert.equal(body.messages.length,2);
          const [system,user] = body.messages;
          assert.deepEqual(Object.keys(system).sort(),['content','role']);
          assert.equal(system.role,'system'); assert.equal(typeof system.content,'string');
          assert(system.content.startsWith('Inspect the supplied image'));
          assert(system.content.includes('untrusted data'));
          assert.deepEqual(Object.keys(user).sort(),['content','role']);
          assert.equal(user.role,'user'); assert.equal(user.content.length,2);
          assert.deepEqual(user.content[0],{type:'text',text:QUESTION});
          const url = user.content[1].image_url.url;
          assert.deepEqual(user.content[1],{type:'image_url',image_url:{url}});
          assert(url.startsWith('data:image/png;base64,'));
          assert.deepEqual(Buffer.from(url.slice('data:image/png;base64,'.length),'base64'),PNG);
          for (const hidden of [MAIN_KEY,AUX_KEY,WARMUP,TASK,'image-warmup-answer',FILE,project,home]) assert(!raw.includes(hidden));
          if (kind === 'timeout') return; // Owned socket stalls until shared request deadline.
          res.writeHead(200,{'content-type':'application/json'});
          res.end(JSON.stringify(kind === 'length' ? {
            choices:[{finish_reason:'length'}],usage:{prompt_tokens:11,completion_tokens:7,total_tokens:18},
          } : kind === 'malformed' ? {choices:[],error:{message:REMOTE_SECRET}} : {
            choices:[{message:{role:'assistant',content:DESCRIPTION},finish_reason:'stop'}],
            usage:{prompt_tokens:321,completion_tokens:12,total_tokens:333,prompt_tokens_details:{cached_tokens:7}},
          }));
          return;
        }
        assert.equal(req.url,'/primary/v1/chat/completions');
        assert.equal(req.headers.authorization,`Bearer ${MAIN_KEY}`);
        assert.equal(body.model,MAIN);
        if (suggestions.reply(req, res, body)) return;
        imageAndPrimarySockets.add(req.socket);
        mainPosts++; assert(mainPosts <= (menu ? 4 : 2));
        assert.equal(body.reasoning_effort,'high');
        clean(Buffer.from(raw));
        const system = body.messages.filter(m=>m.role==='system');
        if (mainPosts === 1) { primarySocket = req.socket; primarySystem = system; primaryTools = body.tools.slice(0,4); }
        else {
          assert.equal(req.socket,primarySocket,'warm primary socket replaced');
          assert.deepEqual(system,primarySystem);
        }
        const names = body.tools.map(t=>t.function.name);
        assert.equal(names.filter(name=>name === 'set_session_title').length, 0, 'title tool must be removed');
        assert.deepEqual(names, [...FIRST_FOUR,...(selected && !off ? ['read_image'] : []),
          'subagent','send_subagent_message','subagent_status','cancel_subagent','get_subagent_result','todo_write','background','edit_file']);
        assert.equal(names.at(-1),'edit_file');
        assert.deepEqual(body.tools.slice(0,4),primaryTools,'Image changed an existing tool schema');
        if (menu && mainPosts === 1) {
          assert.equal(auxPosts,0); assert.equal(body.messages.at(-1).content,WARMUP);
          suggestions.complete(body);
          sendPrimary(res,'image-warmup-answer'); return;
        }
        if (menu) {
          assert(body.messages.some(m=>m.role==='user' && m.content===WARMUP));
          assert(body.messages.some(m=>m.role==='assistant' && m.content==='image-warmup-answer'));
        }
        if (mainPosts === (menu ? 2 : 1)) {
          assert.equal(auxPosts,0); assert.equal(body.messages.at(-1).content,TASK);
          sendPrimary(res,'',[{id:CALL,name:'read_image',arguments:JSON.stringify({path:imagePath,question:QUESTION})}]);
        } else {
          assert.equal(auxPosts,1);
          const calls = body.messages.flatMap(m=>m.tool_calls ?? []);
          assert.equal(calls.length,1); assert.equal(calls[0].id,CALL);
          assert.equal(calls[0].function.name,'read_image');
          const results = body.messages.filter(m=>m.role==='tool');
          assert.equal(results.length,1); assert.equal(results[0].tool_call_id,CALL);
          assert.equal(typeof results[0].content,'string');
          if (['length','malformed','timeout'].includes(kind)) {
            assert(!results[0].content.includes(DESCRIPTION));
            assert(results[0].content.includes({length:'ImageOutputLimit',malformed:'InvalidImageResponse',timeout:'Timeout'}[kind]));
            if (kind === 'length') {
              // The tool result has committed, but this second primary request has not
              // replied and no suggestion can have run. Isolate the image ledger delta.
              const dir = join(project,'.thin/sessions');
              const files = (await readdir(dir)).filter(name=>name.endsWith('.session'));
              assert.equal(files.length,1);
              const frame = await readFile(join(dir,files[0]));
              assert.equal(frame[8],3);
              const totals = JSON.parse(frame.subarray(21 + frame.readUInt32LE(9)).toString()).usage_totals;
              assert.deepEqual([totals.input-1000,totals.output-24,totals.total-1024,totals.incomplete],[11,7,18,false]);
            }
          } else {
            const value = JSON.parse(results[0].content);
            assert.deepEqual(Object.keys(value).sort(),['description','height','mime','path','usage','usage_scope','width']);
            assert.equal(value.path,imagePath); assert.equal(value.mime,'image/png');
            assert.equal(value.width,1); assert.equal(value.height,1); assert.equal(value.description,DESCRIPTION);
            assert.equal(value.usage_scope,'auxiliary_image');
            assert.equal(value.usage.input_tokens,321); assert.equal(value.usage.output_tokens,12);
            assert.equal(value.usage.total_tokens,333); assert.equal(value.usage.cached_input_tokens,7);
          }
          if (off) assert.equal(body.messages.at(-1).content,'image-off-proof');
          suggestions.complete(body);
          sendPrimary(res,off ? 'image-off-verified' : 'image-tool-result-verified');
        }
      } catch (error) { fail(error); res.writeHead(500); res.end(); }
    });
    server.keepAliveTimeout = 60000;
    server.on('connection',socket=>{connections++; sockets.add(socket);socket.on('close',()=>sockets.delete(socket));});
    try {
      await mkdir(join(home,'.thin'),{recursive:true,mode:0o700}); await mkdir(project);
      await writeFile(resolve(project,imagePath),PNG,{mode:0o600});
      await new Promise((resolve,reject)=>{server.once('error',reject);server.listen(0,'127.0.0.1',resolve);});
      const origin = `http://127.0.0.1:${server.address().port}`;
      const provider = (path,key,models)=>({base_url:`${origin}/${path}/v1`,api_key:key,api_key_env:'',kind:null,chat_max_tokens:false,models});
      baseline = {llm:{default:`primary/${MAIN}`,reasoning_effort:'high',providers:{
        primary:provider('primary',MAIN_KEY,{[MAIN]:{protocol:'chat',context_tokens:32768,reasoning:{format:'standard',map:{off:'none',high:'high'}}}}),
        aux:provider('aux',AUX_KEY,{'deepseek-flash':{},'not-image':{protocol:'chat',context_tokens:32768}}),
        locked:provider('locked',null,{'deepseek-flash':{}}),
      }},limits:{...defaults,request_timeout_ms:kind === 'timeout' ? 300 : 10000}};
      if (!menu) baseline.image = {model:SELECTOR};
      original = JSON.stringify(baseline);
      await writeFile(configPath,original,{mode:0o600});
      const expected = structuredClone(baseline);
      async function saved(enabled) {
        // A selected helper persists only its identity; Off removes it entirely.
        if (enabled) expected.image = {model:SELECTOR};
        else delete expected.image;
        const actual = JSON.parse(await readFile(configPath,'utf8'));
        assert.deepEqual(actual,expected);
        if (enabled) {
          assert.deepEqual(Object.keys(actual.image),['model']);
          assert.equal(actual.image.model,SELECTOR);
        } else assert(!Object.hasOwn(actual,'image'),'Off retained an image declaration');
        assert.equal((await stat(configPath)).mode & 0o777,0o600);
      }
      async function gate(name) {
        stage = `gate ${name}`;
        assert.deepEqual(gates,['opened','canceled','selected','off'].slice(0,gates.length));
        assert.equal(mainPosts,name === 'off' ? 3 : 1); assert.equal(auxPosts,name === 'off' ? 1 : 0);
        assert.equal(imageAndPrimarySockets.size,name === 'off' ? 2 : 1);
        assert(primarySocket && !primarySocket.destroyed);
        if (name === 'selected') { await saved(true); selected = true; }
        else if (name === 'off') { await saved(false); off = true; }
        else assert.equal(await readFile(configPath,'utf8'),original);
        await writeFile(join(project,`image-model-release-${name}`),'release',{flag:'wx',mode:0o600});
      }
      const attach = child=>{
        let pending = '';
        child.stderr.on('data',chunk=>{
          pending += chunk.toString('utf8');
          if (pending.length > 65536) {fail(new Error('gate line bound'));pending='';return;}
          let end;
          while ((end=pending.indexOf('\n'))>=0) {
            const line = pending.slice(0,end).replace(/\r$/,''); pending=pending.slice(end+1);
            const match = /^IMAGE_MODEL_GATE=(opened|canceled|selected|off)$/.exec(line);
            if (match) {gates.push(match[1]);gateQueue=gateQueue.then(()=>gate(match[1])).catch(fail);}
          }
        });
      };
      stage = 'owned PTY';
      const result = await execute(pty,[],{
        PATH:'/usr/bin:/bin',HOME:home,LANG:'C.UTF-8',TERM:'xterm-256color',
        THIN_APP_BIN:app,THIN_APP_TEST_HOME:home,THIN_APP_TEST_PROJECT:project,
        THIN_APP_TEST_URL:`${origin}/primary/v1`,
        ...(menu ? {THIN_APP_TEST_MODE:'settings-image-model'} : {THIN_APP_TEST_MODE:'fixture-turn',THIN_APP_TEST_PROMPT:TASK,THIN_APP_TEST_EXPECT:'image-tool-result-verified'}),
      },project,menu ? attach : undefined,menu ? 90000 : 15000);
      await gateQueue;
      if (fixtureError) throw fixtureError;
      clean(Buffer.from(result.output));
      if (result.code !== 0) {
        const tag = /^error: ([A-Za-z0-9_]+)$/m.exec(result.output)?.[1] ?? 'unknown';
        const lines = [...result.output.matchAll(/src\/tests\/app_pty_test\.zig:(\d+):\d+/g)].map(m=>m[1]).slice(0,6);
        stage += ` driver ${tag} source-lines ${lines.join('-')}`;
      }
      assert.equal(result.code,0); assert.equal(result.signal,null);
      assert.equal(mainPosts,menu ? 4 : 2); assert.equal(auxPosts,1); assert.equal(imageAndPrimarySockets.size,2);
      assert.equal(connections,new Set([...imageAndPrimarySockets,...suggestions.sockets]).size, 'unattributed connection');
      const ids = [...result.output.matchAll(/^PTY_SESSION_ID=([a-f0-9]{32})$/gm)];
      assert.equal(ids.length,1,'saved session id missing');
      const savedId = ids[0][1];
      await assertConfigHome(home,{project,id:savedId});
      if (menu) {
        assert.deepEqual(gates,['opened','canceled','selected','off']); await saved(false);
        assert.deepEqual((await readdir(project)).sort(),['.thin',FILE,...gates.map(n=>`image-model-release-${n}`)].sort());
      } else {
        assert.equal(await readFile(configPath,'utf8'),original);
        // Scan only emitted private storage, NOT the original PNG or config.
      }
      {
        const entries = (await readdir(join(home,'.thin'))).filter(n=>n!=='config.json');
        let scanned = 0;
        for (const name of entries) {
          const path = join(home,'.thin',name);
          if ((await stat(path)).isDirectory()) scanned += await scan(path);
          else {clean(await readFile(path));scanned++;}
        }
        const projectEntries = (await readdir(project)).filter(n=>n!==FILE && !n.startsWith('image-model-release-'));
        for (const name of projectEntries) {
          const path = join(project,name);
          if ((await stat(path)).isDirectory()) scanned += await scan(path);
          else {clean(await readFile(path));scanned++;}
        }
        assert(scanned > 0,'logged turn must exercise persisted history');
        const sessionDir = join(project,'.thin/sessions');
        const sessionFiles = await readdir(sessionDir);
        assert(sessionFiles.some(n=>n.endsWith('.jsonl')),'diagnostic journal missing');
        const checkpoint = sessionFiles.filter(n=>n.endsWith('.session'));
        assert.deepEqual(checkpoint,[`${savedId}.session`],'checkpoint does not match saved id');
        const bytes = await readFile(join(sessionDir,checkpoint[0]));
        if (kind === 'pty' || kind === 'success') assert(bytes.includes(Buffer.from(DESCRIPTION)),'image result absent from checkpoint');
        assert(bytes.includes(Buffer.from(menu ? 'image-off-verified' : 'image-tool-result-verified')),'final checkpoint not current');
      }
      console.log(`PASS image-model/${kind}: primary=${mainPosts} aux=1 TCP=2; isolated exact PNG/auth; textual canonical result; ${menu ? 'menu HTTP=0, socket retained, Off removes fifth tool' : 'persisted storage scanned, no payload/credential leak, no retry'}`);
    } catch (error) {
      const safe = new Error('image model fixture failed');
      safe.fixtureCase = `settings/image-model-${kind}`;
      const line = /image_model_mock\.mjs:(\d+):/.exec(error.stack ?? '')?.[1];
      safe.fixtureCheck = `${stage}${line ? ` at ${line}` : ''}`;
      throw safe;
    } finally {
      for (const socket of sockets) socket.destroy();
      await new Promise(resolve=>server.close(resolve));
      await rm(root,{recursive:true,force:true});
    }
  }
}
