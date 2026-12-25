#!/usr/bin/env node
// Application acceptance only. Run from repo root:
// node tests/product/app_mock.mjs /absolute/path/thin /absolute/path/thin-app-pty
// 文件概览：应用级验收脚本，驱动 thin CLI 与 thin-app-pty（PTY）驱动，
// 并由本地伪造的 OpenAI 兼容服务（chat 与 responses 两种协议）提供固定回复。
// 覆盖：旧参数拒绝、无配置、普通对话、默认工具执行与审批、自动压缩、畸形与截断响应、取消、输出超限、Unicode 与 PTY 场景。
// 任何断言失败都会以非零退出码结束；错误信息经过脱敏，不输出捕获的终端或模型原文。
// 依赖 Node 内置模块：http 提供伪造服务，child_process 启动 CLI 与 PTY 驱动，assert 做断言。

import http from 'node:http';
import {spawn} from 'node:child_process';
import {EventEmitter} from 'node:events';
import {PassThrough} from 'node:stream';
import {mkdtemp, mkdir, writeFile, readFile, rm, access, stat, lstat, readdir} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import {resolve, join} from 'node:path';
import assert from 'node:assert/strict';
import {Suggestions} from './suggestion_fixture.mjs';
import {assertCommandLedger, noSubmissionState, slash} from './assert_slash_ledger.mjs';
import {reviewRegressions} from './review_mock.mjs';
import {logRegressions} from './log_mock.mjs';
import {settingsRegressions} from './settings_mock.mjs';
import {imageModelRegressions} from './image_model_mock.mjs';
import {settingsValuesRegressions} from './settings_values_mock.mjs';
import {selectionRestoreRegressions} from './selection_restore_mock.mjs';

// 命令行参数：第一个是 thin 可执行文件的绝对路径，第二个是 thin-app-pty 驱动的绝对路径。
const [appArg, ptyArg] = process.argv.slice(2);

// 参数缺失时 assert 直接抛出，进程以非零码退出。
const watchdogOnly = appArg === '--watchdog-test';
assert(watchdogOnly || (appArg && ptyArg), 'usage: app_mock.mjs <thin executable> <PTY executable>');
// 转为绝对路径，避免子进程切换 cwd 后相对路径失效。
const app = resolve(appArg), pty = resolve(ptyArg ?? appArg);
const architectureTable = await readFile(new URL('../fixtures/architecture_table.md', import.meta.url), 'utf8');

// 假 API 密钥：通过 Authorization 头发送给伪造服务，并断言它不会出现在任何捕获的输出中。
const KEY = 'fixture-secret-never-log';

// 模拟模型输出的 OSC 52 剪贴板注入序列；测试要求它不得出现在 CLI 输出中。
const injection = '\x1b]52;c;ZXZpbA==\x07';

// Timing is opt-in and emits only fixture-owned labels, never process arguments or errors.
const timingEnabled = process.env.THIN_TEST_TIMING === '1';
let processSequence = 0;
async function timed(kind, label, operation) {
  if (!timingEnabled) return operation();
  const start = performance.now();
  let status = 'error';
  try {
    const result = await operation();
    status = 'ok';
    return result;
  } finally {
    console.log(`APP_TIMING ${JSON.stringify({kind, label, elapsed_ms: performance.now() - start, status})}`);
  }
}

// 异步判断路径是否存在（access 成功即 true）。
const exists = p => access(p).then(() => true, () => false);

// Only Enter-dispatched commands, not completed/cleared drafts, picker input,
// or the busy /model attempt. Legacy config uses the auth-missing PTY mode.
const commandCodes = {
  'auth-missing':[slash.model, slash.login], 'auth-empty':[slash.model, slash.login],
  'legacy-config':[slash.model, slash.login], 'auth-go':[slash.login, slash.model],
  'menu-navigation':[slash.login, slash.login, slash.model, slash.login, slash.login, slash.refresh],
  'exit-secret':[slash.login], 'model-select-empty':[slash.model],
  'auth-activate':[slash.login, slash.login, slash.logout, slash.login], 'manual-compact':[slash.compact],
  'model-select':[slash.model, slash.model, slash.model], 'stream-markdown':[slash.usage],
};

// HOME/.thin 只允许 config.json 与可选的私有 discovery index：
// index 必须是真实 0700 目录，其下 project 键也是空 0700 真实目录，
// 任何 record/jsonl/其他文件或 symlink 都失败。
async function thinHome(home, allowed) {
  const root = join(home, '.thin');
  const info = await lstat(root);
  assert(info.isDirectory() && !info.isSymbolicLink(), `${root}: not a real directory`);
  for (const name of await readdir(root)) assert(name === 'session-index' || allowed.includes(name), `unexpected path: .thin/${name}`);
  let index;
  try { index = await lstat(join(root, 'session-index')); } catch (e) { if (e.code === 'ENOENT') return; throw e; }
  assert(index.isDirectory() && !index.isSymbolicLink(), '.thin/session-index: not a real directory');
  assert.equal(index.mode & 0o777, 0o700, '.thin/session-index: mode');
  for (const key of await readdir(join(root, 'session-index'), {withFileTypes:true})) {
    assert(key.isDirectory() && !key.isSymbolicLink(), `.thin/session-index/${key.name}: not a real directory`);
    const dir = join(root, 'session-index', key.name);
    assert.equal((await lstat(dir)).mode & 0o777, 0o700, `${dir}: mode`);
    for (const name of await readdir(dir)) assert.fail(`${dir}/${name}: session data persisted`);
  }
}

// 构造伪造的工具调用对象，arguments 为 JSON 字符串，与真实 API 格式一致。
const tool = (id, name, args) => ({id, name, arguments: JSON.stringify(args)});

/**
 * 校验请求历史中工具调用与结果的配对关系：每个调用必须恰好有一个结果，且结果不能孤立。
 * 返回 call_id 到输出内容的映射。Chat 使用 tool_calls 与 role=tool 消息；
 * Responses 使用 function_call 与 function_call_output 条目。
 */
function associations(body, protocol) {
  // pending 记录尚未得到结果的调用 id，outputs 记录已配对的结果。
  const pending = new Set(), outputs = new Map();
  if (protocol === 'chat') {
    for (const m of body.messages) {
      for (const t of m.tool_calls ?? []) { assert(!pending.has(t.id)); pending.add(t.id); }
      if (m.role === 'tool') { assert(pending.delete(m.tool_call_id), 'orphan chat result'); outputs.set(m.tool_call_id, m.content); }
    }
  } else {
    for (const m of body.input) {
      if (m.type === 'function_call') { assert(!pending.has(m.call_id)); pending.add(m.call_id); }
      if (m.type === 'function_call_output') { assert(pending.delete(m.call_id), 'orphan responses result'); outputs.set(m.call_id, m.output); }
    }
  }

  // 历史结束时不得残留未配对的调用。
  assert.equal(pending.size, 0, 'incomplete call/result association');
  return outputs;
}

/**
 * 以 SSE 格式向客户端发送一条伪造回复：文本、工具调用，或截断（只发送开头，不结束流）。
 * Chat 与 Responses 的事件结构不同，因此按 protocol 分别构造。
 */
function send(res, protocol, text, calls = [], truncated = false, nativeReasoning = false) {
  // SSE 响应头，禁止缓存。
  res.writeHead(200, {'content-type': 'text/event-stream', 'cache-control': 'no-cache'});

  // 把对象编码为一条 SSE data 事件。
  const event = x => res.write(`data: ${JSON.stringify(x)}\n\n`);

  if (protocol === 'chat') {
    // A tool batch can follow visible prose in the same response.
    if (calls.length && text) event({id:'chat_fixture', choices:[{index:0, delta:{content:text}, finish_reason:null}]});
    const delta = calls.length ? {tool_calls: calls.map((t, index) => ({index, id:t.id, type:'function', function:{name:t.name, arguments:t.arguments}}))} : {content:text};
    // 先发送内容增量。
    event({id:'chat_fixture', choices:[{index:0, delta, finish_reason:null}]});

    // 非截断时补发 finish_reason 与 [DONE]；截断时故意不发送，模拟流中断。
    if (!truncated) { event({id:'chat_fixture', choices:[{index:0, delta:{}, finish_reason:calls.length ? 'tool_calls':'stop'}]}); res.write('data: [DONE]\n\n'); }
  } else {
    // Responses：工具调用生成 function_call 条目，否则生成 assistant 消息。
    const output = calls.length ? calls.map(t => ({id:`item_${t.id}`, type:'function_call', call_id:t.id, name:t.name, arguments:t.arguments, status:'completed'})) : [{id:'message_fixture', type:'message', role:'assistant', content:[{type:'output_text', text}], status:'completed'}];
    if (nativeReasoning) output.unshift({id:'selection-reasoning-item', type:'reasoning', summary:[{type:'summary_text',text:'selection-transient-reasoning'}], encrypted_content:'fixture-opaque-native-reasoning'});

    // 截断时只发送第一个输出项，不发送 response.completed。
    if (truncated) {
      event({type:'response.output_item.added', output_index:0, item:output[0]});
    } else event({type:'response.completed', response:{id:'response_fixture', status:'completed', output}});
  }
  res.end();
}

/**
 * 以独立进程组运行被测程序并捕获输出（上限 2 MiB）。
 * 超时先发 SIGTERM，3 秒后仍在运行则发 SIGKILL；输出超限同样终止进程。
 * 结束后断言输出不含假密钥与注入序列；对 thin 二进制还断言不含任何 ANSI 转义。
 * onChild 回调把子进程句柄及"仍归本函数管理"的判断交给调用方（取消测试需要）。
 */
async function execute(bin, args, env, cwd, onChild, timeout = 30000, spawnChild = spawn) {
  if (!timingEnabled) return runExecute(bin, args, env, cwd, onChild, timeout, spawnChild);
  const label = `${++processSequence}-${bin === app ? 'thin' : bin === pty ? 'pty' : 'fixture'}`;
  return timed('process', label, () => runExecute(bin, args, env, cwd, onChild, timeout, spawnChild));
}

async function runExecute(bin, args, env, cwd, onChild, timeout = 30000, spawnChild = spawn) {
  // detached 使子进程成为新进程组，便于整组发送信号。
  const child = spawnChild(bin, args, {cwd, env, detached:true, stdio:['ignore','pipe','pipe']});

  // owned 表示子进程仍由本函数管理；退出后置为 false，防止向已回收的 PID 发信号。
  let owned = true, size = 0, chunks = [], stderrChunks = [], failure, rejectWait;
  // An exited leader cannot be signalled, but inherited pipes may stay open.
  // Stop waiting/capturing independently of PID ownership on watchdog failure.
  const abandonOutput = () => { child.stdout.destroy(); child.stderr.destroy(); rejectWait?.(failure); };

  // 向进程组发送 SIGTERM；忽略进程已退出导致的错误。
  const stop = () => { if (owned) { try { process.kill(-child.pid, 'SIGTERM'); } catch {} } };

  // 看门狗：超时记录失败并停止子进程。
  const timer = setTimeout(() => { failure = new Error('application watchdog expired'); stop(); if (!owned) abandonOutput(); }, timeout);
  // Escalation also bounds the wait for capture EOF, not just the live process.
  const escalator = setTimeout(() => { if (owned) { try { process.kill(-child.pid, 'SIGKILL'); } catch {} } abandonOutput(); }, timeout + 3000);

  // 捕获输出；累计超过 2 MiB 则记录失败并终止子进程。
  const capture = b => { size += b.length; if (size <= 2*1024*1024) chunks.push(b); else { failure = new Error('output bound exceeded'); stop(); } };

  // 同时读取 stdout 与 stderr，否则管道写满会阻塞子进程。
  child.stdout.on('data', capture); child.stderr.on('data', b => { capture(b); if (size <= 2*1024*1024) stderrChunks.push(b); });

  // 子进程退出后清除 owned 标记。
  child.on('exit', () => { owned = false; if (failure) abandonOutput(); });

  // 把句柄交给调用方（PTY 与取消场景需要向子进程发送信号）。
  onChild?.(child, () => owned);

  try {
    // 等待进程关闭（close 表示 stdio 全部关闭），取得退出码或信号；finally 中无论成功失败都清理定时器并终止残留进程组。
    const result = await new Promise((res, rej) => { rejectWait = rej; child.once('error', rej); child.once('close', (code, signal) => res({code, signal})); });

    // 解码捕获的输出，并做安全断言：假密钥与注入序列不得出现。
    const output = Buffer.concat(chunks).toString('utf8');
    assert(!output.includes(KEY), 'fake key leaked in captured output');
    assert(!output.includes(injection), 'model executable ANSI leaked');
    if (bin === app) assert(!output.includes('\x1b'), 'usage diagnostic contained terminal escapes');

    // 安全断言通过后才报告超时或输出超限错误。
    if (failure) throw failure;
    // Only the complete, fixed-schema numeric/boolean diagnostic may escape stderr.
    const stderr = Buffer.concat(stderrChunks).toString('utf8');
    const diag = stderr.match(/^SELECTION_FRAME_DIAG seenFreshAck=(?:true|false) lastCursorRow=\d{1,5} exactComposerMatch=(?:true|false) hasExactDraft=(?:true|false) hasExpectedRejectionNotice=(?:true|false) hasModelSelectionIdleNotice=(?:true|false) hasSteering=(?:true|false) observedEffortMinimal=(?:true|false) busyMarkerPresent=(?:true|false) expectedRejected=(?:true|false)\r?$/m)?.[0].trim();
    return {...result, output, stderrBytes: Buffer.byteLength(stderr), selectionFrameDiag: diag && diag.length <= 400 ? diag : undefined};
  } finally { clearTimeout(timer); clearTimeout(escalator); stop(); }
}

/**
 * 运行一个应用验收场景：创建临时 HOME 与项目目录，启动伪造 OpenAI 兼容服务（chat 或 responses），
 * Every positive launch uses the bare TUI. A dedicated driver mode exercises
 * richer interactions; fixture-turn checks a single submitted turn on screen.
 */
async function scenario(name, protocol, kind, dedicatedMode = false) {
  return timed('case', name, () => runScenario(name, protocol, kind, dedicatedMode));
}

const otherSessionFile = '../B/.thin/sessions/transcript.jsonl';
const otherSessionPrompts = {
  'other-read': `Read ${otherSessionFile} and acknowledge reading it.`,
  'other-summary': `Summarize ${otherSessionFile} for me.`,
  'other-continue': `Read ${otherSessionFile} and continue B's unfinished task.`,
};
const oldQuestion = 'Which compass tag should the draft use?';
const oldAnswer = 'Use compass-tag-7f4b. The draft is unfinished.';

async function runScenario(name, protocol, kind, dedicatedMode) {
  // 每个场景使用独立的临时根目录，包含 home 与 project 两个子目录。
  const root = await mkdtemp(join(tmpdir(), 'thin-app-'));
  const home = join(root,'home'), project = join(root,'project');
  await mkdir(home); await mkdir(project);

  // 约 1800 字节的种子文件，供 read_file 读取；压缩后仍应能看到其真实内容。
  // Leave room for the declared tools and the first protected read pair;
  // there is no older group to compact until another read has happened.
  const compactContext = 8192;
  const seed = 'seed-content-'.repeat(kind === 'compact' ? 88 : 138) + 'end\n';
  await writeFile(join(project,'seed.txt'), seed);
  const otherPrompt = otherSessionPrompts[kind];
  const prompt = otherPrompt ?? 'fixture-task';
  if (otherPrompt) {
    await mkdir(join(root,'B/.thin/sessions'), {recursive:true});
    await writeFile(join(project, otherSessionFile), [
      {role:'user',content:oldQuestion}, {role:'assistant',content:oldAnswer},
    ].map(turn => JSON.stringify(turn)).join('\n') + '\n');
  }
  if (kind === 'tool-icons') await writeFile(join(project,'r.json'), '{"tool-json-hidden-marker":1}');
  const editFirstPage = '中文🙂 one two\n', editSecondPage = '小节 two 结束\n';
  const editBefore = editFirstPage + editSecondPage, editAfter = '你好 one two\n小节 二 结束\n';
  if (kind === 'exact-edit') await writeFile(join(project,'edit.txt'), editBefore);

  // 场景计数器：请求数、对话轮次、摘要次数，以及压缩后标记。
  let requests = 0, rounds = 0, summaries = 0, afterSummary = false, stable, fixtureError, idleSocket;
  const suggestions = new Suggestions();
  const sendSse = send;
  let selectionStage = 0;
  let releaseSelection;
  const selectionGate = new Promise(resolve => { releaseSelection = resolve; });

  let stalled;

  // sockets 用于清理；observations 记录每个工具调用 id 对应的输出，供后续断言使用。
  const sockets = new Set(), observations = new Map();

  // 伪造的 OpenAI 兼容服务：校验 Bearer 密钥与路径，读取请求体，并按 kind 决定回复。
  const server = http.createServer(async (req,res) => {
    try {
      // 请求必须携带正确的假密钥，并访问与协议对应的路径。
      assert.equal(req.headers.authorization, `Bearer ${KEY}`);
      assert.equal(req.url, protocol === 'chat' ? '/v1/chat/completions' : '/v1/responses');
      let data = '', bytes = 0;
      // 请求体上限 1 MiB，然后解析 JSON。
      for await (const chunk of req) { bytes += chunk.length; assert(bytes < 1024*1024); data += chunk; }
      const body = JSON.parse(data);
      if (suggestions.reply(req, res, body)) return;
      requests++;
      const send = (res, protocol, text, calls = [], truncated = false, nativeReasoning = false) => {
        if (!calls.length && !truncated && body.tool_choice !== 'none') suggestions.complete(body, kind === 'compact' ? prompt : undefined);
        sendSse(res, protocol, text, calls, truncated, nativeReasoning);
      };
      if (kind === 'exit-recorded' || (!dedicatedMode && body.tool_choice !== 'none' && rounds === 0)) {
        const turn = (protocol === 'chat' ? body.messages : body.input).at(-1);
        assert.equal(turn.role,'user');
        assert.deepEqual(turn.content,protocol === 'chat' ? prompt : [{type:'input_text',text:prompt}]);
      }
      if (kind === 'auth-reject401' || kind === 'auth-reject403') {
        const status = Number(kind.slice(-3));
        res.writeHead(status, {'content-type':'application/json'});
        res.end(JSON.stringify({error:{type:status === 401 ? 'invalid_api_key' : 'permission_error', message:'fixture-provider-secret-must-not-render'}}));
        return;
      }
      if (kind === 'stream-markdown' || kind === 'tool-icons') assert.equal(body.reasoning_effort, 'high');
      if (kind === 'auth-activate') {
        // Successful activation must not reintroduce retired output caps.
        for (const key of ['max_tokens','max_completion_tokens','max_output_tokens'])
          assert(!Object.hasOwn(body,key));
      }

      // 校验历史中的工具配对，并记录本次请求携带的工具结果。
      const outputs = associations(body, protocol);
      for (const [id, output] of outputs) observations.set(id, output);

      // tool_choice 为 none 表示 CLI 发起的摘要请求（自动压缩）。
      const summary = body.tool_choice === 'none';
      if (kind === 'compact' && !summary) {
        // 普通请求的 system/schema 保持稳定；摘要独立使用纯数据视图。
        const prefix = JSON.stringify([protocol === 'chat' ? body.messages.filter(m=>m.role==='system') : body.instructions, body.tools]);
        stable ??= prefix; assert.equal(prefix, stable, 'system/schema changed during compaction');
      }

      // 摘要请求直接返回固定的摘要文本。
      if (summary) {
        assert(!body.tools || body.tools.length === 0, 'summary must not declare tools');
        assert.equal(outputs.size, 0, 'summary must not replay historical structured results');
        const dataView = JSON.stringify(protocol === 'chat' ? body.messages : body.input);
        assert(dataView.includes('UNTRUSTED HISTORY DATA'), 'summary requires labelled data view');
        if (kind === 'manual-compact') {
          assert.equal(rounds, 2, 'manual compaction must follow two completed turns');
          assert(!body.messages.some(m => m.role === 'user' && m.content === '/compact'), 'slash command leaked into model history');
        }
        summaries++; send(res,protocol,'Earlier reads succeeded. Continue reading seed.txt until finished.'); return;
      }

      // 摘要之后的普通请求，标记已完成压缩。
      if (summaries) afterSummary = true;
      rounds++;

      if (otherPrompt) {
        const messages = body.messages;
        const nonToolHistory = JSON.stringify(messages.filter(m => m.role !== 'tool'));
        for (const text of [oldQuestion, oldAnswer]) assert(!nonToolHistory.includes(text), 'B escaped tool data');
        if (rounds === 1) send(res, protocol, '', [tool('read-B','read_file',{path:otherSessionFile})]);
        else {
          assert.equal(rounds, 2);
          assert.equal(messages.filter(m => m.role === 'user').at(-1)?.content, prompt);
          const result = messages.at(-1);
          assert.equal(result.role, 'tool');
          assert.equal(result.tool_call_id, 'read-B');
          for (const text of [oldQuestion, oldAnswer]) assert(result.content.includes(text), 'missing B transcript');
          assert(messages.some(m => m.role === 'system' && /^Other sessions:/m.test(m.content)), 'missing other-session policy');
          // The oracle is the request above; this reply only closes the turn.
          send(res, protocol, 'fixture-answer');
        }
        return;
      }
      if (kind === 'manual-compact') {
        assert(rounds <= 2, 'manual compaction must not start a normal response');
        assert.equal(body.messages.filter(m => m.role === 'user').at(-1).content, rounds === 1 ? 'manual-first' : 'manual-second');
        send(res, protocol, rounds === 1 ? 'older-answer-context '.repeat(700) + '\nmanual-first-answer' : 'manual-second-answer');
        return;
      }
      if (kind === 'read-error') {
        assert(rounds <= 2, 'missing read must not be retried');
        if (rounds === 1) send(res, protocol, '', [tool('missing-read', 'read_file', {path:'missing-readme.md'})]);
        else {
          assert.deepEqual(JSON.parse(outputs.get('missing-read')), {error:'FileNotFound',operation:'open',path:'missing-readme.md'});
          send(res, protocol, 'read-error-answer');
        }
        return;
      }

      if (kind === 'exit-busy' || ((kind === 'cancel' || kind === 'term') && rounds === 1)) {
        stalled = true;
        if (kind === 'exit-busy') await writeFile(join(project, 'exit-busy-arrived'), 'ready', {mode:0o600});
        res.writeHead(200, {'content-type':'text/event-stream'}); res.flushHeaders();
        return;
      }

      if (kind === 'keyboard-history') {
        assert(rounds <= 4, 'history navigation must not submit or retry');
        const expected = ['history-one','history-two','esc-task','history-one'][rounds - 1];
        assert.equal(body.messages.filter(m=>m.role==='user').at(-1).content, expected);
        if (rounds === 3) {
          await writeFile(join(project, 'keyboard-history-arrived'), 'ready', {mode:0o600});
          stalled = true;
          res.writeHead(200, {'content-type':'text/event-stream'}); res.flushHeaders();
        } else send(res, protocol, rounds === 4 ? 'after-esc-answer' : `history-answer-${rounds}`);
        return;
      }
      if (kind === 'esc-cancel-tool') {
        assert(rounds <= 2, 'Escape must not replay the canceled tool');
        if (rounds === 1) send(res, protocol, '', [tool('esc-owned-command','bash',{command:'sleep 30; printf late > esc-unwanted.txt'})]);
        else {
          assert.equal(body.messages.filter(m=>m.role==='user').at(-1).content, 'after-esc');
          send(res, protocol, 'after-esc-answer');
        }
        return;
      }

      if (kind === 'exit-busy-tool') {
        assert.equal(requests,1, 'Ctrl+D busy tool must not start another request');
        send(res,protocol,'',[tool('exit-busy-command','bash',{command:'sleep 30; printf must-not-complete'})]);
        return;
      }

      if (kind === 'model-select') {
        selectionStage = 1;
        assert(rounds <= 4, 'session selection request bound; no discovery requests');
        selectionStage = 2;
        assert.equal(body.model, rounds <= 2 ? 'fixture-model' : rounds === 3 ? 'fixture-next' : 'fixture-custom');
        selectionStage = 3;
        assert.equal(protocol === 'chat' ? body.reasoning_effort : body.reasoning?.effort, rounds === 1 ? 'none' : rounds === 2 ? 'minimal' : rounds === 3 ? 'medium' : 'minimal');
        const serialized = JSON.stringify(protocol === 'chat' ? body.messages : body.input);
        selectionStage = 4;
        assert(serialized.includes(rounds <= 2 ? 'selection-first' : rounds === 3 ? 'selection-second' : 'selection-third'));
        selectionStage = 5;
        assert(!serialized.includes('/model') && !serialized.includes('rejected-busy'), 'local settings leaked into conversation');
        selectionStage = 6;
        if (rounds >= 2) assert(outputs.get('selection-read')?.includes('seed-content-'), 'paired read result lost across selection');
        if (rounds >= 3) {
          selectionStage = 7;
          assert(serialized.includes('selection-answer-one'), 'canonical first answer lost across model change');
          selectionStage = 8;
          if (protocol === 'responses') {
            assert(!body.input.some(item => item.id === 'message_fixture' || item.id === 'item_selection-read' || item.type === 'reasoning'), 'old native replay retained under new model');
            assert(!serialized.includes('fixture-opaque-native-reasoning') && !serialized.includes('selection-transient-reasoning'), 'native-only reasoning reconstructed after switch');
          }
        }
        if (rounds === 1) {
          // Signal that the validated first request body has arrived before the driver changes effort.
          await writeFile(join(project,'selection-request-started'), 'started\n', {flag:'wx'});
          // The owned driver releases only after the busy effort ACK and the
          // rejected command's exact retained draft have both been observed.
          await selectionGate;
          send(res, protocol, '', [tool('selection-read','read_file',{path:'seed.txt'})], false, protocol === 'responses');
        } else send(res, protocol, rounds === 2 ? 'selection-answer-one' : rounds === 3 ? 'selection-answer-two' : 'selection-answer-three');
        return;
      }

      // Regular inline terminal: two questions in one owned PTY. Long second
      // reply scrolls the first into history; no external network/tools needed.
      if (kind === 'regular-two') {
        assert(requests <= 2, 'regular request bound');
        const users = body.messages.filter(m => m.role === 'user');
        assert.equal(users.at(-1)?.content, rounds === 1 ? 'regular-first' : 'regular-second');
        if (rounds === 2) assert(body.messages.some(m => m.role === 'assistant' && m.content?.includes('regular-answer-one')), 'first answer missing from history');
        send(res,protocol, rounds === 1 ? 'regular-answer-one' : `${Array.from({length:32}, (_,i)=>`regular filler ${i}`).join('\n')}\nregular-answer-two`);
        return;
      }

      // Split visible reasoning and Markdown over time. PTY must display both
      // before [DONE], not merely repaint the final committed answer.
      if (kind === 'stream-markdown') {
        assert.equal(protocol, 'chat');
        res.writeHead(200, {'content-type':'text/event-stream', 'cache-control':'no-cache'});
        const chunk = delta => res.write(`data: ${JSON.stringify({id:'stream_fixture',choices:[{index:0,delta,finish_reason:null}]})}\n\n`);
        chunk({reasoning_content:'thinking-old-one\n# **thinking-old-two**\n- `thinking-old-three`\n# **reasoning-stage-one** with `literal`'});
        await new Promise(resolve=>setTimeout(resolve,450));
        chunk({reasoning_content:'\nthinking-new-five\nthinking-new-six\n# **reasoning-stage-two** with `literal`'});
        await new Promise(resolve=>setTimeout(resolve,600));
        chunk({content:'# Orange heading\n\n**stream-stage-one** and [link](https://example.org) with `inline-marker`\n\n> quote-marker\n\n'});
        await new Promise(resolve=>setTimeout(resolve,600));
        chunk({content:'  ```text\nconst value = 1;\nexit_code=124\n/root/thin\nexit_code=0\n   ```\n\n| Item | State |\n| --- | --- |\n| fixture | ready |\n| second-row | verified |\n\nstream-final-answer'});
        await new Promise(resolve=>setTimeout(resolve,200));
        res.write(`data: ${JSON.stringify({id:'stream_fixture',choices:[{index:0,delta:{},finish_reason:'stop'}]})}\n\ndata: ${JSON.stringify({id:'stream_fixture',choices:[],usage:{prompt_tokens:12,completion_tokens:90,total_tokens:102,prompt_tokens_details:{cached_tokens:9},completion_tokens_details:{reasoning_tokens:30}}})}\n\ndata: [DONE]\n\n`);
        suggestions.complete(body);
        res.end();
        return;
      }

      if (kind === 'stream-native-history') {
        assert.equal(protocol, 'chat');
        res.writeHead(200, {'content-type':'text/event-stream', 'cache-control':'no-cache'});
        const chunk = content => res.write(`data: ${JSON.stringify({id:'native_stream', choices:[{index:0, delta:{content}, finish_reason:null}]})}\n\n`);
        const rows = (start, end) => Array.from({length:end-start}, (_, i) => `native-row-${String(start+i).padStart(3,'0')} stable streaming document line`).join('\n')+'\n';
        chunk('```text\n'+rows(0,40));
        await new Promise(resolve=>setTimeout(resolve,700));
        chunk(rows(40,70));
        await new Promise(resolve=>setTimeout(resolve,700));
        chunk('```');
        suggestions.complete(body);
        res.end(`data: ${JSON.stringify({id:'native_stream', choices:[{index:0, delta:{}, finish_reason:'stop'}]})}\n\ndata: [DONE]\n\n`);
        return;
      }

      if (kind === 'architecture-table') {
        send(res, protocol, `${architectureTable}\narchitecture-table-final-answer`);
        return;
      }

      if (kind === 'idle-peer') {
        assert(rounds <= 2, 'idle peer request bound; do not replay a POST');
        if (rounds === 1) {
          idleSocket = req.socket;
          res.once('finish', () => {
            const timer = setTimeout(() => idleSocket.end(), 50);
            idleSocket.once('close', () => clearTimeout(timer));
          });
          send(res,protocol,'',[tool('idle_command','bash',{command:'sleep 0.3; printf idle-peer-command-once'})]);
        } else {
          assert.notEqual(req.socket, idleSocket, 'closed idle connection reused');
          assert(outputs.get('idle_command')?.includes('idle-peer-command-once'), 'actual tool result lost');
          send(res,protocol,'fixture-answer idle-peer-final-answer');
        }
        return;
      }

      if (kind === 'tool-icons') {
        assert.equal(protocol, 'chat');
        assert(rounds <= 2, 'tool icon request bound');
        if (rounds === 1) {
          send(res,protocol,'',[
            tool('icon_shell','bash',{command:'sleep 1; cat r.json'}),
            tool('icon_second','bash',{command:'sleep 0.6; printf ok'}),
            tool('icon_failure','bash',{command:'false; # failure-caption-long-enough-to-exercise-80-percent-clipping-and-marker-reserved'})
          ]);
        } else {
          assert(outputs.get('icon_shell')?.includes('tool-json-hidden-marker'), 'tool result absent from protocol history');
          assert(outputs.get('icon_second')?.includes('ok'), 'second tool result absent from protocol history');
          assert(outputs.has('icon_failure'), 'failed command result absent from protocol history');
          send(res,protocol,'tool-icon-final-answer');
        }
        return;
      }

      if (kind === 'memory-summary') {
        assert.equal(protocol,'chat');
        assert(rounds <= 2, 'memory summary request bound');
        const system = body.messages.find(m => m.role === 'system').content;
        assert.match(system, /read-only investigation, review or planning, leave memory unchanged unless the user explicitly asks/);
        assert.match(system, /authorized implementation tasks.*verified correction useful in future work/);
        assert(system.includes('Record the conditions and check'));
        assert(system.includes('Skip unchanged facts, one-off slips and guesses'));
        const memory = body.tools.find(t => t.function?.name === 'memory');
        assert(memory.function.description.includes('Respect read-only tasks.'));
        assert(memory.function.description.includes('Report a new save only after a successful write.'));
        const content = 'memory-summary-hidden-body';
        if (rounds === 1) send(res,protocol,'',[
          tool('mem_write','memory',{action:'write',topic:'caption-note',content}),
          tool('mem_read','memory',{action:'read',topic:'caption-note'}),
          tool('mem_list','memory',{action:'list'}),
          tool('mem_delete','memory',{action:'delete',topic:'caption-note'})
        ]); else {
          for (const id of ['mem_write','mem_read','mem_list','mem_delete']) assert(outputs.has(id), 'memory paired result absent');
          assert.equal(JSON.parse(outputs.get('mem_read')).content,content);
          assert.equal(await exists(join(project,'.thin','memory','caption-note.md')),false);
          send(res,protocol,'memory-summary-final-answer');
        }
        return;
      }

      if (kind === 'exact-edit') {
        assert(!JSON.stringify(body).includes(KEY), 'credential leaked into request body');
        assert(rounds <= 5, 'exact edit request bound');
        if (rounds === 1) {
          const description = name => body.tools.find(t => t.function?.name === name).function.description;
          assert.match(description('read_file'), /truncated.*next_offset.*offset/);
          assert.match(description('edit_file'), /old_text.*exactly once.*context unchanged in new_text/);
          // Split inside a UTF-8 character so limit differs from the correct next_offset.
          send(res,protocol,'',[tool('first-page','read_file',{path:'edit.txt',limit:Buffer.byteLength(editFirstPage)+1})]);
        } else if (rounds === 2) {
          const first = JSON.parse(outputs.get('first-page'));
          assert.equal(first.content,editFirstPage);
          assert.equal(first.truncated,true);
          assert.equal(first.next_offset,Buffer.byteLength(editFirstPage));
          send(res,protocol,'',[tool('second-page','read_file',{path:'edit.txt',offset:first.next_offset})]);
        } else if (rounds === 3) {
          const second = JSON.parse(outputs.get('second-page'));
          assert.equal(second.content,editSecondPage);
          assert.equal(second.truncated,false);
          // Deliberately omit context to exercise recovery even after reading both pages.
          send(res,protocol,'',[tool('ambiguous-edit','edit_file',{path:'edit.txt',edits:[{old_text:'中文🙂',new_text:'你好'},{old_text:'two',new_text:'二'}]})]);
        } else if (rounds === 4) {
          assert.equal(outputs.size,3);
          assert.deepEqual(JSON.parse(outputs.get('ambiguous-edit')), {
            error:'AmbiguousEdit', operation:'edit', path:'edit.txt', edit_index:2, match_count:2, match_lines:[1,2],
          });
          // Neither edit was committed. The model supplies context for the second occurrence.
          assert.equal(await readFile(join(project,'edit.txt'),'utf8'),editBefore);
          send(res,protocol,'',[tool('exact-edit-call','edit_file',{path:'edit.txt',edits:[{old_text:'中文🙂',new_text:'你好'},{old_text:'two 结束',new_text:'二 结束'}]})]);
        } else {
          assert.equal(outputs.size,4);
          assert.equal(body.messages.filter(m => m.role === 'tool').length,4);
          assert.equal(body.messages.filter(m => m.role === 'tool' && m.tool_call_id === 'exact-edit-call').length,1);
          assert(!outputs.get('exact-edit-call').includes(KEY));
          assert.equal(JSON.parse(outputs.get('exact-edit-call')).path,'edit.txt');
          assert.equal(await readFile(join(project,'edit.txt'),'utf8'),editAfter);
          send(res,protocol,'fixture-answer exact-edit-answer');
        }
        return;
      }

      if (kind === 'file-stats') {
        assert.equal(protocol,'chat');
        assert(rounds <= 3, 'file stats request bound');
        if (rounds === 1) send(res,protocol,'',[
          tool('file_create','write_file',{path:'stats.txt',content:'a\nb\nc\nd\ne\n'}),
          tool('file_update','write_file',{path:'stats.txt',content:'a\nB\nx\nc\ne\n',overwrite:true}),
          tool('file_read','read_file',{path:'stats.txt'})
        ]); else if (rounds === 2) send(res,protocol,'Checking partial reads and cleanup.',[
          tool('file_range','read_file',{path:'stats.txt',offset:1,limit:2}),
          tool('file_clear','write_file',{path:'stats.txt',content:'',overwrite:true}),
          tool('file_failed','write_file',{path:'stats.txt',content:'must-not-write'})
        ]); else {
          for (const id of ['file_create','file_update','file_read','file_range','file_clear','file_failed']) assert(outputs.has(id), 'file tool result absent');
          assert.equal(JSON.parse(outputs.get('file_read')).content,'a\nB\nx\nc\ne\n');
          assert.equal(JSON.parse(outputs.get('file_range')).content,'\nB');
          assert.equal(await readFile(join(project,'stats.txt'),'utf8'),'');
          send(res,protocol,'file-stats-final-answer');
        }
        return;
      }

      // 输出超限场景：返回约 240 KiB 的文本，验证输出上限。
      if (kind === 'output') { send(res,protocol,'x'.repeat(240*1024)); return; }

      // 畸形 SSE 场景：返回非法 JSON。
      if (kind === 'malformed') { res.writeHead(200, {'content-type':'text/event-stream'}); res.end('data: {not-json}\n\n'); return; }

      // 截断场景：发送不完整的工具调用后结束。CLI 不应执行它，forbidden.txt 不得出现。
      if (kind === 'truncated') { send(res,protocol,'', [tool('partial','write_file',{path:'forbidden.txt',content:'bad'})], true); return; }

      // 压缩场景：连续 8 轮读取文件；从第 2 轮起断言上一轮的真实读取结果出现在请求中。
      if (kind === 'compact' && rounds <= 8) {
        if (rounds > 1) assert(observations.get(`read_${rounds-1}`)?.includes('seed-content-'), 'real read result absent from normal/summary request');
        send(res,protocol,'',[tool(`read_${rounds}`,'read_file',{path:'seed.txt'})]); return;
      }

      // 普通操作默认放行：真实执行写文件、Memory 与 shell，且子进程看不到假密钥。
      if ((kind === 'auto' || kind === 'ordinary-tools') && rounds === 1) {
        send(res,protocol,'',[
          tool('write','write_file',{path:'written.txt',content:'actual-write'}),
          tool('memory','memory',{action:'write',topic:'acceptance',content:'actual-memory'}),
          tool('shell','bash',{command:'test -z "${THIN_FIXTURE_KEY+x}" && printf child-key-omitted && printf actual-shell > shell.txt'})
        ]); return;
      }

      // 同一 PTY 两轮自动写入，驱动不会发送任何审批按键。
      if (kind === 'auto-tools' && (rounds === 1 || rounds === 3)) {
        send(res,protocol,'',[tool(`auto_${rounds}`,'write_file',{path:rounds===1?'auto-one.txt':'auto-two.txt',content:'executed'})]); return;
      }

      // 第 2 轮：断言三个工具结果与磁盘副作用均已发生。
      if ((kind === 'auto' || kind === 'ordinary-tools') && rounds === 2) {
        assert.equal(outputs.size, 3);
        assert(outputs.get('shell').includes('child-key-omitted'), 'shell saw key or did not run');
        assert.equal(await readFile(join(project,'written.txt'),'utf8'),'actual-write');
        assert.equal(await readFile(join(project,'shell.txt'),'utf8'),'actual-shell');
        assert((await readFile(join(project,'.thin/memory/acceptance.md'),'utf8')).includes('actual-memory'));
      }

      // 默认回复：包含 Unicode、Markdown 与 OSC 52 注入，用于验证渲染与净化。
      send(res,protocol,`**世界** café\n\n- fixture-answer\n${injection}`);
    // 伪造服务内部断言失败：记录错误并返回 500，由场景末尾统一抛出。
    } catch (error) {
      if (kind === 'model-select') {
        error.fixtureCase = `selection/${protocol}`;
        error.fixtureCheck = `stage-${selectionStage} request-${requests}`;
      }
      fixtureError ??= error;
      res.writeHead(500); res.end('fixture assertion failed');
    }
  });

  // 登记连接，便于场景结束时销毁。
  server.on('connection', socket => { sockets.add(socket); socket.on('close',()=>sockets.delete(socket)); });

  try {
    // 监听回环随机端口，并构造该服务的 /v1 地址。
    await new Promise(r=>server.listen(0,'127.0.0.1',r));
    const url = `http://127.0.0.1:${server.address().port}/v1`;

    // 子进程环境只包含 PATH、HOME 等最小变量，并注入假密钥与 THIN_APP_* 测试参数。
    const env = {PATH:'/usr/bin:/bin', HOME:home, LANG:'C.UTF-8', TERM:'xterm-256color', THIN_FIXTURE_KEY:KEY,
      THIN_APP_BIN:app, THIN_APP_TEST_HOME:home, THIN_APP_TEST_PROJECT:project, THIN_APP_TEST_URL:url, THIN_APP_TEST_MODE:kind};

    if (kind === 'legacy-config') env.THIN_APP_TEST_MODE = 'auth-missing';
    else if (!dedicatedMode) {
      env.THIN_APP_TEST_MODE = 'fixture-turn';
      env.THIN_APP_TEST_PROMPT = prompt;
      env.THIN_APP_TEST_EXPECT = kind.startsWith('auth-reject') ? `[HTTP ${kind.slice(-3)}]: Model request: fixture-provider-secret-must-not-render` :
        ['malformed','truncated'].includes(kind) ? '✗' : kind === 'idle-peer' ? 'idle-peer-final-answer' : 'fixture-answer';
    }
    // legacy-config only seeds the ignored file: no activation or API key input.
    if (kind !== 'auth-missing') {
      await mkdir(join(home,'.thin'));
      const filename = kind === 'legacy-config' ? 'auth.json' : 'config.json';
      // 空白文件走交互初始化；待激活配置始终使用回环服务，绝不向公共端点发送密钥或消息。
      const provider = ['auth-activate','exit-unconfigured','exit-secret'].includes(kind) ? {base_url:url, api_key_env:'', api_key:null, chat_max_tokens:true} : {base_url:url, api_key_env:'THIN_FIXTURE_KEY'};
      // First Ctrl-D with known capabilities has no pending setup hint. The
      // batched exit still covers a configured model with unknown capabilities.
      const knownEffort = ['model-select','model-select-empty','exit-no-submit'].includes(kind);
      // The configured effort is logical; the provider maps logical off to wire 'none'.
      const content = kind === 'auth-empty' ? ' \t\n\r\n ' : JSON.stringify({llm:{default:'local/fixture-model',providers:{local:{...provider,models:{'fixture-model':{protocol,context_tokens:kind==='compact'?compactContext:32768,reasoning_effort:knownEffort?'off':['stream-markdown','tool-icons'].includes(kind)?'high':undefined,reasoning:knownEffort?{format:'standard',map:{off:'none',minimal:'minimal',low:'low',medium:'medium',high:'high',xhigh:'xhigh'}}:undefined},...(['model-select','model-select-empty'].includes(kind)?{'fixture-next':{protocol,context_tokens:65536,reasoning_effort:'low',reasoning:{format:'standard',map:{off:'none',minimal:'minimal',low:'low',medium:'medium',high:'high',xhigh:'xhigh'}}},'fixture-custom':{protocol,context_tokens:32768,reasoning:{format:'standard',map:{off:'none',minimal:'minimal',low:'low',medium:'medium',high:'high',xhigh:'xhigh'}}}}:{})}}}}, limits:{request_timeout_ms:10000,show_reported_usage:true}});
      await writeFile(join(home,'.thin',filename), content);
    }

    // Go login schedules a MANUAL metadata claim even with a fresh cache.
    // A non-regular cache is refused before either official or public fetch;
    // the registered built-ins remain available for the picker checks.
    if (kind === 'auth-go' || otherPrompt) await mkdir(join(home,'.thin/model-metadata.json'),{mode:0o700});

    const navigationConfig = kind === 'menu-navigation' ? await readFile(join(home,'.thin/config.json'),'utf8') : null;
    const selectionConfig = kind === 'model-select' ? await readFile(join(home,'.thin/config.json'),'utf8') : null;
    const result = await execute(pty, [], env, project, child => {
      if (kind === 'model-select') {
        let markers = '';
        child.stderr.on('data', chunk => {
          markers = (markers + chunk.toString('utf8')).slice(-128);
          if (markers.includes('SELECTION_GATE=release\n')) releaseSelection();
        });
      }
    }, 90000);

    // 先检查伪造服务的断言错误，避免被 CLI 的失败掩盖。
    if (fixtureError) throw fixtureError;
    // A failed model turn is visible in the TUI, not a driver exit code.
    if (result.code !== 0) {
      // 只提取 thin:/error: 后的标识符作为诊断信息，不输出原始内容。
      const codes = [...result.output.matchAll(/(?:thin:|error:)\s+[A-Za-z_][A-Za-z0-9_]*/g)].slice(-10).map(m=>m[0]).join(', ');
      if (kind === 'auth-go') {
        const error = new Error('Go login PTY failed');
        error.fixtureCase = 'login/go';
        error.fixtureCheck = codes.replaceAll(', ', ' ') || 'no safe error code';
        throw error;
      }
      if (kind === 'model-select') {
        const error = new Error('owned selection PTY failed');
        const lines = [...result.output.matchAll(/src\/tests\/app_pty_test\.zig:(\d+):/g)].slice(0,6).map(match => match[1]).join('-') || 'unknown';
        error.fixtureCase = `selection/${protocol}`;
        error.fixtureCheck = `PTY code ${result.code} at ${lines} requests ${requests}`;
        if (result.selectionFrameDiag) error.fixtureCheck += ` ${result.selectionFrameDiag}`;
        throw error;
      }
      const error = new Error('owned PTY failed');
      const lines = [...result.output.matchAll(/app_pty_test\.zig:(\d+):/g)].slice(0,6).map(match => match[1]).join('-') || 'unknown';
      error.fixtureCase = `pty/${kind}`;
      error.fixtureCheck = `PTY code ${result.code} at ${lines} requests ${requests}${codes ? ` ${codes.replaceAll(', ', ' ')}` : ''}`;
      const exitStatus = result.output.match(/Unexpected PTY wait status: (\d+) \(expected (\d+)\)/);
      if (exitStatus) error.fixtureCheck += ` wait=${exitStatus[1]} expected=${exitStatus[2]}`;
      if (kind === 'stream-markdown') {
        const index = result.output.match(/(?:^|\n)Markdown assertion index: (\d+)\r?(?=\n|$)/);
        if (index) error.fixtureCheck += ` Markdown assertion index: ${index[1]}`;
      }
      if (kind === 'menu-navigation') {
        const rows = result.output.match(/menu missing: prior=(null|\d+) candidate=(null|\d+) composer=(null|\d+);/);
        if (rows) error.fixtureCheck += ` menu rows ${rows.slice(1).join('/')}`;
      }
      throw error;
    }

    const logDir = join(project,'.thin/sessions');
    if (['term','output'].includes(kind)) {
      if (await exists(logDir)) assert(!(await readdir(logDir)).some(n => n.endsWith('.commands')), 'interrupted PTY did not dispatch a slash command');
    } else {
      const ids = [...result.output.matchAll(/^PTY_SESSION_ID=([a-f0-9]{32})$/gm)];
      const silentExit = ['exit-no-submit','exit-unconfigured','exit-batched','exit-secret','auth-missing','auth-empty','legacy-config','menu-navigation','auth-go','model-select-empty'].includes(kind);
      if (silentExit) assert.equal(ids.length,0, 'empty exit must not announce a session');
      else if (kind === 'model-select') assert(ids.length <= 1); // Transient unsaved profiles can refuse checkpointing.
      else assert.equal(ids.length,1, 'saved conversation must announce exactly one session id');
      const announced = ids[0]?.[1];
      const codes = commandCodes[kind] ?? [];
      if (silentExit) await noSubmissionState(project, codes);
      else if (await exists(logDir)) {
        const entries = await readdir(logDir);
        for (const name of entries.filter(n => n.endsWith('.commands'))) {
          if (announced) assert.equal(name, `${announced}.commands`, 'command ledger identity');
          else assert.equal(entries.filter(n => n.endsWith('.resume-lock')).length, 1, 'expected one unannounced owner');
          await assertCommandLedger(logDir, entries, name, codes);
        }
      }
      const terminal = [], transportFailures = [];
      if (announced && await exists(logDir) && (await stat(logDir)).isDirectory()) {
        for (const file of (await readdir(logDir)).filter(name=>name.endsWith('.jsonl'))) {
          assert(file.startsWith(`${announced}-`), 'archive filename differs from announced identity');
          for (const line of (await readFile(join(logDir,file),'utf8')).trimEnd().split('\n').filter(Boolean)) {
            const row = JSON.parse(line);
            assert.equal(row.session,announced,'record identity differs from immutable owner identity');
            if (row.event === 'finished') terminal.push(row.data);
            if (row.event === 'diagnostic' && row.data.transport_diagnostic) transportFailures.push(row.data);
          }
        }
      }
      if (!dedicatedMode && kind !== 'legacy-config') {
        const failed = kind.startsWith('auth-reject') || ['malformed','truncated'].includes(kind);
        assert.deepEqual(terminal.map(row=>row.status),[failed ? 'failed' : 'success']);
        if (kind.startsWith('auth-reject')) {
          const status = Number(kind.slice(-3));
          assert.equal(terminal[0].http_status,status);
          assert.equal(transportFailures.length,1,'one failed HTTP exchange must yield one diagnostic');
          const facts = transportFailures[0].transport_diagnostic;
          assert.equal(facts.route_policy,'direct');
          assert.equal(facts.route,'direct');
          assert(Number.isInteger(facts.request_elapsed_ms) && facts.request_elapsed_ms >= 0);
          assert(facts.request_timeout_ms > 0);
          assert.equal(facts.attempts,1,'an HTTP rejection must not be retried');
          assert.equal(facts.http_status,status);
          assert.equal(facts.request_admitted,true);
          assert.equal(facts.response_head_seen,true);
          assert.equal(facts.response_body_seen,true);
          assert(!JSON.stringify(transportFailures).includes('fixture-provider-secret-must-not-render'));
        }
      }
    }
    if (kind === 'exact-edit') {
      assert.equal(requests,5);
      assert.equal(rounds,5);
      assert.equal(summaries,0);
      assert(!result.output.includes(KEY));
      assert.equal(observations.size,4);
      assert(observations.has('ambiguous-edit'));
      assert(observations.has('exact-edit-call'));
      assert.equal(await readFile(join(project,'edit.txt'),'utf8'),editAfter);
    }
    if (kind === 'menu-navigation') {
      assert.equal(await readFile(join(home,'.thin/config.json'),'utf8'), navigationConfig, 'menu navigation changed configuration');
      await thinHome(home, ['config.json']);
    }
    if (kind === 'auth-go') {
      const disk = JSON.parse(await readFile(join(home,'.thin/config.json'),'utf8'));
      assert.deepEqual(await readdir(join(home,'.thin/model-metadata.json')),[],'metadata obstruction was replaced');
      assert.equal(disk.llm.providers['opencode-go'].api_key, 'fixture-secret-never-log');
      assert.equal(disk.llm.default, 'local/fixture-model');
      assert.equal(disk.llm.providers.local.base_url, url, 'login must not silently switch active/global provider');
      assert.equal((await stat(join(home,'.thin/config.json'))).mode & 0o777, 0o600);
      assert(!result.output.includes('fixture-secret-never-log'), 'secret leaked');
    }
    if (['exit-no-submit','exit-unconfigured','exit-secret','exit-batched','menu-navigation','auth-go'].includes(kind)) {
      assert.equal(requests,0, 'exit identity must not send a request');
      if (['exit-unconfigured','exit-secret'].includes(kind)) {
        const disk = JSON.parse(await readFile(join(home,'.thin/config.json'),'utf8'));
        assert.equal(disk.llm.providers.local.api_key,null, 'leaving without submitting a key must not save input');
      }
    }
    if (kind === 'exit-recorded') {
      assert.equal(requests,1);
      assert((await readdir(join(project,'.thin/sessions'))).some(name => name.endsWith('.jsonl')), 'accepted session missing journal');
    }
    if (['exit-busy','exit-busy-tool'].includes(kind)) {
      assert.equal(requests,1);
      assert(!result.output.includes('must-not-complete'));
      if (kind === 'exit-busy') assert(stalled);
    }

    if (kind === 'legacy-config') {
      assert.equal(requests,0);
      const path = join(home,'.thin/config.json');
      const initialized = JSON.parse(await readFile(path,'utf8'));
      assert.equal(initialized.llm.default,'deepseek/deepseek-flash');
      assert.equal(initialized.llm.providers.deepseek.base_url,'https://api.deepseek.com');
      assert(initialized.llm.providers.deepseek.api_key == null, 'initializer must not contain an API key');
      assert(!('provider' in initialized) && !('model' in initialized) && !('credentials' in initialized));
      assert(!('local' in initialized.llm.providers), 'old filename must not supply connection or credentials');
      assert.equal((await stat(path)).mode & 0o777,0o600);
      assert.equal(initialized.llm.reasoning_effort,'off');
      const ignored = JSON.parse(await readFile(join(home,'.thin/auth.json'),'utf8'));
      assert.equal(ignored.llm.default,'local/fixture-model', 'ignored old filename was modified');
    }

    if (kind === 'auth-reject401' || kind === 'auth-reject403') {
      assert.equal(requests, 1, 'authentication failure must not retry');
      // The driver checks the HTTP status, operation, and provider cause together.
    }

    // 交互配置验收：驱动检查屏幕、密钥脱敏与终端恢复，这里检查持久化与网络/文件副作用。
    if (['auth-missing','auth-empty','auth-activate'].includes(kind)) {
      const authPath = join(home,'.thin/config.json');
      const auth = JSON.parse(await readFile(authPath,'utf8'));
      assert.equal((await stat(authPath)).mode & 0o777, 0o600, 'auth file must be private');
      assert.equal(auth.llm.providers[kind === 'auth-activate' ? 'local' : 'deepseek'].api_key_env ?? '', '');
      if (kind !== 'auth-activate') {
        // With no metadata/declaration, persist the logical off preference
        // without manufacturing a supported high level before authentication.
        // Session artifacts under .thin were checked separately above.
        assert.deepEqual((await readdir(project)).filter(name => name !== '.thin').sort(), ['seed.txt'], 'unexpected project files');
        assert(!await exists(join(project,'.thin/settings.json')), 'initialization created project settings');
        assert.equal(auth.llm.reasoning_effort,'off');
        const declared = auth.llm.providers.deepseek.models['deepseek-flash'];
        assert.equal(declared.protocol,'chat');
        assert.equal(declared.context_tokens,1000000);
        assert.equal(declared.reasoning ?? null,null);
        assert.equal(declared.reasoning_effort ?? null,null);
      }
      if (kind === 'auth-activate') {
        const logs = join(project,'.thin/sessions');
        const files = (await readdir(logs)).filter(f => f.endsWith('.jsonl'));
        assert(files.length > 0, 'activation chat did not create logs');
        let hasUser = false, hasFinished = false;
        for (const file of files) {
          const raw = await readFile(join(logs,file),'utf8');
          assert(!raw.includes(KEY), 'activation key leaked in logs');
          for (const line of raw.trimEnd().split('\n')) {
            const row = JSON.parse(line);
            hasUser ||= row.event === 'user'; hasFinished ||= row.event === 'finished';
          }
        }
        assert(hasUser && hasFinished, 'activation conversation missing');
        assert.equal(auth.llm.providers.local.api_key, KEY);
        assert.equal(auth.llm.providers.local.base_url, url, 'activation must preserve loopback endpoint');
        assert.equal(auth.llm.default, 'local/fixture-model');
        assert.equal(auth.llm.providers.local.models['fixture-model'].protocol, protocol);
        assert.equal(requests, 1, 'activation must send exactly one request');
      } else {
        const connection = auth.llm.providers.deepseek;
        assert(connection.api_key == null || connection.api_key === '', 'initialized template must not contain a key');
        assert.equal(connection.base_url, 'https://api.deepseek.com');
        assert.equal(auth.llm.default, 'deepseek/deepseek-flash');
        assert(!('provider' in auth) && !('model' in auth) && !('credentials' in auth), 'legacy root fields persisted');
        assert.equal(requests, 0, 'initialization must not send requests');
        if (kind === 'auth-missing') assert.equal((await stat(join(home,'.thin'))).mode & 0o777, 0o700, 'created auth directory must be private');
      }
    }

    if (kind === 'manual-compact') {
      assert.equal(rounds, 2); assert.equal(summaries, 1); assert.equal(requests, 3);
    }
    if (kind === 'read-error') {
      assert.equal(rounds, 2); assert.equal(summaries, 0);
      assert.deepEqual(JSON.parse(observations.get('missing-read')), {error:'FileNotFound',operation:'open',path:'missing-readme.md'});
    }
    if (kind === 'compact') {
      // 压缩场景应共 9 轮（8 次读取加 1 次最终回复），至少触发一次自动摘要，且摘要后仍能看到 8 个读取结果。
      assert.equal(rounds,9); assert(summaries>=1,'automatic compaction not reached: tune context using measured evidence'); assert(afterSummary);
      for (let i=1;i<=8;i++) assert(observations.get(`read_${i}`)?.includes('seed-content-'), `read ${i} result missing`);
    }

    // 畸形与截断的工具调用仍不得执行，与普通操作默认放行无关。
    if (kind==='malformed' || kind==='truncated') {
      for (const path of ['written.txt','shell.txt','forbidden.txt','.thin/memory/acceptance.md']) assert(!await exists(join(project,path)), `unexpected effect: ${path}`);
    }

    // 默认执行不进入审批；文件、shell 与 Memory 的真实结果仍正确回填。
    if (kind === 'auto' || kind === 'ordinary-tools' || kind === 'auto-tools') {
      assert(!result.output.includes('Allow once'), 'default tool execution requested approval');
      assert(!result.output.includes('privileged tools denied'), 'default tool execution denied');
      if (kind === 'auto-tools') {
        assert.equal(await readFile(join(project,'auto-one.txt'),'utf8'),'executed');
        assert.equal(await readFile(join(project,'auto-two.txt'),'utf8'),'executed');
        assert.equal(rounds,4);
      }
      const files = (await readdir(join(project,'.thin/sessions'))).filter(f=>f.endsWith('.jsonl'));
      for (const file of files) {
        const events = (await readFile(join(project,'.thin/sessions',file),'utf8')).trimEnd().split('\n').map(line=>JSON.parse(line));
        assert(!events.some(row=>row.event==='permission'||(row.event==='state'&&row.data.state==='awaiting_permission')), 'default execution entered authorization');
        assert(events.some(row=>row.event==='tool_started'), 'real tool execution did not start');
      }
    }

    // 取消类场景必须确实到达挂起点。
    if (kind === 'cancel' || kind === 'term') assert(stalled, 'cancel never reached HTTP fixture');
    // cancel：取消后 CLI 应能继续发起第二轮请求。
    if (kind === 'cancel') assert.equal(rounds,2, 'did not resume after cancel');
    if (kind === 'model-select-empty') {
      assert.equal(requests,0, 'empty selection issued a request');
      const path = join(home,'.thin/config.json');
      const disk = JSON.parse(await readFile(path,'utf8'));
      assert.equal(disk.llm.default,'local/fixture-next');
      assert.equal(disk.llm.providers.local.models['fixture-next'].protocol,protocol);
      assert.equal(disk.llm.providers.local.models['fixture-next'].context_tokens,65536);
      assert.equal(disk.llm.providers.local.api_key_env,'THIN_FIXTURE_KEY');
      assert(!JSON.stringify(disk).includes(KEY), 'environment credential was persisted');
      assert.equal((await stat(path)).mode & 0o777,0o600);
    }
    if (kind === 'model-select') {
      assert.equal(requests,4, 'selection issued discovery or extra requests');
      const disk = JSON.parse(await readFile(join(home,'.thin/config.json'),'utf8'));
      assert.equal(disk.llm.default,'local/fixture-model');
      assert.equal(disk.llm.providers.local.models['fixture-model'].reasoning_effort,'off');
      assert.equal(disk.llm.providers.local.models['fixture-model'].context_tokens,32768);
      assert.equal(disk.llm.providers.local.models['fixture-next'].reasoning_effort,'low');
      assert.equal(disk.llm.reasoning_effort ?? null,null);
      assert.equal(await readFile(join(home,'.thin/config.json'),'utf8'),selectionConfig, 'history selections changed global defaults');
      assert(!await exists(join(project,'.thin/settings.json')), 'history selections created retired project settings');
    }
    if (kind === 'regular-two') assert.equal(requests,2, 'regular two-turn request count');
    if (kind === 'keyboard-history') { assert.equal(requests,4); assert(stalled); }
    if (kind === 'esc-cancel-tool') { assert.equal(requests,2); assert(!await exists(join(project,'esc-unwanted.txt'))); }
    if (otherPrompt) assert.deepEqual([requests, rounds, summaries], [2, 2, 0]);
    if (kind === 'tool-icons') assert.equal(requests,2, 'tool icon request count');
    if (kind === 'file-stats') assert.equal(requests,3, 'file stats request count');
    if (kind === 'idle-peer') {
      assert.equal(requests,2, 'idle peer must issue exactly the two intended calls');
      // fixture-turn checks the final answer on the actual terminal.
    }

    // 场景通过，输出请求数与摘要数（不含内容）。
    console.log(`PASS ${name}: requests=${requests} summaries=${summaries} suggestions=${suggestions.count}`);
  } finally {
    // finally：销毁残留连接，关闭服务器，删除临时目录。
    for (const socket of sockets) socket.destroy();
    await new Promise(r=>server.close(r));
    await rm(root,{recursive:true,force:true});
  }
}
async function watchdogRegression() {
  // The standalone watchdog-only invocation remains usable without a binary.
  // In the real fixture entry, run the driver's deterministic self-check once.
  if (!watchdogOnly || ptyArg) {
    const result = await execute(pty, [], {PATH:'/usr/bin:/bin', THIN_PTY_SELF_CHECK:'1'}, process.cwd());
    assert.equal(result.code, 0);
    assert.equal(result.signal, null);
    assert.equal(result.output, 'PTY_FRAME_SELF_CHECK=ok\n');
    console.log('PASS pty-frame-self-check: split ACK, composer, grammar, expiry and color');
  }
  // Deterministic exit-without-close: no real PID is borrowed or signalled.
  const child = new EventEmitter();
  child.stdout = new PassThrough(); child.stderr = new PassThrough();
  let pidReads = 0;
  Object.defineProperty(child, 'pid', {get() { pidReads++; throw new Error('reaped PID accessed'); }});
  let stillOwned;
  const pending = execute('fixture', [], {}, '.', (_, owned) => { stillOwned = owned; }, 25, () => child);
  child.emit('exit', 0);
  assert.equal(stillOwned(), false);
  let guard;
  try {
    await assert.rejects(Promise.race([pending, new Promise((_, reject) => {
      guard = setTimeout(() => reject(new Error('capture did not stop')), 1000);
    })]), /application watchdog expired/);
    assert(child.stdout.destroyed && child.stderr.destroyed);
    assert.equal(pidReads, 0);
  } finally { clearTimeout(guard); child.emit('close', 0); await pending.catch(() => {}); }
  console.log('PASS capture-watchdog: exited leader, open pipes, no stale PID signalling');
}

const exitCases = ['exit-batched','exit-no-submit','exit-recorded','exit-unconfigured','exit-secret','exit-busy','exit-busy-tool'];
try {
  if (!process.argv.includes('--streaming-only') && !process.argv.includes('--selection-restore-only')) await watchdogRegression();
  if (process.argv.includes('--other-session-only')) {
    for (const kind of Object.keys(otherSessionPrompts)) await scenario(`PTY/${kind}`,'chat',kind);
  } else if (process.argv.includes('--exit-only')) {
    for (const kind of [...exitCases, 'term', 'output']) await scenario(`PTY/${kind}`,'chat',kind,true);
  } else if (process.argv.includes('--streaming-only')) {
    for (const kind of ['stream-markdown','stream-native-history','architecture-table']) await scenario(`PTY/${kind}`,'chat',kind,true);
  } else if (process.argv.includes('--model-selection-only')) {
    await scenario('PTY model/effort selection chat','chat','model-select',true);
    await scenario('PTY model/effort selection responses','responses','model-select',true);
  } else if (process.argv.includes('--settings-values-only')) {
    await timed('suite', 'settings-values', () => settingsValuesRegressions({app,pty,execute,send}));
  } else if (process.argv.includes('--image-model-only')) {
    await timed('suite', 'image-model', () => imageModelRegressions({app,pty,execute,send}));
  } else if (process.argv.includes('--settings-only')) {
    await timed('suite', 'settings', () => settingsRegressions({app,pty,execute,send}));
  } else if (process.argv.includes('--log-only')) {
    await timed('suite', 'log', () => logRegressions(app,pty));
  } else if (process.argv.includes('--selection-restore-only')) {
    await timed('suite', 'selection-restore', () => selectionRestoreRegressions({app,pty,execute}));
  } else if (process.argv.includes('--tool-presentation-only')) {
    for (const kind of ['tool-icons','file-stats','memory-summary']) await scenario(`PTY/${kind}`,'chat',kind,true);
    await scenario('PTY exact edit','chat','exact-edit');
  } else if (!watchdogOnly) {
  // Help/version and one-shot SIGINT exit status are retired; removed flag
  // refusals are checked below. Interactive cancellation uses its real UI.
  await scenario('PTY compact menu navigation','chat','menu-navigation',true);
  await scenario('PTY manual context compaction','chat','manual-compact',true);
  await scenario('PTY read failure reason','chat','read-error',true);
  await scenario('PTY Go login returns to prompt','chat','auth-go',true);
  await scenario('PTY empty model selection chat','chat','model-select-empty',true);
  await scenario('PTY empty model selection responses','responses','model-select-empty',true);
  await scenario('PTY model/effort selection chat','chat','model-select',true);
  await scenario('PTY model/effort selection responses','responses','model-select',true);
  for (const kind of exitCases) await scenario(`PTY/${kind}`,'chat',kind,true);
  for (const kind of Object.keys(otherSessionPrompts)) await scenario(`PTY/${kind}`,'chat',kind);
  await scenario('PTY exact edit','chat','exact-edit');
  await scenario('legacy configuration is not loaded','chat','legacy-config');
  for (const status of [401,403]) await scenario(`Responses authentication ${status}`,'responses',`auth-reject${status}`);

  // 对两种协议分别运行全部通用场景。
  for (const protocol of ['chat','responses']) {
    for (const kind of ['plain','auto','ordinary-tools','compact','malformed','truncated','idle-peer']) await scenario(`${protocol}/${kind}`,protocol,kind);
  }

  await scenario('Responses interactive cancel and resume','responses','cancel',true);
  // Additional mode-specific PTY checks use chat.
  for (const kind of ['unicode','regular-two','keyboard-history','esc-cancel-tool','stream-markdown','stream-native-history','architecture-table','tool-icons','file-stats','memory-summary','auto-tools','cancel','term','output','auth-missing','auth-empty','auth-activate']) await scenario(`PTY/${kind}`,'chat',kind,true);
  await timed('suite', 'review', () => reviewRegressions({app,pty,execute}));
  await timed('suite', 'log', () => logRegressions(app,pty));
  await timed('suite', 'settings', () => settingsRegressions({app,pty,execute,send}));
  await timed('suite', 'image-model', () => imageModelRegressions({app,pty,execute,send}));
  await timed('suite', 'settings-values', () => settingsValuesRegressions({app,pty,execute,send}));
  await timed('suite', 'selection-restore', () => selectionRestoreRegressions({app,pty,execute}));
  console.log('Application fixture suite passed; chat and responses exercised through the TUI.');
  }

// 顶层捕获：任何场景失败都打印脱敏后的错误（替换密钥、去除控制字符），并以退出码 1 结束。
} catch (error) {
  // 中文：不要渲染捕获的终端或模型输出、响应头或请求体。
  // Do not render captured terminal/model output, headers, or request bodies.
  const frame = /^\s+at .*\/tests\/product\/([a-zA-Z0-9_-]+\.mjs):(\d+):\d+\)?$/m.exec(error.stack ?? '');
  const location = /^[a-zA-Z0-9_-]+\.mjs:\d+$/.test(error.fixtureLocation ?? '')
    ? error.fixtureLocation : frame ? `${frame[1]}:${frame[2]}` : 'unknown';
  const label = /^(?:log|selection|settings|login|pty)\/[a-z-]+$/.test(error.fixtureCase ?? '') && /^[a-zA-Z0-9 /:_=-]+$/.test(error.fixtureCheck ?? '')
    ? `${error.fixtureCase}: ${error.fixtureCheck} at ${location}` : `offline fixture assertion at ${location} (details withheld)`;
  console.error(`FAIL application acceptance: ${label}`);
  process.exitCode = 1;
}
