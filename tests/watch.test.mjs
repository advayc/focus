import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtemp, rename, rm, stat, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileSignature, waitForFile, watchFolder } from '../src/lib/watch.ts';

async function folder() {
  return mkdtemp(path.join(tmpdir(), 'focus-watch-'));
}

test('a reply written atomically is seen well under the old 200 ms poll', async () => {
  const dir = await folder();
  const reply = path.join(dir, 'id.result');
  // A 5 second backstop poll proves the folder watch did the work.
  const waiting = waitForFile(reply, 10_000, 5_000);
  await new Promise((resolve) => setTimeout(resolve, 50));
  const written = performance.now();
  await writeFile(path.join(dir, 'id.tmp'), '{"ok":true}');
  await rename(path.join(dir, 'id.tmp'), reply);
  assert.equal(await waiting, '{"ok":true}');
  const latency = performance.now() - written;
  assert.ok(latency < 100, `took ${latency} ms`);
  await rm(dir, { recursive: true });
});

test('a missing reply times out with undefined', async () => {
  const dir = await folder();
  const started = performance.now();
  assert.equal(await waitForFile(path.join(dir, 'never.result'), 300), undefined);
  assert.ok(performance.now() - started >= 290);
  await rm(dir, { recursive: true });
});

test('a reply that already exists resolves at once', async () => {
  const dir = await folder();
  const reply = path.join(dir, 'early.result');
  await writeFile(reply, 'done');
  assert.equal(await waitForFile(reply, 10_000), 'done');
  await rm(dir, { recursive: true });
});

test('the file signature only changes when the file does', async () => {
  const dir = await folder();
  const file = path.join(dir, 'sessions.json');
  await writeFile(file, '{"sessions":[]}');
  const first = fileSignature(await stat(file));
  assert.equal(fileSignature(await stat(file)), first);
  await writeFile(path.join(dir, 'next.json'), '{"sessions":[1]}');
  await rename(path.join(dir, 'next.json'), file);
  assert.notEqual(fileSignature(await stat(file)), first);
  await rm(dir, { recursive: true });
});

test('folder changes are debounced into one call', async () => {
  const dir = await folder();
  let calls = 0;
  const stop = watchFolder(dir, () => { calls += 1; }, { debounce: 80, fallback: 60_000 });
  await new Promise((resolve) => setTimeout(resolve, 50));
  for (let i = 0; i < 5; i++) await writeFile(path.join(dir, `f${i}.json`), String(i));
  await new Promise((resolve) => setTimeout(resolve, 400));
  stop();
  assert.equal(calls, 1);
  await rm(dir, { recursive: true });
});
