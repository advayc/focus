import test from 'node:test';
import assert from 'node:assert/strict';
import { blockHold, readSession, countdown, duration, elapsed, groupEdits, lastSevenDays, prepareStatistics, uniqueGroups, validateName } from '../src/lib/model.ts';

test('reads a paused block without trusting a client duration', () => {
  assert.equal(blockHold({ running: true, paused: true, remaining: 90 }), 90000);
  assert.equal(blockHold({ running: true, paused: false, remaining: 90 }), null);
  assert.equal(blockHold({ running: true, paused: true, remaining: -1 }), null);
  assert.equal(blockHold(null), null);
});

test('reads Swift dates and rejects invalid history', () => {
  const session = readSession({ id: 's', name: 'Study', start: 0, plannedEnd: 3600, actualEnd: 1800 });
  assert.equal(session.start, Date.UTC(2001, 0, 1));
  assert.equal(elapsed(session), 1800000);
  const raw = { id: 's', name: 'Study', start: 0, plannedEnd: 1 };
  for (const field of ['start', 'plannedEnd', 'actualEnd']) {
    assert.equal(readSession({ ...raw, [field]: 9e12 }), null);
    assert.equal(readSession({ ...raw, [field]: -1e308 }), null);
  }
  assert.equal(readSession({ id: 'bad', name: 'Study', start: '0', plannedEnd: 1 }), null);
});

test('counts time across midnight without double counting', () => {
  const start = new Date(2026, 9, 27, 23, 30);
  const end = new Date(2026, 9, 28, 0, 30);
  const now = new Date(2026, 9, 28, 12);
  const days = lastSevenDays([{ id: 'a', name: 'Math', start: +start, plannedEnd: +end, actualEnd: +end }], now);
  assert.equal(days[5].ms, 30 * 60000);
  assert.equal(days[6].ms, 30 * 60000);
  assert.equal(days.reduce((sum, day) => sum + day.ms, 0), 60 * 60000);
});

test('a week clips unsorted sessions to local days and ignores dates outside the view', () => {
  const day = (index) => +new Date(2026, 2, 4 + index);
  const now = day(6) + 3600000;
  const block = (id, start, end) => ({ id, name: 'Study', start, plannedEnd: end, actualEnd: end });
  const sessions = [
    block('tomorrow', day(7), day(8)),
    block('full days', day(2), day(5)),
    block('past', day(-20), day(0)),
    block('overlap', day(-1), day(0) + 60000),
    { id: 'live', name: 'STUDY', start: day(6), plannedEnd: day(7) },
    block('empty', day(3), day(3)),
  ];
  const expected = [60000, 0, day(3) - day(2), day(4) - day(3), day(5) - day(4), 0, 3600000];
  assert.deepEqual(lastSevenDays(sessions, new Date(now)).map(d => d.ms), expected);
  const at = prepareStatistics(sessions);
  assert.deepEqual(at(now).days.map(d => d.ms), expected);
  assert.equal(at(now).totals.length, 1);
  assert.equal(at(now + 2000).days[6].ms, 3602000);
  assert.deepEqual(at(now).days.map(d => d.ms), expected);
});

test('caps active time at now and at the scheduled end', () => {
  const session = { id: 'a', name: 'Math', start: 0, plannedEnd: 60000 };
  assert.equal(elapsed(session, 30000), 30000);
  assert.equal(elapsed(session, 120000), 60000);
  assert.equal(countdown(15000), '00:00:15');
  assert.equal(countdown(61000), '00:01:01');
  assert.equal(countdown(3601000), '01:00:01');
  assert.equal(countdown(-3), '00:00:00');
  assert.equal(duration(3660000), '1h 1m');
});

test('normalizes groups and combines existing subject totals', () => {
  assert.deepEqual(uniqueGroups(['Math', 'math', ' Calculus ', 'Focus session']), ['Calculus', 'Math']);
  const sessions = [
    { id: 'a', name: 'Math', start: 0, plannedEnd: 60000, actualEnd: 60000 },
    { id: 'b', name: 'math', start: 100000, plannedEnd: 130000, actualEnd: 130000 },
  ];
  assert.deepEqual(prepareStatistics(sessions)(130000).totals, [{ name: 'Math', ms: 90000 }]);
});

test('the group limit counts characters as the Mac app does', () => {
  const name = '📚'.repeat(120);
  assert.equal(validateName(name), name);
  assert.throws(() => validateName(name + 'x'), /120/);
  assert.throws(() => validateName('a\u200bb'), /single line/);
});

test('a rename keeps the Mac color and duplicate creation never recolors an existing group', () => {
  const names = ['Café', 'Math'];
  assert.deepEqual(groupEdits(names, ' Study ', 'Café').commands, [
    { type: 'renameGroup', oldName: 'Café', name: 'Study' },
  ]);
  assert.deepEqual(groupEdits(names, 'CAFE', undefined, 0), { name: 'Café', existing: true, commands: [] });
  assert.deepEqual(groupEdits(names, 'Math', 'Math').commands, []);
  assert.throws(() => groupEdits(names, 'Math', 'Café'), /already exists/);
  assert.throws(() => groupEdits(names, 'Math', 'Gone'), /no longer exists/);
});

test('an explicit palette selection uses the saved group name', () => {
  assert.deepEqual(groupEdits([], ' Study ', undefined, 0).commands, [
    { type: 'addGroup', name: 'Study' }, { type: 'setGroupColor', name: 'Study', colorIndex: 0 },
  ]);
  assert.deepEqual(groupEdits(['Math'], 'Math', 'Math', 3).commands, [
    { type: 'setGroupColor', name: 'Math', colorIndex: 3 },
  ]);
  assert.deepEqual(groupEdits(['Math'], 'MATH', 'Math', 5).commands, [
    { type: 'renameGroup', oldName: 'Math', name: 'MATH' }, { type: 'setGroupColor', name: 'MATH', colorIndex: 5 },
  ]);
});

test('indexed statistics update only live time and roll the week forward at local midnight', () => {
  const midnight = +new Date(2026, 2, 9);
  const old = +new Date(2026, 2, 2, 9);
  const data = [
    { id: 'new', name: 'Étude', start: midnight - 120000, plannedEnd: midnight + 120000 },
    { id: 'past', name: 'etude', start: midnight - 300000, plannedEnd: midnight, actualEnd: midnight - 180000 },
    { id: 'old', name: 'Other', start: old, plannedEnd: old + 60000, actualEnd: old + 60000 },
  ];
  const at = prepareStatistics(data);
  for (const now of [midnight - 60000, midnight, midnight + 60000, midnight + 180000, midnight - 30000]) {
    const { days, totals } = at(now);
    assert.deepEqual(days, lastSevenDays(data, new Date(now)));
    assert.deepEqual(totals, [
      { name: 'Étude', ms: 120000 + elapsed(data[0], now) },
      { name: 'Other', ms: 60000 },
    ]);
  }
  assert.deepEqual(prepareStatistics([])(midnight).totals, []);
});

test('a long local day, ties and capped sessions stay correct across repeated ticks', () => {
  const start = +new Date(2026, 10, 1);
  const midnight = +new Date(2026, 10, 2);
  const span = midnight - start;
  const data = [
    { id: 'open', name: 'Writing', start, plannedEnd: midnight + 60000 },
    { id: 'done', name: 'Reading', start, plannedEnd: midnight, actualEnd: midnight },
  ];
  const at = prepareStatistics(data);
  const tied = at(midnight);
  assert.deepEqual(tied.totals, [{ name: 'Reading', ms: span }, { name: 'Writing', ms: span }]);
  assert.equal(tied.days[5].ms, span * 2);
  for (const now of [midnight + 1000, midnight + 120000, midnight + 120000]) {
    const updated = at(now);
    assert.deepEqual(updated.days, lastSevenDays(data, new Date(now)));
    assert.equal(updated.totals[0].name, 'Writing');
    assert.equal(updated.totals[0].ms, span + Math.min(now - midnight, 60000));
  }
  assert.equal(tied.days[6].ms, 0);
});
