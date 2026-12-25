import assert from 'node:assert/strict';
import {lstat, readFile, readdir} from 'node:fs/promises';
import {join} from 'node:path';

// Stable on-disk codes, independent of the production encoder.
export const slash = Object.freeze({usage:3, settings:5, login:6, model:7, refresh:8, compact:12, logout:17});

export async function assertCommandLedger(dir, entries, name, codes) {
  assert(/^[a-f0-9]{32}\.commands$/.test(name), 'invalid command ledger name');
  assert(codes?.length, 'command ledger without a dispatched command for this session');
  assert(entries.includes(name.replace(/\.commands$/, '.resume-lock')), 'command ledger without its session lock');
  const path = join(dir, name), info = await lstat(path);
  assert(info.isFile() && !info.isSymbolicLink() && info.nlink === 1 && info.uid === process.getuid(), 'unsafe command ledger');
  assert.equal(info.mode & 0o7777, 0o600, 'command ledger mode');
  assert.equal(info.size, codes.length, 'command ledger length');
  // Do not print unexpected bytes: they might contain input or a credential.
  assert((await readFile(path)).equals(Buffer.from(codes)), 'command ledger does not match dispatched commands');
}

// A fresh PTY can add at most one owner anchor. Setup without a writable
// owner may leave no ledger. Prior PTYs in the same project keep their own
// exact ledger (or lack thereof); they cannot acquire this run's commands.
export async function noSubmissionState(project, codes = [], prior = new Map()) {
  const root = join(project, '.thin');
  let thin;
  try { thin = await lstat(root); }
  catch (err) { if (err.code !== 'ENOENT') throw err; assert.equal(prior.size, 0); return new Map(); }
  assert(thin.isDirectory() && !thin.isSymbolicLink() && !(thin.mode & 0o077), '.thin: unsafe directory');
  assert.deepEqual(await readdir(root), ['sessions'], '.thin: unexpected project state');
  const dir = join(root, 'sessions'), ds = await lstat(dir);
  assert(ds.isDirectory() && !ds.isSymbolicLink() && (ds.mode & 0o777) === 0o700, 'unsafe sessions directory');
  const entries = await readdir(dir), owners = new Map();
  for (const name of entries) {
    if (name.endsWith('.commands')) continue; // Checked against the exact owner below.
    const path = join(dir, name), entry = await lstat(path);
    assert(entry.isFile() && !entry.isSymbolicLink(), 'unexpected non-regular session entry');
    assert.equal(entry.mode & 0o777, 0o600, 'session entry mode');
    if (name === '.gitignore') { assert.equal(await readFile(path, 'utf8'), '*\n'); continue; }
    const match = /^([a-f0-9]{32})\.resume-lock$/.exec(name);
    assert(match, 'unexpected session artifact for unsubmitted conversation');
    assert.equal(entry.size, 0, 'nonempty session lock');
    const id = match[1], present = entries.includes(`${id}.commands`);
    if (prior.has(id)) assert.equal(present, prior.get(id).length > 0, 'historical ledger presence changed');
    owners.set(id, present ? (prior.get(id) ?? codes) : []);
  }
  for (const id of prior.keys()) assert(owners.has(id), 'historical session lock disappeared');
  assert(owners.size <= prior.size + 1, 'more than one new worker anchor');
  for (const name of entries.filter(n => n.endsWith('.commands'))) {
    await assertCommandLedger(dir, entries, name, owners.get(name.slice(0, -'.commands'.length)));
  }
  return owners;
}
