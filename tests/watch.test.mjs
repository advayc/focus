import test from 'node:test';
import assert from 'node:assert/strict';
import { promises as fs } from 'node:fs';
import { mkdtemp, rename, rm, stat, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileSignature, waitForFile, watchFolder } from '../src/lib/watch.ts';

async function folder(t) {
  const dir = await mkdtemp(path.join(tmpdir(), 'focus-watch-'));
  t.after(() => rm(dir, { recursive: true, force: true }));
  return dir;
}

test('an atomic reply wakes the watcher without a poll', { timeout: 5_000 }, async t => {
  const dir = await folder(t);
  const tmp = path.join(dir, 'id.tmp');
  const reply = path.join(dir, 'id.result');
  await writeFile(tmp, '{"ok":true}');
  const interval = t.mock.method(globalThis, 'setInterval', () => undefined);
  const read = t.mock.method(fs, 'readFile');
  const waiting = waitForFile(reply, 10_000);
  await assert.rejects(read.mock.calls[0].result, { code: 'ENOENT' });
  await rename(tmp, reply);
  assert.equal(await waiting, '{"ok":true}');
  assert.ok(interval.mock.calls[0].arguments[1] > 200);
});

test('a missing reply times out with undefined', async t => {
  const dir = await folder(t);
  const started = performance.now();
  assert.equal(await waitForFile(path.join(dir, 'never.result'), 300), undefined);
  assert.ok(performance.now() - started >= 290);
});

test('an existing reply needs neither a poll nor a file event', { timeout: 5_000 }, async t => {
  const reply = path.join(await folder(t), 'early.result');
  await writeFile(reply, 'done');
  assert.equal(await waitForFile(reply, 10_000, 10_000), 'done');
});

test('the deadline retries a read that started before the reply arrived', async t => {
  const reply = path.join(await folder(t), 'late.result');
  await writeFile(reply, 'done');
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const read = t.mock.method(fs, 'readFile');
  read.mock.mockImplementationOnce(async () => { throw Object.assign(new Error(), { code: 'ENOENT' }); });
  const waiting = waitForFile(reply, 100);
  t.mock.timers.tick(100);
  await Promise.resolve();
  assert.equal(read.mock.callCount(), 2);
  assert.equal(await waiting, 'done');
});

test('the file signature only changes when the file does', async t => {
  const dir = await folder(t);
  const file = path.join(dir, 'sessions.json');
  await writeFile(file, '{"sessions":[]}');
  const first = fileSignature(await stat(file));
  assert.equal(fileSignature(await stat(file)), first);
  await writeFile(path.join(dir, 'next.json'), '{"sessions":[1]}');
  await rename(path.join(dir, 'next.json'), file);
  assert.notEqual(fileSignature(await stat(file)), first);
});

test('folder changes are debounced into one call', async t => {
  const dir = await folder(t);
  let calls = 0;
  const stop = watchFolder(dir, () => { calls += 1; }, { debounce: 80, fallback: 60_000 });
  t.after(stop);
  await Promise.all(Array.from({ length: 5 }, (_, i) => writeFile(path.join(dir, `f${i}.json`), String(i))));
  await new Promise((resolve) => setTimeout(resolve, 400));
  assert.equal(calls, 1);
});
